import Foundation

/// Jedna warstwa sieci neuronowej: co czyta, co zapisuje i kod Metal.
struct NetPass {
    let name: String
    let inputs: [String]
    let output: String
    let scale: Int
    let msl: String
}

/// Wczytuje oryginalne shadery Anime4K (GLSL dla odtwarzacza mpv, licencja MIT) i tłumaczy je
/// na shadery obliczeniowe Metal. Wagi sieci pozostają nietknięte.
enum Anime4K {
    private static var loaded: [String: [NetPass]] = [:]
    private static let lock = NSLock()

    /// Folder z plikami .glsl: w paczce programu, ze zmiennej OSTRZEJ_SHADERS albo z repozytorium.
    static let shaderDir: URL = {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["OSTRZEJ_SHADERS"] { candidates.append(URL(fileURLWithPath: env)) }
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("Shaders")) }
        candidates.append(URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../Ostrzej/Shaders").standardized)
        let probe = "Anime4K_Restore_CNN_M.glsl"
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(probe).path) } ?? candidates[0]
    }()

    static func load(_ name: String) throws -> [NetPass] {
        lock.lock(); defer { lock.unlock() }
        if let p = loaded[name] { return p }
        let url = shaderDir.appendingPathComponent("Anime4K_\(name).glsl")
        guard let glsl = try? String(contentsOf: url, encoding: .utf8) else { throw GpuError("Brak sieci: \(name) (\(url.path))") }
        let passes = parse(glsl)
        loaded[name] = passes
        return passes
    }

    private static func parse(_ glsl: String) -> [NetPass] {
        var result: [NetPass] = []
        let blocks = glsl.replacingOccurrences(of: "\r", with: "").components(separatedBy: "//!DESC ")
        for block in blocks.dropFirst() {
            let lines = block.components(separatedBy: "\n")
            var binds: [String] = []
            var save = "MAIN", scale = 1, body = ""
            for line in lines.dropFirst() {
                if line.hasPrefix("//!BIND ") { binds.append(line.dropFirst(8).trimmingCharacters(in: .whitespaces)) }
                else if line.hasPrefix("//!SAVE ") { save = line.dropFirst(8).trimmingCharacters(in: .whitespaces) }
                else if line.hasPrefix("//!WIDTH ") { scale = line.contains(" 2 *") ? 2 : 1 }
                else if !line.hasPrefix("//!") { body += line + "\n" }
            }
            result.append(NetPass(name: lines[0].trimmingCharacters(in: .whitespaces), inputs: binds, output: save, scale: scale,
                                  msl: translate(binds, body)))
        }
        return result
    }

    /// Metal nie ma zmiennych globalnych, więc kod GLSL trafia do struktury: tekstury i położenie piksela
    /// są jej polami, a `hook()` metodą. Macierze w obu językach są zapisane kolumnami, mnożenie zostaje bez zmian.
    private static func translate(_ binds: [String], _ glsl: String) -> String {
        var s = "struct Pass {\n    float2 POS, InPt, InSize;\n"
        var params = "", fill = ""
        for (i, b) in binds.enumerated() {
            let smp = b == "MAIN" ? "Linear" : "Point"
            s += "    texture2d<half> T_\(b);\n"
            s += "#define \(b)_tex(p) T_\(b).sample(\(smp), p, level(0))\n"
            s += "#define \(b)_texOff(o) T_\(b).sample(\(smp), POS + (o) * InPt, level(0))\n"
            s += "#define \(b)_pos POS\n#define \(b)_pt InPt\n#define \(b)_size InSize\n"
            params += "texture2d<half> I\(i) [[texture(\(i + 1))]], "
            fill += "    p.T_\(b) = I\(i);\n"
        }
        let body = glsl.replacingOccurrences(of: "ivec2", with: "int2").replacingOccurrences(of: "vec2", with: "float2")
            .replacingOccurrences(of: "vec4", with: "half4").replacingOccurrences(of: "mat4(", with: "half4x4(")
            .replacingOccurrences(of: ", 0.0))", with: ", 0.0h))")
        s += body + "};\n"
        s += "kernel void main0(texture2d<half, access::write> Out [[texture(0)]], \(params)uint2 id [[thread_position_in_grid]]) {\n"
        s += "    Pass p;\n\(fill)"
        s += "    p.InSize = float2(I0.get_width(), I0.get_height());\n    p.InPt = 1.0 / p.InSize;\n"
        s += "    p.POS = (float2(id) + 0.5) / float2(Out.get_width(), Out.get_height());\n"
        s += "    Out.write(p.hook(), id);\n}\n"
        return s
    }
}
