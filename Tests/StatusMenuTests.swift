import AppKit
import Carbon.HIToolbox
import ModaHotKey
import Testing
@testable import modaShot

struct StatusMenuTests {
    @Test @MainActor func shortcutsUseNativeColumn() throws {
        _ = NSApplication.shared
        let suite = "modaShot.menu." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = Studio(defaults: defaults)
        let menu = NSMenu()
        studio.menuNeedsUpdate(menu)
        for key in [Shortcut.screenshot, .window, .display, .scroll, .captureText, .pinArea, .gif, .movie] {
            let item = try #require(menu.item(withTitle: key.title))
            #expect(item.keyEquivalent == key.standard?.name.lowercased())
            #expect(item.keyEquivalentModifierMask == [.control, .shift])
        }

        studio.keys.assign(KeyCombo(keyCode: kVK_ANSI_Y, modifiers: [.shift, .command]), to: .scroll)
        studio.keys.assign(nil, to: .gif)
        studio.keys.assign(KeyCombo(keyCode: kVK_F12, modifiers: []), to: .multiArea)
        studio.keys.assign(KeyCombo(keyCode: kVK_Space, modifiers: [.control, .option]), to: .quickCopy)
        studio.keys.assign(KeyCombo(keyCode: kVK_LeftArrow, modifiers: [.option]), to: .quickEdit)
        studio.menuNeedsUpdate(menu)

        let scroll = try #require(menu.item(withTitle: Shortcut.scroll.title))
        #expect(scroll.keyEquivalent == "y")
        #expect(scroll.keyEquivalentModifierMask == [.shift, .command])
        #expect(menu.item(withTitle: Shortcut.gif.title)?.keyEquivalent == "")
        let more = try #require(menu.item(withTitle: tr("更多捕捉"))?.submenu)
        let multi = try #require(more.item(withTitle: Shortcut.multiArea.title))
        #expect(multi.keyEquivalent == String(NSEvent.SpecialKey.f12.unicodeScalar))
        #expect(multi.keyEquivalentModifierMask.isEmpty)
        let plans = try #require(more.item(withTitle: tr("捕捉方案"))?.submenu)
        let copy = try #require(plans.item(withTitle: Shortcut.quickCopy.title))
        #expect(copy.keyEquivalent == " ")
        #expect(copy.keyEquivalentModifierMask == [.control, .option])
        #expect(plans.item(withTitle: Shortcut.quickEdit.title)?.keyEquivalent == String(NSEvent.SpecialKey.leftArrow.unicodeScalar))
    }
}
