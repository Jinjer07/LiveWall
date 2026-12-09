import Foundation

// Классификация содержимого Wallpaper Engine: что это за проект, какие в сцене объекты и эффекты
// и насколько LiveWall умеет их повторить. Конвертер решает по этим таблицам, а не по догадкам
// из имени файла: всё, что не умеем повторить точно, пропускается целиком и попадает в отчёт —
// так слой не «ломается» от эффекта, переведённого неправильно.
//
// Полный перечень и пояснения — docs/wallpaper-engine.md.

/// Насколько точно LiveWall повторяет возможность WE.
enum WESupport: String, Codable {
    case native        // тот же алгоритм, что в шейдере WE
    case approximate   // похожий результат (процедурный шум вместо встроенной текстуры WE и т. п.)
    case noop          // на картинку не влияет (служебное) — пропускаем без потерь
    case unsupported   // не переносится — пропускаем и сообщаем

    var transfers: Bool { self == .native || self == .approximate }
}

// MARK: - Проекты

/// Тип проекта из project.json («type»; у пресетов его нет, зато есть «preset» и «dependency»).
enum WEProjectKind: String {
    case scene, video, web, application, preset, unknown

    static func of(_ j: [String: Any]) -> WEProjectKind {
        if j["preset"] is [String: Any], j["dependency"] != nil { return .preset }
        switch (j["type"] as? String ?? "").lowercased() {
        case "scene": return .scene
        case "video": return .video
        case "web": return .web
        case "application": return .application
        default: return .unknown
        }
    }

    var support: WESupport {
        switch self {
        case .scene, .video, .web, .preset: return .native
        case .application, .unknown: return .unsupported
        }
    }

    /// Почему не поддерживается — для пользователя.
    var reason: String? {
        switch self {
        case .application: return tr("это программа для Windows (.exe) — на Mac её не запустить")
        case .unknown: return tr("неизвестный тип проекта")
        default: return nil
        }
    }
}

// MARK: - Объекты сцены

/// Вид объекта scene.json. У WE нет явного поля «тип»: он определяется по набору ключей и модели.
enum WEObjectKind: String {
    case image            // картинка (models/*.json + материал + текстура)
    case puppet           // персонаж из частей с костями (model.puppet = *.mdl)
    case video            // картинка с видеотекстурой (mp4 внутри .tex)
    case fullscreenLayer  // слой постобработки всего, что под ним (models/util/fullscreenlayer.json)
    case composeLayer     // то же в своей рамке (models/util/composelayer.json)
    case solidLayer       // сплошная заливка (models/util/solidlayer.json)
    case text             // текст (часто часы на SceneScript)
    case particles        // система частиц
    case sound            // музыка / звуки
    case light            // источник света для 3D
    case model            // 3D-модель
    case group            // пустой объект-родитель
    case unknown

    static func of(_ o: [String: Any], model: [String: Any]?) -> WEObjectKind {
        if let img = o["image"] as? String, !img.isEmpty {
            if img.hasPrefix("models/util/") {
                if img.contains("fullscreenlayer") { return .fullscreenLayer }
                if img.contains("composelayer") { return .composeLayer }
                if img.contains("solidlayer") { return .solidLayer }
            }
            if let m = model {
                if (m["puppet"] as? String)?.isEmpty == false { return .puppet }
                if (m["fullscreen"] as? Bool) == true { return .fullscreenLayer }
                if (m["solidlayer"] as? Bool) == true { return .solidLayer }
            }
            return .image
        }
        if (o["particle"] as? String)?.isEmpty == false { return .particles }
        if o["text"] != nil { return .text }
        if o["sound"] != nil { return .sound }
        if o["light"] != nil { return .light }
        if (o["model"] as? String)?.isEmpty == false { return .model }
        return .group
    }

    var support: WESupport {
        switch self {
        case .image, .puppet, .solidLayer, .text, .sound: return .native
        case .particles, .fullscreenLayer, .composeLayer, .video: return .approximate
        case .group: return .noop
        case .light, .model, .unknown: return .unsupported
        }
    }
}

// MARK: - Эффекты

enum WECompat {
    struct EffectInfo { let support: WESupport; let note: String? }

    /// «effects/godrays/effect.json» → «godrays»; «effects/workshop/123/x/effect.json» → «workshop».
    static func effectName(_ file: String) -> String {
        let parts = file.lowercased().split(separator: "/")
        guard parts.count >= 2, parts[0] == "effects" else { return file.lowercased() }
        return String(parts[1])
    }

