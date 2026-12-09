import Foundation
import Metal

/// Шейдеры авторов Wallpaper Engine (effects/workshop/…): GLSL-диалект WE → Metal Shading Language.
///
/// Код автора не переписывается по смыслу. Каждая стадия (вершинная и фрагментная) оборачивается в структуру:
/// uniform-переменные, текстуры, attribute и varying становятся её полями, функции автора — её методами,
/// main() — методом we_main(). Типы и встроенные функции GLSL/HLSL (vec2, mul, frac, texSample2D…)
/// подставляет препроцессор Metal; комбо (#if MASK…) — макросы. Общие функции WE (common.h, common_blending.h)
/// заменены своими реализациями в прелюдии.
enum WEShaderMSL {
    struct Uniform {
        var name: String
        var type: String          // тип GLSL: float, vec2, mat4, int…
        var count: Int            // > 1 — массив
        var meta: [String: Any]   // JSON из комментария: material, default…
        var offset = 0            // в массиве float
        var size: Int { Self.floats(type) * count }
        static func floats(_ t: String) -> Int {
            switch t {
            case "vec2", "ivec2", "bvec2": return 2
            case "vec3", "ivec3", "bvec3": return 3
            case "vec4", "ivec4", "bvec4", "mat2": return 4
            case "mat3": return 9
            case "mat4": return 16
            default: return 1
            }
        }
    }
    struct Sampler { var name: String; var slot: Int; var meta: [String: Any] }

    struct Program {
        var source: String
        var uniforms: [Uniform]
        var floatCount: Int
        var samplers: [Sampler]
        var combos: [String: Int]
        var dynamic: Bool          // зависит от времени, курсора или звука — пересчитывать каждый кадр
    }

    /// Значения комбо по умолчанию из строк «// [COMBO] {…}».
    static func comboDefaults(_ src: String) -> [String: Int] {
        var out: [String: Int] = [:]
        for line in src.components(separatedBy: "\n") {
            guard let r = line.range(of: "[COMBO]") else { continue }
            let js = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let o = json(js), let name = o["combo"] as? String else { continue }
            out[name] = (o["default"] as? NSNumber)?.intValue ?? 0
        }
        return out
    }

