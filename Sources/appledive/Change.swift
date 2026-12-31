import Foundation
import CoreGraphics
import ImageIO

/// Screen-change verification — the "did my action actually do anything?" signal.
///
/// Every mutating tool gets a before/after fingerprint of the target window:
/// a tiny grayscale bitmap decoded through CoreGraphics' gray colorspace
/// (native luma conversion, no dependencies). The diff is a plain per-pixel
/// threshold — at ~160px wide a blinking caret or sub-pixel jitter is
/// invisible, which is exactly the noise suppression the mined repos
/// hand-rolled with caret masks and settle delays.
struct GrayFrame: Sendable {
    var width: Int
    var height: Int
    var pixels: [UInt8]
}

struct FrameDiff: Sendable {
    var changed: Bool
    /// Fraction of sampled pixels over the delta threshold.
    var fraction: Double
    /// Mean absolute delta across all pixels (0-255).
    var meanDelta: Double
    /// Bounding box of changed pixels, in frame coordinates.
    var dirtyRect: CGRect?
}

/// A captured frame plus the window it was pinned to, so a before/after pair
/// always compares the same surface.
struct Fingerprint: Sendable {
    var frame: GrayFrame
    var windowId: String?
}

enum Change {

    /// Pixels differing by more than this count as changed.
    private static let pixelThreshold = 24
    /// Changed-pixel fraction that counts as a real change (0.4%).
    private static let fractionThreshold = 0.004
    /// Mean-delta fallback for large uniform shifts (e.g. fade).
    private static let meanThreshold = 2.0
    /// Fingerprint longest edge — small enough that caret blink is sub-pixel.
    private static let frameMaxDim = 160

    // MARK: - Capture

    /// Decode a PNG into a small grayscale frame. Returns nil on any decode failure.
    static func grayFrame(pngAt path: String, maxDim: Int = frameMaxDim) -> GrayFrame? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

        let scale = min(1.0, Double(maxDim) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))

        guard let context = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = context.data else { return nil }

        let buffer = data.bindMemory(to: UInt8.self, capacity: w * h)
        return GrayFrame(width: w, height: h, pixels: Array(UnsafeBufferPointer(start: buffer, count: w * h)))
    }

    /// Fingerprint an app's window (pinned to `windowId` when known) or a
    /// whole display. Returns nil when nothing capturable exists.
    static func fingerprint(app: String? = nil, windowId: String? = nil, display: Int? = nil) async -> Fingerprint? {
        let shot: Capture.Shot
        do {
            shot = try await Capture.screenshot(app: app, screen: display, maxSide: 480, windowId: windowId)
        } catch {
            if ProcessInfo.processInfo.environment["APPLEDIVE_DEBUG"] == "1" {
                FileHandle.standardError.write(Data("[verify] capture failed: \(error.localizedDescription)\n".utf8))
            }
            return nil
        }
        defer { try? FileManager.default.removeItem(atPath: shot.path) }
        guard let frame = grayFrame(pngAt: shot.path) else {
            if ProcessInfo.processInfo.environment["APPLEDIVE_DEBUG"] == "1" {
                FileHandle.standardError.write(Data("[verify] grayFrame decode failed: \(shot.path) \(shot.pixelWidth)x\(shot.pixelHeight)\n".utf8))
            }
            return nil
        }
        return Fingerprint(frame: frame, windowId: shot.windowId)
    }

    // MARK: - Diff

    /// Per-pixel abs diff. Frames of different sizes count as fully changed.
    static func diff(_ a: GrayFrame, _ b: GrayFrame, maskTopRows: Int = 0) -> FrameDiff {
        guard a.width == b.width, a.height == b.height, a.pixels.count == b.pixels.count else {
            return FrameDiff(changed: true, fraction: 1, meanDelta: 255, dirtyRect: nil)
        }
        var changedCount = 0
        var sum = 0
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<a.height {
            if y < maskTopRows { continue }
            for x in 0..<a.width {
                let i = y * a.width + x
                let d = abs(Int(a.pixels[i]) - Int(b.pixels[i]))
                sum += d
                if d > pixelThreshold {
                    changedCount += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        let count = Double(a.width * (a.height - maskTopRows))
        let fraction = Double(changedCount) / max(count, 1)
        let mean = Double(sum) / Double(a.pixels.count)
        let changed = fraction > fractionThreshold || mean > meanThreshold
        let rect = changedCount > 0
            ? CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            : nil
        return FrameDiff(changed: changed, fraction: fraction, meanDelta: mean, dirtyRect: rect)
    }

    // MARK: - Report

    /// Capture "after" and diff against `before`. `windowId` pins both shots
    /// to the same window so a focus change can't swap what's compared.
    /// Returns a human line plus the changed flag for the journal.
    static func report(before: Fingerprint, app: String?, elapsed: TimeInterval) async -> (String, Bool?) {
        guard let after = await fingerprint(app: app, windowId: before.windowId) else {
            return ("verify: target no longer capturable (closed or minimized?) — treat as changed", true)
        }
        let d = diff(before.frame, after.frame)
        let ms = Int(elapsed * 1000)
        if d.changed {
            var line = String(format: "verify: screen changed (%.1f%% px, %dms)", d.fraction * 100, ms)
            if let r = d.dirtyRect {
                line += String(format: " dirty=%.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y, r.width, r.height)
            }
            return (line, true)
        }
        return (String(format: "verify: no visible change (%dms) — action may have been a no-op or state is elsewhere", ms), false)
    }

    /// Poll until the scoped surface visibly changes or `timeout` elapses.
    /// Display captures mask the menu-bar strip (clock ticks every second).
    static func waitForChange(app: String? = nil, windowId: String? = nil, display: Int? = nil, timeout: TimeInterval) async -> FrameDiff? {
        guard let base = await fingerprint(app: app, windowId: windowId, display: display) else { return nil }
        // Menu bar ≈ 24pt of ~1100pt ≈ 2-3% of frame height; mask just that
        // strip so the clock doesn't false-positive without hiding banners.
        let mask = display != nil ? max(2, base.frame.height / 33) : 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let now = await fingerprint(app: app, windowId: windowId ?? base.windowId, display: display) else { continue }
            let d = diff(base.frame, now.frame, maskTopRows: mask)
            if d.changed { return d }
        }
        return FrameDiff(changed: false, fraction: 0, meanDelta: 0, dirtyRect: nil)
    }
}
