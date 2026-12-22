import AppKit
import SwiftUI
import XCTest
@testable import Tusi

/// Behavior fixed by the audit of 2026-12-22, outside the network layer (see
/// `ProviderCompatibilityTests` for that).
@MainActor
final class AuditFixes20261222Tests: IsolatedPersistenceTestCase {
    private var requests = 0

    private func configuredSettings() -> SettingsStore {
        let settings = isolatedSettings()
        settings.profiles[0] = APIProfile(baseURL: "https://example.com/v1", apiKey: "k", model: "m")
        return settings
    }

    /// An engine whose service answers with `pieces` and then, if asked, never finishes.
    private func engine(_ settings: SettingsStore, pieces: [String] = [], hangs: Bool = false) -> TranslationEngine {
        TranslationEngine(settings: settings, storage: testStorage, stream: { [weak self] _, _, _, _, _ in
            self?.requests += 1
            return AsyncThrowingStream { continuation in
                pieces.forEach { continuation.yield($0) }
                if !hangs { continuation.finish() }
            }
        })
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - Engine

    func testReturnWhileTranslatingDoesNotSendTheSameTextAgain() async throws {
        let engine = engine(configuredSettings(), hangs: true)
        engine.input = "你好"
        engine.submit()
        try await wait("first request") { requests == 1 }
        engine.submit()
        engine.submit()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(engine.isTranslating)
    }

    func testReturnWhileTranslatingAppliesAChangedInstruction() async throws {
        let settings = configuredSettings()
        let engine = engine(settings, hangs: true)
        engine.input = "你好"
        engine.submit()
        try await wait("first request") { requests == 1 }
        settings.extraInstruction = "Be brief."
        engine.submit()
        try await wait("request with the new instruction") { requests == 2 }
    }

    /// Stopping before anything arrived used to keep the request, so the next tone
    /// change sent the text the user had just stopped.
    func testAStoppedTranslationDoesNotRestartOnAToneOrInstructionChange() async throws {
        let settings = configuredSettings()
        settings.tone = .standard
        let engine = engine(settings, hangs: true)
        engine.input = "你好"
        engine.submit()
        try await wait("first request") { requests == 1 }
        engine.cancelTranslation()
        settings.tone = .formal
        settings.extraInstruction = "Be brief."
        engine.retranslateIfConfigurationChanged()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(engine.state, .idle)
    }

    func testFirstTapOnDirectionWorksAfterRestoringAFlippedRecord() async throws {
        let engine = engine(configuredSettings(), pieces: ["結果"])
        engine.input = "会议记录"
        engine.flipDirection()
        XCTAssertTrue(engine.target.isChinese)
        engine.submit()
        try await wait("recorded") { engine.history.count == 1 && engine.state == .done }
        let record = engine.history[0]

        engine.input = ""
        engine.restoreHistory(record)
        XCTAssertTrue(engine.target.isChinese)
        engine.flipDirection()
        XCTAssertTrue(engine.target.isEnglish)
    }

    // MARK: - Direction

    func testChineseWithAFewKanaOrHangulIsStillChinese() {
        for text in ["这家店叫优の良品，零食很好吃", "日语里的「ありがとう」是谢谢的意思，发音不难",
                     "他说안녕是你好的意思", "(´・ω・`)今天好累啊", "这个PR里的コメント要不要删掉？"] {
            XCTAssertTrue(LanguageDetector.detect(text).source.isChinese, text)
        }
    }

    func testJapaneseWithASingleKanaIsStillJapanese() {
        for text in ["東京都知事選挙の結果", "第三四半期決算説明会資料の送付", "首相、衆院解散を表明", "使用上の注意"] {
            XCTAssertTrue(LanguageDetector.detect(text).source.isJapanese, text)
        }
    }

    func testEnglishAboutAKoreanWordIsEnglish() {
        XCTAssertTrue(LanguageDetector.detect("The word 안녕 means hello in Korean").source.isEnglish)
        XCTAssertTrue(LanguageDetector.detect("이 PR은 rebase가 필요합니다").source.isKorean)
    }

    // MARK: - Quotes

    func testInchesFeetAndHTMLAttributesKeepStraightQuotes() {
        for text in ["A 6\" pipe and a 27\" display.", "He is 6'2\" tall.",
                     "Click <a href=\"https://example.com\" title='x'>here</a>."] {
            XCTAssertEqual(SmartQuotes.apply(to: text), text)
        }
        XCTAssertEqual(SmartQuotes.apply(to: "The \"iPhone 6\" and <b>\"Pro\"</b>, 1 < 2 \"ok\" > 0"),
                       "The “iPhone 6” and <b>“Pro”</b>, 1 < 2 “ok” > 0")
        XCTAssertEqual(SmartQuotes.apply(to: "版本3\"稳定版\""), "版本3“稳定版”")
    }

    // MARK: - Settings

    /// A real (non-preview) store on throwaway defaults, with `keys` as its Keychain.
    private func store(_ defaults: UserDefaults, keys: KeychainStub = KeychainStub()) -> SettingsStore {
        SettingsStore(preview: false, credentialStorage: CredentialStorage(load: { keys.value }, save: { keys.value = $0 }),
                      defaultsOverride: defaults)
    }

    private func scratchDefaults() -> UserDefaults {
        let suite = "com.tusi.test.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testDamagedShortcutPreferenceFallsBackInsteadOfCrashing() {
        let defaults = scratchDefaults()
        defaults.set("⌘C", forKey: "shortcut.copy.display")
        defaults.set(70_000, forKey: "shortcut.copy.keyCode")
        defaults.set("⌘Y", forKey: "shortcut.history.display")
        defaults.set(16, forKey: "shortcut.history.keyCode")
        defaults.set(-1, forKey: "shortcut.history.modifiers")
        let settings = store(defaults)
        XCTAssertEqual(settings.shortcut(.copy), ShortcutAction.copy.defaultCombo)
        XCTAssertEqual(settings.shortcut(.history), ShortcutAction.history.defaultCombo)
    }

    func testRemoteKeyDoesNotFollowTheAddressToALocalServer() {
        let stored = APIProfile(baseURL: "https://api.example.com/v1", apiKey: "remote", model: "m")
        var draft = ProfileDraft(stored)
        draft.edited.baseURL = "http://localhost:3000/v1"
        XCTAssertEqual(draft.resolved(over: stored).apiKey, "")
        draft.edited.apiKey = "local"
        XCTAssertEqual(draft.resolved(over: stored).apiKey, "local")
        draft.edited = stored
        draft.edited.baseURL = "https://other.example.com/v1"
        XCTAssertEqual(draft.resolved(over: stored).apiKey, "remote")
    }

    /// Earlier versions kept a slot's remote key in the Keychain when the slot moved to a
    /// local server, and never sent it. It must stay unsent; a key saved for the local
    /// server must survive a relaunch.
    func testLocalServerUsesOnlyAKeySavedForIt() {
        let defaults = scratchDefaults(), keychain = KeychainStub([0: "remote"])
        defaults.set("http://localhost:3000/v1", forKey: "baseURL.0")
        defaults.set("m", forKey: "model.0")
        let first = store(defaults, keys: keychain)
        XCTAssertEqual(first.profiles[0].apiKey, "")
        first.retryLoadKeys()
        XCTAssertEqual(first.profiles[0].apiKey, "")

        var profile = first.profiles[0]
        profile.apiKey = "local"
        first.commitProfile(profile, at: 0)
        XCTAssertEqual(store(defaults, keys: keychain).profiles[0].apiKey, "local")
    }

    func testLaunchAtLoginFollowsSystemSettingsWithoutRegistering() {
        let settings = isolatedSettings()
        let before = settings.launchAtLogin
        settings.refreshLaunchAtLogin(enabled: !before)
        XCTAssertEqual(settings.launchAtLogin, !before)
        XCTAssertNil(settings.launchAtLoginError)
    }

    // MARK: - Local slot on another server

    private func manager(plist: URL? = nil) -> LocalModelManager {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).plist")
        return LocalModelManager(service: LocalModelService(plistURL: plist ?? missing, runtime: IdleRuntime()))
    }

