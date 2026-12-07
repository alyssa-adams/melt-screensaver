// Melt.saver: melts a still of the screen it starts on. One instance per display.
//
// Guards against the macOS 26 screensaver bugs:
//   - Instances keep running after the screensaver ends (FB19204084). Each instance draws only
//     while the loginwindow shield windows exist, frees its GPU memory when the saver stops, and
//     does NOT exit the host on "willstop": exiting made macOS relaunch the host with hidden
//     instances.
//   - A reused host gives each display several views (new and old ones, and the System Settings
//     preview, which can arrive with isPreview = false and full-screen bounds), and only one is
//     on screen. MeltShow draws into all of them, finds the visible one with a screenshot, and
//     then draws only into that one.
//   - With no shield present (the System Settings preview), it draws small and stops after a minute.
// It must not check its window's visibility: the host's windows (NSServiceViewControllerWindow at
// the lowest window level, shown remotely through the shield) always report "not visible".
// An early version drew nothing on any screen because of such a check.

import AppKit
import Metal
import QuartzCore
import ScreenSaver

final class MeltMetalView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
}

/// Output and simulation sizes for one display
struct MeltSizes: Equatable {
    let outW, outH, simW, simH: Int

    static func full(_ screen: NSScreen, points: CGSize? = nil) -> MeltSizes {
        let size = points ?? screen.frame.size
        let scale = screen.backingScaleFactor
        let w = Int(size.width * scale), h = Int(size.height * scale)
        let div = max(1, Int(scale.rounded()))        // simulate at point resolution
        return MeltSizes(outW: w, outH: h, simW: w / div, simH: h / div)
    }
    static func small(_ points: CGSize) -> MeltSizes {
        let f = min(1, 640 / points.width)
        let w = max(16, Int(points.width * f)), h = max(16, Int(points.height * f))
        return MeltSizes(outW: w, outH: h, simW: w, simH: h)
    }
}

func meltDisplayID(_ screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
}

/// The GPU that drives this display (MTLCreateSystemDefaultDevice would wake the AMD GPU)
func meltDevice(_ d: CGDirectDisplayID) -> MTLDevice? {
    CGDirectDisplayCopyCurrentMetalDevice(d) ?? MTLCopyAllDevices().first(where: { $0.isLowPower }) ?? MTLCopyAllDevices().first
}

/// One capture and renderer per display, shared by every saver view in this host process.
/// macOS creates views at different moments (some before its start animation, some during it,
/// and a reused host keeps old views that start again). Sharing means they all start from the
/// same picture, taken as early as possible, and hand the melt over to each other without a jump.
enum MeltStage {
    struct Entry {
        let renderer: MeltRenderer
        let space: CGColorSpace
        let sizes: MeltSizes
        let at: CFTimeInterval
        var validUntil: CFTimeInterval
        let how: String
    }
    private struct Pending { let sizes: MeltSizes; let since: CFTimeInterval; var waiters: [(Entry?) -> Void] }
    private static var ready: [CGDirectDisplayID: Entry] = [:]
    private static var pending: [CGDirectDisplayID: Pending] = [:]
    private static var gen = 0

    static func fresh(_ d: CGDirectDisplayID, _ sz: MeltSizes) -> Entry? {
        guard let e = ready[d] else { return nil }
        if CACurrentMediaTime() > e.validUntil || e.sizes != sz { ready[d] = nil; return nil }
        return e
    }

    static func isPending(_ d: CGDirectDisplayID, _ sz: MeltSizes) -> Bool {
        guard let p = pending[d] else { return false }
        return p.sizes == sz && CACurrentMediaTime() - p.since < 4
    }

