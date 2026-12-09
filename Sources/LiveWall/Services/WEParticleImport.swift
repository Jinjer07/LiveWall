import Foundation
import CoreGraphics

/// Переносит систему частиц WE (particles/*.json + материал + текстура) в WEPSpec.
/// Текстура берётся из пакета сцены; встроенные текстуры WE (particle/halo, particle/drop…) в пакете не лежат —
/// для них запоминается имя, и рендерер рисует похожую процедурно.
enum WEParticleImport {
    /// images — картинки, которые конвертер сохранит в папку сцены (имя → CGImage).
    static func spec(path: String, src: WESceneConverter.Source, images: inout [String: CGImage],
                     texCache: inout [String: (file: String?, builtin: String?, frames: [[Double]]?, ratio: Double)],
                     depth: Int = 0) -> WEPSpec? {
        guard depth < 4, let j = src.json(path) else { return nil }
        var s = WEPSpec()
        s.maxcount = max(1, min(20000, Int(num(j["maxcount"]) ?? 100)))
        s.starttime = num(j["starttime"]) ?? 0
        s.seq = num(j["sequencemultiplier"]) ?? 1
        if let a = j["animationmode"] as? String { s.anim = a.lowercased() }
        else if let a = num(j["animationmode"]) { s.anim = a == 1 ? "randomframe" : (a == 2 ? "once" : "sequence") }
        s.emitters = comps(j["emitter"])
        s.inits = comps(j["initializer"])
        s.ops = comps(j["operator"])
        s.renderer = comps(j["renderer"]).first ?? WEPComp(name: "sprite")
        for c in j["controlpoint"] as? [[String: Any]] ?? [] {
            let id = Int(num(c["id"]) ?? 0)
            guard id >= 0, id < 8 else { continue }
            while s.cp.count <= id { s.cp.append([0, 0, 0]) }
            s.cp[id] = vec(c["offset"]).isEmpty ? [0, 0, 0] : vec(c["offset"])
            if (Int(num(c["flags"]) ?? 0) & 1) != 0 { s.mouseCP.append(id) }
        }
        // Материал: смешивание, преломление, яркость, текстура
        if let mp = j["material"] as? String, let m = src.json(mp),
           let pass = (m["passes"] as? [[String: Any]])?.first {
            s.additive = (pass["blending"] as? String ?? "").lowercased().contains("add")
            if let combos = pass["combos"] as? [String: Any], (num(combos["REFRACT"]) ?? 0) > 0 { s.refract = true }
            if let csv = pass["constantshadervalues"] as? [String: Any] {
                for (k, v) in csv where WECatalog.norm(k).contains("overbright") { s.overbright = num(v) ?? 1 }
                for (k, v) in csv where WECatalog.norm(k).contains("refractamount") { s.refractAmount = num(v) ?? 0.05 }
            }
            // Преломление: вторая текстура — карта нормалей. Встроенные карты WE заменяются процедурными.
            if s.refract {
                let nt = ((pass["textures"] as? [Any]) ?? []).dropFirst().first as? String ?? ""
                let low = nt.lowercased()
                if nt.isEmpty || low.contains("ring") { s.normal = "builtin:ring" }
                else if low.contains("pinch") || low.contains("rotate") || low.contains("swirl") { s.normal = "builtin:pinch" }
                else if let d = src.data("materials/\(nt).tex"), let img = try? WETexture.decode(d, mask: false) {
                    let fn = String(format: "particle-n%02d.png", images.count + 1)
                    images[fn] = img; s.normal = fn
                } else { s.normal = "builtin:dome" }
            }
            if let tex = (pass["textures"] as? [Any])?.first as? String, !tex.isEmpty {
                if let c = texCache[tex] {
                    s.texture = c.file; s.builtin = c.builtin; s.frames = c.frames; s.ratio = c.ratio
                } else {
                    let r = texture(tex, src: src, images: &images)
                    texCache[tex] = r
                    s.texture = r.file; s.builtin = r.builtin; s.frames = r.frames; s.ratio = r.ratio
                }
            } else { s.builtin = "halo" }
        } else { s.builtin = "halo" }
        // Дочерние системы
        for c in j["children"] as? [[String: Any]] ?? [] {
            guard let name = c["name"] as? String,
                  let sub = spec(path: name, src: src, images: &images, texCache: &texCache, depth: depth + 1) else { continue }
            var ch = WEPChild(type: (c["type"] as? String ?? "static").lowercased(), sys: sub)
            if !vec(c["origin"]).isEmpty { ch.origin = vec(c["origin"]) }
            if !vec(c["scale"]).isEmpty { ch.scale = vec(c["scale"]) }
            ch.probability = num(c["probability"]) ?? 1
            if let mc = num(c["maxcount"]) { ch.maxcount = Int(mc) }
            s.children.append(ch)
        }
        return s
    }

