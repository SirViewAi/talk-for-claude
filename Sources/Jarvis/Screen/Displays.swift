import AppKit
import JarvisCore

/// A connected monitor. `number` is what the user and the model call it: 1 is the main one.
struct Display: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let number: Int
    let name: String
    let map: ScreenMap

    var bounds: CGRect { map.bounds }

    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == id } }

    /// The part not covered by the menu bar and the Dock, in global points with the origin at the top left.
    var workArea: CGRect {
        guard let visible = screen?.visibleFrame, let main = NSScreen.screens.first else { return bounds }
        return CGRect(x: visible.minX, y: main.frame.height - visible.maxY, width: visible.width, height: visible.height)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
}

enum Displays {
    static var all: [Display] {
        // The list lags behind for a moment after a monitor is unplugged. That one then has no size, which no
        // calculation here could cope with.
        let screens = NSScreen.screens.filter { !CGDisplayBounds($0.displayID).isEmpty }
        let others = screens.dropFirst().sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        return (screens.prefix(1) + others).enumerated().map { index, screen in
            Display(
                id: screen.displayID, number: index + 1, name: screen.localizedName,
                map: ScreenMap(bounds: CGDisplayBounds(screen.displayID), backingScale: screen.backingScaleFactor))
        }
    }

    static func containing(_ point: CGPoint) -> Display? { all.first { $0.bounds.contains(point) } }

    /// The monitor showing most of a window.
    static func showing(_ frame: CGRect) -> Display? {
        func shared(_ display: Display) -> CGFloat {
            let part = display.bounds.intersection(frame)
            return part.isNull ? 0 : part.width * part.height
        }
        return all.filter { shared($0) > 0 }.max { shared($0) < shared($1) }
    }

    /// Where the user is most likely looking: the front window's monitor, else the pointer's.
    static var focused: Display? {
        Windows.front.flatMap { showing($0.frame) } ?? containing(Mouse.location) ?? all.first
    }
}