    func testOllamaInTheLocalSlotWorksWithoutAManagedServer() async throws {
        let settings = store(scratchDefaults())
        settings.profiles[SettingsStore.localProfileIndex] =
            APIProfile(baseURL: "http://127.0.0.1:11434/v1", model: "qwen3:8b")
        let manager = manager()
        manager.setEnabled(true, settings: settings)
        try await wait("settled") { !manager.isSwitching }
        await manager.refresh(settings: settings)
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.state, .external)
        XCTAssertEqual(settings.route.stages.map(\.tier), [.local])
        XCTAssertEqual(settings.profiles[SettingsStore.localProfileIndex].model, "qwen3:8b")

        manager.setEnabled(false, settings: settings)
        XCTAssertTrue(settings.route.isEmpty)
        XCTAssertEqual(manager.state, .disabled)
    }

    func testManagedAddressWithoutAManagedServerStillReportsIt() async throws {
        let settings = store(scratchDefaults())
        let manager = manager()
        manager.setEnabled(true, settings: settings)
        try await wait("settled") { !manager.isSwitching }
        XCTAssertEqual(manager.state, .failed)
        XCTAssertNotNil(manager.error)

        // Entering another server's address under Advanced is the way out.
        settings.commitProfile(APIProfile(baseURL: "http://127.0.0.1:1234/v1", model: "m"),
                               at: SettingsStore.localProfileIndex)
        manager.endpointSaved(settings: settings)
        XCTAssertEqual(manager.state, .external)
        XCTAssertNil(manager.error)
        XCTAssertTrue(settings.localAvailable)
    }

    func testLoadingLocalModelDoesNotCountAsMissingSetup() {
        let settings = isolatedSettings()
        settings.profiles = settings.profiles.map { _ in APIProfile() }
        XCTAssertTrue(settings.needsSetup)
        settings.profiles[SettingsStore.localProfileIndex] = APIProfile(baseURL: "http://127.0.0.1:8080/v1", model: "a.gguf")
        settings.setLocalModelEnabled(true)
        XCTAssertFalse(settings.isConfigured)
        XCTAssertFalse(settings.needsSetup)
    }

    // MARK: - Jev and updates

    func testToneJudgementSendsAnExcerptAndACleanKey() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { MockURLProtocol.handler = nil; session.invalidateAndCancel() }
        var length = 0, authorization: String?
        MockURLProtocol.handler = { request in
            authorization = request.value(forHTTPHeaderField: "Authorization")
            length = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? request.httpBody?.count ?? 0
            if length == 0, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { length += count }
            }
            let body = #"{"answers":{"tone":{"choice":"formal","probabilities":{"formal":0.9,"standard":0.1}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let tone = try await JevToneService.classify(text: String(repeating: "a", count: 20_000), key: " key\n", session: session)
        XCTAssertEqual(tone, .formal)
        XCTAssertEqual(authorization, "Bearer key")
        XCTAssertGreaterThan(length, 1_000)
        XCTAssertLessThan(length, 5_000)
    }

    func testAStampFromAWrongClockDoesNotStopUpdateChecks() {
        let defaults = scratchDefaults()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockURLProtocol.handler = nil }
        let checker = UpdateChecker(session: URLSession(configuration: configuration), defaults: defaults)
        defaults.set(Date().addingTimeInterval(-3600), forKey: "lastUpdateCheck")
        checker.check(manual: false)
        XCTAssertEqual(checker.state, .idle, "Checked an hour ago")
        defaults.set(Date().addingTimeInterval(400 * 86_400), forKey: "lastUpdateCheck")
        checker.check(manual: false)
        XCTAssertEqual(checker.state, .checking)
    }

    // MARK: - Tone selector

    private final class ToneModel: ObservableObject { @Published var tone = Tone.standard }
    private struct ToneHost: View {
        @ObservedObject var model: ToneModel
        var body: some View { ToneSelector(tone: $model.tone) }
    }

    /// Two pills at once is what flashed: the new one appeared in place while the old one
    /// was still sliding towards it. One pill moves, so the glass on screen never doubles.
    func testChangingToneMovesOnePillInsteadOfShowingTwo() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Glass pill") }
        let model = ToneModel()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 260, height: 60), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ToneHost(model: model))
        window.orderFrontRegardless()
        defer { window.close() }
        func glassLayers() -> Int {
            func count(_ layer: CALayer) -> Int {
                (String(describing: type(of: layer)).contains("Backdrop") ? 1 : 0)
                    + (layer.sublayers ?? []).reduce(0) { $0 + count($1) }
            }
            return window.contentView?.layer.map(count) ?? 0
        }
        try await Task.sleep(for: .milliseconds(300))
        let atRest = glassLayers()
        XCTAssertGreaterThan(atRest, 0, "The pill must be glass, or this test sees nothing")
        for tone in [Tone.casual, .automatic, .standard] {
            model.tone = tone
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(10))
                XCTAssertEqual(glassLayers(), atRest, "\(tone)")
            }
        }
    }

    // MARK: - Shortcuts and the panel

    func testEveryTypingKeyNeedsConfirmation() {
        let shift = NSEvent.ModifierFlags.shift.rawValue
        func asks(_ characters: String, _ modifiers: UInt = 0) -> Bool {
            PanelController.needsBareKeyConfirmation(action: .copy, modifiers: modifiers, characters: characters)
        }
        for key in [" ", ",", "/", "é", "\u{7F}", "\u{F728}"] { XCTAssertTrue(asks(key), key.debugDescription) }
        XCTAssertTrue(asks("a", shift))
        for key in ["\r", "\t", "\u{1B}", "\u{F700}", "\u{F704}", "\u{F729}"] { XCTAssertFalse(asks(key), key.debugDescription) }
        XCTAssertFalse(asks("\r", shift))
        XCTAssertFalse(asks("a", NSEvent.ModifierFlags([.shift, .command]).rawValue))
    }

    private func panel(_ body: (PanelController, PanelState, NSWindow) async throws -> Void) async throws {
        let settings = configuredSettings(), state = PanelState()
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let controller = PanelController(engine: engine(settings), settings: settings, panelState: state,
                                         updateChecker: UpdateChecker(preview: true), statusItem: nil)
        state.pinned = true
        controller.show()
        defer { controller.hide() }
        let window = try XCTUnwrap(NSApp.windows.first { $0 is FloatingPanel && !before.contains(ObjectIdentifier($0)) })
        try await Task.sleep(for: .milliseconds(400))
        try await body(controller, state, window)
    }

    func testShowingAVisiblePanelLeavesItWhereItIs() async throws {
        try await panel { controller, _, window in
            window.setFrameOrigin(NSPoint(x: window.frame.minX - 120, y: window.frame.minY - 90))
            let moved = window.frame.origin
            controller.show()
            XCTAssertEqual(window.frame.origin, moved)
            XCTAssertEqual(window.alphaValue, 1)
        }
    }

    func testHotkeyFocusesAPinnedPanelThatIsNotKey() async throws {
        try await panel { controller, _, window in
            let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60), styleMask: [.titled],
                                 backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            other.makeKeyAndOrderFront(nil)
            defer { other.close() }
            XCTAssertFalse(window.isKeyWindow)
            controller.summon()
            XCTAssertTrue(controller.isVisible)
        }
    }
}

private final class KeychainStub: @unchecked Sendable {
    var value: [Int: String]
    init(_ value: [Int: String] = [:]) { self.value = value }
}

private struct IdleRuntime: LocalModelRuntime {
    func run(_ arguments: [String]) async throws -> (code: Int32, output: String) { (0, "") }
    func activeModel() async throws -> String { throw LocalModelError.message("offline") }
    func isProcessRunning(_ pid: Int32) async -> Bool { false }
}
