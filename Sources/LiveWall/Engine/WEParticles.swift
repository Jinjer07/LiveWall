import Foundation
import simd

/// Симуляция системы частиц Wallpaper Engine (WEPSpec): эмиттеры sphererandom/boxrandom, инициализаторы,
/// операторы движения, затухания, колебаний, турбулентности и притяжения к контрольным точкам (в т. ч. к курсору),
/// рендереры sprite/spritetrail/rope, спрайт-листы и дочерние системы (static, eventfollow, eventspawn, eventdeath).
/// Частицы живут в локальных координатах объекта WE (пиксели, y вверх); в экран их переводит рендерер.
final class WEParticleSystem {
    struct P {
        var p = SIMD3<Float>(repeating: 0), v = SIMD3<Float>(repeating: 0)
        var rot = SIMD3<Float>(repeating: 0), av = SIMD3<Float>(repeating: 0)
        var size0: Float = 1, a0: Float = 1, c0 = SIMD3<Float>(repeating: 1)
        var size: Float = 1, a: Float = 1, c = SIMD3<Float>(repeating: 1)
        var life: Float = 1, age: Float = 0
        var seed: UInt32 = 0, frame: Float = 0
        var osc = SIMD3<Float>(repeating: 0)
    }

    private enum Op {
        case movement(g: SIMD3<Float>, drag: Float)
        case angular(force: SIMD3<Float>, drag: Float)
        case alphaFade(fin: Float, fout: Float)
        case sizeChange(t0: Float, t1: Float, v0: Float, v1: Float)
        case alphaChange(t0: Float, t1: Float, v0: Float, v1: Float)
        case colorChange(t0: Float, t1: Float, v0: SIMD3<Float>, v1: SIMD3<Float>)
        case oscAlpha(f: SIMD2<Float>, s: SIMD2<Float>, ph: SIMD2<Float>)
        case oscSize(f: SIMD2<Float>, s: SIMD2<Float>, ph: SIMD2<Float>)
        case oscPos(f: SIMD2<Float>, s: SIMD2<Float>, ph: SIMD2<Float>, mask: SIMD3<Float>)
        case turbulence(scale: Float, speed: SIMD2<Float>, ts: Float, mask: SIMD3<Float>, ph: Float)
        case attract(cp: Int, origin: SIMD3<Float>, scale: Float, threshold: Float)
        case vortex(cp: Int, axis: SIMD3<Float>, speed: Float, dmin: Float, dmax: Float)
    }

    let spec: WEPSpec
    let maxN: Int
    private(set) var ps: [P] = []
    private var ops: [Op] = []
    private var emitAcc: [Double]
    private var burstDone = false
    private var clock: Double = 0
    private var rng: UInt64
    private(set) var children: [(info: WEPChild, sys: WEParticleSystem)] = []
    private var spawned: [SIMD3<Float>] = []   // для дочерних eventspawn
    private var died: [SIMD3<Float>] = []      // для дочерних eventdeath
    private var followAcc: [Double] = []
    var mouseLocal = SIMD3<Float>(repeating: 0)
    var audio: Float = 0
    // Для рендерера
    var buffers: [AnyObject] = []
    var drawCount = 0

    init(spec: WEPSpec, maxOverride: Int? = nil, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.spec = spec
        let count = Double(maxOverride ?? spec.maxcount) * (spec.ovr["count"] ?? 1)
        maxN = max(1, min(20000, Int(count.rounded())))
        emitAcc = Array(repeating: 0, count: spec.emitters.count)
        rng = seed ^ UInt64(truncatingIfNeeded: spec.maxcount &* 2654435761)
        ps.reserveCapacity(maxN)
        ops = spec.ops.compactMap(Self.parse)
        for (i, ch) in spec.children.enumerated() {
            children.append((ch, WEParticleSystem(spec: ch.sys, maxOverride: ch.maxcount, seed: rng &+ UInt64(i + 1) &* 7919)))
        }
    }

    /// Предварительный прогон: в WE система стартует уже «разогретой» на starttime секунд.
    func prewarm() {
        let t = min(8.0, spec.starttime)
        guard t > 0 else { return }
        var left = t
        while left > 0 { let d = min(1.0 / 15, left); step(dt: d, ownEmit: true); left -= d }
    }

    // MARK: Шаг

