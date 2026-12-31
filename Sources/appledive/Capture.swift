import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Screen capture via `agent-desktop screenshot` + window geometry via
/// `list-windows`/`list-displays`, kept together because pixel grounding
/// needs all three aligned.
enum Capture {

    struct Shot: Sendable {
        var path: String
        var pixelWidth: Int
        var pixelHeight: Int
        /// Present when the shot is scoped to an app window.
        var windowId: String?
        var windowTitle: String?
        /// Window bounds in screen points (top-left origin), if scoped to a window.
        var windowX: Double
        var windowY: Double
        var windowWidth: Double
        var windowHeight: Double
    }

    /// PNG pixel dimensions without decoding the image.
    static func pixelSize(ofPNGAt path: String) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (w, h)
    }

    /// Pick the best window for an app: focused first, then first visible.
    static func pickWindow(_ windows: [[String: Any]], app: String?) -> [String: Any]? {
        let pool = app == nil ? windows : windows.filter {
            ($0["app_name"] as? String)?.caseInsensitiveCompare(app!) == .orderedSame
        }
        return pool.first { $0["is_focused"] as? Bool == true }
            ?? pool.first { $0["visible"] as? Bool == true }
            ?? pool.first
    }

    /// Downscale a PNG in place to `maxSide` (longest edge, pixels).
    /// Retina screenshots are ~2 MB; agents and the on-device model both work
    /// fine at ~1600px. Returns the new pixel size.
    @discardableResult
    static func downscale(pngAt path: String, maxSide: Int) -> (Int, Int)? {
        guard maxSide > 0,
              let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let longest = max(w, h)
        guard longest > maxSide else { return (w, h) }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithURL(
                  URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil
              ) else { return nil }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (thumb.width, thumb.height)
    }

    /// Capture a screenshot.
    ///
    /// - `app`: scope to that app's key window (window-relative grounding possible).
    /// - `windowId`: pin to a specific window id (takes precedence over `app` lookup).
    /// - `screen`: capture a whole display by index (absolute coordinates).
    /// - neither: the primary display.
    /// - `maxSide`: downscale longest edge to this many pixels (0 = full res).
    static func screenshot(app: String?, screen: Int?, maxSide: Int = 1600, windowId: String? = nil) async throws -> Shot {
        let path = NSTemporaryDirectory() + "appledive-\(UUID().uuidString).png"
        var args = ["screenshot"]
        var resolvedWindowId = windowId
        var windowTitle: String?
        var wx = 0.0, wy = 0.0, ww = 0.0, wh = 0.0

        if windowId == nil, let app {
            if let data = try await Desktop.data(["list-windows", "--app", app]) as? [[String: Any]],
               let win = pickWindow(data, app: app) {
                resolvedWindowId = win["id"] as? String
                windowTitle = win["title"] as? String
                if let bounds = win["bounds"] as? [String: Any] {
                    wx = bounds["x"] as? Double ?? 0
                    wy = bounds["y"] as? Double ?? 0
                    ww = bounds["width"] as? Double ?? 0
                    wh = bounds["height"] as? Double ?? 0
                }
            }
        } else if windowId != nil, let app {
            // Resolve title/bounds for the pinned window when the app is known.
            if let data = try await Desktop.data(["list-windows", "--app", app]) as? [[String: Any]],
               let win = data.first(where: { $0["id"] as? String == windowId }),
               let bounds = win["bounds"] as? [String: Any] {
                windowTitle = win["title"] as? String
                wx = bounds["x"] as? Double ?? 0
                wy = bounds["y"] as? Double ?? 0
                ww = bounds["width"] as? Double ?? 0
                wh = bounds["height"] as? Double ?? 0
            }
        }

        if let wid = resolvedWindowId {
            args += ["--window-id", wid]
        } else if app != nil {
            args += ["--app", app!]
        } else if let screen {
            args += ["--screen", String(screen)]
        }
        args.append(path)

        _ = try await Desktop.run(args, timeout: 20)
        guard FileManager.default.fileExists(atPath: path),
              var size = pixelSize(ofPNGAt: path) else {
            throw DesktopError.spawnFailed("screenshot produced no readable PNG at \(path)")
        }
        if let scaled = downscale(pngAt: path, maxSide: maxSide) {
            size = scaled
        }
        return Shot(
            path: path, pixelWidth: size.0, pixelHeight: size.1,
            windowId: resolvedWindowId, windowTitle: windowTitle,
            windowX: wx, windowY: wy, windowWidth: ww, windowHeight: wh
        )
    }

    /// Scale factor between PNG pixels and window/screen points, derived from
    /// actual geometry rather than assuming Retina.
    static func scale(of shot: Shot) -> Double {
        guard shot.windowWidth > 0 else { return 2.0 }
        return Double(shot.pixelWidth) / shot.windowWidth
    }

    /// Convert a pixel coordinate inside `shot` to a point relative to the
    /// captured window's top-left corner (what `--window-xy` expects).
    static func windowRelativePoint(x px: Double, y py: Double, in shot: Shot) -> (Double, Double) {
        let s = scale(of: shot)
        return (px / s, py / s)
    }
}
