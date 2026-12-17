import Foundation
import Metal

// Drawing a pixel function two ways, so the results can be compared: on the GPU through Metal, and on the CPU
// through the interpreter (the reference semantics) or the JIT (machine code).
//
// Pixel (column, row) of a width x height image is sampled at x = (column + 0.5) / width and
// y = (row + 0.5) / height, so row 0 is y near 0. Colours are Float RGBA, not clamped; `compareImages`
// clamps to 0...1 first because that is what appears on screen.

struct ShaderImage {
    var width: Int
    var height: Int
    var pixels: [Float]            // r, g, b, a per pixel, row by row

    init(width: Int, height: Int, pixels: [Float]) { self.width = width; self.height = height; self.pixels = pixels }
    init(width: Int, height: Int) { self.init(width: width, height: height, pixels: [Float](repeating: 0, count: width * height * 4)) }
}

enum ShaderRenderError: Error, CustomStringConvertible {
    case noGPU
    case compile(String)
    case run(String)
    case cpu(String)
    var description: String {
        switch self {
        case .noGPU: return "this computer has no GPU that Metal can use"
        case .compile(let m): return "the GPU could not compile the shader: \(m)"
        case .run(let m): return "the GPU could not draw the shader: \(m)"
        case .cpu(let m): return "the CPU could not draw the shader: \(m)"
        }
    }
}

// MARK: GPU

final class MetalShader {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    let emitted: EmittedShader

    /// Compiles Metal source at run time (no offline toolchain needed). Fast math is off, so sin, sqrt and friends
    /// follow the standard and stay close to the CPU's results.
    init(_ shader: EmittedShader) throws {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else { throw ShaderRenderError.noGPU }
        device = dev; queue = q; emitted = shader
        let opts = MTLCompileOptions()
        if #available(macOS 15.0, *) { opts.mathMode = .safe } else { opts.fastMathEnabled = false }
        let lib: MTLLibrary
        do { lib = try dev.makeLibrary(source: shader.source, options: opts) }
        catch { throw ShaderRenderError.compile("\(error)") }
        guard let fn = lib.makeFunction(name: shader.kernelName) else { throw ShaderRenderError.compile("no kernel named \(shader.kernelName)") }
        do { pipeline = try dev.makeComputePipelineState(function: fn) }
        catch { throw ShaderRenderError.compile("\(error)") }
    }

    private struct Params { var width: UInt32; var height: UInt32; var t: Float }

    func render(width: Int, height: Int, t: Double) throws -> ShaderImage {
        let bytes = width * height * 16
        guard width > 0, height > 0, let buf = device.makeBuffer(length: bytes, options: .storageModeShared),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder()
        else { throw ShaderRenderError.run("could not set up the draw") }
        var params = Params(width: UInt32(width), height: UInt32(height), t: Float(t))
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(buf, offset: 0, index: 0)
        enc.setBytes(&params, length: MemoryLayout<Params>.size, index: 1)
        let w = min(16, pipeline.threadExecutionWidth), h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / max(w, 1)))
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if cmd.status != .completed { throw ShaderRenderError.run("\(cmd.error.map { "\($0)" } ?? "the draw did not finish")") }
        let p = buf.contents().bindMemory(to: Float.self, capacity: width * height * 4)
        return ShaderImage(width: width, height: height, pixels: Array(UnsafeBufferPointer(start: p, count: width * height * 4)))
    }
}

// MARK: CPU

