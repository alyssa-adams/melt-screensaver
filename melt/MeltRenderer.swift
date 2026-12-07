// The melt on the GPU: one renderer per display. Used by the screensaver and by the render test.

import CoreGraphics
import Foundation
import Metal

struct MeltStepUniforms {
    var resX: Float = 0, resY: Float = 0, frame: Float = 0, dt: Float = 0
    var time: Float = 0, delay: Float = 0, buildUp: Float = 0, seed: Float = 0
    var wfSpacing: Float = 0, wfCover: Float = 0, wfEdge: Float = 0, wfStagger: Float = 0
    var brightPow: Float = 0, dripVar: Float = 0
    var gravity: Float = 0, maxSpeed: Float = 0, drag: Float = 0, wobble: Float = 0, smooth: Float = 0
    var bhSpeed: Float = 0, bhSpread: Float = 0, bhSat: Float = 0, bhBright: Float = 0
}

struct MeltShowUniforms {
    var outW: Float = 0, outH: Float = 0, t: Float = 0, ramp: Float = 0
    var hue: Float = 0, hueSpeed: Float = 0, hueScale: Float = 0, chroma: Float = 0
    var mark: Float = -1            // >= 0: stamp this view code in the corner (see melt_show)
}

struct MeltInitUniforms {
    var simW: Float = 0, simH: Float = 0
}

enum MeltError: Error, CustomStringConvertible {
    case shader(String)
    case resource(String)
    var description: String {
        switch self {
        case .shader(let s): return "shader: \(s)"
        case .resource(let s): return "resource: \(s)"
        }
    }
}

/// Compiled pipelines, made once per GPU and shared by every renderer in the process.
final class MeltPipelines {
    let initPSO: MTLRenderPipelineState
    let columnsPSO: MTLRenderPipelineState
    let stepPSO: MTLRenderPipelineState
    let showPSO: MTLRenderPipelineState

    private static var cache: [UInt64: MeltPipelines] = [:]
    private static let lock = NSLock()

    static func get(_ device: MTLDevice) throws -> MeltPipelines {
        lock.lock(); defer { lock.unlock() }
        if let p = cache[device.registryID] { return p }
        let p = try MeltPipelines(device)
        cache[device.registryID] = p
        return p
    }

    private init(_ device: MTLDevice) throws {
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: meltShaderSource, options: MTLCompileOptions())
        } catch {
            throw MeltError.shader("\(error)")
        }
        guard let v = lib.makeFunction(name: "melt_vertex") else { throw MeltError.shader("no melt_vertex") }
        func make(_ name: String, _ formats: [MTLPixelFormat]) throws -> MTLRenderPipelineState {
            guard let f = lib.makeFunction(name: name) else { throw MeltError.shader("no \(name)") }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = v
            d.fragmentFunction = f
            for (i, fmt) in formats.enumerated() { d.colorAttachments[i].pixelFormat = fmt }
            do { return try device.makeRenderPipelineState(descriptor: d) } catch { throw MeltError.shader("\(name): \(error)") }
        }
        initPSO = try make("melt_init", [.rgba8Unorm, .rg8Unorm])
        columnsPSO = try make("melt_columns", [.rgba32Float])
        stepPSO = try make("melt_step", [.rgba8Unorm, .rg8Unorm])
        showPSO = try make("melt_show", [.bgra8Unorm])
    }
}

