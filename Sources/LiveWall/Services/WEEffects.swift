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

        // Скелет
        guard let sIdx = find("MDLS", in: b, from: p), let count = u32(sIdx + 13), count > 0, count < 4096 else { return m }
        var q = sIdx + 17
        for _ in 0..<count {
            guard let (_, a) = cstr(q), let par = u32(a + 4), let ms = u32(a + 8), ms == 64, a + 12 + 64 <= b.count else { return m }
            var f = [Float](repeating: 0, count: 16)
            for k in 0..<16 { f[k] = f32(a + 12 + k * 4) }
            let mat = simd_float4x4(columns: (SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                              SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15])))
            let parent = par == 0xFFFF_FFFF ? -1 : par
            guard let (_, next) = cstr(a + 12 + 64) else { return m }
            m.bones.append(Bone(parent: parent < m.bones.count ? parent : -1, bind: mat))
            q = next
        }
        // Анимации
        guard let aIdx = find("MDLA", in: b, from: q), let animCount = u32(aIdx + 13), animCount > 0, animCount < 256 else { return m }
        var r = aIdx + 17
        for _ in 0..<animCount {
            guard let id = u32(r), let (_, a1) = cstr(r + 8), let (_, a2) = cstr(a1), a2 + 16 <= b.count,
                  let nb = u32(a2 + 12), nb == m.bones.count else { break }
            let fps = f32(a2)
            var o = a2 + 16
            var frames: [[[Float]]] = []
            for _ in 0..<nb {
                guard let bytes = u32(o + 4), bytes % 36 == 0, o + 8 + bytes <= b.count else { return m }
                let k = bytes / 36
                var fr: [[Float]] = []
                fr.reserveCapacity(k)
                for j in 0..<k { fr.append((0..<9).map { f32(o + 8 + j * 36 + $0 * 4) }) }
                frames.append(fr)
                o += 8 + bytes
            }
            if fps > 0, frames.allSatisfy({ !$0.isEmpty }) { m.anims.append(Anim(id: id, fps: fps, frames: frames)) }
            r = o
            // Между анимациями бывают служебные байты: ищем начало следующей по разумному id не дальше 64 байт
            while r < b.count && b[r] == 0 && r < o + 64 { r += 1 }
            if r >= b.count || r >= o + 64 { break }
        }
        return m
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
enum WEEffects {
    /// Типы — номера в шейдере MetalSceneRenderer (fxF).
    static let types: [String: Int] = ["waterwaves": 1, "shake": 2, "foliagesway": 3, "waterflow": 4,
                                       "waterripple": 5, "spin": 6, "swing": 7, "opacity": 8, "tint": 9]
    static let maxPerLayer = 12
    static let maskMaxSide = 1024

    struct Out { var fx: [SceneFX] = []; var files: [String: Data] = [:]; var handled: Set<Int> = [] }

    typealias TexLoader = (String) -> CGImage?

    private static func val(_ v: Any?) -> Any? {
        if let d = v as? [String: Any], d["value"] != nil { return d["value"] }
        return v
    }
    private static func vec(_ v: Any?) -> [Double] {
        let x = val(v)
        if let s = x as? String { return s.split(separator: " ").compactMap { Double($0) } }
        if let n = x as? NSNumber { return [n.doubleValue] }
        if let a = x as? [NSNumber] { return a.map(\.doubleValue) }
        return []
    }

