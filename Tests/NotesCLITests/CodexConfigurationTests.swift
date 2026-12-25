import Foundation
import NotesCore
import XCTest
@testable import notescli

final class CodexConfigurationTests: XCTestCase {
    private typealias Config = MCPConfiguration.CodexConfig

    private func fixture(_ contents: String? = nil) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.toml")
        if let contents { try Data(contents.utf8).write(to: url) }
        return url
    }

    @discardableResult
    private func install(at url: URL, expected: MCPEntryOwnership? = nil, readOnly: Bool = true) throws -> String {
        try Config(at: url).install(expected: expected, readOnly: readOnly, allowNative: !readOnly, mode: .advanced)
    }

    func testEquivalentUserHeadersAreDetectedAndLeftIntact() throws {
        for header in ["[mcp_servers.notescli] # custom", "\t[ mcp_servers \t. notescli ]#mine",
                       #"["mcp_servers".'notescli']"#, #"['mcp_servers'."\u006eotescli"] # user"#] {
            let entry = header + "\ncommand = 'my-server'"
            let contents = entry + "\n\n[other] # keep\nenabled = true\n"
            let url = try fixture(contents)
            let ownership = try XCTUnwrap(Config(at: url).ownership, header)
            XCTAssertEqual(ownership.canonicalValue, entry)
            XCTAssertEqual(SetupApp.connection(entry: ownership, record: nil), .managedElsewhere)
            XCTAssertTrue(try install(at: url).hasPrefix("skipped"), header)
            XCTAssertEqual(try Data(contentsOf: url), Data(contents.utf8))
        }
    }

    func testAddingAHeaderCommentDoesNotAuthorizeReplacementOrRemoval() throws {
        let url = try fixture()
        try install(at: url)
        let original = try XCTUnwrap(Config(at: url).ownership)
        let edited = original.canonicalValue.replacingOccurrences(of: "[mcp_servers.notescli]", with: "[mcp_servers.notescli] # custom") + "\n"
        try Data(edited.utf8).write(to: url)
        XCTAssertNotEqual(try Config(at: url).ownership, original)
        XCTAssertTrue(try install(at: url, expected: original, readOnly: false).hasPrefix("skipped"))
        XCTAssertThrowsError(try Config(at: url).uninstall(expected: original)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_entry_modified")
        }
        XCTAssertEqual(try Data(contentsOf: url), Data(edited.utf8))
    }

    func testAmbiguousDefinitionsBlockBothEditsEvenWithAMatchingRecord() throws {
        let url = try fixture()
        try install(at: url)
        let original = try XCTUnwrap(Config(at: url).ownership)
        for contents in [
            "[mcp_servers.'notescli'] # custom\ncommand = 'custom'\n" + original.canonicalValue,
            original.canonicalValue + "\n[mcp_servers.notescli.env] # user\nFOO = 'bar'",
            "[[mcp_servers.notescli]]\ncommand = 'custom'",
            "mcp_servers . 'notescli' . command = 'custom'",
            "[mcp_servers]\n\"notescli\" = { command = 'custom' }",
            "mcp_servers = { notescli = { command = 'custom' } }",
            "mcp_servers = { other = { command = 'keep' } }",
            "[mcp_servers.notescli] invalid trailer", "prompt = '''unfinished", "items = [1, 2",
        ] {
            let data = Data(contents.utf8)
            try data.write(to: url)
            XCTAssertThrowsError(try Config(at: url), contents)
            XCTAssertThrowsError(try install(at: url, expected: original, readOnly: false), contents)
            XCTAssertThrowsError(try Config(at: url).uninstall(expected: original), contents)
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testUpdateAndRemovalPreserveAdjacentTablesCommentsAndLineEndings() throws {
        let prefix = "\r\n  [mcp_servers.other] # keep\r\ncommand = 'other'  \r\n\r\n"
        let suffix = "\r\n# keep this too\r\n[profiles.\"work#1\"] # user\r\nmodel = 'custom'\r\n[[plugins]] # last\r\nenabled = true  "
        let url = try fixture(prefix)
        try install(at: url)
        let original = try XCTUnwrap(Config(at: url).ownership)
        let before = prefix + original.canonicalValue + "\r\n" + suffix
        try Data(before.utf8).write(to: url)
        XCTAssertEqual(try Config(at: url).ownership, original)
        try install(at: url, expected: original, readOnly: false)
        let updated = try XCTUnwrap(Config(at: url).ownership)
        XCTAssertTrue(updated.canonicalValue.contains("--allow-native"))
        XCTAssertEqual(try Data(contentsOf: url), Data((prefix + updated.canonicalValue + "\r\n" + suffix).utf8))
        _ = try Config(at: url).uninstall(expected: updated)
        XCTAssertEqual(try Data(contentsOf: url), Data((prefix + suffix).utf8))
    }

    func testHeaderTextInsideValuesAndCommentsIsNotAnEntry() throws {
        let contents = [
            "# [mcp_servers.notescli]", "prompt = '''", "[mcp_servers.notescli]", "'''",
            "examples = [", "  \"\"\"", "[mcp_servers.notescli]", "\"\"\",", "  [1, 2], # ]", "]",
            "['mcp_servers.notescli']", "name = '[mcp_servers.notescli]'", "[mcp_servers.notescli_extra]", "enabled = true",
        ].joined(separator: "\n")
        let url = try fixture(contents)
        XCTAssertNil(try Config(at: url).ownership)
        try install(at: url)
        let installed = try XCTUnwrap(Config(at: url).ownership)
        _ = try Config(at: url).uninstall(expected: installed)
        XCTAssertEqual(try Data(contentsOf: url), Data(contents.utf8))
    }

    func testUnreadableUTF8IsNeverTreatedAsAnEmptyFile() throws {
        let url = try fixture()
        let data = Data([0x23, 0x20, 0xff, 0x0a])
        try data.write(to: url)
        XCTAssertThrowsError(try install(at: url))
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}
