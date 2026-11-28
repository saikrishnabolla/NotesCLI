import AppKit
import Foundation
import XCTest
@testable import notescli

final class PermissionGuideTests: XCTestCase {
    private let app = URL(fileURLWithPath: "/tmp/Example User/Applications/Notes CLI.app")

    func testAcceptedDropAdvancesButCancelledDropDoesNot() {
        XCTAssertEqual(PermissionStripStep.addApp.afterDrop([]), .addApp)
        XCTAssertEqual(PermissionStripStep.addApp.afterDrop(.copy), .enableAccess)
        XCTAssertEqual(PermissionStripStep.enableAccess.afterDrop([]), .enableAccess)
    }

    func testCompactGuideActionsAndInstructions() {
        let app = self.app
        MainActor.assumeIsolated {
            let view = PermissionStripContent(app: app)
            var revealed: URL?
            var dismissed = false
            view.onReveal = { revealed = $0 }
            view.onDismiss = { dismissed = true }
            let buttons = view.subviews.compactMap { $0 as? NSButton }
            let reveal = buttons.first { $0.title == "Show in Finder" }
            let skip = buttons.first { $0.title == "Already added?" }
            let dismiss = buttons.first { $0.accessibilityLabel() == "Dismiss" }
            @MainActor func checkLayout() {
                view.setFrameSize(view.preferredSize)
                view.layoutSubtreeIfNeeded()
                let labels = view.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
                XCTAssertEqual(labels.map(\.stringValue), [view.step.instruction])
                for label in labels {
                    XCTAssertTrue(view.bounds.contains(label.frame))
                    XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width, label.stringValue)
                }
                for button in [skip, reveal].compactMap({ $0 }).filter({ !$0.isHidden }) {
                    XCTAssertTrue(view.bounds.contains(button.frame), button.title)
                    XCTAssertGreaterThanOrEqual(button.frame.width, button.intrinsicContentSize.width, button.title)
                    XCTAssertFalse(labels.contains { $0.frame.intersects(button.frame) }, button.title)
                }
                if let skip, let reveal, !skip.isHidden, !reveal.isHidden {
                    XCTAssertLessThan(skip.frame.maxX, reveal.frame.minX)
                    if let dismiss { XCTAssertLessThan(reveal.frame.maxX, dismiss.frame.minX) }
                }
            }

            XCTAssertEqual(view.step, .addApp)
            checkLayout()
            reveal?.performClick(nil)
            XCTAssertEqual(revealed, app)
            XCTAssertEqual(view.step, .addApp)
            skip?.performClick(nil)
            XCTAssertEqual(view.step, .enableAccess)
            XCTAssertEqual(reveal?.isHidden, true)
            XCTAssertEqual(skip?.isHidden, true)
            XCTAssertFalse(dismissed, "The next instruction is not a successful permission check")
            checkLayout()
            dismiss?.performClick(nil)
            XCTAssertTrue(dismissed)
        }
    }

    func testAccessibilityStripShowsPlusFallbackAndContinue() throws {
        let app = self.app
        try MainActor.assumeIsolated {
            let view = PermissionStripContent(app: app, mode: .accessibility)
            let buttons = view.subviews.compactMap { $0 as? NSButton }
            let label = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first)
            let alreadyAdded = try XCTUnwrap(buttons.first { $0.title == "Already added?" })
            let proceed = try XCTUnwrap(buttons.first { $0.title == "Continue" })
            var continuations = 0
            view.onContinue = { continuations += 1 }
            XCTAssertTrue(label.stringValue.contains("or use +"))
            XCTAssertFalse(proceed.isHidden)
            view.setFrameSize(view.preferredSize)
            view.layoutSubtreeIfNeeded()
            for button in buttons where !button.isHidden && button.accessibilityLabel() != "Dismiss" {
                let textWidth = (button.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
                XCTAssertGreaterThanOrEqual(button.frame.width, textWidth + 24, button.title)
                XCTAssertFalse(label.frame.intersects(button.frame), button.title)
            }
            proceed.performClick(nil)
            XCTAssertEqual(continuations, 1)
            alreadyAdded.performClick(nil)
            view.setFrameSize(view.preferredSize)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(label.stringValue, "Turn on Notes CLI, then continue")
            XCTAssertFalse(proceed.isHidden)
            XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width)
            XCTAssertGreaterThanOrEqual(proceed.frame.width, proceed.intrinsicContentSize.width)
            XCTAssertFalse(label.frame.intersects(proceed.frame))
            proceed.performClick(nil)
            XCTAssertEqual(continuations, 2)
        }
    }

    func testAccessibilityStripRendersInBothStates() throws {
        let env = ProcessInfo.processInfo.environment
        let output = env["NOTESCLI_STRIP_SCREENSHOT_DIR"]
        let appURL = env["NOTESCLI_STRIP_SCREENSHOT_APP"].map { URL(fileURLWithPath: $0) } ?? app
        try MainActor.assumeIsolated {
            _ = NSApplication.shared
            let view = PermissionStripContent(app: appURL, mode: .accessibility)
            let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = view

            @MainActor func capture(_ name: String) throws {
                window.setContentSize(view.preferredSize)
                view.setFrameSize(view.preferredSize)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                if let output { try data.write(to: URL(fileURLWithPath: output).appendingPathComponent(name)) }
            }

            try capture("Accessibility-add.png")
            let added = try XCTUnwrap(view.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Already added?" })
            added.performClick(nil)
            try capture("Accessibility-continue.png")
        }
    }

    func testOnlyLocalInteractiveCommandsShowPermissionGuide() {
        func allowed(json: Bool = false, input: Bool = true, output: Bool = true,
                     environment: [String: String] = [:]) -> Bool {
            OnboardingInteraction.canShowPermissionGuide(json: json, stdinIsTTY: input,
                                                          stdoutIsTTY: output, environment: environment)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(json: true))
        XCTAssertFalse(allowed(input: false))
        XCTAssertFalse(allowed(output: false))
        XCTAssertFalse(allowed(environment: ["SSH_CONNECTION": "remote"]))
        XCTAssertFalse(allowed(environment: ["SSH_TTY": "/dev/ttys001"]))
        XCTAssertFalse(allowed(environment: ["NOTESCLI_HOST_ACTIVE": "1"]))
    }

    func testOnboardOpensFullDiskAccessAndRevealsInstalledApp() {
        var commands: [[String]] = []
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: app, launch: { commands.append($0); return true },
                                           show: { messages.append($0) })
        XCTAssertEqual(commands, [
            ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"], ["-R", app.path],
        ])
        XCTAssertTrue(messages.contains { $0.contains("Drag it from the Finder window") })
        XCTAssertEqual(messages.last, "Then run 'notescli onboard' again.")
    }

    func testOnboardGivesManualStepsWhenWindowsCannotOpen() {
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: app, launch: { _ in false }, show: { messages.append($0) })
        XCTAssertTrue(messages.contains { $0.contains("System Settings > Privacy & Security > Full Disk Access") })
        XCTAssertTrue(messages.contains { $0.contains("open -R") })
    }

    func testOnboardDoesNotRevealAnAppForSourceBuilds() {
        var commands: [[String]] = []
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: nil, launch: { commands.append($0); return true },
                                           show: { messages.append($0) })
        XCTAssertEqual(commands.count, 1)
        XCTAssertTrue(messages.contains { $0.contains("Terminal") })
    }
}
