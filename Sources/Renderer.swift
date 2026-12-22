import MetalKit
import ImageIO
import UniformTypeIdentifiers

// Shared with Shaders.swift: float4 members only.
private struct FieldParams { var a = SIMD4<Float>(), b = SIMD4<Float>(), wob = SIMD4<Float>() }
private struct LightParams {
    var a = SIMD4<Float>(), b = SIMD4<Float>(), c = SIMD4<Float>(), d = SIMD4<Float>()
    var r0 = SIMD4<Float>(), r1 = SIMD4<Float>(), r2 = SIMD4<Float>(), r3 = SIMD4<Float>()
    var e = SIMD4<Float>(), wob = SIMD4<Float>()
}
private struct PresentParams {
    var a = SIMD4<Float>(), b = SIMD4<Float>(), f0 = SIMD4<Float>(), f1 = SIMD4<Float>(), f2 = SIMD4<Float>()
    var r0 = SIMD4<Float>(), r1 = SIMD4<Float>(), r2 = SIMD4<Float>(), r3 = SIMD4<Float>()
}

/// Draws the performance. Asks `source` for one Features value per frame.
final class Renderer: NSObject, MTKViewDelegate {
    var source: (Double) -> Features = { _ in Features() }
    var debug = false   // feature meters overlay
    var film = false    // the film look (--dance film) in place of the threads

    static let targetFormat = MTLPixelFormat.bgra8Unorm_srgb
    private static let fieldRows = 540
    private static let wobblePhase0: [Double] = [0.7, 2.9, 4.4, 1.3]      // seeded, fixed
    private static let wobblePeriod: [Double] = [47, 33, 58, 41]         // seconds, 30...60

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let fieldPSO, lightPSO, presentPSO: MTLRenderPipelineState
    private let fieldFormat: MTLPixelFormat

    private var field: [MTLTexture] = [], light: [MTLTexture] = []
    private var fi = 0, li = 0
    private var lightW = 0, lightH = 0

    private var time = 0.0, frameCount: UInt32 = 0
    private var age: Float = 0, orderSm: Float = 0, bassSm: Float = 0, levelSm: Float = 0
    private var kicks: [(t: Double, hit: Float)] = []
    private var last = Features()
    private var lastWall = 0.0
    var stallAt: Int? = nil   // test hook for snapshots: this frame gets dt = 1 s