final class MeltRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let simW: Int, simH: Int
    let seed: Float
    var settings: MeltSettings
    private(set) var time: Float = 0

    private let pipes: MeltPipelines
    private let orig: MTLTexture
    private let state: [MTLTexture]
    private let extra: [MTLTexture]
    private let columns: MTLTexture       // per-column waterfall values, fixed for the run
    private var cur = 0
    private var frame: Float = 0

    /// image: the screenshot, drawn into an origW x origH texture in `space`.
    /// The simulation runs at simW x simH.
    init(device: MTLDevice, queue: MTLCommandQueue, image: CGImage, space: CGColorSpace,
         origW: Int, origH: Int, simW: Int, simH: Int, settings: MeltSettings, seed: Float) throws {
        self.device = device
        self.queue = queue
        self.simW = simW
        self.simH = simH
        self.settings = settings
        self.seed = seed
        pipes = try MeltPipelines.get(device)

        // The screenshot, at output resolution, in the layer's colour space
        let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: origW, height: origH, mipmapped: false)
        od.usage = .shaderRead
        od.storageMode = .managed
        guard let o = device.makeTexture(descriptor: od) else { throw MeltError.resource("screenshot texture") }
        guard MeltRenderer.upload(image, to: o, space: space) else { throw MeltError.resource("screenshot upload") }
        orig = o

        func simTex(_ fmt: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: simW, height: simH, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { throw MeltError.resource("simulation texture") }
            return t
        }
        state = [try simTex(.rgba8Unorm), try simTex(.rgba8Unorm)]
        extra = [try simTex(.rg8Unorm), try simTex(.rg8Unorm)]
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: simW, height: 1, mipmapped: false)
        cd.usage = [.renderTarget, .shaderRead]
        cd.storageMode = .private
        guard let c = device.makeTexture(descriptor: cd) else { throw MeltError.resource("column texture") }
        columns = c

        // Copy the screenshot into the simulation
        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: MeltRenderer.pass(state[0], extra[0])) else {
            throw MeltError.resource("init pass")
        }
        enc.setRenderPipelineState(pipes.initPSO)
        var u = MeltInitUniforms(simW: Float(simW), simH: Float(simH))
        enc.setFragmentBytes(&u, length: MemoryLayout<MeltInitUniforms>.stride, index: 0)
        enc.setFragmentTexture(orig, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        // The waterfall placement for this run
        let cp = MTLRenderPassDescriptor()
        cp.colorAttachments[0].texture = columns
        cp.colorAttachments[0].loadAction = .dontCare
        cp.colorAttachments[0].storeAction = .store
        guard let ce = cb.makeRenderCommandEncoder(descriptor: cp) else { throw MeltError.resource("column pass") }
        var cu = stepUniforms(dt: 0)
        ce.setRenderPipelineState(pipes.columnsPSO)
        ce.setFragmentBytes(&cu, length: MemoryLayout<MeltStepUniforms>.stride, index: 0)
        ce.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        ce.endEncoding()
        cb.commit()
    }

    private func stepUniforms(dt: Float) -> MeltStepUniforms {
        let s = settings
        let k = Float(simH) / MeltSettings.referenceHeight     // playground pixels -> simulation pixels
        var u = MeltStepUniforms()
        u.resX = Float(simW); u.resY = Float(simH); u.frame = frame; u.dt = dt
        u.time = time; u.delay = s.delay; u.buildUp = s.buildUp; u.seed = seed
        u.wfSpacing = s.wfSpacing * k; u.wfCover = s.wfCover; u.wfEdge = s.wfEdge; u.wfStagger = s.wfStagger
        u.brightPow = s.brightPow; u.dripVar = s.dripVar
        u.gravity = s.gravity * k; u.maxSpeed = s.maxSpeed * k; u.drag = s.drag; u.wobble = s.wobble; u.smooth = s.smooth
        u.bhSpeed = s.bhSpeed; u.bhSpread = s.bhSpread; u.bhSat = s.bhSat; u.bhBright = s.bhBright
        return u
    }

    private static func pass(_ a: MTLTexture, _ b: MTLTexture) -> MTLRenderPassDescriptor {
        let rp = MTLRenderPassDescriptor()
        for (i, t) in [a, b].enumerated() {
            rp.colorAttachments[i].texture = t
            rp.colorAttachments[i].loadAction = .dontCare
            rp.colorAttachments[i].storeAction = .store
        }
        return rp
    }

    /// Draws the image into BGRA bytes in `space` (no colour change when it is the image's own space)
    /// and uploads them.
    static func upload(_ image: CGImage, to tex: MTLTexture, space: CGColorSpace) -> Bool {
        let w = tex.width, h = tex.height, row = w * 4
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: row, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = ctx.data else { return false }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: row)
        return true
    }

    /// The colour space to draw in: the screenshot's own, when a bitmap can use it.
    static func space(for image: CGImage) -> CGColorSpace {
        if let s = image.colorSpace, s.supportsOutput, s.model == .rgb { return s }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    var ramp: Float {
        let x = (time - settings.delay) / settings.buildUp
        return x <= 0 ? 0 : x >= 1 ? 1 : x * x * (3 - 2 * x)
    }

    /// Advances the melt by dt seconds.
    func encodeStep(_ cb: MTLCommandBuffer, dt: Float) {
        time += dt
        frame += 1
        let dst = 1 - cur
        guard let enc = cb.makeRenderCommandEncoder(descriptor: MeltRenderer.pass(state[dst], extra[dst])) else { return }
        var u = stepUniforms(dt: dt)
        enc.setRenderPipelineState(pipes.stepPSO)
        enc.setFragmentBytes(&u, length: MemoryLayout<MeltStepUniforms>.stride, index: 0)
        enc.setFragmentTexture(state[cur], index: 0)
        enc.setFragmentTexture(extra[cur], index: 1)
        enc.setFragmentTexture(columns, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cur = dst
    }

    /// Draws the current melt into target (a .bgra8Unorm texture, normally the screen's drawable).
    /// mark >= 0 stamps that code in the bottom-left corner, so a screenshot can tell which view
    /// is on screen.
    func encodeShow(_ cb: MTLCommandBuffer, into target: MTLTexture, mark: Int = -1) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        let s = settings
        var u = MeltShowUniforms()
        u.outW = Float(target.width); u.outH = Float(target.height); u.t = time; u.ramp = ramp
        u.hue = s.hue; u.hueSpeed = s.hueSpeed; u.hueScale = s.hueScale
        u.chroma = s.chroma * Float(target.height) / MeltSettings.referenceHeight
        u.mark = Float(mark)
        enc.setRenderPipelineState(pipes.showPSO)
        enc.setFragmentBytes(&u, length: MemoryLayout<MeltShowUniforms>.stride, index: 0)
        enc.setFragmentTexture(state[cur], index: 0)
        enc.setFragmentTexture(extra[cur], index: 1)
        enc.setFragmentTexture(orig, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
