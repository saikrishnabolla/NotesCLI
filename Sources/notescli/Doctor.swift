import ArgumentParser
import AVFoundation
import Carbon
import Foundation
import NotesAutomation
import NotesCore
import NotesHost
import NotesMCP
import NotesNative

func automationPermission() -> String {
    var target = AEAddressDesc()
    let bundle = "com.apple.Notes"
    let created = bundle.withCString { AECreateDesc(DescType(typeApplicationBundleID), $0, bundle.utf8.count, &target) }
    guard created == noErr else { return "unknown (cannot address Notes.app)" }
    defer { AEDisposeDesc(&target) }
    let status = AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
    switch status {
    case noErr: return "authorized"
    case OSStatus(-1743): return "denied"
    case OSStatus(-1744): return "not determined (permission prompt required)"
    default: return "unknown (OSStatus \(status))"
    }
}

struct AccessProbe: Codable {
    var available: Bool
    var status: String
    var source: String
    var fidelity: String
    var unavailableFields: [String]
    var errorCode: String?
}

struct AccessReadiness: Codable {
    var direct: AccessProbe
    var effective: AccessProbe
    /// Reserved for the signed capability host. `null` can become an object without changing this schema.
    var capabilityHost: AccessProbe?

    private enum CodingKeys: String, CodingKey { case direct, effective, capabilityHost }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(direct, forKey: .direct)
        try container.encode(effective, forKey: .effective)
        if let capabilityHost { try container.encode(capabilityHost, forKey: .capabilityHost) }
        else { try container.encodeNil(forKey: .capabilityHost) }
    }
}

struct AgentReadyState: Codable {
    var ready: Bool
    var blockers: [String]
}

struct PermissionProbe: Codable {
    var status: String
    var required: Bool
}

struct AgentPermissionReadiness: Codable {
    var fullDiskAccess: PermissionProbe
    var notesAutomation: PermissionProbe
    var speechRecognition: PermissionProbe
    var camera: PermissionProbe
}

struct AgentDoctorReport: Codable {
    var schemaVersion: Int
    var readiness: AgentReadyState
    var access: AccessReadiness
    var automation: String
    var notesApp: String
    var inventory: [String: Int]?
    var permissions: AgentPermissionReadiness?
}

struct Doctor: ParsableCommand {
    @OptionGroup var options: GlobalOptions
    @Flag(name: .customLong("for-agent"), help: "Return a stable readiness contract for agents.")
    var forAgent = false
    @Flag(help: "Probe the private Notes runtime contract.")
    var native = false
    @Flag(help: "Write and remove a disposable native-feature canary note.")
    var canary = false

    func validate() throws {
        if canary && !native { throw ValidationError("--canary requires --native") }
        if canary && options.readOnly { throw ValidationError("--canary writes a test note and cannot run with --read-only.") }
        if canary && options.backendName != "default" {
            throw ValidationError("--canary writes to Apple Notes and requires the default backend.")
        }
        if native && forAgent { throw ValidationError("--native cannot be combined with --for-agent") }
    }

