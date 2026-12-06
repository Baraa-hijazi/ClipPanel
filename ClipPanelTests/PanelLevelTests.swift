//
//  PanelLevelTests.swift
//  ClipPanelTests
//
//  The panel must float above anything another app leaves on screen. The bug this pins down:
//  Chrome's password dropdown (a window at kCGScreenSaverWindowLevel - 1) drew over the panel while
//  the panel sat at .floating.
//

import AppKit
import Testing

@testable import ClipPanel

@Suite("Panel window level")
@MainActor
struct PanelLevelTests {
    @Test("The panel sits above Chrome's security-surface popups")
    func aboveChromeSecuritySurface() {
        let chromeSecuritySurface = Int(CGWindowLevelForKey(.screenSaverWindow)) - 1
        #expect(PanelWindow.highestKnownForeignPopupLevel == chromeSecuritySurface)
        #expect(PanelWindow.panelLevel.rawValue > chromeSecuritySurface)
    }

    @Test("The panel sits above ordinary popup menus and floating windows too")
    func aboveMenusAndFloatingWindows() {
        #expect(PanelWindow.panelLevel.rawValue > NSWindow.Level.popUpMenu.rawValue)
        #expect(PanelWindow.panelLevel.rawValue > NSWindow.Level.floating.rawValue)
    }

    @Test("The panel stays below the level the system reserves for the lock screen shield")
    func belowTheShield() {
        #expect(PanelWindow.panelLevel.rawValue < Int(CGShieldingWindowLevel()))
    }
}