    /// A renderer for display d, on the main thread: a fresh one at once, else the one being
    /// made, else a new capture (`settled`: wait until the screen stops changing first).
    static func request(_ d: CGDirectDisplayID, _ sz: MeltSizes, settings: MeltSettings, settled: Bool,
                        validFor: CFTimeInterval, how: String, done: @escaping (Entry?) -> Void) {
        if let e = fresh(d, sz) { done(e); return }
        if isPending(d, sz), var p = pending[d] { p.waiters.append(done); pending[d] = p; return }
        guard let device = meltDevice(d), let queue = device.makeCommandQueue() else { done(nil); return }
        let since = CACurrentMediaTime()
        pending[d] = Pending(sizes: sz, since: since, waiters: [done])
        let g = gen
        Task { @MainActor in
            let made = await make(display: d, sizes: sz, device: device, queue: queue, settings: settings,
                                  settled: settled)
            guard g == gen, let p = pending[d], p.since == since else { return }      // cleared or replaced meanwhile
            pending[d] = nil
            var entry: Entry?
            if let (r, space) = made {
                let now = CACurrentMediaTime()
                entry = Entry(renderer: r, space: space, sizes: sz, at: now, validUntil: now + validFor, how: how)
                ready[d] = entry
                MeltLog.write(String(format: "%@ for display %u ready in %.0f ms", how, d, (now - since) * 1000))
            }
            p.waiters.forEach { $0(entry) }
        }
    }

    /// Keeps display d's renderer while the saver runs, for views that start later
    static func hold(_ d: CGDirectDisplayID) { ready[d]?.validUntil = .greatestFiniteMagnitude }

    /// The saver stopped: free everything
    static func clear() {
        gen += 1
        ready = [:]
        MeltShow.clearAll()
        let waiting = pending.values.flatMap { $0.waiters }
        pending = [:]
        waiting.forEach { $0(nil) }
    }

    static func dropExpired() {
        let now = CACurrentMediaTime()
        for (d, e) in ready where now > e.validUntil {
            ready[d] = nil
            MeltLog.write("\(e.how) for display \(d) unused; freed")
        }
    }

    /// Captures the display and builds a renderer for it, off the main thread.
    static func make(display did: CGDirectDisplayID, sizes sz: MeltSizes, device: MTLDevice, queue: MTLCommandQueue,
                     settings: MeltSettings, settled: Bool) async -> (MeltRenderer, CGColorSpace)? {
        let captured = settled ? await MeltCapture.captureSettled(displayID: did, width: sz.outW, height: sz.outH)
                               : await MeltCapture.capture(displayID: did, width: sz.outW, height: sz.outH)
        guard let image = captured else { MeltLog.write("capture failed on display \(did)"); return nil }
        let space = MeltRenderer.space(for: image)
        let seed = Float(Int.random(in: 0..<100_000))
        let made: Result<MeltRenderer, Error> = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Result {
                    try MeltRenderer(device: device, queue: queue, image: image, space: space,
                                     origW: sz.outW, origH: sz.outH, simW: sz.simW, simH: sz.simH,
                                     settings: settings, seed: seed)
                })
            }
        }
        switch made {
        case .success(let r): return (r, space)
        case .failure(let e): MeltLog.write("renderer failed on display \(did): \(e)"); return nil
        }
    }
}