    func run() throws {
        if native || options.backendName != "fake" { try options.requireDefaultBackend() }
        if native {
            let doctor = NativeNotesWriter().doctor(forceContractProbe: true)
            if canary {
                let result = try NativeContractCanary.run(doctor: doctor)
                if options.json { try Output.json(result) }
                else { Output.table(["ELEMENT", "RESULT"], result.elements.keys.sorted().map { [$0, result.elements[$0] == true ? "ok" : "failed"] }) }
            } else if options.json { try Output.json(doctor) }
            else {
                let rows = doctor.contract?.features.map { [$0.feature.rawValue, $0.ok ? "ok" : $0.failures.map(\.name).joined(separator: ", ")] } ?? []
                Output.table(["NATIVE CONTRACT", "RESULT"], rows)
            }
            return
        }
        if forAgent {
            let report = agentReport()
            if options.json { try Output.json(report) }
            else {
                Output.table(["CHECK", "RESULT"], [
                    ["ready", report.readiness.ready ? "yes" : "no"],
                    ["direct", report.access.direct.status],
                    ["effective", "\(report.access.effective.status) (\(report.access.effective.fidelity))"],
                    ["automation", report.automation],
                    ["notes_app", report.notesApp],
                ])
            }
            return
        }

        if !options.json {
            guard !options.quiet else { return }
            let report = agentReport()
            for line in Self.guidance(report) { print(line) }
            return
        }
        if options.backendName == "fake" {
            var report = try counts(options.backends().reader).mapValues(String.init)
            report["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
            report["database_path"] = ""
            for key in ["full_disk_access", "automation", "notes_app"] { report[key] = "not checked" }
            return try Output.json(report)
        }
        let path = noteStorePath
        let direct = directAccess(path)
        var report = [
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "full_disk_access": direct.available ? "readable" : "unreadable: \(direct.errorCode ?? direct.status)",
            "database_path": path.path,
            "automation": automationPermission(),
            "notes_app": notesAppPresent ? "present" : "missing",
        ]
        do {
            let backend = try options.backends()
            report["accounts"] = String(try backend.reader.accounts().count)
            report["folders"] = String(try backend.reader.folders(account: nil).count)
            report["notes"] = String(try backend.reader.notes(NoteQuery()).count)
        } catch { report["backend_error"] = String(describing: error) }
        try Output.json(report)
    }

    static func guidance(_ report: AgentDoctorReport) -> [String] {
        let access = report.access.effective
        if access.source == "fake" {
            return ["Sample library ready. Run 'notescli doctor' without --backend fake to check Apple Notes."]
        }
        if report.notesApp == "missing" {
            return ["Apple Notes is missing. Restore the Notes app, open it once, then run 'notescli doctor' again."]
        }
        guard access.available else {
            var lines = ["Notes CLI cannot read your notes yet."]
            if access.errorCode == "notestore_missing" { lines.append("Open Apple Notes and let it finish downloading your notes.") }
            if let code = access.errorCode, !["full_disk_access_denied", "notestore_missing"].contains(code) {
                lines.append("Check failed: \(code). Run 'notescli doctor --for-agent --json' for details.")
            }
            lines.append("Run 'notescli onboard --window' to check permissions and try again.")
            return lines
        }
        var lines = [access.fidelity == "limited" ? "Notes CLI can read plain text through Notes Automation." : "Notes CLI can read your notes."]
        if let counts = report.inventory, let notes = counts["notes"], let folders = counts["folders"] {
            lines.append("Found \(notes) notes in \(folders) folders.")
        }
        if access.fidelity == "limited" {
            lines.append("For attachments, tags and formatting, run 'notescli onboard --window'.")
        } else { lines.append("Try 'notescli list --limit 5'.") }
        return lines
    }

    func agentReport() -> AgentDoctorReport {
        let sample = options.backendName == "fake"
        let direct = sample
            ? AccessProbe(available: true, status: "available", source: "fake", fidelity: "full", unavailableFields: [], errorCode: nil)
            : directAccess(noteStorePath)
        let effective: AccessProbe
        var capabilityHost: AccessProbe?
        var inventory: [String: Int]?

        if sample {
            do {
                let reader = try options.backends().reader
                inventory = try counts(reader)
                effective = AccessProbe(available: true, status: "available", source: "fake",
                                        fidelity: "full", unavailableFields: [], errorCode: nil)
            } catch {
                effective = unavailableProbe(error)
            }
        } else if let hosted = capabilityHostAccess() {
            capabilityHost = hosted.probe
            inventory = hosted.inventory
            effective = hosted.probe
        } else if direct.available {
            do {
                let reader = try options.backends().reader
                inventory = try counts(reader)
                effective = AccessProbe(available: true, status: "available", source: "notestore",
                                        fidelity: "full", unavailableFields: [], errorCode: nil)
            } catch {
                effective = unavailableProbe(error)
            }
        } else if automationPermission() == "authorized" {
            do {
                let reader = ScriptingNotesReader()
                inventory = try counts(reader)
                effective = AccessProbe(available: true, status: "available", source: "automation",
                                        fidelity: reader.fidelity.rawValue,
                                        unavailableFields: reader.unavailableFields, errorCode: nil)
            } catch {
                effective = unavailableProbe(error)
            }
        } else {
            effective = direct
        }

        var blockers: [String] = []
        if !sample && !notesAppPresent { blockers.append("notes_app_missing") }
        if !effective.available { blockers.append(effective.errorCode ?? "notes_access_unavailable") }
        return AgentDoctorReport(
            schemaVersion: 1,
            readiness: AgentReadyState(ready: blockers.isEmpty, blockers: blockers),
            access: AccessReadiness(direct: direct, effective: effective, capabilityHost: capabilityHost),
            automation: sample ? "not checked" : automationPermission(), notesApp: sample ? "not checked" : (notesAppPresent ? "present" : "missing"),
            inventory: inventory, permissions: permissionReadiness(direct: direct)
        )
    }

    private func permissionReadiness(direct: AccessProbe) -> AgentPermissionReadiness {
        if direct.source == "fake" {
            let skipped = PermissionProbe(status: "not checked", required: false)
            return AgentPermissionReadiness(fullDiskAccess: skipped, notesAutomation: skipped, speechRecognition: skipped, camera: skipped)
        }
        return AgentPermissionReadiness(
            fullDiskAccess: PermissionProbe(status: direct.available ? "authorized" : direct.status, required: true),
            notesAutomation: PermissionProbe(status: automationPermission(), required: true),
            speechRecognition: PermissionProbe(status: speechStatus(), required: false),
            camera: PermissionProbe(status: cameraStatus(), required: false)
        )
    }

    private func speechStatus() -> String {
        switch AudioTranscriber.authorizationStatus {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not_determined"
        @unknown default: "unknown"
        }
    }

    private func cameraStatus() -> String {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not_determined"
        @unknown default: "unknown"
        }
    }

