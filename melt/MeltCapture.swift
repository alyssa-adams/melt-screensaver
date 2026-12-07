// Grabbing the screen under the screensaver, and telling whether the screensaver is showing.
//
// What a test screensaver found on macOS 26.7 (December 2026):
//   - The screensaver is drawn into loginwindow "shield" windows at layers 2001-2004
//     (CGWindowLevelForKey(.screenSaverWindow) = 1000 and up). They exist only while it runs.
//   - ScreenCaptureKit works from the screensaver host once legacyScreenSaver.appex has Screen
//     Recording permission, as long as the shield windows are left out of the capture.
//   - CGWindowListCreateImage still exists at runtime (it is gone from the SDK), so it is the
//     fallback, looked up by name.

import AppKit
import CoreGraphics
import Darwin
import ScreenCaptureKit

enum MeltLog {
    static let url: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("MeltSaver", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("melt.log")
    }()
    private static let lock = NSLock()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        let data = Data("\(stamp.string(from: Date())) pid=\(getpid()) \(s)\n".utf8)
        // Keep the log small: start over past 256 KB
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size < 256 * 1024, let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

enum MeltShield {
    /// loginwindow windows at screensaver level or above, lowest layer first.
    static func windows() -> [(id: CGWindowID, layer: Int)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let level = Int(CGWindowLevelForKey(.screenSaverWindow))
        return list.compactMap { w -> (CGWindowID, Int)? in
            guard (w[kCGWindowOwnerName as String] as? String) == "loginwindow",
                  let layer = w[kCGWindowLayer as String] as? Int, layer >= level,
                  let n = w[kCGWindowNumber as String] as? Int else { return nil }
            return (CGWindowID(n), layer)
        }.sorted { $0.1 < $1.1 }
    }

    private static var cached = false
    private static var checkedAt: CFTimeInterval = -100

    /// Is the screensaver showing? Asked at most once per maxAge seconds (main thread).
    static func present(maxAge: CFTimeInterval = 1) -> Bool {
        let now = CACurrentMediaTime()
        if now - checkedAt >= maxAge {
            cached = !windows().isEmpty
            checkedAt = now
        }
        return cached
    }
}

/// CGWindowListCreateImage and CGDisplayCreateImage are gone from the macOS 15+ SDK but still
/// exist at runtime, so they are looked up by name.
private enum LegacyCG {
    typealias WindowListCreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias DisplayCreateImage = @convention(c) (UInt32) -> UnsafeMutableRawPointer?

    static let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    static let windowListCreateImage: WindowListCreateImage? = {
        guard let h = handle, let s = dlsym(h, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(s, to: WindowListCreateImage.self)
    }()
    static let displayCreateImage: DisplayCreateImage? = {
        guard let h = handle, let s = dlsym(h, "CGDisplayCreateImage") else { return nil }
        return unsafeBitCast(s, to: DisplayCreateImage.self)
    }()
    static func image(_ p: UnsafeMutableRawPointer?) -> CGImage? {
        guard let p else { return nil }
        return Unmanaged<CGImage>.fromOpaque(p).takeRetainedValue()
    }
}

/// What is really on screen, screensaver included. Tests showed that an on-screen
/// CGWindowListCreateImage taken while the saver runs captures the saver itself. Used to learn
/// which of the host's views macOS shows, and to notice a picture that has stopped changing.
/// Call off the main thread: each capture asks the window server.
enum MeltOnScreen {
    private static let onScreenOnly: UInt32 = 1 << 0, bestResolution: UInt32 = 1 << 3, nominal: UInt32 = 1 << 4

    /// pixelRect: in the display's pixels, top-left origin. scale: pixels per point.
    private static func grab(_ d: CGDirectDisplayID, pixelRect r: CGRect, scale: CGFloat, best: Bool) -> CGImage? {
        guard let f = LegacyCG.windowListCreateImage else { return nil }
        let b = CGDisplayBounds(d)
        let rect = CGRect(x: b.minX + r.minX / scale, y: b.minY + r.minY / scale,
                          width: r.width / scale, height: r.height / scale)
        return LegacyCG.image(f(rect, onScreenOnly, kCGNullWindowID, best ? bestResolution : nominal))
    }

    /// RGBA bytes of img drawn at w x h, in the image's own colour space when possible
    private static func pixels(_ img: CGImage, _ w: Int, _ h: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let space = (img.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }) ?? CGColorSpaceCreateDeviceRGB()
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = w == img.width && h == img.height ? .none : .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? px : nil
    }

    /// The view code stamped by melt_show in the bottom-left corner, or nil with what was seen.
    /// The patches: pixels x 4..<8 (code) and 8..<12 (opposite), rows outH-8..<outH-4.
    static func cornerCode(_ d: CGDirectDisplayID, pixelHeight h: Int, scale: CGFloat) -> (Int?, String) {
        let n = 16
        guard let img = grab(d, pixelRect: CGRect(x: 0, y: h - n, width: n, height: n), scale: scale, best: true) else {
            return (nil, "no screenshot")
        }
        guard let px = pixels(img, n, n) else { return (nil, "unreadable screenshot") }
        let row = 10                                           // pixel row h - 6, inside the patches
        func at(_ x: Int) -> [Float] { (0..<3).map { Float(px[(row * n + x) * 4 + $0]) / 255 } }
        let a = at(6), b = at(10)
        let seen = String(format: "corner %.2f,%.2f,%.2f / %.2f,%.2f,%.2f (%dx%d)", a[0], a[1], a[2], b[0], b[1], b[2], img.width, img.height)
        var code = 0
        for i in 0..<3 {
            guard abs(a[i] - b[i]) > 0.4 else { return (nil, seen) }
            if a[i] > b[i] { code |= 1 << i }
        }
        return (code, seen)
    }

