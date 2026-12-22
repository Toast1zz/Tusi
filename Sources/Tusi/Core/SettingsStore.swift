import Foundation
import Combine
import ServiceManagement

struct APIConfig: Equatable, Sendable {
    var baseURL: String
    var apiKey: String
    var model: String
    /// Comma/whitespace-separated backend names (e.g. "novita, together") sent as
    /// OpenRouter's `provider.order` routing hint. It is sent only to OpenRouter hosts;
    /// strict gateways must not receive this provider-specific top-level field.
    var providerOrder: String = ""
    var outputProtocolPreference: TranslationProtocolPreference = .automatic

    /// Whether this endpoint needs an API key. Local (loopback) inference servers —
    /// Ollama, LM Studio, llama.cpp-server — authenticate differently or not at all, so a
    /// `localhost` / `127.0.0.0/8` / `::1` endpoint is allowed to have an empty key.
    /// Anything unresolved (empty or unparseable base URL) conservatively requires auth.
    var requiresAuth: Bool {
        !TranslationService.isLoopback(displayHost)
    }

    var isUsable: Bool {
        let valid = !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard valid else { return false }
        // Local endpoints can omit the key; remote ones must still have one.
        return !requiresAuth
            || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Host of the base URL, used as a display name for the slot ("api.deepseek.com").
    var displayHost: String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        let withScheme = TranslationService.normalizedBaseURLString(trimmed)
        return URL(string: withScheme)?.host ?? ""
    }

    /// Parsed provider names, in the order they should be tried.
    var providerOrderList: [String] {
        providerOrder
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }
}

/// One of the two BYOK slots. Everything is user-typed — no baked-in providers.
struct APIProfile: Equatable, Sendable {
    var baseURL = ""
    var apiKey = ""
    var model = ""
    var providerOrder = ""
    var outputProtocolPreference: TranslationProtocolPreference = .automatic

    var config: APIConfig {
        APIConfig(
            baseURL: baseURL,
            apiKey: apiKey,
            model: model,
            providerOrder: providerOrder,
            outputProtocolPreference: outputProtocolPreference
        )
    }
    var isUsable: Bool { config.isUsable }
}

/// How long a translation stays in history. Raw values are days, so the stored setting
/// reads the same as the option it names; `.never` (0) is the default and keeps the
/// history bounded by count alone.
enum HistoryRetention: Int, CaseIterable, Sendable {
    case never = 0
    case day = 1
    case week = 7
    case month = 30

    /// A rolling window, not calendar days: a record expires a fixed time after it was
    /// made, so "24 hours" never deletes something written five minutes ago.
    var window: TimeInterval? {
        self == .never ? nil : TimeInterval(rawValue) * 24 * 60 * 60
    }
}

struct CredentialStorage {
    var load: () throws -> [Int: String]
    var save: ([Int: String]) throws -> Void

