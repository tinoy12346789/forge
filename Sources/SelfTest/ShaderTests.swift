import Foundation

private let sig = "fn shade(x: Float, y: Float, t: Float) -> Vec4"

private func lines(_ ls: [String]) -> String { ls.joined(separator: "\n") + "\n" }

private func issues(_ src: String, entry: String = "shade") -> [ShaderIssue]? {
    let prog = checkSource(src)
    if prog.hasErrors { return nil }
    return checkShader(prog, entry: entry)
}

/// Draws `src` on the CPU (interpreter, IR evaluator, JIT) and on the GPU, and compares the images.
/// `gpuTolerance` is the largest allowed difference in any channel (colours in 0...1);
/// `allowedBad` is the share of channels that may exceed it (for shaders with sharp, chaotic edges).
private func compareShader(_ t: TestRunner, _ name: String, _ src: String, width: Int = 48, height: Int = 32, time: Double = 0.75,
                           gpuTolerance: Float = 2e-4, allowedBad: Double = 0, line: Int = #line) {
    let prog = checkSource(src)
    if prog.hasErrors { t.check(false, "\(name): compile error: \(prog.diagnostics.map { $0.message }.joined(separator: "; "))", line: line); return }
    let problems = checkShader(prog, entry: "shade")
    if !problems.isEmpty { t.check(false, "\(name): not a shader: \(problems.map { $0.message })", line: line); return }
    do {
        let ref = try renderWithInterpreter(prog, entry: "shade", width: width, height: height, t: time)
        // The CPU paths run the same double-precision arithmetic, so they must agree exactly.
        for (label, useJIT) in [("IR evaluator", false), ("JIT", true)] {
            let img = try renderWithCompiled(prog, entry: "shade", width: width, height: height, t: time, jit: useJIT)
            let d = compareImages(ref, img, tolerance: 0)
            t.check(d.mismatched == 0 && !d.sizeMismatch, "\(name): \(label) differs from the interpreter (max \(d.maxError), \(d.mismatched) channels)", line: line)
        }
        let flat = Set(ref.pixels.map { $0 }).count
        t.check(flat > 3, "\(name): the image is nearly one colour (\(flat) distinct values), so the comparison proves little", line: line)
        let shader = try emitMSL(prog, entry: "shade")
        let gpu: ShaderImage
        do { gpu = try MetalShader(shader).render(width: width, height: height, t: time) }
        catch ShaderRenderError.noGPU { return }
        let d = compareImages(ref, gpu, tolerance: gpuTolerance)
        let share = Double(d.mismatched) / Double(ref.pixels.count)
        if ProcessInfo.processInfo.environment["FORGE_SHADER_REPORT"] != nil {
            print("shader \(name): \(width)x\(height), largest difference \(d.maxError), mean \(d.meanError), \(d.mismatched) of \(ref.pixels.count) channels beyond \(gpuTolerance)")
        }
        t.check(!d.sizeMismatch && share <= allowedBad,
                "\(name): GPU differs from the CPU: max error \(d.maxError) at \(String(describing: d.worst)), \(d.mismatched) channels beyond \(gpuTolerance) (\(share * 100)%)", line: line)
    } catch {
        t.check(false, "\(name): \(error)", line: line)
    }
}

