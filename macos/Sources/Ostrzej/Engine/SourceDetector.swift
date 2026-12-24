import Foundation

/// Wynik wykrywania: rozdzielczość filmu, jego położenie na ekranie i filtr, którym go rozciągnięto.
struct Detected: Equatable {
    let width: Int, height: Int
    let kernel: Kernel
    let scale: Double, shiftY: Double, confidence: Double

    func sameAs(_ o: Detected?) -> Bool {
        guard let o else { return false }
        return height == o.height && kernel == o.kernel && scale == o.scale && shiftY == o.shiftY
    }
}

/// Rozpoznaje, z jakiej rozdzielczości film został rozciągnięty do ekranu. Dla każdej możliwej wysokości
/// odwraca skalowanie i powtarza je: przy właściwej wysokości błąd gwałtownie spada prawie do zera.
enum SourceDetector {
    private static let heights = [1440, 1080, 900, 720, 576, 540, 480, 360]
    private static let widths = [1920, 1600, 1440, 1280, 1024, 960, 854, 852, 848, 720, 640]
    /// Szerokości filmów 16:9 i 4:3 o podanej wysokości.
    private static func widths(for height: Int) -> [Int] {
        height == 480 ? [854, 852, 848, 720, 640] : [Int((Double(height) * 16 / 9).rounded()), height * 4 / 3]
    }
    private static let segment = 48, minSegments = 12

    private struct Key: Hashable { let big: Int, small: Int; let kernel: Kernel }
    private static var cache: [Key: (Rows, BandSolver)] = [:]
    private static let lock = NSLock()

    /// - Parameter columns: pionowe paski jasności `columns[kolumna][wiersz]`, zakres 0–255.
    /// - Parameter only: wysokość wybrana ręcznie; 0 = sprawdź wszystkie.
    /// - Returns: `conclusive` jest fałszem, gdy scena jest zbyt gładka, żeby cokolwiek o niej powiedzieć.
    static func run(_ columns: [[Double]], screenW: Int, only: Int = 0, log: ((String) -> Void)? = nil) -> (found: Detected?, conclusive: Bool) {
        let conclusive = useful(columns).count >= 6
        let screenH = columns[0].count
        if let full = best(columns, only > 0 ? [only] : heights, log) {
            let scale = Double(screenH) / Double(full.height)
            return (Detected(width: Int((Double(screenW) / scale).rounded(.toNearestOrEven)), height: full.height, kernel: full.kernel,
                             scale: scale, shiftY: 0, confidence: full.score), conclusive)
        }

        // Film nie wypełnia całej wysokości: czarne pasy, wcięcie w ekranie albo format w rodzaju 854×480.
        var top = 0, bottom = screenH
        while top < screenH && columns.allSatisfy({ $0[top] < 3 }) { top += 1 }
        while bottom > top && columns.allSatisfy({ $0[bottom - 1] < 3 }) { bottom -= 1 }
        let content = bottom - top
        if content == screenH || Double(content) < Double(screenH) * 0.4 { return (nil, conclusive) }
        let cut = columns.map { Array($0[top..<bottom]) }
        // Najpierw film, który wypełnia tę część na wysokość (np. 4:3 pod wcięciem), potem wypełniający szerokość.
        var hs = only > 0 ? [only] : heights
        for w in only > 0 ? widths(for: only) : widths {
            let h = Int((Double(content) * Double(w) / Double(screenW) / 2).rounded(.toNearestOrEven)) * 2
            if !hs.contains(h) { hs.append(h) }
        }
        guard let part = best(cut, hs, log) else { return (nil, conclusive) }
        let s = Double(content) / Double(part.height)
        return (Detected(width: Int((Double(screenW) / s).rounded(.toNearestOrEven)), height: part.height, kernel: part.kernel, scale: s,
                         shiftY: Double(top) + Double(content) / 2 - Double(screenH) / 2, confidence: part.score), conclusive)
    }

    /// Kolumny bez szczegółów (czarne pasy, niebo) nic nie mówią o skalowaniu.
    private static func useful(_ columns: [[Double]]) -> [[Double]] {
        columns.map { ($0, detail($0)) }.filter { $0.1 > 0.25 }.sorted { $0.1 > $1.1 }.prefix(48).map { $0.0 }
    }

