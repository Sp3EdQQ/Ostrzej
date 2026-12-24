import Foundation

/// Filtr, którym przeglądarka albo odtwarzacz rozciągnęły film do rozmiaru ekranu.
enum Kernel: String, CaseIterable, Codable { case Bilinear, CatmullRom, Mitchell, Lanczos3 }

/// Tabela wag filtra 1D: dla każdego piksela wyniku początek okna i `taps` wag.
struct Weights {
    let inSize: Int, outSize: Int, taps: Int
    let start: [Int]
    let w: [Float]
}

/// Położenie filmu na ekranie w jednej osi: `scale` pikseli ekranu na piksel filmu, środek filmu
/// przesunięty o `shift` pikseli względem środka ekranu (przeglądarki zaokrąglają ramkę filmu).
struct Axis {
    let big: Int, small: Int
    let scale: Double
    var shift: Double = 0

    static func full(_ big: Int, _ small: Int) -> Axis { Axis(big: big, small: small, scale: Double(big) / Double(small)) }

    /// Współrzędna w filmie powiększonym `zoom` razy dla piksela ekranu.
    func toSource(_ screenPixel: Int, zoom: Int = 1) -> Double {
        ((Double(screenPixel) + 0.5 - Double(big) / 2 - shift) / scale + Double(small) / 2) * Double(zoom) - 0.5
    }

    func toScreen(_ sourcePixel: Int) -> Double {
        (Double(sourcePixel) + 0.5 - Double(small) / 2) * scale + Double(big) / 2 + shift - 0.5
    }
}

/// Macierz rzadka zapisana wierszami: wiersz `i` ma `len[i]` wag od kolumny `start[i]`.
struct Rows {
    var start: [Int] = [], off: [Int] = [], len: [Int] = []
    var w: [Double] = []
    var count: Int { start.count }
}

enum Kernels {
    private static func support(_ k: Kernel) -> Double { k == .Bilinear ? 1 : k == .Lanczos3 ? 3 : 2 }

    private static func eval(_ k: Kernel, _ v: Double) -> Double {
        let x = abs(v)
        switch k {
        case .Bilinear: return max(0, 1 - x)
        case .Lanczos3:
            if x < 1e-9 { return 1 }
            if x >= 3 { return 0 }
            let a = Double.pi * x
            return 3 * sin(a) * sin(a / 3) / (a * a)
        default:
            let b = k == .Mitchell ? 1.0 / 3 : 0, c = k == .Mitchell ? 1.0 / 3 : 0.5
            if x < 1 { return ((12 - 9 * b - 6 * c) * x * x * x + (-18 + 12 * b + 6 * c) * x * x + 6 - 2 * b) / 6 }
            if x < 2 { return ((-b - 6 * c) * x * x * x + (6 * b + 30 * c) * x * x + (-12 * b - 48 * c) * x + 8 * b + 24 * c) / 6 }
            return 0
        }
    }

    /// Rysuje film (już powiększony `zoom` razy) z powrotem dokładnie tam, gdzie był na ekranie.
    /// Przy zmniejszaniu okno filtra rośnie, żeby nie powstawały „schodki”.
    static func resample(_ axis: Axis, zoom: Int, _ kernel: Kernel) -> Weights {
        let outSize = axis.big
        let stretch = max(1, Double(zoom) / axis.scale), sup = support(kernel) * stretch
        let taps = Int(ceil(sup * 2)) + 1
        var start = [Int](repeating: 0, count: outSize)
        var w = [Float](repeating: 0, count: outSize * taps)
        var row = [Double](repeating: 0, count: taps)
        for i in 0..<outSize {
            let center = axis.toSource(i, zoom: zoom)
            var sum = 0.0
            start[i] = Int(ceil(center - sup))
            for t in 0..<taps {
                row[t] = eval(kernel, (Double(start[i] + t) - center) / stretch)
                sum += row[t]
            }
            for t in 0..<taps { w[i * taps + t] = Float(row[t] / sum) }
        }
        return Weights(inSize: axis.small * zoom, outSize: outSize, taps: taps, start: start, w: w)
    }