    static var live: CredentialStorage {
        CredentialStorage(
            load: { try Keychain.loadKeys() },
            save: { try Keychain.saveKeys($0) }
        )
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    static let jevKeyIndex = -1
    private let defaults: UserDefaults
    private let credentialStorage: CredentialStorage?
    private var loadedKeys: [Int: String]?
    private var applyingLoadedKeys = false
    /// TUSI_PREVIEW runs against a throwaway suite and never touches the Keychain,
    /// so screenshot runs can't clobber real credentials. Read by TranslationEngine
    /// too, so preview runs keep their history in a scratch location as well.
    let isPreview: Bool

    /// Three slots: index 0 and 1 are the online primary/backup pair; index 2 is the
    /// local model (`localProfileIndex`).
    @Published var profiles: [APIProfile] {
        didSet { persistProfiles(previous: oldValue) }
    }

    /// The dedicated local-model slot. It forms its own `.local` tier in `route`, so it
    /// is never raced against or a failover target for the online pair. Slots 0/1 may
    /// still hold a loopback URL (a local proxy to a remote model); that is an online slot.
    static let localProfileIndex = 2

    /// Set when a Keychain write failed. The pending snapshot is retained so a later
    /// edit or application shutdown can retry it instead of silently losing the key.
    @Published private(set) var keychainError: String?
    /// True when the failure behind `keychainError` is worth trying again — the device
    /// was locked, or the access prompt was denied. Corrupt data is not: reading it a
    /// second time returns the same corrupt bytes, and the only way out is re-entering
    /// the key. Drives whether Settings offers a retry.
    @Published private(set) var keychainErrorIsRetryable = false
    /// Monotonic save/failure counters so the UI can distinguish a fresh result even
    /// when a retry reproduces an identical error message or succeeds immediately.
    @Published private(set) var keychainSaveRevision: UInt = 0
    @Published private(set) var keychainFailureRevision: UInt = 0
    var hasCredentialStorage: Bool { credentialStorage != nil }

    private let keychainSave = Debouncer(delay: .milliseconds(250))
    private var pendingKeychainKeys: [Int: String]?
    private let profileSave = Debouncer(delay: .milliseconds(250))
    private var pendingProfiles: [APIProfile]?

    /// Base URLs the online slots have been saved with, most recent first, so a changed
    /// endpoint can be found again. Shared by both slots: the same provider is often
    /// moved between primary and backup.
    @Published private(set) var endpointHistory: [String] {
        didSet {
            guard !isPreview else { return }
            defaults.set(endpointHistory, forKey: "endpointHistory")
        }
    }
    static let endpointHistoryLimit = 10

    @Published var panelWidth: CGFloat = Theme.panelMinWidth {
        didSet { defaults.set(Double(panelWidth), forKey: "panelWidth") }
    }
    @Published var primaryIndex: Int {
        didSet { defaults.set(primaryIndex, forKey: "primaryIndex") }
    }
    /// Which tier a translation starts at. `.local` does not mean "local only" — it
    /// means the local model answers first and the online tier stays one keystroke
    /// away (see `TranslationRoute` and `TranslationEngine.escalate`).
    @Published var routeStart: RouteStart {
        didSet { defaults.set(routeStart.rawValue, forKey: "routeStart") }
    }

    /// Desired lifecycle state survives relaunch; readiness never does. Routing must
    /// not equate a saved model path with a running, usable service.
    @Published private(set) var localModelEnabled = false
    @Published private(set) var localModelReady = false

    func setLocalModelEnabled(_ enabled: Bool) {
        localModelEnabled = enabled
        defaults.set(enabled, forKey: "localModelEnabled")
        if !enabled { localModelReady = false }
    }

    func setLocalModelReady(_ ready: Bool) { localModelReady = ready && localModelEnabled }

    /// What to do when both online slots are filled in.
    ///
    /// `.concurrent` is only ever *offered* when both online slots are usable (see
    /// `concurrentAvailable`). The route builder enforces the same rule, so a stale
    /// preference degrades to `.failover` instead of quietly behaving like something
    /// Settings never showed.
    @Published var onlineStrategy: OnlineStrategy {
        didSet { defaults.set(onlineStrategy.rawValue, forKey: "onlineStrategy") }
    }
    @Published var autoCopy: Bool {
        didSet { defaults.set(autoCopy, forKey: "autoCopy") }
    }
    @Published var holdReturnToRetranslate: Bool {
        didSet { defaults.set(holdReturnToRetranslate, forKey: "holdReturnToRetranslate") }
    }
    @Published var saveHistoryEnabled: Bool {
        didSet { defaults.set(saveHistoryEnabled, forKey: "saveHistoryEnabled") }
    }
    @Published var historyRetention: HistoryRetention {
        didSet { defaults.set(historyRetention.rawValue, forKey: "historyRetentionDays") }
    }
    @Published var saveDraftEnabled: Bool {
        didSet { defaults.set(saveDraftEnabled, forKey: "saveDraftEnabled") }
    }
    @Published var autoCheckUpdates: Bool {
        didSet { defaults.set(autoCheckUpdates, forKey: "autoCheckUpdates") }
    }
    @Published var tone: Tone {
        didSet { defaults.set(tone.rawValue, forKey: "tone") }
    }
    @Published var jevAPIKey: String {
        didSet {
            guard jevAPIKey != oldValue, credentialStorage != nil, !applyingLoadedKeys else { return }
            if let loadedKeys, (loadedKeys[Self.jevKeyIndex] ?? "") == jevAPIKey {
                pendingKeychainKeys?.removeValue(forKey: Self.jevKeyIndex)
                if pendingKeychainKeys?.isEmpty == true {
                    pendingKeychainKeys = nil
                }
                scheduleKeychainSave()
                return
            }
            if pendingKeychainKeys == nil { pendingKeychainKeys = [:] }
            pendingKeychainKeys?[Self.jevKeyIndex] = jevAPIKey
            scheduleKeychainSave()
        }
    }
    /// Multi-language mode: the user picks the target explicitly instead of the
    /// automatic CN↔EN pairing.
    @Published var multiLanguageMode: Bool {
        didSet { defaults.set(multiLanguageMode, forKey: "multiLanguageMode") }
    }
    /// Master sound switch. Persisted in UserDefaults like every other preference;
    /// applied live to the shared SoundPlayer so mute is immediate.
    @Published var soundEnabled: Bool {
        didSet {
            guard soundEnabled != oldValue else { return }
            defaults.set(soundEnabled, forKey: "soundEnabled")
            SoundPlayer.shared.enabled = soundEnabled
        }
    }
    /// Every rebindable shortcut. Missing entries fall back to the action's default.
    @Published var shortcuts: [ShortcutAction: KeyCombo] {
        didSet { persistShortcuts() }
    }
    /// Shortcuts the user has explicitly unbound. `shortcut(_:)` returns nil for these,
    /// and the action is left to its non-keyboard affordance (button, menu-bar icon…).
    @Published var disabledShortcuts: Set<ShortcutAction> {
        didSet { persistDisabledShortcuts() }
    }

    func shortcut(_ action: ShortcutAction) -> KeyCombo? {
        Self.shortcut(action, shortcuts: shortcuts, disabled: disabledShortcuts)
    }

    static func shortcut(_ action: ShortcutAction, shortcuts: [ShortcutAction: KeyCombo], disabled: Set<ShortcutAction>) -> KeyCombo? {
        disabled.contains(action) ? nil : (shortcuts[action] ?? action.defaultCombo)
    }

    func setShortcut(_ combo: KeyCombo, for action: ShortcutAction) {
        disabledShortcuts.remove(action)
        shortcuts[action] = combo
    }

    func shortcutConflict(_ combo: KeyCombo, for action: ShortcutAction) -> ShortcutAction? {
        ShortcutAction.allCases.first {
            $0 != action && shortcut($0).map { KeyCombo.sameKey($0, combo) } == true
        }
    }

    func restoreShortcut(_ action: ShortcutAction) -> String? {
        if let conflict = shortcutConflict(action.defaultCombo, for: action) {
            return String(format: L("与「%@」重复了"), conflict.label)
        }
        setShortcut(action.defaultCombo, for: action)
        return nil
    }

    func commandLabel(_ title: String, action: ShortcutAction) -> String {
        guard let combo = shortcut(action) else { return title }
        return "\(title) (\(combo.display))"
    }

    /// Unbinds a shortcut entirely (empty state). The previous combo is kept in
    /// `shortcuts` so it can be reinstated by re-recording or restoring the default.
    func clearShortcut(for action: ShortcutAction) {
        disabledShortcuts.insert(action)
    }
    /// Optional freeform instruction appended to the system prompt — glossary entries,
    /// formatting rules, house style. Additive on purpose: it can't replace the
    /// "output only the translation" contract the rest of the app depends on.
    @Published var extraInstruction: String {
        didSet { defaults.set(extraInstruction, forKey: "extraInstruction") }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue, !applyingLaunchAtLogin else { return }
            launchAtLoginError = nil
            let result = Self.applyLaunchAtLogin(
                launchAtLogin,
                register: { try SMAppService.mainApp.register() },
                unregister: { try SMAppService.mainApp.unregister() }
            )
            if let error = result.error {
                launchAtLoginError = error
                applyingLaunchAtLogin = true
                launchAtLogin = result.enabled
                applyingLaunchAtLogin = false
            }
        }
    }
    @Published private(set) var launchAtLoginError: String?
    private var applyingLaunchAtLogin = false