    private static func best(_ columns: [[Double]], _ heights: [Int], _ log: ((String) -> Void)?) -> (height: Int, kernel: Kernel, score: Double)? {
        let good = useful(columns)
        let big = columns[0].count
        if good.count < 6 { log?("za mało szczegółów (\(good.count))"); return nil }

        var best: (height: Int, score: Double)?
        for k in Kernel.allCases {
            for h in heights {
                if Double(h) > Double(big) * 0.95 || h - 6 < 2 { continue }
                let sc = score(errors(good, h, k), errors(good, h - 6, k), errors(good, h + 6, k))
                log?("\(k.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)) \(h)/\(big): wynik \(String(format: "%.2f", sc))")
                if sc > 1.6 && (best == nil || sc > best!.score) { best = (h, sc) }
            }
        }
        guard let b = best else { return nil }
        // Wysokość wskazuje najwyraźniejszy spadek błędu, a filtr ten, który przy tej wysokości myli się najmniej.
        // Przeglądarki używają dwuliniowego, więc inny musi być wyraźnie lepszy.
        var kernel = Kernel.Bilinear
        var lowest = trimmed(errors(good, b.height, kernel)) * 0.9
        log?("błąd Bilinear: \(String(format: "%.4f", lowest / 0.9))")
        for k in Kernel.allCases.dropFirst() {
            let e = trimmed(errors(good, b.height, k))
            log?("błąd \(k.rawValue): \(String(format: "%.4f", e))")
            if e < lowest { lowest = e; kernel = k }
        }
        return (b.height, kernel, b.score)
    }

    /// Średnia bez najgorszej ćwiartki odcinków (tam zwykle leżą napisy).
    private static func trimmed(_ errors: [Double]) -> Double {
        let kept = errors.sorted().prefix(errors.count * 3 / 4)
        return kept.reduce(0, +) / Double(max(kept.count, 1))
    }

    /// Ile razy mniejszy jest błąd przy tej wysokości niż tuż obok. Mediana z krótkich odcinków sprawia, że napisy
    /// i przyciski dorysowane przez stronę w pełnej rozdzielczości nie psują wyniku.
    private static func score(_ here: [Double], _ below: [Double], _ above: [Double]) -> Double {
        var ratios: [Double] = []
        for i in 0..<here.count {
            let around = min(below[i], above[i])
            if around > 0.12 { ratios.append(around / max(here[i], 0.02)) }
        }
        if ratios.count < minSegments { return 0 }
        ratios.sort()
        return ratios[ratios.count / 2]
    }

    private static func detail(_ c: [Double]) -> Double {
        var s = 0.0
        if c.count > 2 { for i in 1..<(c.count - 1) { s += abs(c[i - 1] - 2 * c[i] + c[i + 1]) } }
        return s / Double(c.count)
    }

    /// Średni błąd odtworzenia osobno dla każdego odcinka każdej kolumny.
    private static func errors(_ columns: [[Double]], _ small: Int, _ kernel: Kernel) -> [Double] {
        let big = columns[0].count
        let key = Key(big: big, small: small, kernel: kernel)
        lock.lock()
        var m = cache[key]
        lock.unlock()
        if m == nil {
            let rows = Kernels.upscaleRows(Axis.full(big, small), kernel)
            m = (rows, BandSolver(small, rows))
            lock.lock()
            if cache.count > 400 { cache.removeAll() }
            cache[key] = m
            lock.unlock()
        }
        let (rows, solver) = m!
        let segments = big / segment
        var result = [Double](repeating: 0, count: columns.count * segments)
        var x = [Double](repeating: 0, count: small)
        for c in 0..<columns.count {
            let y = columns[c]
            for i in 0..<small { x[i] = 0 }
            for i in 0..<big {
                let o = rows.off[i], st = rows.start[i]
                for k in 0..<rows.len[i] { x[st + k] += rows.w[o + k] * y[i] }
            }
            solver.solve(&x)
            for i in 0..<(segments * segment) {
                var v = 0.0
                let o = rows.off[i], st = rows.start[i]
                for k in 0..<rows.len[i] { v += rows.w[o + k] * x[st + k] }
                result[c * segments + i / segment] += abs(v - y[i]) / Double(segment)
            }
        }
        return result
    }
}
