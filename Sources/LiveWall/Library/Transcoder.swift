import Foundation
import AVFoundation
import ImageIO
import CoreVideo

/// Перекодирование обоев в HEVC.
///
/// * Анимированные GIF/WebP играют через WebKit, а он декодирует их процессором кадр за кадром.
///   Тот же ролик в HEVC играет AVFoundation на аппаратном декодере — нагрузка на CPU почти нулевая.
/// * Видео H.264 тоже декодируется аппаратно, но в HEVC занимает примерно вдвое меньше места
///   при том же качестве. Его пережимаем, только если файл заметно уменьшится.
enum Transcoder {
    enum Kind { case animatedImage, video }

    /// Что можно перекодировать (nil — нечего).
    static func kind(of url: URL) -> Kind? {
        let ext = url.pathExtension.lowercased()
        if ext == "gif" || ext == "webp" {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 1 else { return nil }
            return .animatedImage
        }
        if FileKinds.avPlayable.contains(ext) { return .video }
        return nil
    }

    /// Видео уже в HEVC (или в ProRes — его не трогаем: там может быть альфа-канал).
    static func isHEVCOrProRes(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let descs = try? await track.load(.formatDescriptions), let d = descs.first else { return true }
        let sub = CMFormatDescriptionGetMediaSubType(d)
        let hevc: Set<FourCharCode> = [kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha]
        let prores: Set<FourCharCode> = [kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes422,
                                         kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422LT,
                                         kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes4444XQ]
        return hevc.contains(sub) || prores.contains(sub)
    }

    // MARK: GIF/WebP → HEVC

    /// Кадры и их длительности анимированной картинки (как в браузерах: задержка < 20 мс считается 100 мс).
    static func frameDelays(_ src: CGImageSource) -> [Double] {
        (0..<CGImageSourceGetCount(src)).map { i in
            let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            let dict = (p?[kCGImagePropertyGIFDictionary] ?? p?[kCGImagePropertyWebPDictionary]) as? [CFString: Any]
            let un = (dict?[kCGImagePropertyGIFUnclampedDelayTime] ?? dict?[kCGImagePropertyWebPUnclampedDelayTime]) as? Double
            let cl = (dict?[kCGImagePropertyGIFDelayTime] ?? dict?[kCGImagePropertyWebPDelayTime]) as? Double
            let d = (un ?? 0) > 0 ? un! : (cl ?? 0.1)
            return d < 0.02 ? 0.1 : d
        }
    }

    static func animatedToHEVC(_ input: URL, _ output: URL) throws {
        guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
              let first = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw LWError(tr("не удалось прочитать картинку")) }
        let count = CGImageSourceGetCount(src)
        let delays = frameDelays(src)
        // HEVC требует чётные размеры; маленькие GIF немного увеличиваем, чтобы кодек не мылил
        var w = first.width, h = first.height
        let minSide = 720.0
        if Double(min(w, h)) < minSide { let k = minSide / Double(min(w, h)); w = Int(Double(w) * k); h = Int(Double(h) * k) }
        let maxSide = 3840.0
        if Double(max(w, h)) > maxSide { let k = maxSide / Double(max(w, h)); w = Int(Double(w) * k); h = Int(Double(h) * k) }
        w &= ~1; h &= ~1

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.8,
                                              AVVideoExpectedSourceFrameRateKey: 30],
        ]
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        inp.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(inp) else { throw LWError(tr("кодек HEVC недоступен")) }
        writer.add(inp)
        guard writer.startWriting() else { throw writer.error ?? LWError(tr("кодек HEVC недоступен")) }
        writer.startSession(atSourceTime: .zero)

        let scale: Int32 = 600
        var t = 0.0
        for i in 0..<count {
            try autoreleasepool {
                guard let img = CGImageSourceCreateImageAtIndex(src, i, nil) else { return }
                while !inp.isReadyForMoreMediaData {
                    if writer.status == .failed { throw writer.error ?? LWError("writer failed") }
                    usleep(2000)
                }
                guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? LWError("no pixel buffer pool") }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                guard let buf = pb else { return }
                CVPixelBufferLockBaseAddress(buf, [])
                if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    ctx.interpolationQuality = .high
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
                CVPixelBufferUnlockBaseAddress(buf, [])
                adaptor.append(buf, withPresentationTime: CMTime(seconds: t, preferredTimescale: scale))
                t += delays[i]
            }
        }
        inp.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: t, preferredTimescale: scale))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw writer.error ?? LWError("HEVC: \(writer.status.rawValue)") }
    }

    // MARK: H.264 → HEVC

    /// HEVC даёт то же качество примерно при половине битрейта H.264. Готовые пресеты Apple
    /// (HEVCHighestQuality и т. п.) ставят битрейт выше исходного, и файл только растёт, —
    /// поэтому кодируем сами: 55% от битрейта исходника, звук копируется без перекодирования.
    static func videoToHEVC(_ input: URL, _ output: URL) async throws {
        try? FileManager.default.removeItem(at: output)
        let asset = AVURLAsset(url: input)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw LWError(tr("в файле нет видео")) }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let (size, transform, rate, fps) = try await vTrack.load(.naturalSize, .preferredTransform, .estimatedDataRate, .nominalFrameRate)
        let aFormat = try await aTrack?.load(.formatDescriptions).first

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)
        var aOut: AVAssetReaderTrackOutput?
        if let aTrack {
            let o = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
            if reader.canAdd(o) { reader.add(o); aOut = o }
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let bitrate = max(1_500_000, Double(rate) * 0.55)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width) & ~1, AVVideoHeightKey: Int(size.height) & ~1,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                              AVVideoExpectedSourceFrameRateKey: fps > 0 ? fps : 30],
        ])
        vIn.transform = transform
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw LWError(tr("кодек HEVC недоступен")) }
        writer.add(vIn)
        var aIn: AVAssetWriterInput?
        if aOut != nil {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFormat)
            if writer.canAdd(i) { writer.add(i); aIn = i } else { aOut = nil }
        }
        guard reader.startReading() else { throw reader.error ?? LWError(tr("не удалось прочитать видео")) }
        guard writer.startWriting() else { throw writer.error ?? LWError(tr("кодек HEVC недоступен")) }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        func pump(_ out: AVAssetReaderTrackOutput, _ inp: AVAssetWriterInput, _ label: String) {
            group.enter()
            let q = DispatchQueue(label: "livewall.hevc." + label)
            inp.requestMediaDataWhenReady(on: q) {
                while inp.isReadyForMoreMediaData {
                    if let sb = out.copyNextSampleBuffer(), writer.status == .writing {
                        if !inp.append(sb) { inp.markAsFinished(); group.leave(); return }
                    } else {
                        inp.markAsFinished(); group.leave(); return
                    }
                }
            }
        }
        pump(vOut, vIn, "v")
        if let aOut, let aIn { pump(aOut, aIn, "a") }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }
        if reader.status == .failed || writer.status == .failed {
            reader.cancelReading(); writer.cancelWriting()
            throw writer.error ?? reader.error ?? LWError("HEVC")
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? LWError("HEVC: \(writer.status.rawValue)") }
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