    func step(dt: Double, ownEmit: Bool = true) {
        clock += dt
        let fdt = Float(dt)
        spawned.removeAll(keepingCapacity: true)
        died.removeAll(keepingCapacity: true)
        if ownEmit { emitAll(dt: dt, at: .zero, scale: 1) }
        // Частицы
        var i = 0
        let wantDeath = children.contains { $0.info.type == "eventdeath" }
        while i < ps.count {
            ps[i].age += fdt
            if ps[i].age >= ps[i].life {
                if wantDeath { died.append(ps[i].p) }
                ps.swapAt(i, ps.count - 1); ps.removeLast()
                continue
            }
            update(&ps[i], dt: fdt)
            i += 1
        }
        // Дочерние системы
        for (k, ch) in children.enumerated() {
            let c = ch.sys
            c.mouseLocal = mouseLocal - SIMD3(Float(ch.info.origin.first ?? 0), Float(ch.info.origin.count > 1 ? ch.info.origin[1] : 0), 0)
            c.audio = audio
            switch ch.info.type {
            case "eventfollow":
                if followAcc.count <= k { followAcc += Array(repeating: 0, count: k + 1 - followAcc.count) }
                let rate = c.spec.emitters.reduce(0.0) { $0 + $1.n("rate", 10) } * (c.spec.ovr["rate"] ?? 1)
                followAcc[k] += rate * dt
                let n = Int(followAcc[k]); followAcc[k] -= Double(n)
                if n > 0 { for p in ps { c.burst(n, at: p.p) } }
                c.step(dt: dt, ownEmit: false)
            case "eventspawn":
                for p in spawned where c.chance(ch.info.probability) { c.burst(nil, at: p) }
                c.step(dt: dt, ownEmit: false)
            case "eventdeath":
                for p in died where c.chance(ch.info.probability) { c.burst(nil, at: p) }
                c.step(dt: dt, ownEmit: false)
            default:
                c.stepStatic(dt: dt, offset: ch.info)
            }
        }
    }

    private func stepStatic(dt: Double, offset: WEPChild) {
        let o = SIMD3(Float(offset.origin.first ?? 0), Float(offset.origin.count > 1 ? offset.origin[1] : 0), 0)
        clock += 0   // свои часы ведёт step
        emitAll(dt: dt, at: o, scale: Float(offset.scale.first ?? 1))
        step(dt: dt, ownEmit: false)
    }

    private func chance(_ p: Double) -> Bool { p >= 1 || Double(rand()) < p }

    /// Вспышка: instantaneous частиц каждого эмиттера (или count) в точке at.
    private func burst(_ count: Int?, at: SIMD3<Float>) {
        for e in spec.emitters {
            let n = count ?? max(1, Int(e.n("instantaneous", 0)) > 0 ? Int(e.n("instantaneous", 0)) : Int(max(1, e.n("rate", 10) * 0.1)))
            for _ in 0..<n where ps.count < maxN { spawn(e, at: at, scale: 1) }
        }
    }

    private func emitAll(dt: Double, at: SIMD3<Float>, scale: Float) {
        let rateK = spec.ovr["rate"] ?? 1
        for (i, e) in spec.emitters.enumerated() {
            let inst = Int(e.n("instantaneous", 0))
            if !burstDone && inst > 0 {
                for _ in 0..<inst where ps.count < maxN { spawn(e, at: at, scale: scale) }
            }
            let dur = e.n("duration", 0)
            if dur > 0 && clock > dur { continue }
            var rate = e.n("rate", inst > 0 ? 0 : 5) * rateK
            if e.n("audioprocessingmode", 0) > 0 { rate *= Double(min(2, 0.15 + audio * 3)) }
            emitAcc[i] += rate * dt
            var n = Int(emitAcc[i]); emitAcc[i] -= Double(n)
            n = min(n, maxN)       // после долгой паузы не выбрасываем всё сразу
            for _ in 0..<n where ps.count < maxN { spawn(e, at: at, scale: scale) }
        }
        burstDone = true
    }

    // MARK: Рождение

