import Foundation
import CoreGraphics
import simd

/// 3D-модель Wallpaper Engine → SceneModel: путь к .mdl (прямо или через json модели),
/// материалы частей (первый проход: текстура, смешивание, LIGHTING, шероховатость, металл).
enum WEModel3DImport {
    struct Out { var model: SceneModel; var data: Data; var notes: [String] }

    static func convert(path: String, src: WESceneConverter.Source, index: Int, images: inout [String: CGImage]) -> Out? {
        var mdlPath = path
        if !path.lowercased().hasSuffix(".mdl") {
            let j = src.json(path) ?? [:]
            let cand = ["model", "mdl", "mesh"].compactMap { j[$0] as? String }.first { $0.lowercased().hasSuffix(".mdl") }
            mdlPath = cand ?? (path as NSString).deletingPathExtension + ".mdl"
        }
        guard let data = src.data(mdlPath), let parts = WEMesh3D.parse(data)?.parts else { return nil }
        var m = SceneModel(mdl: String(format: "model-%02d.mdl", index))
        var notes: [String] = []
        var anyLit = false
        var tints: [[Double]] = []
        var cull: [Bool] = []
        for (k, p) in parts.enumerated() {
            let mp = p.material.hasPrefix("materials/") ? p.material : "materials/" + p.material
            let mat = src.json(mp.hasSuffix(".json") ? mp : mp + ".json")
            let pass = (mat?["passes"] as? [[String: Any]])?.first ?? [:]
            var file: String? = nil
            if let tn = (pass["textures"] as? [Any])?.first as? String, let td = src.data("materials/\(tn).tex"),
               let img = try? WETexture.decode(td) {
                let f = String(format: "model-%02d-%d.png", index, k)
                images[f] = img; file = f
            } else if let tn = (pass["textures"] as? [Any])?.first as? String, tn.hasPrefix("_rt_imageLayerComposite_") {
                file = tn          // картинка другого слоя — рендерер подставит её текстуру
            } else if let tn = (pass["textures"] as? [Any])?.first as? String, !tn.contains("white") {
                notes.append(tr("текстура «%@» 3D-модели недоступна", tn))
            }
            m.textures.append(file)
            let blend = (pass["blending"] as? String ?? "").lowercased()
            cull.append((pass["cullmode"] as? String ?? "normal").lowercased() == "normal")
            m.translucent.append(blend == "translucent" || blend == "additive" || blend == "normal")
            let combos = pass["combos"] as? [String: Any] ?? [:]
            if ((combos["LIGHTING"] as? NSNumber)?.intValue ?? 1) != 0 { anyLit = true }
            let cv = pass["constantshadervalues"] as? [String: Any] ?? [:]
            let col = WEValue.numbers(cv["color"] ?? cv["Color"])
            tints.append(col.count >= 3 ? Array(col.prefix(3)) : [1, 1, 1])
            if k == 0 {
                if let r = (cv["roughness"] as? NSNumber)?.doubleValue { m.roughness = r }
                if let r = (cv["metallic"] as? NSNumber)?.doubleValue { m.metallic = r }
            }
        }
        m.lit = anyLit
        if tints.contains(where: { $0 != [1, 1, 1] }) { m.tints = tints }
        if cull.contains(true) { m.cull = cull }
        return Out(model: m, data: data, notes: notes)
    }

    /// Куда светит источник с поворотом angles (радианы, XYZ): исходно вниз по −z (к сцене).
    static func direction(_ a: [Double]) -> [Double] {
        guard a.count >= 3 else { return [0, 0, -1] }
        let q = simd_quatd(angle: a[2], axis: SIMD3(0, 0, 1)) * simd_quatd(angle: a[1], axis: SIMD3(0, 1, 0)) * simd_quatd(angle: a[0], axis: SIMD3(1, 0, 0))
        let d = q.act(SIMD3<Double>(0, 0, -1))
        return [d.x, d.y, d.z]
    }
}