    private func capabilityHostAccess() -> (probe: AccessProbe, inventory: [String: Int]?)? {
        guard CapabilityHostRouting.usesHost(backend: options.backendName) else { return nil }
        do {
            let captured = try CapabilityHostClient.capture(arguments: ["doctor", "--for-agent", "--json"])
            guard captured.exitCode == 0 else {
                return (AccessProbe(available: false, status: "unavailable", source: "capability_host",
                                    fidelity: "none", unavailableFields: [], errorCode: "capability_host_probe_failed"), nil)
            }
            let report = try JSONDecoder().decode(AgentDoctorReport.self, from: captured.stdout)
            var probe = report.access.effective
            probe.source = "capability_host"
            return (probe, report.inventory)
        } catch {
            return (AccessProbe(available: false, status: "unavailable", source: "capability_host",
                                fidelity: "none", unavailableFields: [], errorCode: "capability_host_probe_failed"), nil)
        }
    }

    private var noteStorePath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
    }

    private var notesAppPresent: Bool {
        FileManager.default.fileExists(atPath: "/System/Applications/Notes.app") ||
            FileManager.default.fileExists(atPath: "/Applications/Notes.app")
    }

    private func directAccess(_ path: URL) -> AccessProbe {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return AccessProbe(available: false, status: "missing", source: "notestore", fidelity: "none",
                               unavailableFields: [], errorCode: "notestore_missing")
        }
        do {
            let handle = try FileHandle(forReadingFrom: path)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 16)
            return AccessProbe(available: true, status: "available", source: "notestore", fidelity: "full",
                               unavailableFields: [], errorCode: nil)
        } catch {
            return AccessProbe(available: false, status: "denied", source: "notestore", fidelity: "none",
                               unavailableFields: [], errorCode: "full_disk_access_denied")
        }
    }

    private func counts(_ reader: any NotesReading) throws -> [String: Int] {
        ["accounts": try reader.accounts().count,
         "folders": try reader.folders(account: nil).count,
         "notes": try reader.notes(NoteQuery()).count]
    }

    private func unavailableProbe(_ error: Error) -> AccessProbe {
        let code = (error as? NotesError)?.code ?? "notes_access_unavailable"
        return AccessProbe(available: false, status: "unavailable", source: "none", fidelity: "none",
                           unavailableFields: [], errorCode: code)
    }
}