    private func spawn(_ e: WEPComp, at: SIMD3<Float>, scale: Float) {
        var q = P()
        q.seed = UInt32(truncatingIfNeeded: next())
        let dirs = f3(e.v3("directions", SIMD3(1, 1, 0)))
        let org = f3(e.v3("origin", .zero))
        var dmin = f3(e.v3("distancemin", .zero)), dmax = f3(e.v3("distancemax", SIMD3(repeating: 256)))
        if dmin.x > dmax.x { swap(&dmin, &dmax) }
        var outward = SIMD3<Float>(0, 1, 0)
        if e.name == "boxrandom" {
            q.p = SIMD3(sr() * dmax.x, sr() * dmax.y, sr() * dmax.z) * dirs
            let l = simd_length(q.p); outward = l > 0.001 ? q.p / l : SIMD3(0, 1, 0)
        } else {
            // sphererandom: точка в шаровом слое между distancemin и distancemax, сжатом по осям directions
            var d: SIMD3<Float>
            if dirs.z == 0 {
                let a = rand() * 2 * .pi
                d = SIMD3(cos(a), sin(a), 0)
            } else {
                let z = sr(), a = rand() * 2 * .pi, r = (1 - z * z).squareRoot()
                d = SIMD3(r * cos(a), r * sin(a), z)
            }
            let r = dmin.x + (dmax.x - dmin.x) * rand().squareRoot()
            q.p = d * r * dirs
            outward = d
        }
        q.p = q.p * scale + org + at
        let sp = Float(e.n("speedmin", 0)) + (Float(e.n("speedmax", e.n("speedmin", 0))) - Float(e.n("speedmin", 0))) * rand()
        q.v = outward * sp
        q.life = 1; q.size0 = 20; q.a0 = 1; q.c0 = SIMD3(repeating: 1)
        for c in spec.inits { initialize(&q, c) }
        // Переопределения экземпляра
        if let k = spec.ovr["size"] { q.size0 *= Float(k) }
        if let k = spec.ovr["lifetime"] { q.life *= Float(k) }
        if let k = spec.ovr["speed"] { q.v *= Float(k) }
        if let k = spec.ovr["alpha"] { q.a0 *= Float(k) }
        if let c = spec.ovrColor, c.count >= 3 { q.c0 = SIMD3(Float(c[0]), Float(c[1]), Float(c[2])) }
        q.life = max(0.05, q.life)
        if let fr = spec.frames, fr.count > 1, spec.anim.hasPrefix("random") { q.frame = Float(Int(rand() * Float(fr.count)) % fr.count) }
        q.size = q.size0; q.a = q.a0; q.c = q.c0
        ps.append(q)
        if children.contains(where: { $0.info.type == "eventspawn" }) { spawned.append(q.p) }
    }

    private func initialize(_ q: inout P, _ c: WEPComp) {
        let ex = Float(c.n("exponent", 1))
        func r() -> Float { ex == 1 ? rand() : pow(rand(), ex) }
        switch c.name {
        case "lifetimerandom": q.life = mixf(c.n("min", 1), c.n("max", 1), r())
        case "sizerandom": q.size0 = mixf(c.n("min", 20), c.n("max", 20), r())
        case "alpharandom": q.a0 = mixf(c.n("min", 1), c.n("max", 1), r())
        case "colorrandom":
            let a = f3(c.v3("min", SIMD3(repeating: 255))), b = f3(c.v3("max", SIMD3(repeating: 255)))
            q.c0 = (a + (b - a) * r()) / 255
        case "velocityrandom":
            let a = f3(c.v3("min", SIMD3(-32, -32, 0))), b = f3(c.v3("max", SIMD3(32, 32, 0)))
            q.v += SIMD3(mixf(Double(a.x), Double(b.x), rand()), mixf(Double(a.y), Double(b.y), rand()), mixf(Double(a.z), Double(b.z), rand()))
        case "rotationrandom":
            let a = f3(c.v3("min", .zero)), b = f3(c.v3("max", SIMD3(0, 0, 2 * .pi)))
            q.rot = SIMD3(a.x + (b.x - a.x) * rand(), a.y + (b.y - a.y) * rand(), a.z + (b.z - a.z) * rand())
        case "angularvelocityrandom":
            let a = f3(c.v3("min", SIMD3(0, 0, -5))), b = f3(c.v3("max", SIMD3(0, 0, 5)))
            q.av = SIMD3(a.x + (b.x - a.x) * rand(), a.y + (b.y - a.y) * rand(), a.z + (b.z - a.z) * rand())
        case "turbulentvelocityrandom":
            // Направление из поля шума в точке рождения: соседние частицы летят похоже
            let sc = Float(c.n("scale", 1)), ts = Float(c.n("timescale", 1)), off = Float(c.n("offset", 0))
            let ph = Float(c.n("phasemax", 0)) * rand()
            let n = Self.noise(q.p * sc * 0.01 + SIMD3(0, 0, Float(clock) * ts + ph))
            let ang = (n - 0.5) * 2 * .pi + off * .pi + .pi / 2
            let sp = mixf(c.n("speedmin", 100), c.n("speedmax", 250), rand())
            q.v += SIMD3(cos(ang), sin(ang), 0) * sp
        default: break
        }
    }

    // MARK: Операторы