// MARK: - Перекодирование обоев библиотеки

extension LibraryStore {
    /// Можно ли перекодировать эти обои (видео/анимированная картинка, лежит в папке библиотеки).
    func canTranscode(_ item: WallpaperItem) -> Bool {
        guard isManaged(item), item.type == .video || item.type == .image,
              item.entryURL.deletingPathExtension().pathExtension != "hevc" else { return false }
        return Transcoder.kind(of: item.entryURL) != nil
    }

    /// Пережимает обои в HEVC в фоне. По готовности заменяет файл и перезапускает обои, если они на экране.
    /// quiet — не сообщать, если пережимать нечего (автоматически при импорте).
    func transcode(_ id: String, quiet: Bool) {
        guard let item = item(id), canTranscode(item), !transcoding.contains(id),
              let kind = Transcoder.kind(of: item.entryURL) else { return }
        let input = item.entryURL
        let output = item.folderURL.appendingPathComponent(input.deletingPathExtension().lastPathComponent + ".hevc."
                                                           + (kind == .video ? "mov" : "mp4"))
        transcoding.insert(id)
        Task.detached(priority: .utility) {
            var result: Result<Bool, Error>
            do {
                switch kind {
                case .animatedImage:
                    try Transcoder.animatedToHEVC(input, output)
                    result = .success(true)
                case .video:
                    if await Transcoder.isHEVCOrProRes(input) { result = .success(false); break }
                    try await Transcoder.videoToHEVC(input, output)
                    // Оставляем HEVC, только если он заметно меньше: иначе смысла нет
                    let ok = Transcoder.fileSize(output) < Transcoder.fileSize(input) * 9 / 10
                    if !ok { try? FileManager.default.removeItem(at: output) }
                    result = .success(ok)
                }
            } catch {
                try? FileManager.default.removeItem(at: output)
                result = .failure(error)
            }
            let r = result
            await MainActor.run { self.finishTranscode(id: id, input: input, output: output, kind: kind, result: r, quiet: quiet) }
        }
    }

    private func finishTranscode(id: String, input: URL, output: URL, kind: Transcoder.Kind, result: Result<Bool, Error>, quiet: Bool) {
        transcoding.remove(id)
        let app = AppState.shared
        if LeakProbe.enabled { NSLog("LW transcode %@: %@", id, "\(result)") }
        guard var item = item(id) else { try? FileManager.default.removeItem(at: output); return }
        switch result {
        case .failure(let e):
            app.showToast(tr("Не удалось перекодировать «%@»: %@", item.title, e.localizedDescription))
        case .success(false):
            if !quiet { app.showToast(tr("«%@» уже оптимально: HEVC не уменьшит файл", item.title)) }
        case .success(true):
            let before = Transcoder.fileSize(input), after = Transcoder.fileSize(output)
            item.entry = output.lastPathComponent
            if kind == .animatedImage {
                let fill = item.properties.first { $0.key == "fill" }
                item.type = .video
                item.properties = DefaultProps.forType(.video).map { p in p.key == "fill" && fill != nil ? fill! : p }
            }
            update(item)
            try? FileManager.default.removeItem(at: input)
            app.engine.reload(itemID: id)
            let fmt = ByteCountFormatter()
            app.showToast(tr("«%@» перекодировано в HEVC: %@ → %@", item.title, fmt.string(fromByteCount: before), fmt.string(fromByteCount: after)))
        }
    }
}
