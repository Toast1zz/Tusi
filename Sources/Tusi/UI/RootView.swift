import SwiftUI

/// The translator's natural height, reported in parts — the content above the bottom bar
/// and the bar itself — and summed, so both land in one preference delivery.
struct PanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

/// The shortcuts page's natural height. Its own key, so a page still on screen during a
/// push can never add its height to the translator's.
struct ShortcutsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Which of the four pages is on screen. A single value, rather than the booleans
/// it is derived from, so one `.motion(.page, value:)` drives the whole push — the
/// slide, the panel height, and every fade inside both pages — on one timeline.
enum Page: Hashable {
    case translator
    case settings
    case shortcuts
    case serviceDetail
}

struct RootView: View {
    @EnvironmentObject private var engine: TranslationEngine
    @EnvironmentObject private var panelState: PanelState

    let onHeightChange: (CGFloat) -> Void

    private var activePage: Page {
        guard panelState.showSettings else { return .translator }
        if panelState.showShortcuts { return .shortcuts }
        return panelState.showServiceDetail ? .serviceDetail : .settings
    }

    var body: some View {
        ZStack(alignment: .top) {
            if panelState.showSettings {
                settingsPages.transition(push(from: .trailing))
            } else {
                TranslatorView().transition(push(from: .leading))
            }
        }
        .frame(width: panelState.panelWidth, alignment: .top)
        // One value for the whole push: `activePage` is the thing the user actually
        // changed, and one modifier on it means one timeline.
        .motion(.page, value: activePage)
        // Each page reports its own height through its own key, and only the page on
        // screen is listened to.
        .onPreferenceChange(PanelHeightKey.self) { height in
            guard height > 0, activePage == .translator else { return }
            HeightTrace.log("content \(height)")
            onHeightChange(height)
        }
        .onPreferenceChange(ShortcutsHeightKey.self) { height in
            guard height > 0, activePage == .shortcuts else { return }
            HeightTrace.log("shortcuts \(height)")
            onHeightChange(height)
        }
        .onPreferenceChange(ServiceDetailHeightKey.self) { height in
            guard height > 0, activePage == .serviceDetail else { return }
            HeightTrace.log("service detail destination \(height)")
            onHeightChange(height)
        }
        .onPreferenceChange(SettingsDesiredHeightKey.self) { height in
            guard height > 0, activePage == .settings else { return }
            HeightTrace.log("settings destination \(height)")
            onHeightChange(height)
        }
        // Undoing a history deletion lasts exactly as long as history is on screen: it ends
        // when history closes or Settings opens, never on a timer. Clear History is the one
        // exception — it closes history itself, and its undo follows to the translator.
        .onChange(of: panelState.showHistory) { _, showing in
            if !showing { engine.historyClosed() }
        }
        .onChange(of: panelState.showSettings) { _, showing in
            if showing {
                engine.discardHistoryUndo()
            } else {
                engine.retranslateIfConfigurationChanged()
            }
        }
        // No background or corner radius here: PanelContainerView draws them from the
        // window's bounds.
    }

    /// Settings and the pages below it, as a stack of their own. Each page has one side it
    /// lives on, and Settings needs two: right of the translator, left of its own subpages.
    /// Nesting gives it both — entering and leaving Settings moves this whole stack, and
    /// moving inside it uses the inner transitions — so forward is always leftwards and
    /// back always rightwards, at every level.
    private var settingsPages: some View {
        ZStack(alignment: .top) {
            if panelState.showShortcuts {
                ShortcutsView().transition(push(from: .trailing))
            } else if panelState.showServiceDetail {
                SettingsView(mode: .service).transition(push(from: .trailing))
            } else {
                SettingsView().transition(push(from: .leading))
            }
        }
    }

    /// A page that comes from `edge` and leaves towards it. Leaving, it travels half as far
    /// and fades early while the page arriving travels the full distance, so the incoming
    /// page reads as the one actually "doing" the transition.
    ///
    /// The page arriving does not fade in. Under a group opacity `.secondary` text loses its
    /// vibrancy, so a fading page stayed dim until the push ended and then lit up at once.
    private func push(from edge: Edge) -> AnyTransition {
        let travel = panelState.panelWidth / 2 * (edge == .leading ? -1 : 1)
        return .asymmetric(
            insertion: .move(edge: edge),
            removal: .modifier(active: LeavingPage(progress: 1, travel: travel),
                               identity: LeavingPage(progress: 0, travel: travel))
        )
    }
}

/// A page on its way out, gone from sight at the halfway mark: the panel is translucent, so
/// for as long as both pages are visible their text overlaps.
private struct LeavingPage: ViewModifier, Animatable {
    var progress: CGFloat
    let travel: CGFloat

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.offset(x: travel * progress).opacity(1 - min(1, progress * 2))
    }
}
