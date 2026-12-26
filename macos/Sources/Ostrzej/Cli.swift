import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Tryb testowy: przepuszcza pliki PNG przez ten sam tor obrazu co film i mierzy czas karty.
enum Cli {
    private static func arg(_ a: [String], _ name: String) -> String? {
        guard let i = a.firstIndex(of: "--" + name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    /// Liczba dodatnia albo wartość domyślna, gdy argumentu nie podano. Błędny argument kończy program komunikatem.
    private static func number(_ a: [String], _ name: String, _ fallback: Int) throws -> Int {
        guard a.contains("--" + name) else { return fallback }
        guard let v = Int(arg(a, name) ?? ""), v > 0 else { throw GpuError("--\(name) wymaga liczby całkowitej większej od zera.") }
        return v
    }

    private static func real(_ a: [String], _ name: String) throws -> Double {
        guard a.contains("--" + name) else { return 0 }
        guard let v = Double(arg(a, name) ?? ""), v.isFinite else { throw GpuError("--\(name) wymaga liczby.") }
        return v
    }

    static func run(_ a: [String]) -> Int32 {
        do {
            switch a[0] {
            case "--obraz": return try image(a)
            case "--wykryj": return try detect(a)
            case "--zrzut": return try dump(a)
            default: print("Nieznane polecenie \(a[0])"); return 2
            }
        } catch { print("BŁĄD: \(error)"); return 1 }
    }

    // --obraz wej.png wyj.png [--srch 1080] [--filtr Bilinear] [--tryb Anime] [--jakosc High] [--ostrosc 0] [--outw W --outh H] [--petla N]
    private static func image(_ a: [String]) throws -> Int32 {
        guard a.count >= 3 else { print("--obraz wej.png wyj.png"); return 2 }
        var (px, w, h) = try loadPng(a[1])
        let srcH = try number(a, "srch", h)
        let outW = try number(a, "outw", w), outH = try number(a, "outh", h)
        guard let kernel = Kernel(rawValue: arg(a, "filtr") ?? "Bilinear"), let mode = Mode(rawValue: arg(a, "tryb") ?? "Anime"),
              let quality = Quality(rawValue: arg(a, "jakosc") ?? "High") else { print("Nieznany filtr, tryb albo jakość"); return 2 }
        let sharpen = Float(min(max(try real(a, "ostrosc"), 0), 100)) / 100
        let loops = try number(a, "petla", 30)
        let gpu = try Gpu()
        if outW != w || outH != h { px = stretch(px, w, h, outW, outH, kernel); w = outW; h = outH }

        let began = Date()
        let forced = try real(a, "skala")
        if forced > 0 && forced < 1 { throw GpuError("--skala nie może być mniejsza od 1.") }
        if srcH > h || srcH < 16 { throw GpuError("--srch musi być między 16 a wysokością ekranu (\(h)).") }
        let cfg = PipelineConfig(screenW: w, screenH: h, scale: forced > 0 ? forced : Double(h) / Double(srcH),
                                 shiftY: try real(a, "przesun"), kernel: kernel, mode: mode, quality: quality)
        let p = try Pipeline(gpu, cfg)
        print("\(gpu.name): \(cfg.srcW)x\(cfg.srcH) -> \(w)x\(h) [\(p.summary)] przygotowanie \(Int(Date().timeIntervalSince(began) * 1000)) ms, pamięć \(gpu.device.currentAllocatedSize >> 20) MB")
        px.withUnsafeBytes {
            let t = try? gpu.texture(w, h, .bgra8Unorm, usage: .shaderRead, shared: true)
            t?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4)
            if let t, let cmd = gpu.queue.makeCommandBuffer() {
                Gpu.copy(cmd, from: t, w: w, h: h, to: p.input)
                cmd.commit()
                cmd.waitUntilCompleted()
            }
        }
        let target = try gpu.texture(w, h, .bgra8Unorm, shared: true)
        var times: [Double] = []
        for _ in 0..<loops {
            guard let cmd = gpu.queue.makeCommandBuffer() else { throw GpuError("Brak bufora poleceń") }
            p.encode(cmd)
            try Pipeline.compose(gpu, cmd, image: p.result, original: p.input, target: target, sharpen: sharpen, split: 0)
            cmd.commit()
            cmd.waitUntilCompleted()
            if let e = cmd.error { throw GpuError("Karta zgłosiła błąd: \(e)") }
            times.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
        }
        times.sort()
        print(String(format: "czas GPU na klatkę: mediana %.2f ms, najdłużej %.2f ms", times[times.count / 2], times[times.count - 1]))
        try savePng(a[2], Gpu.read(target), w, h)
        return 0
    }

    // --wykryj obraz.png [--srch 1080] [--pokaz]
    private static func detect(_ a: [String]) throws -> Int32 {
        guard a.count >= 2 else { print("--wykryj obraz.png"); return 2 }
        let (px, w, h) = try loadPng(a[1])
        let all = UpscaleEngine.toColumns(px, w, h)
        var cols: [[Double]] = []
        for i in 0..<UpscaleEngine.strips { for x in 0..<UpscaleEngine.stripW { cols.append(all[UpscaleEngine.stripX(i, w) + x]) } }
        let began = Date()
        let (d, conclusive) = SourceDetector.run(cols, screenW: w, only: a.contains("--srch") ? try number(a, "srch", h) : 0, log: a.contains("--pokaz") ? { print($0) } : nil)
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        if let d {
            print("\(d.width)x\(d.height), \(d.kernel.rawValue), skala \(String(format: "%.5f", d.scale)), przesunięcie \(d.shiftY), pewność \(String(format: "%.1f", d.confidence)) (\(ms) ms)")
        } else {
            print("brak rozpoznania, \(conclusive ? "obraz nierozciągany" : "za mało szczegółów") (\(ms) ms)")
        }
        return 0
    }

    // --zrzut wyj.png [--ekran N] — pojedyncza klatka przechwycona z ekranu
    private static func dump(_ a: [String]) throws -> Int32 {
        guard a.count >= 2 else { print("--zrzut wyj.png [--ekran N]"); return 2 }
        guard CGPreflightScreenCaptureAccess() else {
            print("Brak zgody na nagrywanie ekranu (Ustawienia systemowe › Prywatność i ochrona › Nagrywanie ekranu).")
            return 1
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        guard let index = a.contains("--ekran") ? Int(arg(a, "ekran") ?? "") : 0, index >= 0, index < Int(n) else { print("Nie ma takiego ekranu"); return 1 }
        let (w, h) = Screens.pixelSize(ids[index])
        let done = DispatchSemaphore(value: 0)
        var frame: [UInt8]?
        let queue = DispatchQueue(label: "Ostrzej.zrzut")
        let cap = try ScreenCapture(displayID: ids[index], w: w, h: h, excludeWindow: 0, queue: queue, onFrame: { surface in
            guard frame == nil, IOSurfaceGetWidth(surface) == w, IOSurfaceGetHeight(surface) == h else { return }
            IOSurfaceLock(surface, .readOnly, nil)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let base = IOSurfaceGetBaseAddress(surface), pitch = IOSurfaceGetBytesPerRow(surface)
            px.withUnsafeMutableBytes { for y in 0..<h { ($0.baseAddress! + y * w * 4).copyMemory(from: base + y * pitch, byteCount: w * 4) } }
            IOSurfaceUnlock(surface, .readOnly, nil)
            frame = px
            done.signal()
        }, onStop: { _ in })
        let ok = done.wait(timeout: .now() + 3) == .success
        cap.stop()
        guard ok, let px = queue.sync(execute: { frame }) else { print("Brak klatek"); return 1 }
        try savePng(a[1], px, w, h)
        print("\(w)x\(h) zapisano")
        return 0
    }

    /// Symuluje przeglądarkę: rozciąga obraz wybranym filtrem do rozmiaru ekranu.
    private static func stretch(_ px: [UInt8], _ w: Int, _ h: Int, _ ow: Int, _ oh: Int, _ k: Kernel) -> [UInt8] {
        let wx = Kernels.resample(Axis.full(ow, w), zoom: 1, k), wy = Kernels.resample(Axis.full(oh, h), zoom: 1, k)
        var mid = [Float](repeating: 0, count: ow * h * 3)
        for y in 0..<h {
            for x in 0..<ow {
                for t in 0..<wx.taps {
                    let s = (y * w + min(max(wx.start[x] + t, 0), w - 1)) * 4
                    for c in 0..<3 { mid[(y * ow + x) * 3 + c] += Float(px[s + c]) * wx.w[x * wx.taps + t] }
                }
            }
        }
        var o = [UInt8](repeating: 0, count: ow * oh * 4)
        for y in 0..<oh {
            for x in 0..<ow {
                for c in 0..<3 {
                    var v: Float = 0
                    for t in 0..<wy.taps { v += mid[(min(max(wy.start[y] + t, 0), h - 1) * ow + x) * 3 + c] * wy.w[y * wy.taps + t] }
                    o[(y * ow + x) * 4 + c] = UInt8(min(max(v.rounded(.toNearestOrEven), 0), 255))
                }
                o[(y * ow + x) * 4 + 3] = 255
            }
        }
        return o
    }

    private static let bgra = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

    private static func loadPng(_ path: String) throws -> ([UInt8], Int, Int) {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw GpuError("Nie da się wczytać \(path)")
        }
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            // Przestrzeń barw samego pliku: piksele trafiają do pamięci bez przeliczania kolorów.
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: img.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bgra) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { throw GpuError("Nie da się zdekodować \(path)") }
        return (px, w, h)
    }

    private static func savePng(_ path: String, _ px: [UInt8], _ w: Int, _ h: Int) throws {
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: bgra), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw GpuError("Nie da się zapisać \(path)")
        }
        CGImageDestinationAddImage(dst, img, nil)
        if !CGImageDestinationFinalize(dst) { throw GpuError("Nie da się zapisać \(path)") }
    }
}
