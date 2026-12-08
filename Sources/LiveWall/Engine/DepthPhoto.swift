import AppKit
import AVFoundation
import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers
import Vision

// MARK: - Карта глубины из фото

/// 3D-обои из обычной фотографии: картинка + карта глубины (depth.png, светлее — ближе).
/// Обои сдвигают ближние части сильнее дальних — получается объём (параллакс от мыши и медленное покачивание).
enum DepthPhoto {
    static let depthFile = "depth.png"

    enum Source { case camera, vision, saliency }

    /// Строит карту глубины. Если в фото есть настоящая глубина (портрет с iPhone) — берёт её,
    /// иначе оценивает: главный объект (Vision) ближе, фон уходит вдаль снизу вверх.
    static func makeDepth(photo: URL, to out: URL) throws -> Source {
        guard let src = CGImageSourceCreateWithURL(photo as CFURL, nil) else { throw LWError(tr("не удалось прочитать картинку")) }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2048,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw LWError(tr("не удалось прочитать картинку"))
        }
        let extent = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        let source: Source
        var depth: CIImage
        if let cam = cameraDepth(src, size: extent.size) {
            depth = cam; source = .camera
        } else {
            // Фон: внизу ближе (земля), вверху дальше (небо)
            let ground = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputColor0": CIColor(red: 0.45, green: 0.45, blue: 0.45),
                "inputPoint1": CIVector(x: 0, y: extent.height), "inputColor1": CIColor(red: 0, green: 0, blue: 0),
            ])!.outputImage!.cropped(to: extent)
            let (mask, src2) = subjectMask(cg, extent: extent)
            source = src2
            depth = ground
            if let mask {
                let near = mask.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.95, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0.95, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0.95, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
                depth = near.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: ground])
            }
        }
        // Размытие сглаживает края: без него на границе объекта и фона рвётся картинка
        let sigma = max(extent.width, extent.height) * (source == .camera ? 0.004 : 0.01)
        depth = depth.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        // Карта глубины не требует полного разрешения
        let k = min(1, 1024 / max(extent.width, extent.height))
        depth = depth.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        let r = depth.extent.integral
        guard let gray = ctx.createCGImage(depth, from: r, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray()),
              let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw LWError(tr("не удалось построить карту глубины"))
        }
        CGImageDestinationAddImage(dest, gray, nil)
        guard CGImageDestinationFinalize(dest) else { throw LWError(tr("не удалось построить карту глубины")) }
        return source
    }

    /// Глубина, снятая камерой (портретный режим, двойная камера, LiDAR).
    private static func cameraDepth(_ src: CGImageSource, size: CGSize) -> CIImage? {
        for type in [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth] {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, type) as? [AnyHashable: Any],
                  var data = try? AVDepthData(fromDictionaryRepresentation: info) else { continue }
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
               let orient = CGImagePropertyOrientation(rawValue: o) {
                data = data.applyingExifOrientation(orient)
            }
            // Диспаратность: больше — ближе (то, что нужно)
            data = data.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            let img = CIImage(cvPixelBuffer: data.depthDataMap)
            guard let norm = normalize(img) else { continue }
            return norm.transformed(by: CGAffineTransform(scaleX: size.width / img.extent.width, y: size.height / img.extent.height))
        }
        return nil
    }

    /// Растягивает значения на 0…1 (по минимуму и максимуму).
    private static func normalize(_ img: CIImage) -> CIImage? {
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        func reduce(_ name: String) -> Float? {
            let out = img.applyingFilter(name, parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
            var px = [Float](repeating: 0, count: 4)
            ctx.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return px[0].isFinite ? px[0] : nil
        }
        guard let lo = reduce("CIAreaMinimum"), let hi = reduce("CIAreaMaximum"), hi - lo > 1e-4 else { return nil }
        let k = CGFloat(1 / (hi - lo)), b = CGFloat(-lo / (hi - lo))
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0)])
    }

    /// Маска главного объекта (люди, животные, предметы); если объектов нет — карта заметности.
    private static func subjectMask(_ cg: CGImage, extent: CGRect) -> (CIImage?, Source) {
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let fg = VNGenerateForegroundInstanceMaskRequest()
        if (try? handler.perform([fg])) != nil, let obs = fg.results?.first, !obs.allInstances.isEmpty,
           let buf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
            let m = CIImage(cvPixelBuffer: buf)
            return (m.transformed(by: CGAffineTransform(scaleX: extent.width / m.extent.width, y: extent.height / m.extent.height)), .vision)
        }
        let sal = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([sal])) != nil, let obs = sal.results?.first {
            let m = CIImage(cvPixelBuffer: obs.pixelBuffer)
            let scaled = m.transformed(by: CGAffineTransform(scaleX: extent.width / m.extent.width, y: extent.height / m.extent.height))
            return (scaled.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.7, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0.7, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0.7, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]), .saliency)
        }
        return (nil, .saliency)
    }

    static func properties() -> [WallpaperProperty] {
        [DefaultProps.fill(order: 0),
         DefaultProps.slider("depth", tr("Сила объёма"), 1, 0, 3, order: 1),
         DefaultProps.slider("focus", tr("Точка фокуса (0 — даль, 1 — ближний план)"), 0.4, 0, 1, order: 2),
         WallpaperProperty(key: "sway", label: tr("Медленное покачивание"), kind: .bool, value: .bool(true), order: 3)]
    }

    static func isDepthItem(_ item: WallpaperItem) -> Bool {
        item.type == .image && item.properties.contains { $0.key == "depth" }
            && FileManager.default.fileExists(atPath: item.folderURL.appendingPathComponent(depthFile).path)
    }
}

