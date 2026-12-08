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
    var onDebug: ((String) -> Void)?
    var onEnded: (() -> Void)?
    var onError: ((String) -> Void)?
    private var wasPlayingBeforeInterruption = false
    private var currentFile = ""

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var startedAt: Date?
    private var baseElapsed: TimeInterval = 0
    private var isPlayingNow = false

    private var title = "", artist = "", coverRef = "", coverBase: String?
    private var durationSec: TimeInterval = 0
    private var artworkImage: UIImage?
    private var generatingHash: String?
    private var keepAlivePlayer: AVPlayer?
    private var session: MPNowPlayingSession!
    private var lastClaimAt: Date = .distantPast
    private var npModel: AnyObject?
    private var npSession: AnyObject?
    private var lastPrimaryTitle = ""

    /// Hash estable (djb2) — el `hashValue` de Swift cambia entre ejecuciones
    /// y rompería la caché de clips/portadas entre sesiones.
    static func stableHash(_ s: String) -> String {
        var h: UInt64 = 5381
        for b in s.utf8 { h = ((h << 5) &+ h) &+ UInt64(b) }
        return String(h, radix: 16)
    }

    override init() {
        super.init()
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *) {
            // iOS 27+: framework NowPlaying (sesión local que puede ser primaria
            // del sistema). No mezclar con MediaPlayer para la misma reproducción.
            let m = NowPlayingModel()
            m.onCommand = { [weak self] cmd in self?.onMediaCommand?(cmd) }
            npModel = m
            let sess = MediaSession(m)
            npSession = sess
            Task { try? await sess.requestToBecomeSystemPrimary() }
        } else {
            session = MPNowPlayingSession(players: [player])
            session.automaticallyPublishesNowPlayingInfo = false
        }
        #else
        session = MPNowPlayingSession(players: [player])
        session.automaticallyPublishesNowPlayingInfo = false
        #endif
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
        // Al bloquearse/pasar a segundo plano, WebKit puede recuperar la sesión:
        // reclamar de nuevo justo en ese momento para que mande la nuestra.
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.title.isEmpty else { return }
            self.lastClaimAt = .distantPast
            self.claimAudioSession()
            self.publish()
        }
        // Interrupciones (llamada, Siri, otra app): pausar y reanudar si toca.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            guard let info = note.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            if type == .began {
                self.wasPlayingBeforeInterruption = self.isPlayingNow
                if self.isPlayingNow { self.player.pause(); self.markPlaying(false) }
            } else if type == .ended {
                let optsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                if opts.contains(.shouldResume), self.wasPlayingBeforeInterruption {
                    self.resume()
                }
                self.wasPlayingBeforeInterruption = false
            }
        }
    }

    // MARK: Sesión de audio

    private func configureAudioSession() { claimAudioSession() }

    /// Reclama la sesión de audio `.playback` (sin opciones) y la sesión Now Playing.
    /// Sin esto, en dispositivo el sistema nunca elige a la app como fuente Now Playing
    /// y manda la sesión automática del WKWebView ("Spotify Embedded Player").
    /// WebKit puede volver a agarrar la categoría, por eso se re-afirma (throttle 10 s)
    /// en cada publicación. NUNCA tocar `playbackState` por KVC: en dispositivo altera
    /// la elección de la app.
    private func claimAudioSession() {
        let now = Date()
        guard now.timeIntervalSince(lastClaimAt) > 10 else { return }
        lastClaimAt = now
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        session?.becomeActiveIfPossible(completion: nil)
    }

    // MARK: Reproducción local (mismos nombres que el puente Android)

    func play(fileName: String) {
        configureAudioSession()
        setKeepAlive(false)
        currentFile = fileName
        baseElapsed = 0
        startedAt = nil
        let url = MusSchemeHandler.musDir.appendingPathComponent(fileName)
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        // Fin de pista -> el JS avanza a la siguiente (advanceAfterLocalEnded).
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.markPlaying(false)
            self.baseElapsed = 0
            self.onEnded?()
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            guard let self else { return }
            var msg = "no se pudo reproducir el archivo"
            if let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error {
                msg = (err as NSError).localizedDescription
            }
            self.markPlaying(false)
            self.onError?(msg)
        }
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
        setKeepAlive(false)
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentFile = ""
        markPlaying(false)
        baseElapsed = 0
    }

    private func markPlaying(_ playing: Bool) {
        if playing && !isPlayingNow { startedAt = Date() }
        if !playing && isPlayingNow { baseElapsed = elapsedNow(); startedAt = nil }
        isPlayingNow = playing
        pushLocalState()
    }

    private func elapsedNow() -> TimeInterval {
        if let startedAt { return baseElapsed + Date().timeIntervalSince(startedAt) }
        return baseElapsed
    }

    private func pushLocalState() {
        // Formato que espera el JS (igual que Android): "playing|posMs|durMs|file" o "none".
        guard let item = player.currentItem else { onLocalState?("none"); return }
        let dur = (item.duration.seconds.isFinite ? item.duration.seconds : durationSec)
        onLocalState?("\(isPlayingNow)|\(Int(elapsedNow() * 1000))|\(Int(dur * 1000))|\(currentFile)")
    }

    // MARK: Now Playing

    func setMediaInfo(title: String, artist: String, cover: String, durationMs: Double, posMs: Double, playing: Bool, coverBase: String?) {
        let changed = title != self.title || artist != self.artist || cover != self.coverRef
        self.title = title; self.artist = artist; self.coverRef = cover; self.coverBase = coverBase
        self.durationSec = durationMs / 1000
        if playing != isPlayingNow { markPlaying(playing) }
        // Anclar el progreso a la posición real que reporta el JS (SDK/local):
        // el sistema anima la barra desde elapsed+rate, no hace falta republicar posición.
        baseElapsed = posMs / 1000
        startedAt = playing ? Date() : nil
        if changed { loadArtwork(cover: cover) }
        publish()
        setKeepAlive(playing && currentFile.isEmpty)
    }

    /// Mantiene vivo el proceso en segundo plano mientras el SDK suena dentro
    /// del WKWebView (sin esto iOS suspende el WebView y el audio se corta).
    /// Reproduce un WAV de silencio en bucle a volumen 0 con la sesión .playback.
    private func setKeepAlive(_ on: Bool) {
        if !on { keepAlivePlayer?.pause(); return }
        if keepAlivePlayer == nil {
            let item = AVPlayerItem(url: silentWavURL())
            let p = AVPlayer(playerItem: item)
            p.volume = 0
            keepAlivePlayer = p
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak p] _ in
                p?.seek(to: .zero); p?.play()
            }
        }
        keepAlivePlayer?.play()
    }

    private func silentWavURL() -> URL {
        let url = MusSchemeHandler.musDir.appendingPathComponent("keepalive.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let rate = 44100, frames = rate
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .utf8)!); u32(UInt32(36 + frames * 2))
        d.append("WAVEfmt ".data(using: .utf8)!); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .utf8)!); u32(UInt32(frames * 2))
        d.append(Data(count: frames * 2))
        try? d.write(to: url)
        return url
    }

    func clearMedia() {
        setKeepAlive(false)
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *), let m = npModel as? NowPlayingModel {
            m.title = ""; m.isPlaying = false; m.artworkImage = nil
        }
        #endif
        session?.nowPlayingInfoCenter.nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        title = ""; artist = ""; coverRef = ""; artworkImage = nil
    }

    #if canImport(NowPlaying)
    @available(iOS 27.0, *)
    private func syncModel27(_ m: NowPlayingModel) {
        m.title = title
        m.artist = artist
        m.durationSec = durationSec
        m.elapsedSec = elapsedNow()
        m.timestamp = Date()
        m.isPlaying = isPlayingNow
        m.artworkImage = artworkImage
        m.artworkID = "mus-art-" + Self.stableHash(coverRef)
        if title != lastPrimaryTitle, !title.isEmpty {
            lastPrimaryTitle = title
            if let sess = npSession as? MediaSession<NowPlayingModel> {
                Task { try? await sess.requestToBecomeSystemPrimary() }
            }
        }
    }

    #endif

    private func publish() {
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *), let m = npModel as? NowPlayingModel {
            syncModel27(m)
            onDebug?("framework27 titulo=\(!title.isEmpty) portada=\(artworkImage != nil) cat=\(AVAudioSession.sharedInstance().category)")
            return
        }
        #endif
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
        session.nowPlayingInfoCenter.nowPlayingInfo = info
        onDebug?("active=\(session.isActive) can=\(session.canBecomeActive) titulo=\(!title.isEmpty) portada=\(artworkImage != nil) cat=\(AVAudioSession.sharedInstance().category)")
    }

    private func refreshElapsed() {
        if #available(iOS 27.0, *), npModel != nil { return }
        guard !title.isEmpty else { return }
        for center in [session.nowPlayingInfoCenter] {
            guard var info = center.nowPlayingInfo else { continue }
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedNow()
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlayingNow ? 1.0 : 0.0
            center.nowPlayingInfo = info
        }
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
        let hash = Self.stableHash(cover)
        Task {
            if let data = try? await URLSession.shared.data(from: url).0 {
                try? data.write(to: dest)
                if let img = UIImage(data: data) {
                    await MainActor.run { [weak self] in
                        guard let self, Self.stableHash(self.coverRef) == hash else { return }
                        self.artworkImage = img; self.publish(); self.ensureAnimatedClips()
                    }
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
        if #available(iOS 27.0, *), npModel != nil { return }
        registerCommands(MPRemoteCommandCenter.shared())
        registerCommands(session.remoteCommandCenter)
    }

    private func registerCommands(_ center: MPRemoteCommandCenter) {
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