    /// Macierz powiększania film → ekran z powielaniem brzegu.
    static func upscaleRows(_ axis: Axis, _ kernel: Kernel) -> Rows {
        let sup = support(kernel)
        var rows = Rows()
        rows.start.reserveCapacity(axis.big)
        for i in 0..<axis.big {
            let center = axis.toSource(i)
            let lo = Int(ceil(center - sup)), hi = Int(floor(center + sup))
            let clo = min(max(lo, 0), axis.small - 1), chi = min(max(hi, 0), axis.small - 1)
            var r = [Double](repeating: 0, count: chi - clo + 1)
            var sum = 0.0
            if lo <= hi {
                for j in lo...hi {
                    let v = eval(kernel, Double(j) - center)
                    r[min(max(j, 0), axis.small - 1) - clo] += v
                    sum += v
                }
            }
            rows.start.append(clo); rows.off.append(rows.w.count); rows.len.append(r.count)
            for v in r { rows.w.append(v / sum) }
        }
        return rows
    }

    /// Odwraca powiększenie („descale”): szuka obrazu źródłowego, który po rozciągnięciu tym samym filtrem
    /// daje dokładnie to, co widać na ekranie (najmniejsze kwadraty, rozwiązywane rozkładem Cholesky'ego).
    static func descale(_ axis: Axis, _ kernel: Kernel) -> Weights {
        let rows = upscaleRows(axis, kernel)
        let solver = BandSolver(axis.small, rows)

        // Wiersz j macierzy odwrotnej = A · G⁻¹ · e_j. Wagi gasną wykładniczo, więc wystarcza krótkie okno.
        let taps = min(axis.big, 2 * Int(ceil(16 * max(1, axis.scale / 1.5))))
        var outStart = [Int](repeating: 0, count: axis.small)
        var w = [Float](repeating: 0, count: axis.small * taps)
        var x = [Double](repeating: 0, count: axis.small)
        var line = [Double](repeating: 0, count: taps)
        for j in 0..<axis.small {
            for i in 0..<axis.small { x[i] = 0 }
            x[j] = 1
            solver.solve(&x)
            let center = Int(axis.toScreen(j).rounded(.toNearestOrEven))
            let s = min(max(center - taps / 2, 0), axis.big - taps)
            var sum = 0.0
            for t in 0..<taps {
                var v = 0.0
                let o = rows.off[s + t], st = rows.start[s + t]
                for k in 0..<rows.len[s + t] { v += rows.w[o + k] * x[st + k] }
                line[t] = v
                sum += v
            }
            outStart[j] = s
            if sum > 0.5 { for t in 0..<taps { w[j * taps + t] = Float(line[t] / sum) } }
            else { w[j * taps + min(max(center - s, 0), taps - 1)] = 1 } // piksel filmu leżący poza ekranem
        }
        return Weights(inSize: axis.big, outSize: axis.small, taps: taps, start: outStart, w: w)
    }
}

/// Układ równań normalnych AᵀA z macierzą pasmową.
final class BandSolver {
    private let n: Int, b: Int
    private var l: [Double] // dolny trójkąt: l[i*(b+1) + (i-j)]

    init(_ n: Int, _ rows: Rows) {
        self.n = n
        b = (rows.len.max() ?? 1) - 1
        let s = b + 1
        l = [Double](repeating: 0, count: n * s)
        for i in 0..<rows.count {
            let o = rows.off[i], st = rows.start[i]
            for p in 0..<rows.len[i] {
                for q in 0...p { l[(st + p) * s + p - q] += rows.w[o + p] * rows.w[o + q] }
            }
        }
        for i in 0..<n { l[i * s] += 1e-5 } // drobna regularyzacja: szum 8-bitowy nie rośnie

        for i in 0..<n {
            for j in max(0, i - b)...i {
                var v = l[i * s + i - j]
                var k = max(0, i - b)
                while k < j {
                    if j - k <= b { v -= l[i * s + i - k] * l[j * s + j - k] }
                    k += 1
                }
                l[i * s + i - j] = i == j ? max(v, 1e-12).squareRoot() : v / l[j * s]
            }
        }
    }

    func solve(_ x: inout [Double]) {
        let s = b + 1
        for i in 0..<n {
            var v = x[i]
            var k = max(0, i - b)
            while k < i { v -= l[i * s + i - k] * x[k]; k += 1 }
            x[i] = v / l[i * s]
        }
        var i = n - 1
        while i >= 0 {
            var v = x[i]
            var k = min(n - 1, i + b)
            while k > i { v -= l[k * s + k - i] * x[k]; k -= 1 }
            x[i] = v / l[i * s]
            i -= 1
        }
    }
}
