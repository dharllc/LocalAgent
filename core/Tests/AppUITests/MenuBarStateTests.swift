import AppCore
import Foundation
import Testing

@testable import AppUI

@MainActor
@Suite("The menu-bar icon's state", .hangBackstop)
struct MenuBarStateTests {
    let harness = Harness()

    private var menuBar: MenuBarState { harness.session.menuBar }

    @Test("The icon follows the setting, and dragging it out of the menu bar turns the setting off")
    func followsTheIconSetting() async {
        let menuBar = menuBar
        #expect(menuBar.showsIcon)

        harness.preferences.showMenuBarIcon = false
        await eventually { !menuBar.showsIcon }
        harness.preferences.showMenuBarIcon = true
        await eventually { menuBar.showsIcon }

        // The system reporting what is already so changes nothing and publishes nothing.
        var changes = 0
        let watching = menuBar.objectWillChange.sink { changes += 1 }
        menuBar.iconWasInserted(true)
        #expect(changes == 0)

        menuBar.iconWasInserted(false)
        #expect(changes == 1)
        #expect(!menuBar.showsIcon)
        #expect(!harness.preferences.showMenuBarIcon)
        #expect(Preferences(defaults: harness.defaults).showMenuBarIcon == false)
        watching.cancel()
    }

    @Test("An icon hidden in Settings is hidden from launch")
    func hiddenAtLaunch() {
        harness.preferences.showMenuBarIcon = false
        let relaunched = AppSession(environment: harness.environment, pasteboard: harness.pasteboard)
        #expect(!relaunched.menuBar.showsIcon)
    }
}