    init?(device dev: MTLDevice) {
        guard let q = dev.makeCommandQueue() else { return nil }
        let opts = MTLCompileOptions()
        if #available(macOS 15.0, *) { opts.mathMode = .safe } else { opts.fastMathEnabled = false }   // isfinite must work
        let lib: MTLLibrary
        do { lib = try dev.makeLibrary(source: shaderSource, options: opts) } catch {
            fputs("lightdancer: shader compile failed:\n\(error)\n", stderr)
            return nil
        }
        func pso(_ fs: String, _ fmt: MTLPixelFormat) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "vs")
            d.fragmentFunction = lib.makeFunction(name: fs)
            d.colorAttachments[0].pixelFormat = fmt
            do { return try dev.makeRenderPipelineState(descriptor: d) } catch {
                fputs("lightdancer: pipeline \(fs) failed: \(error)\n", stderr)
                return nil
            }
        }
        let ff: MTLPixelFormat = dev.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        guard let f = pso("fs_field", ff), let l = pso("fs_light", .rgba16Float),
              let p = pso("fs_present", Renderer.targetFormat) else { return nil }
        device = dev; queue = q; fieldPSO = f; lightPSO = l; presentPSO = p; fieldFormat = ff
        super.init()
    }

    convenience init?(view: MTKView) {
        guard let dev = MTLCreateSystemDefaultDevice() else { return nil }
        self.init(device: dev)
        view.device = dev
        view.colorPixelFormat = Renderer.targetFormat
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = self
    }

    // MARK: textures

    private func makeTexture(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, mips: Bool) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: mips)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)!
    }

    private func clear(_ t: MTLTexture, _ cb: MTLCommandBuffer) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = t
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        rp.colorAttachments[0].storeAction = .store
        cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
    }

    /// Rebuilds textures when the size changes. The field is 540 rows regardless of screen size.
    private func ensureTextures(_ w: Int, _ h: Int, _ cb: MTLCommandBuffer) {
        let fw = max(8, Int((Double(Renderer.fieldRows) * Double(w) / Double(h)).rounded()))
        if field.isEmpty || field[0].width != fw {
            field = [makeTexture(fw, Renderer.fieldRows, fieldFormat, mips: false),
                     makeTexture(fw, Renderer.fieldRows, fieldFormat, mips: false)]
            field.forEach { clear($0, cb) }
            fi = 0
        }
        if light.isEmpty || lightW != w || lightH != h {
            light = [makeTexture(w, h, .rgba16Float, mips: true), makeTexture(w, h, .rgba16Float, mips: true)]
            light.forEach { clear($0, cb) }
            li = 0; lightW = w; lightH = h
        }
    }

    // MARK: one frame, shared by the view and the offscreen path

    private func pass(_ cb: MTLCommandBuffer, _ dst: MTLTexture, _ pso: MTLRenderPipelineState,
                      _ textures: [MTLTexture], _ params: UnsafeRawBufferPointer) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        e.setRenderPipelineState(pso)
        for (i, t) in textures.enumerated() { e.setFragmentTexture(t, index: i) }
        e.setFragmentBytes(params.baseAddress!, length: params.count, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    private func bytes<T>(_ v: T, _ body: (UnsafeRawBufferPointer) -> Void) {
        var v = v
        withUnsafeBytes(of: &v) { body($0) }
    }

    /// Steps the field, draws the light, and (if `present`) draws it into `target`.
    private func encode(_ cb: MTLCommandBuffer, target: MTLTexture, rawDt: Double, present: Bool) {
        let w = target.width, h = target.height
        ensureTextures(w, h, cb)
        let dtD = min(max(rawDt, 0), 0.1)
        let dt = Float(dtD)
        let f = source(dtD)          // exactly once per frame
        last = f
        time += dtD

        // Slow state, all in seconds.
        func ease(_ x: inout Float, to target: Float, tau: Double) { x += (target - x) * Float(1 - exp(-dtD / tau)) }
        ease(&age, to: f.presence, tau: f.presence > age ? 150 : 40)
        ease(&orderSm, to: 0.7 * f.order + 0.3 * f.clarity, tau: 2)
        ease(&bassSm, to: f.bass, tau: 1.2)
        ease(&levelSm, to: f.level, tau: 1.5)
        if f.kickHit > 0 { kicks.insert((time, f.kickHit), at: 0); if kicks.count > 4 { kicks.removeLast() } }

        let reach = f.presence * (0.34 + (0.62 - 0.34) * bassSm) * (0.85 + 0.15 * age)
        let c3 = 1.7 + (0.5 - 1.7) * orderSm
        var wob = SIMD4<Float>()
        for k in 0..<4 {
            let ph = (Renderer.wobblePhase0[k] + 2 * Double.pi * time / Renderer.wobblePeriod[k])
                .truncatingRemainder(dividingBy: 2 * Double.pi)
            wob[k] = Float(ph)
        }

        // Field: v time units per second, in substeps of at most 0.02 (explicit Euler is stable with margin at D = 5).
        let v = 4 + 8 * f.level + 6 * f.kick
        let adv = min(Double(v) * dtD, 0.48)          // a stall must not push the step past stability
        let n = Int((adv / 0.02).rounded(.up))
        if n > 0 {
            let hStep = Float(adv) / Float(n)
            for i in 0..<n {
                var fp = FieldParams()
                fp.a = SIMD4(hStep, c3, 0.004 * (1 + 3 * f.snap) * (hStep / 0.08).squareRoot(), i == 0 ? 0.9 * f.kickHit : 0)
                fp.b = SIMD4(reach, 0, Float(bitPattern: frameCount &* 64 &+ UInt32(i)), 0)
                fp.wob = wob
                bytes(fp) { pass(cb, field[1 - fi], fieldPSO, [field[fi]], $0) }
                fi = 1 - fi
            }
        }
        frameCount &+= 1

        // Light, with afterglow.
        var lp = LightParams()
        lp.a = SIMD4(Float(w), Float(h), Float(w) / Float(h), Float(h) / 1080)
        lp.b = SIMD4(Float(time.truncatingRemainder(dividingBy: 100_000)), dt, f.level, f.kick)
        lp.c = SIMD4(f.snap, f.treble, f.centroid, f.clarity)
        lp.d = SIMD4(f.hue, f.presence, age, Float(bitPattern: frameCount))
        func ring(_ i: Int) -> SIMD4<Float> {
            i < kicks.count ? SIMD4(Float(time - kicks[i].t), kicks[i].hit, 0, 0) : SIMD4()
        }
        lp.e = SIMD4(reach, levelSm, film ? 1 : 0, 0); lp.wob = wob
        lp.r0 = ring(0); lp.r1 = ring(1); lp.r2 = ring(2); lp.r3 = ring(3)
        bytes(lp) { pass(cb, light[1 - li], lightPSO, [field[fi], light[li]], $0) }
        li = 1 - li

        guard present else { return }
        cb.makeBlitCommandEncoder().map { $0.generateMipmaps(for: light[li]); $0.endEncoding() }
        var pp = PresentParams()
        pp.a = SIMD4(Float(w), Float(h), Float(time.truncatingRemainder(dividingBy: 100_000)), debug ? 1 : 0)
        pp.b = SIMD4(f.hue, f.presence, film ? 1 : 0, Float(bitPattern: frameCount))
        pp.f0 = SIMD4(f.presence, f.level, f.bass, f.mid)
        pp.f1 = SIMD4(f.treble, f.kick, f.kickHit, f.snap)
        pp.f2 = SIMD4(f.centroid, f.hue, f.clarity, f.order)
        pp.r0 = lp.r0; pp.r1 = lp.r1; pp.r2 = lp.r2; pp.r3 = lp.r3
        bytes(pp) { pass(cb, target, presentPSO, [light[li]], $0) }
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width >= 8, size.height >= 8, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        let now = CACurrentMediaTime()
        let dt = lastWall == 0 ? 1.0 / 60 : now - lastWall
        lastWall = now
        encode(cb, target: drawable.texture, rawDt: dt, present: true)
        cb.present(drawable)
        cb.commit()
    }

    // MARK: offscreen

    /// Simulates from t = 0 at 60 frames per second; writes a PNG at each time and prints its numbers.
    func snapshot(dir: String, width: Int, height: Int, times: [Double]) -> Bool {
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch {
            print("snapshot: cannot create \(dir): \(error)"); return false
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.targetFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let target = device.makeTexture(descriptor: d) else { print("snapshot: no target texture"); return false }

        let lut = (0..<256).map { i -> Float in
            let c = Float(i) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let wanted = Dictionary(uniqueKeysWithValues: Set(times).map { (max(1, Int(($0 * 60).rounded())), $0) })
        var ok = true
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        if ProcessInfo.processInfo.environment["LD_DEBUG"] != nil { debug = true }   // LD_DEBUG=1: draw the feature meters
        // LD_STALL=<frame>: that frame gets dt = 1 s, to prove a stall leaves every value finite
        let stall = ProcessInfo.processInfo.environment["LD_STALL"].flatMap { Int($0) }
        // LD_AGE=<0...1>: start already warmed up, to see the look the piece holds after minutes of music
        if let a = ProcessInfo.processInfo.environment["LD_AGE"].flatMap({ Float($0) }) { age = a }

        for k in 1...(wanted.keys.max() ?? 1) {
            guard let cb = queue.makeCommandBuffer() else { return false }
            let t = wanted[k]
            encode(cb, target: target, rawDt: k == stall ? 1.0 : 1.0 / 60, present: t != nil)
            cb.commit()
            cb.waitUntilCompleted()
            guard let t else { continue }

            target.getBytes(&buf, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            // BGRA bytes -> linear luminance; mean over the frame, the centre 10%, the four corner 10% squares.
            var sum = 0.0, cSum = 0.0, cN = 0.0, kSum = 0.0, kN = 0.0, clipped = 0.0
            let x0 = Int(0.45 * Double(width)), x1 = Int(0.55 * Double(width))
            let y0 = Int(0.45 * Double(height)), y1 = Int(0.55 * Double(height))
            let bx = Int(0.1 * Double(width)), by = Int(0.1 * Double(height))
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let b = buf[i], g = buf[i + 1], r = buf[i + 2]
                    let l = Double(0.2126 * lut[Int(r)] + 0.7152 * lut[Int(g)] + 0.0722 * lut[Int(b)])
                    sum += l
                    if r > 250 && g > 250 && b > 250 { clipped += 1 }
                    if x >= x0 && x < x1 && y >= y0 && y < y1 { cSum += l; cN += 1 }
                    if (x < bx || x >= width - bx) && (y < by || y >= height - by) { kSum += l; kN += 1 }
                }
            }
            let mean = sum / Double(width * height)
            let nonFinite = countNonFinite()
            print(String(format: "t=%.2f mean=%.4f centre=%.4f corner=%.4f clip=%.4f nonfinite=%d",
                         t, mean, cSum / max(cN, 1), kSum / max(kN, 1), clipped / Double(width * height), nonFinite))
            if mean < 1e-6 { print("  BLANK frame"); ok = false }
            if nonFinite > 0 { ok = false }
            if !writePNG(buf, width, height, dir + "/" + String(format: "t%06.2f.png", t)) {
                print("  could not write PNG"); ok = false
            }
        }
        return ok
    }

    /// Counts NaN/inf in the field and in the light (textures are shared memory, so this is a plain read).
    private func countNonFinite() -> Int {
        var bad = 0
        let fw = field[0].width, fh = field[0].height
        if fieldFormat == .rgba32Float {
            var px = [Float](repeating: 0, count: fw * fh * 4)
            field[fi].getBytes(&px, bytesPerRow: fw * 16, from: MTLRegionMake2D(0, 0, fw, fh), mipmapLevel: 0)
            bad += px.reduce(0) { $0 + ($1.isFinite ? 0 : 1) }
        } else {
            var px = [UInt16](repeating: 0, count: fw * fh * 4)
            field[fi].getBytes(&px, bytesPerRow: fw * 8, from: MTLRegionMake2D(0, 0, fw, fh), mipmapLevel: 0)
            bad += px.reduce(0) { $0 + (($1 & 0x7C00) == 0x7C00 ? 1 : 0) }
        }
        var lx = [UInt16](repeating: 0, count: lightW * lightH * 4)
        light[li].getBytes(&lx, bytesPerRow: lightW * 8, from: MTLRegionMake2D(0, 0, lightW, lightH), mipmapLevel: 0)
        bad += lx.reduce(0) { $0 + (($1 & 0x7C00) == 0x7C00 ? 1 : 0) }
        return bad
    }

    private func writePNG(_ bgra: [UInt8], _ w: Int, _ h: Int, _ path: String) -> Bool {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let prov = CGDataProvider(data: Data(bgra) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst)
    }
}

/// Simulates from t = 0 at 60 frames per second and writes a PNG into `dir` at each of `times` (seconds).
func runSnapshot(dir: String, width: Int, height: Int, times: [Double], film: Bool, source: (Double) -> Features) -> Bool {
    guard let dev = MTLCreateSystemDefaultDevice() else {
        print("snapshot: no Metal device (inside a sandbox?)")
        return false
    }
    guard let r = Renderer(device: dev) else { print("snapshot: renderer failed to start"); return false }
    r.film = film
    return withoutActuallyEscaping(source) { src in
        r.source = src
        defer { r.source = { _ in Features() } }
        return r.snapshot(dir: dir, width: width, height: height, times: times)
    }
}