/// Takes the screenshot just before the screensaver is due, while the desktop still looks
/// normal. On macOS 26 the windows shrink away for a moment as the saver starts (seen
/// 2026-12-06), and a reused host creates its views only after that has begun, so a capture
/// taken at the start can be too late to cover it. Checks the idle time once a second (four
/// times a second in the last few seconds); costs nothing measurable. A saver started by hand
/// or by a hot corner can't be foreseen and starts from a capture taken then.
enum MeltIdle {
    private static var timer: Timer?
    private static var lastIdle: Double = 0
    private static var captured = false
    private static let lead: Double = 1.6           // seconds before the start

    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Seconds of idle before the screensaver starts: System Settings if readable from here,
    /// else what the last starts showed, else 600.
    static var idleTime: (Double, String) {
        if let n = CFPreferencesCopyValue("idleTime" as CFString, "com.apple.screensaver" as CFString,
                                          kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? NSNumber {
            return (n.doubleValue, "settings")
        }
        let learned = UserDefaults.standard.double(forKey: "learnedIdleTime")
        return learned > 0 ? (learned, "learned from the last start") : (600, "default")
    }

    static func learn(atStart idle: Double) {
        guard idle >= 55 else { return }               // started by hand or a hot corner
        let t = (idle / 60).rounded() * 60
        if UserDefaults.standard.double(forKey: "learnedIdleTime") != t {
            UserDefaults.standard.set(t, forKey: "learnedIdleTime")
            MeltLog.write("learned: the screensaver starts after \(Int(t)) s idle")
        }
    }

    static func start() {
        guard timer == nil else { return }
        let (t, from) = idleTime
        MeltLog.write("idle watch on: screensaver due after \(Int(t)) s idle (\(from)); idle now \(Int(idleSeconds)) s")
        schedule(1)
    }

    private static func schedule(_ s: Double) {
        let t = Timer(timeInterval: s, repeats: false) { _ in tick() }
        t.tolerance = s * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private static func tick() {
        let idle = idleSeconds
        if idle + 0.5 < lastIdle {                      // the user is back
            if captured { MeltLog.write("activity again; the capture before the start is dropped") }
            captured = false
        }
        lastIdle = idle
        MeltStage.dropExpired()
        let (t, _) = idleTime
        let due = t - lead
        if t > 0, !captured, idle >= due, idle < due + 5, !MeltShow.anyRunning {
            captured = true
            MeltLog.write(String(format: "idle %.1f s: capturing every screen before the screensaver starts", idle))
            for screen in NSScreen.screens {
                MeltStage.request(meltDisplayID(screen), MeltSizes.full(screen), settings: MeltSettings(), settled: false,
                                  validFor: lead + 8, how: "capture before the start") { _ in }
            }
        }
        schedule(t > 0 && !captured && idle >= due - 3 && idle < due ? 0.25 : 1)
    }
}

/// The melt on one display, drawn by one clock into every full-size view macOS has put there.
///
/// When macOS reuses the screensaver host (every start after the first), each display gets two
/// or three views: a new one, plus old ones from earlier runs that are started again. Only one
/// is on screen, and which one is not known in advance. macOS also stops calling animateOneFrame
/// on some old views a second or two in. So a timer here, not animateOneFrame, steps the melt
/// once per frame and draws it into every view on the display. (So far the newest view has
/// always been the one on screen; this is a safeguard.)
/// For the first seconds each view stamps a code in a corner, and a tiny screenshot tells which
/// one is on screen; from then on only that one is drawn. A picture that stops changing on
/// screen is logged ("FROZEN") and the check runs again.
final class MeltShow {
    private final class Weak { weak var view: MeltSaverView?; init(_ v: MeltSaverView) { view = v } }

    private static var shows: [CGDirectDisplayID: MeltShow] = [:]
    private static var clock: Timer?
    static var anyRunning: Bool { !shows.isEmpty }

    let display: CGDirectDisplayID
    let renderer: MeltRenderer
    private let settings: MeltSettings
    private var views: [Weak] = []
    private weak var visible: MeltSaverView?      // the view found on screen
    private var marking = true                     // views stamp their code in the corner
    private var idChecks: [CFTimeInterval] = []    // show ages at which to read the corner
    private var nextFreezeCheck: CFTimeInterval = 10
    private var lastThumb: [Float]?
    private var lastThumbAt: CFTimeInterval = 0
    private var lastThumbFrames = 0
    private var looking = false                    // an on-screen check is in progress
    private let startedAt = CACurrentMediaTime()
    private var lastFrameAt: CFTimeInterval = 0
    private var drawn = 0, busy = 0, noDrawable = 0
    private var nextReport: CFTimeInterval = 5
    private var lastTargets = ""
    private let inFlight = DispatchSemaphore(value: 2)

    private init(display: CGDirectDisplayID, renderer: MeltRenderer, settings: MeltSettings) {
        self.display = display
        self.renderer = renderer
        self.settings = settings
    }

    // MARK: views come and go

    /// A view starts drawing the melt on display d. It joins the display's show (or starts one)
    /// and gets a frame at once.
    static func attach(_ v: MeltSaverView, display d: CGDirectDisplayID, renderer r: MeltRenderer, settings: MeltSettings) {
        let show: MeltShow
        if let s = shows[d] {
            show = s
        } else {
            show = MeltShow(display: d, renderer: r, settings: settings)
            shows[d] = show
            startClock()
        }
        if show.renderer !== r { v.log("joins display \(d), which already melts from another capture; it shows that one") }
        show.add(v)
        show.tick(CACurrentMediaTime())
    }

    static func detach(_ v: MeltSaverView, display d: CGDirectDisplayID) {
        guard let s = shows[d] else { return }
        s.views.removeAll { $0.view == nil || $0.view === v }
        if s.views.isEmpty { shows[d] = nil }
        if shows.isEmpty { stopClock() }
    }

    static func clearAll() {
        shows = [:]
        stopClock()
    }

    private func add(_ v: MeltSaverView) {
        guard !views.contains(where: { $0.view === v }) else { return }
        let used = Set(views.compactMap { $0.view?.markCode })
        v.markCode = (0..<8).first { !used.contains($0) } ?? -1
        views.append(Weak(v))
        v.log("joins display \(display) as code \(v.markCode): \(v.windowInfo)")
        identify(because: views.count == 1 ? "the melt starts" : "a view joined")
    }

    /// Stamp codes and read the corner 2 s and 8 s from now
    private func identify(because why: String) {
        let age = CACurrentMediaTime() - startedAt
        marking = true
        visible = nil
        idChecks = [age + 2, age + 8]
        MeltLog.write("display \(display): looking for the view on screen (\(why))")
    }

    // MARK: the clock

    private static func startClock() {
        guard clock == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in tickAll() }
        t.tolerance = 0.002
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }

    private static func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    /// Also called from animateOneFrame, in case the timer is ever held back; frames are paced
    /// in tick, so extra calls draw nothing.
    static func tickAll() {
        let now = CACurrentMediaTime()
        for s in Array(shows.values) where shows[s.display] === s { s.tick(now) }
    }

    private func tick(_ now: CFTimeInterval) {
        views.removeAll { !($0.view?.isLive ?? false) }
        if views.isEmpty {
            if MeltShow.shows[display] === self { MeltShow.shows[display] = nil }
            if MeltShow.shows.isEmpty { MeltShow.stopClock() }
            return
        }
        let age = now - startedAt
        // The screensaver is over when macOS's cover windows are gone
        if age > 3 && !MeltShield.present(maxAge: 1) {
            views.compactMap { $0.view }.forEach { $0.end("shield gone") }
            return
        }
        check(age: age, now: now)
        if age >= nextReport {
            MeltLog.write("display \(display): frames drawn \(drawn), skipped: GPU busy \(busy), no drawable \(noDrawable); \(lastTargets)")
            nextReport = age + (age < 60 ? 55 : 600)
        }
        let fps = age > settings.restAfter ? settings.restFPS : settings.fps
        guard now - lastFrameAt >= 1 / fps - 0.006 else { return }
        draw(now: now, fps: fps)
    }

    // MARK: drawing

    private var targets: [MeltSaverView] {
        let all = views.compactMap { $0.view }
        if !marking, let v = visible {
            if all.contains(where: { $0 === v }) { return [v] }
            identify(because: "the view on screen went away")
        }
        // While looking, every view; a view that keeps making us wait for a drawable is left out
        let ok = all.filter { $0.stalls < 3 }
        return ok.isEmpty ? all : ok
    }

    private func draw(now: CFTimeInterval, fps: Double) {
        let list = targets
        let names = list.map { "#\($0.id)" }.joined(separator: " ")
        let desc = (list.count == 1 && !marking ? "drawing into \(names) (the one on screen)" : "drawing into \(names)")
            + (marking ? ", codes in the corner" : "")
        if desc != lastTargets {
            MeltLog.write("display \(display): \(desc)")
            lastTargets = desc
        }
        guard inFlight.wait(timeout: .now()) == .success else { busy += 1; return }
        guard let cb = renderer.queue.makeCommandBuffer() else { inFlight.signal(); return }
        lastFrameAt = now
        drawn += 1
        renderer.encodeStep(cb, dt: Float(1 / settings.fps))      // same step per frame; resting just slows it
        var inTransaction: [(MeltSaverView, CAMetalDrawable)] = []
        for v in list {
            guard let d = v.nextDrawable() else { noDrawable += 1; continue }
            if v.presentsInTransaction {
                inTransaction.append((v, d))
            } else {
                renderer.encodeShow(cb, into: d.texture, mark: marking ? v.markCode : -1)
                cb.present(d, afterMinimumDuration: 1 / fps)
            }
        }
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }
        cb.commit()
        // A view's first frame (or every frame, once its picture froze with ordinary presents)
        // goes up together with a Core Animation transaction; queued after the step above
        for (v, d) in inTransaction { v.presentInTransaction(renderer, d, mark: marking ? v.markCode : -1) }
    }