    private static func parse(_ c: WEPComp) -> Op? {
        func f(_ k: String, _ d: Double) -> Float { Float(c.n(k, d)) }
        func v(_ k: String, _ d: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(c.v3(k, d)) }
        switch c.name {
        case "movement": return .movement(g: v("gravity", .zero), drag: f("drag", 0))
        case "angularmovement": return .angular(force: v("force", .zero), drag: f("drag", 0))
        case "alphafade": return .alphaFade(fin: f("fadeintime", 0.5), fout: f("fadeouttime", 0.5))
        case "sizechange": return .sizeChange(t0: f("starttime", 0), t1: f("endtime", 1), v0: f("startvalue", 1), v1: f("endvalue", 0))
        case "alphachange": return .alphaChange(t0: f("starttime", 0), t1: f("endtime", 1), v0: f("startvalue", 1), v1: f("endvalue", 0))
        case "colorchange": return .colorChange(t0: f("starttime", 0), t1: f("endtime", 1), v0: v("startvalue", SIMD3(1, 1, 1)), v1: v("endvalue", SIMD3(1, 1, 1)))
        case "oscillatealpha":
            return .oscAlpha(f: SIMD2(f("frequencymin", 0), f("frequencymax", 10)), s: SIMD2(f("scalemin", 0), f("scalemax", 1)),
                             ph: SIMD2(f("phasemin", 0), f("phasemax", 2 * .pi)))
        case "oscillatesize":
            return .oscSize(f: SIMD2(f("frequencymin", 0), f("frequencymax", 10)), s: SIMD2(f("scalemin", 0.8), f("scalemax", 1.2)),
                            ph: SIMD2(f("phasemin", 0), f("phasemax", 2 * .pi)))
        case "oscillateposition":
            return .oscPos(f: SIMD2(f("frequencymin", 0), f("frequencymax", 10)), s: SIMD2(f("scalemin", 0), f("scalemax", 10)),
                           ph: SIMD2(f("phasemin", 0), f("phasemax", 2 * .pi)), mask: v("mask", SIMD3(1, 1, 0)))
        case "turbulence":
            return .turbulence(scale: f("scale", 0.005), speed: SIMD2(f("speedmin", 500), f("speedmax", 1000)), ts: f("timescale", 1),
                               mask: v("mask", SIMD3(1, 1, 0)), ph: f("phasemax", 0))
        case "controlpointattract":
            return .attract(cp: Int(c.n("controlpoint", 0)), origin: v("origin", .zero), scale: f("scale", 100), threshold: f("threshold", 0))
        case "vortex":
            return .vortex(cp: Int(c.n("controlpoint", 0)), axis: v("axis", SIMD3(0, 0, 1)), speed: f("speedinner", 100),
                           dmin: f("distanceinner", 0), dmax: f("distanceouter", 500))
        default: return nil
        }
    }

    private func cpPos(_ i: Int) -> SIMD3<Float> {
        if spec.mouseCP.contains(i) { return mouseLocal }
        guard i < spec.cp.count else { return .zero }
        let c = spec.cp[i]
        return SIMD3(Float(c.first ?? 0), Float(c.count > 1 ? c[1] : 0), Float(c.count > 2 ? c[2] : 0))
    }

    private func update(_ q: inout P, dt: Float) {
        let t = q.age / q.life
        q.size = q.size0; q.a = q.a0; q.c = q.c0
        var k: UInt32 = 1
        for op in ops {
            k &+= 0x9E37
            switch op {
            case .movement(let g, let drag):
                q.v += g * dt
                if drag > 0 { q.v *= max(0, 1 - drag * dt) }
                q.p += q.v * dt
            case .angular(let force, let drag):
                q.av += force * dt
                if drag > 0 { q.av *= max(0, 1 - drag * dt) }
                q.rot += q.av * dt
            case .alphaFade(let fin, let fout):
                if fin > 0 && t < fin { q.a *= t / fin }
                if fout > 0 && t > 1 - fout { q.a *= max(0, (1 - t) / fout) }
            case .sizeChange(let t0, let t1, let v0, let v1):
                q.size *= v0 + (v1 - v0) * ramp(t, t0, t1)
            case .alphaChange(let t0, let t1, let v0, let v1):
                q.a *= v0 + (v1 - v0) * ramp(t, t0, t1)
            case .colorChange(let t0, let t1, let v0, let v1):
                q.c *= v0 + (v1 - v0) * ramp(t, t0, t1)
            case .oscAlpha(let f, let s, let ph):
                let w = osc(q, k, f, ph), sc = lerp(s, hr(q.seed, k &+ 7))
                q.a *= max(0, 1 - sc * (0.5 - 0.5 * w))
            case .oscSize(let f, let s, let ph):
                let w = osc(q, k, f, ph)
                q.size *= s.x + (s.y - s.x) * (0.5 + 0.5 * w)
            case .oscPos(let f, let s, let ph, let mask):
                let sc = lerp(s, hr(q.seed, k &+ 7))
                let o = SIMD3(osc(q, k, f, ph), osc(q, k &+ 101, f, ph), osc(q, k &+ 211, f, ph)) * sc * mask
                q.p += o - q.osc
                q.osc = o
            case .turbulence(let scale, let speed, let ts, let mask, let ph):
                let sp = lerp(speed, hr(q.seed, k))
                let base = q.p * scale + SIMD3(0, 0, Float(clock) * ts * 0.25 + ph * hr(q.seed, k &+ 3))
                let a = SIMD3(Self.noise(base) - 0.5, Self.noise(base + SIMD3(31.4, 17.1, 5.3)) - 0.5,
                              Self.noise(base + SIMD3(-11.7, 43.2, 9.1)) - 0.5) * 2
                q.v += a * sp * mask * dt
            case .attract(let cp, let origin, let scale, let threshold):
                let d = cpPos(cp) + origin - q.p
                let l = simd_length(d)
                if l > 0.001 && (threshold <= 0 || l < threshold) { q.v += d / l * scale * dt }
            case .vortex(let cp, _, let speed, let dmin, let dmax):
                let d = q.p - cpPos(cp)
                let l = simd_length(SIMD2(d.x, d.y))
                if l > 0.001 && l >= dmin && l <= dmax { q.v += SIMD3(-d.y, d.x, 0) / l * speed * dt }
            }
        }
        q.a = max(0, min(1, q.a))
    }

