import Foundation
import CoreGraphics

/// Эффекты авторов Wallpaper Engine (effects/workshop/<id>/<имя>/effect.json): шейдеры копируются как есть,
/// параметры материала и сцены, комбо и текстуры собираются в SceneShader.
enum WEShaderImport {
    struct Out { var shaders: [SceneShader] = []; var handled: Set<Int> = []; var notes: [String] = [] }

    static func convert(_ effects: [[String: Any]], src: WESceneConverter.Source,
                        files: inout [String: Data], images: inout [String: CGImage]) -> Out {
        var out = Out()
        for (i, e) in effects.enumerated() {
            let file = e["file"] as? String ?? ""
            guard WECompat.effectName(file.lowercased()) == "workshop" else { continue }
            if let v = WEValue.numbers(e["visible"]).first, v == 0 { out.handled.insert(i); continue }
            let label = effectLabel(file)
            guard let ej = src.json(file), let epasses = ej["passes"] as? [[String: Any]], !epasses.isEmpty else {
                out.notes.append(tr("эффект автора «%@»: нет файлов эффекта", label)); continue
            }
            var sh = SceneShader(name: label)
            let fbos = (ej["fbos"] as? [[String: Any]] ?? []).compactMap { f -> SceneShaderFBO? in
                guard let n = f["name"] as? String else { return nil }
                return SceneShaderFBO(name: n, scale: max(1, WEValue.numbers(f["scale"]).first ?? 1))
            }
            if !fbos.isEmpty { sh.fbos = fbos }
            let scenePasses = e["passes"] as? [[String: Any]] ?? []
            var ok = true
            for (pi, ep) in epasses.enumerated() {
                guard let mp = ep["material"] as? String, let mj = src.json(mp),
                      let mpass = (mj["passes"] as? [[String: Any]])?.first, let shader = mpass["shader"] as? String,
                      let vs = src.data("shaders/\(shader).vert"), let fs = src.data("shaders/\(shader).frag") else { ok = false; break }
                let base = "shader-" + shader.replacingOccurrences(of: "/", with: "_")
                files[base + ".vert"] = vs; files[base + ".frag"] = fs
                var p = SceneShaderPass(vert: base + ".vert", frag: base + ".frag")
                let over = pi < scenePasses.count ? scenePasses[pi] : [:]
                var props: [String: String] = [:]
                for layer in [mpass, over] {
                    for (k, v) in (layer["combos"] as? [String: Any]) ?? [:] {
                        if let n = WEValue.numbers(v).first { p.combos[k.uppercased()] = Int(n) }
                    }
                    for (k, v) in (layer["constantshadervalues"] as? [String: Any]) ?? [:] {
                        let key = k.lowercased()
                        let n = WEValue.numbers(v)
                        if !n.isEmpty { p.values[key] = n }
                        if let d = v as? [String: Any] {
                            if let u = d["user"] as? String { props[key] = u }
                            else if let u = (d["user"] as? [String: Any])?["name"] as? String { props[key] = u }
                        }
                    }
                    for (slot, t) in ((layer["textures"] as? [Any]) ?? []).enumerated() {
                        guard let t = t as? String, !t.isEmpty else { continue }
                        while p.textures.count <= slot { p.textures.append(nil) }
                        p.textures[slot] = texture(t, src: src, images: &images)
                    }
                }
                if !props.isEmpty { p.props = props }
                for b in ep["bind"] as? [[String: Any]] ?? [] {
                    guard let n = b["name"] as? String, let idx = WEValue.numbers(b["index"]).first.map({ Int($0) }), idx >= 0, idx < 16 else { continue }
                    while p.textures.count <= idx { p.textures.append(nil) }
                    p.textures[idx] = n == "previous" ? (idx == 0 ? nil : "_prev") : "_fbo:" + n
                }
                if let t = ep["target"] as? String, !t.isEmpty { p.target = t }
                sh.passes.append(p)
            }
            guard ok, !sh.passes.isEmpty else {
                out.notes.append(tr("эффект автора «%@»: нет файлов шейдера", label)); continue
            }
            out.shaders.append(sh)
            out.handled.insert(i)
        }
        return out
    }

    static func effectLabel(_ file: String) -> String {
        let parts = file.split(separator: "/")
        return parts.count >= 4 ? String(parts[3]).replacingOccurrences(of: "_", with: " ") : "workshop"
    }

    /// Текстура из пакета → png в папке сцены; встроенные (util/…) и буферы (_rt_…) — как есть.
    private static func texture(_ t: String, src: WESceneConverter.Source, images: inout [String: CGImage]) -> String? {
        if t.hasPrefix("util/") || t.hasPrefix("_rt_") { return t }
        let name = "shadertex-" + t.replacingOccurrences(of: "/", with: "_") + ".png"
        if images[name] != nil { return name }
        guard let d = src.data("materials/\(t).tex") ?? src.data("materials/masks/\(t).tex"),
              let img = try? WETexture.decode(d, mask: t.lowercased().contains("mask")) else { return nil }
        images[name] = img
        return name
    }
}
