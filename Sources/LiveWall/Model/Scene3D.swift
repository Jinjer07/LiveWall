import Foundation

/// Камера сцены Wallpaper Engine (scene.json → camera + general): глаз, точка взгляда, «вверх»,
/// перспектива или ортогональная проекция. Координаты — как в WE: пиксели сцены, y вверх.
struct SceneCamera: Codable, Equatable {
    var eye: [Double] = [0, 0, 1]
    var center: [Double] = [0, 0, 0]
    var up: [Double] = [0, 1, 0]
    var fov: Double = 50            // градусы, по вертикали
    var near: Double = 0.01
    var far: Double = 10000
    var ortho: Bool = true

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eye = try c.decodeIfPresent([Double].self, forKey: .eye) ?? eye
        center = try c.decodeIfPresent([Double].self, forKey: .center) ?? center
        up = try c.decodeIfPresent([Double].self, forKey: .up) ?? up
        fov = try c.decodeIfPresent(Double.self, forKey: .fov) ?? fov
        near = try c.decodeIfPresent(Double.self, forKey: .near) ?? near
        far = try c.decodeIfPresent(Double.self, forKey: .far) ?? far
        ortho = try c.decodeIfPresent(Bool.self, forKey: .ortho) ?? ortho
    }
}

/// Источник света WE: point, spot, directional (tube и прочие — как point).
struct SceneLight: Codable, Equatable {
    var kind: String = "point"
    var origin: [Double] = [0, 0, 0]
    var direction: [Double] = [0, 0, -1]   // для spot и directional — куда светит
    var color: [Double] = [1, 1, 1]
    var intensity: Double = 1
    var radius: Double = 1000
    var inner: Double = 0.3                // spot: углы конуса, радианы (половина)
    var outer: Double = 0.5
    var exponent: Double = 1               // степень затухания к краю радиуса
    var castShadow: Bool = false           // отбрасывают ли 3D-модели тень от этого источника
    var showIf: SceneCond? = nil

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? kind
        origin = try c.decodeIfPresent([Double].self, forKey: .origin) ?? origin
        direction = try c.decodeIfPresent([Double].self, forKey: .direction) ?? direction
        color = try c.decodeIfPresent([Double].self, forKey: .color) ?? color
        intensity = try c.decodeIfPresent(Double.self, forKey: .intensity) ?? intensity
        radius = try c.decodeIfPresent(Double.self, forKey: .radius) ?? radius
        inner = try c.decodeIfPresent(Double.self, forKey: .inner) ?? inner
        outer = try c.decodeIfPresent(Double.self, forKey: .outer) ?? outer
        exponent = try c.decodeIfPresent(Double.self, forKey: .exponent) ?? exponent
        castShadow = try c.decodeIfPresent(Bool.self, forKey: .castShadow) ?? castShadow
        showIf = try c.decodeIfPresent(SceneCond.self, forKey: .showIf)
    }
}

/// 3D-модель WE: файл .mdl в папке сцены, текстуры её частей, положение в мире.
struct SceneModel: Codable, Equatable {
    var mdl: String
    var textures: [String?] = []            // по частям (материалам) модели: png в папке сцены
    var translucent: [Bool] = []
    var origin: [Double] = [0, 0, 0]
    var angles: [Double] = [0, 0, 0]        // радианы
    var scale: [Double] = [1, 1, 1]
    var color: [Double] = [1, 1, 1]
    var lit: Bool = true                    // освещается источниками сцены
    var roughness: Double = 0.7
    var metallic: Double = 0
    var anim: Int? = nil                    // анимация костей (id из .mdl); nil — первая, если есть
    var rate: Double = 1                    // скорость анимации
    var animate: Bool = true                // false — поза покоя
    var castShadow: Bool = true
    var tints: [[Double]]? = nil            // цвет материала по частям (constantshadervalues.color)
    var cull: [Bool]? = nil                 // по частям: не рисовать грани, обращённые от камеры (cullmode «normal»)

    init(mdl: String) { self.mdl = mdl }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mdl = try c.decode(String.self, forKey: .mdl)
        textures = try c.decodeIfPresent([String?].self, forKey: .textures) ?? []
        translucent = try c.decodeIfPresent([Bool].self, forKey: .translucent) ?? []
        origin = try c.decodeIfPresent([Double].self, forKey: .origin) ?? origin
        angles = try c.decodeIfPresent([Double].self, forKey: .angles) ?? angles
        scale = try c.decodeIfPresent([Double].self, forKey: .scale) ?? scale
        color = try c.decodeIfPresent([Double].self, forKey: .color) ?? color
        lit = try c.decodeIfPresent(Bool.self, forKey: .lit) ?? lit
        roughness = try c.decodeIfPresent(Double.self, forKey: .roughness) ?? roughness
        metallic = try c.decodeIfPresent(Double.self, forKey: .metallic) ?? metallic
        anim = try c.decodeIfPresent(Int.self, forKey: .anim)
        rate = try c.decodeIfPresent(Double.self, forKey: .rate) ?? rate
        animate = try c.decodeIfPresent(Bool.self, forKey: .animate) ?? animate
        castShadow = try c.decodeIfPresent(Bool.self, forKey: .castShadow) ?? castShadow
        tints = try c.decodeIfPresent([[Double]].self, forKey: .tints)
        cull = try c.decodeIfPresent([Bool].self, forKey: .cull)
    }
}
