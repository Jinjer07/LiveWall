import Foundation

/// Эффект автора Wallpaper Engine со своим шейдером (effects/workshop/…). Исходники шейдеров лежат в папке
/// сцены как есть и переводятся в Metal при показе (Engine/WEShaderMSL.swift).
struct SceneShader: Codable, Equatable {
    var name: String
    var fbos: [SceneShaderFBO]? = nil
    var passes: [SceneShaderPass] = []
}

/// Промежуточный буфер эффекта: name — как в effect.json, scale — во сколько раз меньше картинки слоя.
struct SceneShaderFBO: Codable, Equatable {
    var name: String
    var scale: Double = 1
}

struct SceneShaderPass: Codable, Equatable {
    var vert: String                          // файл в папке сцены
    var frag: String
    var combos: [String: Int] = [:]
    var values: [String: [Double]] = [:]      // имя параметра в материале (material, в нижнем регистре) → значение
    var props: [String: String]? = nil        // параметр → свойство обоев, к которому он привязан
    /// Текстуры по слотам: png в папке сцены, «util/…» — встроенная WE, «_fbo:<имя>» — буфер эффекта,
    /// «_rt_…» — буфер сцены WE (заменяется чёрным), nil — по умолчанию (слот 0 — результат прошлого прохода).
    var textures: [String?] = []
    var target: String? = nil                 // рисовать в буфер эффекта, а не дальше по цепочке
}
