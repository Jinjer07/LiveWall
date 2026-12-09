import Foundation
import CoreGraphics
import simd

// MARK: - Puppet-модели Wallpaper Engine
//
// Персонаж с «кукольной» анимацией хранится в WE как атлас частей (руки, головы, глаза вразброс)
// и сетка models/*_puppet.mdl, которая раскладывает эти части по местам. Если показать атлас как есть,
// получаются отдельные головы и руки по всему экрану. Здесь сетка рисуется в позе покоя в обычную
// картинку размером со слой — дальше это обычный слой, на который ложатся эффекты WE.

enum WEPuppet {
    struct Bone { var parent: Int; var bind: simd_float4x4 }
    /// Кадр кости: позиция, поворот (радианы, XYZ), масштаб — относительно родителя.
    struct Anim { var id: Int; var fps: Float; var frames: [[[Float]]] }   // [кость][кадр][9]
    struct Mesh {
        var pos: [SIMD2<Float>]; var uv: [SIMD2<Float>]
        var joints: [SIMD4<UInt32>] = []; var weights: [SIMD4<Float>] = []
        var tris: [UInt32]
        var bones: [Bone] = []; var anims: [Anim] = []
    }

    /// MDLV00xx: путь материала, вершины (позиция, 4 индекса костей, 4 веса, UV), индексы u16,
    /// затем MDLS (кости: имя, флаги, родитель, матрица 4×4, JSON) и MDLA (анимации по кадрам).
    static func parse(_ d: Data) -> Mesh? {
        // Общий разбор .mdl по флагам вершин (нормали, касательные, кости, uv — в любом сочетании, v13…v23).
        // Новые персонажи хранят в вершине нормаль и касательную (80 байт), старый разбор ниже их не понимал.
        if let m3 = WEMesh3D.parse(d), let p = m3.parts.first, !p.idx.isEmpty, p.idx.count % 3 == 0 {
            var m = Mesh(pos: p.pos.map { SIMD2($0.x, $0.y) }, uv: p.uv, tris: p.idx)
            if !p.weights.isEmpty && p.joints.count == p.pos.count && p.weights.count == p.pos.count {
                m.joints = p.joints; m.weights = p.weights
                m.bones = m3.bones; m.anims = m3.anims
            }
            return m
        }
        return parseLegacy(d)
    }

    /// Прежний разбор: вершины 52 байта (с костями) или 20 байт (MDLV0013), поиск начала вершин перебором.
    static func parseLegacy(_ d: Data) -> Mesh? {
        let b = [UInt8](d)
        guard b.count > 64, String(bytes: b[0..<4], encoding: .ascii) == "MDLV" else { return nil }
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= b.count else { return nil }
            return Int(UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24)
        }
        func f32(_ o: Int) -> Float { Float(bitPattern: UInt32(u32(o) ?? 0)) }
        func cstr(_ o: Int) -> (String, Int)? {
            guard o < b.count, let nul = b[o...].firstIndex(of: 0) else { return nil }
            return (String(decoding: b[o..<nul], as: UTF8.self), nul + 1)
        }
        var p = 9 + 12
        guard let (_, afterMat) = cstr(p) else { return nil }
        p = afterMat
        // Формат вершин из заголовка: 0x01800009 — с костями (позиция, 4 индекса, 4 веса, UV = 52 байта),
        // 0x9 (старые MDLV0013) — просто сетка (позиция, UV = 20 байт)
        let skinned = (u32(9) ?? 0) & 0x0180_0000 != 0
        let stride = skinned ? 52 : 20
        var vbytes = 0, found = false
        for skip in Swift.stride(from: 0, through: 8, by: 4) {
            if skinned {
                if let fmt = u32(p + skip), fmt & 0xFFFF_0000 == 0x0180_0000, let vb = u32(p + skip + 4), vb > 0, vb % stride == 0, p + skip + 8 + vb < b.count {
                    p = p + skip + 8; vbytes = vb; found = true; break
                }
            } else if let vb = u32(p + skip), vb > 0, vb % stride == 0, p + skip + 4 + vb + 4 <= b.count,
                      let ib = u32(p + skip + 4 + vb), ib > 0, ib % 6 == 0, p + skip + 8 + vb + ib <= b.count {
                p = p + skip + 4; vbytes = vb; found = true; break
            }
        }
        guard found else { return nil }
        let n = vbytes / stride
        var m = Mesh(pos: [], uv: [], tris: [])
        m.pos.reserveCapacity(n); m.uv.reserveCapacity(n); m.joints.reserveCapacity(n); m.weights.reserveCapacity(n)
        for i in 0..<n {
            let o = p + i * stride
            m.pos.append(SIMD2(f32(o), f32(o + 4)))
            if skinned {
                m.joints.append(SIMD4(UInt32(u32(o + 12) ?? 0), UInt32(u32(o + 16) ?? 0), UInt32(u32(o + 20) ?? 0), UInt32(u32(o + 24) ?? 0)))
                m.weights.append(SIMD4(f32(o + 28), f32(o + 32), f32(o + 36), f32(o + 40)))
                m.uv.append(SIMD2(f32(o + 44), f32(o + 48)))
            } else {
                m.uv.append(SIMD2(f32(o + 12), f32(o + 16)))
            }
        }
        p += vbytes
        guard let ib = u32(p), ib > 0, p + 4 + ib <= b.count else { return nil }
        p += 4
        m.tris.reserveCapacity(ib / 2)
        for i in 0..<(ib / 2) {
            let v = UInt32(b[p + i * 2]) | UInt32(b[p + i * 2 + 1]) << 8
            guard Int(v) < n else { return nil }
            m.tris.append(v)
        }
        m.tris.removeLast(m.tris.count % 3)
        p += ib