    @inline(__always) private func ramp(_ t: Float, _ a: Float, _ b: Float) -> Float { b > a ? max(0, min(1, (t - a) / (b - a))) : (t >= a ? 1 : 0) }
    @inline(__always) private func lerp(_ r: SIMD2<Float>, _ t: Float) -> Float { r.x + (r.y - r.x) * t }
    @inline(__always) private func osc(_ q: P, _ k: UInt32, _ f: SIMD2<Float>, _ ph: SIMD2<Float>) -> Float {
        sin(q.age * lerp(f, hr(q.seed, k)) * 2 * .pi + lerp(ph, hr(q.seed, k &+ 13)))
    }

    // MARK: Случайные числа и шум

    private func next() -> UInt64 { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng }
    private func rand() -> Float { Float(next() >> 40) / Float(1 << 24) }
    private func sr() -> Float { rand() * 2 - 1 }
    private func mixf(_ a: Double, _ b: Double, _ t: Float) -> Float { Float(a) + Float(b - a) * t }
    private func f3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(v) }
    /// Детерминированное случайное число частицы (для её собственных частот, фаз, скоростей).
    @inline(__always) private func hr(_ seed: UInt32, _ k: UInt32) -> Float {
        var x = seed ^ (k &* 0x27D4_EB2D)
        x ^= x >> 15; x = x &* 0x2C1B_3C6D; x ^= x >> 12; x = x &* 0x297A_2D39; x ^= x >> 15
        return Float(x >> 8) / Float(1 << 24)
    }

    static func noise(_ p: SIMD3<Float>) -> Float {
        let i = floor(p), f = p - i
        let u = f * f * (3 - 2 * f)
        func h(_ x: Float, _ y: Float, _ z: Float) -> Float {
            let v = sin(x * 127.1 + y * 311.7 + z * 74.7) * 43758.5453
            return v - floor(v)
        }
        let a = h(i.x, i.y, i.z), b = h(i.x + 1, i.y, i.z), c = h(i.x, i.y + 1, i.z), d = h(i.x + 1, i.y + 1, i.z)
        let e = h(i.x, i.y, i.z + 1), g = h(i.x + 1, i.y, i.z + 1), m = h(i.x, i.y + 1, i.z + 1), n = h(i.x + 1, i.y + 1, i.z + 1)
        let x1 = a + (b - a) * u.x, x2 = c + (d - c) * u.x, x3 = e + (g - e) * u.x, x4 = m + (n - m) * u.x
        let y1 = x1 + (x2 - x1) * u.y, y2 = x3 + (x4 - x3) * u.y
        return y1 + (y2 - y1) * u.z
    }

    /// Номер кадра спрайт-листа для частицы.
    func frameIndex(_ q: P) -> Int {
        guard let fr = spec.frames, fr.count > 1 else { return 0 }
        if spec.anim.hasPrefix("random") { return Int(q.frame) }
        let t = q.age / q.life * Float(spec.seq)
        let n = fr.count
        if spec.anim == "once" { return min(n - 1, Int(t * Float(n))) }
        return Int((t - floor(t)) * Float(n)) % n
    }
}