    /// 32 x 20 RGB thumbnail of the whole display as shown, values 0...1
    static func thumb(_ d: CGDirectDisplayID) -> [Float]? {
        let b = CGDisplayBounds(d)
        guard let img = grab(d, pixelRect: CGRect(origin: .zero, size: b.size), scale: 1, best: false),
              let px = pixels(img, 32, 20) else { return nil }
        var out = [Float]()
        out.reserveCapacity(32 * 20 * 3)
        for i in 0..<(32 * 20) { for c in 0..<3 { out.append(Float(px[i * 4 + c]) / 255) } }
        return out
    }

    static func change(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var s: Float = 0
        for i in 0..<a.count { s += abs(a[i] - b[i]) }
        return s / Float(a.count)
    }
}

enum MeltCapture {
    /// The screen under the screensaver on one display, at width x height pixels. Retries a few
    /// times if the result is black (the shield window can appear a moment after the saver starts).
    static func capture(displayID: CGDirectDisplayID, width: Int, height: Int) async -> CGImage? {
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 400_000_000) }
            if let img = await captureSCK(displayID: displayID, width: width, height: height) {
                if !isBlack(img) {
                    MeltLog.write("capture: ScreenCaptureKit \(img.width)x\(img.height) (try \(attempt + 1))")
                    return img
                }
                MeltLog.write("capture: ScreenCaptureKit image is black (try \(attempt + 1))")
            }
            if let img = captureLegacy(displayID: displayID), !isBlack(img) {
                MeltLog.write("capture: legacy CoreGraphics \(img.width)x\(img.height) (try \(attempt + 1))")
                return img
            }
        }
        return nil
    }

    /// Like capture(), but waits out macOS's screensaver start animation. On macOS 26 the windows
    /// (and any desktop-picture app) shrink back for a moment as the saver starts, so a capture taken
    /// right away shows a shrunk desktop with the system wallpaper around it (seen 2026-12-06). This
    /// captures every ~0.5 s until two in a row match, or until `limit` seconds have passed.
    static func captureSettled(displayID: CGDirectDisplayID, width: Int, height: Int,
                               limit: CFTimeInterval = 3.5) async -> CGImage? {
        let start = CACurrentMediaTime()
        var last: CGImage?
        var lastThumb: [Float]?
        for n in 0..<12 {
            guard let img = await capture(displayID: displayID, width: width, height: height) else { return last }
            let t = CACurrentMediaTime() - start
            let th = thumb(img)
            if let prev = lastThumb {
                var d: Float = 0
                for i in 0..<th.count { d += abs(th[i] - prev[i]) }
                d /= Float(th.count)
                MeltLog.write(String(format: "capture %d on %u at %.2f s: change from the last one %.4f", n, displayID, t, d))
                if d < 0.004 { return img }
            } else {
                MeltLog.write(String(format: "capture %d on %u at %.2f s", n, displayID, t))
            }
            if t > limit { MeltLog.write("capture on \(displayID): still changing; using the last one"); return img }
            last = img
            lastThumb = th
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return last
    }

    /// 64 x 40 grey thumbnail, values 0...1
    private static func thumb(_ img: CGImage) -> [Float] {
        let w = 64, h = 40
        var px = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? px.map { Float($0) / 255 } : []
    }

    private static func captureSCK(displayID: CGDirectDisplayID, width: Int, height: Int) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                MeltLog.write("capture: display \(displayID) not offered by ScreenCaptureKit")
                return nil
            }
            let me = getpid()
            let apps = content.applications.filter { $0.bundleIdentifier == "com.apple.loginwindow" || $0.processID == me }
            let filter: SCContentFilter
            if apps.contains(where: { $0.bundleIdentifier == "com.apple.loginwindow" }) {
                // Leave out every loginwindow window, including a shield that appears late
                filter = SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
            } else {
                let level = Int(CGWindowLevelForKey(.screenSaverWindow))
                let wins = content.windows.filter { $0.windowLayer >= level || $0.owningApplication?.processID == me }
                filter = SCContentFilter(display: display, excludingWindows: wins)
            }
            let cfg = SCStreamConfiguration()
            cfg.width = width
            cfg.height = height
            cfg.showsCursor = false
            cfg.captureResolution = .best
            cfg.showsCursor = false              // the early capture happens while the cursor still shows
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            let ns = error as NSError
            MeltLog.write("capture: ScreenCaptureKit error \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            return nil
        }
    }

    private static func captureLegacy(displayID: CGDirectDisplayID) -> CGImage? {
        let bounds = CGDisplayBounds(displayID)
        let belowWindow: UInt32 = 1 << 2, bestResolution: UInt32 = 1 << 3
        let shield = MeltShield.windows()
        if let lowest = shield.first, let f = LegacyCG.windowListCreateImage {
            // Everything below the lowest shield window
            return LegacyCG.image(f(bounds, belowWindow, lowest.id, bestResolution))
        }
        if shield.isEmpty, let g = LegacyCG.displayCreateImage {
            return LegacyCG.image(g(displayID))
        }
        return nil
    }

    /// Mean brightness of a 32 x 32 thumbnail below 0.02.
    static func isBlack(_ img: CGImage) -> Bool {
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return false }
        var sum = 0
        for i in 0..<(n * n) { sum += 299 * Int(px[i * 4]) + 587 * Int(px[i * 4 + 1]) + 114 * Int(px[i * 4 + 2]) }
        return Double(sum) / Double(n * n * 1000 * 255) < 0.02
    }
}