    /// Follows a change made in System Settings while Tusi was running.
    func refreshLaunchAtLogin(enabled: Bool = SMAppService.mainApp.status == .enabled) {
        guard launchAtLogin != enabled else { return }
        applyingLaunchAtLogin = true
        launchAtLogin = enabled
        applyingLaunchAtLogin = false
    }

    /// Registers or unregisters the login item. On failure the previous value is
    /// returned so the property `didSet` can roll back without applying the opposite
    /// SMAppService call (a failed register must not immediately unregister).
    nonisolated static func applyLaunchAtLogin(
        _ enabled: Bool,
        register: () throws -> Void,
        unregister: () throws -> Void
    ) -> (enabled: Bool, error: String?) {
        do {
            if enabled { try register() } else { try unregister() }
            return (enabled, nil)
        } catch {
            return (!enabled, error.localizedDescription)
        }
    }
    init(preview: Bool? = nil, credentialStorage: CredentialStorage? = nil, defaultsOverride: UserDefaults? = nil) {
        isPreview = preview ?? (ProcessInfo.processInfo.environment["TUSI_PREVIEW"] != nil)
        self.credentialStorage = credentialStorage ?? (isPreview ? nil : .live)
        #if DEBUG
        // A test that reaches the real Keychain blocks the whole run on an authorization
        // prompt (the test runner is not in the item's partition list). Fail it instead.
        assert(credentialStorage != nil || isPreview || NSClassFromString("XCTestCase") == nil,
               "Tests must inject credentialStorage instead of reading the user's Keychain")
        #endif
        if let defaultsOverride {
            defaults = defaultsOverride
        } else if isPreview {
            let suite = "com.tusi.preview.scratch"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            defaults = UserDefaults(suiteName: suite) ?? .standard
        } else {
            defaults = .standard
        }

        primaryIndex = defaults.object(forKey: "primaryIndex") as? Int == 1 ? 1 : 0
        let routing = Self.loadRouting(defaults: defaults)
        routeStart = routing.start
        onlineStrategy = routing.strategy
        autoCopy = defaults.object(forKey: "autoCopy") as? Bool ?? true
        holdReturnToRetranslate = defaults.object(forKey: "holdReturnToRetranslate") as? Bool ?? true
        saveHistoryEnabled = defaults.object(forKey: "saveHistoryEnabled") as? Bool ?? true
        historyRetention = HistoryRetention(rawValue: defaults.integer(forKey: "historyRetentionDays")) ?? .never
        saveDraftEnabled = defaults.object(forKey: "saveDraftEnabled") as? Bool ?? true
        autoCheckUpdates = defaults.object(forKey: "autoCheckUpdates") as? Bool ?? true
        tone = Tone(rawValue: defaults.string(forKey: "tone") ?? "") ?? .standard
        jevAPIKey = ""
        multiLanguageMode = defaults.bool(forKey: "multiLanguageMode")
        // Sound is opt-out and follows the system output volume.
        soundEnabled = defaults.object(forKey: "soundEnabled") as? Bool ?? true
        let storedWidth = defaults.double(forKey: "panelWidth")
        if storedWidth > 0 {
            panelWidth = min(max(CGFloat(storedWidth), Theme.panelMinWidth), Theme.panelMaxWidth)
        }
        extraInstruction = defaults.string(forKey: "extraInstruction") ?? ""
        shortcuts = Self.loadShortcuts(defaults: defaults)
        disabledShortcuts = Self.loadDisabledShortcuts(defaults: defaults)
        launchAtLogin = SMAppService.mainApp.status == .enabled
        endpointHistory = defaults.stringArray(forKey: "endpointHistory") ?? []
        if let storage = self.credentialStorage {
            let loaded = Self.loadProfiles(defaults: defaults, storage: storage)
            profiles = loaded.profiles
            keychainError = loaded.keychainError
            keychainErrorIsRetryable = loaded.retryable
            loadedKeys = loaded.keys
            jevAPIKey = loaded.keys?[Self.jevKeyIndex] ?? ""
        } else {
            profiles = [APIProfile(), APIProfile(), APIProfile()]
        }

        // Endpoints configured before history existed are its first entries.
        if defaults.object(forKey: "endpointHistory") == nil {
            for profile in profiles.prefix(2).reversed() { recordEndpoint(profile.baseURL) }
        }

        localModelEnabled = Self.loadLocalModelEnabled(defaults: defaults, start: routeStart,
            localConfigured: profiles[Self.localProfileIndex].isUsable,
            // A temporarily locked Keychain must not opt an online user into residency.
            onlineConfigured: profiles.prefix(2).contains {
                !$0.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !$0.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })

        // Sync the persisted sound preference into the shared player after every stored
        // property is initialized.
        SoundPlayer.shared.enabled = soundEnabled
    }