extension LibraryStore {
    /// Создаёт 3D-обои из фото: копирует фото в библиотеку и строит карту глубины (в фоне, около секунды).
    func createDepthWallpaper(from link: URL, done: @escaping (WallpaperItem?, String?) -> Void) {
        let photo = link.resolvingSymlinksInPath()
        let dest = newFolder()
        let name = photo.lastPathComponent
        let title = link.deletingPathExtension().lastPathComponent
        Task.detached(priority: .userInitiated) {
            let target = dest.appendingPathComponent(name)
            do {
                try FileManager.default.copyItem(at: photo, to: target)
                let src = try DepthPhoto.makeDepth(photo: target, to: dest.appendingPathComponent(DepthPhoto.depthFile))
                await MainActor.run {
                    let item = WallpaperItem(id: UUID().uuidString, title: title + " 3D", type: .image, folder: dest.path,
                                             entry: name, properties: DepthPhoto.properties())
                    self.add(item)
                    self.generatePreview(for: item)
                    done(item, src == .camera ? tr("использована глубина, снятая камерой") : nil)
                }
            } catch {
                try? FileManager.default.removeItem(at: dest)
                let msg = error.localizedDescription
                await MainActor.run { done(nil, msg) }
            }
        }
    }
}

// MARK: - Отрисовка

