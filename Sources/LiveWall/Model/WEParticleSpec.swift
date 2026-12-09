import Foundation

/// Система частиц Wallpaper Engine в том виде, как её описывает автор: эмиттеры, инициализаторы,
/// операторы, рендерер, дочерние системы и переопределения экземпляра. Симулирует и рисует её
/// Engine/WEParticles.swift; переносит из scene.pkg Services/WEParticleImport.swift.
/// Все числовые параметры компонента хранятся векторами: «0.5» → [0.5], «0 1 0» → [0, 1, 0].
struct WEPComp: Codable, Equatable {
    var name: String
    var v: [String: [Double]] = [:]

    func n(_ k: String, _ d: Double) -> Double { v[k]?.first ?? d }
    func v3(_ k: String, _ d: SIMD3<Double>) -> SIMD3<Double> {
        guard let a = v[k], !a.isEmpty else { return d }
        if a.count == 1 { return SIMD3(repeating: a[0]) }
        return SIMD3(a[0], a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0)
    }
}

struct WEPChild: Codable, Equatable {
    var type: String                 // static, eventfollow, eventspawn, eventdeath
    var origin: [Double] = [0, 0, 0]
    var scale: [Double] = [1, 1, 1]
    var probability: Double = 1
    var maxcount: Int? = nil
    var sys: WEPSpec
}

struct WEPSpec: Codable, Equatable {
    var maxcount: Int = 100
    var starttime: Double = 0
    var texture: String? = nil       // картинка из сцены (png в папке обоев)
    var builtin: String? = nil       // встроенная текстура WE — рисуется процедурно: halo, drop, smoke, leaf…
    var additive: Bool = false
    var refract: Bool = false        // частицы-преломление: искажают то, что нарисовано под ними
    var refractAmount: Double = 0.05 // сила преломления (доля экрана)
    var normal: String? = nil        // карта нормалей: встроенная WE → "ring", "pinch", "dome"; из пакета — png
    var overbright: Double = 1
    var frames: [[Double]]? = nil    // спрайт-лист: x, y, w, h кадров в долях текстуры
    var ratio: Double = 1            // высота кадра / ширина
    var anim: String = "sequence"    // sequence | randomframe | once
    var seq: Double = 1              // множитель скорости кадров
    var emitters: [WEPComp] = []
    var inits: [WEPComp] = []
    var ops: [WEPComp] = []
    var renderer: WEPComp = WEPComp(name: "sprite")
    var mouseCP: [Int] = []          // контрольные точки, привязанные к курсору
    var cp: [[Double]] = []          // смещения контрольных точек 0…7
    var children: [WEPChild] = []
    // Экземпляр в сцене: центр (пиксели сцены, y вверх), масштаб, поворот (радианы), переопределения
    var origin: [Double] = [0, 0]
    var scale: [Double] = [1, 1]
    var angle: Double = 0
    var ovr: [String: Double] = [:]  // rate, count, size, speed, lifetime, alpha
    var ovrColor: [Double]? = nil    // colorn: 0…1
}