    // MARK: - Routing persistence

    static func loadLocalModelEnabled(defaults: UserDefaults, start: RouteStart,
                                      localConfigured: Bool, onlineConfigured: Bool) -> Bool {
        if let saved = defaults.object(forKey: "localModelEnabled") as? Bool { return saved }
        // Preserve active local users; don't keep an unused model resident for online users.
        let enabled = localConfigured && (start == .local || !onlineConfigured)
        defaults.set(enabled, forKey: "localModelEnabled")
        return enabled
    }

    /// Reads the two routing preferences, migrating the four booleans they replaced.
    ///
    /// The migration preserves *observed* behavior rather than the switch positions:
    /// `raceFastestEnabled` with `fallbackEnabled` off never actually raced, so it
    /// maps to `.failover`, not `.concurrent`. Users who had fallback switched off
    /// with a usable backup do gain automatic failover — that switch only ever chose
    /// between "translate" and "show an error while a working provider sits idle",
    /// which is why it is gone.
    static func loadRouting(defaults: UserDefaults) -> (start: RouteStart, strategy: OnlineStrategy) {
        if let rawStart = defaults.string(forKey: "routeStart"),
           let start = RouteStart(rawValue: rawStart) {
            let strategy = defaults.string(forKey: "onlineStrategy")
                .flatMap(OnlineStrategy.init(rawValue:)) ?? .failover
            return (start, strategy)
        }

        let start: RouteStart = defaults.bool(forKey: "useLocalModel") ? .local : .online
        let hadFallback = defaults.object(forKey: "fallbackEnabled") as? Bool ?? true
        let strategy: OnlineStrategy = (defaults.bool(forKey: "raceFastestEnabled") && hadFallback)
            ? .concurrent
            : .failover

        defaults.set(start.rawValue, forKey: "routeStart")
        defaults.set(strategy.rawValue, forKey: "onlineStrategy")
        for retired in ["useLocalModel", "fallbackEnabled", "raceFastestEnabled", "raceToastEnabled"] {
            defaults.removeObject(forKey: retired)
        }
        return (start, strategy)
    }

