import Foundation
import Metal
import MetalFX

enum Mode: String, CaseIterable, Codable { case Anime, AnimeSoft, AnimeDenoise, MetalFX, NoAi }
enum Quality: String, CaseIterable, Codable { case Fast, High, Max }

/// - `scale`: ile pikseli ekranu przypada na piksel filmu; 1 oznacza, że obraz nie był rozciągany.
/// - `shiftY`: przesunięcie środka filmu względem środka ekranu w pikselach.
struct PipelineConfig: Equatable, CustomStringConvertible {
    let screenW: Int, screenH: Int
    let scale: Double, shiftY: Double
    let kernel: Kernel
    let mode: Mode
    let quality: Quality

    // Zaokrąglenie w górę do liczby parzystej: środek filmu wypada wtedy zawsze między pikselami (480p → 854).
    var srcW: Int { Self.even(Double(screenW) / scale) }
    var srcH: Int { Self.even(Double(screenH) / scale) }
    var stretched: Bool { scale > 1.001 }
    var x: Axis { Axis(big: screenW, small: srcW, scale: scale) }
    var y: Axis { Axis(big: screenH, small: srcH, scale: scale, shift: shiftY) }
    private static func even(_ v: Double) -> Int { Int(ceil(v / 2 - 1e-4)) * 2 }

    var description: String {
        "\(screenW)×\(screenH), skala \(String(format: "%.4f", scale)), przesunięcie \(shiftY), \(kernel.rawValue), \(mode.rawValue), \(quality.rawValue)"
    }
}

/// Cały tor obrazu: cofnięcie skalowania → sieć neuronowa → dopasowanie do ekranu.
final class Pipeline {
    private let gpu: Gpu
    /// Tekstury pośrednie, których żaden dalszy krok już nie czyta. Kroki idą po kolei, więc można pisać po nich od nowa.
    private var free: [MTLTexture] = []
    private var pooled: Set<ObjectIdentifier> = []
    private var steps: [Step] = []
    private var current: MTLTexture

    let config: PipelineConfig
    let input: MTLTexture
    var result: MTLTexture { current }
    private(set) var summary = ""

    init(_ gpu: Gpu, _ cfg: PipelineConfig) throws {
        self.gpu = gpu
        config = cfg
        input = try gpu.texture(cfg.screenW, cfg.screenH, .bgra8Unorm)
        current = input
        try build()
        free = []
        pooled = []
    }

    static func netSize(_ q: Quality) -> String { q == .Fast ? "M" : q == .High ? "VL" : "UL" }

    /// Sieci potrzebne w danym trybie; służy też do kompilacji zawczasu.
    static func nets(_ mode: Mode, _ quality: Quality) -> [String] {
        let size = netSize(quality)
        switch mode {
        case .Anime: return ["Restore_CNN_" + size, "Upscale_CNN_x2_" + size]
        case .AnimeSoft: return ["Restore_CNN_Soft_" + size, "Upscale_CNN_x2_" + size]
        case .AnimeDenoise: return ["Upscale_Denoise_CNN_x2_" + size]
        default: return []
        }
    }

    private func build() throws {
        let c = config
        if c.stretched { try scale(Kernels.descale(c.x, c.kernel), Kernels.descale(c.y, c.kernel)) }

        if c.mode == .MetalFX && c.stretched && buildMetalFX() { try toScreen(.CatmullRom); return }
        if c.mode == .NoAi || c.mode == .MetalFX { try toScreen(.Lanczos3); return }

        let peak = try highlights(current)
        let size = Pipeline.netSize(c.quality)

        if c.mode == .AnimeDenoise && c.scale > 1.15 { try network("Upscale_Denoise_CNN_x2_" + size) }
        else {
            try network((c.mode == .Anime ? "Restore_CNN_" : "Restore_CNN_Soft_") + size)
            if c.scale > 1.15 { try network("Upscale_CNN_x2_" + size) }
        }
        // Przy 720p i mniej jedno podwojenie nie wystarcza. Druga sieć działa na 4× większym obrazie, więc jest mniejsza.
        // Film 1080p na ekranie 5K jej nie potrzebuje: liczyłaby się w 8K i nie nadążała za 24 kl./s.
        // Wysokość liczymy bez czarnych pasów, z zapasem na zaokrąglenia.
        if c.scale > 2.2 && min(c.srcH, c.srcW * 9 / 16) <= 760 {
            try network(c.mode == .Anime ? "Restore_CNN_M" : "Restore_CNN_Soft_M")
            try network("Upscale_CNN_x2_M")
        }
        try clampHighlights(peak)
        recycle(peak)
        try toScreen(.CatmullRom)
    }

    // ---------------------------------------------------------------- kroki

    private func compute(_ msl: String, _ inputs: [MTLTexture], _ output: MTLTexture, table: MTLBuffer? = nil, params: [UInt8] = []) throws {
        steps.append(.compute(ComputeStep(kernel: try gpu.kernel(msl), textures: [output] + inputs, table: table, params: params)))
    }

