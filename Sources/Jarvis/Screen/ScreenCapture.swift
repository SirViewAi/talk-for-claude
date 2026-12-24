import AppKit
import ImageIO
import JarvisCore
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CaptureError: LocalizedError {
    let errorDescription: String?
}

/// Pictures of a monitor, always without our own windows: the captions and marks would otherwise
/// cover what the model needs to see.
enum ScreenCapture {
    static func shot(of display: Display, size: PixelSize? = nil) async throws -> CGImage {
        try await image(of: display, size: size ?? display.map.shot)
    }

    /// One region at the monitor's full resolution.
    static func zoom(into rect: CGRect, of display: Display) async throws -> CGImage {
        try await image(of: display, size: display.map.zoomSize(for: rect), region: rect)
    }

    /// A tiny grey version, for noticing whether anything has changed.
    static func thumbnail(of display: Display) async throws -> [UInt8] {
        let size = PixelSize(96, max(Int(96 * display.bounds.height / display.bounds.width), 1))
        return grey(try await image(of: display, size: size, cursor: false), size: size)
    }

    private static func image(of display: Display, size: PixelSize, region: CGRect? = nil, cursor: Bool = true) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError(errorDescription: "Jarvis has no Screen Recording permission. The user can allow it in System Settings > Privacy & Security.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw CaptureError(errorDescription: "Display \(display.number) is no longer connected.")
        }
        let ours = content.applications.filter { $0.processID == getpid() }
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        if let region { configuration.sourceRect = region }
        configuration.showsCursor = cursor
        configuration.captureResolution = .best
        configuration.colorSpaceName = CGColorSpace.sRGB
        return try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: target, excludingApplications: ours, exceptingWindows: []),
            configuration: configuration)
    }

    private static func grey(_ image: CGImage, size: PixelSize) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: size.width * size.height)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: size.width, height: size.height, bitsPerComponent: 8,
                bytesPerRow: size.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        return pixels
    }

    /// The share of the picture that differs noticeably, 0 to 1.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        let changed = zip(a, b).count { abs(Int($0) - Int($1)) > 12 }
        return Double(changed) / Double(a.count)
    }

    /// An image block for the API. Encoding happens off the main thread.
    static func block(for image: CGImage) async -> JSON {
        let data = await encode(image)
        return [
            "type": "image",
            "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(data.base64EncodedString())],
        ]
    }

    @concurrent private static func encode(_ image: CGImage) async -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
