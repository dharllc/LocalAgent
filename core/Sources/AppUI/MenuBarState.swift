import Combine
import Foundation
import Observation

/// Keeps the native status item in sync with the menu-bar preference in General.
@MainActor
final class MenuBarState: ObservableObject {
    /// Whether the icon is in the menu bar: the preference, as Settings last left it.
    @Published private(set) var showsIcon: Bool

    private let preferences: Preferences

    init(preferences: Preferences) {
        self.preferences = preferences
        showsIcon = preferences.showMenuBarIcon
        follow()
    }

    /// The system put the icon in the menu bar or took it out: the second happens when the
    /// user drags it out, and turns the preference off. The system may also report what is
    /// already so; publishing that would rebuild the status item for nothing, so an unchanged
    /// value is dropped here.
    func iconWasInserted(_ isInserted: Bool) {
        guard isInserted != showsIcon else { return }
        showsIcon = isInserted
        preferences.showMenuBarIcon = isInserted
    }

    /// Takes the current preference and waits for the next change, which starts this again.
    private func follow() {
        let shown = withObservationTracking {
            preferences.showMenuBarIcon
        } onChange: { [weak self] in
            // Called before the value changes; read it once it has.
            Task { @MainActor in self?.follow() }
        }
        if showsIcon != shown {
            showsIcon = shown
        }
    }
}