    // MARK: - Shortcut persistence

    private static func loadShortcuts(defaults: UserDefaults) -> [ShortcutAction: KeyCombo] {
        var result: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            let base = "shortcut.\(action.rawValue)"
            if let display = defaults.string(forKey: "\(base).display"),
               defaults.object(forKey: "\(base).keyCode") != nil,
               // A value out of range is a damaged preference, not a reason to crash at launch.
               let keyCode = UInt16(exactly: defaults.integer(forKey: "\(base).keyCode")),
               let modifiers = UInt(exactly: defaults.integer(forKey: "\(base).modifiers")) {
                result[action] = KeyCombo(
                    keyCode: keyCode,
                    modifiers: modifiers,
                    display: display
                )
            } else {
                result[action] = action.defaultCombo
            }
        }
        return result
    }

    private func persistShortcuts() {
        guard !isPreview else { return }
        for (action, combo) in shortcuts {
            let base = "shortcut.\(action.rawValue)"
            defaults.set(Int(combo.keyCode), forKey: "\(base).keyCode")
            defaults.set(Int(combo.modifiers), forKey: "\(base).modifiers")
            defaults.set(combo.display, forKey: "\(base).display")
        }
    }

    private static func loadDisabledShortcuts(defaults: UserDefaults) -> Set<ShortcutAction> {
        Set((defaults.stringArray(forKey: "disabledShortcuts") ?? []).compactMap(ShortcutAction.init(rawValue:)))
    }

    private func persistDisabledShortcuts() {
        guard !isPreview else { return }
        if disabledShortcuts.isEmpty {
            defaults.removeObject(forKey: "disabledShortcuts")
        } else {
            defaults.set(disabledShortcuts.map(\.rawValue).sorted(), forKey: "disabledShortcuts")
        }
    }

    // MARK: - Persistence

    private static func loadProfiles(defaults: UserDefaults, storage: CredentialStorage) -> (profiles: [APIProfile], keychainError: String?, retryable: Bool, keys: [Int: String]?) {
        // One read for every key — see Keychain for why that matters.
        let keys: [Int: String]
        let snapshot: [Int: String]?
        let keychainError: String?
        let retryable: Bool
        do {
            keys = try storage.load()
            snapshot = keys
            keychainError = nil
            retryable = false
        } catch {
            Log.keychain.error("keychain load failed: \(error.localizedDescription, privacy: .public)")
            keys = [:]
            // Corrupt data was read, but cannot be decoded. Preserve the existing
            // recovery contract: an explicit new key may replace that broken blob.
            snapshot = (error as? KeychainError) == .invalidData ? [:] : nil
            keychainError = error.localizedDescription
            retryable = Self.isRetryableKeychainFailure(error)
        }

        let profiles = (0...localProfileIndex).map { index -> APIProfile in
            var profile = APIProfile(
                baseURL: defaults.string(forKey: "baseURL.\(index)") ?? "",
                apiKey: keys[index] ?? "",
                model: defaults.string(forKey: "model.\(index)") ?? "",
                providerOrder: defaults.string(forKey: "providerOrder.\(index)") ?? "",
                outputProtocolPreference: loadOutputProtocolPreference(defaults: defaults, index: index)
            )
            if !keyApplies(to: profile, at: index, defaults: defaults) { profile.apiKey = "" }
            return profile
        }
        return (profiles, keychainError, retryable, snapshot)
    }

    /// A locked Keychain resolves itself on unlock, and a denied prompt can be granted on
    /// the next attempt; both are worth a retry button. Anything else (corrupt payload,
    /// unclassified OSStatus) would just fail the same way.
    private static func isRetryableKeychainFailure(_ error: Error) -> Bool {
        guard let keychainError = error as? KeychainError else { return false }
        switch keychainError {
        case .invalidData:
            return false
        case .readFailed(let status), .operationFailed(let status):
            return keychainError.isTemporary
                || status == errSecUserCanceled
                || status == errSecAuthFailed
                || status == errSecNotAvailable
        }
    }

    private func persistProfiles(previous: [APIProfile]) {
        guard !applyingLoadedKeys else { return }

        let preferencesChanged = profiles.count != previous.count
            || zip(profiles, previous).contains {
                $0.baseURL != $1.baseURL
                    || $0.model != $1.model
                    || $0.providerOrder != $1.providerOrder
                    || $0.outputProtocolPreference != $1.outputProtocolPreference
            }
        if preferencesChanged, !isPreview {
            pendingProfiles = profiles
            scheduleProfileSave()
        }

        let keysChanged = profiles.count != previous.count
            || zip(profiles, previous).contains { $0.apiKey != $1.apiKey }
        if keysChanged, credentialStorage != nil {
            // Empty means deletion only for a slot the user actually changed.
            if pendingKeychainKeys == nil { pendingKeychainKeys = [:] }
            for (offset, profile) in profiles.enumerated() {
                if !previous.indices.contains(offset) || previous[offset].apiKey != profile.apiKey {
                    if let loadedKeys, (loadedKeys[offset] ?? "") == profile.apiKey {
                        pendingKeychainKeys?.removeValue(forKey: offset)
                    } else {
                        pendingKeychainKeys?[offset] = profile.apiKey
                    }
                }
            }
            if pendingKeychainKeys?.isEmpty == true {
                pendingKeychainKeys = nil
            }
            scheduleKeychainSave()
        }
    }

    private func scheduleProfileSave() {
        guard let profiles = pendingProfiles else { return profileSave.cancel() }
        profileSave.schedule { [weak self] in self?.saveProfiles(profiles) }
    }

    private func saveProfiles(_ profiles: [APIProfile]) {
        Self.saveProfilePreferences(profiles, defaults: defaults)
        pendingProfiles = nil
    }

    /// Internal pure-UserDefaults seams keep profile persistence testable without reading
    /// the real Keychain or touching the user's normal defaults domain.
    static func loadOutputProtocolPreference(defaults: UserDefaults, index: Int) -> TranslationProtocolPreference {
        TranslationProtocolPreference(
            rawValue: defaults.string(forKey: "outputProtocolPreference.\(index)") ?? ""
        ) ?? .automatic
    }

    static func saveProfilePreferences(_ profiles: [APIProfile], defaults: UserDefaults) {
        for (index, profile) in profiles.enumerated() {
            defaults.set(profile.baseURL, forKey: "baseURL.\(index)")
            defaults.set(profile.model, forKey: "model.\(index)")
            defaults.set(profile.providerOrder, forKey: "providerOrder.\(index)")
            defaults.set(profile.outputProtocolPreference.rawValue, forKey: "outputProtocolPreference.\(index)")
        }
    }

    private func scheduleKeychainSave() {
        guard let keys = pendingKeychainKeys else { return keychainSave.cancel() }
        keychainSave.schedule { [weak self] in self?.saveKeychain(keys) }
    }

    private func saveKeychain(_ keys: [Int: String]) {
        guard let credentialStorage else { return }
        do {
            // A failed initial read leaves the snapshot unknown. Recover it before
            // merging edits, never replace unknown slots with empty UI fields.
            var merged = try loadedKeys ?? credentialStorage.load()
            for (slot, key) in keys {
                if key.isEmpty { merged.removeValue(forKey: slot) }
                else { merged[slot] = key }
            }
            try credentialStorage.save(merged)
            loadedKeys = merged
            pendingKeychainKeys = nil
            applyLoadedKeys(merged)
            keychainError = nil
            keychainErrorIsRetryable = false
            keychainSaveRevision &+= 1
        } catch {
            keychainError = error.localizedDescription
            keychainErrorIsRetryable = Self.isRetryableKeychainFailure(error)
            keychainFailureRevision &+= 1
            Log.keychain.error("keychain save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Recover an unknown snapshot or pending write on unlock, even when local
    /// translation already works. Normal previews have no credential storage.
    func reloadKeysIfMissing() {
        guard credentialStorage != nil, loadedKeys == nil || pendingKeychainKeys != nil else { return }
        retryLoadKeys()
    }

    /// Pending user edits must be saved before a successful read can clear the error.
    func retryLoadKeys() {
        guard let credentialStorage else { return }
        if let pendingKeychainKeys {
            keychainSave.cancel()
            saveKeychain(pendingKeychainKeys)
            return
        }
        let keys: [Int: String]
        do {
            keys = try credentialStorage.load()
        } catch {
            keychainError = error.localizedDescription
            keychainErrorIsRetryable = Self.isRetryableKeychainFailure(error)
            keychainFailureRevision &+= 1
            Log.keychain.error("keychain reload failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // The read went through: whatever the earlier failure was, it no longer
        // describes reality, and leaving the notice up would report a locked Keychain
        // to a user who has since unlocked it.
        keychainError = nil
        keychainErrorIsRetryable = false
        loadedKeys = keys
        applyLoadedKeys(keys)
    }

    private static func localServerKeyFlag(_ index: Int) -> String { "localServerKey.\(index)" }

    /// Whether the slot's stored key is meant for the address the slot has now. A slot on
    /// this Mac may still have the key of the remote service it used before, and that key
    /// must not be sent to whatever listens locally. Only one saved for it counts.
    private static func keyApplies(to profile: APIProfile, at index: Int, defaults: UserDefaults) -> Bool {
        profile.config.requiresAuth || defaults.bool(forKey: localServerKeyFlag(index))
    }

    private func applyLoadedKeys(_ keys: [Int: String]) {
        applyingLoadedKeys = true
        defer { applyingLoadedKeys = false }
        if jevAPIKey.isEmpty, let key = keys[Self.jevKeyIndex] { jevAPIKey = key }
        for (index, profile) in profiles.enumerated() {
            guard Self.keyApplies(to: profile, at: index, defaults: defaults) else { continue }
            if profile.apiKey.isEmpty, let key = keys[index], !key.isEmpty {
                profiles[index].apiKey = key
            }
        }
    }

    /// Flushes debounced profile and Keychain writes before the app exits.
    func flushPendingSaves() {
        profileSave.cancel()
        if let profiles = pendingProfiles {
            saveProfiles(profiles)
        }

        keychainSave.cancel()
        if let pendingKeychainKeys {
            saveKeychain(pendingKeychainKeys)
        }
    }

    /// Shuts the shared sound player down at app termination. Called from
    /// `applicationWillTerminate` after `flushPendingSaves` so the last-written
    /// preferences are already persisted when audio stops.
    func shutdownSound() {
        SoundPlayer.shared.destroy()
    }

    // MARK: - Editing

    func commitJevAPIKey(_ key: String) {
        jevAPIKey = key
        flushPendingSaves()
    }

    /// Saves a service page: the whole profile at once, the way it was tested. The
    /// endpoint it replaces and the one it saves both go into the history.
    func commitProfile(_ profile: APIProfile, at index: Int) {
        guard profiles.indices.contains(index) else { return }
        let previous = profiles[index]
        if !isPreview {
            defaults.set(!profile.config.requiresAuth && !profile.apiKey.isEmpty, forKey: Self.localServerKeyFlag(index))
        }
        profiles[index] = profile
        flushPendingSaves()
        guard index != Self.localProfileIndex else { return }
        recordEndpoint(previous.baseURL)
        recordEndpoint(profile.baseURL)
    }

    func clearEndpointHistory() {
        endpointHistory = []
    }

    private func recordEndpoint(_ baseURL: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = Self.endpointIdentity(trimmed)
        var history = endpointHistory.filter { Self.endpointIdentity($0) != key }
        history.insert(trimmed, at: 0)
        endpointHistory = Array(history.prefix(Self.endpointHistoryLimit))
    }

    /// Two spellings of one endpoint ("api.x.com/v1", "https://api.x.com/v1/") are one
    /// history entry.
    static func endpointIdentity(_ baseURL: String) -> String {
        var value = TranslationService.normalizedBaseURLString(baseURL).lowercased()
        if var components = URLComponents(string: value) {
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            let scheme = components.scheme
            if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
                components.port = nil
            }
            while components.path.hasSuffix("/") { components.path.removeLast() }
            if let normalized = components.string {
                value = normalized
            }
        }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    // MARK: - Resolution

    var fallbackIndex: Int { primaryIndex == 0 ? 1 : 0 }

    /// Saved configuration, explicit enablement and observed readiness are all required.
    var localAvailable: Bool { isSlotAvailable(Self.localProfileIndex) }

    func isSlotAvailable(_ index: Int) -> Bool {
        guard profiles.indices.contains(index), profiles[index].isUsable else { return false }
        return permitsRequest(to: profiles[index].config, slot: index)
    }

    /// Checked again at the request boundary: request snapshots retain their original
    /// configs, but cannot retain permission to use a service that was disabled.
    func permitsRequest(to config: APIConfig, slot: Int) -> Bool {
        if Self.isManagedEndpoint(config) { return localModelEnabled && localModelReady }
        // Any other server in the local slot (Ollama, LM Studio) is run by the user, so
        // there is no readiness to observe: the switch alone decides.
        return slot != Self.localProfileIndex || localModelEnabled
    }

    /// The address of the llama-server Tusi starts and stops itself.
    private static func isManagedEndpoint(_ config: APIConfig) -> Bool {
        let url = URL(string: TranslationService.normalizedBaseURLString(config.baseURL))
        return TranslationService.isLoopback(config.displayHost) && url?.port == 8080
    }

    /// Whether the local slot uses that server, which is also what an unset address means.
    var localServiceIsManaged: Bool {
        let config = profiles[Self.localProfileIndex].config
        return config.displayHost.isEmpty || Self.isManagedEndpoint(config)
    }

    /// Whether either online slot is filled in.
    var onlineAvailable: Bool { isSlotAvailable(0) || isSlotAvailable(1) }

    /// Whether there is any usable slot at all, the local one included.
    var isConfigured: Bool { !route.isEmpty }

    /// Whether the user still has to set something up. A local model that is merely still
    /// loading is configured, even though the route is empty until it is ready.
    var needsSetup: Bool {
        !isConfigured && !(localModelEnabled && profiles[Self.localProfileIndex].isUsable)
    }

    /// Whether "同时请求" is a real choice right now: both online slots filled in. A
    /// loopback URL in either slot is fine — it is usually a local proxy to a remote
    /// model. The local model has its own tier and is never raced.
    var concurrentAvailable: Bool {
        profiles[0].isUsable && profiles[1].isUsable
    }

    /// Whether the start-tier choice is a real choice: both tiers have to exist for
    /// picking between them to mean anything.
    var startChoiceAvailable: Bool { localAvailable && onlineAvailable }

    /// The single online stage, or nil when no online slot is usable. A half-filled
    /// backup collapses this to one slot rather than breaking a working primary.
    private var onlineStage: RouteStage? {
        let ordered = [primaryIndex, fallbackIndex].filter { isSlotAvailable($0) }
        guard let sole = ordered.first else { return nil }
        guard ordered.count == 2 else {
            return RouteStage(tier: .online, slots: [sole], strategy: .single)
        }
        return RouteStage(
            tier: .online,
            slots: ordered,
            strategy: (onlineStrategy == .concurrent && concurrentAvailable) ? .concurrent : .failover
        )
    }

    /// The stages this translation may pass through, in order. Everything the engine
    /// needs to know about routing is here: which slots, in what order, under what
    /// strategy, at which tier — so `translate()` never branches on preferences.
    ///
    /// A `.local` start with no usable local slot is not an error state to report; the
    /// route simply begins online, exactly as it would if the preference were unset.
    var route: TranslationRoute {
        var stages: [RouteStage] = []
        if localAvailable, routeStart == .local || !onlineAvailable {
            stages.append(RouteStage(tier: .local, slots: [Self.localProfileIndex], strategy: .single))
        }
        if let onlineStage {
            stages.append(onlineStage)
        }
        return TranslationRoute(stages: stages)
    }

    /// Resolves a slot index to the config the engine should send.
    func config(for slot: Int) -> APIConfig {
        profiles[profiles.indices.contains(slot) ? slot : 0].config
    }

    /// A slot's display name: the provider's short name ("deepseek") rather than the
    /// full host, shortened further when it would crowd a one-line row.
    func label(for index: Int) -> String {
        let host = profiles[index].config.displayHost
        guard !host.isEmpty else { return L("未配置") }
        let short = Self.shortHostName(host)
        guard short.count > 16 else { return short }
        return short.prefix(9) + "…" + short.suffix(6)
    }

    /// Strips the common "api."/"www." subdomain and the trailing TLD from a host,
    /// leaving just the brand: "api.deepseek.com" → "deepseek",
    /// "openrouter.ai" → "openrouter". IPs and single-label hosts (localhost, a bare
    /// LAN address) have no such structure and are returned unchanged.
    static func shortHostName(_ host: String) -> String {
        var parts = host.split(separator: ".").map(String.init)
        guard parts.count > 1, !parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else {
            return host
        }
        let genericPrefixes: Set<String> = ["api", "www", "app"]
        if parts.count > 2, let first = parts.first, genericPrefixes.contains(first.lowercased()) {
            parts.removeFirst()
        }
        if parts.count > 1 {
            parts.removeLast()
        }
        return parts.joined(separator: ".")
    }
}