/// Draws with the tree interpreter, the reference for what the language means.
func renderWithInterpreter(_ prog: CheckedProgram, entry: String, width: Int, height: Int, t: Double) throws -> ShaderImage {
    var failure: String?
    let img: ShaderImage = onBigStack {
        var img = ShaderImage(width: width, height: height)
        let it = Interpreter(prog)
        it.stepBudget = Int.max
        for row in 0..<height {
            for col in 0..<width {
                let x = (Double(col) + 0.5) / Double(width), y = (Double(row) + 0.5) / Double(height)
                let r = it.run(entry: entry, args: [.float(x), .float(y), .float(t)])
                guard let v = r.value, case .obj(let o) = v, o.fields.count == 4 else {
                    failure = r.trap.map { "trap \($0)" } ?? "the function did not return a Vec4"
                    return img
                }
                for k in 0..<4 {
                    if case .float(let d) = o.fields[k] { img.pixels[(row * width + col) * 4 + k] = Float(d) }
                }
            }
        }
        return img
    }
    if let f = failure { throw ShaderRenderError.cpu(f) }
    return img
}

/// Draws with machine code from the JIT (or the IR evaluator when `jit` is false).
func renderWithCompiled(_ prog: CheckedProgram, entry: String, width: Int, height: Int, t: Double, jit: Bool = true) throws -> ShaderImage {
    var failure: String?
    let img: ShaderImage = onBigStack {
        var img = ShaderImage(width: width, height: height)
        do {
            let lowerer = Lowerer(prog)
            let module = try lowerer.lower(entry: entry)
            try lowerer.registerLayouts(.adt("Vec4", []))
            let problems = verifyIR(module)
            if let p = problems.first { failure = "invalid IR: \(p)"; return img }
            let opt = optimize(module)
            let ev: IREvaluator
            let run: (String, [UInt64]) -> IREvalResult
            if jit && jitSupports(opt) {
                let j = try JITBackend(module: opt, heap: Heap())
                ev = j.ev
                run = { j.run($0, $1) }
            } else {
                let e = IREvaluator(module: opt, heap: Heap(), stepBudget: Int.max)
                ev = e
                run = { e.run($0, $1) }
            }
            let codec = StateCodec(prog: prog, lowerer: lowerer, ev: ev)
            for row in 0..<height {
                for col in 0..<width {
                    let x = (Double(col) + 0.5) / Double(width), y = (Double(row) + 0.5) / Double(height)
                    let r = run(entry, [x.bitPattern, y.bitPattern, t.bitPattern])
                    if let tr = r.trap { failure = "trap \(tr)"; return img }
                    guard case .structure(_, let fields) = codec.read(r.value ?? 0, .adt("Vec4", [])), fields.count == 4 else {
                        failure = "the function did not return a Vec4"; return img
                    }
                    for k in 0..<4 { if case .float(let d) = fields[k].value { img.pixels[(row * width + col) * 4 + k] = Float(d) } }
                }
            }
        } catch { failure = "\(error)" }
        return img
    }
    if let f = failure { throw ShaderRenderError.cpu(f) }
    return img
}

// MARK: comparing

struct ImageDifference {
    var maxError: Float = 0          // largest difference in any channel, after clamping to 0...1
    var meanError: Float = 0
    var worst: (column: Int, row: Int, channel: Int)?
    var mismatched = 0               // channels further apart than the tolerance
    var sizeMismatch = false
}

func compareImages(_ a: ShaderImage, _ b: ShaderImage, tolerance: Float) -> ImageDifference {
    var d = ImageDifference()
    guard a.width == b.width, a.height == b.height, a.pixels.count == b.pixels.count else { d.sizeMismatch = true; return d }
    func clamp01(_ v: Float) -> Float { v.isNaN ? 0 : min(max(v, 0), 1) }
    var total: Double = 0
    for i in 0..<a.pixels.count {
        let x = a.pixels[i], y = b.pixels[i]
        let e: Float
        if x.isNaN != y.isNaN { e = 1 } else { e = abs(clamp01(x) - clamp01(y)) }
        total += Double(e)
        if e > tolerance { d.mismatched += 1 }
        if e > d.maxError {
            d.maxError = e
            let px = i / 4
            d.worst = (px % a.width, px / a.width, i % 4)
        }
    }
    d.meanError = Float(total / Double(max(1, a.pixels.count)))
    return d
}
