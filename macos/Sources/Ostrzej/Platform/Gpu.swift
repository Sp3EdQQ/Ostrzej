import Foundation
import IOSurface
import Metal

struct GpuError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

/// Jedno wywołanie shadera obliczeniowego. Tekstura 0 to wynik, kolejne to wejścia;
/// bufor 0 to tablica wag, bufor 1 to stałe.
struct ComputeStep {
    let kernel: MTLComputePipelineState
    let textures: [MTLTexture]
    var table: MTLBuffer?
    var params: [UInt8] = []
}

enum Step {
    case compute(ComputeStep)
    case custom((MTLCommandBuffer) -> Void)
}

/// Urządzenie Metal, kolejka poleceń i skompilowane shadery.
final class Gpu {
    let device: MTLDevice
    let queue: MTLCommandQueue
    var name: String { device.name }

    private var kernels: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    static let prelude = """
        #include <metal_stdlib>
        using namespace metal;
        constexpr sampler Point(coord::normalized, address::clamp_to_edge, filter::nearest);
        constexpr sampler Linear(coord::normalized, address::clamp_to_edge, filter::linear);

        """

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw GpuError("Nie udało się uruchomić Metal.") }
        device = d
        queue = q
    }

    /// Kompiluje shader z funkcją `main0`. Można wołać z wielu wątków naraz.
    func kernel(_ source: String) throws -> MTLComputePipelineState {
        lock.lock()
        let cached = kernels[source]
        lock.unlock()
        if let cached { return cached }
        let state: MTLComputePipelineState
        do {
            let library = try device.makeLibrary(source: Gpu.prelude + source, options: nil)
            guard let f = library.makeFunction(name: "main0") else { throw GpuError("brak funkcji main0") }
            state = try device.makeComputePipelineState(function: f)
        } catch { throw GpuError("Błąd kompilacji shadera: \(error)") }
        lock.lock()
        kernels[source] = state
        lock.unlock()
        return state
    }

    func texture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, usage: MTLTextureUsage = [.shaderRead, .shaderWrite], shared: Bool = false) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = shared ? .shared : .private
        guard let t = device.makeTexture(descriptor: d) else { throw GpuError("Brak pamięci karty na teksturę \(w)×\(h)") }
        return t
    }

    func table(_ values: [Float]) throws -> MTLBuffer {
        guard let b = device.makeBuffer(bytes: values, length: values.count * 4, options: .storageModeShared) else { throw GpuError("Brak pamięci karty na tablicę wag") }
        return b
    }

    /// Klatka z przechwytywania jako tekstura, bez kopiowania.
    func wrap(_ surface: IOSurfaceRef) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface), mipmapped: false)
        d.usage = .shaderRead
        return device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
    }

    /// Piksele BGRA tekstury trzymanej w pamięci wspólnej (po zakończeniu pracy karty).
    static func read(_ t: MTLTexture) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: t.width * t.height * 4)
        px.withUnsafeMutableBytes {
            t.getBytes($0.baseAddress!, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        }
        return px
    }

    static func copy(_ cmd: MTLCommandBuffer, from src: MTLTexture, x: Int = 0, y: Int = 0, w: Int, h: Int, to dst: MTLTexture, dx: Int = 0, dy: Int = 0) {
        guard let blit = cmd.makeBlitCommandEncoder() else { return }
        blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x, y: y, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: dst, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: dx, y: dy, z: 0))
        blit.endEncoding()
    }

    static func encode(_ steps: [Step], into cmd: MTLCommandBuffer) {
        var enc: MTLComputeCommandEncoder?
        for step in steps {
            switch step {
            case .compute(let s):
                if enc == nil { enc = cmd.makeComputeCommandEncoder() }
                guard let e = enc else { continue }
                e.setComputePipelineState(s.kernel)
                e.setTextures(s.textures, range: 0..<s.textures.count)
                if let t = s.table { e.setBuffer(t, offset: 0, index: 0) }
                if !s.params.isEmpty { s.params.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: 1) } }
                let out = s.textures[0], tw = s.kernel.threadExecutionWidth
                e.dispatchThreads(MTLSize(width: out.width, height: out.height, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: tw, height: max(1, s.kernel.maxTotalThreadsPerThreadgroup / tw), depth: 1))
            case .custom(let run):
                enc?.endEncoding()
                enc = nil
                run(cmd)
            }
        }
        enc?.endEncoding()
    }
}

func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes { Array($0) } }
