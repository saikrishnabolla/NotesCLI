import CryptoKit
import Foundation
import NotesCore
import XCTest
@testable import NotesMCP

final class WidgetContentTests: XCTestCase {
    func testContentPolicyPinsTheVersionedInlineScript() throws {
        let html = NotesMCPWidget.html
        let start = try XCTUnwrap(html.range(of: "<script>"))
        let end = try XCTUnwrap(html.range(of: "</script>"))
        let script = html[start.upperBound..<end.lowerBound]
        let digest = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        let policy = try XCTUnwrap(html.split(separator: "\n").first { $0.contains("Content-Security-Policy") })
        XCTAssertTrue(policy.contains("default-src 'none'"))
        XCTAssertTrue(policy.contains("script-src 'sha256-\(digest)';"))
        XCTAssertTrue(policy.contains("connect-src 'none'"))
        XCTAssertTrue(script.contains(notesCLIVersion))
        XCTAssertFalse(html.contains("__NOTESCLI_VERSION__"))
        XCTAssertEqual(html.components(separatedBy: "<script").count, 2)
        let ui = try XCTUnwrap(NotesMCPWidget.contentMetadata["ui"] as? [String: Any])
        let csp = try XCTUnwrap(ui["csp"] as? [String: [String]])
        XCTAssertEqual(csp, ["connectDomains": [], "resourceDomains": []])
        XCTAssertEqual((ui["permissions"] as? [String: Any])?.count, 0)
    }
}
