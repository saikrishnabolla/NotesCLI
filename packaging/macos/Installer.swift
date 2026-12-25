import AppKit
import Darwin

// Only the local preview uses this launcher. Never forward Finder arguments
// or a backend override into setup.
let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/notescli")
let input = Array(CommandLine.arguments.dropFirst())
if input == ["--installer-mode"] {
    print("local-preview")
    exit(0)
}
let arguments = input == ["--version"] ? input : ["onboard", "--window", "--backend", "fake"]

var argv = ([helper.path] + arguments).map { strdup($0) } + [nil]
_ = helper.path.withCString { execv($0, &argv) }

if input != ["--version"] {
    let alert = NSAlert()
    alert.messageText = "Couldn’t open Notes CLI Setup"
    alert.informativeText = "Open a fresh copy of Notes CLI Setup Preview."
    alert.runModal()
}
exit(EXIT_FAILURE)
