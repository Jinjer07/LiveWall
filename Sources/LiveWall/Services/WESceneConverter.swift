import Foundation
import simd
import AppKit
import Compression
import ImageIO
import UniformTypeIdentifiers

// Конвертер сцен Wallpaper Engine (scene.pkg) в сцены LiveWall.
// Достаёт оригинальные картинки из архива, раскладывает их по слоям с параллаксом
// и подбирает похожие эффекты LiveWall. Точной копии нет: шейдеры и «кукольная» анимация WE не переносятся.

// MARK: - Чтение двоичных данных

struct BinReader {
    let data: Data
    var pos: Int = 0
    init(_ d: Data) { data = d }

    var remaining: Int { data.count - pos }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw LWError(tr("неожиданный конец файла")) }
        let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: data.startIndex.distance(to: data.startIndex) + pos, as: UInt32.self) }
        pos += 4
        return UInt32(littleEndian: v)
    }

    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

    mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw LWError(tr("неожиданный конец файла")) }
        let d = data.subdata(in: data.startIndex + pos ..< data.startIndex + pos + n)
        pos += n
        return d
    }

    /// Строка с длиной в начале (uint32 + байты).
    mutating func lenString() throws -> String {
        let n = Int(try u32())
        guard n < 4096 else { throw LWError(tr("повреждённая строка")) }
        return String(decoding: try bytes(n), as: UTF8.self)
    }

    /// Строка до нулевого байта.
    mutating func cString(max: Int = 64) throws -> String {
        var out = Data()
        while remaining > 0, out.count < max {
            let b = data[data.startIndex + pos]; pos += 1
            if b == 0 { break }
            out.append(b)
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - scene.pkg

struct WEPackage {
    let files: [String: Data]

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var r = BinReader(data)
        let magic = try r.lenString()
        guard magic.hasPrefix("PKGV") else { throw LWError(tr("не PKG-архив (%@)", magic)) }
        let count = Int(try r.u32())
        var entries: [(String, Int, Int)] = []
        for _ in 0..<count {
            let name = try r.lenString()
            let off = Int(try r.u32()), len = Int(try r.u32())
            entries.append((name, off, len))
        }
        let base = r.pos
        var files: [String: Data] = [:]
        for (name, off, len) in entries {
            let s = base + off
            guard s >= 0, s + len <= data.count else { continue }
            files[name] = data.subdata(in: s ..< s + len)
        }
        self.files = files
    }

    func json(_ path: String) -> [String: Any]? {
        guard let d = files[path] else { return nil }
        return (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) as? [String: Any]
    }
}

// MARK: - Текстуры .tex

enum WETexture {
    struct Info {
        var format: Int32
        var flags: Int32
        var imgW: Int
        var imgH: Int
        var images: [CGImage]                                   // первый mip каждого изображения
        var frames: [(image: Int, delay: Double, rect: CGRect)] // кадры анимации (спрайт-лист)
        var isAnimated: Bool { frames.count > 1 }      // GIF или спрайт-лист
        var video: Data? = nil                          // видеотекстура: внутри лежит mp4
    }

    /// Видеотекстура WE хранит вместо пикселей обычный mp4-файл (с «ftyp» в начале).
    static func isMP4(_ d: Data) -> Bool {
        d.count > 12 && d.subdata(in: d.startIndex + 4 ..< d.startIndex + 8) == Data("ftyp".utf8)
    }

    /// Декодирует .tex в CGImage (первый кадр, старший mip-уровень).
    /// mask: каналы как есть (RG88 → r, g), для масок и карт направлений эффектов.
    /// Без этого второй канал карты попадал в прозрачность, и «покой» (0.5) превращался в сдвиг.
    static func decode(_ data: Data, mask: Bool = false) throws -> CGImage {
        let info = try parse(data, mask: mask)
        guard !info.images.isEmpty else { throw LWError(tr("это видеотекстура, а не картинка")) }
        if info.isAnimated, let f = info.frames.first, f.image < info.images.count {
            return info.images[f.image].cropping(to: f.rect) ?? info.images[f.image]
        }
        return info.images[0]
    }

    static func parse(_ data: Data, mask: Bool = false) throws -> Info {
        var r = BinReader(data)
        let m1 = try r.cString(), m2 = try r.cString()
        guard m1.hasPrefix("TEXV"), m2.hasPrefix("TEXI") else { throw LWError(tr("не TEX (%@)", m1)) }
        let format = try r.i32()
        let flags = try r.i32()
        _ = try r.i32(); _ = try r.i32()
        let imgW = Int(try r.i32()), imgH = Int(try r.i32())
        _ = try r.u32()

        let container = try r.cString()
        guard container.hasPrefix("TEXB") else { throw LWError(tr("нет блока TEXB")) }
        let ver = Int(container.dropFirst(4)) ?? 1
        let imageCount = Int(try r.i32())
        guard imageCount > 0, imageCount < 512 else { throw LWError(tr("пустая текстура")) }
        var freeImageFormat: Int32 = -1
        if ver >= 3 { freeImageFormat = try r.i32() }
        if ver >= 4 { _ = try r.i32() }

        var images: [CGImage] = []
        var video: Data? = nil
        for _ in 0..<imageCount {
            let mipCount = Int(try r.i32())
            guard mipCount > 0, mipCount < 32 else { throw LWError(tr("нет mip-уровней")) }
            for m in 0..<mipCount {
                let w = Int(try r.i32()), h = Int(try r.i32())
                var payload: Data
                var compressed: Int32 = 0, rawSize = 0
                if ver >= 2 {
                    compressed = try r.i32()
                    rawSize = Int(try r.i32())
                }
                let size = Int(try r.i32())
                payload = try r.bytes(size)
                guard m == 0 else { continue }
                if compressed == 1 { payload = try lz4(payload, rawSize: rawSize) }
                if isMP4(payload) {
                    // Пиксели читать нельзя — это видео; иначе вместо картинки получается шум
                    if video == nil { video = payload }
                    continue
                }
                images.append(try image(payload, format: format, freeImageFormat: freeImageFormat, w: w, h: h, cropW: w, cropH: h, mask: mask))
            }
        }

        var frames: [(Int, Double, CGRect)] = []
        if r.remaining > 8, let magic = try? r.cString(), magic.hasPrefix("TEXS") {
            let sver = Int(magic.dropFirst(4)) ?? 1
            let count = Int(try r.i32())
            if sver >= 3 { _ = try r.i32(); _ = try r.i32() }
            // Числа бывают целыми или float — определяем по битовому шаблону
            func n(_ bits: UInt32) -> Double {
                let f = Float(bitPattern: bits)
                if bits != 0 && abs(f) < 1e-30 { return Double(Int32(bitPattern: bits)) }
                return Double(f)
            }
            for _ in 0..<min(count, 2000) {
                guard r.remaining >= 32 else { break }
                let img = Int(try r.i32())
                let delay = Double(Float(bitPattern: try r.u32()))
                let x = n(try r.u32()), y = n(try r.u32()), w = n(try r.u32())
                let u1 = n(try r.u32()), u2 = n(try r.u32()), h = n(try r.u32())
                let fw = abs(w) > 0 ? abs(w) : abs(u1), fh = abs(h) > 0 ? abs(h) : abs(u2)
                frames.append((img, delay > 0 && delay < 10 ? delay : 0.1,
                               CGRect(x: min(x, x + w), y: min(y, y + h), width: max(1, fw), height: max(1, fh))))
            }
        }
        // Обычная текстура: отрезаем выравнивание до степени двойки
        if frames.count <= 1 {
            images = images.map { img in
                let cw = imgW > 0 ? min(imgW, img.width) : img.width, ch = imgH > 0 ? min(imgH, img.height) : img.height
                return (cw == img.width && ch == img.height) ? img : (img.cropping(to: CGRect(x: 0, y: 0, width: cw, height: ch)) ?? img)
            }
        }
        if images.isEmpty && video == nil { throw LWError(tr("пустая текстура")) }
        return Info(format: format, flags: flags, imgW: imgW, imgH: imgH, images: images,
                    frames: frames.map { (image: $0.0, delay: $0.1, rect: $0.2) }, video: video)
    }

    private static func image(_ payload: Data, format: Int32, freeImageFormat: Int32, w: Int, h: Int, cropW: Int, cropH: Int, mask: Bool = false) throws -> CGImage {
        // Вложенный файл изображения (JPG/PNG/…)
        if freeImageFormat != -1, let src = CGImageSourceCreateWithData(payload as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return img
        }
        var rgba: [UInt8]
        switch format {
        case 0: rgba = [UInt8](payload)
        case 4: rgba = DXT.decode(payload, w: w, h: h, kind: 5)
        case 6: rgba = DXT.decode(payload, w: w, h: h, kind: 3)
        case 7: rgba = DXT.decode(payload, w: w, h: h, kind: 1)
        case 8:
            rgba = [UInt8](repeating: 0, count: w * h * 4)
            payload.withUnsafeBytes { p in
                for i in 0..<min(w * h, p.count / 2) {
                    let g = p[i * 2], a = p[i * 2 + 1]
                    if mask { rgba[i * 4] = g; rgba[i * 4 + 1] = a; rgba[i * 4 + 2] = 0; rgba[i * 4 + 3] = 255 }
                    else { rgba[i * 4] = g; rgba[i * 4 + 1] = g; rgba[i * 4 + 2] = g; rgba[i * 4 + 3] = a }
                }
            }
        case 9:
            rgba = [UInt8](repeating: 255, count: w * h * 4)
            payload.withUnsafeBytes { p in
                for i in 0..<min(w * h, p.count) { let g = p[i]; rgba[i * 4] = g; rgba[i * 4 + 1] = g; rgba[i * 4 + 2] = g }
            }
        default:
            throw LWError(tr("неизвестный формат текстуры %@", format))
        }
        guard rgba.count >= w * h * 4 else { throw LWError(tr("мало данных текстуры")) }
        if mask { for i in 0..<(w * h) { rgba[i * 4 + 3] = 255 } }   // маске прозрачность не нужна — только каналы
        let cw = max(1, min(cropW > 0 ? cropW : w, w)), ch = max(1, min(cropH > 0 ? cropH : h, h))
        return try makeImage(rgba, w: w, h: h, cropW: cw, cropH: ch)
    }

    /// Собирает анимированный GIF из кадров спрайт-листа.
    static func writeGIF(_ info: Info, to url: URL, maxSide: Int = 1920) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, info.frames.count, nil) else {
            throw LWError(tr("не удалось создать GIF"))
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for f in info.frames where f.image < info.images.count {
            guard let frame = info.images[f.image].cropping(to: f.rect) else { continue }
            CGImageDestinationAddImage(dest, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: f.delay]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw LWError(tr("не удалось записать GIF")) }
    }

    static func makeImage(_ rgba: [UInt8], w: Int, h: Int, cropW: Int, cropH: Int) throws -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let full = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                 space: cs, bitmapInfo: info, provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { throw LWError(tr("не удалось собрать изображение")) }
        if cropW == w && cropH == h { return full }
        return full.cropping(to: CGRect(x: 0, y: 0, width: cropW, height: cropH)) ?? full
    }

    static func lz4(_ src: Data, rawSize: Int) throws -> Data {
        guard rawSize > 0 else { return src }
        var dst = Data(count: rawSize)
        let n = dst.withUnsafeMutableBytes { d in
            src.withUnsafeBytes { s in
                compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, rawSize,
                                          s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        if n == rawSize { return dst }
        return try lz4Manual(src, rawSize: rawSize)
    }

    /// Ручная распаковка LZ4-блока (на случай, если системная отказалась).
    static func lz4Manual(_ src: Data, rawSize: Int) throws -> Data {
        let s = [UInt8](src)
        var out = [UInt8](); out.reserveCapacity(rawSize)
        var i = 0
        while i < s.count {
            let token = Int(s[i]); i += 1
            var lit = token >> 4
            if lit == 15 { while i < s.count { let b = Int(s[i]); i += 1; lit += b; if b != 255 { break } } }
            guard i + lit <= s.count else { throw LWError(tr("повреждённые данные LZ4")) }
            out.append(contentsOf: s[i ..< i + lit]); i += lit
            if i >= s.count { break }
            guard i + 1 < s.count else { break }
            let off = Int(s[i]) | Int(s[i + 1]) << 8; i += 2
            var ml = token & 15
            if ml == 15 { while i < s.count { let b = Int(s[i]); i += 1; ml += b; if b != 255 { break } } }
            ml += 4
            guard off > 0, off <= out.count else { throw LWError(tr("повреждённые данные LZ4")) }
            let start = out.count - off
            for k in 0..<ml { out.append(out[start + k]) }
        }
        return Data(out)
    }
}

// MARK: - DXT1/3/5

enum DXT {
    static func decode(_ data: Data, w: Int, h: Int, kind: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let b = [UInt8](data)
        let blockSize = kind == 1 ? 8 : 16
        let bw = (w + 3) / 4, bh = (h + 3) / 4
        var off = 0
        for by in 0..<bh {
            for bx in 0..<bw {
                guard off + blockSize <= b.count else { return out }
                var alpha = [UInt8](repeating: 255, count: 16)
                var co = off
                if kind == 3 {
                    for i in 0..<8 {
                        let v = b[off + i]
                        alpha[i * 2] = (v & 0x0F) * 17
                        alpha[i * 2 + 1] = (v >> 4) * 17
                    }
                    co = off + 8
                } else if kind == 5 {
                    let a0 = Int(b[off]), a1 = Int(b[off + 1])
                    var bits: UInt64 = 0
                    for i in 0..<6 { bits |= UInt64(b[off + 2 + i]) << (8 * UInt64(i)) }
                    var pal = [Int](repeating: 0, count: 8)
                    pal[0] = a0; pal[1] = a1
                    if a0 > a1 { for i in 1...6 { pal[i + 1] = ((7 - i) * a0 + i * a1) / 7 } }
                    else { for i in 1...4 { pal[i + 1] = ((5 - i) * a0 + i * a1) / 5 }; pal[6] = 0; pal[7] = 255 }
                    for i in 0..<16 { alpha[i] = UInt8(pal[Int((bits >> (3 * UInt64(i))) & 7)]) }
                    co = off + 8
                }
                let c0 = Int(b[co]) | Int(b[co + 1]) << 8, c1 = Int(b[co + 2]) | Int(b[co + 3]) << 8
                func rgb(_ c: Int) -> (Int, Int, Int) {
                    ((c >> 11 & 31) * 255 / 31, (c >> 5 & 63) * 255 / 63, (c & 31) * 255 / 31)
                }
                let p0 = rgb(c0), p1 = rgb(c1)
                var pal: [(Int, Int, Int, Int)] = [(p0.0, p0.1, p0.2, 255), (p1.0, p1.1, p1.2, 255)]
                if c0 > c1 || kind != 1 {
                    pal.append(((2 * p0.0 + p1.0) / 3, (2 * p0.1 + p1.1) / 3, (2 * p0.2 + p1.2) / 3, 255))
                    pal.append(((p0.0 + 2 * p1.0) / 3, (p0.1 + 2 * p1.1) / 3, (p0.2 + 2 * p1.2) / 3, 255))
                } else {
                    pal.append(((p0.0 + p1.0) / 2, (p0.1 + p1.1) / 2, (p0.2 + p1.2) / 2, 255))
                    pal.append((0, 0, 0, 0))
                }
                let idx = UInt32(b[co + 4]) | UInt32(b[co + 5]) << 8 | UInt32(b[co + 6]) << 16 | UInt32(b[co + 7]) << 24
                for py in 0..<4 {
                    for px in 0..<4 {
                        let x = bx * 4 + px, y = by * 4 + py
                        guard x < w, y < h else { continue }
                        let k = py * 4 + px
                        let c = pal[Int((idx >> (2 * UInt32(k))) & 3)]
                        let o = (y * w + x) * 4
                        out[o] = UInt8(c.0); out[o + 1] = UInt8(c.1); out[o + 2] = UInt8(c.2)
                        out[o + 3] = kind == 1 ? UInt8(c.3) : alpha[k]
                    }
                }
                off += blockSize
            }
        }
        return out
    }
}

// MARK: - Сцена WE → сцена LiveWall

enum WESceneConverter {
    struct Result {
        var doc: SceneDoc
        var images: [String: CGImage]          // имя файла → картинка
        var animated: [String: WETexture.Info] // GIF-слои
        var backgroundVideo: (file: String, data: Data)? = nil  // фон сцены — видео
        var notes: [String]                    // что не удалось перенести
        var files: [String: Data] = [:]        // маски эффектов (.fxm)
    }

    /// Версия конвертера. Сцены, сделанные старой версией, пересобираются из Мастерской (см. upgradeScenes).
    static let version = 10

    /// Источник файлов: scene.pkg или распакованная папка проекта.
    struct Source {
        let pkg: WEPackage?
        let folder: URL
        func data(_ path: String) -> Data? {
            if let d = pkg?.files[path] { return d }
            return try? Data(contentsOf: folder.appendingPathComponent(path))
        }
        func json(_ path: String) -> [String: Any]? {
            guard let d = data(path) else { return nil }
            return (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) as? [String: Any]
        }
    }

    static func canConvert(folder: URL) -> Bool {
        let fm = FileManager.default
        let (pkg, scene) = files(in: folder)
        return fm.fileExists(atPath: pkg.path) || fm.fileExists(atPath: folder.appendingPathComponent(scene).path)
    }

    // Значение может быть «как есть» или {"value": …, "user": …}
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
    private static func num(_ v: Any?) -> Double? { vec(v).first }
    private static func bool(_ v: Any?) -> Bool? {
        let x = val(v)
        if let b = x as? Bool { return b }
        if let n = x as? NSNumber { return n.boolValue }
        return nil
    }
    private static func hex(_ c: [Double]) -> String {
        guard c.count >= 3 else { return "#ffffff" }
        func h(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", h(c[0]), h(c[1]), h(c[2]))
    }

    /// {"user": "имя"} или {"user": {"name": "имя", "condition": "4"}} → условие видимости.
    static func cond(_ v: Any?) -> SceneCond? {
        guard let d = v as? [String: Any], let u = d["user"] else { return nil }
        if let s = u as? String, !s.isEmpty { return SceneCond(prop: s) }
        if let ud = u as? [String: Any], let n = ud["name"] as? String {
            let c = ud["condition"]
            return SceneCond(prop: n, equals: (c as? String) ?? (c as? NSNumber)?.stringValue)
        }
        return nil
    }
    /// {"user": "имя", "value": …} → имя свойства обоев, к которому привязано значение.
    static func userProp(_ v: Any?) -> String? {
        guard let d = v as? [String: Any] else { return nil }
        return d["user"] as? String
    }
    /// Скрипты SceneScript объекта: {"script": "…", "scriptproperties": {…}, "value": …} у свойства.
    static func scriptsOf(_ obj: [String: Any]) -> [SceneScriptSrc] {
        var out: [SceneScriptSrc] = []
        for key in ["alpha", "visible", "text", "origin", "scale", "angles", "color"] {
            guard let d = obj[key] as? [String: Any], let src = d["script"] as? String, !src.isEmpty else { continue }
            var props: String? = nil
            if let sp = d["scriptproperties"], JSONSerialization.isValidJSONObject(sp),
               let data = try? JSONSerialization.data(withJSONObject: sp) { props = String(data: data, encoding: .utf8) }
            out.append(SceneScriptSrc(key: key, src: src, props: props))
        }
        return out
    }

    static func files(in folder: URL) -> (pkg: URL, scene: String) {
        let project = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("project.json")))) as? [String: Any]
        let scene = project?["file"] as? String ?? "scene.json"
        let base = (scene as NSString).deletingPathExtension
        return (folder.appendingPathComponent(base + ".pkg"), scene)
    }

    static func convert(folder: URL) throws -> Result {
        let (pkgURL, sceneFile) = files(in: folder)
        let pkg = FileManager.default.fileExists(atPath: pkgURL.path) ? try WEPackage(url: pkgURL) : nil
        let src = Source(pkg: pkg, folder: folder)
        guard let scene = src.json(sceneFile) else { throw LWError(tr("в сцене нет scene.json")) }

        var notes: [String] = []
        var images: [String: CGImage] = [:]
        var animated: [String: WETexture.Info] = [:]
        var backgroundVideo: (file: String, data: Data)? = nil
        let general = scene["general"] as? [String: Any] ?? [:]
        var W = 1920.0, H = 1080.0
        if let ortho = general["orthogonalprojection"] as? [String: Any] {
            if let w = num(ortho["width"]), let h = num(ortho["height"]), w > 0, h > 0 { W = w; H = h }
        }
        var doc = SceneDoc()
        doc.weConv = version
        if let pj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("project.json")))) as? [String: Any],
           let props = (pj["general"] as? [String: Any])?["properties"] as? [String: Any] {
            var d: [String: PropertyValue] = [:]
            for (k, v) in props {
                guard let v = (v as? [String: Any])?["value"] else { continue }
                if let b = v as? Bool, CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { d[k] = .bool(b) }
                else if let n = v as? NSNumber { d[k] = .number(n.doubleValue) }
                else if let s = v as? String { d[k] = .string(s) }
            }
            if !d.isEmpty { doc.propDefaults = d }
        }
        var extraFiles: [String: Data] = [:]
        // Маски лежат в materials/masks/; бывает, что эффект ссылается на чужую маску без папки
        let loadTex: WEEffects.TexLoader = { name in
            (src.data("materials/\(name).tex") ?? src.data("materials/masks/\(name).tex")).flatMap { try? WETexture.decode($0, mask: true) }
        }
        doc.width = W; doc.height = H
        doc.background = hex(vec(general["clearcolor"]).isEmpty ? [0, 0, 0] : vec(general["clearcolor"]))
        var autoSize = (general["orthogonalprojection"] as? [String: Any])?["auto"] as? Bool ?? false
        if general["orthogonalprojection"] == nil { autoSize = true }
        let parallaxOn = bool(general["cameraparallax"]) ?? false
        let parallaxAmount = num(general["cameraparallaxamount"]) ?? 0.5

        let objects = resolveParents(scene["objects"] as? [[String: Any]] ?? [])
        let referenced = referencedLayers(objects, src: src)
        var texIndex = 0
        var particleTex: [String: (file: String?, builtin: String?, frames: [[Double]]?, ratio: Double)] = [:]
        var sounds: [SceneSound] = []
        var lights: [SceneLight] = []
        var modelCount = 0
        var modelCache: [String: WEModel3DImport.Out] = [:]   // одна сетка на несколько объектов — один файл
        for obj in objects {
            // Видимость: «visible»: false — объект выключен; {"user": …} — зависит от свойства обоев
            let showIf = cond(obj["visible"])
            // Скрытый слой, картинку которого берут другие объекты, остаётся источником: рисуется только в свою текстуру
            let wid = (obj["id"] as? NSNumber)?.intValue
            let isRef = wid.map { referenced.contains($0) } ?? false
            let asSource = showIf == nil && bool(obj["visible"]) == false && isRef
            if showIf == nil && bool(obj["visible"]) == false && !asSource { continue }
            let layersBefore = doc.layers.count
            defer {
                if isRef, let wid {
                    for i in layersBefore..<doc.layers.count {
                        doc.layers[i].weId = wid
                        if asSource { doc.layers[i].source = true }
                    }
                }
            }
            let name = (obj["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Layer"
            let kind = WEObjectKind.of(obj, model: (obj["image"] as? String).flatMap { src.json($0) })
            let scripts = scriptsOf(obj)
            let alphaProp = userProp(obj["alpha"]), colorProp = userProp(obj["color"])
            func bindings(_ l: inout SceneLayer) {
                l.showIf = showIf
                if !scripts.isEmpty { l.scripts = scripts }
                l.alphaProp = alphaProp; l.colorProp = colorProp
            }
            switch kind.support {
            case .unsupported:
                notes.append(tr("объект «%@» (%@) не переносится", name, kind.rawValue)); continue
            case .noop: continue
            default: break
            }
            // Звук: файлы копируются в папку сцены, громкость может быть привязана к свойству обоев
            if kind == .sound {
                let files = (obj["sound"] as? [Any] ?? [obj["sound"] as Any]).compactMap { $0 as? String }
                var copied: [String] = []
                for f in files {
                    guard let d = src.data(f) else { continue }
                    let fn = String(format: "sound-%02d-", sounds.count + 1) + (f as NSString).lastPathComponent
                    extraFiles[fn] = d; copied.append(fn)
                }
                if !copied.isEmpty {
                    let mode = (obj["playbackmode"] as? String ?? "loop").lowercased()
                    sounds.append(SceneSound(files: copied, volume: num(obj["volume"]) ?? 1,
                                             mode: mode == "random" ? "random" : (mode == "single" ? "single" : "loop"),
                                             volumeProp: userProp(obj["volume"]), showIf: showIf))
                } else {
                    notes.append(tr("звук «%@» пропущен", name))
                }
                continue
            }
            let origin = vec(obj["origin"])
            let scale = vec(obj["scale"])
            let angles = vec(obj["angles"])
            let depth = vec(obj["parallaxDepth"]).first ?? 0
            let x = (origin.count > 0 ? origin[0] : W / 2) / W
            let y = 1 - (origin.count > 1 ? origin[1] : H / 2) / H
            var parallax = parallaxOn ? min(2, depth * parallaxAmount * 2) : 0

            // Источник света: точка, конус или направленный; светит на 3D-модели и слои с картой нормалей
            if kind == .light {
                var li = SceneLight()
                let t = (val(obj["light"]) as? String ?? "point").lowercased()
                li.kind = t.contains("spot") ? "spot" : (t.contains("direction") ? "directional" : "point")
                li.origin = [origin.count > 0 ? origin[0] : W / 2, origin.count > 1 ? origin[1] : H / 2, origin.count > 2 ? origin[2] : 0]
                li.direction = WEModel3DImport.direction(angles)
                let c = vec(obj["color"])
                if c.count >= 3 { li.color = Array(c.prefix(3)) }
                li.intensity = num(obj["intensity"]) ?? 1
                li.radius = num(obj["radius"]) ?? 1000
                // Углы конуса в WE — в градусах (половина раскрыва)
                func cone(_ v: Double?) -> Double? { v.map { $0 > 1.6 ? $0 * .pi / 180 : $0 } }
                li.inner = cone(num(obj["innercone"])) ?? li.inner
                li.outer = max(li.inner + 0.01, cone(num(obj["outercone"])) ?? li.outer)
                li.exponent = num(obj["exponent"]) ?? num(obj["attenuation"]) ?? 1
                li.castShadow = bool(obj["castshadow"]) ?? false
                li.showIf = showIf
                lights.append(li)
                continue
            }
            // 3D-модель: сетка .mdl и текстуры её частей; рисуется в слой размером со сцену
            if kind == .model, let mp = val(obj["model"]) as? String {
                var imp = modelCache[mp]
                if imp == nil {
                    modelCount += 1
                    imp = WEModel3DImport.convert(path: mp, src: src, index: modelCount, images: &images)
                    if let imp { modelCache[mp] = imp }
                }
                guard let imp else { notes.append(tr("3D-модель «%@» не удалось прочитать", name)); continue }
                var sm = imp.model
                sm.origin = [origin.count > 0 ? origin[0] : W / 2, origin.count > 1 ? origin[1] : H / 2, origin.count > 2 ? origin[2] : 0]
                sm.angles = angles.count >= 3 ? Array(angles.prefix(3)) : [0, 0, 0]
                sm.scale = scale.count >= 3 ? Array(scale.prefix(3)) : [scale.first ?? 1, scale.first ?? 1, scale.first ?? 1]
                let c = vec(obj["color"])
                if c.count >= 3 { sm.color = Array(c.prefix(3)) }
                // Анимация костей: первый видимый слой анимации (как у персонажей); все скрыты — поза покоя
                if let layers = obj["animationlayers"] as? [[String: Any]], !layers.isEmpty {
                    if let al = layers.first(where: { bool($0["visible"]) != false }) {
                        sm.anim = (al["animation"] as? NSNumber)?.intValue
                        sm.rate = (al["rate"] as? NSNumber)?.doubleValue ?? 1
                    } else { sm.animate = false }
                }
                sm.castShadow = bool(obj["castshadow"]) ?? true
                extraFiles[sm.mdl] = imp.data
                var l = SceneLayer(name: name, kind: .image)
                l.model = sm
                l.x = 0.5; l.y = 0.5; l.width = W; l.height = H
                l.opacity = num(obj["alpha"]) ?? 1
                l.parallax = parallax
                bindings(&l)
                if !(obj["effects"] as? [[String: Any]] ?? []).isEmpty { notes.append(tr("эффекты 3D-модели «%@» не переносятся", name)) }
                notes += imp.notes
                doc.layers.append(l)
                continue
            }

            // Частицы: система WE как есть (рисует Metal); пресет LiveWall — запасной вид для редактора и WebKit
            if let particlePath = obj["particle"] as? String {
                var (l, _) = particleLayer(name: name, path: particlePath, json: src.json(particlePath))
                l.pCount = min(l.pCount, 120)
                if var sp = WEParticleImport.spec(path: particlePath, src: src, images: &images, texCache: &particleTex) {
                    sp.origin = [origin.count > 0 ? origin[0] : W / 2, origin.count > 1 ? origin[1] : H / 2]
                    sp.scale = [scale.count > 0 ? scale[0] : 1, scale.count > 1 ? scale[1] : (scale.first ?? 1)]
                    sp.angle = angles.count > 2 ? angles[2] : 0
                    if let o = obj["instanceoverride"] as? [String: Any] {
                        for k in ["rate", "count", "size", "speed", "lifetime", "alpha"] {
                            if let v = WEParticleImport.num(o[k]) { sp.ovr[k] = v }
                        }
                        if (o["colorn"] != nil), WEParticleImport.vec(o["colorn"]).count >= 3 { sp.ovrColor = WEParticleImport.vec(o["colorn"]) }
                        else if WEParticleImport.vec(o["color"]).count >= 3 { sp.ovrColor = WEParticleImport.vec(o["color"]).map { $0 / 255 } }
                    }
                    l.weParticle = sp
                }
                l.x = x; l.y = y
                l.parallax = parallax
                bindings(&l)
                doc.layers.append(l)
                continue
            }

            // Текст (в WE часто это часы на скрипте)
            if let t = obj["text"] {
                let td = t as? [String: Any]
                let script = (td?["script"] as? String ?? "").lowercased()
                let value = (val(t) as? String) ?? ""
                var l = SceneLayer(name: name, kind: .text)
                if script.contains("gethours") || script.contains("date") || name.lowercased().contains("clock") || name.lowercased().contains("time") {
                    l.text = script.contains("getseconds") ? "{time:s}" : "{time}"
                } else if script.contains("weekday") || name.lowercased().contains("date") {
                    l.text = "{weekday}, {date}"
                } else {
                    l.text = value.isEmpty ? name : value
                }
                let sz = vec(obj["size"])
                let sc = scale.count >= 2 ? (scale[0] + scale[1]) / 2 : (scale.first ?? 1)
                // Высота рамки текста годится как размер шрифта, только когда рамка однострочная
                // (шире, чем выше). У вертикальных рамок («D a y» 195×739, «Date» 411×5300) высота —
                // это длина всех строк, и шрифт получался в разы больше сцены. Для них берём pointsize.
                let boxIsSingleLine = sz.count >= 2 && sz[1] > 0 && sz[0] / sz[1] >= 1.5
                let fromPoint = (num(obj["pointsize"]) ?? 32) * 2 * sc
                let raw = boxIsSingleLine ? sz[1] * sc * 0.62 : fromPoint
                l.fontSize = min(max(raw, 10), min(600, H * 0.3))   // 10…600 — диапазон ползунка в редакторе
                l.fontWeight = "500"
                let c = vec(obj["color"])
                l.textColor = hex(c.isEmpty ? [1, 1, 1] : c)
                l.opacity = num(obj["alpha"]) ?? 1
                l.x = x; l.y = y
                l.parallax = parallax
                bindings(&l)
                doc.layers.append(l)
                continue
            }

            // Картинки
            guard let modelPath = obj["image"] as? String else {
                if obj["sound"] != nil { notes.append(tr("звук «%@» пропущен", name)) }
                continue
            }
            // Служебные слои WE: сплошная заливка; слой постобработки — эффекты ко всему, что под ним
            if kind == .solidLayer || (modelPath.hasPrefix("models/util/") && kind != .fullscreenLayer && kind != .composeLayer) {
                var l = SceneLayer(name: name, kind: .color)
                let c = vec(obj["color"])
                l.tint = hex(c.isEmpty ? [0, 0, 0] : c)
                l.x = x; l.y = y; l.opacity = num(obj["alpha"]) ?? 1
                let sz = vec(obj["size"])
                l.width = (sz.count >= 2 ? sz[0] : W) * (scale.first ?? 1)
                l.height = (sz.count >= 2 ? sz[1] : H) * (scale.count > 1 ? scale[1] : 1)
                bindings(&l)
                doc.layers.append(l)
                continue
            }
            if kind == .fullscreenLayer || kind == .composeLayer {
                let effects = obj["effects"] as? [[String: Any]] ?? []
                guard !effects.isEmpty else { continue }       // пустой разделитель
                var l = SceneLayer(name: name, kind: .image)
                l.post = true
                if kind == .fullscreenLayer {
                    l.x = 0.5; l.y = 0.5; l.width = W; l.height = H
                } else {
                    let sz = vec(obj["size"])
                    l.x = x; l.y = y
                    l.width = (sz.count >= 2 ? sz[0] : W) * (scale.first ?? 1)
                    l.height = (sz.count >= 2 ? sz[1] : H) * (scale.count > 1 ? scale[1] : 1)
                }
                l.opacity = num(obj["alpha"]) ?? 1
                texIndex += 1
                let file = String(format: "layer-%02d.post", texIndex)
                let fx = WEEffects.convert(effects, layerFile: file, texAspect: l.width / max(1, l.height), load: loadTex)
                for (k, v) in fx.files { extraFiles[k] = v }
                notes += fx.notes
                let sh = WEShaderImport.convert(effects, src: src, files: &extraFiles, images: &images)
                notes += sh.notes
                reportEffects(effects.enumerated().filter { !fx.handled.contains($0.offset) && !sh.handled.contains($0.offset) }.map(\.element), notes: &notes)
                guard !fx.fx.isEmpty || !sh.shaders.isEmpty else { continue }
                if !fx.fx.isEmpty { l.fx = fx.fx }
                if !sh.shaders.isEmpty { l.shaders = sh.shaders }
                bindings(&l)
                doc.layers.append(l)
                continue
            }
            guard let model = src.json(modelPath) else { notes.append(tr("нет модели %@", modelPath)); continue }
            let puppetPath = model["puppet"] as? String
            guard let matPath = model["material"] as? String, let mat = src.json(matPath),
                  let pass = (mat["passes"] as? [[String: Any]])?.first,
                  let texName = (pass["textures"] as? [Any])?.first as? String else {
                notes.append(tr("нет материала у «%@»", name)); continue
            }
            let alpha = num(obj["alpha"]) ?? 1
            let color = vec(obj["color"])
            let sizeV = vec(obj["size"])

            // Встроенная белая текстура WE → цветная заливка
            guard let texData = src.data("materials/\(texName).tex") else {
                if texName.contains("white") || texName.hasPrefix("util/") {
                    var l = SceneLayer(name: name, kind: .color)
                    l.tint = hex(color.isEmpty ? [1, 1, 1] : color)
                    l.x = x; l.y = y; l.opacity = alpha
                    l.width = (sizeV.count >= 2 ? sizeV[0] : W) * (scale.first ?? 1)
                    l.height = (sizeV.count >= 2 ? sizeV[1] : H) * (scale.count > 1 ? scale[1] : 1)
                    l.parallax = parallax
                    doc.layers.append(l)
                } else {
                    notes.append(tr("встроенная текстура «%@» недоступна", texName))
                }
                continue
            }
            let img: CGImage
            var puppet: (mdl: Data, atlas: CGImage, anim: Int?, rate: Double, w: Int, h: Int)? = nil
            do {
                let info = try WETexture.parse(texData)
                if let mp4 = info.video {
                    // Видео на весь экран (обычно первый слой) — это фон: сцена станет видеообоями.
                    // Видеослои поменьше сцена LiveWall показать не может — пропускаем.
                    let dispW = (sizeV.count >= 2 && sizeV[0] > 0 ? sizeV[0] : Double(info.imgW)) * (scale.first ?? 1)
                    if backgroundVideo == nil && (doc.layers.allSatisfy { $0.kind != .image }) && dispW >= W * 0.9 {
                        backgroundVideo = ("background.mp4", mp4)
                    } else {
                        notes.append(tr("видеослой «%@» не переносится", name))
                    }
                    continue
                }
                if info.isAnimated && info.flags & 4 != 0 {
                    texIndex += 1
                    let gif = String(format: "layer-%02d.gif", texIndex)
                    animated[gif] = info
                    notes.append(tr("анимированный слой «%@» сохранён как GIF", name))
                }
                var decoded = try WETexture.decode(texData)
                // Персонаж из частей: собираем его по сетке модели, иначе на экране атлас из отдельных голов и рук
                if let pp = puppetPath {
                    let w = Int((sizeV.count >= 2 && sizeV[0] > 0 ? sizeV[0] : Double(decoded.width)).rounded())
                    let h = Int((sizeV.count >= 2 && sizeV[1] > 0 ? sizeV[1] : Double(decoded.height)).rounded())
                    let animLayer = (obj["animationlayers"] as? [[String: Any]])?.first { bool($0["visible"]) != false }
                    let animID = (animLayer?["animation"] as? NSNumber)?.intValue
                    if let md = src.data(pp), let mesh = WEPuppet.parse(md),
                       let baked = WEPuppet.bake(mesh, anim: animID, atlas: decoded, width: w, height: h) {
                        // Без костей сетка неподвижна — хватает собранной картинки
                        if !mesh.bones.isEmpty { puppet = (md, decoded, animID, (animLayer?["rate"] as? NSNumber)?.doubleValue ?? 1, w, h) }
                        decoded = baked
                    } else {
                        notes.append(tr("не удалось собрать персонажа «%@» из частей", name))
                        continue
                    }
                }
                img = decoded
            } catch {
                notes.append(tr("текстура «%@»: %@", texName, error.localizedDescription)); continue
            }
            texIndex += 1
            let file = String(format: "layer-%02d.png", texIndex)
            images[file] = img

            var resized = false
            if autoSize && doc.layers.isEmpty {
                W = Double(img.width); H = Double(img.height)
                doc.width = W; doc.height = H
                resized = true
            }
            var l = SceneLayer(name: name, kind: .image)
            l.file = file
            l.x = x; l.y = y
            // Размер сцены только что взят из этой картинки: положение считаем заново от нового размера
            if resized {
                l.x = (origin.count > 0 ? origin[0] : W / 2) / W
                l.y = 1 - (origin.count > 1 ? origin[1] : H / 2) / H
            }
            l.opacity = alpha
            if !color.isEmpty && color != [1, 1, 1] { l.tint = hex(color) }
            let dispW = (sizeV.count >= 2 && sizeV[0] > 0 ? sizeV[0] : Double(img.width)) * (scale.first ?? 1)
            l.scale = dispW / Double(img.width)
            if let z = angles.count > 2 ? angles[2] : nil, z != 0 {
                l.rotation = abs(z) <= 2 * .pi ? -z * 180 / .pi : -z
            }
            // Фон (первый слой на весь экран) — без параллакса, но чуть крупнее, чтобы не было краёв
            if doc.layers.isEmpty && dispW >= W * 0.95 { parallax = parallaxOn ? max(parallax, 0.15) : 0 }
            l.parallax = parallax
            // Режим смешивания слоя WE (colorBlendMode — те же 0…32, что у эффектов) и материала
            let bm = Int(num(obj["colorBlendMode"]) ?? 0)
            switch bm {
            case 0: if (pass["blending"] as? String) == "additive" { l.blend = "add" }
            case 2: l.blend = "multiply"
            case 7: l.blend = "screen"
            case 9, 31: l.blend = "add"
            default: l.weBlend = bm      // остальные — точной формулой WE поверх того, что уже нарисовано
            }
            // Световые слои-спрайты (капли, блики) — мягкие края, чтобы не было видно прямоугольников
            if (l.blend == "add" || l.blend == "screen") && dispW < W * 0.9 { l.feather = 0.25 }
            // Персонаж с костями: атлас и сетка — для анимации на Metal; собранный кадр в layer-NN.png — запасной
            if let pz = puppet {
                let base = file.replacingOccurrences(of: ".png", with: "")
                images[base + "-atlas.png"] = pz.atlas
                extraFiles[base + ".mdl"] = pz.mdl
                l.puppet = base + ".mdl"; l.puppetAtlas = base + "-atlas.png"
                l.puppetAnim = pz.anim; l.puppetRate = pz.rate
                l.width = Double(pz.w); l.height = Double(pz.h)
            }
            // Освещение слоя: LIGHTING в материале и карта нормалей вторым слотом
            if num((pass["combos"] as? [String: Any])?["LIGHTING"]) == 1,
               let nn = (pass["textures"] as? [Any]).flatMap({ $0.count > 1 ? $0[1] as? String : nil }),
               let nd = src.data("materials/\(nn).tex"), let nimg = try? WETexture.decode(nd, mask: true) {
                let nf = file.replacingOccurrences(of: ".png", with: "-normal.png")
                images[nf] = nimg
                l.normalMap = nf
            }
            bindings(&l)
            let effects = obj["effects"] as? [[String: Any]] ?? []
            let fx = WEEffects.convert(effects, layerFile: file, texAspect: Double(img.width) / Double(max(1, img.height)), load: loadTex)
            if !fx.fx.isEmpty { l.fx = fx.fx }
            for (k, v) in fx.files { extraFiles[k] = v }
            notes += fx.notes
            let sh = WEShaderImport.convert(effects, src: src, files: &extraFiles, images: &images)
            if !sh.shaders.isEmpty { l.shaders = sh.shaders }
            notes += sh.notes
            reportEffects(effects.enumerated().filter { !fx.handled.contains($0.offset) && !sh.handled.contains($0.offset) }.map(\.element), notes: &notes)
            doc.layers.append(l)
        }
        if !sounds.isEmpty { doc.sounds = sounds }
        // Ссылки на картинки слоёв, которые не перенеслись (видео, приложение): без них, с заметкой
        let carried = Set(doc.layers.compactMap { $0.weId })
        func missing(_ spec: String?) -> Int? {
            guard let spec, spec.hasPrefix("_rt_imageLayerComposite_"), let id = MetalSceneRenderer.compositeId(spec) else { return nil }
            return carried.contains(id) ? nil : id
        }
        for i in doc.layers.indices {
            if var m = doc.layers[i].model {
                for k in m.textures.indices { if let id = missing(m.textures[k]) {
                    m.textures[k] = nil; notes.append(tr("картинка слоя %@ для 3D-модели не переносится", String(id)))
                } }
                doc.layers[i].model = m
            }
            if let fx = doc.layers[i].fx {
                let kept = fx.filter { f in
                    guard let id = missing(f.mask) else { return true }
                    notes.append(tr("эффект «%@» смешивает с другим слоем — не переносится", f.type)); _ = id; return false
                }
                doc.layers[i].fx = kept.isEmpty ? nil : kept
            }
        }
        // Камера и свет нужны 3D-моделям и освещённым слоям
        let needsLight = modelCount > 0 || doc.layers.contains { $0.normalMap != nil }
        if !lights.isEmpty && needsLight { doc.lights = lights }
        if !lights.isEmpty && !needsLight { notes.append(tr("источники света без 3D-моделей и карт нормалей ни на что не влияют")) }
        if needsLight {
            let amb = vec(general["ambientcolor"])
            doc.ambientColor = amb.count >= 3 ? Array(amb.prefix(3)) : [0.2, 0.2, 0.2]
        }
        if modelCount > 0 {
            var cam = SceneCamera()
            let cj = scene["camera"] as? [String: Any] ?? [:]
            if vec(cj["eye"]).count >= 3 { cam.eye = Array(vec(cj["eye"]).prefix(3)) }
            if vec(cj["center"]).count >= 3 { cam.center = Array(vec(cj["center"]).prefix(3)) }
            if vec(cj["up"]).count >= 3 { cam.up = Array(vec(cj["up"]).prefix(3)) }
            cam.fov = num(general["fov"]) ?? 50
            cam.near = num(general["nearz"]) ?? 0.01
            cam.far = num(general["farz"]) ?? 10000
            cam.ortho = general["orthogonalprojection"] is [String: Any]
            doc.camera = cam
            for i in doc.layers.indices where doc.layers[i].model != nil { doc.layers[i].width = doc.width; doc.layers[i].height = doc.height }
        }
        if doc.layers.isEmpty && backgroundVideo == nil { throw LWError(tr("в сцене не нашлось слоёв, которые можно перенести")) }
        var seen = Set<String>()
        notes = notes.filter { seen.insert($0).inserted }
        return Result(doc: doc, images: images, animated: animated, backgroundVideo: backgroundVideo, notes: notes, files: extraFiles)
    }

    /// У объекта с `parent` положение, масштаб и поворот заданы в системе родителя (группы или другого слоя).
    /// Переводим их в мировые, а видимость родителя переносим на детей: скрытый родитель скрывает всех потомков,
    /// видимость по свойству обоев наследуется, если у ребёнка своей нет.
    /// id объектов, чью картинку читают другие: «_rt_imageLayerComposite_<id>_a/_b» в эффектах чужих объектов
    /// и в материалах (3D-моделей). Ссылка объекта на самого себя — это его же картинка до эффекта, не источник.
    static func referencedLayers(_ objects: [[String: Any]], src: Source) -> Set<Int> {
        guard let rx = try? NSRegularExpression(pattern: #"_rt_imageLayerComposite_(\d+)_[ab]"#) else { return [] }
        func ids(_ d: Data) -> [Int] {
            guard let s = String(data: d, encoding: .utf8), s.contains("_rt_imageLayerComposite_") else { return [] }
            return rx.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
                Range(m.range(at: 1), in: s).flatMap { Int(s[$0]) }
            }
        }
        var out = Set<Int>()
        for o in objects {
            let own = (o["id"] as? NSNumber)?.intValue
            guard let d = try? JSONSerialization.data(withJSONObject: o) else { continue }
            for i in ids(d) where i != own { out.insert(i) }
        }
        // Материалы: из пакета или из папки проекта
        if let pkg = src.pkg {
            for (k, d) in pkg.files where k.hasPrefix("materials/") && k.hasSuffix(".json") { out.formUnion(ids(d)) }
        } else if let en = FileManager.default.enumerator(at: src.folder.appendingPathComponent("materials"), includingPropertiesForKeys: nil) {
            for case let u as URL in en where u.pathExtension == "json" {
                if let d = try? Data(contentsOf: u) { out.formUnion(ids(d)) }
            }
        }
        return out
    }

    static func resolveParents(_ objs: [[String: Any]]) -> [[String: Any]] {
        guard objs.contains(where: { $0["parent"] != nil }) else { return objs }
        func idOf(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0) } }
        var byID: [Int: [String: Any]] = [:]
        for o in objs { if let id = idOf(o["id"]) { byID[id] = o } }
        func v3(_ o: [String: Any], _ k: String, _ d: Double) -> SIMD3<Double> {
            let a = vec(o[k])
            if a.isEmpty { return SIMD3(repeating: d) }
            return SIMD3(a[0], a.count > 1 ? a[1] : (k == "scale" ? a[0] : d), a.count > 2 ? a[2] : d)
        }
        func local(_ o: [String: Any]) -> simd_double4x4 {
            let t = v3(o, "origin", 0), r = v3(o, "angles", 0), sc = v3(o, "scale", 1)
            var m = matrix_identity_double4x4
            m.columns.3 = SIMD4(t, 1)
            let q = simd_quatd(angle: r.z, axis: SIMD3(0, 0, 1)) * simd_quatd(angle: r.y, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: r.x, axis: SIMD3(1, 0, 0))
            return m * simd_double4x4(q) * simd_double4x4(diagonal: SIMD4(sc, 1))
        }
        struct W { var m: simd_double4x4; var hidden: Bool; var cond: Any? }
        var memo: [Int: W] = [:]
        func world(_ id: Int, _ depth: Int) -> W? {
            if let w = memo[id] { return w }
            guard depth < 32, let o = byID[id] else { return nil }
            var w = W(m: local(o), hidden: bool(o["visible"]) == false && cond(o["visible"]) == nil,
                      cond: cond(o["visible"]) != nil ? o["visible"] : nil)
            if let p = idOf(o["parent"]), p != id, let pw = world(p, depth + 1) {
                w.m = pw.m * w.m
                w.hidden = w.hidden || pw.hidden
                if w.cond == nil { w.cond = pw.cond }
            }
            memo[id] = w
            return w
        }
        func setVec(_ o: inout [String: Any], _ k: String, _ v: SIMD3<Double>) {
            let str = String(format: "%.6g %.6g %.6g", v.x, v.y, v.z)
            if var d = o[k] as? [String: Any] { d["value"] = str; o[k] = d } else { o[k] = str }
        }
        return objs.map { o0 in
            guard let p = idOf(o0["parent"]), let pw = world(p, 0) else { return o0 }
            var o = o0
            let m = pw.m * local(o0)
            let c0 = SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), c1 = SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z)
            let c2 = SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            let sc = SIMD3(simd_length(c0), simd_length(c1), simd_length(c2))
            let r0 = c0 / max(sc.x, 1e-9), r1 = c1 / max(sc.y, 1e-9), r2 = c2 / max(sc.z, 1e-9)
            // R = Rz·Ry·Rx: r20 = −sin y, r21 = cos y sin x, r22 = cos y cos x, r10 = sin z cos y, r00 = cos z cos y
            let ay = asin(max(-1, min(1, -r0.z))), ax = atan2(r1.z, r2.z), az = atan2(r0.y, r0.x)
            setVec(&o, "origin", SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z))
            setVec(&o, "scale", sc)
            setVec(&o, "angles", SIMD3(ax, ay, az))
            if pw.hidden { o["visible"] = false }
            else if cond(o["visible"]) == nil, bool(o["visible"]) != false, let c = pw.cond { o["visible"] = c }
            return o
        }
    }

    /// Эффекты, которые не переносятся (по таблице WECompat): слой остаётся как есть, в отчёт — название.
    private static func reportEffects(_ effects: [[String: Any]], notes: inout [String]) {
        for e in effects {
            if let v = WEValue.numbers(e["visible"]).first, v == 0 { continue }
            let file = e["file"] as? String ?? ""
            let name = WECompat.effectName(file)
            let label: String
            if name == "workshop" {
                // effects/workshop/<id>/<имя>/effect.json — эффект автора со своим шейдером
                let parts = file.split(separator: "/")
                label = parts.count >= 4 ? String(parts[3]).replacingOccurrences(of: "_", with: " ") : name
                notes.append(tr("эффект автора «%@» (свой шейдер) не переносится", label))
            } else {
                notes.append(tr("эффект «%@» не переносится", name))
            }
        }
    }

    private static func particleLayer(name: String, path: String, json: [String: Any]?) -> (SceneLayer, ParticlePreset) {
        let key = (path + " " + name + " " + ((json?["material"] as? String) ?? "")).lowercased()
        let preset: ParticlePreset
        if key.contains("rain") || key.contains("drop") { preset = .rain }
        else if key.contains("snow") || key.contains("ash") { preset = .snow }
        else if key.contains("spark") || key.contains("ember") || key.contains("fire") || key.contains("flame") { preset = .sparks }
        else if key.contains("firefl") || key.contains("glow") || key.contains("light") { preset = .fireflies }
        else if key.contains("bubble") { preset = .bubbles }
        else { preset = .dust }
        var l = preset.make()
        l.name = name
        if key.contains("ash") { l.pColor = "#b9b4ae"; l.pColor2 = "#6f6a66"; l.pSpeed = 30; l.opacity = 0.8 }
        if let mc = (json?["maxcount"] as? NSNumber)?.intValue, mc > 0 {
            l.pCount = max(30, min(preset == .rain ? 600 : 300, mc))
        }
        return (l, preset)
    }

    struct Output { var type: WallpaperType; var entry: String; var notes: [String] }

    /// Конвертирует проект WE в папку LiveWall: сцену или (для GIF-сцен) анимированную картинку.
    static func convert(folder: URL, into dest: URL) throws -> Output {
        let r = try convert(folder: folder)
        // Фон — видео: сохраняем его как видеообои (слои поверх видео, обычно частицы, теряются)
        if let v = r.backgroundVideo {
            try v.data.write(to: dest.appendingPathComponent(v.file))
            var notes = r.notes
            if !r.doc.layers.isEmpty { notes.append(tr("слои поверх видео не переносятся")) }
            return Output(type: .video, entry: v.file, notes: notes)
        }
        let imageLayers = r.doc.layers.filter { $0.kind == .image }
        if imageLayers.count == 1, let (gifName, info) = r.animated.first {
            try WETexture.writeGIF(info, to: dest.appendingPathComponent(gifName))
            return Output(type: .image, entry: gifName, notes: r.notes.filter { !$0.contains("GIF") })
        }
        for (file, img) in r.images {
            let url = dest.appendingPathComponent(file)
            guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(d, img, nil)
            CGImageDestinationFinalize(d)
        }
        for (file, d) in r.files { try d.write(to: dest.appendingPathComponent(file)) }
        try JSONEncoder.lw.encode(r.doc).write(to: dest.appendingPathComponent("scene.json"))
        return Output(type: .scene, entry: "scene.json", notes: r.notes)
    }
}