    // MARK: what is really on screen

    private func check(age: CFTimeInterval, now: CFTimeInterval) {
        guard !looking, let any = views.first?.view else { return }
        let d = display
        if let t = idChecks.first, age >= t {
            idChecks.removeFirst()
            let h = any.pixelHeight
            let scale = CGFloat(h) / max(1, CGDisplayBounds(d).height)
            looking = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let (code, seen) = MeltOnScreen.cornerCode(d, pixelHeight: h, scale: scale)
                DispatchQueue.main.async { self?.found(code, seen, age: age) }
            }
            return
        }
        if age >= nextFreezeCheck {
            nextFreezeCheck = age < 55 ? age + 10 : age + 600
            let frames = drawn
            looking = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let th = MeltOnScreen.thumb(d)
                DispatchQueue.main.async { self?.compare(th, frames: frames, age: age) }
            }
        }
    }

    private func found(_ code: Int?, _ seen: String, age: CFTimeInterval) {
        looking = false
        guard MeltShow.shows[display] === self else { return }
        let last = idChecks.isEmpty
        if let c = code, let v = views.compactMap({ $0.view }).first(where: { $0.markCode == c }) {
            MeltLog.write(String(format: "display %u at %.1f s: on screen is #%d (code %d; %@)", display, age, v.id, c, seen))
            visible = v
            if last {
                marking = false
                MeltLog.write("display \(display): from now on drawing only into #\(v.id)")
            }
        } else {
            MeltLog.write(String(format: "display %u at %.1f s: no view code on screen (%@)", display, age, seen))
            if last {
                marking = false
                visible = nil
                MeltLog.write("display \(display): can't tell which view is on screen; drawing into all of them")
            }
        }
    }

    private func compare(_ th: [Float]?, frames: Int, age: CFTimeInterval) {
        looking = false
        guard MeltShow.shows[display] === self else { return }
        guard let th else { MeltLog.write("display \(display): on-screen thumbnail failed"); return }
        defer { lastThumb = th; lastThumbAt = age; lastThumbFrames = frames }
        guard let prev = lastThumb, frames > lastThumbFrames else { return }
        let change = MeltOnScreen.change(prev, th)
        if change < 0.0005 {
            MeltLog.write(String(format: "display %u: FROZEN on screen, change %.5f over %.0f s, %d frames drawn meanwhile (%@)",
                                 display, change, age - lastThumbAt, frames - lastThumbFrames, lastTargets))
            // Frames are drawn but don't reach the screen: present them the way the first frame
            // (which does show) is presented. Only the view on screen, if known; else every view.
            let switching = (!marking ? visible.map { [$0] } : nil) ?? views.compactMap { $0.view }
            for v in switching where !v.syncPresent {
                v.syncPresent = true
                v.log("frames don't reach the screen; presenting every frame inside a Core Animation transaction")
            }
            identify(because: "the picture on screen stopped changing")
        } else if age < 70 {
            MeltLog.write(String(format: "display %u: on-screen change over %.0f s: %.4f", display, age - lastThumbAt, change))
        }
    }
}