    /// Все встроенные эффекты WE (их список — в WECatalog) и как LiveWall их повторяет.
    static let effects: [String: EffectInfo] = [
        // Движение по маске — формулы шейдеров WE
        "waterwaves": .init(support: .native, note: nil),
        "shake": .init(support: .native, note: nil),
        "foliagesway": .init(support: .native, note: nil),
        "waterflow": .init(support: .native, note: nil),
        "waterripple": .init(support: .approximate, note: "волны считаются без текстуры нормалей WE"),
        "spin": .init(support: .native, note: nil),
        "swing": .init(support: .native, note: nil),
        "scroll": .init(support: .native, note: nil),
        "transform": .init(support: .native, note: nil),
        "twirl": .init(support: .native, note: nil),
        "skew": .init(support: .native, note: nil),
        "fisheye": .init(support: .native, note: nil),
        "perspective": .init(support: .native, note: nil),
        "iris": .init(support: .native, note: nil),
        "cloudmotion": .init(support: .approximate, note: "процедурный шум вместо perlin_256"),
        "refraction": .init(support: .native, note: nil),
        "depthparallax": .init(support: .approximate, note: "простой режим без трассировки глубины"),
        // Цвет и свет
        "opacity": .init(support: .native, note: nil),
        "tint": .init(support: .native, note: nil),
        "colorkey": .init(support: .native, note: nil),
        "pulse": .init(support: .native, note: nil),
        "chromaticaberration": .init(support: .native, note: nil),
        "edgedetection": .init(support: .native, note: nil),
        "filmgrain": .init(support: .approximate, note: "процедурный шум вместо util/noise"),
        "shine": .init(support: .approximate, note: "лучи собираются за один проход"),
        "godrays": .init(support: .approximate, note: "лучи собираются за один проход"),
        "blur": .init(support: .approximate, note: "размытие по mip-уровням"),
        "blurprecise": .init(support: .approximate, note: "размытие по mip-уровням"),
        "blurradial": .init(support: .approximate, note: "размытие по mip-уровням"),
        "localcontrast": .init(support: .approximate, note: "размытие по mip-уровням"),
        "nitro": .init(support: .approximate, note: "процедурный шум вместо clouds_256"),
        "clouds": .init(support: .approximate, note: "процедурный шум вместо clouds_256"),
        "shimmer": .init(support: .approximate, note: "мягкая полоса вместо градиентной карты WE"),
        "glitter": .init(support: .approximate, note: "процедурный шум вместо perlin_256"),
        "vhs": .init(support: .approximate, note: "процедурный шум вместо util/noise"),
        "watercaustics": .init(support: .approximate, note: "процедурный узор вместо voronoi"),
        "blend": .init(support: .native, note: nil),
        // На неподвижной картинке ничего не меняет
        "motionblur": .init(support: .noop, note: nil),
        // Не переносятся
        "blendgradient": .init(support: .unsupported, note: nil),
        "xray": .init(support: .unsupported, note: nil),
        "reflection": .init(support: .unsupported, note: nil),
        "cursorripple": .init(support: .unsupported, note: nil),
        "fluidsimulation": .init(support: .unsupported, note: nil),
        "fire": .init(support: .unsupported, note: nil),
        "lightshafts": .init(support: .unsupported, note: nil),
        // Эффекты авторов из Мастерской: свой GLSL-шейдер внутри пакета
        "workshop": .init(support: .unsupported, note: "свой шейдер автора"),
    ]

    static func effect(_ name: String) -> EffectInfo {
        effects[name] ?? .init(support: .unsupported, note: nil)
    }
}

// MARK: - Версии

enum WEVersions {
    /// Версия формата сцены WE (scene.json «version»): нет/1 — старые сцены, где параметры эффектов
    /// названы подписями из редактора; 4–5 — нынешние (имена материалов, значения с привязкой «user»).
    /// Конвертер читает оба варианта через WEFxParams, поэтому отдельной ветки на версию не нужно.
    static func scene(_ s: [String: Any]) -> Int { (s["version"] as? NSNumber)?.intValue ?? 0 }

    /// Версия текстуры .tex: TEXB0001…0004 (см. WETexture.parse), спрайт-листы TEXS0002/0003.
    /// Версия куклы .mdl: MDLV0013 (без костей) … MDLV0023, блоки костей MDLS и анимаций MDLA.
}
