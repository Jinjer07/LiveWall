import Foundation
import AVFoundation

/// Музыка и звуки сцены Wallpaper Engine. loop — список по кругу, random — случайный трек за треком,
/// single — один раз. Громкость = громкость звука в сцене × свойство обоев (если привязано) × общая громкость LiveWall.
@MainActor
final class SceneSoundPlayer: NSObject, AVAudioPlayerDelegate {
    private final class Track {
        let sound: SceneSound
        var player: AVAudioPlayer?
        var index = 0
        init(_ s: SceneSound) { sound = s }
    }
    private var tracks: [Track] = []
    private let base: URL
    private var master: Float = 0
    private var props: [String: PropertyValue] = [:]
    private var paused = false

    init?(sounds: [SceneSound], base: URL) {
        guard !sounds.isEmpty else { return nil }
        self.base = base
        super.init()
        tracks = sounds.map { Track($0) }
    }

    func setVolume(_ v: Float) {
        master = v
        apply()
    }

    func update(props: [String: PropertyValue]) {
        self.props = props
        apply()
    }

    func setPaused(_ p: Bool) {
        paused = p
        apply()
    }

    func stop() {
        for t in tracks { t.player?.stop(); t.player = nil }
    }

    private func volume(_ t: Track) -> Float {
        var v = t.sound.volume
        if let p = t.sound.volumeProp, let pv = props[p] { v = pv.double }
        if let c = t.sound.showIf, let pv = props[c.prop] {
            let on = c.equals.map { pv.string == $0 } ?? pv.bool
            if !on { return 0 }
        }
        return Float(max(0, min(1, v))) * master
    }

    private func apply() {
        for t in tracks {
            let v = volume(t)
            if v <= 0.001 || paused {
                t.player?.pause()
                continue
            }
            if t.player == nil { start(t) }
            t.player?.volume = v
            if t.player?.isPlaying == false { t.player?.play() }
        }
    }

    private func start(_ t: Track) {
        let files = t.sound.files
        guard !files.isEmpty else { return }
        if t.sound.mode == "random" { t.index = Int.random(in: 0..<files.count) }
        guard let p = try? AVAudioPlayer(contentsOf: base.appendingPathComponent(files[t.index % files.count])) else { return }
        p.delegate = self
        p.numberOfLoops = (files.count == 1 && t.sound.mode != "single") ? -1 : 0
        p.prepareToPlay()
        t.player = p
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        MainActor.assumeIsolated {
            guard let t = tracks.first(where: { $0.player === player }) else { return }
            t.player = nil
            if t.sound.mode == "single" { return }
            let n = t.sound.files.count
            t.index = t.sound.mode == "random" ? Int.random(in: 0..<max(1, n)) : (t.index + 1) % max(1, n)
            apply()
        }
    }
}