@objc(MeltSaverView)
final class MeltSaverView: ScreenSaverView {
    private static var created = 0

    let id: Int
    private let metalView: MeltMetalView
    private let settings = MeltSettings()
    private var renderer: MeltRenderer?
    private var displayID: CGDirectDisplayID = 0
    private var running = false
    private var small = false            // preview: no shield on screen
    private var generation = 0           // bumps on every start; stale async work is dropped
    private var startedAt: CFTimeInterval = 0
    private var lastFrameAt: CFTimeInterval = 0
    private var shown = false            // the layer is visible with a picture in it
    private var appearedAt: CFTimeInterval = 0
    private var drawn = 0, busy = 0, noDrawable = 0     // for the log (small preview)
    private var nextReport: CFTimeInterval = 0
    private let inFlight = DispatchSemaphore(value: 2)

    // Used by MeltShow
    var markCode = -1                    // this view's code in the corner while MeltShow looks
    var syncPresent = false              // present every frame inside a CA transaction
    var stalls = 0                       // times nextDrawable kept us waiting
    var isLive: Bool { running && !small && renderer != nil }
    var presentsInTransaction: Bool { !shown || syncPresent }
    var pixelHeight: Int { Int(metalView.metalLayer.drawableSize.height) }
    var windowInfo: String {
        let w = window
        return "window \(w.map { String(describing: type(of: $0)) } ?? "none") level \(w?.level.rawValue ?? 0)"
            + " occlusion \(w?.occlusionState.rawValue ?? 0) view \(Int(metalView.frame.width))x\(Int(metalView.frame.height))"
            + " drawable \(Int(metalView.metalLayer.drawableSize.width))x\(Int(metalView.metalLayer.drawableSize.height))"
    }

