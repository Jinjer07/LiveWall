import Foundation
import simd

/// 3D-модель Wallpaper Engine (.mdl, MDLV00xx): заголовок (флаги вершин, число материалов и частей),
/// затем части: пути материалов, рамка (v17+), флаги вершин части, вершины и индексы треугольников.
/// Вершина: позиция, [нормаль], [касательная], [4 байта], [индексы костей], [веса], [uv], [uv2].
/// После сеток — скелет и анимации (MDLS, MDLA), тот же формат, что у персонажей.
enum WEMesh3D {
    struct Part {
        var material: String
        var pos: [SIMD3<Float>] = []
        var nrm: [SIMD3<Float>] = []
        var uv: [SIMD2<Float>] = []
        var joints: [SIMD4<UInt32>] = []
        var weights: [SIMD4<Float>] = []
        var idx: [UInt32] = []
    }
    struct Model {
        var parts: [Part]
        var bones: [WEPuppet.Bone] = []
        var anims: [WEPuppet.Anim] = []
        var skinned: Bool { !bones.isEmpty && parts.contains { !$0.weights.isEmpty } }
    }

    static let fNormal: UInt32 = 0x2, fTangent: UInt32 = 0x4, fUV: UInt32 = 0x8, fUV2: UInt32 = 0x20
    static let fExtra4: UInt32 = 0x1_0000, fBlend: UInt32 = 0x80_0000, fWeight: UInt32 = 0x100_0000

    static func stride(_ f: UInt32) -> Int {
        var s = 12
        if f & fNormal != 0 { s += 12 }
        if f & fTangent != 0 { s += 16 }
        if f & fExtra4 != 0 { s += 4 }
        if f & fBlend != 0 { s += 16 }
        if f & fWeight != 0 { s += 16 }
        if f & (fUV | fUV2) != 0 { s += 8 }
        if f & fUV2 != 0 { s += 8 }
        return s
    }

    static func parse(_ d: Data) -> Model? {
        let b = [UInt8](d)
        guard let (parts, end) = meshes(b), !parts.isEmpty else { return nil }
        var m = Model(parts: parts)
        let sk = WEPuppet.skeleton(b, from: end)
        if !sk.bones.isEmpty, parts.contains(where: { !$0.weights.isEmpty }) { m.bones = sk.bones; m.anims = sk.anims }
        return m
    }

    private static func meshes(_ b: [UInt8]) -> ([Part], Int)? {
        guard b.count > 32, String(bytes: b[0..<4], encoding: .ascii) == "MDLV",
              let ver = Int(String(bytes: b[4..<8], encoding: .ascii) ?? "") else { return nil }
        var p = 9
        func u8() -> Int? { guard p < b.count else { return nil }; defer { p += 1 }; return Int(b[p]) }
        func u16() -> Int? { guard p + 2 <= b.count else { return nil }; defer { p += 2 }; return Int(b[p]) | Int(b[p + 1]) << 8 }
        func u32() -> UInt32? {
            guard p + 4 <= b.count else { return nil }
            defer { p += 4 }
            return UInt32(b[p]) | UInt32(b[p + 1]) << 8 | UInt32(b[p + 2]) << 16 | UInt32(b[p + 3]) << 24
        }
        func f32() -> Float { Float(bitPattern: u32() ?? 0) }
        func cstr() -> String? {
            guard p < b.count, let nul = b[p...].firstIndex(of: 0) else { return nil }
            defer { p = nul + 1 }
            return String(decoding: b[p..<nul], as: UTF8.self)
        }
        guard let hflag = u32(), let skins = u32(), let meshes = u32(), skins > 0, skins < 64, meshes > 0, meshes < 4096 else { return nil }
        var parts: [Part] = []
        for _ in 0..<meshes {
            var mats: [String] = []
            for _ in 0..<skins { guard let m = cstr() else { return (parts, p) }; mats.append(m) }
            guard let flagA = u32() else { break }
            if flagA == 2 { _ = u32() }
            if ver >= 17 { p += 24 }
            guard let mflag = ver > 14 ? u32() : hflag, let vsize = u32() else { break }
            let st = stride(mflag)
            guard vsize % UInt32(st) == 0, p + Int(vsize) <= b.count else { break }
            let n = Int(vsize) / st
            var part = Part(material: mats.first ?? "")
            part.pos.reserveCapacity(n); part.nrm.reserveCapacity(n); part.uv.reserveCapacity(n)
            for _ in 0..<n {
                let start = p
                part.pos.append(SIMD3(f32(), f32(), f32()))
                if mflag & fNormal != 0 { part.nrm.append(SIMD3(f32(), f32(), f32())) } else { part.nrm.append(SIMD3(0, 0, 1)) }
                if mflag & fTangent != 0 { p += 16 }
                if mflag & fExtra4 != 0 { p += 4 }
                if mflag & fBlend != 0 { part.joints.append(SIMD4(u32() ?? 0, u32() ?? 0, u32() ?? 0, u32() ?? 0)) }
                if mflag & fWeight != 0 { part.weights.append(SIMD4(f32(), f32(), f32(), f32())) }
                if mflag & (fUV | fUV2) != 0 { part.uv.append(SIMD2(f32(), f32())) } else { part.uv.append(.zero) }
                p = start + st
            }
            guard let isize = u32() else { break }
            let wide = ver >= 23 && n > 65535
            let istride = wide ? 4 : 2
            guard Int(isize) % (istride * 3) == 0, p + Int(isize) <= b.count else { break }
            let ni = Int(isize) / istride
            part.idx.reserveCapacity(ni)
            for _ in 0..<ni {
                let v = wide ? Int(u32() ?? 0) : (u16() ?? 0)
                part.idx.append(UInt32(min(v, max(0, n - 1))))
            }
            parts.append(part)
            // v21+: необязательные uv2 и диапазоны частей; v22+: ещё счётчик (u32, видимо, морфы) —
            // нулевой пропускаем и читаем следующую часть, ненулевой не разобран — дальше не читаем
            if ver >= 21 {
                guard let a = u8() else { break }
                if a == 1 {
                    if let bb = u8(), bb != 0 {
                        _ = u16(); _ = u8()
                        guard let ps = u32() else { break }
                        p += Int(ps)
                    }
                } else if a != 0 { break }
                guard let hasParts = u8() else { break }
                if hasParts != 0 { guard let pb = u32() else { break }; p += Int(pb) }
                if ver > 21 { guard let extra = u32(), extra == 0 else { break } }
            }
        }
        return (parts, p)
    }
}