    /// Встроенная текстура WE → вид процедурной замены.
    static func builtinKind(_ tex: String) -> String {
        let n = tex.lowercased()
        let table: [(String, String)] = [
            ("normal", "none"), ("lightning", "lightning"), ("light_shaft", "shafts"), ("beam", "beam"),
            ("rain", "rain"), ("drop", "drop"), ("fog", "smoke"), ("smoke", "smoke"), ("cloud", "smoke"), ("vapor", "smoke"),
            ("debris", "debris"), ("ash", "debris"), ("leaves", "leaf"), ("leaf", "leaf"), ("petal", "petal"), ("flower", "petal"),
            ("sakura", "petal"), ("bubble", "bubble"), ("star", "star"), ("fire", "flame"), ("flame", "flame"),
            ("snow", "halo"), ("chromatic", "halo"), ("spark", "halo"), ("halo", "halo"), ("white", "square"),
        ]
        for (k, v) in table where n.contains(k) { return v }
        return "halo"
    }

    private static func texture(_ tex: String, src: WESceneConverter.Source, images: inout [String: CGImage])
        -> (file: String?, builtin: String?, frames: [[Double]]?, ratio: Double) {
        guard let d = src.data("materials/\(tex).tex"), let info = try? WETexture.parse(d), !info.images.isEmpty else {
            return (nil, builtinKind(tex), nil, 1)
        }
        var img = info.images[0]
        if info.format == 9, let w = whiteAlpha(img) { img = w }      // R8: яркость — это прозрачность
        let file = String(format: "particle-%02d.png", images.keys.filter { $0.hasPrefix("particle-") }.count + 1)
        images[file] = img
        let W = Double(img.width), H = Double(img.height)
        if info.frames.count > 1 {
            let fr = info.frames.filter { $0.image == 0 }.map { [Double($0.rect.minX) / W, Double($0.rect.minY) / H,
                                                                   Double($0.rect.width) / W, Double($0.rect.height) / H] }
            if let f = fr.first, fr.count > 1 { return (file, nil, fr, (f[3] * H) / max(1, f[2] * W)) }
        }
        return (file, nil, nil, H / max(1, W))
    }

    /// Одноканальная текстура: белый цвет, яркость → прозрачность (как genericparticle в WE).
    private static func whiteAlpha(_ img: CGImage) -> CGImage? {
        let w = img.width, h = img.height
        guard let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        g.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let gray = g.makeImage(),
              let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.clip(to: CGRect(x: 0, y: 0, width: w, height: h), mask: gray)
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }

    // MARK: Разбор JSON

    static func comps(_ v: Any?) -> [WEPComp] {
        (v as? [[String: Any]] ?? []).compactMap { c in
            guard let name = c["name"] as? String else { return nil }
            var out = WEPComp(name: name.lowercased())
            for (k, x) in c where k != "name" && k != "id" {
                let a = vec(x)
                if !a.isEmpty { out.v[k.lowercased()] = a }
            }
            return out
        }
    }

    static func num(_ v: Any?) -> Double? {
        if let d = v as? [String: Any] { return num(d["value"]) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func vec(_ v: Any?) -> [Double] {
        if let d = v as? [String: Any] { return vec(d["value"]) }
        if let n = v as? NSNumber { return [n.doubleValue] }
        if let s = v as? String { return s.split(separator: " ").compactMap { Double($0) } }
        if let a = v as? [Any] { return a.compactMap { ($0 as? NSNumber)?.doubleValue } }
        return []
    }
}
