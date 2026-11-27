import AppKit
import BiliSignerCore

// 「Bilioverseas 续签」: with no arguments (or `--agent`, as the login job starts it) the menu-bar app; with a command,
// the command line (`bilisign help`).

let arguments = Array(CommandLine.arguments.dropFirst())

// `-psn_…` is what older systems hand an app opened from Finder.
if arguments.isEmpty || arguments[0] == "--agent" || arguments[0].hasPrefix("-psn_") {
    let paths = SignerPaths.standard()
    // One copy per data folder. The second leaves at once and "successfully", so that launchd does not start it again.
    if InstanceLock.acquire(paths.root.appendingPathComponent("app.lock")) == .taken { exit(0) }
    // This is the main thread; the compiler has to be told.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = SignerApp(paths: paths)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
} else {
    exit(CLI().run(arguments))
}
