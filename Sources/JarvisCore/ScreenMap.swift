import CoreGraphics
import Foundation

public struct PixelSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(_ width: Int, _ height: Int) {
        self.width = width
        self.height = height
    }

    /// What an image of this size costs the model to look at.
    public var visualTokens: Int { Int((Double(width) / 28).rounded(.up)) * Int((Double(height) / 28).rounded(.up)) }

    /// The largest size with the same proportions that the model reads without resizing it.
    /// Anything larger is rejected when returned from a screenshot.
    public func fitted(maxEdge: Int = 1920, maxTokens: Int = 4784) -> PixelSize {
        func fits(_ size: PixelSize) -> Bool {
            let paddedWidth = (Double(size.width) / 28).rounded(.up) * 28
            let paddedHeight = (Double(size.height) / 28).rounded(.up) * 28
            // The edge we choose is on the picture itself; the API's own 2576 px limit is on the padded one.
            return max(size.width, size.height) <= maxEdge && max(paddedWidth, paddedHeight) <= 2576
                && size.visualTokens <= maxTokens
        }
        if fits(self) { return self }
        if height > width {
            let turned = PixelSize(height, width).fitted(maxEdge: maxEdge, maxTokens: maxTokens)
            return PixelSize(turned.height, turned.width)
        }
        let aspect = Double(width) / Double(height)
        func candidate(_ width: Int) -> PixelSize {
            PixelSize(width, max(Int((Double(width) / aspect).rounded(.toNearestOrEven)), 1))
        }
        var low = 1
        var high = width
        while low + 1 < high {
            let middle = (low + high) / 2
            if fits(candidate(middle)) { low = middle } else { high = middle }
        }
        return candidate(low)
    }
}

/// Translates between one monitor's screenshot, which is all the model knows, and the global desktop.
///
/// Global points have their origin at the top left of the main monitor, so monitors to its left or
/// above it have negative coordinates.
public struct ScreenMap: Equatable, Sendable {
    public let bounds: CGRect
    public let shot: PixelSize
    /// Physical pixels per point: 2 on Retina displays.
    public let backingScale: CGFloat

    public init(bounds: CGRect, backingScale: CGFloat) {
        self.bounds = bounds
        self.backingScale = backingScale
        shot = PixelSize(Int(bounds.width), Int(bounds.height)).fitted()
    }

    private var pointsPerPixel: CGSize {
        CGSize(width: bounds.width / CGFloat(shot.width), height: bounds.height / CGFloat(shot.height))
    }

    public func contains(x: Double, y: Double) -> Bool {
        x >= 0 && y >= 0 && x < Double(shot.width) && y < Double(shot.height)
    }

    /// The middle of a screenshot pixel, in global points. Nil when the pixel isn't on this monitor.
    public func global(x: Double, y: Double) -> CGPoint? {
        guard contains(x: x, y: y) else { return nil }
        // Rounded down first: half a pixel further than 1439.9 would already be the next monitor.
        return CGPoint(
            x: bounds.minX + (x.rounded(.down) + 0.5) * pointsPerPixel.width,
            y: bounds.minY + (y.rounded(.down) + 0.5) * pointsPerPixel.height)
    }

    /// The screenshot pixel under a global point. Nil when the point is on another monitor.
    public func pixel(at point: CGPoint) -> (x: Int, y: Int)? {
        guard bounds.contains(point) else { return nil }
        return (
            Int((point.x - bounds.minX) / pointsPerPixel.width),
            Int((point.y - bounds.minY) / pointsPerPixel.height)
        )
    }

    /// A screenshot region `[x0, y0, x1, y1]` as a rectangle inside this monitor, in points.
    /// Corners may come in any order and are clamped to the monitor.
    public func localRect(region: [Double]) -> CGRect? {
        guard region.count == 4, region.allSatisfy(\.isFinite) else { return nil }
        let x0 = min(max(min(region[0], region[2]), 0), Double(shot.width))
        let x1 = min(max(max(region[0], region[2]), 0), Double(shot.width))
        let y0 = min(max(min(region[1], region[3]), 0), Double(shot.height))
        let y1 = min(max(max(region[1], region[3]), 0), Double(shot.height))
        guard x1 - x0 >= 1, y1 - y0 >= 1 else { return nil }
        return CGRect(
            x: x0 * pointsPerPixel.width, y: y0 * pointsPerPixel.height,
            width: (x1 - x0) * pointsPerPixel.width, height: (y1 - y0) * pointsPerPixel.height)
    }

    /// A global rectangle as screenshot pixels, cut off at the monitor's edges.
    public func region(for rect: CGRect) -> [Int]? {
        let visible = rect.intersection(bounds)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return nil }
        return [
            Int(((visible.minX - bounds.minX) / pointsPerPixel.width).rounded()),
            Int(((visible.minY - bounds.minY) / pointsPerPixel.height).rounded()),
            Int(((visible.maxX - bounds.minX) / pointsPerPixel.width).rounded()),
            Int(((visible.maxY - bounds.minY) / pointsPerPixel.height).rounded()),
        ]
    }

    /// The size at which to show a zoomed region: as large as a screenshot allows, but not blown up
    /// further than helps reading.
    public func zoomSize(for local: CGRect) -> PixelSize {
        let native = CGSize(width: local.width * backingScale, height: local.height * backingScale)
        let scale = min(CGFloat(shot.width) / native.width, CGFloat(shot.height) / native.height, 3)
        return PixelSize(max(Int(native.width * scale), 1), max(Int(native.height * scale), 1)).fitted()
    }
}