private let depthShaderSource = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut depthV(uint vid [[vertex_id]]) {
    float2 p[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    VOut o; o.pos = float4(p[vid], 0, 1); o.uv = float2((p[vid].x + 1) * 0.5, 1 - (p[vid].y + 1) * 0.5); return o;
}
struct DU { float2 scale; float2 shift; float focus; float pad; };
fragment float4 depthF(VOut in [[stage_in]], texture2d<float> img [[texture(0)]], texture2d<float> dep [[texture(1)]],
                       sampler s [[sampler(0)]], constant DU& u [[buffer(0)]]) {
    float2 uv = (in.uv - 0.5) * u.scale + 0.5;
    // Обратное отображение: ищем точку фото q, которая после сдвига попала в uv (несколько итераций)
    float2 q = uv;
    for (int i = 0; i < 5; i++) { float d = dep.sample(s, q).r; q = uv - u.shift * (d - u.focus); }
    if (q.x < 0.0 || q.y < 0.0 || q.x > 1.0 || q.y > 1.0) return float4(0, 0, 0, 1);
    return float4(img.sample(s, q).rgb, 1);
}
"""

private struct DepthUniforms { var scale: SIMD2<Float>; var shift: SIMD2<Float>; var focus: Float; var pad: Float = 0 }

@MainActor
private final class DepthGPU {
    static let shared: DepthGPU? = DepthGPU()
    let device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, sampler: MTLSamplerState
    private init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: depthShaderSource, options: nil) else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "depthV")
        pd.fragmentFunction = lib.makeFunction(name: "depthF")
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear; sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        guard let p = try? d.makeRenderPipelineState(descriptor: pd), let s = d.makeSamplerState(descriptor: sd) else { return nil }
        device = d; queue = q; pipeline = p; sampler = s
    }
}

private final class DepthHostView: NSView {
    let metalLayer = CAMetalLayer()
    var onResize: (() -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); layer = metalLayer; wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); onResize?() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); onResize?() }
}

@MainActor
final class DepthRenderer: WallpaperRenderer {
    var view: NSView { host }
    private let host = DepthHostView(frame: .zero)
    private let probe = LeakProbe("DepthRenderer")
    private let gpu: DepthGPU
    private let item: WallpaperItem
    private var photo: MTLTexture?, depth: MTLTexture?
    private var photoCG: CGImage?

    private var fill = "fill", strength = 1.0, focus = 0.4, sway = true
    private var fps = 15, smartIdle = 0
    private var paused = false, stopped = true
    private var target = CGPoint(x: 0.5, y: 0.5), mouse = CGPoint(x: 0.5, y: 0.5)
    private var lastMove: CFTimeInterval = 0
    private var t = 0.0, lastTick: CFTimeInterval?
    private var timer: DispatchSourceTimer?
    private var dirty = true

    static func make(item: WallpaperItem) -> DepthRenderer? {
        guard let gpu = DepthGPU.shared else { return nil }
        return DepthRenderer(item: item, gpu: gpu)
    }

    private init(item: WallpaperItem, gpu: DepthGPU) {
        self.item = item; self.gpu = gpu
        let ml = host.metalLayer
        ml.device = gpu.device
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = true
        ml.isOpaque = true
        ml.maximumDrawableCount = 2
        ml.allowsNextDrawableTimeout = true
        host.onResize = { [weak self] in MainActor.assumeIsolated { self?.resize() } }
        applyProperties(item.properties)
    }

    func start() {
        stopped = false
        if photo == nil { load() }
        dirty = true
        schedule(0)
    }

    func stop() { stopped = true; timer?.cancel(); timer = nil }

    func setPaused(_ p: Bool) {
        paused = p
        lastTick = nil
        if !p { dirty = true; schedule(0) }
    }

    func setVolume(_ v: Float) {}
    func setFPS(_ f: Int) { fps = f > 0 ? f : 60 }
    func setSmartFPS(_ idle: Int) { smartIdle = idle }

    func applyProperties(_ props: [WallpaperProperty]) {
        fill = props.value("fill")?.string ?? "fill"
        strength = props.value("depth")?.double ?? 1
        focus = props.value("focus")?.double ?? 0.4
        sway = props.value("sway")?.bool ?? true
        dirty = true
        if !stopped { schedule(0) }
    }

    func mouse(_ kind: MouseKind, _ p: CGPoint) {
        guard kind == .move else { return }
        let b = host.bounds.size
        target = CGPoint(x: p.x / max(1, b.width), y: p.y / max(1, b.height))
        lastMove = CACurrentMediaTime()
        if timer == nil && !paused && !stopped { schedule(0) }
    }

    func snapshot(_ done: @escaping (NSImage?) -> Void) {
        done(photoCG.map { NSImage(cgImage: $0, size: .zero) })
    }

    // MARK: Загрузка

    private func load() {
        var maxPx: CGFloat = 2048
        for s in NSScreen.screens { maxPx = max(maxPx, max(s.frame.width, s.frame.height) * s.backingScaleFactor * 1.15) }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPx,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        if let src = CGImageSourceCreateWithURL(item.entryURL as CFURL, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            photoCG = cg
            photo = Self.texture(cg, device: gpu.device, queue: gpu.queue, mipmaps: true)
        }
        let durl = item.folderURL.appendingPathComponent(DepthPhoto.depthFile)
        if let src = CGImageSourceCreateWithURL(durl as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            depth = Self.texture(cg, device: gpu.device, queue: gpu.queue, mipmaps: false)
        }
    }

    /// CGImage → BGRA-текстура. Перерисовываем в известный формат сами: MTKTextureLoader у части JPEG
    /// путает порядок байтов (красный и синий меняются местами).
    static func texture(_ img: CGImage, device: MTLDevice, queue: MTLCommandQueue, mipmaps: Bool) -> MTLTexture? {
        let w = img.width, h = img.height, bpr = w * 4
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: mipmaps)
        td.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: td) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: bpr)
        if mipmaps, t.mipmapLevelCount > 1, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: t)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return t
    }

    private func resize() {
        let b = host.bounds.size
        guard b.width > 0, b.height > 0 else { return }
        let scale = min(2, host.window?.backingScaleFactor ?? 2)
        let size = CGSize(width: (b.width * scale).rounded(), height: (b.height * scale).rounded())
        if host.metalLayer.drawableSize != size {
            host.metalLayer.drawableSize = size
            host.metalLayer.contentsScale = scale
        }
        dirty = true
        if !stopped { schedule(0) }
    }

    // MARK: Кадры

    private func schedule(_ delay: Double) {
        timer?.cancel(); timer = nil
        guard !stopped else { return }
        let tm = DispatchSource.makeTimerSource(queue: .main)
        tm.schedule(deadline: .now() + delay, leeway: .milliseconds(2))
        tm.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        tm.resume()
        timer = tm
    }

    private func tick() {
        timer = nil
        guard !stopped else { return }
        let now = CACurrentMediaTime()
        let dt = lastTick.map { min(0.1, now - $0) } ?? 1.0 / 30
        lastTick = paused ? nil : now
        if !paused {
            if sway { t += dt }
            let k = 1 - exp(-dt * 6)   // плавное следование за мышью
            mouse.x += (target.x - mouse.x) * k
            mouse.y += (target.y - mouse.y) * k
        }
        draw()
        dirty = false
        guard !paused else { return }
        let mouseActive = now - lastMove < 1.5 || hypot(target.x - mouse.x, target.y - mouse.y) > 0.001
        if mouseActive { schedule(1.0 / Double(max(1, fps))) }
        else if sway {
            // Покачивание медленное — ему хватает умеренной частоты кадров
            let f = min(fps, smartIdle > 0 ? smartIdle : 30)
            schedule(1.0 / Double(max(1, f)))
        }
        // иначе ничего не движется — кадр остаётся, таймер спит до движения мыши
    }

    private func draw() {
        guard let photo, let depth, let drawable = host.metalLayer.nextDrawable(),
              let cb = gpu.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }

        let b = host.bounds.size
        let va = Float(b.width / max(1, b.height)), ta = Float(photo.width) / Float(max(1, photo.height))
        var scale: SIMD2<Float>
        switch fill {
        case "fit": scale = va > ta ? SIMD2(va / ta, 1) : SIMD2(1, ta / va)
        case "stretch": scale = SIMD2(1, 1)
        default: scale = va > ta ? SIMD2(1, ta / va) : SIMD2(va / ta, 1)
        }
        // Чуть приближаем, чтобы при сдвиге не показались края фото
        let amp = Float(strength) * 0.035
        if fill != "fit" { scale /= (1 + amp * 1.2) }
        var sx = Float(mouse.x - 0.5), sy = Float(mouse.y - 0.5)
        if sway {
            sx += Float(sin(t * 0.21) * 0.35 + sin(t * 0.13) * 0.15)
            sy += Float(sin(t * 0.17 + 1.3) * 0.22)
        }
        var u = DepthUniforms(scale: scale, shift: SIMD2(-sx * amp, -sy * amp), focus: Float(focus))
        enc.setRenderPipelineState(gpu.pipeline)
        enc.setFragmentTexture(photo, index: 0)
        enc.setFragmentTexture(depth, index: 1)
        enc.setFragmentSamplerState(gpu.sampler, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<DepthUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}