    /// bound(slot) — задана ли текстура в слоте (для комбо вроде MASK у текстур).
    static func translate(vert: String, frag: String, combos given: [String: Int], bound: (Int) -> Bool) -> Program {
        var combos = comboDefaults(vert).merging(comboDefaults(frag)) { a, _ in a }
        var uniforms: [Uniform] = [], samplers: [Sampler] = []
        var varyings: [(String, String)] = [], attributes: [(String, String)] = []
        var seen = Set<String>()

        func strip(_ src: String, vertex: Bool) -> String {
            var lines: [String] = []
            var depth = 0
            for raw in src.components(separatedBy: "\n") {
                let line = raw.replacingOccurrences(of: "\r", with: "")
                var t = line.trimmingCharacters(in: .whitespaces)
                t = t.replacingOccurrences(of: #"\b(highp|mediump|lowp)\s+"#, with: "", options: .regularExpression)
                if t.hasPrefix("#require") { lines.append(""); continue }
                // GLSL 3: in/out вместо attribute/varying
                if let m = match(t, #"^(in|out)\s+(\w+)\s+(\w+)\s*(\[\s*\w+\s*\])?\s*;"#) {
                    if m[1] == "out" && !vertex { lines.append(""); continue }
                    t = (vertex && m[1] == "in" ? "attribute " : "varying ") + m[2] + " " + m[3] + m[4] + ";"
                }
                // Лишний #endif компилятор WE прощает — Metal нет
                if t.hasPrefix("#if") { depth += 1 }
                if t.hasPrefix("#endif") { if depth == 0 { lines.append(""); continue }; depth -= 1 }
                if t.hasPrefix("#include") || t.hasPrefix("#version") || t.hasPrefix("precision ") { lines.append(""); continue }
                if let m = match(t, #"^uniform\s+(\w+)\s+(\w+)\s*(?:\[\s*(\w+)\s*\])?\s*;\s*(?://\s*(.*))?$"#) {
                    let type = m[1], name = m[2]
                    let meta = m[4].isEmpty ? [:] : (json(m[4]) ?? [:])
                    if seen.insert(name).inserted {
                        if type == "sampler2D" {
                            let slot = Int(name.replacingOccurrences(of: "g_Texture", with: "")) ?? samplers.count
                            samplers.append(Sampler(name: name, slot: slot, meta: meta))
                            if let c = meta["combo"] as? String { combos[c] = bound(slot) ? 1 : 0 }
                        } else {
                            uniforms.append(Uniform(name: name, type: type, count: max(1, Int(m[3]) ?? 1), meta: meta))
                        }
                    }
                    lines.append(""); continue
                }
                if let m = match(t, #"^varying\s+(\w+)\s+(\w+)\s*(\[\s*\w+\s*\])?\s*;"#) {
                    if !varyings.contains(where: { $0.1 == m[2] + m[3] }) && !varyings.contains(where: { $0.1.hasPrefix(m[2] + "[") || $0.1 == m[2] }) {
                        varyings.append((m[1], m[2] + m[3].replacingOccurrences(of: " ", with: "")))
                    }
                    lines.append(""); continue
                }
                if let m = match(t, #"^attribute\s+(\w+)\s+(\w+)\s*;"#) {
                    if !attributes.contains(where: { $0.1 == m[2] }) { attributes.append((m[1], m[2])) }
                    lines.append(""); continue
                }
                lines.append(line)
            }
            var s = lines.joined(separator: "\n")
            // Параметры out/inout → ссылки, in — просто значение
            s = s.replacingOccurrences(of: #"\b(inout|out)\s+(const\s+)?(\w+)\s+(\w+)"#, with: "thread $3& $4", options: .regularExpression)
            s = s.replacingOccurrences(of: #"([(,]\s*)(const\s+)?in\s+(\w+\s+\w+)"#, with: "$1$2$3", options: .regularExpression)
            s = s.replacingOccurrences(of: #"\bstatic\s+"#, with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: #"\bvoid\s+main\s*\("#, with: "void we_main(", options: .regularExpression)
            return castDecls(s)
        }
        var vbody = strip(vert, vertex: true), fbody = strip(frag, vertex: false)
        // Служебные uniform WE, которые шейдер использует, не объявив (компилятор WE добавляет их сам)
        for (name, type) in Self.systemUniforms where !seen.contains(name) {
            if (vbody + fbody).range(of: "\\b\(name)\\b", options: .regularExpression) != nil {
                seen.insert(name); uniforms.append(Uniform(name: name, type: type, count: 1, meta: [:]))
            }
        }
        // Функции, которым нужны текстуры (размытие из common_blur.h), — методы структуры, только если используются
        func members(_ body: String) -> String {
            var used = Set<String>(), text = body, grew = true
            while grew {
                grew = false
                for (name, code) in Self.memberHelpers where !used.contains(name)
                    && text.range(of: "\\b\(name)\\s*\\(", options: .regularExpression) != nil
                    && body.range(of: "\\b(vec[234]|float[234]?)\\s+\(name)\\s*\\(", options: .regularExpression) == nil {
                    used.insert(name); text += "\n" + code; grew = true
                }
            }
            return Self.memberHelpers.filter { used.contains($0.0) }.map(\.1).joined(separator: "\n") + "\n"
        }
        vbody = members(vbody) + vbody
        fbody = members(fbody) + fbody
        for (k, v) in given { combos[k] = v }

        var off = 0
        for i in uniforms.indices { uniforms[i].offset = off; off += uniforms[i].size }
        let all = vert + frag
        let dynamic = ["g_Time", "g_Pointer", "g_Audio", "g_Daytime", "g_Frametime", "g_Parallax"].contains { all.contains($0) }

        // Поля структуры: uniform, текстуры, attribute, varying
        // Uniform читаются прямо из буфера через макросы (копировать их в структуру на каждый пиксель дорого);
        // массивы векторов — исключение, они копируются
        func copied(_ u: Uniform) -> Bool { u.count > 1 && Uniform.floats(u.type) > 1 }
        var fields = "    constant float* U;\n"
        for u in uniforms where copied(u) { fields += "    \(u.type) \(u.name)[\(u.count)];\n" }
        for s in samplers { fields += "    texture2d<float> \(s.name);\n" }
        fields += "    sampler smp;\n    float4 gl_Position; float4 gl_FragColor; float4 gl_FragCoord;\n"
        for (t, n) in attributes { fields += "    \(t) \(n);\n" }
        for (t, n) in varyings where !attributes.contains(where: { $0.1 == n }) { fields += "    \(t) \(n);\n" }

        func el(_ type: String, _ o: String) -> String {
            switch type {
            case "float": return "U[\(o)]"
            case "int", "uint": return "int(U[\(o)])"
            case "bool": return "(U[\(o)] != 0.0)"
            case "vec2": return "float2(U[\(o)], U[\(o)+1])"
            case "vec3": return "float3(U[\(o)], U[\(o)+1], U[\(o)+2])"
            case "vec4": return "float4(U[\(o)], U[\(o)+1], U[\(o)+2], U[\(o)+3])"
            case "ivec2": return "int2(U[\(o)], U[\(o)+1])"
            case "ivec3": return "int3(U[\(o)], U[\(o)+1], U[\(o)+2])"
            case "ivec4": return "int4(U[\(o)], U[\(o)+1], U[\(o)+2], U[\(o)+3])"
            case "mat2": return "float2x2(float2(U[\(o)], U[\(o)+1]), float2(U[\(o)+2], U[\(o)+3]))"
            case "mat3": return "float3x3(float3(U[\(o)], U[\(o)+1], U[\(o)+2]), float3(U[\(o)+3], U[\(o)+4], U[\(o)+5]), float3(U[\(o)+6], U[\(o)+7], U[\(o)+8]))"
            case "mat4": return "float4x4(float4(U[\(o)], U[\(o)+1], U[\(o)+2], U[\(o)+3]), float4(U[\(o)+4], U[\(o)+5], U[\(o)+6], U[\(o)+7]), float4(U[\(o)+8], U[\(o)+9], U[\(o)+10], U[\(o)+11]), float4(U[\(o)+12], U[\(o)+13], U[\(o)+14], U[\(o)+15]))"
            default: return "U[\(o)]"
            }
        }
        var macros = ""
        for u in uniforms where !copied(u) {
            macros += u.count > 1 ? "#define \(u.name) (U + \(u.offset))\n" : "#define \(u.name) (\(el(u.type, "\(u.offset)")))\n"
        }
        let el2 = el
        func load(_ to: String) -> String {
            var s = "    \(to).U = U;\n"
            for u in uniforms where copied(u) {
                let k = Uniform.floats(u.type)
                func el(_ o: String) -> String { el2(u.type, o) }
                if u.count > 1 {
                    s += "    for (int i = 0; i < \(u.count); i++) { \(to).\(u.name)[i] = \(el("\(u.offset) + i * \(k)")); }\n"
                }
            }
            return s
        }

        var src = "#include <metal_stdlib>\nusing namespace metal;\n"
        for (k, v) in combos.sorted(by: { $0.key < $1.key }) where k.range(of: #"^[A-Za-z_]\w*$"#, options: .regularExpression) != nil {
            src += "#define \(k) \(v)\n"
        }
        src += prelude
        src += macros
        // Varying: выход вершинной стадии = вход фрагментной
        src += "struct WEVary {\n    float4 we_pos [[position]];\n"
        // Массивы в выходе вершинной стадии Metal не принимает — раскладываем по отдельным полям
        for (t, n) in varyings {
            let parts = n.components(separatedBy: "[")
            if parts.count == 2, let k = Int(parts[1].dropLast()) {
                for i in 0..<k { src += "    \(t) \(parts[0])_\(i);\n" }
            } else { src += "    \(t) \(n);\n" }
        }
        src += "};\n\n"
        // Макросы вершинного кода не должны протечь во фрагментный
        let vdefs = Set(matches(vbody, #"(?m)^\s*#\s*define\s+(\w+)"#))
        src += "struct WEVtx {\n\(fields)\n#line 1 \"vert\"\n\(vbody)\n};\n#line 1 \"tail1\"\n"
        for d in vdefs.sorted() { src += "#undef \(d)\n" }
        src += "struct WEFrg {\n\(fields)\n#line 1 \"frag\"\n\(fbody)\n};\n#line 1 \"tail2\"\n\n"

        // Вершины: полноэкранный прямоугольник, uv (0,0) — левый верх, как в WE (D3D)
        src += "vertex WEVary weV(uint vid [[vertex_id]], constant float* U [[buffer(0)]]) {\n"
        src += "    const float2 P[6] = { float2(-1, 1), float2(1, 1), float2(-1, -1), float2(-1, -1), float2(1, 1), float2(1, -1) };\n"
        src += "    float2 p = P[vid], uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);\n"
        src += "    WEVtx c;\n" + load("c")
        for (t, n) in attributes {
            switch n {
            case "a_Position": src += "    c.a_Position = \(t == "vec4" ? "float4(p, 0, 1)" : (t == "vec2" ? "p" : "float3(p, 0)"));\n"
            default:
                let v = t == "vec4" ? "float4(uv, uv)" : (t == "vec3" ? "float3(uv, 0)" : (t == "vec2" ? "uv" : "uv.x"))
                src += "    c.\(n) = \(v);\n"
            }
        }
        src += "    c.gl_Position = float4(p, 0, 1);\n    c.we_main();\n    WEVary o;\n    o.we_pos = c.gl_Position;\n"
        let vset = Set(matches(vbody, #"\b(v_\w+|\w+)\b"#))
        for (_, n) in varyings where vset.contains(arrBase(n)) { src += copyVar("o", "c", n) }
        src += "    return o;\n}\n\n"

        src += "fragment float4 weF(WEVary in [[stage_in]], constant float* U [[buffer(0)]], sampler sm [[sampler(0)]]"
        for s in samplers { src += ", texture2d<float> t\(s.slot) [[texture(\(s.slot))]]" }
        src += ") {\n    WEFrg c;\n" + load("c")
        for s in samplers { src += "    c.\(s.name) = t\(s.slot);\n" }
        src += "    c.smp = sm;\n    c.gl_FragCoord = in.we_pos;\n    c.gl_FragColor = float4(0);\n"
        for (_, n) in varyings { src += copyVar("c", "in", n) }
        src += "    c.we_main();\n    float4 r = saturate(c.gl_FragColor);\n    return float4(r.rgb * r.a, r.a);\n}\n"
        return Program(source: src, uniforms: uniforms, floatCount: max(1, off), samplers: samplers, combos: combos, dynamic: dynamic)
    }

    // MARK: Прелюдия: типы и функции GLSL/HLSL, общие функции WE

    static let prelude: String = """
#define HLSL 1
#define vec2 float2
#define vec3 float3
#define vec4 float4
#define ivec2 int2
#define ivec3 int3
#define ivec4 int4
#define uvec2 uint2
#define uvec3 uint3
#define uvec4 uint4
#define bvec2 bool2
#define bvec3 bool3
#define bvec4 bool4
#define mat2 float2x2
#define mat3 float3x3
#define mat4 float4x4
#define sampler2D texture2d<float>
#define highp
#define mediump
#define lowp
#define frac fract
#define lerp mix
#define ddx dfdx
#define ddy dfdy
#define dFdx dfdx
#define dFdy dfdy
#define inversesqrt rsqrt
#define mul(a, b) ((b) * (a))
#define CAST2(x) (float2(x))
#define CAST3(x) (float3(x))
#define CAST4(x) (float4(x))
#define CAST3X3(m) (we_m3(m))
#define texSample2D(t, uv) we_unpm((t).sample(smp, (uv)))
#define texSample2DLod(t, uv, l) we_unpm((t).sample(smp, (uv), level(l)))
#define texture2D texSample2D
#define texture2DLod texSample2DLod
#define discard discard_fragment()
#undef M_PI
#undef M_PI_2
#define M_PI 3.14159265359
#define M_PI_HALF 1.57079632679
#define M_PI_2 6.28318530718
#define SQRT_2 1.41421356237
#define SQRT_3 1.73205080756

// Цвета в LiveWall премультиплицированы, шейдеры WE ждут обычные
inline float4 we_unpm(float4 c) { return float4(c.a > 0.0001 ? c.rgb / c.a : float3(0.0), c.a); }
inline float3x3 we_m3(float4x4 m) { return float3x3(m[0].xyz, m[1].xyz, m[2].xyz); }

template <typename T> inline T mod(T x, T y) { return x - y * floor(x / y); }
inline float2 mod(float2 x, float y) { return x - y * floor(x / y); }
inline float3 mod(float3 x, float y) { return x - y * floor(x / y); }
inline float4 mod(float4 x, float y) { return x - y * floor(x / y); }
inline float atan(float y, float x) { return atan2(y, x); }
inline float2 atan(float2 y, float2 x) { return atan2(y, x); }
inline float max(float a, int b) { return metal::max(a, float(b)); }
inline float max(int a, float b) { return metal::max(float(a), b); }
inline float min(float a, int b) { return metal::min(a, float(b)); }
inline float min(int a, float b) { return metal::min(float(a), b); }
inline float pow(float a, int b) { return metal::pow(a, float(b)); }
inline float step(int a, float b) { return metal::step(float(a), b); }
inline float step(float a, int b) { return metal::step(a, float(b)); }
inline float clamp(float x, int a, int b) { return metal::clamp(x, float(a), float(b)); }
inline float smoothstep(int a, int b, float x) { return metal::smoothstep(float(a), float(b), x); }
inline float smoothstep(int a, float b, float x) { return metal::smoothstep(float(a), b, x); }
inline float smoothstep(float a, int b, float x) { return metal::smoothstep(a, float(b), x); }
inline float mix(float a, float b, int t) { return metal::mix(a, b, float(t)); }

// Общие функции WE (common.h) — свои реализации
inline float greyscale(float3 c) { return dot(c, float3(0.11, 0.59, 0.3)); }
inline float2 rotateVec2(float2 v, float r) { float c = cos(r), s = sin(r); return float2(v.x * c - v.y * s, v.x * s + v.y * c); }
inline float3 hsv2rgb(float3 c) {
    float3 p = abs(fract(c.xxx + float3(1.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
    return c.z * mix(float3(1.0), saturate(p - 1.0), c.y);
}
inline float3 rgb2hsv(float3 c) {
    float mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b)), d = mx - mn;
    float h = 0.0;
    if (d > 1e-6) {
        if (mx == c.r) h = (c.g - c.b) / d; else if (mx == c.g) h = 2.0 + (c.b - c.r) / d; else h = 4.0 + (c.r - c.g) / d;
        h = fract(h / 6.0 + 1.0);
    }
    return float3(h, mx > 1e-6 ? d / mx : 0.0, mx);
}
inline float we_c1(float x) { return x; }
inline float we_c1(float2 v) { return v.x; }
inline float we_c1(float3 v) { return v.x; }
inline float we_c1(float4 v) { return v.x; }
inline float2 we_c2(float x) { return float2(x); }
inline float2 we_c2(float2 v) { return v; }
inline float2 we_c2(float3 v) { return v.xy; }
inline float2 we_c2(float4 v) { return v.xy; }
inline float3 we_c3(float x) { return float3(x); }
inline float3 we_c3(float3 v) { return v; }
inline float3 we_c3(float4 v) { return v.xyz; }
inline float4 we_c4(float x) { return float4(x); }
inline float4 we_c4(float4 v) { return v; }
inline float2 rotateVec2(float4 v, float r) { return rotateVec2(v.xy, r); }
inline float2 rotateVec2(float3 v, float r) { return rotateVec2(v.xy, r); }
inline float2 blurRotateVec2(float2 v, float r) { return rotateVec2(v, r); }
inline float2 ApplyCompositeOffset(float2 uv, float2 res) { return uv; }
inline float4 ApplyComposite(float4 original, float4 effect) { return effect; }
inline float3 DecompressNormal(float4 n) { float2 xy = n.xy * 2.0 - 1.0; return float3(xy, sqrt(saturate(1.0 - dot(xy, xy)))); }
inline float4 DecompressNormalWithMask(float4 n) { float2 xy = n.xy * 2.0 - 1.0; return float4(xy, sqrt(saturate(1.0 - dot(xy, xy))), n.a); }
inline float ConvertSampleR8(float4 s) { return s.r; }
inline float4 ConvertTexture0Format(float4 s) { return s; }
inline float4 ConvertTextureFormat(int f, float4 s) { return s; }
inline float3x3 inverse(float3x3 m) {
    float3 a = m[0], b = m[1], c = m[2];
    float3 r0 = cross(b, c), r1 = cross(c, a), r2 = cross(a, b);
    float det = dot(a, r0);
    return transpose(float3x3(r0, r1, r2)) * (1.0 / det);
}
// Проективное отображение единичного квадрата на четырёхугольник p0…p3 (для перспективы)
inline float3x3 squareToQuad(float2 p0, float2 p1, float2 p2, float2 p3) {
    float2 s = p0 - p1 + p2 - p3;
    float2 d1 = p1 - p2, d2 = p3 - p2;
    float g = 0.0, h = 0.0;
    float den = d1.x * d2.y - d2.x * d1.y;
    if (abs(den) > 1e-8) { g = (s.x * d2.y - d2.x * s.y) / den; h = (d1.x * s.y - s.x * d1.y) / den; }
    float a = p1.x - p0.x + g * p1.x, b = p3.x - p0.x + h * p3.x;
    float d = p1.y - p0.y + g * p1.y, e = p3.y - p0.y + h * p3.y;
    return float3x3(float3(a, d, g), float3(b, e, h), float3(p0.x, p0.y, 1.0));
}
inline float4 Desaturate(float3 c, float k) { return float4(mix(c, float3(greyscale(c)), k), 1.0); }
\(weBlendMSL)
inline float3 RGBToHSL(float3 c) { return rgb2hsl(c); }
inline float HueToRGB(float f1, float f2, float h) { return hue2rgb(f1, f2, h); }
inline float3 HSLToRGB(float3 h) { return hsl2rgb(h); }
inline float3 ContrastSaturationBrightness(float3 c, float brt, float sat, float con) {
    float3 b = c * brt;
    float3 s = mix(float3(dot(b, float3(0.2125, 0.7154, 0.0721))), b, sat);
    return mix(float3(0.5), s, con);
}
inline float3 ApplyBlending(int m, float3 A, float3 B, float o) { return weBlend(m, A, B, o); }
#define BlendNormal(a, b) (b)
#define BlendMultiply(a, b) ((a) * (b))
#define BlendAverage(a, b) (((a) + (b)) / 2.0)
#define BlendAdd(a, b) min((a) + (b), float3(1.0))
#define BlendSubstract(a, b) max((a) + (b) - float3(1.0), float3(0.0))
#define BlendDifference(a, b) abs((a) - (b))
#define BlendNegation(a, b) (float3(1.0) - abs(float3(1.0) - (a) - (b)))
#define BlendExclusion(a, b) ((a) + (b) - 2.0 * (a) * (b))
#define BlendLighten(a, b) max((b), (a))
#define BlendDarken(a, b) min((b), (a))
#define BlendLinearDodge(a, b) min((a) + (b), float3(1.0))
#define BlendLinearBurn(a, b) max((a) + (b) - float3(1.0), float3(0.0))
#define BlendPhoenix(a, b) (min((a), (b)) - max((a), (b)) + float3(1.0))
#define BlendOpacity(a, b, F, O) mix((a), F((a), (b)), (O))
#define BlendScreen(a, b) weBlend(7, (a), (b), 1.0)
#define BlendOverlay(a, b) weBlend(11, (a), (b), 1.0)
#define BlendSoftLight(a, b) weBlend(12, (a), (b), 1.0)
#define BlendHardLight(a, b) weBlend(13, (a), (b), 1.0)
#define BlendColorDodge(a, b) weBlend(8, (a), (b), 1.0)
#define BlendColorBurn(a, b) weBlend(3, (a), (b), 1.0)
#define BlendLinearLight(a, b) weBlend(15, (a), (b), 1.0)
#define BlendVividLight(a, b) weBlend(14, (a), (b), 1.0)
#define BlendPinLight(a, b) weBlend(16, (a), (b), 1.0)
#define BlendHardMix(a, b) weBlend(17, (a), (b), 1.0)
#define BlendReflect(a, b) weBlend(21, (a), (b), 1.0)
#define BlendGlow(a, b) weBlend(22, (a), (b), 1.0)
#define BlendHue(a, b) weBlend(26, (a), (b), 1.0)
#define BlendSaturation(a, b) weBlend(27, (a), (b), 1.0)
#define BlendColor(a, b) weBlend(28, (a), (b), 1.0)
#define BlendLuminosity(a, b) weBlend(29, (a), (b), 1.0)
#define BlendTint(a, b) (float3(max((a).x, max((a).y, (a).z))) * (b))

"""

    /// HLSL неявно укорачивает векторы (vec2 a = vec4…) и размножает скаляры (vec3 a = 0.5) — Metal нет.
    /// Объявления с инициализацией оборачиваются в we_cN(…), которая делает то же явно.
    static func castDecls(_ s: String) -> String {
        guard let rx = try? NSRegularExpression(pattern: #"(?<![\w.])(vec[234]|float)(\s+)(\w+)(\s*)=(\s*)([^;{}]+);"#) else { return s }
        var out = "", last = s.startIndex
        for m in rx.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let all = Range(m.range, in: s) else { continue }
            func g(_ i: Int) -> String { Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
            let expr = g(6)
            // Несколько объявлений через запятую или присваивание внутри — не трогаем
            var depth = 0, simple = true
            let chars = Array(expr)
            for (i, ch) in chars.enumerated() {
                if ch == "(" || ch == "[" { depth += 1 } else if ch == ")" || ch == "]" { depth -= 1 }
                else if ch == "," && depth == 0 { simple = false; break }
                else if ch == "=" && depth == 0 {
                    let prev = i > 0 ? chars[i - 1] : " ", next = i + 1 < chars.count ? chars[i + 1] : " "
                    if !"=<>!".contains(prev) && next != "=" { simple = false; break }
                }
            }
            guard simple, depth == 0 else { continue }
            let t = g(1), n = t == "float" ? "1" : String(t.last!)
            out += s[last..<all.lowerBound]
            out += "\(t)\(g(2))\(g(3))\(g(4))=\(g(5))we_c\(n)(\(expr));"
            last = all.upperBound
        }
        out += s[last...]
        return out
    }

    /// Сборка: при ошибке «implicit conversions between vector types» строка с ошибкой правится
    /// (длинные векторы укорачиваются, как сделал бы HLSL), и сборка повторяется.
    static func pipeline(_ p: Program, device: MTLDevice, format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        var src = p.source
        var lastError: Error? = nil
        for _ in 0..<24 {
            do {
                let lib = try device.makeLibrary(source: src, options: nil)
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = lib.makeFunction(name: "weV"); d.fragmentFunction = lib.makeFunction(name: "weF")
                d.colorAttachments[0].pixelFormat = format
                return try device.makeRenderPipelineState(descriptor: d)
            } catch {
                lastError = error
                if let fixed = fixTruncation(src, error: (error as NSError).localizedDescription) { src = fixed; continue }
                // «#define mask 1.0;» — точка с запятой в макросе-значении ломает выражения; WE такое прощает
                if let fixed = stripDefineSemicolons(src) { src = fixed; continue }
                break
            }
        }
        throw lastError ?? NSError(domain: "WEShader", code: 1)
    }

    /// Убирает «;» в конце простых макросов-значений (#define NAME выражение;). nil — таких нет.
    static func stripDefineSemicolons(_ src: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: #"(?m)^([ \t]*#define[ \t]+\w+[ \t]+[^;\n(]*[^;\s])[ \t]*;[ \t]*$"#) else { return nil }
        let r = NSRange(src.startIndex..., in: src)
        guard rx.firstMatch(in: src, range: r) != nil else { return nil }
        return rx.stringByReplacingMatches(in: src, range: r, withTemplate: "$1")
    }

    static func fixTruncation(_ src: String, error: String) -> String? {
        var lines = src.components(separatedBy: "\n")
        let types = declaredDims(src)
        var changed = false
        guard let head = try? NSRegularExpression(pattern: #"^(\w+):(\d+):\d+: error: (.*)$"#),
              let trx = try? NSRegularExpression(pattern: #"'(?:float|half|int)(\d?)'"#),
              let irx = try? NSRegularExpression(pattern: #"(?<![\w.])([A-Za-z_]\w*)(?![\w.(])"#) else { return nil }
        let errLines = error.components(separatedBy: "\n")
        for (ei, el) in errLines.enumerated() {
            guard let m = head.firstMatch(in: el, range: NSRange(el.startIndex..., in: el)) else { continue }
            func g(_ i: Int) -> String { Range(m.range(at: i), in: el).map { String(el[$0]) } ?? "" }
            let msg = g(3)
            // Аргумент функции длиннее параметра (vec4 в vec3): HLSL укорачивает молча, Metal — ошибка
            // Одна правка аргумента за проход: после вставки колонки следующих ошибок сдвигаются
            if !changed, let fix = fixArgument(lines: lines, file: g(1), line: Int(g(2)), column: col(el), msg: msg,
                                     notes: Array(errLines[(ei + 1)...].prefix(while: { !$0.contains(": error: ") }))) {
                return fix.joined(separator: "\n")
            }
            let implicitVec = msg.hasPrefix("implicit conversions between vector types")
            guard implicitVec || msg.contains("from incompatible type") || msg.contains("with an expression of incompatible type"),
                  let ln = Int(g(2)) else { continue }
            // Размерности типов в сообщении: первая — куда присваивают, вторая — что
            let dims = trx.matches(in: msg, range: NSRange(msg.startIndex..., in: msg)).compactMap { r -> Int? in
                guard let x = Range(r.range(at: 1), in: msg) else { return nil }
                return msg[x].isEmpty ? 1 : Int(msg[x])
            }
            guard dims.count >= 2 else { continue }
            let target = implicitVec ? dims.min()! : dims[0]
            guard dims.contains(where: { $0 > target }), target >= 1, target <= 3 else { continue }
            let sw = [".x", ".xy", ".xyz"][target - 1]
            let file = g(1)
            let base = file == "program_source" ? -1 : (lines.firstIndex(of: "#line 1 \"\(file)\"") ?? -2)
            guard base > -2, base + ln < lines.count, base + ln >= 0 else { continue }
            let idx = base + ln
            let line = lines[idx]
            var out = "", last = line.startIndex, did = false
            for im in irx.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                guard let r = Range(im.range(at: 1), in: line) else { continue }
                guard let d = types[String(line[r])], d > target else { continue }
                // Левая часть присваивания не трогается
                let after = line[r.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
                if (after.hasPrefix("=") && !after.hasPrefix("==")) || ["+=", "-=", "*=", "/="].contains(where: { after.hasPrefix($0) }) { continue }
                out += line[last..<r.upperBound] + sw
                last = r.upperBound; did = true
            }
            if did { out += line[last...]; lines[idx] = out; changed = true }
        }
        return changed ? lines.joined(separator: "\n") : nil
    }

    /// Колонка из «file:line:col: error: …».
    private static func col(_ el: String) -> Int? {
        let p = el.components(separatedBy: ":")
        return p.count > 3 ? Int(p[2]) : nil
    }

    /// Размерность векторного типа в кавычках: 'float3' / 'metal::float4' → 3 / 4, скаляр → 1.
    private static func vecDims(_ s: String) -> [Int] {
        guard let rx = try? NSRegularExpression(pattern: #"'(?:metal::)?(?:float|half)([234]?)'"#) else { return [] }
        return rx.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { r in
            Range(r.range(at: 1), in: s).map { s[$0].isEmpty ? 1 : Int(s[$0])! }
        }
    }

    /// Правка вызова функции, у которого аргумент длиннее параметра:
    /// «cannot initialize a parameter of type 'float3' … 'float4'» — аргумент в этой колонке;
    /// «no matching function for call to 'dot'» — аргументы, о которых говорят пояснения компилятора.
    static func fixArgument(lines: [String], file: String, line ln: Int?, column: Int?, msg: String, notes: [String]) -> [String]? {
        guard let ln, let column, column >= 1 else { return nil }
        let base = file == "program_source" ? -1 : (lines.firstIndex(of: "#line 1 \"\(file)\"") ?? -2)
        guard base > -2, base + ln >= 0, base + ln < lines.count else { return nil }
        let idx = base + ln
        let chars = Array(lines[idx])
        guard column - 1 < chars.count else { return nil }
        // Конец выражения, начинающегося в pos: до запятой или закрывающей скобки на нулевой глубине
        func exprEnd(_ pos: Int) -> Int {
            var d = 0, i = pos
            while i < chars.count {
                let c = chars[i]
                if c == "(" || c == "[" { d += 1 } else if c == ")" || c == "]" { if d == 0 { break }; d -= 1 } else if c == "," && d == 0 { break }
                i += 1
            }
            return i
        }
        func wrap(_ ranges: [(Int, Int, Int)]) -> [String] {   // (начало, конец, размерность)
            var out = chars
            for (a, b, n) in ranges.sorted(by: { $0.0 > $1.0 }) {
                let sw = [".x", ".xy", ".xyz"][n - 1]
                out.insert(contentsOf: Array(")" + sw), at: b)
                out.insert("(", at: a)
            }
            var l = lines; l[idx] = String(out); return l
        }
        if msg.hasPrefix("cannot initialize a parameter of type") {
            // «(vector of 3 'float' values)» — пояснение, не тип: убираем скобки
            let d = vecDims(msg.replacingOccurrences(of: #"\([^()]*\)"#, with: "", options: .regularExpression))
            guard d.count >= 2, d[0] < d[1], d[0] <= 3 else { return nil }
            let a = column - 1, b = exprEnd(a)
            guard b > a else { return nil }
            return wrap([(a, b, d[0])])
        }
        if msg.hasPrefix("no matching function for call to") {
            // Пояснения: «no known conversion from 'float4' to 'float3' for 1st argument»
            var fails: [(from: Int, to: Int, arg: Int)] = []
            let rx = try? NSRegularExpression(pattern: #"no known conversion from (.*?) to (.*?) for (\d+)\w* argument"#)
            for n in notes {
                guard let m = rx?.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)),
                      let fr = Range(m.range(at: 1), in: n), let tr = Range(m.range(at: 2), in: n), let ar = Range(m.range(at: 3), in: n),
                      let f = vecDims(String(n[fr])).first, let t = vecDims(String(n[tr])).first, let a = Int(n[ar]) else { continue }
                fails.append((f, t, a))
            }
            // Целевая длина — самый короткий из переданных векторов; укорачиваются аргументы длиннее неё
            guard let target = fails.map(\.from).filter({ $0 > 1 }).min(), target <= 3 else { return nil }
            let args = Set(fails.filter { $0.to == target && $0.from > target }.map(\.arg))
            guard !args.isEmpty else { return nil }
            // Скобка вызова после имени функции в колонке
            var i = column - 1
            while i < chars.count, chars[i] != "(" { i += 1 }
            guard i < chars.count else { return nil }
            var ranges: [(Int, Int, Int)] = []
            var a = i + 1, k = 1
            while a <= chars.count {
                let b = exprEnd(a)
                if args.contains(k) {
                    var s = a; while s < b, chars[s] == " " { s += 1 }
                    if b > s { ranges.append((s, b, target)) }
                }
                if b >= chars.count || chars[b] == ")" { break }
                a = b + 1; k += 1
            }
            return ranges.isEmpty ? nil : wrap(ranges)
        }
        return nil
    }

    private static func declaredDims(_ s: String) -> [String: Int] {
        var d: [String: Int] = [:]
        guard let rx = try? NSRegularExpression(pattern: #"\b(?:vec|float|half)([234])\s+([A-Za-z_]\w*)"#) else { return d }
        for m in rx.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s), let n = Int(s[a]) else { continue }
            d[String(s[b])] = n
        }
        return d
    }

    private static func arrBase(_ n: String) -> String { n.components(separatedBy: "[").first ?? n }
    private static func copyVar(_ to: String, _ from: String, _ n: String) -> String {
        let parts = n.components(separatedBy: "[")
        guard parts.count == 2, let k = Int(parts[1].dropLast()) else { return "    \(to).\(n) = \(from).\(n);\n" }
        // WEVary («o», «in») хранит элементы массива отдельными полями
        var s = ""
        for i in 0..<k {
            let dst = to == "o" ? "\(to).\(parts[0])_\(i)" : "\(to).\(parts[0])[\(i)]"
            let src = from == "in" ? "\(from).\(parts[0])_\(i)" : "\(from).\(parts[0])[\(i)]"
            s += "    \(dst) = \(src);\n"
        }
        return s
    }

    /// Служебные uniform WE: имя → тип (значения подставляет рендерер).
    static let systemUniforms: [(String, String)] = [
        ("g_Time", "float"), ("g_Frametime", "float"), ("g_Daytime", "float"),
        ("g_PointerPosition", "vec2"), ("g_PointerPositionLast", "vec2"), ("g_ParallaxPosition", "vec2"),
        ("g_TexelSize", "vec2"), ("g_TexelSizeHalf", "vec2"), ("g_Screen", "vec3"),
        ("g_Texture0Resolution", "vec4"), ("g_Texture1Resolution", "vec4"), ("g_Texture2Resolution", "vec4"),
        ("g_Texture3Resolution", "vec4"), ("g_Texture4Resolution", "vec4"), ("g_Texture5Resolution", "vec4"),
        ("g_Texture6Resolution", "vec4"), ("g_Texture7Resolution", "vec4"),
        ("g_ModelViewProjectionMatrix", "mat4"), ("g_EffectTextureProjectionMatrix", "mat4"),
        ("g_EffectTextureProjectionMatrixInverse", "mat4"), ("g_EffectModelViewProjectionMatrix", "mat4"),
        ("g_ModelMatrix", "mat4"), ("g_ViewProjectionMatrix", "mat4"),
        ("g_Color", "vec3"), ("g_Color4", "vec4"), ("g_Alpha", "float"), ("g_UserAlpha", "float"), ("g_Brightness", "float"),
        ("g_Texture0Rotation", "vec4"), ("g_Texture0Translation", "vec2"),
    ]

    /// Размытие WE (common_blur.h) — своя реализация; читает g_Texture0, поэтому метод структуры.
    static let memberHelpers: [(String, String)] = [
        ("blur3", "float3 blur3(float2 u, float2 d) { return blur3a(u, d).rgb; }"),
        ("blur7", "float3 blur7(float2 u, float2 d) { return blur7a(u, d).rgb; }"),
        ("blur13", "float3 blur13(float2 u, float2 d) { return blur13a(u, d).rgb; }"),
        ("blur3a", "float4 blur3a(float2 u, float2 d) { return we_blur(u, d, 1); }"),
        ("blur7a", "float4 blur7a(float2 u, float2 d) { return we_blur(u, d, 3); }"),
        ("blur13a", "float4 blur13a(float2 u, float2 d) { return we_blur(u, d, 6); }"),
        ("blurRadial3a", "float4 blurRadial3a(float2 u, float2 c, float a) { return we_blurRadial(u, c, a, 3); }"),
        ("blurRadial7a", "float4 blurRadial7a(float2 u, float2 c, float a) { return we_blurRadial(u, c, a, 7); }"),
        ("blurRadial13a", "float4 blurRadial13a(float2 u, float2 c, float a) { return we_blurRadial(u, c, a, 13); }"),
        ("we_blur", """
float4 we_blur(float2 u, float2 d, int r) {
    float4 acc = float4(0); float ws = 0.0; float sg = float(r) * 0.5 + 0.5;
    for (int i = -r; i <= r; i++) { float w = exp(-float(i * i) / (2.0 * sg * sg)); acc += texSample2D(g_Texture0, u + d * float(i)) * w; ws += w; }
    return acc / ws;
}
"""),
        ("we_blurRadial", """
float4 we_blurRadial(float2 u, float2 c, float a, int n) {
    float4 acc = float4(0);
    for (int i = 0; i < n; i++) { acc += texSample2D(g_Texture0, mix(u, c, a * float(i) / float(n))); }
    return acc / float(n);
}
"""),
    ]

    // MARK: Мелочи

    static func json(_ s: String) -> [String: Any]? {
        guard let d = s.trimmingCharacters(in: .whitespaces).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) as? [String: Any]
    }
    private static func match(_ s: String, _ re: String) -> [String]? {
        guard let rx = try? NSRegularExpression(pattern: re), let m = rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
    private static func matches(_ s: String, _ re: String) -> [String] {
        guard let rx = try? NSRegularExpression(pattern: re) else { return [] }
        return rx.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range(at: 1), in: s).map { String(s[$0]) } }
    }
}
