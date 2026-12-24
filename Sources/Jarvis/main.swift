import AppKit

func argument(after name: String) -> String? {
    CommandLine.arguments.firstIndex(of: name).flatMap { CommandLine.arguments.dropFirst($0 + 1).first }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
setvbuf(stdout, nil, _IOLBF, 0)

let delegate = AppDelegate()
#if DEBUG
let isHandled = DevTools.run(delegate)
#else
let isHandled = false
#endif
if !isHandled { app.delegate = delegate }
// The app holds its delegate weakly.
withExtendedLifetime(delegate) { app.run() }