        let sk = skeleton(b, from: p)
        m.bones = sk.bones; m.anims = sk.anims
        return m
    }

    /// Скелет и анимации после сеток: MDLS (кости: имя, флаги, родитель, матрица 4×4, JSON) и MDLA (кадры костей).
    /// Общий для персонажей и 3D-моделей.
    static func skeleton(_ b: [UInt8], from p: Int) -> (bones: [Bone], anims: [Anim]) {
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= b.count else { return nil }
            return Int(UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24)
        }
        func f32(_ o: Int) -> Float { Float(bitPattern: UInt32(u32(o) ?? 0)) }
        func cstr(_ o: Int) -> (String, Int)? {
            guard o >= 0, o < b.count, let nul = b[o...].firstIndex(of: 0) else { return nil }
            return (String(decoding: b[o..<nul], as: UTF8.self), nul + 1)
        }
        var bones: [Bone] = [], anims: [Anim] = []
        // Скелет
        guard let sIdx = find("MDLS", in: b, from: p), let count = u32(sIdx + 13), count > 0, count < 4096 else { return (bones, anims) }
        var q = sIdx + 17
        for _ in 0..<count {
            guard let (_, a) = cstr(q), let par = u32(a + 4), let ms = u32(a + 8), ms == 64, a + 12 + 64 <= b.count else { return (bones, anims) }
            var f = [Float](repeating: 0, count: 16)
            for k in 0..<16 { f[k] = f32(a + 12 + k * 4) }
            let mat = simd_float4x4(columns: (SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                              SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15])))
            let parent = par == 0xFFFF_FFFF ? -1 : par
            guard let (_, next) = cstr(a + 12 + 64) else { return (bones, anims) }
            bones.append(Bone(parent: parent < bones.count ? parent : -1, bind: mat))
            q = next
        }
        // Анимации
        guard let aIdx = find("MDLA", in: b, from: q), let animCount = u32(aIdx + 13), animCount > 0, animCount < 256 else { return (bones, anims) }
        var r = aIdx + 17
        for _ in 0..<animCount {
            guard let id = u32(r), let (_, a1) = cstr(r + 8), let (_, a2) = cstr(a1), a2 + 16 <= b.count,
                  let nb = u32(a2 + 12), nb == bones.count else { break }
            let fps = f32(a2)
            var o = a2 + 16
            var frames: [[[Float]]] = []
            for _ in 0..<nb {
                guard let bytes = u32(o + 4), bytes % 36 == 0, o + 8 + bytes <= b.count else { return (bones, anims) }
                let k = bytes / 36
                var fr: [[Float]] = []
                fr.reserveCapacity(k)
                for j in 0..<k { fr.append((0..<9).map { f32(o + 8 + j * 36 + $0 * 4) }) }
                frames.append(fr)
                o += 8 + bytes
            }
            if fps > 0, frames.allSatisfy({ !$0.isEmpty }) { anims.append(Anim(id: id, fps: fps, frames: frames)) }
            r = o
            // Между анимациями бывают служебные байты: ищем начало следующей по разумному id не дальше 64 байт
            while r < b.count && b[r] == 0 && r < o + 64 { r += 1 }
            if r >= b.count || r >= o + 64 { break }
        }
        return (bones, anims)
    }

    private static func find(_ tag: String, in b: [UInt8], from: Int) -> Int? {
        let t = Array(tag.utf8)
        guard from >= 0, b.count >= t.count else { return nil }
        var i = from
        while i + t.count <= b.count {
            if b[i] == t[0] && b[i + 1] == t[1] && b[i + 2] == t[2] && b[i + 3] == t[3] { return i }
            i += 1
        }
        return nil
    }

    private static func local(_ f: [Float]) -> simd_float4x4 {
        let (cx, sx) = (cos(f[3]), sin(f[3])), (cy, sy) = (cos(f[4]), sin(f[4])), (cz, sz) = (cos(f[5]), sin(f[5]))
        let rx = simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, cx, -sx, 0), SIMD4(0, sx, cx, 0), SIMD4(0, 0, 0, 1)])
        let ry = simd_float4x4(rows: [SIMD4(cy, 0, sy, 0), SIMD4(0, 1, 0, 0), SIMD4(-sy, 0, cy, 0), SIMD4(0, 0, 0, 1)])
        let rz = simd_float4x4(rows: [SIMD4(cz, -sz, 0, 0), SIMD4(sz, cz, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)])
        var t = matrix_identity_float4x4; t.columns.3 = SIMD4(f[0], f[1], f[2], 1)
        let s = simd_float4x4(diagonal: SIMD4(f[6], f[7], f[8], 1))
        return t * rz * ry * rx * s
    }

    /// Матрицы скиннинга для момента t (секунды) — нужна, чтобы части из атласа встали на места.
    static func skin(_ m: Mesh, anim: Int?, time: Double) -> [simd_float4x4] {
        skin(bones: m.bones, anims: m.anims, anim: anim, time: time)
    }

    static func skin(bones: [Bone], anims: [Anim], anim: Int?, time: Double) -> [simd_float4x4] {
        let m = (bones: bones, anims: anims)
        let nb = m.bones.count
        guard nb > 0 else { return [] }
        var bindW = [simd_float4x4](repeating: matrix_identity_float4x4, count: nb)
        for i in 0..<nb { bindW[i] = m.bones[i].parent >= 0 ? bindW[m.bones[i].parent] * m.bones[i].bind : m.bones[i].bind }
        let a = anim.flatMap { id in m.anims.first { $0.id == id } } ?? m.anims.first
        var animW = bindW
        if let a {
            let count = a.frames.map(\.count).min() ?? 1
            let loopLen = max(1, count - 1)
            let ft = time * Double(a.fps)
            let f0 = Int(floor(ft)) % loopLen, k = Float(ft - floor(ft))
            let f1 = min(count - 1, f0 + 1)
            for i in 0..<nb {
                let x = a.frames[i][f0], y = a.frames[i][f1]
                let l = local((0..<9).map { x[$0] + (y[$0] - x[$0]) * k })
                animW[i] = m.bones[i].parent >= 0 ? animW[m.bones[i].parent] * l : l
            }
        }
        return (0..<nb).map { animW[$0] * bindW[$0].inverse }
    }

    /// Позиции вершин после скиннинга в пикселях картинки w×h (центр модели — центр картинки, Y вниз).
    static func posed(_ m: Mesh, skin: [simd_float4x4], width: Float, height: Float, into out: inout [SIMD2<Float>]) {
        if out.count != m.pos.count { out = [SIMD2<Float>](repeating: .zero, count: m.pos.count) }
        let nb = skin.count
        for i in 0..<m.pos.count {
            let v = SIMD4<Float>(m.pos[i].x, m.pos[i].y, 0, 1)
            var r = SIMD4<Float>(repeating: 0)
            if nb > 0 && i < m.joints.count {
                let j = m.joints[i], w = m.weights[i]
                var tw: Float = 0
                for c in 0..<4 where w[c] > 0 && Int(j[c]) < nb { r += (skin[Int(j[c])] * v) * w[c]; tw += w[c] }
                r = tw > 0 ? r / tw : v
            } else { r = v }
            out[i] = SIMD2(r.x + width / 2, height / 2 - r.y)
        }
    }

    /// Рисует сетку (кадр t=0) в обычную картинку w×h — запасной вариант для редактора и WebKit.
    static func bake(_ mesh: Mesh, anim: Int?, atlas: CGImage, width: Int, height: Int) -> CGImage? {
        let aw = atlas.width, ah = atlas.height
        guard width > 0, height > 0, width * height <= 64_000_000, aw > 0, ah > 0,
              let actx = CGContext(data: nil, width: aw, height: ah, bitsPerComponent: 8, bytesPerRow: aw * 4,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let abase = actx.data else { return nil }
        actx.draw(atlas, in: CGRect(x: 0, y: 0, width: aw, height: ah))
        let A = abase.bindMemory(to: UInt8.self, capacity: aw * ah * 4)
        var out = [Float](repeating: 0, count: width * height * 4)   // premultiplied RGBA
        let W = Float(width), H = Float(height)

        @inline(__always) func sample(_ u: Float, _ v: Float) -> SIMD4<Float> {
            let x = u * Float(aw) - 0.5, y = v * Float(ah) - 0.5
            let x0 = Int(floor(x)), y0 = Int(floor(y))
            let fx = x - Float(x0), fy = y - Float(y0)
            var r = SIMD4<Float>(repeating: 0)
            for (dx, dy, w) in [(0, 0, (1 - fx) * (1 - fy)), (1, 0, fx * (1 - fy)), (0, 1, (1 - fx) * fy), (1, 1, fx * fy)] {
                let xx = x0 + dx, yy = y0 + dy
                guard xx >= 0, yy >= 0, xx < aw, yy < ah, w > 0 else { continue }
                let o = (yy * aw + xx) * 4
                r += SIMD4(Float(A[o]), Float(A[o + 1]), Float(A[o + 2]), Float(A[o + 3])) * w
            }
            return r / 255
        }

        var P: [SIMD2<Float>] = []
        posed(mesh, skin: skin(mesh, anim: anim, time: 0), width: W, height: H, into: &P)
        var t = 0
        while t + 2 < mesh.tris.count {
            let i0 = Int(mesh.tris[t]), i1 = Int(mesh.tris[t + 1]), i2 = Int(mesh.tris[t + 2])
            t += 3
            let a = P[i0], b = P[i1], c = P[i2]
            let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            guard abs(area) > 1e-6 else { continue }
            let minX = max(0, Int(floor(min(a.x, b.x, c.x)))), maxX = min(width - 1, Int(ceil(max(a.x, b.x, c.x))))
            let minY = max(0, Int(floor(min(a.y, b.y, c.y)))), maxY = min(height - 1, Int(ceil(max(a.y, b.y, c.y))))
            guard minX <= maxX, minY <= maxY else { continue }
            let ua = mesh.uv[i0], ub = mesh.uv[i1], uc = mesh.uv[i2]
            for py in minY...maxY {
                let fy = Float(py) + 0.5
                for px in minX...maxX {
                    let fx = Float(px) + 0.5
                    var w0 = ((b.x - fx) * (c.y - fy) - (b.y - fy) * (c.x - fx)) / area
                    var w1 = ((c.x - fx) * (a.y - fy) - (c.y - fy) * (a.x - fx)) / area
                    var w2 = 1 - w0 - w1
                    let e: Float = -0.0005
                    guard w0 >= e, w1 >= e, w2 >= e else { continue }
                    w0 = max(0, w0); w1 = max(0, w1); w2 = max(0, w2)
                    let uv = ua * w0 + ub * w1 + uc * w2
                    let s = sample(uv.x, uv.y)
                    guard s.w > 0.001 else { continue }
                    let o = (py * width + px) * 4
                    let k = 1 - s.w
                    out[o] = s.x + out[o] * k; out[o + 1] = s.y + out[o + 1] * k
                    out[o + 2] = s.z + out[o + 2] * k; out[o + 3] = s.w + out[o + 3] * k
                }
            }
        }
        var bytes = [UInt8](repeating: 0, count: out.count)
        for i in 0..<out.count { bytes[i] = UInt8(max(0, min(255, (out[i] * 255).rounded()))) }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Эффекты Wallpaper Engine с масками

/// Эффекты WE работают только внутри своей маски (кончики веток, пряди волос, облака). Раньше любой
/// «shake/waves/sway» превращался в волну на весь слой, и картинка целиком «плыла». Теперь эффект
/// переносится со своими параметрами и маской, а рисует его MetalSceneRenderer.
/// Параметры одного эффекта WE. Значения собираются из всех проходов (у godrays шум задан в первом,
/// цвет — во втором), имена приводятся к каноническим (старые сцены пишут подписи из редактора:
/// «ui_editor_properties_ray_threshold» вместо «raythreshold»), а всё, чего нет в сцене, берётся
/// из каталога значений по умолчанию (WECatalog) — так же, как это делает сам WE.
struct WEFxParams {
    let name: String
    let cat: WECatalog.Effect?
    private(set) var values: [String: Any] = [:]
    private(set) var combos: [String: Int] = [:]
    private(set) var textures: [Int: String] = [:]      // проход * 16 + слот → путь, только заданные явно

    init(_ e: [String: Any], name: String) {
        self.name = name
        cat = WECatalog.effects[name]
        for (pi, pass) in ((e["passes"] as? [[String: Any]]) ?? []).enumerated() {
            for (k, v) in (pass["constantshadervalues"] as? [String: Any]) ?? [:] {
                let key = canon(k)
                if values[key] == nil { values[key] = v }
            }
            for (k, v) in (pass["combos"] as? [String: Any]) ?? [:] {
                if let n = (WEValue.resolve(v) as? NSNumber)?.intValue { combos[k.uppercased()] = n }
            }
            for (slot, t) in ((pass["textures"] as? [Any]) ?? []).enumerated() {
                if let t = t as? String, !t.isEmpty { textures[pi * 16 + slot] = t }
            }
        }
    }

    private func canon(_ k: String) -> String {
        let n = WECatalog.norm(k)
        return cat?.aliases[n] ?? n
    }

    func vec(_ k: String) -> [Double] {
        let key = canon(k)
        let v = WEValue.numbers(values[key])
        return v.isEmpty ? (cat?.params[key] ?? []) : v
    }
    func n(_ k: String, _ d: Double = 0) -> Double { vec(k).first ?? d }
    func v2(_ k: String, _ d: (Double, Double)) -> (Double, Double) { let a = vec(k); return a.count >= 2 ? (a[0], a[1]) : d }
    func v3(_ k: String, _ d: [Double] = [1, 1, 1]) -> [Double] { let a = vec(k); return a.count >= 3 ? Array(a.prefix(3)) : d }
    func combo(_ k: String) -> Int { combos[k] ?? cat?.combos[k] ?? 0 }
    var blendMode: Double { Double(combo("BLENDMODE")) }

    /// Текстура из пакета сцены в слоте (встроенные util/… и буферы _rt_… в пакете не лежат).
    func tex(_ slot: Int, pass: Int = 0) -> String? {
        guard let t = textures[pass * 16 + slot], !t.hasPrefix("util/"), !t.hasPrefix("_rt_") else { return nil }
        return t
    }
    /// Маска прозрачности: первая заданная текстура в слоте, который в каталоге помечен как маска.
    var opacityMask: String? {
        for (slot, mode) in (cat?.masks ?? [:]).sorted(by: { $0.key < $1.key }) where mode == "opacitymask" {
            if let t = tex(slot % 16, pass: slot / 16) { return t }
        }
        return nil
    }
    /// Эффект читает изображение другого слоя (буфер _rt_…) — такое повторить нельзя.
    var readsOtherLayer: Bool { textures.contains { $0.key % 16 > 0 && $0.value.hasPrefix("_rt_") } }
}

/// Значения WE: «как есть», строкой «1 0.5 0» или {"value": …, "user": "имя свойства"}.
enum WEValue {
    static func resolve(_ v: Any?) -> Any? {
        if let d = v as? [String: Any], let x = d["value"] { return x }
        return v
    }
    static func numbers(_ v: Any?) -> [Double] {
        let x = resolve(v)
        if let b = x as? Bool { return [b ? 1 : 0] }
        if let n = x as? NSNumber { return [n.doubleValue] }
        if let s = x as? String {
            return s.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        }
        if let a = x as? [Any] { return a.compactMap { ($0 as? NSNumber)?.doubleValue } }
        return []
    }
}

enum WEEffects {
    /// Типы — номера в шейдере MetalSceneRenderer (fxF). Набор параметров каждого — см. convert.
    static let types: [String: Int] = [
        "waterwaves": 1, "shake": 2, "foliagesway": 3, "waterflow": 4, "waterripple": 5, "spin": 6, "swing": 7,
        "opacity": 8, "tint": 9, "scroll": 10, "transform": 11, "twirl": 12, "skew": 13, "fisheye": 14, "iris": 15,
        "cloudmotion": 16, "chromaticaberration": 17, "pulse": 18, "filmgrain": 19, "shine": 20, "godrays": 21,
        "blur": 22, "blurprecise": 22, "blurradial": 22, "colorkey": 23, "nitro": 24, "clouds": 25, "shimmer": 26,
        "blend": 27, "perspective": 28, "edgedetection": 29, "vhs": 30, "glitter": 31, "localcontrast": 32,
        "refraction": 33, "depthparallax": 34, "watercaustics": 35,
        "motionblur": 0,
    ]
    static let maxPerLayer = 12
    static let paramCount = 16
    static let maskMaxSide = 1024

    struct Out { var fx: [SceneFX] = []; var files: [String: Data] = [:]; var handled: Set<Int> = []; var notes: [String] = [] }

    typealias TexLoader = (String) -> CGImage?

    /// effects — массив «effects» объекта сцены; texAspect — ширина/высота картинки слоя.
    static func convert(_ effects: [[String: Any]], layerFile: String, texAspect: Double, load: TexLoader) -> Out {
        var out = Out()
        for (i, e) in effects.enumerated() {
            if let v = WEValue.numbers(e["visible"]).first, v == 0 { out.handled.insert(i); continue }
            let file = (e["file"] as? String ?? "").lowercased()
            let name = WECompat.effectName(file)
            switch WECompat.effect(name).support {
            case .noop: out.handled.insert(i); continue
            case .unsupported: continue
            case .native, .approximate: break
            }
            guard let type = types[name] else { continue }
            out.handled.insert(i)
            if type == 0 { continue }
            guard out.fx.count < maxPerLayer else { out.notes.append(tr("у слоя больше %@ эффектов — лишние пропущены", maxPerLayer)); continue }
            let P = WEFxParams(e, name: name)
            // blend с картинкой другого слоя: текстура слоя подставляется рендерером вместо маски
            let liveBlend = name == "blend" ? P.textures[1].flatMap { $0.hasPrefix("_rt_imageLayerComposite_") ? $0 : nil } : nil
            if P.readsOtherLayer && name == "blend" && liveBlend == nil { out.notes.append(tr("эффект «%@» смешивает с другим слоем — не переносится", name)); continue }
            var p = [Double](repeating: 0, count: paramCount)
            // Каналы маски: r, g, b, a — по каждому: путь текстуры и какой её канал взять
            var chans: [(String, Int)?] = [nil, nil, nil, nil]
            var defaults: [UInt8] = [255, 128, 255, 0]
            let mask = P.opacityMask
            func useMask() { if let m = mask { chans[0] = (m, 0) } }
            func put(_ i: Int, _ v: [Double]) { for (k, x) in v.enumerated() where i + k < paramCount { p[i + k] = x } }
            switch type {
            case 1: // waterwaves
                let dir = P.n("direction")
                p[0] = -sin(dir); p[1] = cos(dir); p[2] = P.n("scale", 200); p[3] = P.n("speed", 5)
                let s = P.n("strength", 0.1); p[4] = s * s
                useMask()
                if let t = P.tex(2) { chans[3] = (t, 0); p[5] = 1 }
            case 2: // shake: без карты направлений тряски нет
                guard let flow = P.tex(1) else { continue }
                p[0] = P.n("speed", 1); let a = P.n("strength", 0.1); p[1] = a * a
                let b = P.v2("bounds", (0, 1)); p[2] = b.0; p[3] = 1 / max(0.0001, b.1 - b.0)
                let f = P.v2("friction", (1, 1)); p[4] = f.0; p[5] = f.1
                p[6] = Double(P.combo("DIRECTION")); p[7] = Double(P.combo("NOISE"))
                chans[0] = (flow, 0); chans[1] = (flow, 1)
                if let o = P.tex(3) { chans[2] = (o, 0) }
                if let t = P.tex(2) { chans[3] = (t, 0); p[8] = 1 }
            case 3: // foliagesway (режим UV)
                if P.combo("MODE") != 0 { continue }
                p[0] = P.n("speeduv", 5); p[1] = P.n("power", 1); p[2] = P.n("phase", 0.5)
                let s = P.n("strength", 0.1); p[3] = s * s * 0.005
                p[4] = P.n("scale", 0.1)
                let aspect = texAspect * P.n("ratio", 0.3), dir = P.n("scrolldirection")
                let vx = 1 / aspect, vy = aspect
                p[5] = vx * cos(dir) - vy * sin(dir); p[6] = vx * sin(dir) + vy * cos(dir); p[7] = dir
                useMask()
            case 4: // waterflow
                guard let flow = P.tex(1) else { continue }
                p[0] = P.n("speed", 1); p[1] = P.n("strength", 1)
                chans[0] = (flow, 0); chans[1] = (flow, 1)
                if let ph = P.tex(2) { chans[2] = (ph, 0) } else { defaults[2] = 0 }
            case 5: // waterripple — нормали воды считаются в шейдере
                let a = P.n("animationspeed", 0.15); p[0] = a * a
                let dir = P.n("scrolldirection"), ss = P.n("scrollspeed")
                p[1] = -sin(dir) * ss * ss; p[2] = cos(dir) * ss * ss
                p[3] = P.n("scale", 1); let s = P.n("ripplestrength", 0.1); p[4] = s * s
                p[5] = texAspect; p[6] = P.n("ratio", 1)
                useMask()
            case 6: // spin
                let c = P.v2("center", (0.5, 0.5)); p[0] = c.0; p[1] = c.1
                p[2] = P.n("size", 0.1); p[3] = P.n("feather", 0.002); p[4] = P.n("speed", 1); p[5] = texAspect
                useMask()
            case 7: // swing
                let p0 = P.v2("point0", (0.25, 0.5)), p1 = P.v2("point1", (0.75, 0.5))
                p[0] = p0.0; p[1] = p0.1; p[2] = p1.0; p[3] = p1.1
                p[4] = P.n("size", 0.4); p[5] = P.n("center", 0.5); p[6] = P.n("feather", 0.01); p[7] = P.n("speed", 2)
                p[8] = P.n("amount", 0.2); p[9] = texAspect; p[10] = Double(P.combo("DOUBLESIDED"))
                useMask()
            case 8: // opacity
                p[0] = P.n("alpha", 1); useMask()
            case 9: // tint: режим смешивания по умолчанию — 30 («Оттенок»), не заливка
                put(0, P.v3("color", [1, 0, 0])); p[3] = P.n("alpha", 1); p[4] = P.blendMode; useMask()
            case 10: // scroll
                let sx = P.n("speedx", 0.2), sy = P.n("speedy", 0.2)
                p[0] = (sx < 0 ? -1 : 1) * sx * sx; p[1] = (sy < 0 ? -1 : 1) * sy * sy
                let r = P.v2("repeat", (1, 1)); p[2] = r.0; p[3] = r.1
            case 11: // transform
                p[0] = P.n("angle"); let o = P.v2("offset", (0, 0)); p[1] = o.0; p[2] = o.1
                let sc = P.v2("scale", (1, 1)); p[3] = sc.0; p[4] = sc.1; p[5] = Double(P.combo("CLAMP"))
            case 12: // twirl
                let c = P.v2("center", (0.5, 0.5)); p[0] = c.0; p[1] = c.1
                p[2] = P.n("size", 0.5); p[3] = P.n("feather", 0.002); p[4] = P.n("ratio", 1); p[5] = P.n("angle")
                p[6] = P.n("amount", 1); p[7] = P.n("speed", 1); p[8] = P.n("phase"); p[9] = texAspect
                p[10] = Double(P.combo("ELLIPTICAL") + 2 * P.combo("INNER") + 4 * P.combo("REPEAT"))
                p[11] = P.n("noiseamount", 0.5) * Double(P.combo("NOISE")); p[12] = P.n("noisespeed", 0.15)
                useMask()
            case 13: // skew
                p[0] = P.n("top"); p[1] = P.n("bottom"); p[2] = P.n("left"); p[3] = P.n("right"); p[4] = Double(P.combo("REPEAT"))
            case 14: // fisheye
                p[0] = P.n("size", 1); p[1] = P.n("distortion", 1); let c = P.v2("center", (0.5, 0.5)); p[2] = c.0; p[3] = c.1
                p[4] = Double(P.combo("BACKGROUND"))
            case 15: // iris (движение глаз)
                let sc = P.v2("scale", (1, 1)); p[0] = sc.0; p[1] = sc.1
                p[2] = P.n("speed", 1); p[3] = P.n("rough", 0.2); p[4] = P.n("noiseamount", 0.5); p[5] = P.n("phase")
                useMask()
            case 16: // cloudmotion
                p[0] = P.n("amount", 0.1); p[1] = P.n("direction", 1.5708); p[2] = P.n("speed", 0.02)
                p[3] = P.n("granularity", 2); p[4] = P.n("granularityhorizontal", 0.5)
                useMask()
            case 17: // chromaticaberration
                p[0] = Double(P.combo("MODE")); p[1] = Double(P.combo("VARIATION"))
                let c = P.v2("center", (0.5, 0.5)); p[2] = c.0; p[3] = c.1
                p[4] = P.n("strength", 1); p[5] = P.n("centerfalloff", 1); p[6] = P.n("direction", 1.5708)
                useMask()
            case 18: // pulse
                p[0] = P.n("speed", 3); p[1] = P.n("phase"); p[2] = P.n("amount", 1)
                let b = P.v2("bounds", (0, 1)); p[3] = b.0; p[4] = b.1
                p[5] = P.n("noisespeed", 0.5); p[6] = P.n("noiseamount"); p[7] = P.n("power", 1)
                let lo = P.v3("tintlow"), hi = P.v3("tinthigh")
                // Цвет и прозрачность сжаты: цвета упакованы попарно в целую и дробную часть нельзя — храним по каналам
                put(8, lo); put(11, hi)
                p[14] = P.blendMode
                p[15] = Double(P.combo("PULSECOLOR") + 2 * P.combo("PULSEALPHA") + 4 * P.combo("AUDIOPROCESSING").signum())
                useMask()
            case 19: // filmgrain
                p[0] = P.n("strength", 2); p[1] = P.n("exponent", 0.5); p[2] = P.n("scale", 10)
                p[3] = Double(P.combo("GREYSCALE")); p[4] = P.blendMode; p[5] = texAspect
                useMask()
            case 20, 21: // shine, godrays: лучи от ярких мест слоя
                p[0] = P.n("raythreshold", 0.5); p[1] = P.n("raylength", type == 20 ? 0.1 : 0.5); p[2] = P.n("rayintensity", 1)
                put(3, P.v3("color"))
                if type == 20 {
                    p[6] = P.n("direction"); p[7] = P.n("speed"); p[8] = Double(max(2, min(5, P.combo("EDGES"))))
                } else {
                    let c = P.v2("center", (0.5, 0.5)); p[6] = c.0; p[7] = c.1
                    p[8] = Double(P.combo("CASTER")); p[14] = P.n("direction", .pi)
                }
                p[9] = texAspect; p[10] = P.blendMode
                p[11] = P.combo("NOISE") != 0 ? P.n("noiseamount", 0.4) : 0; p[12] = P.n("noisescale", 3); p[13] = P.n("noisespeed", 0.15)
                p[15] = P.n("noisesmoothness", 0.2)
                useMask()
            case 22: // размытие (обычное, точное, радиальное)
                let sc = P.v2(name == "blurradial" ? "scale" : "scale", (1, 1))
                p[0] = sc.0; p[1] = name == "blurradial" ? sc.0 : sc.1
                p[2] = name == "blurradial" ? 1 : 0
                let c = P.v2("center", (0.5, 0.5)); p[3] = c.0; p[4] = c.1
                p[5] = Double(P.combo("KERNEL"))
                useMask()
            case 23: // colorkey
                put(0, P.v3("color")); p[3] = P.n("tolerance", 0.1); p[4] = P.n("fuzziness"); p[5] = P.n("alpha")
                p[6] = Double(P.combo("INVERT"))
            case 24: // nitro
                put(0, Array(P.vec("speed").prefix(4))); let sc = P.v2("scale", (1, 2)); p[4] = sc.0; p[5] = sc.1
                put(6, P.v3("colorstart", [0, 0.5, 1])); put(9, P.v3("colorend"))
                let r = P.v2("bounds", (0.3, 0.25)); p[12] = r.0; p[13] = r.1
                p[14] = P.n("multiply", 1); p[15] = P.blendMode
                useMask()
            case 25: // clouds
                put(0, Array(P.vec("speed").prefix(4)))
                let sc = P.vec("scale"); p[4] = sc.count > 0 ? sc[0] : 1.3; p[5] = sc.count > 2 ? sc[2] : 0.5
                p[6] = P.n("threshold"); p[7] = P.n("feather", 0.5)
                put(8, P.v3("colorstart")); p[11] = P.n("alpha", 1); put(12, P.v3("colorend")); p[15] = P.blendMode
                useMask()
            case 26: // shimmer
                p[0] = P.n("direction", 1.5708); p[1] = P.n("granularity", 1); p[2] = P.n("speed", 1); p[3] = P.n("delay", 2)
                p[4] = P.n("width", 1); p[5] = P.n("brightness", 1); p[6] = P.n("offset"); put(7, P.v3("color"))
                p[10] = P.blendMode; p[11] = Double(P.combo("MODE"))
                useMask()
            case 27: // blend: текстура из пакета, накладывается режимом смешивания
                if let lb = liveBlend {
                    p[0] = P.n("multiply", 1); p[1] = P.blendMode
                    var fx = SceneFX(type: name, mask: lb, p: p); fx.p.append(Double(type))
                    out.fx.append(fx); continue
                }
                guard let bt = P.tex(1) else { continue }
                p[0] = P.n("multiply", 1); p[1] = P.blendMode
                chans = [(bt, 0), (bt, 1), (bt, 2), (bt, 3)]; defaults = [255, 255, 255, 255]
                if let m = P.tex(7) { p[2] = 1; _ = m }   // маска прозрачности смешивания — по альфе текстуры
            case 28: // perspective: углы картинки → обратная проекция (выходная точка → точка текстуры)
                var q: [(Double, Double)] = []
                for (k, d) in [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)].enumerated() { q.append(P.v2("point\(k)", d)) }
                guard let m = invHomography(q) else { continue }
                put(0, m); p[9] = Double(P.combo("REPEAT"))
            case 29: // edgedetection
                put(0, P.v3("outlinecolor", [0, 0, 0])); put(3, P.v3("outlinecolorbg"))
                p[6] = P.n("detectthreshold", 0.5); p[7] = P.n("detectmultiply", 1); p[8] = P.n("brightness", 1)
                p[9] = P.n("alpha", 1); p[10] = P.blendMode
            case 30: // vhs
                p[0] = P.n("scale", 0.3); p[1] = P.n("strength", 1); p[2] = P.n("distortionstrength", 1); p[3] = P.n("distortionspeed", 1)
                p[4] = P.n("distortionwidth", 1); p[5] = P.n("artifacts", 1); p[6] = P.n("chromatic", 0.3); p[7] = P.n("tracking", 0.5)
                useMask()
            case 31: // glitter
                p[0] = P.n("scale", 1); p[1] = P.n("alpha", 1); put(2, P.v3("color")); p[5] = P.n("speed", 1); p[6] = P.n("density", 0.5)
                p[7] = P.blendMode; p[8] = texAspect
                useMask()
            case 32: // localcontrast
                p[0] = P.n("strength", 1); p[1] = Double(P.combo("GREYSCALE")); useMask()
            case 33: // refraction — карта нормалей из пакета
                guard let nm = P.tex(1) else { continue }
                p[0] = P.n("strength", 0.1); let sc = P.v2("scale", (1, 1)); p[1] = sc.0; p[2] = sc.1
                chans[0] = (nm, 0); chans[1] = (nm, 1)
                if let m = mask { chans[2] = (m, 0) } else { defaults[2] = 255 }
            case 34: // depthparallax — карта глубины из пакета, смещение от курсора
                guard let dm = P.tex(1) else { continue }
                let sc = P.v2("scale", (1, 1)); p[0] = sc.0; p[1] = sc.1; p[2] = P.n("sens", 1); p[3] = P.n("center", 0.3)
                chans[1] = (dm, 0); if let m = mask { chans[0] = (m, 0) }
            case 35: // watercaustics
                p[0] = P.n("brightness", 1); p[1] = P.n("glow", 0.5); p[2] = P.n("granularity", 2); p[3] = P.n("speed", 1)
                p[4] = P.n("timeoffset"); p[5] = P.n("distortion", 1); put(6, P.v3("colorstart", [0.7, 0.9, 1])); put(9, P.v3("colorend", [0.4, 0.6, 1]))
                p[12] = texAspect; p[13] = P.blendMode
                useMask()
            default: continue
            }
            var fx = SceneFX(type: name, mask: nil, p: p)
            fx.p.append(Double(type))
            if chans.contains(where: { $0 != nil }) {
                let maskName = layerFile.replacingOccurrences(of: ".png", with: "") + "-fx\(out.fx.count + 1).fxm"
                if let d = packMask(chans, defaults: defaults, load: load) {
                    out.files[maskName] = d
                    fx.mask = maskName
                } else if chans[0] != nil || type == 27 || type == 33 || type == 34 {
                    // Маску не прочитать — лучше без эффекта, чем на весь слой
                    out.notes.append(tr("маска эффекта «%@» не читается — эффект пропущен", name))
                    continue
                }
            }
            out.fx.append(fx)
        }
        return out
    }

    /// Проекция единичного квадрата в четырёхугольник (Хекберт) и обратная к ней — 9 чисел по строкам.
    static func invHomography(_ q: [(Double, Double)]) -> [Double]? {
        guard q.count == 4 else { return nil }
        let (x0, y0) = q[0], (x1, y1) = q[1], (x2, y2) = q[2], (x3, y3) = q[3]
        let sx = x0 - x1 + x2 - x3, sy = y0 - y1 + y2 - y3
        var a, b, c, d, e, f, g, h: Double
        if abs(sx) < 1e-9 && abs(sy) < 1e-9 {
            a = x1 - x0; b = x2 - x1; c = x0; d = y1 - y0; e = y2 - y1; f = y0; g = 0; h = 0
        } else {
            let dx1 = x1 - x2, dx2 = x3 - x2, dy1 = y1 - y2, dy2 = y3 - y2
            let den = dx1 * dy2 - dx2 * dy1
            guard abs(den) > 1e-12 else { return nil }
            g = (sx * dy2 - dx2 * sy) / den; h = (dx1 * sy - sx * dy1) / den
            a = x1 - x0 + g * x1; b = x3 - x0 + h * x3; c = x0
            d = y1 - y0 + g * y1; e = y3 - y0 + h * y3; f = y0
        }
        // Обратная матрица [[a b c] [d e f] [g h 1]] через присоединённую
        let A = e - f * h, B = c * h - b, C = b * f - c * e
        let D = f * g - d, E = a - c * g, F = c * d - a * f
        let G = d * h - e * g, H = b * g - a * h, I = a * e - b * d
        let det = a * A + b * D + c * G
        guard abs(det) > 1e-12 else { return nil }
        return [A, B, C, D, E, F, G, H, I].map { $0 / det }
    }

    /// Собирает каналы нескольких текстур WE в один RGBA-буфер (не больше 1024 px) и сжимает.
    /// Формат .fxm: «LWFX», u32 ширина, u32 высота, затем RGBA8, всё после заголовка — LZFSE.
    static func packMask(_ chans: [(String, Int)?], defaults: [UInt8], load: TexLoader) -> Data? {
        var imgs: [String: CGImage] = [:]
        for c in chans.compactMap({ $0 }) where imgs[c.0] == nil {
            guard let i = load(c.0) else { return nil }
            imgs[c.0] = i
        }
        guard let first = chans.compactMap({ $0 }).first, let ref = imgs[first.0] else { return nil }
        let k = min(1, Double(maskMaxSide) / Double(max(ref.width, ref.height)))
        let w = max(1, Int(Double(ref.width) * k)), h = max(1, Int(Double(ref.height) * k))
        var planes: [String: [UInt8]] = [:]
        for (name, img) in imgs {
            let cs = img.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            guard cs.model == .rgb || cs.model == .monochrome,
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: cs.model == .rgb ? cs : CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let base = ctx.data else { return nil }
            planes[name] = [UInt8](UnsafeBufferPointer(start: base.bindMemory(to: UInt8.self, capacity: w * h * 4), count: w * h * 4))
        }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for ch in 0..<4 {
            if let c = chans[ch], let pl = planes[c.0] {
                let src = c.1
                for i in 0..<(w * h) { px[i * 4 + ch] = pl[i * 4 + src] }
            } else {
                for i in 0..<(w * h) { px[i * 4 + ch] = defaults[ch] }
            }
        }
        guard let packed = try? (Data(px) as NSData).compressed(using: .lzfse) as Data else { return nil }
        var d = Data("LWFX".utf8)
        var ww = UInt32(w).littleEndian, hh = UInt32(h).littleEndian
        d.append(Data(bytes: &ww, count: 4)); d.append(Data(bytes: &hh, count: 4))
        d.append(packed)
        return d
    }

    /// Обратное к packMask: (ширина, высота, RGBA8).
    static func readMask(_ d: Data) -> (Int, Int, [UInt8])? {
        guard d.count > 12, d.prefix(4) == Data("LWFX".utf8) else { return nil }
        let b = [UInt8](d.prefix(12))
        let w = Int(UInt32(b[4]) | UInt32(b[5]) << 8 | UInt32(b[6]) << 16 | UInt32(b[7]) << 24)
        let h = Int(UInt32(b[8]) | UInt32(b[9]) << 8 | UInt32(b[10]) << 16 | UInt32(b[11]) << 24)
        guard w > 0, h > 0, w * h <= 16_777_216,
              let raw = try? (d.subdata(in: d.startIndex + 12 ..< d.endIndex) as NSData).decompressed(using: .lzfse) as Data,
              raw.count == w * h * 4 else { return nil }
        return (w, h, [UInt8](raw))
    }
}
