import AVFoundation
import MediaPlayer
import UIKit

// Player local (canciones descargadas) + Now Playing del sistema.
// Es el equivalente iOS de MediaPlayer+MediaNotifier en Android:
//  - AVPlayer reproduce ficheros de <Documents>/mus (offline, fondo real).
//  - MPNowPlayingInfoCenter publica título/artista/portada/progreso.
//  - MPRemoteCommandCenter traduce play/pause/next/prev/seek del sistema
//    a window.__mediaCommand(...) en el JS (igual que execMediaCommand).
//  - iOS 26: MPMediaItemAnimatedArtwork (vídeo local + preview estática)
//    para la portada animada a pantalla completa en la Lock Screen.

final class LocalPlayer: NSObject {
    var onMediaCommand: ((String) -> Void)?
    var onLocalState: ((String) -> Void)?

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var startedAt: Date?
    private var baseElapsed: TimeInterval = 0
    private var isPlayingNow = false

    private var title = "", artist = "", coverRef = "", coverBase: String?
    private var durationSec: TimeInterval = 0
    private var artworkImage: UIImage?
    private var generatingHash: String?

    /// Hash estable (djb2) — el `hashValue` de Swift cambia entre ejecuciones
    /// y rompería la caché de clips/portadas entre sesiones.
    static func stableHash(_ s: String) -> String {
        var h: UInt64 = 5381
        for b in s.utf8 { h = ((h << 5) &+ h) &+ UInt64(b) }
        return String(h, radix: 16)
    }

