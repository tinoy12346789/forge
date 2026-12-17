import Foundation

struct Sample {
    var name: String
    var source: String
}

let forgeSamples: [Sample] = [
    Sample(name: "Hello, Fibonacci", source: """
    // Press Run (Cmd-R). Click in the gutter to set a breakpoint, then choose Debug.
    fn fib(n: Int) -> Int {
        if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
    }

    fn main() -> Int {
        print("Fibonacci numbers")
        var i = 0
        while i < 10 {
            print(fib(i))
            i += 1
        }
        fib(20)
    }

    """),
    Sample(name: "Collatz steps (for debugging)", source: """
    // Set a breakpoint inside the loop, then choose Debug and step through it.
    fn collatz(n: Int) -> Int {
        var steps = 0
        var x = n
        while x != 1 {
            if x % 2 == 0 { x = x / 2 } else { x = x * 3 + 1 }
            steps += 1
        }
        steps
    }

    fn main() -> Int {
        var best = 0
        var n = 1
        while n < 30 {
            let s = collatz(n)
            if s > best { best = s }
            n += 1
        }
        print(best)
        best
    }

    """),
    Sample(name: "Live counter", source: """
    // A live program: frame runs about 60 times a second. Change the code while it runs;
    // the globals keep their values.
    var ticks = 0
    var every = 60

    fn frame(t: Float) {
        ticks += 1
        if ticks % every == 0 {
            print(ticks)
        }
    }

    """),
    Sample(name: "Plasma shader", source: """
    // A shader: this runs on the GPU for every pixel. Press Run to see it, then change a number.
    fn wave(a: Float, b: Float, k: Float) -> Float { sin(a * k + b) * 0.5 + 0.5 }

    fn shade(x: Float, y: Float, t: Float) -> Vec4 {
        let v = wave(x, t, 9.0) + wave(y, t * 1.7, 7.0) + wave(x + y, t, 5.0) * 0.5
        let c = v / 2.5
        Vec4(r: c, g: cos(c * 6.0) * 0.5 + 0.5, b: mix(0.2, 0.9, c), a: 1.0)
    }

    """),
]

let newDocumentText = "// A new Forge program. Press Run (Cmd-R).\nfn main() {\n    print(\"Hello\")\n}\n"