    private func newTex(_ w: Int, _ h: Int, _ f: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
        if let i = free.firstIndex(where: { $0.width == w && $0.height == h && $0.pixelFormat == f }) { return free.remove(at: i) }
        let t = try gpu.texture(w, h, f)
        pooled.insert(ObjectIdentifier(t))
        return t
    }

    /// Oddaje teksturę do ponownego użycia. Wejścia i tekstury MetalFX nie pochodzą z `newTex`, więc zostają.
    private func recycle(_ t: MTLTexture) {
        if pooled.contains(ObjectIdentifier(t)) && !free.contains(where: { $0 === t }) { free.append(t) }
    }

    /// Kompiluje wszystkie warstwy naraz; kolejne użycie bierze je z pamięci.
    static func compile(_ gpu: Gpu, _ passes: [NetPass]) throws {
        var failure: Error?
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: passes.count) { i in
            do { _ = try gpu.kernel(passes[i].msl) } catch { lock.lock(); failure = error; lock.unlock() }
        }
        if let failure { throw failure }
    }

    private func network(_ name: String) throws {
        let passes = try Anime4K.load(name)
        try Pipeline.compile(gpu, passes)

        // Ostatni krok, w którym warstwa jest potrzebna.
        var lastUse: [String: Int] = [:]
        for (i, p) in passes.enumerated() { for name in p.inputs + [p.output] { lastUse[name] = i } }

        var main = current
        var layers: [String: MTLTexture] = [:]
        for (i, p) in passes.enumerated() {
            let inputs = try p.inputs.map { i -> MTLTexture in
                if i == "MAIN" { return main }
                guard let t = layers[i] else { throw GpuError("Sieć \(name): brak warstwy \(i)") }
                return t
            }
            let w = inputs[0].width * p.scale, h = inputs[0].height * p.scale
            if p.output == "MAIN" {
                let o = try newTex(w, h)
                try compute(p.msl, inputs, o)
                recycle(main)
                main = o
            } else {
                let o = try layers[p.output] ?? newTex(w, h)
                layers[p.output] = o
                try compute(p.msl, inputs, o)
            }
            for (name, last) in lastUse where last == i {
                if let t = layers.removeValue(forKey: name) { recycle(t) }
            }
        }
        current = main
        summary += (summary.isEmpty ? "" : " → ") + name.replacingOccurrences(of: "_CNN", with: "").replacingOccurrences(of: "_x2", with: "×2").replacingOccurrences(of: "_", with: " ")
    }

    private func toScreen(_ kernel: Kernel) throws {
        let zoom = current.width / config.srcW
        if zoom == 1 && !config.stretched { return }
        try scale(Kernels.resample(config.x, zoom: zoom, kernel), Kernels.resample(config.y, zoom: zoom, kernel))
    }

    private func scale(_ horizontal: Weights, _ vertical: Weights) throws {
        let mid = try newTex(horizontal.outSize, current.height)
        try filter(horizontal, current, mid, horizontal: true)
        recycle(current)
        let o = try newTex(horizontal.outSize, vertical.outSize)
        try filter(vertical, mid, o, horizontal: false)
        recycle(mid)
        current = o
    }

    private static let filterKernel = """
        struct FP { int taps, inMax, outSize, horizontal; };
        kernel void main0(texture2d<float, access::write> Out [[texture(0)]], texture2d<float, access::read> Src [[texture(1)]],
                          const device float *Table [[buffer(0)]], constant FP &c [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
            int i = c.horizontal ? int(id.x) : int(id.y);
            int s = int(Table[i]);
            float3 sum = float3(0);
            for (int k = 0; k < c.taps; k++) {
                int p = clamp(s + k, 0, c.inMax);
                uint2 at = c.horizontal ? uint2(p, id.y) : uint2(id.x, p);
                sum += Src.read(at).rgb * Table[c.outSize + i * c.taps + k];
            }
            Out.write(float4(sum, 1), id);
        }
        """

    private func filter(_ w: Weights, _ input: MTLTexture, _ output: MTLTexture, horizontal: Bool) throws {
        // Tabela: najpierw początki okien, potem wagi.
        let table = try gpu.table(w.start.map { Float($0) } + w.w)
        try compute(Pipeline.filterKernel, [input], output, table: table,
                    params: bytes([Int32(w.taps), Int32(w.inSize - 1), Int32(w.outSize), horizontal ? 1 : 0]))
    }

    /// Zapamiętuje najjaśniejszy punkt okolicy, żeby sieć nie dorysowała jasnych obwódek wokół linii.
    private func highlights(_ src: MTLTexture) throws -> MTLTexture {
        let peak = try newTex(src.width, src.height, .r16Float)
        try compute("""
            kernel void main0(texture2d<float, access::write> Out [[texture(0)]], texture2d<float, access::read> Src [[texture(1)]],
                              uint2 id [[thread_position_in_grid]]) {
                int2 last = int2(Src.get_width(), Src.get_height()) - 1;
                float m = 0;
                for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++)
                    m = max(m, dot(Src.read(uint2(clamp(int2(id) + int2(x, y), int2(0), last))).rgb, float3(0.299, 0.587, 0.114)));
                Out.write(float4(m), id);
            }
            """, [src], peak)
        return peak
    }

    private func clampHighlights(_ peak: MTLTexture) throws {
        let o = try newTex(current.width, current.height)
        try compute("""
            kernel void main0(texture2d<float, access::write> Out [[texture(0)]], texture2d<float, access::read> Src [[texture(1)]],
                              texture2d<float> Peak [[texture(2)]], uint2 id [[thread_position_in_grid]]) {
                float3 c = Src.read(id).rgb;
                float l = dot(c, float3(0.299, 0.587, 0.114));
                float2 uv = (float2(id) + 0.5) / float2(Out.get_width(), Out.get_height());
                Out.write(float4(c - max(0.0, l - Peak.sample(Linear, uv, level(0)).r), 1), id);
            }
            """, [current, peak], o)
        recycle(current)
        current = o
    }

    /// Odpowiednik trybu NVIDIA z Windows: skalowanie przestrzenne MetalFX wbudowane w system.
    /// Podwaja obraz, a resztę drogi do ekranu pokonuje zwykły filtr.
    private func buildMetalFX() -> Bool {
        let src = current
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = src.width; d.inputHeight = src.height
        d.outputWidth = src.width * 2; d.outputHeight = src.height * 2
        d.colorTextureFormat = src.pixelFormat
        d.outputTextureFormat = .rgba16Float
        d.colorProcessingMode = .perceptual
        guard MTLFXSpatialScalerDescriptor.supportsDevice(gpu.device), let scaler = d.makeSpatialScaler(device: gpu.device),
              let big = try? gpu.texture(d.outputWidth, d.outputHeight, .rgba16Float, usage: [.shaderRead, .renderTarget]) else {
            summary = "MetalFX niedostępne, zwykłe skalowanie"
            return false
        }
        scaler.colorTexture = src
        scaler.outputTexture = big
        steps.append(.custom { scaler.encode(commandBuffer: $0) })
        current = big
        summary = "MetalFX"
        return true
    }

    func encode(_ cmd: MTLCommandBuffer) { Gpu.encode(steps, into: cmd) }

    // ---------------------------------------------------------------- obraz końcowy

    private static let composeKernel = """
        struct CP { float sharpen, split, w, h; };
        static float3 At(texture2d<float, access::read> img, int2 p, int2 last) { return saturate(img.read(uint2(clamp(p, int2(0), last))).rgb); }
        kernel void main0(texture2d<float, access::write> Out [[texture(0)]], texture2d<float, access::read> Img [[texture(1)]],
                          texture2d<float, access::read> Orig [[texture(2)]], constant CP &c [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
            float2 pos = float2(id) + 0.5;
            int2 p = int2(id), last = int2(c.w, c.h) - 1;
            if (c.split > 0) {
                float d = pos.x - c.split * c.w;
                if (abs(d) < 1.5) { Out.write(float4(1, 0.77, 0.34, 1), id); return; }
                if (d < 0) { Out.write(float4(Orig.read(id).rgb, 1), id); return; }
            }
            float3 e = At(Img, p, last);
            if (c.sharpen > 0) {
                // Wyostrzanie zależne od lokalnego kontrastu (RCAS): nie przepala jasnych ani ciemnych krawędzi.
                float3 b = At(Img, p + int2(0, -1), last), d = At(Img, p + int2(-1, 0), last), f = At(Img, p + int2(1, 0), last), h = At(Img, p + int2(0, 1), last);
                float3 mn = min(min(b, d), min(f, h)), mx = max(max(b, d), max(f, h));
                float3 hitMin = mn / max(4 * mx, float3(1e-4)), hitMax = (1 - mx) / min(4 * mn - 4, float3(-1e-4));
                float3 l = max(-hitMin, hitMax);
                float lobe = max(-0.1875, min(max(l.r, max(l.g, l.b)), 0.0)) * c.sharpen;
                e = saturate((lobe * (b + d + f + h) + e) / (4 * lobe + 1));
            }
            // Delikatny szum o amplitudzie pół odcienia usuwa pasy na gradientach (np. niebo w anime).
            float n = fract(52.9829189 * fract(dot(pos, float2(0.06711056, 0.00583715)))) - 0.5;
            Out.write(float4(e + n / 255.0, 1), id);
        }
        """

    /// Rysuje wynik. Ta sama funkcja służy nakładce i testom zapisującym plik.
    static func compose(_ gpu: Gpu, _ cmd: MTLCommandBuffer, image: MTLTexture, original: MTLTexture, target: MTLTexture, sharpen: Float, split: Float) throws {
        let step = ComputeStep(kernel: try gpu.kernel(composeKernel), textures: [target, image, original],
                               params: bytes([sharpen, split, Float(image.width), Float(image.height)]))
        Gpu.encode([.compute(step)], into: cmd)
    }
}
