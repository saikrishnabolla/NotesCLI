import NotesCore
import XCTest
@testable import notescli

final class EditorOnboardingTests: XCTestCase {
    func testOnlyExplicitSetupCanRevisitSavedDecisions() throws {
        for choice in [EditorOnboarding.Choice.skipped, .enabled] {
            XCTAssertFalse(EditorOnboarding.shouldOffer(choice: choice, isEnabled: { false }))
            XCTAssertTrue(EditorOnboarding.shouldOffer(choice: choice, explicit: true, isEnabled: { false }))
            XCTAssertFalse(EditorOnboarding.shouldOffer(choice: choice, explicit: true, isEnabled: { true }))
        }
        XCTAssertFalse(EditorOnboarding.shouldOffer(choice: .pending, isEnabled: { true }))
        XCTAssertTrue(EditorOnboarding.shouldOffer(choice: .pending, isEnabled: { false }))
        var saved: [EditorOnboarding.Choice] = []
        XCTAssertEqual(try EditorOnboarding.apply(enable: false, choice: .pending, save: { saved.append($0) }, start: {
            XCTFail("Skipping a pending editor must not start it"); return .running
        }), .skipped)
        XCTAssertEqual(saved, [.skipped])
    }

    func testConsentMustBeSavedBeforeStartupAndFailureAfterStartupReportsRunningState() {
        struct SaveFailed: Error {}
        var starts = 0
        XCTAssertThrowsError(try EditorOnboarding.apply(enable: true, choice: nil, save: { _ in throw SaveFailed() },
                                                        start: { starts += 1; return .running }))
        XCTAssertEqual(starts, 0)
        XCTAssertThrowsError(try EditorOnboarding.apply(enable: true, choice: .pending, save: { _ in throw SaveFailed() },
                                                        start: { starts += 1; return .running })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "editor_running_unrecorded")
        }
        XCTAssertEqual(starts, 1)
    }

    func testDecliningDoesNotCheckAccessibilityOrStartEditor() throws {
        var saved: [EditorOnboarding.Choice] = []
        try EditorOnboarding.run(choice: nil, ask: { false }, save: { saved.append($0) }, isEnabled: { false },
            openGuide: { XCTFail("Do not open Settings"); return nil }, confirmAccess: { XCTFail("Do not wait"); return false },
            start: { XCTFail("Do not start editor"); return .running }, show: { _ in })
        XCTAssertEqual(saved, [.skipped])
    }

    func testAcceptingWaitsForAccessAndStartsWithoutAnotherCommand() throws {
        var events: [String] = []
        var granted = false
        try EditorOnboarding.run(choice: nil, ask: { true }, save: { events.append($0.rawValue) }, isEnabled: { false },
            openGuide: { events.append("open"); return nil }, confirmAccess: {
                XCTAssertFalse(granted)
                granted = true
                return granted
            }, start: { events.append("start"); return granted ? .running : .needsAccessibility }, show: { _ in })
        XCTAssertEqual(events, ["pending", "start", "open", "start", "enabled"])
    }

    func testPermissionNotGrantedLeavesSetupPendingAndCanResume() throws {
        var saved: [EditorOnboarding.Choice] = []
        var guideCount = 0
        var starts = 0
        try EditorOnboarding.run(choice: nil, ask: { true }, save: { saved.append($0) }, isEnabled: { false },
            openGuide: { guideCount += 1; return false }, confirmAccess: { XCTFail("Dismissal must not prompt in Terminal"); return false },
            start: { starts += 1; return .needsAccessibility }, show: { _ in })
        XCTAssertEqual(saved, [.pending])
        XCTAssertEqual(starts, 1)
        try EditorOnboarding.run(choice: saved.last, ask: { XCTFail("Consent was recorded"); return nil },
            save: { saved.append($0) }, isEnabled: { false }, openGuide: { guideCount += 1; return nil },
            confirmAccess: { XCTFail("Access is already granted"); return false },
            start: { starts += 1; return .running }, show: { _ in })
        XCTAssertEqual(saved, [.pending, .enabled])
        XCTAssertEqual(guideCount, 1)
        XCTAssertEqual(starts, 2)
    }

    func testDoesNotReofferAfterChoiceOrChangeExistingSetup() throws {
        for choice in [EditorOnboarding.Choice.skipped, .enabled] {
            try EditorOnboarding.run(choice: choice, ask: { XCTFail("Do not prompt again"); return nil },
                save: { _ in XCTFail("Do not replace saved choice") }, isEnabled: { false },
                openGuide: { XCTFail("Do not open Settings"); return nil }, confirmAccess: { false },
                start: { XCTFail("Do not re-enable a manually disabled editor"); return .running }, show: { _ in })
        }
        var saved: [EditorOnboarding.Choice] = []
        try EditorOnboarding.run(choice: nil, ask: { XCTFail("Editor already enabled"); return nil },
            save: { saved.append($0) }, isEnabled: { true }, openGuide: { XCTFail("Do not open Settings"); return nil },
            confirmAccess: { false }, start: { XCTFail("Do not restart the existing job"); return .running }, show: { _ in })
        XCTAssertEqual(saved, [.enabled])
    }

    func testFailedStartDoesNotRecordEditorAsEnabled() {
        var saved: [EditorOnboarding.Choice] = []
        struct StartFailed: Error {}
        XCTAssertThrowsError(try EditorOnboarding.run(choice: nil, ask: { true }, save: { saved.append($0) },
            isEnabled: { false }, openGuide: { XCTFail("Access is already granted"); return nil },
            confirmAccess: { false }, start: { throw StartFailed() }, show: { _ in XCTFail("Do not report success") }))
        XCTAssertEqual(saved, [.pending])
    }

    func testGuideContinueRechecksActualEditor() throws {
        var starts = 0
        var saved: [EditorOnboarding.Choice] = []
        try EditorOnboarding.run(choice: .pending, ask: { nil }, save: { saved.append($0) }, isEnabled: { false },
            openGuide: { true }, confirmAccess: { XCTFail("Continue should not prompt in Terminal"); return false },
            start: { starts += 1; return .needsAccessibility }, show: { _ in })
        XCTAssertEqual(starts, 2)
        XCTAssertTrue(saved.isEmpty, "Continue alone does not establish permission")
    }
}