    override init() {
        super.init()
        configureAudioSession()
        configureRemoteCommands()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            guard let self else { return }
            self.pushLocalState()
            self.refreshElapsed()
        }
        // El WKWebView publica su propia sesión ("Spotify Embedded Player") y puede
        // pisar la nuestra; republicar cada 2 s hace que MPNowPlayingInfoCenter
        // (con título/artista y arte animado) sea el último escritor.
        _ = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, !self.title.isEmpty else { return }
            self.publish()
        }
    }

    // MARK: Sesión de audio

    private func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    // MARK: Reproducción local (mismos nombres que el puente Android)

    func play(fileName: String) {
        configureAudioSession()
        let url = MusSchemeHandler.musDir.appendingPathComponent(fileName)
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.play()
        markPlaying(true)
        // La portada/pista se anuncia desde setMediaInfo (JS conoce título y artista).
    }

    func pause() { player.pause(); markPlaying(false) }
    func resume() { player.play(); markPlaying(true) }

    func seek(milliseconds: Double) {
        let t = CMTime(seconds: milliseconds / 1000, preferredTimescale: 600)
        player.seek(to: t)
        baseElapsed = milliseconds / 1000
        startedAt = isPlayingNow ? Date() : nil
        refreshElapsed()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        markPlaying(false)
        baseElapsed = 0
    }

    private func markPlaying(_ playing: Bool) {
        if playing && !isPlayingNow { startedAt = Date() }
        if !playing && isPlayingNow { baseElapsed = elapsedNow(); startedAt = nil }
        isPlayingNow = playing
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        pushLocalState()
    }

    private func elapsedNow() -> TimeInterval {
        if let startedAt { return baseElapsed + Date().timeIntervalSince(startedAt) }
        return baseElapsed
    }

    private func pushLocalState() {
        // El JS lee este JSON vía NativeBridge.localState() (caché del shim).
        let item = player.currentItem
        let dur = (item?.duration.seconds).map { $0.isFinite ? $0 : 0 } ?? durationSec
        let obj: [String: Any] = [
            "playing": isPlayingNow,
            "pos": Int(elapsedNow() * 1000),
            "dur": Int(dur * 1000),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let s = String(data: data, encoding: .utf8) {
            onLocalState?(s)
        }
    }

    // MARK: Now Playing

    func setMediaInfo(title: String, artist: String, cover: String, durationMs: Double, playing: Bool, coverBase: String?) {
        let changed = title != self.title || artist != self.artist || cover != self.coverRef
        self.title = title; self.artist = artist; self.coverRef = cover; self.coverBase = coverBase
        self.durationSec = durationMs / 1000
        if playing != isPlayingNow { markPlaying(playing) }
        if changed { loadArtwork(cover: cover) }
        publish()
    }

    func clearMedia() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        title = ""; artist = ""; coverRef = ""; artworkImage = nil
    }

    private func publish() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: durationSec,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedNow(),
            MPNowPlayingInfoPropertyPlaybackRate: isPlayingNow ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let artworkImage {
            let img = artworkImage
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            if #available(iOS 26.0, *) {
                let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                let hash = Self.stableHash(coverRef)
                if keys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
                   let a = animatedArtwork(variant: "1x1", hash: hash) {
                    info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = a
                }
                if keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
                   let a = animatedArtwork(variant: "3x4", hash: hash) {
                    info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = a
                }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func refreshElapsed() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, !title.isEmpty else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedNow()
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlayingNow ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: Arte

    private func loadArtwork(cover: String) {
        artworkImage = nil
        if cover.isEmpty { publish(); return }
        // cover puede ser URL remota (Spotify) o nombre local ya descargado.
        let local = MusSchemeHandler.musDir.appendingPathComponent(cover)
        if let img = UIImage(contentsOfFile: local.path) {
            artworkImage = img; publish(); ensureAnimatedClips(); return
        }
        guard let url = URL(string: cover) else { publish(); return }
        let dest = MusSchemeHandler.musDir.appendingPathComponent("art-" + Self.stableHash(cover) + ".jpg")
        Task {
            if let data = try? await URLSession.shared.data(from: url).0 {
                try? data.write(to: dest)
                if let img = UIImage(data: data) {
                    await MainActor.run { self.artworkImage = img; self.publish(); self.ensureAnimatedClips() }
                }
            }
        }
    }

    /// Genera (una vez por portada, en segundo plano) los clips 1:1 y 3:4 del
    /// arte animado de iOS 26+ y republica el Now Playing si sigue esta pista.
    private func ensureAnimatedClips() {
        guard #available(iOS 26.0, *), let img = artworkImage, !coverRef.isEmpty else { return }
        let hash = Self.stableHash(coverRef)
        let dir = MusSchemeHandler.musDir
        let sq = dir.appendingPathComponent("art-\(hash)_1x1.mp4")
        let tall = dir.appendingPathComponent("art-\(hash)_3x4.mp4")
        if FileManager.default.fileExists(atPath: sq.path), FileManager.default.fileExists(atPath: tall.path) { return }
        guard generatingHash != hash else { return }
        generatingHash = hash
        Task.detached(priority: .utility) {
            ArtworkVideoMaker.makeClips(image: img, hash: hash, dir: dir)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.generatingHash = nil
                if Self.stableHash(self.coverRef) == hash { self.publish() }
            }
        }
    }

    /// iOS 26+: portada animada = clip de vídeo LOCAL + preview estática.
    /// El clip lo genera ArtworkVideoMaker al cargar la portada (Ken Burns
    /// sobre la imagen 1:1; recorte vertical para 3:4). artworkID estable
    /// por portada+variante para que el sistema no re-descargue el vídeo.
    /// Si el fichero aún no existe, devuelve nil y el sistema usa la estática.
    @available(iOS 26.0, *)
    private func animatedArtwork(variant: String, hash: String) -> MPMediaItemAnimatedArtwork? {
        guard let preview = artworkImage else { return nil }
        let videoURL = MusSchemeHandler.musDir.appendingPathComponent("art-\(hash)_\(variant).mp4")
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return nil }
        return MPMediaItemAnimatedArtwork(
            artworkID: "mus-\(hash)-\(variant)-v1",
            previewImageRequestHandler: { @Sendable _ in preview },
            videoAssetFileURLRequestHandler: { @Sendable _ in videoURL })
    }

    // MARK: Comandos del sistema (Lock Screen / Control Center / auriculares)

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.onMediaCommand?("togglePlayPause"); return .success
        }
        center.playCommand.addTarget { [weak self] _ in self?.onMediaCommand?("play"); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.onMediaCommand?("pause"); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.onMediaCommand?("next"); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.onMediaCommand?("prev"); return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                self?.onMediaCommand?("seek:\(Int(e.positionTime * 1000))")
            }
            return .success
        }
    }
}