    override init?(frame: NSRect, isPreview: Bool) {
        MeltSaverView.created += 1
        id = MeltSaverView.created
        metalView = MeltMetalView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = 1.0 / 60.0      // paced to settings.fps inside animateOneFrame
        metalView.autoresizingMask = [.width, .height]
        metalView.metalLayer.opacity = 0
        addSubview(metalView)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(willStop(_:)), name: .init("com.apple.screensaver.willstop"), object: nil)
        log("init isPreview=\(isPreview) frame=\(Int(frame.width))x\(Int(frame.height))")
        if !isPreview { MeltIdle.start() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }

    func log(_ s: String) { MeltLog.write("#\(id) \(s)") }

    private func configureLayer(device: MTLDevice, sizes sz: MeltSizes) {
        let layer = metalView.metalLayer
        if layer.device?.registryID != device.registryID { layer.device = device }
        if layer.pixelFormat != .bgra8Unorm { layer.pixelFormat = .bgra8Unorm }
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        let ds = CGSize(width: sz.outW, height: sz.outH)
        if layer.drawableSize != ds { layer.drawableSize = ds }
    }

    // MARK: before the start

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isPreview, !running, let screen = window?.screen else { return }
        appearedAt = CACurrentMediaTime()
        let did = meltDisplayID(screen)
        let sz = MeltSizes.full(screen, points: bounds.width > 1 ? bounds.size : nil)
        // A shield already up means macOS's start animation may be playing: a new capture then
        // waits until the screen stops changing
        let late = MeltShield.present(maxAge: 0) && MeltStage.fresh(did, sz) == nil && !MeltStage.isPending(did, sz)
        MeltStage.request(did, sz, settings: settings, settled: late, validFor: 6,
                          how: late ? "capture after the shield appeared" : "early capture") { [weak self] e in
            guard let self, let e, !self.running, self.window != nil, MeltShield.present(maxAge: 0.05) else { return }
            self.showStill(e, display: did)
        }
    }

    /// The untouched screenshot, on screen at once, before macOS calls startAnimation
    private func showStill(_ e: MeltStage.Entry, display did: CGDirectDisplayID) {
        guard !shown else { return }
        configureLayer(device: e.renderer.device, sizes: e.sizes)
        let layer = metalView.metalLayer
        layer.colorspace = e.space
        layer.presentsWithTransaction = true
        defer { layer.presentsWithTransaction = false }
        guard let drawable = layer.nextDrawable(), let cb = e.renderer.queue.makeCommandBuffer() else { return }
        e.renderer.encodeShow(cb, into: drawable.texture)
        cb.commit()
        cb.waitUntilScheduled()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        drawable.present()
        CATransaction.commit()
        shown = true
        displayID = did
        log(String(format: "still of the screen up %.0f ms after this view appeared (%@, %.0f ms old)",
                   (CACurrentMediaTime() - appearedAt) * 1000, e.how, (CACurrentMediaTime() - e.at) * 1000))
    }

    // MARK: start and stop

    override func startAnimation() {
        super.startAnimation()
        begin()
    }

    override func stopAnimation() {
        super.stopAnimation()
        end("stopAnimation")
    }

    @objc private func willStop(_ n: Notification) {
        end("willstop")
    }

    private func begin(force: Bool = false) {
        guard let screen = window?.screen ?? NSScreen.main else { log("start: no screen"); return }
        let did = meltDisplayID(screen)
        let isSmall = isPreview || !MeltShield.present(maxAge: 0)
        // macOS sometimes calls startAnimation twice in a row; don't throw away a start in progress
        if !force && running && did == displayID && isSmall == small && CACurrentMediaTime() - startedAt < 1.5 {
            log("start again within 1.5 s; ignored")
            return
        }
        generation += 1
        let gen = generation
        renderer = nil
        running = true
        startedAt = CACurrentMediaTime()
        lastFrameAt = 0
        drawn = 0; busy = 0; noDrawable = 0; nextReport = 0
        // Whatever is showing (a still, or the small preview) stays up until the first frame replaces it
        if shown && did != displayID { shown = false; setVisible(false) }
        if displayID != 0 { MeltShow.detach(self, display: displayID) }       // a restart joins afresh
        displayID = did
        small = isSmall
        let points = bounds.width > 1 && bounds.height > 1 ? bounds.size : CGSize(width: 320, height: 200)

        if small {
            let sz = MeltSizes.small(points)
            guard let device = meltDevice(did), let queue = device.makeCommandQueue() else { log("start: no Metal device"); return }
            configureLayer(device: device, sizes: sz)
            log("start display=\(did) small (no shield) out=\(sz.outW)x\(sz.outH) gpu=\(device.name)")
            let settings = self.settings
            Task { [weak self] in
                let made = await MeltStage.make(display: did, sizes: sz, device: device, queue: queue,
                                                settings: settings, settled: false)
                guard let self, gen == self.generation, self.running, self.renderer == nil, let (r, space) = made else { return }
                self.adopt(r, space, display: nil, how: "a small capture")
            }
            return
        }

        let sz = MeltSizes.full(screen, points: points)
        let idle = MeltIdle.idleSeconds
        MeltIdle.learn(atStart: idle)
        log(String(format: "start display=%u full out=%dx%d sim=%dx%d, idle %.1f s", did, sz.outW, sz.outH, sz.simW, sz.simH, idle))
        if let e = MeltStage.fresh(did, sz) {
            adopt(e.renderer, e.space, display: did, how: String(format: "the %@ (%.0f ms old)", e.how, (CACurrentMediaTime() - e.at) * 1000))
            return
        }
        let joining = MeltStage.isPending(did, sz)
        log(joining ? "waiting for the capture in progress" : "capturing now")
        MeltStage.request(did, sz, settings: settings, settled: !joining, validFor: 6, how: "capture at the start") { [weak self] e in
            guard let self, gen == self.generation, self.running, self.renderer == nil, let e else { return }
            self.adopt(e.renderer, e.space, display: did, how: "the \(e.how)")
        }
    }

    /// Starts drawing from r; `display` set = a shared renderer, kept for views that start later,
    /// and drawn by the display's MeltShow
    private func adopt(_ r: MeltRenderer, _ space: CGColorSpace, display: CGDirectDisplayID?, how: String) {
        if let d = display { MeltStage.hold(d) }
        if display != nil, let screen = window?.screen ?? NSScreen.main {       // (small: set up in begin)
            configureLayer(device: r.device, sizes: MeltSizes.full(screen, points: bounds.width > 1 ? bounds.size : nil))
        }
        metalView.metalLayer.colorspace = space
        renderer = r
        log("start from \(how)")
        if let d = display {
            MeltShow.attach(self, display: d, renderer: r, settings: settings)      // draws a frame at once
        } else {
            _ = drawFrame(r, now: CACurrentMediaTime(), fps: settings.fps)          // first frame right away
        }
    }

    func end(_ why: String, hide: Bool = true) {
        guard running || (shown && why != "preview minute over") else { return }
        let wasRunning = running
        running = false
        generation += 1
        renderer = nil                      // frees the GPU textures
        if hide { setVisible(false); shown = false }
        if why == "willstop" || why == "stopAnimation" || why == "shield gone" { MeltStage.clear() }
        MeltShow.detach(self, display: displayID)
        syncPresent = false
        stalls = 0
        if wasRunning { log("stop (\(why))") }
    }

    private func setVisible(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalView.metalLayer.opacity = on ? 1 : 0
        CATransaction.commit()
    }

    // MARK: frames

    override func animateOneFrame() {
        guard running else { return }
        let now = CACurrentMediaTime()
        let age = now - startedAt
        if !small {
            // Full size: MeltShow's clock draws. Until this view has its renderer, watch for the end.
            if renderer == nil && age > 3 && !MeltShield.present(maxAge: 1) { end("shield gone"); return }
            MeltShow.tickAll()
            return
        }
        // While small, look for the shield often at first: it is the moment to switch to full size
        let shield = MeltShield.present(maxAge: age < 5 ? 0.05 : 1)
        if shield && age < 5 { log("shield appeared; restarting full size"); begin(force: true); return }
        if age > 60 { end("preview minute over", hide: false); return }   // keeps the last frame
        guard let r = renderer else { return }
        if nextReport == 0 {
            nextReport = now + 5
            log("drawing small: \(windowInfo)")
        } else if now >= nextReport {
            log("frames drawn \(drawn), skipped: GPU busy \(busy), no drawable \(noDrawable)")
            nextReport = now + (age < 60 ? 55 : 600)
        }

        guard now - lastFrameAt >= 1 / settings.fps - 0.006 else { return }
        _ = drawFrame(r, now: now, fps: settings.fps)
    }

    // MARK: used by MeltShow (full size)

    /// The next drawable, set up for how it will be presented. Counts long waits: a layer that
    /// isn't composited anywhere can make nextDrawable block.
    func nextDrawable() -> CAMetalDrawable? {
        let layer = metalView.metalLayer
        layer.presentsWithTransaction = presentsInTransaction
        let t0 = CACurrentMediaTime()
        let d = layer.nextDrawable()
        let ms = (CACurrentMediaTime() - t0) * 1000
        if ms > 100 { stalls += 1; log(String(format: "waited %.0f ms for a drawable", ms)) }
        return d
    }

    /// Shows the current melt in d and puts it on screen inside a Core Animation transaction,
    /// together with the layer becoming visible (the first frame), or every frame when syncPresent.
    func presentInTransaction(_ r: MeltRenderer, _ d: CAMetalDrawable, mark: Int) {
        let layer = metalView.metalLayer
        guard let cb = r.queue.makeCommandBuffer() else { return }
        r.encodeShow(cb, into: d.texture, mark: mark)
        cb.commit()
        cb.waitUntilScheduled()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if layer.opacity != 1 { layer.opacity = 1 }
        d.present()
        CATransaction.commit()
        if !shown {
            shown = true
            log(String(format: "first frame on screen, %.0f ms after the start", (CACurrentMediaTime() - startedAt) * 1000))
        }
    }

    /// Small preview only: one melt step and one picture. If nothing is showing yet, the picture
    /// goes up together with the layer becoming visible, in one Core Animation transaction.
    private func drawFrame(_ r: MeltRenderer, now: CFTimeInterval, fps: Double) -> Bool {
        guard inFlight.wait(timeout: .now()) == .success else { busy += 1; return false }      // GPU behind: skip
        let layer = metalView.metalLayer
        let first = !shown
        layer.presentsWithTransaction = first
        defer { layer.presentsWithTransaction = false }
        guard let drawable = layer.nextDrawable(), let cb = r.queue.makeCommandBuffer() else {
            inFlight.signal()
            noDrawable += 1
            return false
        }
        drawn += 1
        lastFrameAt = now
        r.encodeStep(cb, dt: Float(1 / settings.fps))       // same step per frame; resting just slows it
        r.encodeShow(cb, into: drawable.texture)
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }
        if first {
            cb.commit()
            cb.waitUntilScheduled()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 1
            drawable.present()
            CATransaction.commit()
            shown = true
            log(String(format: "first frame on screen, %.0f ms after the start", (CACurrentMediaTime() - startedAt) * 1000))
        } else {
            cb.present(drawable, afterMinimumDuration: 1 / fps)
            cb.commit()
        }
        return true
    }

    override func draw(_ rect: NSRect) {
        NSColor.black.setFill()
        rect.fill()
    }
}