    /// effects — массив «effects» объекта сцены; texAspect — ширина/высота картинки слоя.
    static func convert(_ effects: [[String: Any]], layerFile: String, texAspect: Double, load: TexLoader) -> Out {
        var out = Out()
        for (i, e) in effects.enumerated() {
            if (val(e["visible"]) as? Bool) == false || (val(e["visible"]) as? NSNumber)?.boolValue == false { out.handled.insert(i); continue }
            let file = (e["file"] as? String ?? "").lowercased()
            let name = file.split(separator: "/").dropFirst().first.map(String.init) ?? ""
            guard let type = types[name] else { continue }
            out.handled.insert(i)
            guard out.fx.count < maxPerLayer else { continue }
            let pass = (e["passes"] as? [[String: Any]])?.first ?? [:]
            let v = pass["constantshadervalues"] as? [String: Any] ?? [:]
            let combos = pass["combos"] as? [String: Any] ?? [:]
            let texs = (pass["textures"] as? [Any])?.map { $0 as? String } ?? []
            func n(_ k: String, _ d: Double) -> Double { vec(v[k]).first ?? d }
            func v2(_ k: String, _ d: (Double, Double)) -> (Double, Double) { let a = vec(v[k]); return a.count >= 2 ? (a[0], a[1]) : d }
            func combo(_ k: String) -> Double { (val(combos[k]) as? NSNumber)?.doubleValue ?? 0 }
            func tex(_ i: Int) -> String? {
                guard i < texs.count, let t = texs[i], !t.hasPrefix("util/"), !t.hasPrefix("_rt_") else { return nil }
                return t
            }
            var p = [Double](repeating: 0, count: 12)
            // Каналы маски: r, g, b, a — по каждому: путь текстуры и какие её каналы взять
            var chans: [(String, [Int])?] = [nil, nil, nil, nil]
            var defaults: [UInt8] = [255, 128, 255, 0]
            switch type {
            case 1: // waterwaves
                let dir = n("direction", 0)
                let d = (-sin(dir), cos(dir))                       // rotateVec2((0,1), dir)
                p[0] = d.0; p[1] = d.1; p[2] = n("scale", 200); p[3] = n("speed", 5)
                let s = n("strength", 0.1); p[4] = s * s
                if let m = tex(1) { chans[0] = (m, [0]) }
                if let t = tex(2) { chans[3] = (t, [0]); p[5] = 1 }
            case 2: // shake
                guard let flow = tex(1) else { continue }          // без карты направлений тряски нет
                p[0] = n("speed", 1); let a = n("strength", 0.1); p[1] = a * a
                let b = v2("bounds", (0, 1)); p[2] = b.0; p[3] = 1 / max(0.0001, b.1 - b.0)
                let f = v2("friction", (1, 1)); p[4] = f.0; p[5] = f.1
                p[6] = combo("DIRECTION"); p[7] = combo("NOISE")
                chans[0] = (flow, [0]); chans[1] = (flow, [1])
                if let o = tex(3) { chans[2] = (o, [0]) }
                if let t = tex(2) { chans[3] = (t, [0]); p[8] = 1 }
            case 3: // foliagesway (режим UV)
                if combo("MODE") != 0 { continue }
                p[0] = n("speeduv", 5); p[1] = n("power", 1); p[2] = n("phase", 0.5)
                let s = n("strength", 0.1); p[3] = s * s * 0.005
                p[4] = n("scale", 0.1)
                let aspect = texAspect * n("ratio", 0.3), dir = n("scrolldirection", 0)
                let vx = 1 / aspect, vy = aspect
                p[5] = vx * cos(dir) - vy * sin(dir); p[6] = vx * sin(dir) + vy * cos(dir); p[7] = dir
                if let m = tex(1) { chans[0] = (m, [0]) }
            case 4: // waterflow
                guard let flow = tex(1) else { continue }
                p[0] = n("speed", 1); p[1] = n("strength", 1)
                chans[0] = (flow, [0]); chans[1] = (flow, [1])
                if let ph = tex(2) { chans[2] = (ph, [0]) } else { defaults[2] = 0 }
            case 5: // waterripple — нормали воды считаются в шейдере
                let a = n("animationspeed", 0.15); p[0] = a * a
                let dir = n("scrolldirection", 0), ss = n("scrollspeed", 0)
                p[1] = -sin(dir) * ss * ss; p[2] = cos(dir) * ss * ss
                p[3] = n("scale", 1); let s = n("ripplestrength", 0.1); p[4] = s * s
                p[5] = texAspect; p[6] = n("ratio", 1)
                if let m = tex(1) { chans[0] = (m, [0]) }
            case 6: // spin
                let c = v2("center", (0.5, 0.5)); p[0] = c.0; p[1] = c.1
                p[2] = n("size", 0.1); p[3] = n("feather", 0.002); p[4] = n("speed", 1); p[5] = texAspect
                if let m = tex(1) { chans[0] = (m, [0]) }
            case 7: // swing
                let p0 = v2("point0", (0.25, 0.5)), p1 = v2("point1", (0.75, 0.5))
                p[0] = p0.0; p[1] = p0.1; p[2] = p1.0; p[3] = p1.1
                p[4] = n("size", 0.4); p[5] = n("center", 0.5); p[6] = n("feather", 0.01); p[7] = n("speed", 2)
                p[8] = n("amount", 0.2); p[9] = texAspect; p[10] = combo("DOUBLESIDED")
                if let m = tex(1) { chans[0] = (m, [0]) }
            case 8: // opacity
                p[0] = n("alpha", 1)
                if let m = tex(1) { chans[0] = (m, [0]) }
            case 9: // tint
                let c = vec(v["color"]); p[0] = c.count > 0 ? c[0] : 1; p[1] = c.count > 1 ? c[1] : 1; p[2] = c.count > 2 ? c[2] : 1
                p[3] = n("alpha", 1)
                if let m = tex(1) { chans[0] = (m, [0]) }
            default: continue
            }
            var fx = SceneFX(type: name, mask: nil, p: p)
            fx.p.append(Double(type))
            if chans.contains(where: { $0 != nil }) {
                let maskName = layerFile.replacingOccurrences(of: ".png", with: "") + "-fx\(out.fx.count + 1).fxm"
                if let d = packMask(chans, defaults: defaults, load: load) {
                    out.files[maskName] = d
                    fx.mask = maskName
                } else if chans[0] != nil && (type == 1 || type == 3 || type == 5 || type == 8 || type == 9) {
                    continue   // маску не прочитать — лучше без эффекта, чем на весь слой
                }
            }
            out.fx.append(fx)
        }
        return out
    }

    /// Собирает каналы нескольких текстур WE в один RGBA-буфер (не больше 1024 px) и сжимает.
    /// Формат .fxm: «LWFX», u32 ширина, u32 высота, затем RGBA8, всё после заголовка — LZFSE.
    static func packMask(_ chans: [(String, [Int])?], defaults: [UInt8], load: TexLoader) -> Data? {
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
                let src = c.1.first ?? 0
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