func shaderTests(_ t: TestRunner) {
    // MARK: the subset

    t.test("shader.shape") {
        let p = checkSource(sig + " { Vec4(r: x, g: y, b: t, a: 1.0) }\nfn other(x: Float) -> Float { x }\nfn two(x: Float, y: Float, t: Float) -> Vec4 { Vec4(r: x, g: y, b: t, a: 1.0) }\nfn wrong(x: Int, y: Float, t: Float) -> Vec4 { Vec4(r: y, g: y, b: t, a: 1.0) }\n")
        t.check(!p.hasErrors)
        t.check(pixelFunctionNames(p) == ["shade", "two"], "\(pixelFunctionNames(p))")
        t.check(isPixelFunctionShape(p, "shade") && !isPixelFunctionShape(p, "other") && !isPixelFunctionShape(p, "wrong") && !isPixelFunctionShape(p, "nope"))
        t.check(checkShader(p, entry: "other").contains { $0.message.contains("looks like fn other(x: Float, y: Float, t: Float) -> Vec4") })
        t.check(checkShader(p, entry: "nope").count == 1)
        t.check(issues(sig + " { Vec4(r: x, g: y, b: t, a: 1.0) }\n")?.isEmpty == true)
    }

    t.test("shader.blockedConstructs") {
        func blocked(_ body: String, _ expect: String, extra: String = "", line: Int = #line) {
            let src = extra + sig + " {\n" + body + "\n}\n"
            guard let found = issues(src) else { t.check(false, "does not compile: \(src)", line: line); return }
            t.check(found.contains { $0.message.contains(expect) }, "expected '\(expect)' for \(body); got \(found.map { $0.message })", line: line)
            if let hit = found.first(where: { $0.message.contains(expect) }) {
                t.check(hit.range.end > hit.range.start && hit.range.end <= src.utf8.count, "range of '\(expect)' is empty or outside the file", line: line)
            }
        }
        blocked("let a = [1.0, 2.0]\nVec4(r: a[0], g: 0.0, b: 0.0, a: 1.0)", "arrays are not available")
        blocked("let s = \"hi\"\nVec4(r: 0.0, g: 0.0, b: 0.0, a: 1.0)", "strings are not available")
        blocked("let f = { (a: Float) in a }\nVec4(r: f(x), g: 0.0, b: 0.0, a: 1.0)", "closures are not available")
        blocked("let p = (1.0, 2.0)\nVec4(r: p.0, g: 0.0, b: 0.0, a: 1.0)", "tuples are not available")
        blocked("let c = match 1 { 1 => 1.0, _ => 0.0 }\nVec4(r: c, g: 0.0, b: 0.0, a: 1.0)", "match is not available")
        blocked("print(x)\nVec4(r: x, g: 0.0, b: 0.0, a: 1.0)", "'print' is not available")
        blocked("Vec4(r: tint, g: 0.0, b: 0.0, a: 1.0)", "global variables are not available", extra: "let tint = 0.5\n")
        blocked("Vec4(r: more(x), g: 0.0, b: 0.0, a: 1.0)", "recursion is not available", extra: "fn more(a: Float) -> Float { if a > 0.0 { more(a - 1.0) } else { 0.0 } }\n")
        blocked("Vec4(r: id(x), g: 0.0, b: 0.0, a: 1.0)", "generic", extra: "fn id<T>(a: T) -> T { a }\n")
        blocked("Vec4(r: size(\"a\"), g: 0.0, b: 0.0, a: 1.0)", "strings are not available", extra: "fn size(s: String) -> Float { 1.0 }\n")
        blocked("let m = Mode.Off\nVec4(r: x, g: 0.0, b: 0.0, a: 1.0)", "enums are not available", extra: "enum Mode { On; Off }\n")
    }

    t.test("shader.everyProblemIsReported") {
        let src = sig + " {\n    let a = [1.0]\n    let s = \"x\"\n    print(x)\n    Vec4(r: 0.0, g: 0.0, b: 0.0, a: 1.0)\n}\n"
        guard let found = issues(src) else { t.check(false, "does not compile"); return }
        t.check(found.count == 3, "\(found.map { $0.message })")
        t.check(found.map { $0.range.start } == found.map { $0.range.start }.sorted(), "in source order")
        let first = found.first!
        let text = String(decoding: Array(src.utf8)[first.range.start..<first.range.end], as: UTF8.self)
        t.check(text.contains("[1.0]"), "the range points at the array: \(text)")
    }

    t.test("shader.helpersAreChecked") {
        let src = "fn bad(a: Float) -> Float { let s = \"no\"\n a }\n" + sig + " { Vec4(r: bad(x), g: 0.0, b: 0.0, a: 1.0) }\n"
        t.check(issues(src)?.contains { $0.message.contains("strings are not available") } == true, "a helper's own problems are found too")
        let ok = "struct Light { var pos: Vec2; var power: Float }\nfn lit(l: Light, p: Vec2) -> Float { l.power / (1.0 + p.x) }\n" + sig + " { let l = Light(pos: Vec2(x: 0.0, y: 0.0), power: 2.0)\n Vec4(r: lit(l, Vec2(x: x, y: y)), g: 0.0, b: 0.0, a: 1.0) }\n"
        t.check(issues(ok)?.isEmpty == true, "\(String(describing: issues(ok)?.map { $0.message }))")
        let bad = "struct Names { var label: String }\n" + sig + " { let n = Names(label: \"a\")\n Vec4(r: x, g: 0.0, b: 0.0, a: 1.0) }\n"
        t.check(issues(bad)?.isEmpty == false, "a struct holding a string is not a shader value")
    }

    t.test("shader.emitterRefusesNonShaders") {
        let prog = checkSource(sig + " { let a = [1.0]\n Vec4(r: a[0], g: 0.0, b: 0.0, a: 1.0) }\n")
        do { _ = try emitMSL(prog, entry: "shade"); t.check(false, "should have refused") }
        catch let e as ShaderEmitError { t.check(!e.issues.isEmpty) }
        catch { t.check(false, "\(error)") }
    }

    t.test("shader.emittedSourceLooksRight") {
        let prog = checkSource(sig + " { Vec4(r: x, g: fract(y * 3.0), b: min(x, y), a: 1.0) }\n")
        guard let s = try? emitMSL(prog, entry: "shade") else { t.check(false, "did not emit"); return }
        t.check(s.source.contains("struct S_Vec4") && s.source.contains("f_shade") && s.source.contains("f_fract(") && s.source.contains("kernel void forge_render"))
        t.check(s.kernelName == "forge_render" && s.entryName == "shade")
    }

    // MARK: images, CPU against GPU

    t.test("shader.gradient") {
        compareShader(t, "gradient", sig + " { Vec4(r: x, g: y, b: fract(t * 2.0), a: 1.0) }\n")
    }

    t.test("shader.plasma") {
        compareShader(t, "plasma", lines([
            "fn wave(a: Float, b: Float, k: Float) -> Float { sin(a * k + b) * 0.5 + 0.5 }",
            sig + " {",
            "    let v = wave(x, t, 9.0) + wave(y, t * 1.7, 7.0) + wave(x + y, t, 5.0) * 0.5",
            "    let c = v / 2.5",
            "    Vec4(r: c, g: cos(c * 6.0) * 0.5 + 0.5, b: mix(0.2, 0.9, c), a: 1.0)",
            "}",
        ]), gpuTolerance: 1e-3)
    }

    t.test("shader.circlesAndStructs") {
        compareShader(t, "circles", lines([
            "struct Ball { var c: Vec2; var r: Float }",
            "fn dist(a: Vec2, b: Vec2) -> Float { sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)) }",
            "fn edge(d: Float, r: Float) -> Float { clamp((r - d) / 0.05, 0.0, 1.0) }",
            sig + " {",
            "    let p = Vec2(x: x, y: y)",
            "    var ball = Ball(c: Vec2(x: 0.5, y: 0.5), r: 0.3)",
            "    ball.c.x += sin(t) * 0.1",
            "    ball.r = ball.r + abs(cos(t)) * 0.05",
            "    let a = edge(dist(p, ball.c), ball.r)",
            "    let b = edge(dist(p, Vec2(x: 0.2, y: 0.8)), 0.2)",
            "    Vec4(r: a, g: b, b: max(a, b) * 0.5, a: 1.0)",
            "}",
        ]), gpuTolerance: 2e-3)
    }

    t.test("shader.mandelbrot") {
        // The edge of the set is chaotic: 32-bit and 64-bit can fall on different sides, so a few pixels may differ.
        compareShader(t, "mandelbrot", lines([
            sig + " {",
            "    let cr = x * 3.0 - 2.0",
            "    let ci = y * 2.0 - 1.0",
            "    var zr = 0.0",
            "    var zi = 0.0",
            "    var i = 0",
            "    while i < 24 && zr * zr + zi * zi < 4.0 {",
            "        let nr = zr * zr - zi * zi + cr",
            "        zi = 2.0 * zr * zi + ci",
            "        zr = nr",
            "        i += 1",
            "    }",
            "    let f = (i as Float) / 24.0",
            "    Vec4(r: f, g: f * f, b: sqrt(f), a: 1.0)",
            "}",
        ]), width: 64, height: 48, gpuTolerance: 1e-3, allowedBad: 0.01)
    }

    t.test("shader.integerMath") {
        // Every channel is an exact small integer over 255, so the GPU must agree to rounding.
        compareShader(t, "integers", lines([
            sig + " {",
            "    let ix = (x * 16.0) as Int",
            "    let iy = (y * 16.0) as Int",
            "    let a = ((ix * iy) ^ (ix + iy * 3)) & 255",
            "    let b = (((ix - 8) / 3) + ((iy - 8) % 5) + 20) & 255",
            "    let big = ix * 2654435761 * 40503 * (iy + 7)",
            "    let c = (big >> 20) & 255",
            "    let d = ((1 << (ix & 7)) | (iy << (ix & 3))) & 255",
            "    let e = min(abs(ix - 8), abs(iy - 8)) * 20 + max(ix, iy)",
            "    Vec4(r: (a as Float) / 255.0, g: (b as Float) / 255.0, b: (c as Float) / 255.0, a: (((d + e) & 255) as Float) / 255.0)",
            "}",
        ]), width: 48, height: 48, gpuTolerance: 1e-5)
    }

    t.test("shader.conversions") {
        compareShader(t, "conversions", lines([
            sig + " {",
            "    let huge = 1000000.0 * 1000000.0 * 1000000.0 * 1000000.0",
            "    let up = ((x + 1.0) * huge) as Int",
            "    let down = ((y - 2.0) * huge) as Int",
            "    let nan = sqrt(0.0 - 1.0 - x) as Int",
            "    let f = (x * 255.0) as Int",
            "    Vec4(r: ((up & 255) as Float) / 255.0, g: ((down & 255) as Float) / 255.0, b: ((nan + 3) as Float) / 255.0, a: (f as Float) / 255.0)",
            "}",
        ]), gpuTolerance: 1e-5)
    }

    t.test("shader.controlFlow") {
        compareShader(t, "control flow", lines([
            "fn pick(a: Float) -> Float {",
            "    if a < 0.25 { return 0.1 }",
            "    var s = 0.0",
            "    for k in 0..10 {",
            "        if k == 3 { continue }",
            "        if k > 6 { break }",
            "        s += a * (k as Float)",
            "    }",
            "    s",
            "}",
            "fn tone(a: Float) -> Float { if a > 0.8 { 1.0 } else if a > 0.4 { 0.5 } else { 0.0 } }",
            sig + " {",
            "    let p = pick(x)",
            "    let q = { let z = y * 2.0\n z - floor(z) }",
            "    var n = 0",
            "    let skipped = x < 0.0 && { n += 1\n true }",
            "    let taken = x >= 0.0 || { n += 5\n true }",
            "    let shown = if skipped || !taken { 1.0 } else { 0.0 }",
            "    Vec4(r: p / 3.0, g: tone(q), b: (n as Float) + shown * 0.25, a: 1.0)",
            "}",
        ]), gpuTolerance: 1e-3)
    }

    t.test("shader.evaluationOrder") {
        compareShader(t, "evaluation order", lines([
            sig + " {",
            "    var v = x",
            "    let a = v + { v = 0.5\n v * 2.0 }",
            "    var w = y",
            "    let b = mix(w, { w = 0.25\n w }, 0.5)",
            "    let shadow = 1.0",
            "    let shadow = shadow + x",
            "    Vec4(r: a * 0.5, g: b, b: v * shadow, a: 1.0)",
            "}",
        ]), gpuTolerance: 1e-4)
    }

    t.test("shader.loopsCannotHangTheGPU") {
        // This loop never ends on the CPU. On the GPU it is cut off after the loop limit, so the draw still finishes.
        let src = lines([sig + " {", "    var i = 0", "    while i >= 0 { i = i + 0 }", "    Vec4(r: x, g: y, b: 0.0, a: 1.0)", "}"])
        let prog = checkSource(src)
        guard let s = try? emitMSL(prog, entry: "shade") else { t.check(false, "did not emit"); return }
        do {
            let img = try MetalShader(s).render(width: 8, height: 8, t: 0)
            t.check(img.pixels.count == 8 * 8 * 4 && img.pixels[0] > 0, "the draw finished with a picture")
        } catch ShaderRenderError.noGPU {
        } catch { t.check(false, "\(error)") }
    }

    t.test("shader.cpuAndGPUAgreeOnSizes") {
        let prog = checkSource(sig + " { Vec4(r: x, g: y, b: 0.0, a: 1.0) }\n")
        guard let s = try? emitMSL(prog, entry: "shade") else { t.check(false, "did not emit"); return }
        for (w, h) in [(1, 1), (7, 3), (33, 17)] {
            do {
                let cpu = try renderWithInterpreter(prog, entry: "shade", width: w, height: h, t: 0)
                let gpu = try MetalShader(s).render(width: w, height: h, t: 0)
                t.check(compareImages(cpu, gpu, tolerance: 1e-6).mismatched == 0, "\(w)x\(h)")
            } catch ShaderRenderError.noGPU { return }
            catch { t.check(false, "\(w)x\(h): \(error)") }
        }
        // Pixel centres: the first pixel of a 4 wide image samples x = 0.125.
        if let cpu = try? renderWithInterpreter(prog, entry: "shade", width: 4, height: 2, t: 0) {
            t.check(abs(cpu.pixels[0] - 0.125) < 1e-6 && abs(cpu.pixels[1] - 0.25) < 1e-6 && abs(cpu.pixels[(4 + 3) * 4] - 0.875) < 1e-6, "\(cpu.pixels.prefix(4))")
        }
    }

    t.test("shader.comparisonHasTeeth") {
        // A different picture must be caught, and the GPU result must really come from the GPU.
        let a = checkSource(sig + " { Vec4(r: x, g: y, b: 0.0, a: 1.0) }\n")
        let b = checkSource(sig + " { Vec4(r: x, g: y + 0.01, b: 0.0, a: 1.0) }\n")
        guard let sa = try? emitMSL(a, entry: "shade"), let cpuB = try? renderWithInterpreter(b, entry: "shade", width: 16, height: 16, t: 0) else {
            t.check(false, "setup failed"); return
        }
        do {
            let gpuA = try MetalShader(sa).render(width: 16, height: 16, t: 0)
            t.check(compareImages(gpuA, cpuB, tolerance: 1e-3).mismatched > 0, "a shifted gradient is not noticed")
            t.check(gpuA.pixels.contains { $0 > 0.9 }, "the GPU picture is empty")
        } catch ShaderRenderError.noGPU {
        } catch { t.check(false, "\(error)") }
        // Source Metal cannot compile is reported, not ignored.
        let broken = EmittedShader(source: "this is not metal", kernelName: "forge_render", entryName: "shade")
        do { _ = try MetalShader(broken); t.check(false, "should not compile") }
        catch ShaderRenderError.compile { }
        catch ShaderRenderError.noGPU { }
        catch { t.check(false, "\(error)") }
    }

    t.test("shader.compareImagesFindsDifferences") {
        var a = ShaderImage(width: 2, height: 2), b = a
        t.check(compareImages(a, b, tolerance: 0).mismatched == 0)
        b.pixels[5] = 0.5
        let d = compareImages(a, b, tolerance: 0.1)
        t.check(d.mismatched == 1 && d.maxError == 0.5 && d.worst?.column == 1 && d.worst?.row == 0 && d.worst?.channel == 1, "\(d)")
        a.pixels[0] = .nan
        t.check(compareImages(a, ShaderImage(width: 2, height: 2), tolerance: 0.1).maxError == 1, "NaN against a number is a mismatch")
        t.check(compareImages(ShaderImage(width: 1, height: 1), ShaderImage(width: 2, height: 1), tolerance: 1).sizeMismatch)
        var c = ShaderImage(width: 1, height: 1), e = c
        c.pixels[0] = 3.0; e.pixels[0] = 1.0
        t.check(compareImages(c, e, tolerance: 0).mismatched == 0, "values are compared as they appear on screen, clamped")
    }
}
