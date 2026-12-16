using System.Globalization;
using System.IO;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;

namespace Ostrzej.Engine;

/// <summary>Jedna warstwa sieci neuronowej: co czyta, co zapisuje i kod HLSL.</summary>
internal sealed record NetPass(string Name, string[] Inputs, string Output, int Scale, string Hlsl);

/// <summary>
/// Wczytuje oryginalne shadery Anime4K (GLSL dla odtwarzacza mpv, licencja MIT) i tłumaczy je
/// na shadery obliczeniowe DirectX. Wagi sieci pozostają nietknięte.
/// </summary>
internal static partial class Anime4K
{
    private static readonly Dictionary<string, NetPass[]> Loaded = [];

    public static NetPass[] Load(string name)
    {
        lock (Loaded)
        {
            if (Loaded.TryGetValue(name, out var p)) return p;
            using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream("Anime4K_" + name)
                ?? throw new FileNotFoundException("Brak sieci: " + name);
            return Loaded[name] = Parse(new StreamReader(s).ReadToEnd());
        }
    }

    [GeneratedRegex(@"mat4\(([^()]*)\) \* (go_\d+\([^()]*\)|g_\d+)")]
    private static partial Regex MatrixTimesVector();

    [GeneratedRegex(@"vec2\((\d+\.\d+)\)")]
    private static partial Regex ScalarVec2();

    private static NetPass[] Parse(string glsl)
    {
        var result = new List<NetPass>();
        string[] blocks = glsl.Replace("\r", "").Split("//!DESC ");
        foreach (string block in blocks.Skip(1))
        {
            string[] lines = block.Split('\n');
            var binds = new List<string>();
            string save = "MAIN";
            int scale = 1;
            var body = new StringBuilder();
            foreach (string line in lines.Skip(1))
            {
                if (line.StartsWith("//!BIND ")) binds.Add(line[8..].Trim());
                else if (line.StartsWith("//!SAVE ")) save = line[8..].Trim();
                else if (line.StartsWith("//!WIDTH ")) scale = line.Contains(" 2 *") ? 2 : 1;
                else if (!line.StartsWith("//!")) body.Append(line).Append('\n');
            }
            result.Add(new NetPass(lines[0].Trim(), [.. binds], save, scale, Translate(binds, body.ToString())));
        }
        return [.. result];
    }

    private static string Translate(List<string> binds, string body)
    {
        var h = new StringBuilder();
        h.Append("cbuffer C : register(b0) { float2 InSize; float2 InPt; float2 OutSize; float2 OutPt; };\n");
        h.Append("SamplerState Point : register(s0); SamplerState Linear : register(s1);\n");
        h.Append("RWTexture2D<float4> Out : register(u0);\nstatic float2 POS;\n");
        for (int i = 0; i < binds.Count; i++)
        {
            string b = binds[i], smp = b == "MAIN" ? "Linear" : "Point";
            h.Append(CultureInfo.InvariantCulture, $"Texture2D<float4> T_{b} : register(t{i});\n");
            h.Append($"#define {b}_tex(p) T_{b}.SampleLevel({smp}, p, 0)\n");
            h.Append($"#define {b}_texOff(o) T_{b}.SampleLevel({smp}, POS + (o) * InPt, 0)\n");
            h.Append($"#define {b}_pos POS\n#define {b}_pt InPt\n#define {b}_size InSize\n");
        }
        // GLSL trzyma macierze kolumnami, HLSL wierszami, więc M * v zapisujemy jako mul(v, M).
        body = MatrixTimesVector().Replace(body, "mul($2, float4x4($1))");
        body = ScalarVec2().Replace(body, "vec2($1, $1)");
        body = body.Replace("ivec2", "int2").Replace("vec2", "float2").Replace("vec4", "float4").Replace("fract(", "frac(");
        h.Append(body);
        h.Append("\n[numthreads(8, 8, 1)] void main(uint3 id : SV_DispatchThreadID) {\n");
        h.Append("    if (any(id.xy >= uint2(OutSize))) return;\n");
        h.Append("    POS = (id.xy + 0.5) * OutPt;\n    Out[id.xy] = hook();\n}\n");
        return h.ToString();
    }
}
