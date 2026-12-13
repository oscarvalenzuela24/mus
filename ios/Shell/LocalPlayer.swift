import AVFoundation
import MediaPlayer
import UIKit
#if canImport(NowPlaying)
import NowPlaying
#endif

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
    var onStreamAudioTech: ((Innertube.AudioTrack) -> Void)?
    var userVolume: Float = 1.0
    var onLocalAudioTech: ((String) -> Void)?
    var onEnded: ((String) -> Void)?
    var onError: ((String, String) -> Void)?
    var onTallReady: ((String) -> Void)?
    var onConnectState: ((String) -> Void)?
    var onNeedSpotifyToken: (() -> Void)?
    private var wasPlayingBeforeInterruption = false
    private var interruptionActive = false
    private var mediaResetSnapSec: TimeInterval?
    private var mediaResetWasPlaying = false
    private var localItemTokens: [NSObjectProtocol] = []
    private var failedNotified = false
    private var readyNotified = false
    private var publishTimer: Timer?
    private var currentFile = "" { didSet { streamStateLock.lock(); _streamToken = currentFile; streamStateLock.unlock() } }
    private var connectActive = false
    private var connectDeviceId = ""
    private var connectDeviceName = ""
    private var connectLocalSdkDeviceId = ""
    private var connectTrackId = ""
    private var connectAccessToken = ""
    private var connectTokenExpiresAt: Date = .distantPast
    private var connectPollWork: DispatchWorkItem?
    private var connectPausedTimer: DispatchWorkItem?
    private var connectCommandSeq: Int = 0
    private var connectEpoch: Int = 0
    private var connectPausedSince: Date?
    private var connectPollInFlight = false
    private var connectBurstRemaining: [TimeInterval] = []
    private var connectBurstPreTrackId = ""
    private var connectBurstPrePlaying: Bool?
    private var connectLastQueueTrackId = ""
    private var connectLastQueueAt: Date = .distantPast
    private var connectEmptyPolls = 0
    private var connectNullItemRetries = 0
    private var connectBackoffUntil: Date = .distantPast
    private var connectTokenRefreshRequestedAt: Date = .distantPast
    private var connectLastCmdAt: Date = .distantPast
    private lazy var connectSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()
    private var ownsNowPlaying27: Bool { !currentFile.isEmpty || connectActive }
    var isConnectActive: Bool { connectActive }
    var isNativeActive: Bool { !currentFile.isEmpty || connectActive }
    var isOfflineNativeActive: Bool { !currentFile.isEmpty && !currentFile.hasPrefix("stream:") }
    private var currentStreamURL: URL?
    private var currentStreamQuery = ""
    private var currentTrackId = ""
    private var currentStreamHeaders: [String: String] = [:]
    private var currentStreamLocalFile: String? = nil
    private var streamTransitionActive = false
    private var prefetchRequestID: Int = 0 { didSet { streamStateLock.lock(); _prefetchGen = prefetchRequestID; streamStateLock.unlock() } }
    private var prefetchDebounceWork: DispatchWorkItem?
    private var lastFramework27Sig = ""
    private var lastFramework27At: Date = .distantPast
    private let streamStateLock = NSLock()
    private let artSnapLock = NSLock()
    private var _artSnap = ""
    func artSnap() -> String { artSnapLock.lock(); defer { artSnapLock.unlock() }; return _artSnap }
    private var _streamGen = 0
    private var _streamToken = ""
    private var _prefetchGen = 0
    private let streamQueue: OperationQueue = {
        let q = OperationQueue(); q.name = "mus.onlinestream"; q.qualityOfService = .userInitiated; q.maxConcurrentOperationCount = 4; return q
    }()
    private let prefetchQueue: OperationQueue = {
        let q = OperationQueue(); q.name = "mus.onlineprefetch"; q.qualityOfService = .utility; q.maxConcurrentOperationCount = 1; return q
    }()

    private func streamStillCurrent(_ gen: Int, _ tok: String) -> Bool {
        streamStateLock.lock()
        defer { streamStateLock.unlock() }
        return _streamGen == gen && _streamToken == tok
    }

    private func prefetchStillCurrent(_ gen: Int) -> Bool {
        streamStateLock.lock()
        defer { streamStateLock.unlock() }
        return _prefetchGen == gen
    }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var stateWatchTimer: Timer?
    private var itemStatusObs: NSKeyValueObservation?
    private var startedAt: Date?
    private var baseElapsed: TimeInterval = 0
    private var isPlayingNow = false
    private var userWantsPlaying = false // solo lo cambian comandos del usuario (play/pause/resume nativos)
    private var pausedTicks = 0
    private var waitingTicks = 0
    private var lastRescueAt: Date = .distantPast
    private var errStreak = 0 // errores consecutivos en avance nativo (tope 3)
    /// Ensayo aislado (logico, sin tocar AVAudioSession): activar la sesion
    /// clasica para fuente web. APAGADO por defecto; encender solo para
    /// probar si pinta el 3:4 expandido sin cortar el audio al bloquear.
    static let classicTrial = false

    private var title = "", artist = "", coverRef = "", coverBase: String?
    private var durationSec: TimeInterval = 0
    private var artworkImage: UIImage?
    private var generatingHashes = Set<String>()
    private var tallJpegHashes = Set<String>()
    private var lastPrefetchHash: String = ""
    private var prevPrefetchHash: String = ""
    /// Modo de portada elegido en la app: false = A entera (fade), true = B pantalla completa.
    private var artFullBleed = UserDefaults.standard.bool(forKey: "musArtFullBleed")
    private var animCache: [String: AnyObject] = [:]
    private var prefetching = Set<String>()
    private var nextLocalRepeatTrack = false
    private var nextLocalCtx = false
    private var nextLocalList: [MirrorTrack] = []
    var onDJState: ((String) -> Void)?
    private(set) var djActive = false
    private(set) var djMode: OfflineDJMode = .flow
    private(set) var djCrossfadeSec: Double = 6.0
    private var djIsMixing = false
    private var djMixNextTitle = ""
    private var djMixNextArtist = ""
    private var djTotalCount = 0
    private var djFadeOutPlayer: AVPlayer?
    private var djFadeTimer: Timer?
    private var djFadeStartedAt: Date?
    private var djFadePausedElapsed: Double = 0
    private var djFadeHadStarted = false
    private var djFadePausedAt: Date?
    private var djFadeWaitSince: Date?
    private var djFadeDuration: Double = 0
    private var djFadeProgress: Double = 0
    private var djLastPushedProgress: Double = -1
    private var djPlayedFiles: Set<String> = []
    private var djFadeProgress: Double = 0
    private var djLastPushedProgress: Double = -1
    private var djPlayedFiles: Set<String> = []
    private var djFadeProgress: Double = 0
    private var djLastPushedProgress: Double = -1
    private var djPlayedFiles: Set<String> = []
    private var djFadeProgress: Double = 0
    private var djLastPushedProgress: Double = -1
    private var djPlayedFiles: Set<String> = []
    private var djFadeProgress: Double = 0
    private var djLastPushedProgress: Double = -1
    private var djPlayedFiles: Set<String> = []
    private var djFadeOutGain: Float = 1.0
    private var djFadeInGain: Float = 1.0
    private var djTimeObserver: Any?
    private var djPrerolledForFile = ""
    private var djPrerollTargetSec: Double = 0
    private var djPrerollReady = false
    private var djTriggerFiredForFile = ""
    private var djCurrentGain: Float = 1.0
    private var djInMirrorPlay = false
    private var djRefilling = false
    private var djPendingNextAtEmpty = false
    private var djSessionEpoch = 0
    private var artFailAt: [String: Date] = [:]
    private var connectPendingCmd: (path: String, method: String, preferDeviceId: Bool)?
    private var nativeHist: [MirrorTrack] = []
    private var pendingStartMs: Double = 0 // seek inicial: se aplica al quedar .readyToPlay, no antes
    private var resolvedCache: (hash: String, pref: Bool, value: Bool)?
    private let artQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "mus.artclips"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private func enqueueArt(priority: Operation.QueuePriority, qos: QualityOfService, _ block: @escaping () -> Void) {
        let op = BlockOperation(block: block)
        op.queuePriority = priority
        op.qualityOfService = qos
        artQueue.addOperation(op)
    }
    private var keepAlivePlayer: AVQueuePlayer?
    private var keepAliveLooper: AVPlayerLooper?
    private var keepAliveOff: DispatchWorkItem?
    private var keepAliveActive = false
    private var centerTokens: [NSObjectProtocol] = []
    private var session: MPNowPlayingSession?
    private var lastClaimAt: Date = .distantPast
    private var npModel: AnyObject?
    private var npSession: AnyObject?
    private var lastPrimaryTitle = ""
    private var lastWebClassicSig = "" // firma título|artista|hash|playing: no reescribir el centro clásico web si no cambió
    private var webPlaying = false // solo lo pone setMediaInfo (online); no lo voltean interrupcion/ruta
    private var primaryConfirmed = false
    private var lastPrimaryReqAt: Date = .distantPast
    private var primaryInFlight = false
    private var pendingPrimaryForce = false
    private var streamBgTask: UIBackgroundTaskIdentifier = .invalid
    private var streamBgTimeout: DispatchWorkItem?
    private var pausedAt: Date?
    private var primaryPromotedFile = ""
    private var animPromotedHash = ""
    private var lastKeepAliveRecreateAt: Date = .distantPast
    private var deferPublish = false
    private var remoteReassertWork: DispatchWorkItem?
    private var lastOnlineNeighborCover = ""
    private var prevOnlineNeighborCover = ""

    /// Hash estable (djb2) — el `hashValue` de Swift cambia entre ejecuciones
    /// y rompería la caché de clips/portadas entre sesiones.
    /// Hash de portada: usa coverBase canonica si existe (misma portada online
    /// y offline = mismo hash; antes duplicaba caches y regeneraba).
    func artHash() -> String {
        let h = Self.stableHash(coverBase ?? coverRef)
        artSnapLock.lock(); _artSnap = h; artSnapLock.unlock()
        return h
    }

    /// Boton de regeneracion (diagnostico): borra todo art-* y fuerza el
    /// rehecho de tall/clips de la pista actual en primer plano.
    func regenArtworkCache() {
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path) {
            for name in names where name.hasPrefix("art-") {
                try? fm.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
        }
        generatingHashes.removeAll(); tallJpegHashes.removeAll(); animCache.removeAll(); resolvedCache = nil
        lastGoodHash = ""; lastGoodArtwork = nil; lastGoodSqURL = nil; lastGoodTallURL = nil; lastGoodAnimID = ""; lastGoodTjURL = nil; lastGoodFullBleed = false; lastWebClassicSig = ""
        if #available(iOS 27.0, *) { NowPlayingModel.purgePreviewCache() }
        Self.previewCache.removeAllObjects()
        artworkFailedHash = ""
        if artworkImage == nil && !coverRef.isEmpty { loadArtwork(cover: coverRef) }
        if artworkImage != nil { ensureTallJpeg(); ensureAnimatedClips() }
        publish()
    }

    /// UNICO sitio con el nombre del JPEG tall: se nombra por la decision
    /// RESUELTA (Smart Crop v12 automático por portada). v12 rehecha
    /// todo (ventana conjunta + canvas de geometría única). Si un sitio queda con el nombre
    /// viejo, falla en silencio (caché servida para siempre).
    func tallJpegName(_ hash: String, fullBleed: Bool? = nil) -> String { "art-\(hash)_tall15\((fullBleed ?? resolvedFullBleedNow()) ? "b" : "a").jpg" }
    /// Decision resuelta para la portada actual (una por portada: se cachea
    /// por hash+preferencia; sin esto, cada publish repetía la miniatura
    /// de decisión hasta 10 veces por tick).
    /// Solo lectura de caché: NUNCA corre Vision en el hilo llamante (publish/main).
    /// Mientras la decisión async no ha llegado, devuelve false (ambiental).
    func resolvedFullBleedNow() -> Bool {
        let h = artHash()
        // El disco manda: si el _b existe, la cache (posible provisional) no lo pisa.
        if !h.isEmpty {
            let dir = MusSchemeHandler.musDir
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("art-\(h)_3x4v15b.mp4").path)
                || FileManager.default.fileExists(atPath: dir.appendingPathComponent("art-\(h)_tall15b.jpg").path) {
                return true
            }
        }
        if let c = resolvedCache, c.hash == h, c.pref == artFullBleed { return c.value }
        return false
    }

    private var resolvingFullBleedHash = ""

    /// Resuelve la decisión Smart Crop en artQueue y republica al llegar (solo
    /// si la portada sigue siendo la actual). Una inferencia por hash en vuelo.
    @discardableResult
    func resolveFullBleedAsync(image img: UIImage, hash: String) -> Bool {
        let pref = artFullBleed
        // Si ya existe clip 3:4 en disco, esa decision manda sin invocar Vision.
        if let hit = existingTallClip(hash: hash), !tallClipNeedsVision(hash) {
            resolvedCache = (hash, pref, hit.fullBleed)
            return false
        }
        // En background NUNCA correr resolvedFullBleed (devolveria false y envenenaria resolvedCache).
        guard !ArtworkComposer.isBackgrounded, UIApplication.shared.applicationState == .active else { return false }
        if let c = resolvedCache, c.hash == hash, c.pref == pref { return false }
        guard resolvingFullBleedHash != hash else { return false }
        resolvingFullBleedHash = hash
        enqueueArt(priority: .veryHigh, qos: .userInitiated) { [weak self] in
            guard let self else { return }
            let val: Bool
            var provDec = false
            if let cg = ArtworkComposer.normalizedForDecision(img) {
                let decA = ArtworkComposer.resolvedDecision(cg: cg, preferFull: pref, shouldCancel: { [weak self] in self?.artSnap() != hash })
                val = decA.useCrop
                provDec = decA.provisional
                self.onDebug?("seamdec smart15 crop=\(decA.useCrop) conf=\(String(format: "%.2f", decA.confidence)) reason=\(decA.reason)\(decA.provisional ? " provisional" : "") \(decA.stats)")
            } else { val = pref }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.resolvingFullBleedHash == hash { self.resolvingFullBleedHash = "" }
                let prev = self.resolvedCache
                if !provDec { self.resolvedCache = (hash, pref, val) }
                guard self.artHash() == hash else { return }
                let hadNV = self.tallClipNeedsVision(hash)
                if hadNV && !val {
                    // Ambiental final: borrar el _a provisional (mp4+jpeg) para regenerar con la
                    // composicion final. La marca .nv la retira makeClips al escribir el definitivo.
                    let dirN = MusSchemeHandler.musDir
                    try? FileManager.default.removeItem(at: dirN.appendingPathComponent("art-\(hash)_3x4v15a.mp4"))
                    try? FileManager.default.removeItem(at: dirN.appendingPathComponent("art-\(hash)_tall15a.jpg"))
                }
                if prev?.hash != hash || prev?.value != val || hadNV {
                    if #available(iOS 26.0, *) {
                        self.ensureAnimatedClips()
                    } else {
                        self.ensureTallJpeg()
                    }
                    self.publish()
                }
            }
        }
        return true
    }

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
            Task { @MainActor [weak self] in
                guard let self else { return }
                let m = NowPlayingModel()
                m.onCommand = { [weak self] cmd in DispatchQueue.main.async { self?.handleRemoteCommand(cmd) } }
                self.npModel = m
                let sess = MediaSession(m)
                self.npSession = sess
                self.configureRemoteCommands()
                // Sin primacia aqui: el modelo aun no tiene contenido (content==nil).
            }
        } else {
            session = MPNowPlayingSession(players: [player])
            session?.automaticallyPublishesNowPlayingInfo = false
            configureRemoteCommands()
        }
        #else
        session = MPNowPlayingSession(players: [player])
        session?.automaticallyPublishesNowPlayingInfo = false
        configureRemoteCommands()
        #endif
        configureAudioSession()
        ArtworkComposer.warmUpVision() // modelos de Vision cargados antes del primer recorte
        // Pre-arrancar el looper de silencio AHORA (sin audio del SDK todavia):
        // si el primer play() llegara con el SDK sonando, interrumpe a WebKit
        // (pausa a ~1 s) — y al bloquear pasaria lo mismo. Ya sonando, al
        // bloquear no hay ningun arranque nuevo que pueda interrumpirlo.
        ensureKeepAlivePlayer()
        keepAlivePlayer?.play()
        keepAliveActive = true
        if session == nil, let ka = keepAlivePlayer {
            // Sesion CLASICA ligada al looper (un player real sonando, a
            // diferencia de la sesion del framework sin player): en iOS 27
            // publica ahi la metadata del Lock para la fuente web. Si esta
            // sesion desplaza a WebKit y vuelve la pausa en bloqueo, revertir
            // (ver ios/AUDIO-iOS.md §2).
            session = MPNowPlayingSession(players: [player, ka])
            session?.automaticallyPublishesNowPlayingInfo = false
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            self?.checkPlayerTick(fromWallTimer: false)
        }
        // Timer de reloj real: addPeriodicTimeObserver deja de disparar con el player parado en 0:00.
        let watch = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, !self.currentFile.isEmpty else { return }
            self.checkPlayerTick(fromWallTimer: true)
        }
        RunLoop.main.add(watch, forMode: .common)
        stateWatchTimer = watch
        // El WKWebView publica su propia sesión ("Spotify Embedded Player") y puede
        // pisar la nuestra; republicar cada 2 s hace que MPNowPlayingInfoCenter
        // (con título/artista y arte animado) sea el último escritor.
        let publishT = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if (self.webPlaying || (self.connectActive && self.isPlayingNow)) && !self.interruptionActive && UIApplication.shared.applicationState != .active {
                self.ensureKeepAlivePlayer()
                if self.connectActive {
                    if self.keepAlivePlayer?.timeControlStatus != .playing {
                        self.claimAudioSession(force: true)
                        self.keepAlivePlayer?.play()
                    }
                } else if self.keepAlivePlayer?.timeControlStatus != .playing {
                    self.setKeepAlive(true)
                }
            }
            let isActive = UIApplication.shared.applicationState == .active
            if self.artworkImage != nil, !ArtworkComposer.isBackgrounded { self.ensureAnimatedClips() }
            if isActive { LocalServer.shared.ensureRunning() }
            if !self.title.isEmpty { self.publish() }
        }
        RunLoop.main.add(publishT, forMode: .common)
        publishTimer = publishT
        // Al bloquearse/pasar a segundo plano, WebKit puede recuperar la sesión:
        // reclamar de nuevo justo en ese momento para que mande la nuestra.
        observe(UIApplication.willResignActiveNotification) { [weak self] _ in
            guard let self, !self.title.isEmpty else { return }
            // Al bloquear: primacia + keepAlive ya en marcha. Nada de tocar la
            // categoria/sesion compartida con WebKit en este momento (la pausa).
            self.publish()
            self.requestPrimary27(force: !(self.primaryConfirmed && self.lastPrimaryTitle == self.title))
            if self.connectActive && self.isPlayingNow {
                self.ensureConnectKeepAlive(playing: true)
            } else if self.webPlaying {
                self.ensureKeepAlivePlayer(); self.setKeepAlive(true)
            }
        }
        centerTokens.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            ArtworkComposer.setBackgrounded(true)
            if self.connectActive {
                if self.isPlayingNow {
                    self.ensureConnectKeepAlive(playing: true)
                    self.scheduleConnectPoll(delay: min(4.5, max(1.0, self.remainingConnectSec() + 0.85)))
                }
                return
            }
            if !self.webPlaying && self.currentFile.isEmpty && self.title.isEmpty { self.keepAlivePlayer?.pause(); return } // sin audio web ni local: no quedarse en segundo plano en silencio (con titulo web, webPlaying puede ir aun sin poner: NO matar el guardian en la carrera del bloqueo)
            if !self.currentFile.isEmpty && !self.streamTransitionActive && !self.isPlayingNow { return } // nativo pausado: sin keepAlive (el proceso duerme; §41)
            self.ensureKeepAlivePlayer()
            self.setKeepAlive(true)
        })
        centerTokens.append(NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.interruptionActive = false // defensivo: un ended perdido no debe bloquear claim/sync para siempre
            ArtworkComposer.setBackgrounded(false)
            if let img = self.artworkImage {
                let startedAsync = self.resolveFullBleedAsync(image: img, hash: self.artHash())
                if !startedAsync { self.ensureTallJpeg(); self.ensureAnimatedClips() }
            } // completar lo diferido en background (incl. tall B marcado .nv)
            if self.resolvedFullBleedNow(), !self.coverRef.isEmpty {
                let h = self.artHash()
                let d = MusSchemeHandler.musDir.appendingPathComponent(tallJpegName(h))
                let nv = d.deletingPathExtension().appendingPathExtension("nv")
                if FileManager.default.fileExists(atPath: nv.path) {
                    // No borrar el destino: la escritura es atomica y reemplaza;
                    // borrar antes crea una ventana sin tall (parpadeo).
                    try? FileManager.default.removeItem(at: nv)
                    if let img = self.artworkImage { self.ensureTallJpeg(image: img, hash: h) }
                }
            }
            if self.userWantsPlaying, self.player.currentItem != nil, self.player.currentItem?.status != .failed, self.player.timeControlStatus != .playing {
                self.player.play(); self.markPlaying(true)
            } else if self.isPlayingNow, self.player.currentItem != nil, self.player.currentItem?.status != .failed, self.player.timeControlStatus != .playing {
                self.player.play()
            }
            if self.connectActive {
                if self.isPlayingNow { self.ensureConnectKeepAlive(playing: true) }
                self.scheduleConnectPoll(delay: 0.25)
            }
            self.pushLocalState()
            self.requestPrimary27(force: !(self.primaryConfirmed && self.lastPrimaryTitle == self.title))
            self.publish()
        })
        // didBecomeActive: WebKit ya reasento su sesion; repetir el reclamo (idempotente)
        // y completar clips pendientes (actual + vecinos N+1/N-1) ya en estado .active.
        centerTokens.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.artworkImage != nil { self.ensureAnimatedClips() }
            self.preheatNeighborsInForeground()
            if self.connectActive {
                if self.isPlayingNow { self.ensureConnectKeepAlive(playing: true) }
                self.scheduleConnectPoll(delay: 0.3)
            }
            guard !self.title.isEmpty else { return }
            self.requestPrimary27(force: !(self.primaryConfirmed && self.lastPrimaryTitle == self.title))
            if self.webPlaying { self.setKeepAlive(true) }
            self.publish()
        })
        // Interrupciones (llamada, Siri, otra app): pausar y reanudar si toca.
        observe(AVAudioSession.interruptionNotification) { [weak self] note in
            guard let self else { return }
            guard let info = note.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            if self.connectActive {
                if type == .began {
                    self.interruptionActive = true
                    self.keepAlivePlayer?.pause()
                } else if type == .ended {
                    self.interruptionActive = false
                    if self.isPlayingNow {
                        self.ensureConnectKeepAlive(playing: true)
                        self.requestPrimary27(force: true)
                    }
                    self.scheduleConnectPoll(delay: 0.5)
                }
                return
            }
            if type == .began {
                if !self.interruptionActive {
                    self.wasPlayingBeforeInterruption = self.currentFile.isEmpty ? self.webPlaying : self.isPlayingNow
                    self.interruptionActive = true
                    self.userWantsPlaying = false // interrupcion: no reanudar al desbloquear por nuestra cuenta
                }
                if !self.currentFile.isEmpty && self.isPlayingNow { self.pauseDJCrossfadeIfNeeded(); self.player.pause(); self.markPlaying(false) }
                else if self.currentFile.isEmpty && self.webPlaying { self.markPlaying(false) }
            } else if type == .ended {
                let wasBeforeInterruption = self.wasPlayingBeforeInterruption
                let optsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                if opts.contains(.shouldResume), self.wasPlayingBeforeInterruption {
                    if self.currentFile.isEmpty {
                        // Lo que suena es Spotify dentro del WKWebView: reanudar es del JS.
                        self.onMediaCommand?("resume")
                    } else {
                        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
                        try? AVAudioSession.sharedInstance().setActive(true)
                        self.resume()
                    }
                }
                if wasBeforeInterruption {
                    self.requestPrimary27(force: true)
                    if self.currentFile.isEmpty {
                        if opts.contains(.shouldResume) { self.setKeepAlive(true) }
                        else { self.onMediaCommand?("pause"); self.markPlaying(false); self.setKeepAlive(false) }
                    }
                }
                self.wasPlayingBeforeInterruption = false
                self.interruptionActive = false
            }
        }
        // Desconexion de auriculares/BT: pausar y reflejarlo (sin auto-resume).
        observe(AVAudioSession.routeChangeNotification) { [weak self] note in
            guard let self else { return }
            guard let info = note.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                  reason == .oldDeviceUnavailable else { return }
            if self.connectActive { return }
            self.userWantsPlaying = false // auriculares fuera: no reanudar al desbloquear
            if self.currentFile.isEmpty {
                if self.webPlaying || self.keepAliveActive { self.onMediaCommand?("pause"); self.markPlaying(false); self.setKeepAlive(false) }
            } else if self.isPlayingNow {
                self.pause()
            }
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { [weak self] _ in
            guard let self else { return }
            if self.connectActive {
                self.keepAlivePlayer = nil; self.keepAliveLooper = nil
                if self.isPlayingNow { self.ensureConnectKeepAlive(playing: true) }
                return
            }
            if !self.currentFile.isEmpty {
                self.mediaResetSnapSec = self.elapsedNow()
                self.mediaResetWasPlaying = self.isPlayingNow || self.userWantsPlaying
            }
            if self.webPlaying {
                self.keepAlivePlayer = nil; self.keepAliveLooper = nil
                self.ensureKeepAlivePlayer()
                self.setKeepAlive(true)
                self.keepAlivePlayer?.play()
            }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            guard let self else { return }
            if self.connectActive {
                self.lastClaimAt = .distantPast
                self.interruptionActive = false
                self.keepAlivePlayer = nil; self.keepAliveLooper = nil
                if self.isPlayingNow {
                    self.ensureConnectKeepAlive(playing: true)
                    self.requestPrimary27(force: true)
                }
                self.scheduleConnectPoll(delay: 0.5)
                return
            }
            if !self.currentFile.isEmpty {
                self.lastClaimAt = .distantPast
                self.interruptionActive = false
                let snapSec = self.mediaResetSnapSec ?? self.elapsedNow()
                let wasPlaying = self.mediaResetSnapSec != nil ? self.mediaResetWasPlaying : (self.isPlayingNow || self.userWantsPlaying)
                self.mediaResetSnapSec = nil
                self.mediaResetWasPlaying = false
                self.pendingStartMs = snapSec * 1000
                self.failedNotified = false
                self.readyNotified = false
                for token in self.localItemTokens { NotificationCenter.default.removeObserver(token) }
                self.localItemTokens.removeAll()
                let newItem: AVPlayerItem?
                if self.currentFile.hasPrefix("stream:"), let lf = self.currentStreamLocalFile {
                    newItem = AVPlayerItem(url: MusSchemeHandler.musDir.appendingPathComponent(lf))
                } else if self.currentFile.hasPrefix("stream:"), let surl = self.currentStreamURL {
                    newItem = AVPlayerItem(asset: AVURLAsset(url: surl, options: ["AVURLAssetHTTPHeaderFieldsKey": self.currentStreamHeaders]))
                } else if !self.currentFile.hasPrefix("stream:") {
                    newItem = AVPlayerItem(url: MusSchemeHandler.musDir.appendingPathComponent(self.currentFile))
                } else {
                    newItem = nil
                }
                if let newItem {
                    self.player.replaceCurrentItem(with: newItem)
                    self.registerLocalItemObservers(newItem)
                    self.observeItemStatus(newItem)
                    self.claimAudioSession(force: true)
                    if self.djIsMixing { self.cancelDJCrossfade() } else { self.player.volume = (self.djActive ? self.djCurrentGain : 1.0) * self.userVolume }
                    if wasPlaying { self.player.play() }
                    if wasPlaying { self.markPlaying(true) }
                    self.streamAttachAt = Date()
                    self.publish()
                    self.requestPrimary27(force: true)
                } else if self.currentFile.hasPrefix("stream:"), !self.currentStreamQuery.isEmpty {
                    self.playOnlineStream(query: self.currentStreamQuery, title: self.title, artist: self.artist,
                                          cover: self.coverRef, durationMs: self.durationSec * 1000,
                                          startMs: snapSec * 1000, token: self.currentFile, coverBase: self.coverBase, trackId: self.currentTrackId)
                }
                return
            }
            guard self.webPlaying else { return }
            self.keepAlivePlayer = nil; self.keepAliveLooper = nil
            self.ensureKeepAlivePlayer()
            self.setKeepAlive(true)
            self.keepAlivePlayer?.play()
        }
    }

    /// Observer con token retenido (se retira en deinit).
    private func observe(_ name: Notification.Name, _ block: @escaping (Notification) -> Void) {
        centerTokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: block))
    }

    deinit {
        for token in centerTokens { NotificationCenter.default.removeObserver(token) }
        for token in localItemTokens { NotificationCenter.default.removeObserver(token) }
        keepAliveOff?.cancel()
        connectPollWork?.cancel()
        connectPausedTimer?.cancel()
        streamResolveWatchdog?.cancel()
        streamBgTimeout?.cancel()
        prefetchDebounceWork?.cancel()
        stateWatchTimer?.invalidate(); stateWatchTimer = nil
        itemStatusObs?.invalidate(); itemStatusObs = nil
        remoteReassertWork?.cancel()
        publishTimer?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        djFadeTimer?.invalidate(); djFadeTimer = nil
        if let djTimeObserver { player.removeTimeObserver(djTimeObserver) }
        let bgId = streamBgTask
        if bgId != .invalid { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(bgId) } }
    }

    // MARK: Sesión de audio

    private func configureAudioSession() { claimAudioSession() }

    /// Reclama la sesión de audio `.playback` (sin opciones) y la sesión Now Playing.
    /// Sin esto, en dispositivo el sistema nunca elige a la app como fuente Now Playing
    /// y manda la sesión automática del WKWebView ("Spotify Embedded Player").
    /// WebKit puede volver a agarrar la categoría, por eso se re-afirma (throttle 10 s)
    /// en cada publicación. NUNCA tocar `playbackState` por KVC: en dispositivo altera
    /// la elección de la app.
    /// Tick de salud del player: lo disparan el periodic observer, el timer de
    /// reloj real (incluso parado) y el KVO de item.status.
    private func checkPlayerTick(fromWallTimer: Bool) {
        if let item = self.player.currentItem {
            if item.status == .failed, !self.failedNotified {
                self.failedNotified = true
                self.markPlaying(false)
                let failedFile = self.currentFile
                let errMsg = item.error?.localizedDescription ?? "no se pudo reproducir el archivo"
                let httpCode = item.errorLog()?.events.last?.errorStatusCode ?? 0
                self.onDebug?("stream-item-failed tok=\(failedFile) http=\(httpCode) err=\(errMsg)")
                if failedFile.hasPrefix("stream:"), !self.currentStreamQuery.isEmpty {
                    Innertube.invalidateStreamCache(query: self.currentStreamQuery)
                }
                if self.userWantsPlaying, self.retryCurrentStreamOnce(reason: "item-failed", failedFile: failedFile) {
                    return
                }
                var advanced = false
                if UIApplication.shared.applicationState != .active, !failedFile.isEmpty, self.errStreak < 3 {
                    self.errStreak += 1
                    if failedFile.hasPrefix("stream:"), !self.nextLocalList.isEmpty {
                        self.nativeNext()
                        advanced = true
                    } else if !failedFile.hasPrefix("stream:") {
                        self.publish()
                        self.currentFile = ""
                        self.readyNotified = false
                        self.player.replaceCurrentItem(with: nil)
                        self.advanceNativeIfNeeded(endedFile: failedFile, fromError: true)
                        advanced = !self.currentFile.isEmpty
                    }
                }
                if !advanced {
                    self.endStreamTransition(stopKeepAlive: true)
                    self.onError?(errMsg, failedFile)
                }
            } else if item.status == .readyToPlay, !self.readyNotified {
                self.readyNotified = true
                self.streamAttachAt = nil
                self.streamReadyAt = Date()
                self.errStreak = 0
                if self.pendingStartMs > 0 {
                    let seekMs = self.pendingStartMs
                    self.pendingStartMs = 0
                    self.seek(milliseconds: seekMs, cancelDJMix: false)
                }
                let d = self.durationSec
                self.onLocalState?("\(self.isPlayingNow)|\(Int(self.elapsedNow() * 1000))|\(Int(d * 1000))|\(self.currentFile)")
            }
        }
        if self.readyNotified, !self.currentFile.isEmpty, !self.interruptionActive, let item = self.player.currentItem, item.status == .readyToPlay {
            if self.player.timeControlStatus == .playing {
                if !self.isPlayingNow { self.markPlaying(true) }
                if self.currentFile.hasPrefix("stream:"), self.streamTransitionActive || self.streamBgTask != .invalid {
                    self.endStreamTransition(stopKeepAlive: true)
                    self.claimAudioSession(force: true)
                    self.publish()
                    self.requestPrimary27(force: true)
                }
                if self.currentFile.hasPrefix("stream:") {
                    if self.primaryPromotedFile != self.currentFile {
                        self.primaryPromotedFile = self.currentFile
                        self.publish()
                        self.requestPrimary27(force: true)
                    }
                }
                let hNowP = self.artHash()
                if !hNowP.isEmpty, self.animPromotedHash != hNowP, self.existingTallClip(hash: hNowP) != nil {
                    self.animPromotedHash = hNowP
                    self.publish()
                    self.requestPrimary27(force: true)
                }
                self.pausedTicks = 0
                self.waitingTicks = 0
                if let ra = self.streamReadyAt, Date().timeIntervalSince(ra) > 5 {
                    self.streamReadyAt = nil
                    self.streamRetryToken = ""
                }
            } else if self.player.timeControlStatus == .paused {
                self.waitingTicks = 0
                if self.isPlayingNow {
                    self.onDebug?("pausa? rate=\(self.player.rate) tcs=\(self.player.timeControlStatus.rawValue) reason=\(String(describing: self.player.reasonForWaitingToPlay)) want=\(self.userWantsPlaying) bg=\(UIApplication.shared.applicationState.rawValue) fichero=\(!self.currentFile.isEmpty)")
                    self.markPlaying(false)
                }
                if fromWallTimer {
                    self.pausedTicks += 1
                    if self.userWantsPlaying, self.pausedTicks >= 4, Date().timeIntervalSince(self.lastRescueAt) > 5 {
                        self.lastRescueAt = Date()
                        self.onDebug?("rescate play (pausedTicks=\(self.pausedTicks))")
                        self.claimAudioSession(force: true)
                        self.player.play()
                        self.markPlaying(true)
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                    if self.userWantsPlaying, self.pausedTicks >= 40, self.currentFile.hasPrefix("stream:") {
                        self.pausedTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "paused-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.player.pause(); self.player.replaceCurrentItem(with: nil)
                            self.onError?("stream detenido en pausa", stalledFile)
                        }
                    }
                }
            } else if self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate, self.userWantsPlaying, !self.currentFile.isEmpty {
                if fromWallTimer {
                    self.waitingTicks += 1
                    if self.waitingTicks == 8, Date().timeIntervalSince(self.lastRescueAt) > 5 {
                        self.lastRescueAt = Date()
                        self.onDebug?("rescate waiting (sesion?)")
                        self.claimAudioSession(force: true)
                        self.player.play()
                    } else if self.waitingTicks >= 24, self.currentFile.hasPrefix("stream:"), self.currentStreamLocalFile == nil {
                        self.waitingTicks = 0
                        let stalledFile = self.currentFile
                        if !self.retryCurrentStreamOnce(reason: "waiting-stall", failedFile: stalledFile) {
                            self.failedNotified = true
                            self.markPlaying(false)
                            self.endStreamTransition(stopKeepAlive: true)
                            if UIApplication.shared.applicationState != .active, !self.nextLocalList.isEmpty, self.errStreak < 3 {
                                self.errStreak += 1
                                self.nativeNext()
                            } else {
                                self.player.pause(); self.player.replaceCurrentItem(with: nil)
                                self.onError?("stream detenido en buffering", stalledFile)
                            }
                        }
                    }
                }
            }
        }
        if !self.readyNotified, !self.failedNotified, self.currentFile.hasPrefix("stream:"),
           !self.isResolvingStream, self.userWantsPlaying, self.currentStreamLocalFile == nil,
           let attachAt = self.streamAttachAt, Date().timeIntervalSince(attachAt) > 25.0 {
            self.streamAttachAt = nil
            let stalledFile = self.currentFile
            if !self.retryCurrentStreamOnce(reason: "stall-10s", failedFile: stalledFile) {
                self.failedNotified = true
                self.markPlaying(false)
                self.endStreamTransition(stopKeepAlive: true)
                if UIApplication.shared.applicationState != .active, !self.nextLocalList.isEmpty, self.errStreak < 3 {
                    self.errStreak += 1
                    self.nativeNext()
                } else {
                    self.player.pause(); self.player.replaceCurrentItem(with: nil)
                    self.onError?("stream colgado al iniciar", stalledFile)
                }
            }
        }
        self.pushLocalState()
        self.refreshElapsed()
    }

    private func claimAudioSession(force: Bool = false) {
        if !ownsNowPlaying27 && !title.isEmpty { return }
        if interruptionActive { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastClaimAt) > 10 else { return }
        let s = AVAudioSession.sharedInstance()
        let needsReconfig = s.category != .playback || (force && ownsNowPlaying27 && (s.mode != .default || !s.categoryOptions.isEmpty))
        if !needsReconfig {
            do { try s.setActive(true); lastClaimAt = now } catch {
                onDebug?("audio-session-err active: \(error.localizedDescription)")
            }
            if ownsNowPlaying27 {
                let classicOK: Bool = if #available(iOS 27.0, *) { npModel == nil } else { true }
                if classicOK { session?.becomeActiveIfPossible(completion: nil) }
            }
            return
        }
        do {
            try s.setCategory(.playback, mode: .default, options: [])
            try s.setActive(true)
            lastClaimAt = now
        } catch {
            onDebug?("audio-session-err cat: \(error.localizedDescription)")
            return
        }
        if ownsNowPlaying27 {
            let classicOK: Bool = if #available(iOS 27.0, *) { npModel == nil } else { true }
            if classicOK { session?.becomeActiveIfPossible(completion: nil) }
        }
    }

    // MARK: Reproducción local (mismos nombres que el puente Android)

    func play(fileName: String, startMs: Double = 0, durationMs: Double = 0) {
        // Validar ANTES de tocar el estado: un nombre ausente no debe
        // marcar como pausado ni vaciar la duración de un AVPlayer que
        // sigue reproduciendo la pista previa.
        let url = MusSchemeHandler.musDir.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if !failedNotified { onError?("no se encontro el archivo", fileName) } /* sin doble onError si el que llama ya notificó */
            return
        }
        if connectActive { exitConnectMode(clearCard: false, stopKeepAlive: false) }
        if !djInMirrorPlay {
            if djActive { stopOfflineDJMode(keepPlayback: true) }
            else { cancelDJCrossfade(); player.volume = userVolume }
        }
        wasPlayingBeforeInterruption = false
        interruptionActive = false
        streamAttachAt = nil
        streamRetryToken = ""
        streamRequestID += 1
        isResolvingStream = false
        currentStreamLocalFile = nil
        prefetchDebounceWork?.cancel(); prefetchDebounceWork = nil
        endStreamTransition(stopKeepAlive: false)
        pausedAt = nil; primaryPromotedFile = ""; animPromotedHash = ""; gateSince = nil; gateHash = ""
        currentStreamQuery = ""; currentTrackId = ""
        configureAudioSession()
        keepAliveOff?.cancel(); keepAliveOff = nil; keepAliveActive = true // el looper ya suena o no: no programar su apagado al sonar un local
        failedNotified = false
        readyNotified = false
        pausedTicks = 0; waitingTicks = 0
        pendingStartMs = max(0, startMs)
        baseElapsed = max(0, startMs / 1000)
        startedAt = nil
        if fileName != currentFile { durationSec = max(0, durationMs) / 1000 } // solo duración verificada (dlmeta); sin ella, desconocida: no la anterior
        else if durationSec <= 0, durationMs > 0 { durationSec = durationMs / 1000 }
        webPlaying = false
        currentStreamURL = nil; currentStreamHeaders = [:]
        currentFile = fileName
        lastClaimAt = .distantPast
        claimAudioSession() // ya con la fuente local marcada: activa la sesion para esta pista
        for token in localItemTokens { NotificationCenter.default.removeObserver(token) }
        localItemTokens.removeAll()
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        registerLocalItemObservers(item)
        observeItemStatus(item)
        // El seek inicial NO se lanza aquí (el ítem aún no está .readyToPlay):
        // lo aplica el timeObserver al quedar listo (pendingStartMs).
        userWantsPlaying = true
        if djActive && djIsMixing {
            player.volume = 0.0
        } else {
            player.volume = (djActive ? djCurrentGain : 1.0) * userVolume
        }
        player.play()
        markPlaying(true)
        if item.status == .failed {
            failedNotified = true
            markPlaying(false)
            onError?(item.error?.localizedDescription ?? "no se pudo reproducir el archivo", fileName)
        } else {
            preheatNeighborsInForeground()
        }
        // La portada/pista se anuncia desde setMediaInfo (JS conoce título y artista).
    }

    /// Streaming online NATIVO (AVPlayer + URL AAC de YouTube Music): al sonar
    /// en nuestro player, iOS 27 concede primacía al framework y el clip 3:4 se
    /// expande en el Lock. El token `stream:<gen>` lo genera JS (único por play):
    /// currentFile lo lleva, los observers lo reportan y JS avanza la cola.
    /// JS NUNCA publica espejo para streams (nextLocalList queda vacío a propósito).
    /// Parsea el prefijo interno "__local__:<fname>\n<query>" que permite sonar
    /// una copia descargada manteniendo currentFile = "stream:..." (sin salir de la playlist).
    private static func parseLocalBacking(_ raw: String) -> (localFile: String?, query: String) {
        guard raw.hasPrefix("__local__:") else { return (nil, raw) }
        let rest = String(raw.dropFirst("__local__:".count))
        if let nl = rest.firstIndex(of: "\n") {
            let lf = String(rest[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            let q = String(rest[rest.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (lf.isEmpty ? nil : lf, q)
        }
        return (rest.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }

    /// Reintento unico por token ante URL caducada/403 o cuelgue de arranque:
    /// invalida la cache Innertube y vuelve a resolver desde la posicion actual.
    private func retryCurrentStreamOnce(reason: String, failedFile: String) -> Bool {
        guard failedFile.hasPrefix("stream:"),
              currentStreamLocalFile == nil,
              !currentStreamQuery.isEmpty,
              streamRetryToken != failedFile else { return false }
        streamRetryToken = failedFile
        Innertube.invalidateStreamCache(query: currentStreamQuery)
        let resumeMs = elapsedNow() * 1000.0
        onDebug?("stream-retry(\(reason)) tok=\(failedFile) ms=\(Int(resumeMs))")
        playOnlineStream(query: currentStreamQuery, title: title, artist: artist,
                         cover: coverRef, durationMs: durationSec * 1000.0,
                         startMs: resumeMs, token: failedFile,
                         coverBase: coverBase, trackId: currentTrackId)
        return true
    }

    func playOnlineStream(query: String, title: String, artist: String, cover: String,
                          durationMs: Double, startMs: Double = 0, token: String, coverBase: String? = nil, trackId: String = "") {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, token.hasPrefix("stream:") else { onError?("stream sin query o token invalido", token); return }
        let parsed = Self.parseLocalBacking(trimmed)
        let localSafe: String? = {
            guard let lf = parsed.localFile,
                  let safe = MusSchemeHandler.safeName(lf),
                  FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent(safe).path) else { return nil }
            return safe
        }()
        let realQuery = parsed.query
        guard localSafe != nil || !realQuery.isEmpty else { onError?("stream sin copia local ni query", token); return }
        if connectActive { exitConnectMode(clearCard: false, stopKeepAlive: false) }
        if djActive { stopOfflineDJMode(keepPlayback: true) }
        if token != streamRetryToken { streamRetryToken = "" }
        streamAttachAt = nil
        currentTrackId = trackId

        streamRequestID += 1
        let reqID = streamRequestID
        streamResolveWatchdog?.cancel()
        let wdStream = DispatchWorkItem { [weak self] in
            guard let self, self.streamRequestID == reqID, self.isResolvingStream else { return }
            self.isResolvingStream = false
            self.streamRequestID += 1 // invalida el cancelCheck de la operación en curso
            self.onDebug?("stream-resolve-timeout tok=\(token)")
            if self.retryCurrentStreamOnce(reason: "resolve-timeout", failedFile: token) { return }
            self.failedNotified = true
            self.markPlaying(false)
            self.endStreamTransition(stopKeepAlive: true)
            if UIApplication.shared.applicationState != .active, !self.nextLocalList.isEmpty, self.errStreak < 3 {
                self.errStreak += 1
                self.nativeNext()
            } else {
                self.onError?("timeout de resolucion online", token)
            }
        }
        streamResolveWatchdog = wdStream
        DispatchQueue.main.asyncAfter(deadline: .now() + 35, execute: wdStream)
        prefetchDebounceWork?.cancel(); prefetchDebounceWork = nil
        prefetchRequestID += 1

        // Si tiene copia local en disco: sonar directo el .m4a conservando token stream: y espejo de playlist.
        if let safe = localSafe {
            streamResolveWatchdog?.cancel(); streamResolveWatchdog = nil
            isResolvingStream = false
            pausedAt = nil; primaryPromotedFile = ""; animPromotedHash = ""
            endStreamTransition(stopKeepAlive: true)
            resetPlayerPreservingMirror(keepAliveDuringTransition: false)
            currentStreamQuery = realQuery
            currentStreamLocalFile = safe
            onDebug?("stream-local tok=\(token) lf=\(safe) lista=\(nextLocalList.count) hist=\(nativeHist.count) bg=\(UIApplication.shared.applicationState != .active)")
            let localTechURL = MusSchemeHandler.musDir.appendingPathComponent(safe)
            Task.detached(priority: .utility) { [weak self] in
                let tech = await AudioTechInspector.inspectLocalFile(at: localTechURL, source: "Descarga local")
                await MainActor.run { [weak self] in
                    guard let self, self.currentFile == token else { return }
                    self.onLocalAudioTech?(tech)
                }
            }

            if !self.coverRef.isEmpty, self.coverRef != cover { prevOnlineNeighborCover = self.coverRef }
            deferPublish = true
            webPlaying = false
            let effCover = cover.isEmpty ? (safe as NSString).deletingPathExtension + ".jpg" : cover
            let newBase = Self.canonicalCoverBase(coverBase ?? effCover)
            let sameCover = (newBase != nil && newBase == self.coverBase) && self.artworkImage != nil
            self.title = title
            self.artist = artist
            self.coverRef = effCover
            self.coverBase = newBase
            self.durationSec = durationMs > 0 ? durationMs / 1000.0 : 0
            if !sameCover {
                self.artworkImage = nil
                self.resolvedCache = nil
            }
            currentFile = token
            pendingStartMs = max(0, startMs)
            baseElapsed = startMs > 0 ? startMs / 1000.0 : 0
            startedAt = nil
            userWantsPlaying = true
            pausedTicks = 0; waitingTicks = 0
            failedNotified = false
            readyNotified = false

            for t in localItemTokens { NotificationCenter.default.removeObserver(t) }
            localItemTokens.removeAll()
            lastClaimAt = .distantPast
            claimAudioSession(force: true)
            configureRemoteCommands()
            let item = AVPlayerItem(url: MusSchemeHandler.musDir.appendingPathComponent(safe))
            registerLocalItemObservers(item)
            observeItemStatus(item)
            player.replaceCurrentItem(with: item)
            player.play()
            markPlaying(true)
            if !effCover.isEmpty && (!sameCover || artworkImage == nil) {
                loadArtwork(cover: effCover)
            } else if let img = artworkImage {
                let startedAsync = resolveFullBleedAsync(image: img, hash: artHash())
                if !startedAsync { ensureTallJpeg(); ensureAnimatedClips() }
            }
            deferPublish = false
            pushLocalState()
            publish()
            requestPrimary27(force: true)
            preheatNeighborsInForeground()
            return
        }

        isResolvingStream = true
        pausedAt = nil; primaryPromotedFile = ""; animPromotedHash = ""
        beginStreamBackgroundTask()
        // Mantener keepAlivePlayer activo SOLO durante el hueco HTTPS hasta .playing.
        resetPlayerPreservingMirror(keepAliveDuringTransition: true)
        currentStreamQuery = realQuery
        currentStreamLocalFile = nil
        onDebug?("stream-start tok=\(token) lista=\(nextLocalList.count) hist=\(nativeHist.count) bg=\(UIApplication.shared.applicationState != .active)")

        if !self.coverRef.isEmpty, self.coverRef != cover { prevOnlineNeighborCover = self.coverRef }
        deferPublish = true
        webPlaying = false
        let newBase = Self.canonicalCoverBase(coverBase ?? cover)
        let sameCover = (newBase != nil && newBase == self.coverBase) && self.artworkImage != nil
        self.title = title
        self.artist = artist
        self.coverRef = cover
        self.coverBase = newBase
        self.durationSec = durationMs > 0 ? durationMs / 1000.0 : 0
        if !sameCover {
            self.artworkImage = nil
            self.resolvedCache = nil
        }

        currentStreamURL = nil; currentStreamHeaders = [:]
        currentFile = token
        pendingStartMs = max(0, startMs)
        baseElapsed = startMs > 0 ? startMs / 1000.0 : 0
        startedAt = nil // sin reloj en vacio mientras resuelve; arranca al adjuntar el item (§44)
        userWantsPlaying = true
        pausedTicks = 0; waitingTicks = 0
        failedNotified = false
        readyNotified = false
        markPlaying(true)

        for t in localItemTokens { NotificationCenter.default.removeObserver(t) }
        localItemTokens.removeAll()
        lastClaimAt = .distantPast
        claimAudioSession(force: true)
        configureRemoteCommands()
        if !cover.isEmpty && (!sameCover || artworkImage == nil) {
            loadArtwork(cover: cover)
        } else if let img = artworkImage {
            let startedAsync = resolveFullBleedAsync(image: img, hash: artHash())
            if !startedAsync { ensureTallJpeg(); ensureAnimatedClips() }
        }
        deferPublish = false
        pushLocalState()
        publish()
        // No forzar requestPrimary27 antes de tener AVPlayerItem (si ya era primaria se conserva;
        // al pasar a .playing el timeObserver la reafirma una sola vez sin ruido intermedio).
        preheatNeighborsInForeground()

        streamQueue.cancelAllOperations() // los encolados superados nunca arrancan (§67)
        streamQueue.addOperation { [weak self] in
            guard let self else { return }
            let cancelCheck: () -> Bool = { [weak self] in
                guard let self else { return true }
                return !self.streamStillCurrent(reqID, token)
            }
            if cancelCheck() { return }
            do {
                let track = try Innertube.resolveBestOnlineAudio(query: realQuery, expectedMs: durationMs, shouldCancel: cancelCheck, trackId: trackId)
                guard let url = URL(string: track.url) else {
                    throw NSError(domain: "mus", code: -2, userInfo: [NSLocalizedDescriptionKey: "URL de stream inválida"])
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.streamRequestID == reqID, self.currentFile == token else { return }
                    self.streamResolveWatchdog?.cancel(); self.streamResolveWatchdog = nil
                    self.isResolvingStream = false
                    self.currentStreamURL = url
                    self.currentStreamHeaders = track.headers
                    let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": track.headers])
                    let item = AVPlayerItem(asset: asset)
                    item.preferredForwardBufferDuration = 15
                    self.player.automaticallyWaitsToMinimizeStalling = true
                    self.registerLocalItemObservers(item)
                    self.observeItemStatus(item)
                    self.player.replaceCurrentItem(with: item)
                    self.streamAttachAt = Date()
                    if self.durationSec <= 0, track.lengthMs > 0 { self.durationSec = track.lengthMs / 1000.0 }
                    self.claimAudioSession(force: true)
                    self.configureRemoteCommands()
                    if self.userWantsPlaying {
                        self.startedAt = Date()
                        self.player.play()
                        self.markPlaying(true)
                        self.requestPrimary27(force: true)
                    } else {
                        self.player.pause()
                        self.markPlaying(false)
                        self.endStreamTransition(stopKeepAlive: true)
                    }
                    self.onDebug?("stream-ready tok=\(token) mime=\(track.mime) want=\(self.userWantsPlaying)")
                    self.onStreamAudioTech?(track)
                    self.publish()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.streamRequestID == reqID, self.currentFile == token else { return }
                    self.streamResolveWatchdog?.cancel(); self.streamResolveWatchdog = nil
                    self.isResolvingStream = false
                    if (error as NSError).localizedDescription == "cancelled" { return }
                    self.onDebug?("stream-err tok=\(token) msg=\(error.localizedDescription)")
                    if self.retryCurrentStreamOnce(reason: "resolve-err", failedFile: token) { return }
                    if UIApplication.shared.applicationState != .active, !self.nextLocalList.isEmpty, self.errStreak < 3 {
                        self.errStreak += 1
                        self.nativeNext()
                        return
                    }
                    self.endStreamTransition(stopKeepAlive: true)
                    self.failedNotified = true
                    self.markPlaying(false)
                    self.onError?(error.localizedDescription, token)
                }
            }
        }
    }

    /// Precarga URL+portada de la siguiente pista online (resolución cacheada 45 min).
    func prefetchOnlineStream(query: String, coverUrl: String, expectedMs: Double, trackId: String = "") {
        if !coverUrl.isEmpty {
            lastOnlineNeighborCover = coverUrl
            prefetchCover(urlString: coverUrl)
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        prefetchDebounceWork?.cancel()
        prefetchRequestID += 1
        let pID = prefetchRequestID
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.prefetchRequestID == pID else { return }
            self.prefetchQueue.addOperation { [weak self] in
                _ = try? Innertube.resolveBestOnlineAudio(query: q, expectedMs: expectedMs, shouldCancel: { [weak self] in
                    guard let self else { return true }
                    return !self.prefetchStillCurrent(pID)
                }, trackId: trackId)
            }
        }
        prefetchDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    struct MirrorTrack: Codable {
        let f: String; let t: String; let a: String; let c: String; let d: Double
        let q: String?; let id: String?; let lf: String?
        init(f: String, t: String, a: String, c: String, d: Double, q: String? = nil, id: String? = nil, lf: String? = nil) {
            self.f = f; self.t = t; self.a = a; self.c = c; self.d = d; self.q = q; self.id = id; self.lf = lf
        }
    }
    struct QueueMirror: Codable {
        let cur: String; let rep: Int; let ctx: Int; let list: [MirrorTrack]
        let hist: [MirrorTrack]?
    }
    func setNextLocal(file: String, repeatTrack: Bool) {
        if djActive { return } // En DJ Offline, Swift gobierna la cola inteligente
        guard let data = file.data(using: .utf8),
              let m = try? JSONDecoder().decode(QueueMirror.self, from: data) else {
            if UIApplication.shared.applicationState != .active, !currentFile.isEmpty { return } // no borrar el espejo vivo por un JSON roto en 2º plano
            nextLocalRepeatTrack = false; nextLocalList = []; nextLocalCtx = false; nativeHist = []; mirrorIdxFile = ""
            return
        }
        // JS dormido (§43): solo se descarta un espejo con cursor rancio (de otra
        // pista); uno fresco (cur = lo que suena o su espejo) se acepta tambien
        // bloqueado: publicarlo tras el race de pausa/hidratación es lo normal.
        if UIApplication.shared.applicationState != .active, !currentFile.isEmpty, m.cur != currentFile, m.cur != mirrorIdxFile { return }
        if let h = m.hist {
            nativeHist = h
        } else if m.cur != currentFile, !m.cur.isEmpty {
            nativeHist = []
        }
        mirrorIdxFile = m.cur
        nextLocalRepeatTrack = m.rep == 1
        nextLocalCtx = m.ctx == 1
        nextLocalList = m.list
        if let next = nextLocalList.first, let q = next.q, !q.isEmpty, (next.lf ?? "").isEmpty {
            prefetchOnlineStream(query: q, coverUrl: next.c, expectedMs: next.d, trackId: next.id ?? "")
        }
        preheatNeighborsInForeground()
    }

    /// Base canónica de portada para el hash: nombre de fichero si la
    /// referencia es local (musapp:// o http://127.0.0.1/local/...), nil si
    /// es remota. Sin esto, artHash() hasheaba la URL completa y nunca
    /// encontraba el JPEG tall ni los clips (generados por nombre).
    /// Identidad de portada por IMAGEN (no por tamaño de URL ni por canción):
    /// - local `alb-<id>.jpg` (descargas nuevas) -> `<id>`
    /// - local `<fichero>.jpg` heredado -> nombre (compatibilidad)
    /// - remota (i.scdn.co u otra) -> último segmento sin extensión (el id de
    ///   imagen es común a 640/300/64)
    /// Así la misma portada online y offline comparte artHash: un análisis y
    /// un par de clips por álbum, no por pista.
    private static func canonicalCoverBase(_ cover: String) -> String? {
        if cover.isEmpty { return nil }
        if cover.hasPrefix("musapp://") || (cover.hasPrefix("http://127.0.0.1") && cover.contains("/local/")) {
            let pathPart = URL(string: cover)?.path ?? cover
            if pathPart.hasPrefix("/local/") {
                guard let name = MusSchemeHandler.safeName(String(pathPart.dropFirst("/local/".count))) else { return nil }
                return Self.albumToken(ofLocalName: name)
            }
            return nil
        }
        if let url = URL(string: cover), url.scheme == "http" || url.scheme == "https" {
            let stem = url.deletingPathExtension().lastPathComponent
            if !stem.isEmpty { return "img-" + stem }
            return nil
        }
        if !cover.contains("://"), let name = MusSchemeHandler.safeName(cover) { return Self.albumToken(ofLocalName: name) }
        return nil
    }

    private static func albumToken(ofLocalName name: String) -> String {
        if name.hasPrefix("alb-") {
            return "img-" + String((name as NSString).deletingPathExtension.dropFirst(4))
        }
        return name
    }

    private func currentMirrorTrack() -> MirrorTrack {
        let isStream = currentFile.hasPrefix("stream:")
        return MirrorTrack(f: currentFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                           q: isStream && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                           id: isStream && !currentTrackId.isEmpty ? currentTrackId : nil,
                           lf: isStream ? currentStreamLocalFile : nil)
    }

    private func playMirror(_ tr: MirrorTrack) {
        djPendingNextAtEmpty = false
        // Pista de playlist online (con copia local o streaming HTTPS): SIEMPRE
        // conserva el token stream: y el espejo de la playlist online.
        if tr.f.hasPrefix("stream:") {
            if djActive { stopOfflineDJMode(keepPlayback: true) }
            mirrorIdxFile = tr.f
            var qArg = tr.q ?? ""
            if let lf = tr.lf, !lf.isEmpty,
               let safe = MusSchemeHandler.safeName(lf),
               FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent(safe).path) {
                qArg = "__local__:\(safe)\n\(qArg)"
            }
            if !qArg.isEmpty {
                playOnlineStream(query: qArg, title: tr.t, artist: tr.a, cover: tr.c,
                                 durationMs: tr.d, startMs: 0, token: tr.f, coverBase: nil, trackId: tr.id ?? "")
                currentTrackId = tr.id ?? ""
                if let next = nextLocalList.first, let nq = next.q, !nq.isEmpty, (next.lf ?? "").isEmpty {
                    prefetchOnlineStream(query: nq, coverUrl: next.c, expectedMs: next.d, trackId: next.id ?? "")
                }
                return
            }
            onError?("stream sin query en espejo", tr.f)
            return
        }
        // Offline puro (sin prefijo stream:)
        currentStreamQuery = ""
        currentStreamLocalFile = nil
        currentTrackId = tr.id ?? ""
        deferPublish = true
        let nextCover = tr.c.isEmpty ? (tr.f as NSString).deletingPathExtension + ".jpg" : tr.c
        let nextBase = Self.canonicalCoverBase(nextCover)
        let sameCover = (nextBase != nil && nextBase == self.coverBase) && self.artworkImage != nil
        title = tr.t; artist = tr.a
        coverRef = nextCover
        coverBase = nextBase
        if !sameCover {
            artworkImage = nil
            resolvedCache = nil
        }
        // Audio primero: currentFile queda poblado ANTES de loadArtwork, para que
        // su publish vaya a syncModel27 (no a la limpieza web con currentFile="").
        mirrorIdxFile = tr.f
        djInMirrorPlay = true
        djPrerolledForFile = ""; djTriggerFiredForFile = ""; djPrerollReady = false
        let djStartMs = djActive ? OfflineDJ.shared.introStartMs(for: tr.f, mode: djMode) : 0
        djCurrentGain = djActive ? OfflineDJ.shared.gain(for: tr.f) : 1.0
        if djActive { djPlayedFiles.insert(tr.f) }
        if djActive { djPlayedFiles.insert(tr.f) }
        if djActive { djPlayedFiles.insert(tr.f) }
        if djActive { djPlayedFiles.insert(tr.f) }
        if djActive { djPlayedFiles.insert(tr.f) }
        play(fileName: tr.f, startMs: djStartMs, durationMs: tr.d)
        djInMirrorPlay = false
        if djActive {
            replenishDJQueueIfNeeded()
            pushDJState()
        }
        if !sameCover { loadArtwork(cover: coverRef) }
        else if artworkImage != nil { ensureAnimatedClips() }
        deferPublish = false
        publish()
        preheatNeighborsInForeground()
    }

    private func advanceNativeIfNeeded(endedFile: String, fromError: Bool = false) {
        if endedFile.hasPrefix("stream:") {
            let shouldRepeatStream = !fromError && (nextLocalRepeatTrack || (nextLocalCtx && nextLocalList.first?.f == endedFile))
            if UIApplication.shared.applicationState != .active, shouldRepeatStream {
                var qRep = currentStreamQuery
                if let lf = currentStreamLocalFile, !lf.isEmpty { qRep = "__local__:\(lf)\n\(qRep)" }
                if !qRep.isEmpty {
                    playOnlineStream(query: qRep, title: title, artist: artist, cover: coverRef,
                                     durationMs: durationSec * 1000, startMs: 0, token: endedFile, coverBase: coverBase, trackId: currentTrackId)
                    return
                }
            }
            // Bloqueado y con espejo: Swift avanza solo (el observer suprime el
            // onEnded a JS si avanzo). En foreground o sin espejo: manda JS.
            guard UIApplication.shared.applicationState != .active, (!nextLocalRepeatTrack || fromError),
                  let firstStream = nextLocalList.first, firstStream.f != endedFile else { return }
        }
        if !fromError, nextLocalRepeatTrack, !endedFile.isEmpty {
            let dKeepMs = durationSec * 1000
            play(fileName: endedFile, durationMs: dKeepMs) // repite sin tocar el espejo (sigue siendo el mismo)
            return
        }
        // §79: el tema acabado entra en historial ANTES del guard de cola vacia
        // (si no, al reponer cola DJ podia repetirse al instante).
        if !endedFile.isEmpty {
            nativeHist.append(MirrorTrack(f: endedFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                                      q: endedFile.hasPrefix("stream:") && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                                      id: endedFile.hasPrefix("stream:") && !currentTrackId.isEmpty ? currentTrackId : nil,
                                      lf: endedFile.hasPrefix("stream:") ? currentStreamLocalFile : nil))
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        // §79: el tema acabado entra en historial ANTES del guard de cola vacia
        // (si no, al reponer cola DJ podia repetirse al instante).
        if !endedFile.isEmpty {
            nativeHist.append(MirrorTrack(f: endedFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                                      q: endedFile.hasPrefix("stream:") && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                                      id: endedFile.hasPrefix("stream:") && !currentTrackId.isEmpty ? currentTrackId : nil,
                                      lf: endedFile.hasPrefix("stream:") ? currentStreamLocalFile : nil))
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        // §79: el tema acabado entra en historial ANTES del guard de cola vacia
        // (si no, al reponer cola DJ podia repetirse al instante).
        if !endedFile.isEmpty {
            nativeHist.append(MirrorTrack(f: endedFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                                      q: endedFile.hasPrefix("stream:") && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                                      id: endedFile.hasPrefix("stream:") && !currentTrackId.isEmpty ? currentTrackId : nil,
                                      lf: endedFile.hasPrefix("stream:") ? currentStreamLocalFile : nil))
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        // §79: el tema acabado entra en historial ANTES del guard de cola vacia
        // (si no, al reponer cola DJ podia repetirse al instante).
        if !endedFile.isEmpty {
            nativeHist.append(MirrorTrack(f: endedFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                                      q: endedFile.hasPrefix("stream:") && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                                      id: endedFile.hasPrefix("stream:") && !currentTrackId.isEmpty ? currentTrackId : nil,
                                      lf: endedFile.hasPrefix("stream:") ? currentStreamLocalFile : nil))
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        // §79: el tema acabado entra en historial ANTES del guard de cola vacia
        // (si no, al reponer cola DJ podia repetirse al instante).
        if !endedFile.isEmpty {
            nativeHist.append(MirrorTrack(f: endedFile, t: title, a: artist, c: coverRef, d: durationSec * 1000,
                                      q: endedFile.hasPrefix("stream:") && !currentStreamQuery.isEmpty ? currentStreamQuery : nil,
                                      id: endedFile.hasPrefix("stream:") && !currentTrackId.isEmpty ? currentTrackId : nil,
                                      lf: endedFile.hasPrefix("stream:") ? currentStreamLocalFile : nil))
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        guard let first = nextLocalList.first else {
            if djActive {
                djPendingNextAtEmpty = true
                replenishDJQueueIfNeeded()
                return
            }
            // Sin lista: con repeat-context no hay espejo que recargar (JS
            // reconcilia al despertar); sin el, fin de cola limpio. El
            // fallback por directorio SOLO si nunca hubo espejo.
            if mirrorCurrentFile.isEmpty { userWantsPlaying = false }
            return
        }
        if first.f == endedFile {
            // Unico tema en repeat-context: envolver = repetir
            if nextLocalCtx { let dKeepMs = durationSec * 1000; play(fileName: endedFile, durationMs: dKeepMs) }
            else { userWantsPlaying = false }
            return
        }
        nextLocalList.removeFirst()
        playMirror(first)
    }

    private func nativeNext() {
        djPendingNextAtEmpty = false
        if djIsMixing { cancelDJCrossfade() }
        // Next MANUAL siempre salta (repeat-track solo aplica al fin natural).
        guard let first = nextLocalList.first else { return }
        if !currentFile.isEmpty {
            nativeHist.append(currentMirrorTrack())
            if nativeHist.count > 100 { nativeHist.removeFirst() }
        }
        nextLocalList.removeFirst()
        playMirror(first)
    }

    private func nativePrev() {
        djPendingNextAtEmpty = false
        if djIsMixing { cancelDJCrossfade() }
        // Reinicio solo con reloj fiable (duracion conocida y item listo);
        // con duracion 0 el extrapolado miente y reiniciaria de mas.
        let reliable = durationSec > 0 && player.currentItem?.status == .readyToPlay
        if !currentFile.isEmpty, reliable, elapsedNow() > 3 { seek(milliseconds: 0); return }
        guard let prev = nativeHist.popLast() else {
            // Sin historial: fallback por directorio SOLO sin espejo válido
            // (con espejo, el directorio sacaría de la playlist descargada).
            if mirrorIdxFile.isEmpty { fallbackPrevByDir() }
            return
        }
        if !currentFile.isEmpty {
            // Guardar la saliente al frente: next tras prev no salta una pista.
            nextLocalList.insert(currentMirrorTrack(), at: 0)
        }
        playMirror(prev)
    }

    /// Fallback sin espejo ni historial: orden de directorio (alfabetico).
    /// Solo red de seguridad en Lock dormido; JS reconcilia al despertar.
    private func fallbackDirList() -> [String] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
        return names.filter {
            !$0.hasPrefix("art-") && $0 != "keepalive.wav" && !$0.contains(".part") &&
            ($0.hasSuffix(".m4a") || $0.hasSuffix(".mp3") || $0.hasSuffix(".ogg")) && !($0.lowercased().hasSuffix(".webm"))
        }.sorted()
    }

    private func fallbackNextByDir() {
        let cur = currentFile.isEmpty ? mirrorCurrentFile : currentFile
        let list = fallbackDirList()
        guard let i = list.firstIndex(of: cur), i + 1 < list.count else { return }
        if !currentFile.isEmpty { nativeHist.append(currentMirrorTrack()) }
        let nf = list[i + 1]
        deferPublish = true
        title = (nf as NSString).deletingPathExtension; artist = ""; coverRef = ""; coverBase = nil; durationSec = 0; artworkImage = nil; resolvedCache = nil
        mirrorIdxFile = nf
        play(fileName: nf)
        loadArtwork(cover: (nf as NSString).deletingPathExtension + ".jpg")
        deferPublish = false
        publish()
    }

    private func fallbackPrevByDir() {
        let cur = currentFile.isEmpty ? mirrorCurrentFile : currentFile
        let list = fallbackDirList()
        guard let i = list.firstIndex(of: cur), i > 0 else { return }
        let pf = list[i - 1]
        if !currentFile.isEmpty {
            nextLocalList.insert(MirrorTrack(f: currentFile, t: title, a: artist, c: coverRef, d: durationSec * 1000), at: 0)
        }
        deferPublish = true
        title = (pf as NSString).deletingPathExtension; artist = ""; coverRef = ""; coverBase = nil; durationSec = 0; artworkImage = nil; resolvedCache = nil
        mirrorIdxFile = pf
        play(fileName: pf)
        loadArtwork(cover: (pf as NSString).deletingPathExtension + ".jpg")
        deferPublish = false
        publish()
    }

    /// Observers de fin/fallo de un item local. Se vuelve a registrar al
    /// restaurar el item tras mediaServicesWereLost (los observers viejos
    /// quedaban ligados al item descartado y el fin de pista se perdia).
    private func observeItemStatus(_ item: AVPlayerItem) {
        itemStatusObs?.invalidate()
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.checkPlayerTick(fromWallTimer: false) }
        }
        player.isMuted = false
        if !djIsMixing { player.volume = (djActive ? djCurrentGain : 1.0) * userVolume }
    }

    private func registerLocalItemObservers(_ item: AVPlayerItem) {
        // Fin de pista -> el JS avanza a la siguiente (advanceAfterLocalEnded).
        let endedToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self, self.player.currentItem === item else { return } // identidad: un bloque encolado del item viejo no debe vaciar el nuevo
            self.markPlaying(false)
            self.baseElapsed = 0
            let endedFile = self.currentFile
            // Foto del hueco + avance nativo: publicar ANTES de vaciar
            // currentFile (si no, syncModel27 no corre y el framework queda
            // paused@fin de la pista anterior).
            self.publish()
            self.currentFile = ""
            self.readyNotified = false
            self.player.replaceCurrentItem(with: nil)
            self.advanceNativeIfNeeded(endedFile: endedFile)
            if self.currentFile.isEmpty {
                if endedFile.hasPrefix("stream:"), UIApplication.shared.applicationState != .active {
                    self.beginStreamBackgroundTask() // JS debe despertar para avanzar: darle aire (§44)
                } else {
                    self.setKeepAlive(false) // solo apagar si no avanzo nadie
                }
                self.onEnded?(endedFile) // solo avisar a JS si nadie avanzo
            }
            // Si el nativo avanzo, JS adopta por localState (sin doble conductor).
        }
        localItemTokens.append(endedToken)
        let failedToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            // Identidad + un solo consumidor: si checkPlayerTick ya proceso este fallo (o el retry
            // ya reemplazo el item), este bloque encolado no debe deshacer el reintento ni avanzar dos veces.
            guard let self, self.player.currentItem === item, !self.failedNotified else { return }
            var msg = "no se pudo reproducir el archivo"
            if let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error {
                msg = (err as NSError).localizedDescription
            }
            self.markPlaying(false)
            self.failedNotified = true
            let failedFile = self.currentFile
            if failedFile.hasPrefix("stream:"), !self.currentStreamQuery.isEmpty {
                Innertube.invalidateStreamCache(query: self.currentStreamQuery)
            }
            if self.userWantsPlaying, self.retryCurrentStreamOnce(reason: "play-failed", failedFile: failedFile) { return }
            // Avance nativo en error (igual que en fin), con tope de 3 seguidos:
            // sin JS despierto no debe quedarse mudo hasta desbloquear.
            self.errStreak += 1
            var advanced = false
            if self.errStreak <= 3, !failedFile.isEmpty, UIApplication.shared.applicationState != .active {
                self.publish()
                self.currentFile = ""
                self.readyNotified = false
                self.player.replaceCurrentItem(with: nil)
                self.advanceNativeIfNeeded(endedFile: failedFile, fromError: true)
                advanced = !self.currentFile.isEmpty
                if self.currentFile.isEmpty { self.endStreamTransition(stopKeepAlive: true) }
            }
            if !advanced { self.onError?(msg, failedFile) }
        }
        localItemTokens.append(failedToken)
    }

    func pause() {
        djPendingNextAtEmpty = false
        wasPlayingBeforeInterruption = false
        interruptionActive = false
        userWantsPlaying = false
        streamAttachAt = nil
        pausedTicks = 0; waitingTicks = 0
        remoteReassertWork?.cancel(); remoteReassertWork = nil
        if !currentFile.isEmpty && !webPlaying {
            endStreamTransition(stopKeepAlive: true)
        }
        pauseDJCrossfadeIfNeeded()
        player.pause()
        pausedAt = Date()
        markPlaying(false)
    }

    /// Comandos del sistema: con fichero local se resuelven en nativo (el JS
    /// puede estar suspendido con la pantalla bloqueada); el resto va al JS.
    /// next/prev nativos SOLO si hay espejo de cola (offline real); sin espejo
    /// (online/DJ) caen a JS como siempre.
    private var mirrorCurrentFile: String { currentFile.isEmpty ? mirrorIdxFile : currentFile }
    private var mirrorIdxFile = "" // instancia (antes static: dos reproductores se pisaban la clave)

    /// Debounce ~220 ms tras un comando remoto del Lock: si WebKit emite un pulso
    /// transitorio ("Spotify Embedded"), reaplica el estado completo y la primacía.
    private func scheduleRemoteReassert() {
        remoteReassertWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.title.isEmpty else { return }
            if self.ownsNowPlaying27 {
                if !self.currentFile.isEmpty {
                    guard self.userWantsPlaying, !self.isResolvingStream else { self.publish(); return }
                } else if self.connectActive {
                    guard self.isPlayingNow else { self.publish(); return }
                }
                self.claimAudioSession(force: true)
                self.publish()
                self.requestPrimary27(force: true)
            } else {
                self.lastWebClassicSig = ""
                self.publish()
            }
        }
        remoteReassertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    func handleRemoteCommand(_ cmd: String) {
        let now = Date()
        // Deduplica si el centro de la sesion y shared() entregan el mismo toque (y el toggle via handle).
        if cmd == lastRemoteCmd, now.timeIntervalSince(lastRemoteCmdAt) < 0.18 {
            onDebug?("cmd-dedupe=\(cmd)")
            return
        }
        lastRemoteCmd = cmd
        lastRemoteCmdAt = now
        let isPlayPause = (cmd == "pause" || cmd == "play" || cmd == "togglePlayPause")
        if isPlayPause {
            let lastPP = lastPlayPauseAtByCmd[cmd] ?? .distantPast
            if now.timeIntervalSince(lastPP) < 0.35 {
                onDebug?("cmd-dedupe \(cmd)")
                return
            }
            lastPlayPauseAtByCmd[cmd] = now
        }
        onDebug?("cmd=\(cmd) file=\(!currentFile.isEmpty) res=\(isResolvingStream) lista=\(nextLocalList.count) hist=\(nativeHist.count)")
        scheduleRemoteReassert()
        // Traducir el toggle DESPUES del dedupe: si la 2ª entrega lo resolviera
        // antes, leeria isPlayingNow ya volteado y rebotaria pause->play (§42).
        let effectiveCmd = (cmd == "togglePlayPause") ? (isPlayingNow ? "pause" : "play") : cmd
        if effectiveCmd == "pause", interruptionActive { wasPlayingBeforeInterruption = false }
        if connectActive {
            handleConnectRemoteCommand(effectiveCmd, rawCmd: cmd)
            return
        }
        if effectiveCmd == "play", !currentFile.isEmpty { resume(); return }
        if effectiveCmd == "pause", !currentFile.isEmpty { pause(); return }
        if cmd == "togglePlayPause" {
            if !isPlayingNow, !title.isEmpty, keepAlivePlayer?.timeControlStatus != .playing {
                ensureKeepAlivePlayer(); keepAlivePlayer?.play() // SDK aun pausado: reintegro seguro
            }
            onMediaCommand?(cmd); return
        }
        // Reintegro del looper en el instante del play del Lock: el SDK sigue
        // en pausa en este momento (JS aun no reanudo), asi que arrancarlo no
        // compite. Sin esto, tras una pausa larga (>10 min, looper apagado)
        // el play desde el Lock sonaba sin guardian y moria al bloquear.
        if effectiveCmd == "play", currentFile.isEmpty, !title.isEmpty, keepAlivePlayer?.timeControlStatus != .playing {
            ensureKeepAlivePlayer(); keepAlivePlayer?.play()
        }
        // Con fichero local (o espejo), next/prev se resuelven SIEMPRE en
        // nativo (espejo -> directorio como fallback): nunca mueren en JS dormido.
        if currentFile.hasPrefix("stream:") {
            if cmd == "next" {
                if !nextLocalList.isEmpty { nativeNext(); return }
                onMediaCommand?(cmd); return
            }
            if cmd == "prev" {
                let reliable = durationSec > 0 && player.currentItem?.status == .readyToPlay
                if reliable, elapsedNow() > 3 { seek(milliseconds: 0); return }
                if !nativeHist.isEmpty { nativePrev(); return }
                onMediaCommand?(cmd); return
            }
        }
        if cmd == "next", (!currentFile.isEmpty || !mirrorCurrentFile.isEmpty) {
            if !nextLocalList.isEmpty { nativeNext() }
            else if djActive { djNext() }
            else if mirrorIdxFile.isEmpty { fallbackNextByDir() }
            else { onMediaCommand?(cmd) } // espejo agotado: que JS avance con la cola real
            return
        }
        if cmd == "prev", (!currentFile.isEmpty || !mirrorCurrentFile.isEmpty) {
            let reliableP = durationSec > 0 && player.currentItem?.status == .readyToPlay
            if reliableP, elapsedNow() > 3 { seek(milliseconds: 0); return }
            if nativeHist.isEmpty {
                if djActive { djPrev() }
                else if mirrorIdxFile.isEmpty { fallbackPrevByDir() }
                else { onMediaCommand?(cmd) }
                return
            }
            nativePrev(); return
        }
        if cmd.hasPrefix("seek:"), !currentFile.isEmpty { seek(milliseconds: Double(cmd.dropFirst(5)) ?? 0); return }
        onMediaCommand?(cmd)
    }
    func resume() {
        if currentFile.hasPrefix("stream:"), !readyNotified, currentStreamLocalFile == nil, player.currentItem != nil {
            streamAttachAt = Date()
        }
        interruptionActive = false
        wasPlayingBeforeInterruption = false
        userWantsPlaying = true
        pausedTicks = 0; waitingTicks = 0
        if currentFile.hasPrefix("stream:"), currentStreamLocalFile == nil, !currentStreamQuery.isEmpty {
            let itemFailed = player.currentItem?.status == .failed
            let pausedLong = pausedAt.map { Date().timeIntervalSince($0) > 480 } ?? false
            if itemFailed { Innertube.invalidateStreamCache(query: currentStreamQuery) }
            if itemFailed || pausedLong {
                let ms = elapsedNow() * 1000
                pausedAt = nil
                playOnlineStream(query: currentStreamQuery, title: title, artist: artist, cover: coverRef,
                                 durationMs: durationSec * 1000, startMs: ms, token: currentFile, coverBase: coverBase, trackId: currentTrackId)
                return
            }
        }
        pausedAt = nil
        if player.currentItem == nil {
            if currentFile.hasPrefix("stream:") {
                if isResolvingStream {
                    beginStreamBackgroundTask()
                    streamTransitionActive = true
                    keepAliveOff?.cancel(); keepAliveOff = nil
                    ensureKeepAlivePlayer()
                    keepAliveActive = true
                    if keepAlivePlayer?.timeControlStatus != .playing { keepAlivePlayer?.play() }
                    markPlaying(true)
                    return
                }
                var qRec = currentStreamQuery
                if let lf = currentStreamLocalFile, !lf.isEmpty { qRec = "__local__:\(lf)\n\(qRec)" }
                if !qRec.isEmpty {
                    playOnlineStream(query: qRec, title: title, artist: artist, cover: coverRef,
                                     durationMs: durationSec * 1000, startMs: baseElapsed * 1000,
                                     token: currentFile, coverBase: coverBase, trackId: currentTrackId)
                    return
                }
            }
            markPlaying(false); return
        }
        claimAudioSession(force: true)
        player.play(); markPlaying(true)
        resumeDJCrossfadeIfNeeded()
    }

    func setUserVolume(_ v: Float) {
        userVolume = min(1, max(0, v))
        if !djIsMixing {
            player.volume = (djActive ? djCurrentGain : 1.0) * userVolume
        }
    }

    func seek(milliseconds: Double, cancelDJMix: Bool = true) {
        if cancelDJMix {
            if djIsMixing { cancelDJCrossfade() }
            djPrerolledForFile = ""; djTriggerFiredForFile = ""; djPrerollReady = false
        }
        djPendingNextAtEmpty = false
        pausedTicks = 0; waitingTicks = 0
        let durMs = durationSec > 0 ? durationSec * 1000 : 0 // sin meta.dur no se recorta contra el item.duration inflado
        let clamped = min(max(0, milliseconds), durMs > 0 ? durMs : max(0, milliseconds))
        let t = CMTime(seconds: clamped / 1000, preferredTimescale: 600)
        if player.currentItem == nil || !readyNotified {
            pendingStartMs = clamped // scrub durante la resolución: se aplica al quedar listo
            baseElapsed = clamped / 1000
            return
        }
        player.seek(to: t) { [weak self] finished in
            guard let self, finished else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.baseElapsed = clamped / 1000
                self.startedAt = self.isPlayingNow ? Date() : nil
                self.refreshElapsed()
                self.publish()
                self.pushLocalState()
            }
        }
    }

    /// Reinicia el AVPlayer para cambiar de pista sin destruir el espejo de cola ni el historial.
    private func beginStreamBackgroundTask() {
        streamBgTimeout?.cancel(); streamBgTimeout = nil
        if streamBgTask != .invalid {
            UIApplication.shared.endBackgroundTask(streamBgTask)
            streamBgTask = .invalid
        }
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: "mus.stream.resolve") { [weak self] in
            if taskId != .invalid {
                UIApplication.shared.endBackgroundTask(taskId) // síncrono en el handler (requisito de la API)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.streamBgTask == taskId {
                    self.streamBgTask = .invalid
                    self.streamBgTimeout?.cancel(); self.streamBgTimeout = nil
                }
                if self.isResolvingStream { self.beginStreamBackgroundTask() }
            }
        }
        streamBgTask = taskId
        guard taskId != .invalid else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.streamBgTask == taskId else { return }
            if self.isResolvingStream { self.beginStreamBackgroundTask() } else { self.endStreamBackgroundTask() }
        }
        streamBgTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: work)
    }

    private func endStreamBackgroundTask() {
        streamBgTimeout?.cancel(); streamBgTimeout = nil
        if streamBgTask != .invalid {
            UIApplication.shared.endBackgroundTask(streamBgTask)
            streamBgTask = .invalid
        }
    }

    private func endStreamTransition(stopKeepAlive: Bool) {
        streamTransitionActive = false
        endStreamBackgroundTask()
        if stopKeepAlive && !webPlaying {
            keepAliveOff?.cancel(); keepAliveOff = nil
            keepAliveActive = false
            keepAlivePlayer?.pause()
        }
    }

    /// Reinicia el AVPlayer para cambiar de pista sin destruir el espejo de cola ni el historial.
    private func resetPlayerPreservingMirror(keepAliveDuringTransition: Bool = false) {
        remoteReassertWork?.cancel(); remoteReassertWork = nil
        wasPlayingBeforeInterruption = false
        interruptionActive = false
        currentStreamURL = nil; currentStreamHeaders = [:]
        pausedTicks = 0; waitingTicks = 0; pendingStartMs = 0
        if keepAliveDuringTransition {
            streamTransitionActive = true
            keepAliveOff?.cancel(); keepAliveOff = nil
            ensureKeepAlivePlayer()
            keepAliveActive = true
            if keepAlivePlayer?.timeControlStatus != .playing { keepAlivePlayer?.play() }
        } else {
            streamTransitionActive = false
            setKeepAlive(false)
        }
        itemStatusObs?.invalidate(); itemStatusObs = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        failedNotified = false
        readyNotified = false
        baseElapsed = 0
    }

    func stop() {
        stopOfflineDJMode(keepPlayback: false)
        endStreamBackgroundTask()
        isResolvingStream = false; streamRequestID += 1
        streamResolveWatchdog?.cancel(); streamResolveWatchdog = nil
        prefetchDebounceWork?.cancel(); prefetchDebounceWork = nil; prefetchRequestID += 1; currentStreamLocalFile = nil; streamTransitionActive = false
        pausedAt = nil; primaryPromotedFile = ""; animPromotedHash = ""; gateSince = nil; gateHash = ""
        remoteReassertWork?.cancel(); remoteReassertWork = nil
        wasPlayingBeforeInterruption = false
        interruptionActive = false
        streamAttachAt = nil
        streamRetryToken = ""
        userWantsPlaying = false
        lastGoodHash = ""; lastGoodArtwork = nil; lastGoodSqURL = nil; lastGoodTallURL = nil; lastGoodAnimID = ""; lastGoodTjURL = nil; lastGoodFullBleed = false
        nextLocalList = []; nativeHist = []; nextLocalRepeatTrack = false; nextLocalCtx = false; mirrorIdxFile = ""
        currentStreamURL = nil; currentStreamHeaders = [:]
        pausedTicks = 0; waitingTicks = 0; errStreak = 0; pendingStartMs = 0
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentFile = ""
        failedNotified = false
        readyNotified = false
        if !connectActive {
            setKeepAlive(false)
            markPlaying(false)
            baseElapsed = 0
        } else {
            pushLocalState()
        }
    }

    private func markPlaying(_ playing: Bool) {
        if playing && !isPlayingNow { startedAt = isResolvingStream ? nil : Date() }
        if !playing && isPlayingNow { baseElapsed = elapsedNow(); startedAt = nil }
        isPlayingNow = playing
        pushLocalState()
        if !title.isEmpty { publish() }
    }

    private func elapsedNow() -> TimeInterval {
        if !currentFile.isEmpty {
            if pendingStartMs > 0, !readyNotified {
                let s0 = pendingStartMs / 1000
                return durationSec > 0 ? min(s0, durationSec) : s0
            }
            let t = player.currentTime().seconds
            if t.isFinite { return max(0, durationSec > 0 ? min(t, durationSec) : t) }
        }
        var v = baseElapsed
        if let startedAt { v = baseElapsed + Date().timeIntervalSince(startedAt) }
        v = max(0, v)
        if durationSec > 0 { v = min(v, durationSec) }
        return v
    }

    private var lastLocalPushAt: Date = .distantPast
    private var lastPushedPlaying = false
    private var lastPushedFile = ""
    private func pushLocalState() {
        // Formato que espera el JS (igual que Android): "playing|posMs|durMs|file" o "none".
        // Throttle en background SOLO si lo unico que cambia es la posicion:
        // un cambio de play/pausa o de fichero debe empujarse al instante.
        if UIApplication.shared.applicationState == .active {
            if Date().timeIntervalSince(lastLocalPushAt) < 0.5,
               isPlayingNow == lastPushedPlaying, currentFile == lastPushedFile { return } /* §79: en primer plano basta 2/s (JS interpola) */
        } else if Date().timeIntervalSince(lastLocalPushAt) < 2,
           isPlayingNow == lastPushedPlaying, currentFile == lastPushedFile { return }
        lastPushedPlaying = isPlayingNow; lastPushedFile = currentFile
        lastLocalPushAt = Date()
        let resolving = isResolvingStream && currentFile.hasPrefix("stream:")
        guard player.currentItem != nil || resolving else { onLocalState?("none"); return }
        let dur = durationSec > 0 ? durationSec : 0 // sin meta.dur no se publica la del item (~2x en m4a YouTube)
        onLocalState?("\(isPlayingNow)|\(Int(elapsedNow() * 1000))|\(Int(dur * 1000))|\(currentFile)")
    }

    // MARK: Now Playing

    func setMediaInfo(title: String, artist: String, cover: String, durationMs: Double, posMs: Double, playing: Bool, coverBase: String?) {
        if connectActive { return }
        // En streaming nativo Swift ya recibio titulo/artista/portada/playing en
        // playOnlineStream/playMirror; ignorar setMediaInfo rezagados de JS.
        if currentFile.hasPrefix("stream:"), !self.title.isEmpty { return }
        if !currentFile.isEmpty, UIApplication.shared.applicationState != .active { return } // JS dormido no pisa el espejo (§43)
        deferPublish = true
        let newBase = Self.canonicalCoverBase(coverBase ?? cover)
        let sameCover = (newBase != nil && newBase == self.coverBase)
            || (cover == self.coverRef && !cover.isEmpty)
            || (cover.isEmpty && self.coverRef.isEmpty)
        let changed = title != self.title || artist != self.artist || !sameCover
        if changed {
            self.durationSec = 0 // sin reset, una pista sin meta heredaba la duracion anterior
            if !sameCover {
                self.artworkImage = nil // una foto vieja bajo el id nuevo envenena la cache del sistema
                self.resolvedCache = nil
            }
        }
        self.title = title; self.artist = artist; self.coverRef = cover; self.coverBase = Self.canonicalCoverBase(coverBase ?? cover) // red: el shim puede venir viejo (URL) o nuevo (img-<id>)
        if durationMs > 0 { self.durationSec = durationMs / 1000 } // un 0 transitorio no borra la duracion buena
        if currentFile.isEmpty, playing != isPlayingNow { markPlaying(playing) }
        webPlaying = playing && currentFile.isEmpty
        // Anclar el progreso a la posición real que reporta el JS (SDK/local):
        // el sistema anima la barra desde elapsed+rate, no hace falta republicar posición.
        if currentFile.isEmpty { // en local manda AVPlayer: no pisar su progreso con el del JS
            baseElapsed = posMs / 1000
            startedAt = playing ? Date() : nil
        }
        if changed && (!sameCover || artworkImage == nil) { loadArtwork(cover: cover) }
        deferPublish = false
        publish()
        if playing { requestPrimary27(force: true) }
        if !title.isEmpty { ensureKeepAlivePlayer() }
        setKeepAlive(playing && currentFile.isEmpty)
        // Reintegro seguro del looper: con el SDK en PAUSA no hay nada que
        // interrumpir; si quedo pagado (off largo), arrancarlo aqui es gratis.
        if !playing, currentFile.isEmpty, !title.isEmpty, keepAlivePlayer?.timeControlStatus != .playing {
            keepAlivePlayer?.play()
        }
    }

    /// Crea el looper silencioso una vez (en primer plano, al primer titulo):
    /// crearlo justo al bloquear puede llegar tarde a .readyToPlay.
    private func ensureKeepAlivePlayer() {
        if let q = keepAlivePlayer, q.currentItem == nil || q.currentItem?.status == .failed {
            if Date().timeIntervalSince(lastKeepAliveRecreateAt) < 30 { return }
            lastKeepAliveRecreateAt = Date()
            keepAlivePlayer = nil; keepAliveLooper = nil
        }
        guard keepAlivePlayer == nil else { return }
        let queue = AVQueuePlayer()
        queue.volume = 0.01 // las muestras ya son cero digital: sigue inaudible, pero el player "esta reproduciendo"
        keepAliveLooper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: silentWavURL()))
        keepAlivePlayer = queue
        // Sin preroll: exige readyToPlay y lanza una excepcion ObjC si el item aun no cargo (crash al primer titulo).
    }

    /// Mantiene vivo el proceso en segundo plano mientras el SDK suena dentro
    /// del WKWebView (sin esto iOS suspende el WebView y el audio se corta).
    /// Reproduce un WAV de silencio en bucle a volumen 0 con la sesión .playback.
    /// El bucle va con AVPlayerLooper (sin notificaciones: en segundo plano el
    /// hilo principal puede retrasarse y un bucle por notificación dejaría de sonar).
    /// El apagado se retrasa 30 s: un buffering corto no debe dejar el proceso expuesto.
    private func setKeepAlive(_ on: Bool) {
        let was = keepAliveActive
        keepAliveActive = on
        if on {
            keepAliveOff?.cancel(); keepAliveOff = nil
            ensureKeepAlivePlayer()
            if webPlaying && keepAlivePlayer?.timeControlStatus != .playing {
                // No REINICIAR el looper mientras suena el SDK (ni al bloquear):
                // arrancarlo tras una pausa interrumpe a WebKit (pausa a ~1 s).
                // Pre-arrancado en init: si sigue sonando, play() es no-op.
                // Si WebKit lo pauso al sonar, NO se reinicia aqui: el unico
                // reintegro seguro es con el SDK en pausa (ver setMediaInfo:
                // ahi arrancarlo no compite con nadie) o volviendo a primer
                // plano (willEnterForeground/didBecomeActive llaman aqui con
                // webPlaying aun true pero la app ya activa: el play() de la
                // rama else de abajo si aplica al volver, porque ese camino
                // llega con webPlaying recomputado por setMediaInfo).
            } else {
                keepAlivePlayer?.play()
            }
        } else if was {
            // Apagado solo tras 10 min en pausa (y nunca en primer plano si
            // hay titulo web: un WAV mudo en bucle cuesta ~nada y evita que
            // el proceso muera en background al reanudar tras una pausa larga).
            if UIApplication.shared.applicationState == .active {
                if title.isEmpty || !currentFile.isEmpty { keepAlivePlayer?.pause() }
                return
            }
            let off = DispatchWorkItem { [weak self] in
                guard let self, !self.keepAliveActive else { return }
                self.keepAlivePlayer?.pause()
            }
            keepAliveOff = off
            DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: off)
        }
    }

    private func silentWavURL() -> URL {
        let url = MusSchemeHandler.musDir.appendingPathComponent("keepalive.wav")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attrs[.size] as? NSNumber)?.int64Value == 88244,
           let head = try? Data(contentsOf: url).prefix(12), head.count == 12,
           String(data: head.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
           String(data: head.subdata(in: 8..<12), encoding: .ascii) == "WAVE" {
            return url
        }
        let rate = 44100, frames = rate
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .utf8)!); u32(UInt32(36 + frames * 2))
        d.append("WAVEfmt ".data(using: .utf8)!); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .utf8)!); u32(UInt32(frames * 2))
        d.append(Data(count: frames * 2))
        let tmp = url.appendingPathExtension("tmp")
        if (try? d.write(to: tmp, options: .atomic)) != nil {
            do {
                try FileManager.default.replaceItem(at: url, withItemAt: tmp, backupItemName: nil, options: [], resultingItemURL: nil)
            } catch {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.moveItem(at: tmp, to: url)
            }
        } else {
            try? d.write(to: url, options: .atomic)
        }
        return url
    }

    func clearMedia() {
        // Guarda: con un fichero local cargado (aunque esté pausado) no
        // limpiar nada — el JS dormido puede pedir clearMedia en un hueco
        // y el tema descargado debe seguir ahí al despertar.
        if !currentFile.isEmpty { publish(); return }
        if connectActive {
            if UIApplication.shared.applicationState != .active { publish(); return }
            exitConnectMode(clearCard: false)
        }
        resolvedCache = nil
        setKeepAlive(false)
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *), let m = npModel as? NowPlayingModel {
            onMainActorSync {
                m.title = ""; m.artist = ""; m.isPlaying = false; m.artworkImage = nil
                m.artworkID = "mus-art"; m.clipSquareURL = nil; m.clipTallURL = nil; m.animatedArtworkID = ""; m.durationSec = 0; m.elapsedSec = 0
            }
        }
        #endif
        remoteReassertWork?.cancel(); remoteReassertWork = nil
        lastPrimaryTitle = ""; lastWebClassicSig = ""; primaryConfirmed = false; webPlaying = false
        lastGoodHash = ""; lastGoodArtwork = nil; lastGoodSqURL = nil; lastGoodTallURL = nil; lastGoodAnimID = ""; lastGoodTjURL = nil; lastGoodFullBleed = false
        pausedAt = nil; primaryPromotedFile = ""; animPromotedHash = ""; gateSince = nil; gateHash = ""
        nextLocalRepeatTrack = false; nextLocalCtx = false; nextLocalList = []; nativeHist = []; mirrorIdxFile = ""
        userWantsPlaying = false
        session?.nowPlayingInfoCenter.nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        title = ""; artist = ""; coverRef = ""; coverBase = nil; artworkImage = nil; durationSec = 0
        currentFile = ""; currentStreamURL = nil; currentStreamHeaders = [:]; durationSec = 0; baseElapsed = 0; startedAt = nil
        isPlayingNow = false
    }

    /// Pide la primacia de la sesion iOS 27 para el sistema (Lock Screen).
    /// Marca el titulo solo si la peticion tiene exito; si falla, el siguiente
    /// publish() lo reintenta. En <27 no hace nada (manda la ruta clasica).
    /// Un solo flujo ordenado en @MainActor: ApplicationPrimary -> SystemPrimary.
    /// Throttle interno (10 s) salvo force; el error se registra en onDebug.
    /// Para fuente web NO se reclama nada: la primaria del sistema es la de
    /// WebKit (application-primary no muestra en Lock; system-primary
    /// expulsa a WebKit y pausa el audio — medido en dispositivo).
    private func requestPrimary27(force: Bool = false) {
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *), !title.isEmpty, ownsNowPlaying27, let sess = npSession as? MediaSession<NowPlayingModel> {
            if primaryInFlight {
                if force { pendingPrimaryForce = true }
                return
            }
            let now = Date()
            if !force && now.timeIntervalSince(lastPrimaryReqAt) < 10 { return }
            primaryInFlight = true
            lastPrimaryReqAt = now
            let t = title
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.primaryInFlight = false
                    if self.pendingPrimaryForce {
                        self.pendingPrimaryForce = false
                        self.requestPrimary27(force: true)
                    }
                }
                var appOk = false, sysOk = false
                do { try await sess.requestToBecomeApplicationPrimary(); appOk = true } catch { self.onDebug?("primaria27 app fallo: \((error as NSError).localizedDescription)") }
                if (UIApplication.shared.applicationState == .active || force) && self.ownsNowPlaying27 {
                    do { try await sess.requestToBecomeSystemPrimary(); sysOk = true } catch { self.onDebug?("primaria27 system fallo: \((error as NSError).localizedDescription)") }
                }
                if appOk && sysOk {
                    self.lastPrimaryTitle = t
                    self.primaryConfirmed = true
                    self.onDebug?("primaria27 ok")
                }
            }
        }
        #endif
    }

    private var lastGoodHash = ""
    private var lastGoodArtwork: UIImage?
    private var lastGoodSqURL: URL?
    private var lastGoodTallURL: URL?
    private var lastGoodAnimID = ""
    private var lastGoodTjURL: URL?
    private var lastGoodFullBleed = false
    private var gateSince: Date?
    private var gateHash = ""
    private var artworkFailedHash = ""

    /// Empuje inmediato sin throttle de 2 s (WebShell al volver a primer plano, §44).
    func forcePushLocalState() {
        lastLocalPushAt = .distantPast
        pushLocalState()
    }

    private func tallClipNeedsVision(_ hash: String) -> Bool {
        guard !hash.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent("art-\(hash)_3x4v15a.nv").path)
    }

    private func onMainActorSync(_ body: @MainActor @escaping () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            Task { @MainActor in body() }
        }
    }

    #if canImport(NowPlaying)
    @available(iOS 27.0, *)
    private func syncModel27(_ m: NowPlayingModel) {
        // El modelo es @MainActor: se lee el estado aqui y se muta en el hop.
        let t = title, a = artist, dur = durationSec > 0 ? durationSec : 0, el = elapsedNow(), playing = isPlayingNow, tsNow = Date() // sin meta.dur: 0, nunca item.duration (~2x)
        let hashNow = artHash()
        let imgNow = artworkImage
        // GATE anti-parpadeo (sin tragar el ESTADO): sin imagen todavia para
        // un hash NUEVO se publica titulo/playing/elapsed/duracion con la
        // ULTIMA foto buena (nunca error ni animID nuevo que apague la
        // extension). Bloquear es lo que congelaba el Lock para siempre.
        var gated = (!coverRef.isEmpty && imgNow == nil && hashNow != lastGoodHash && lastGoodArtwork != nil)
    var gateExpired = false
    if gated, artworkFailedHash == hashNow {
        gated = false
        gateExpired = true
    }
    if gated {
        if gateHash != hashNow || gateSince == nil {
            gateHash = hashNow
            gateSince = Date()
        }
        if let gs = gateSince, Date().timeIntervalSince(gs) > 1.5 {
            gated = false
            gateExpired = true
        }
    } else {
        gateSince = nil
        gateHash = ""
    }
        let img = gateExpired ? nil : (imgNow ?? lastGoodArtwork)
        let artID = gateExpired ? "mus-art-\(hashNow)-pending" : "mus-art-\(hashNow)"
        let sqURL = MusSchemeHandler.musDir.appendingPathComponent("art-\(hashNow)_1x1v3.mp4")
        let sqDisc = FileManager.default.fileExists(atPath: sqURL.path) ? sqURL : nil
        let tallHit = existingTallClip(hash: hashNow)
        let tallDisc = tallHit?.url
        // Clips monotónicos: una vez publicados no se apagan por un fileExists transitorio.
        let sq = sqDisc ?? (hashNow == lastGoodHash ? lastGoodSqURL : nil)
        let tall = tallDisc ?? (hashNow == lastGoodHash ? lastGoodTallURL : nil)
        // Si ya existe el clip en disco (b o a), su sufijo manda sobre cualquier fallback en background.
        let fb = tallHit?.fullBleed ?? (hashNow == lastGoodHash ? lastGoodFullBleed : resolvedFullBleedNow())
        let tjURL = MusSchemeHandler.musDir.appendingPathComponent(tallJpegName(hashNow, fullBleed: fb))
        // animID estable por hash+decisión (sin sigs ni ok/wait): la firma del
        // tall solo afecta a la clave interna de preview, no al id público.
        let animID = "mus-anim-\(hashNow)-\(fb ? "b" : "a")"
        // Con gate: reutilizar id/animID/clips/tallJpeg/fullBleed de la última foto buena (commit atómico).
        let pubArtID = gated ? "mus-art-\(lastGoodHash)" : artID
        let pubAnimID = gated ? lastGoodAnimID : animID
        let pubSq = gated ? lastGoodSqURL : sq
        let pubTall = gated ? lastGoodTallURL : tall
        let pubTjURL = gated ? lastGoodTjURL : tjURL
        let pubFB = gated ? lastGoodFullBleed : fb
        if !t.isEmpty && t != lastPrimaryTitle { primaryConfirmed = false }
        if !gated && !gateExpired {
            lastGoodHash = hashNow
            if let imgNow { lastGoodArtwork = imgNow }
            lastGoodSqURL = sq; lastGoodTallURL = tall; lastGoodAnimID = animID; lastGoodTjURL = tjURL; lastGoodFullBleed = fb
        }
        onMainActorSync {
            m.title = t; m.artist = a; m.durationSec = dur; m.elapsedSec = el; m.timestamp = tsNow
            m.isPlaying = playing; m.artworkImage = img; m.artworkID = pubArtID; m.artFullBleed = pubFB; m.tallJpegURL = pubTjURL
            m.clipSquareURL = pubSq; m.clipTallURL = pubTall; m.animatedArtworkID = pubAnimID
        }
        if !t.isEmpty { requestPrimary27() }
    }

    #endif

    private func classicNowPlayingInfo() -> [String: Any] {
        let pubDur = durationSec > 0 ? durationSec : 0 // sin meta.dur: 0, nunca item.duration (~2x)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: pubDur,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedNow(),
            MPNowPlayingInfoPropertyPlaybackRate: isPlayingNow ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        // Sin gate en clasico: en el hueco de carga se publica la ULTIMA foto
        // buena (si la hay) con sus clips animados en vez de quitar el arte.
        let useLastGoodC = artworkImage == nil && !lastGoodHash.isEmpty && artworkFailedHash != artHash()
        let classicImg = artworkImage ?? (useLastGoodC ? lastGoodArtwork : nil)
        if let classicImg {
            let hash = useLastGoodC ? lastGoodHash : artHash()
            var hasAnim = false
            if #available(iOS 26.0, *) {
                let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                let a34 = keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
                    ? animatedArtwork(variant: "3x4", hash: hash) : nil
                if let a34 {
                    info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = a34
                    hasAnim = true
                    if keys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
                       let a11 = animatedArtwork(variant: "1x1", hash: hash) {
                        info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = a11
                    }
                }
            }
            var staticImg = classicImg
            // Si bloqueado falta el .mp4, usar el _tall15 estático ya presente en disco.
            if !hasAnim, (ArtworkComposer.isBackgrounded || UIApplication.shared.applicationState != .active) {
                let usingLastGood = useLastGoodC
                let tjPath = MusSchemeHandler.musDir.appendingPathComponent(tallJpegName(hash, fullBleed: usingLastGood ? lastGoodFullBleed : nil)).path
                if let tjImg = UIImage(contentsOfFile: tjPath) { staticImg = tjImg }
            }
            let img = staticImg
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        return info
    }

    private func publish() {
        if deferPublish { return }
        #if canImport(NowPlaying)
        if #available(iOS 27.0, *), let m = npModel as? NowPlayingModel {
            if ownsNowPlaying27 {
                syncModel27(m)
            } else if !title.isEmpty {
                // Fuente web: el modelo framework SIEMPRE limpio (sin comparar
                // títulos: si la pista web coincide en título con la local
                // anterior, el modelo conservaría arte/clips locales viejos).
                onMainActorSync {
                    m.title = ""; m.artist = ""; m.isPlaying = false; m.artworkImage = nil; m.clipSquareURL = nil; m.clipTallURL = nil; m.animatedArtworkID = ""; m.durationSec = 0; m.elapsedSec = 0; m.artworkID = "mus-art"; m.artFullBleed = false; m.tallJpegURL = nil
                }
            }
            claimAudioSession()
            if !ownsNowPlaying27 && !title.isEmpty {
                // Fuente web (SDK en el WKWebView): la sesion primaria del sistema
                // es la de WebKit (sin reclamar la nuestra el audio sigue en
                // segundo plano). Solo publicamos metadatos por el centro
                // clasico — titulo/artista/carata y arte animado extendido —
                // sin sesion ni primacia que pueda desplazar a WebKit.
                // Throttle por firma: en web el centro clásico solo se
                // reescribe si cambió título/artista/portada/playing (el
                // timer de 2 s ya no repinta lo mismo; refreshElapsed sigue
                // llevando el progreso). Con classicTrial siempre se escribe.
                let hNow = artHash()
                let hasTallClip = FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent("art-\(hNow)_3x4v15a.mp4").path) || FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent("art-\(hNow)_3x4v15b.mp4").path)
                let webSig = "\(title)|\(artist)|\(hNow)|\(isPlayingNow ? 1 : 0)|\(hasTallClip ? 1 : 0)|\(currentFile)|\(artworkImage != nil ? 1 : 0)|\(lastGoodTallURL != nil ? 1 : 0)"
                if Self.classicTrial || webSig != lastWebClassicSig {
                    lastWebClassicSig = webSig
                    let info = classicNowPlayingInfo()
                    if let session { session.nowPlayingInfoCenter.nowPlayingInfo = info }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
                // Ensayo clasico aislado: solo con flag explicito (apagado).
                // Si se enciende, becomeActive SIN tocar AVAudioSession: ver
                // si pinta el 3:4 expandido sin cortar el audio al bloquear.
                if Self.classicTrial { session?.becomeActiveIfPossible(completion: nil) }
            } else if ownsNowPlaying27 && !title.isEmpty {
                // Fuente local: publicar tambien por la sesion clasica (ligada al
                // player real) para que el sistema mantenga el audio en segundo
                // plano; el framework sigue pintando el arte animado.
                // §79: misma guarda por firma que la rama web (no reescribir cada 2s).
                let hNow = artHash()
                let localSig = "\(title)|\(artist)|\(hNow)|\(isPlayingNow ? 1 : 0)|\(currentFile)|\(artworkImage != nil ? 1 : 0)"
                if localSig != lastWebClassicSig {
                    lastWebClassicSig = localSig
                    let info = classicNowPlayingInfo()
                    if let session { session.nowPlayingInfoCenter.nowPlayingInfo = info }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
            }
            let f27File = connectActive ? "conn:\(connectDeviceName.prefix(8))" : (currentFile.isEmpty ? "web" : String(currentFile.prefix(14)))
            let f27Msg = "framework27 file=\(f27File) titulo=\(!title.isEmpty) portada=\(artworkImage != nil) tall=\(lastGoodTallURL != nil) sq=\(lastGoodSqURL != nil) anim=\(lastGoodAnimID) primaria=\(primaryConfirmed) web=\(webPlaying) keep=\(keepAlivePlayer?.timeControlStatus.rawValue ?? -1) cs=\(session?.isActive ?? false)"
            let nowF27 = Date()
            if f27Msg != lastFramework27Sig || nowF27.timeIntervalSince(lastFramework27At) > 30 {
                lastFramework27Sig = f27Msg
                lastFramework27At = nowF27
                onDebug?(f27Msg)
            }
            return
        }
        #endif
        let info = classicNowPlayingInfo()
        claimAudioSession()
        session?.nowPlayingInfoCenter.nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        onDebug?("active=\(session?.isActive ?? false) can=\(session?.canBecomeActive ?? false) titulo=\(!title.isEmpty) portada=\(artworkImage != nil) cat=\(AVAudioSession.sharedInstance().category)")
    }

    private func refreshElapsed() {
        if #available(iOS 27.0, *), npModel != nil, ownsNowPlaying27 { return } // el modelo lleva su reloj; en web los centros clásicos sí se refrescan
        guard !title.isEmpty, let session else { return }
        for center in [session.nowPlayingInfoCenter, MPNowPlayingInfoCenter.default()] {
            guard var info = center.nowPlayingInfo else { continue }
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedNow()
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlayingNow ? 1.0 : 0.0
            center.nowPlayingInfo = info
        }
    }

    // MARK: Arte

    private var lastPruneAt: Date = .distantPast
    private func pruneArtworkCache(keeping hash: String) {
        // Throttle: como mucho una poda por minuto. Listado+stat+borrado en artQueue.
        let nowP = Date()
        guard nowP.timeIntervalSince(lastPruneAt) > 60 else { return }
        lastPruneAt = nowP
        let keepSet = Set(([hash, lastGoodHash, lastPrefetchHash, prevPrefetchHash] + Array(generatingHashes)).filter { !$0.isEmpty })
        enqueueArt(priority: .veryLow, qos: .background) {
            let dir = MusSchemeHandler.musDir
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            var offlineHashes = Set<String>()
            for name in names where !name.hasPrefix("art-") && (name.hasSuffix(".jpg") || name.hasSuffix(".jpeg")) {
                offlineHashes.insert(Self.stableHash(Self.albumToken(ofLocalName: name)))
            }
            var total: Int64 = 0
            var groups: [String: (date: Date, size: Int64, files: [String])] = [:]
            for name in names where name.hasPrefix("art-") && (name.hasSuffix(".mp4") || name.hasSuffix(".jpg") || name.hasSuffix(".nv")) && !name.contains(".tmp-") {
                let path = dir.appendingPathComponent(name).path
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mod = (attrs[.modificationDate] as? Date) ?? .distantPast
                total += size
                let afterArt = name.dropFirst(4)
                let h = String(afterArt.prefix(while: { $0 != "_" && $0 != "." }))
                var g = groups[h] ?? (mod, 0, [])
                if mod > g.date { g.date = mod }
                g.size += size
                g.files.append(name)
                groups[h] = g
            }
            let limit: Int64 = 200 * 1024 * 1024
            if total < limit { return }
            let sorted = groups.sorted { $0.value.date < $1.value.date }
            // Pasada 1: purgar grupos solo-online; Pasada 2: solo si sigue >200 MB, offline antiguos (nunca keepSet).
            for allowOffline in [false, true] {
                if total < limit { break }
                for (h, g) in sorted {
                    if total < limit { break }
                    if keepSet.contains(h) { continue }
                    if !allowOffline && offlineHashes.contains(h) { continue }
                    var freed: Int64 = 0
                    for f in g.files {
                        let pth = dir.appendingPathComponent(f).path
                        let fsz = ((try? FileManager.default.attributesOfItem(atPath: pth)[.size]) as? NSNumber)?.int64Value ?? 0
                        if (try? FileManager.default.removeItem(atPath: pth)) != nil { freed += fsz }
                    }
                    total -= freed
                }
            }
        }
    }

    private func loadArtwork(cover: String) {
        artworkImage = nil
        artworkFailedHash = ""
        pruneArtworkCache(keeping: artHash())
        if cover.isEmpty { publish(); return }
        // cover puede ser URL remota (Spotify), musapp:// o http://127.0.0.1/local/... (descargas)
        if cover.hasPrefix("musapp://") || (cover.hasPrefix("http://127.0.0.1") && cover.contains("/local/")) {
            let pathPart = cover.hasPrefix("musapp://") ? (URL(string: cover)?.path ?? "") : (URL(string: cover)?.path ?? cover)
            if pathPart.hasPrefix("/local/"),
               let name = MusSchemeHandler.safeName(String(pathPart.dropFirst("/local/".count))),
               let img = UIImage(contentsOfFile: MusSchemeHandler.musDir.appendingPathComponent(name).path) {
                artworkImage = img; let startedAsync = resolveFullBleedAsync(image: img, hash: artHash()); publish(); if !startedAsync { ensureAnimatedClips() }; return
            }
            artworkFailedHash = artHash()
            publish(); return
        }
        if let name = MusSchemeHandler.safeName(cover),
           let img = UIImage(contentsOfFile: MusSchemeHandler.musDir.appendingPathComponent(name).path) {
            artworkImage = img; let startedAsync = resolveFullBleedAsync(image: img, hash: artHash()); publish(); if !startedAsync { ensureAnimatedClips() }; return
        }
        guard let url = URL(string: cover) else { artworkFailedHash = artHash(); publish(); return }
        let hash = Self.stableHash(Self.canonicalCoverBase(cover) ?? cover) // por identidad de imagen (online = offline)
        let dest = MusSchemeHandler.musDir.appendingPathComponent("art-" + hash + ".jpg")
        if let img = UIImage(contentsOfFile: dest.path) {
            artworkImage = img; let startedAsync = resolveFullBleedAsync(image: img, hash: artHash()); publish(); if !startedAsync { ensureAnimatedClips() }; return
        }
        Task {
            var okImg: UIImage?
            if let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10)),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let img = UIImage(data: data) {
                try? data.write(to: dest, options: .atomic)
                okImg = img
            }
            await MainActor.run { [weak self] in
                guard let self, self.artHash() == hash else { return }
                if let img = okImg {
                    self.artworkImage = img; let startedAsync = self.resolveFullBleedAsync(image: img, hash: self.artHash()); self.publish(); if !startedAsync { self.ensureAnimatedClips() }
                } else {
                    self.artworkFailedHash = hash
                    self.publish() // red/HTTP fallo: soltar el gate con los metadatos reales (§43)
                }
            }
        }
    }

    /// Fuente de verdad en disco para el clip vertical: evita desajustes a/b
    /// cuando isBackgrounded impide correr Vision.
    private func existingTallClip(hash: String) -> (url: URL, fullBleed: Bool)? {
        guard !hash.isEmpty else { return nil }
        let dir = MusSchemeHandler.musDir
        let ub = dir.appendingPathComponent("art-\(hash)_3x4v15b.mp4")
        if FileManager.default.fileExists(atPath: ub.path) { return (ub, true) }
        let ua = dir.appendingPathComponent("art-\(hash)_3x4v15a.mp4")
        if FileManager.default.fileExists(atPath: ua.path) { return (ua, false) }
        return nil
    }

    private func tallClipName(_ hash: String, fullBleed: Bool? = nil) -> String { "art-\(hash)_3x4v15\((fullBleed ?? resolvedFullBleedNow()) ? "b" : "a").mp4" }

    /// Modo de portada elegido en la app (A entera / B pantalla completa):
    /// regenera tall/clips del tema actual en el nuevo modo.
    func setArtMode(_ mode: String) {
        _ = mode // Smart Crop v12: la decisión es automática por portada; esto ya no elige nada
        artFullBleed = false
        UserDefaults.standard.removeObject(forKey: "musArtFullBleed")
        resolvedCache = nil
        if artworkImage != nil { ensureTallJpeg(); ensureAnimatedClips(); publish() }
    }

    /// JPEG vertical 720x960 (primer fotograma del clip 3:4: fade extendido
    /// detallado) en musDir como art-<hash>_tall.jpg: el JS lo ofrece como
    /// artwork alto de la metadata WebKit (la sesion que hoy manda en el Lock).
    private func ensureTallJpeg() {
        // Experimento online (§34): el tall SÍ se genera también en fuente web
        // y se publica por el centro clásico; si el sistema lo pinta a 3:4 se
        // gana sin tocar primacía (classicTrial=false se mantiene, ver §29).
        guard let img = artworkImage, !coverRef.isEmpty else { return }
        ensureTallJpeg(image: img, hash: artHash())
    }

    private func ensureTallJpeg(image img: UIImage, hash: String) {
        // La decisión a/b se calcula sobre ESTA imagen (nunca sobre la que suena):
        // dentro del detached, con normalizedForDecision + resolvedFullBleed.
        let fk = hash
        guard !tallJpegHashes.contains(fk) else { return }
        tallJpegHashes.insert(fk)
        // Pre-chequeo barato: si la decision ya esta en disco (final), no repetir Vision cada 2 s.
        let dirP = MusSchemeHandler.musDir
        let bJpegP = dirP.appendingPathComponent("art-\(hash)_tall15b.jpg")
        let bNvP = dirP.appendingPathComponent("art-\(hash)_tall15b.nv")
        if (FileManager.default.fileExists(atPath: dirP.appendingPathComponent("art-\(hash)_3x4v15b.mp4").path) && FileManager.default.fileExists(atPath: bJpegP.path))
            || (FileManager.default.fileExists(atPath: bJpegP.path) && !FileManager.default.fileExists(atPath: bNvP.path))
            || (FileManager.default.fileExists(atPath: dirP.appendingPathComponent("art-\(hash)_tall15a.jpg").path) && !tallClipNeedsVision(hash)) {
            tallJpegHashes.remove(fk)
            return
        }
        Task.detached(priority: .medium) { [weak self] in
            let resolvedFB: Bool
            var provFB = false
            var decJStore: ArtworkHybridV12.Decision? = nil
            if let cg = ArtworkComposer.normalizedForDecision(img) {
                let decJ = ArtworkComposer.resolvedDecision(cg: cg, preferFull: false)
                decJStore = decJ
                resolvedFB = decJ.useCrop
                provFB = decJ.provisional
            } else { resolvedFB = false }
            guard let self else { return }
            let dest = MusSchemeHandler.musDir.appendingPathComponent(self.tallJpegName(hash, fullBleed: resolvedFB))
            let nvMarker = dest.deletingPathExtension().appendingPathExtension("nv")
            if FileManager.default.fileExists(atPath: dest.path), !FileManager.default.fileExists(atPath: nvMarker.path) {
                await MainActor.run { self.tallJpegHashes.remove(fk) }
                return
            }
            let bgStart = ArtworkComposer.isBackgrounded
            var wrote = false
            if let L = ArtworkComposer.memoizedLayers(for: img, size: CGSize(width: 720, height: 960), soft: false, fullBleed: resolvedFB, hash: hash, decision: decJStore),
               let frame = ArtworkComposer.firstFrame(L, size: CGSize(width: 720, height: 960), mode: .tall),
               let data = frame.jpegData(compressionQuality: 0.90) {
                wrote = (try? data.write(to: dest, options: .atomic)) != nil
            }
            let bgEnd = ArtworkComposer.isBackgrounded
            let didWrite = wrote
            let noVision = resolvedFB ? (bgStart || bgEnd) : provFB // B sin Vision / A provisional: no fijar
            if didWrite && noVision { try? Data().write(to: nvMarker) }
            else if didWrite { try? FileManager.default.removeItem(at: nvMarker) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.tallJpegHashes.remove(fk)
                if didWrite { self.onTallReady?(hash) } // avisa al JS: su sondeo puede haber expirado (A1)
            }
        }
    }

    /// Genera (una vez por portada, en segundo plano) los clips 1:1 y 3:4 del
    /// arte animado de iOS 26+ y republica el Now Playing si sigue esta pista.
    private func ensureAnimatedClips() {
        // Experimento online (§34): también en web se generan/publican por el
        // centro clásico (sin becomeActive). WebKit sigue mandando su 512 si
        // el sistema ignora el centro clásico sin sesión activa.
        let bgNow = ArtworkComposer.isBackgrounded || UIApplication.shared.applicationState != .active
        if bgNow, ProcessInfo.processInfo.thermalState == .critical {
            ensureTallJpeg()
            return
        }
        if bgNow { ensureTallJpeg(); return } /* §79: encodes completos solo en primer plano; el tall estatico cubre el Lock */
        if bgNow { ensureTallJpeg(); return } /* §79: encodes completos solo en primer plano; el tall estatico cubre el Lock */
        if bgNow { ensureTallJpeg(); return } /* §79: encodes completos solo en primer plano; el tall estatico cubre el Lock */
        if bgNow { ensureTallJpeg(); return } /* §79: encodes completos solo en primer plano; el tall estatico cubre el Lock */
        if bgNow { ensureTallJpeg(); return } /* §79: encodes completos solo en primer plano; el tall estatico cubre el Lock */
        guard #available(iOS 26.0, *), let img = artworkImage, !coverRef.isEmpty else {
            ensureTallJpeg()
            return
        }
        let hash = artHash()
        let dir = MusSchemeHandler.musDir
        let sq = dir.appendingPathComponent("art-\(hash)_1x1v3.mp4")
        let targetTall = bgNow ? existingTallClip(hash: hash)?.url : dir.appendingPathComponent(tallClipName(hash))
        let hasTargetTall = targetTall.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if FileManager.default.fileExists(atPath: sq.path), hasTargetTall, (bgNow || !tallClipNeedsVision(hash)) {
            let tj = dir.appendingPathComponent(tallJpegName(hash, fullBleed: existingTallClip(hash: hash)?.fullBleed))
            if !FileManager.default.fileExists(atPath: tj.path) { ensureTallJpeg() }
            return
        }
        let gkey = hash
        if let fa = artFailAt[hash], Date().timeIntervalSince(fa) < 60 { return }
        guard !generatingHashes.contains(gkey) else { return }
        generatingHashes.insert(gkey)
        let fb = artFullBleed
        enqueueArt(priority: .veryHigh, qos: .userInitiated) { [weak self] in
            defer {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.generatingHashes.remove(gkey)
                    if !FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent("art-\(hash)_1x1v3.mp4").path) || self.existingTallClip(hash: hash) == nil {
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt = self.artFailAt.filter { Date().timeIntervalSince($0.value) < 3600 }
                        self.artFailAt[hash] = Date()
                    } else {
                        self.artFailAt.removeValue(forKey: hash)
                    }
                    if self.artHash() == hash { self.publish() }
                }
            }
            if self?.artHash() == hash {
                ArtworkVideoMaker.makeClips(image: img, hash: hash, dir: dir, fullBleed: fb, allowBackground: bgNow) { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.artHash() == hash else { return }
                        self.lastWebClassicSig = ""
                        self.publish()
                        self.requestPrimary27(force: true)
                    }
                }
            }
        }
    }

    /// Precarga la siguiente portada (puente prefetchCover desde el JS):
    /// descarga la imagen, la guarda como art-<hash>.jpg y genera sus clips
    /// en segundo plano para que al llegar la pista la animada ya esté lista.
    func prefetchCover(urlString: String) {
        guard #available(iOS 26.0, *), let url = URL(string: urlString), urlString.hasPrefix("http") else { return }
        let hash = Self.stableHash(Self.canonicalCoverBase(urlString) ?? urlString)
        let dest = MusSchemeHandler.musDir.appendingPathComponent("art-\(hash).jpg")
        if FileManager.default.fileExists(atPath: dest.path) {
            let destURL = dest
            enqueueArt(priority: .low, qos: .utility) { [weak self] in
                guard let self, let img = UIImage(contentsOfFile: destURL.path) else { return }
                DispatchQueue.main.async { self.prevPrefetchHash = self.lastPrefetchHash; self.lastPrefetchHash = hash; self.generateClipsDetached(image: img, hash: hash) }
            }
            return
        }
        guard !prefetching.contains(hash) else { return }
        prefetching.insert(hash)
        Task {
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let img = UIImage(data: data) {
                try? data.write(to: dest, options: .atomic)
                await MainActor.run { [weak self] in self?.prevPrefetchHash = self?.lastPrefetchHash ?? ""; self?.lastPrefetchHash = hash; self?.generateClipsDetached(image: img, hash: hash) }
            }
            _ = await MainActor.run { [weak self] in self?.prefetching.remove(hash) }
        }
    }

    /// Preview del Lock ya compuesta (pesada): una por portada y variante.
    private static let previewCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        c.totalCostLimit = 50_000_000
        return c
    }()

    /// Genera los clips del Lock para una portada descargada (modo offline):
    /// se llama al terminar la descarga y al reproducirla ya estan listos.
    func prepareArtwork(cover: String) {
        guard #available(iOS 26.0, *), !cover.isEmpty else { return }
        var name = cover
        if let u = URL(string: cover), u.path.hasPrefix("/local/") {
            name = String(u.path.dropFirst("/local/".count))
        }
        guard let safe = MusSchemeHandler.safeName(name) else { return }
        let fpath = MusSchemeHandler.musDir.appendingPathComponent(safe).path
        let chash = Self.stableHash(Self.canonicalCoverBase(name) ?? name)
        enqueueArt(priority: .low, qos: .utility) { [weak self] in
            guard let self, let img = UIImage(contentsOfFile: fpath) else { return }
            DispatchQueue.main.async { self.generateClipsDetached(image: img, hash: chash) }
        }
    }

    /// Precalienta en foreground (_3x4v15 + _1x1v3 + _tall15) de N+1 y N-1
    /// para evitar codificar en background al saltar de pista desde el Lock.
    private func preheatNeighborsInForeground() {
        guard !ArtworkComposer.isBackgrounded, UIApplication.shared.applicationState == .active else { return }
        let thermal = ProcessInfo.processInfo.thermalState
        let maxAhead: Int
        if thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled {
            maxAhead = 1
        } else if thermal == .fair {
            maxAhead = 2
        } else {
            maxAhead = currentFile.hasPrefix("stream:") ? 2 : 1
        }
        var covers: [String] = []
        let curHash = artHash()
        var seen = Set<String>()
        var queuedAhead = 0
        for next in nextLocalList.prefix(8) {
            if queuedAhead >= maxAhead { break }
            let c = next.c.isEmpty ? (next.f as NSString).deletingPathExtension + ".jpg" : next.c
            if c.isEmpty { continue }
            let h = Self.stableHash(Self.canonicalCoverBase(c) ?? c)
            if h.isEmpty || h == curHash || !seen.insert(h).inserted { continue }
            if existingTallClip(hash: h) != nil && !tallClipNeedsVision(h), FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent("art-\(h)_1x1v3.mp4").path) { continue }
            covers.append(c)
            queuedAhead += 1
        }
        if let prev = nativeHist.last {
            let c = prev.c.isEmpty ? (prev.f as NSString).deletingPathExtension + ".jpg" : prev.c
            if !c.isEmpty {
                let h = Self.stableHash(Self.canonicalCoverBase(c) ?? c)
                if !h.isEmpty, h != curHash, seen.insert(h).inserted, existingTallClip(hash: h) == nil || tallClipNeedsVision(h) {
                    covers.append(c)
                }
            }
        }
        if currentFile.hasPrefix("stream:") {
            for c in [lastOnlineNeighborCover, prevOnlineNeighborCover] where !c.isEmpty {
                let h = Self.stableHash(Self.canonicalCoverBase(c) ?? c)
                if !h.isEmpty, h != curHash, seen.insert(h).inserted, existingTallClip(hash: h) == nil || tallClipNeedsVision(h) {
                    covers.append(c)
                }
            }
        }
        for c in covers {
            if (c.hasPrefix("http://") || c.hasPrefix("https://")), !(c.hasPrefix("http://127.0.0.1") && c.contains("/local/")) {
                prefetchCover(urlString: c)
            } else {
                prepareArtwork(cover: c)
            }
        }
    }

    private func generateClipsDetached(image: UIImage, hash: String) {
        // Background: solo el tall estatico (makeClips escribe el resto en foreground, §46).
        if ArtworkComposer.isBackgrounded || UIApplication.shared.applicationState != .active {
            ensureTallJpeg(image: image, hash: hash)
            return
        }
        guard !generatingHashes.contains(hash) else { return }
        generatingHashes.insert(hash)
        enqueueArt(priority: .low, qos: .utility) { [weak self] in
            guard let self else { return }
            defer { DispatchQueue.main.async { [weak self] in self?.generatingHashes.remove(hash) } }
            guard !ArtworkComposer.isBackgrounded else { return }
            let resolvedFB: Bool
            var provFB = false
            if let cg = ArtworkComposer.normalizedForDecision(image) {
                let decG = ArtworkComposer.resolvedDecision(cg: cg, preferFull: false)
                resolvedFB = decG.useCrop
                provFB = decG.provisional
            } else { resolvedFB = false }
            let dir = MusSchemeHandler.musDir
            let sq = dir.appendingPathComponent("art-\(hash)_1x1v3.mp4")
            let tall = dir.appendingPathComponent(self.tallClipName(hash, fullBleed: resolvedFB))
            if !(FileManager.default.fileExists(atPath: sq.path) && FileManager.default.fileExists(atPath: tall.path) && !provFB && !self.tallClipNeedsVision(hash)) {
                if self.artHash() == hash { ArtworkVideoMaker.makeClips(image: image, hash: hash, dir: dir, fullBleed: resolvedFB) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.artHash() == hash && !provFB {
                    self.resolvedCache = (hash, false, resolvedFB)
                    self.lastWebClassicSig = ""
                    self.publish()
                    self.requestPrimary27(force: true)
                }
            }
        }
    }

    /// iOS 26+: portada animada = clip de vídeo LOCAL + preview calculada solo
    /// cuando el sistema la pide (primer fotograma del clip). El objeto se
    /// crea una sola vez por id (caché): republicar no recrea ni repinta la
    /// preview. Si el fichero aún no existe, nil y el sistema usa la estática.
    @available(iOS 26.0, *)
    private func animatedArtwork(variant: String, hash: String) -> MPMediaItemAnimatedArtwork? {
        guard let artworkImage = self.artworkImage ?? self.lastGoodArtwork else { return nil }
        let fb = existingTallClip(hash: hash)?.fullBleed ?? resolvedFullBleedNow()
        let clipName = variant == "3x4" ? tallClipName(hash, fullBleed: fb) : "art-\(hash)_1x1v3.mp4"
        let videoURL = MusSchemeHandler.musDir.appendingPathComponent(clipName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: videoURL.path) else { return nil }
        let tjName = tallJpegName(hash, fullBleed: fb)
        let tjPath = MusSchemeHandler.musDir.appendingPathComponent(tjName).path
        let tjSig = ((try? FileManager.default.attributesOfItem(atPath: tjPath)[.size] as? NSNumber)?.intValue ?? 0) + Int(((try? FileManager.default.attributesOfItem(atPath: tjPath)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))
        let id = "mus-\(hash)-\(variant)-\((attrs[.size] as? NSNumber)?.intValue ?? 0)-\(Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))-\(tjSig)"
        if let hit = animCache[id] as? MPMediaItemAnimatedArtwork { return hit }
        let img = artworkImage, tall = variant == "3x4"
        let a = MPMediaItemAnimatedArtwork(artworkID: id,
            previewImageRequestHandler: { @Sendable _ in
                // La composicion extendida es pesada: se calcula UNA vez por portada
                // y variante (el sistema pide la preview varias veces).
                let key = id as NSString
                if let hit = Self.previewCache.object(forKey: key) { return hit }
                let size = tall ? CGSize(width: 720, height: 960) : CGSize(width: 720, height: 720)
                let wantRatio = tall ? 0.75 : 1.0
                func ratioOk(_ ui: UIImage) -> Bool { abs(ui.size.width / max(1, ui.size.height) - wantRatio) < 0.01 }
                if tall, let data = try? Data(contentsOf: MusSchemeHandler.musDir.appendingPathComponent(tjName)),
                   let ui = UIImage(data: data), ratioOk(ui) {
                    Self.previewCache.setObject(ui, forKey: key)
                    return ui
                }
                // Primer fotograma con la MISMA composición (layers usa ciSoft en
                // background: se calcula igualmente, es un único frame bajo demanda).
                if let L = ArtworkComposer.layers(for: img, size: size, soft: false, fullBleed: fb),
                   let f = ArtworkComposer.firstFrame(L, size: size, mode: tall ? .tall : .square), ratioOk(f) {
                    Self.previewCache.setObject(f, forKey: key)
                    return f
                }
                // Nunca la imagen cuadrada original para la variante 3:4: el sistema
                // puede descartar el arte animado si la preview no respeta el ratio.
                let filled = ArtworkComposer.fillPreview(img, size: size)
                Self.previewCache.setObject(filled, forKey: key)
                return filled },
            videoAssetFileURLRequestHandler: { @Sendable _ in videoURL })
        if animCache.count > 6 { animCache.removeAll() }
        animCache[id] = a
        return a
    }

    // MARK: Comandos del sistema (Lock Screen / Control Center / auriculares)

    private var remoteCommandsRegistered = false
    private var sharedCommandsRegistered = false
    private var lastRemoteCmd = ""
    private var lastRemoteCmdAt: Date = .distantPast
    private var lastPlayPauseAtByCmd: [String: Date] = [:]
    private var streamResolveWatchdog: DispatchWorkItem?
    private var streamRequestID: Int = 0 { didSet { streamStateLock.lock(); _streamGen = streamRequestID; streamStateLock.unlock() } }
    private var isResolvingStream = false
    private var streamRetryToken = ""
    private var streamAttachAt: Date?
    private var streamReadyAt: Date?

    private func configureRemoteCommands() {
        if #available(iOS 27.0, *), npModel != nil {
            if !remoteCommandsRegistered, let session {
                registerCommands(session.remoteCommandCenter)
                remoteCommandsRegistered = true
            }
            // Tambien shared(): si iOS entrega el toque ahi (sin primacia del
            // framework), el dedupe de handleRemoteCommand evita el doble disparo.
            let shared = MPRemoteCommandCenter.shared()
            if !sharedCommandsRegistered, session?.remoteCommandCenter !== shared {
                registerCommands(shared)
                sharedCommandsRegistered = true
            }
            return
        }
        guard !remoteCommandsRegistered else { return }
        remoteCommandsRegistered = true
        if let session { registerCommands(session.remoteCommandCenter) }
        else { registerCommands(MPRemoteCommandCenter.shared()) }
    }

    private func dispatchRemoteCommand(_ cmd: String) {
        if Thread.isMainThread { handleRemoteCommand(cmd) }
        else { DispatchQueue.main.async { [weak self] in self?.handleRemoteCommand(cmd) } }
    }

    private func registerCommands(_ center: MPRemoteCommandCenter) {
        center.togglePlayPauseCommand.isEnabled = true
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .success }
            let run = {
                if self.currentFile.isEmpty, !self.isPlayingNow, !self.title.isEmpty,
                   self.keepAlivePlayer?.timeControlStatus != .playing {
                    self.ensureKeepAlivePlayer(); self.keepAlivePlayer?.play() // SDK aun pausado: reintegro seguro
                }
                self.handleRemoteCommand("togglePlayPause")
            }
            if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
            return .success
        }
        center.playCommand.addTarget { [weak self] _ in
            self?.dispatchRemoteCommand("play"); return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.dispatchRemoteCommand("pause"); return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.dispatchRemoteCommand("next"); return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.dispatchRemoteCommand("prev"); return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent, e.positionTime.isFinite {
                let ms = Int(max(0, e.positionTime) * 1000)
                self?.dispatchRemoteCommand("seek:\(ms)")
            }
            return .success
        }
    }


    // MARK: Spotify Connect Nativo (Alexa / altavoces externos con 3:4 y Lock instantáneo)

    func setSpotifyAuth(token: String, expiresAtMs: Double) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let changed = (t != connectAccessToken)
        connectAccessToken = t
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        connectTokenExpiresAt = (expiresAtMs > nowMs)
            ? Date(timeIntervalSince1970: expiresAtMs / 1000.0)
            : Date().addingTimeInterval(3000)
        if connectActive && (changed || connectPollWork == nil) {
            connectBackoffUntil = .distantPast
            scheduleConnectPoll(delay: 0.25)
        }
        if changed, connectActive, let pend = connectPendingCmd {
            connectPendingCmd = nil
            let preTrackFlush = connectTrackId
            let prePlayFlush = isPlayingNow
            sendConnectAPI(path: pend.path, method: pend.method, preferDeviceId: pend.preferDeviceId) { [weak self] in
                self?.startConnectBurst([0.55, 1.3, 2.6], preTrackId: preTrackFlush, prePlaying: prePlayFlush)
            }
        }
    }

    func enterConnectMode(deviceId: String, deviceName: String,
                          title: String, artist: String, cover: String,
                          durationMs: Double, posMs: Double, playing: Bool,
                          trackId: String, coverBase: String?, localSdkDeviceId: String) {
        let wasActive = connectActive
        let devChanged = !deviceId.isEmpty && deviceId != connectDeviceId
        if djActive { stopOfflineDJMode(keepPlayback: false) } else { cancelDJCrossfade() }
        if !localSdkDeviceId.isEmpty { connectLocalSdkDeviceId = localSdkDeviceId }
        if !deviceId.isEmpty { connectDeviceId = deviceId }
        if !deviceName.isEmpty { connectDeviceName = deviceName }
        connectEmptyPolls = 0
        connectNullItemRetries = 0

        if !wasActive {
            connectEpoch += 1
            connectPausedSince = nil
            streamRequestID += 1
            streamResolveWatchdog?.cancel(); streamResolveWatchdog = nil
            isResolvingStream = false
            endStreamTransition(stopKeepAlive: false)
            for t in localItemTokens { NotificationCenter.default.removeObserver(t) }
            localItemTokens.removeAll()
            player.pause()
            player.replaceCurrentItem(with: nil)
            currentFile = ""
            currentStreamURL = nil; currentStreamHeaders = [:]; currentStreamLocalFile = nil
            webPlaying = false
            connectActive = true
            pushLocalState() // limpiar localState a "none" de inmediato para que JS no mezcle estados
            onDebug?("connect-enter dev=\(connectDeviceName) id=\(connectDeviceId.prefix(8))")
        }

        // Si ya estábamos en Connect con el mismo dispositivo, manda Swift (no pisar con fotos viejas de JS)
        if !wasActive || devChanged {
            if devChanged { connectEpoch += 1; connectCommandSeq += 1 }
            let recentNativeCmd = Date().timeIntervalSince(connectLastCmdAt) < 2.5
            if !title.isEmpty && (!wasActive || !recentNativeCmd) {
                applyConnectMeta(title: title, artist: artist, cover: cover,
                                 durationMs: durationMs, posMs: posMs, playing: playing,
                                 trackId: trackId, coverBase: coverBase, forcePublish: true)
            } else if !wasActive {
                ensureConnectKeepAlive(playing: playing)
                publish()
                requestPrimary27(force: true)
            }
            startConnectBurst([0.55, 1.4, 2.8], preTrackId: connectTrackId, prePlaying: nil)
            fetchConnectQueue()
        } else if connectPollWork == nil {
            scheduleConnectPoll(delay: 0.5)
        }
    }

    /// Llamado desde JS tras elegir nueva pista/playlist/shuffle/volumen en la app:
    /// descarta cualquier poll en vuelo viejo y dispara burst limpio.
    func connectPoke() {
        guard connectActive else { return }
        connectCommandSeq += 1
        connectLastCmdAt = Date()
        connectEmptyPolls = 0
        connectNullItemRetries = 0
        connectBackoffUntil = .distantPast
        startConnectBurst([0.45, 1.15, 2.3, 3.8], preTrackId: connectTrackId, prePlaying: isPlayingNow)
    }

    func exitConnectMode(clearCard: Bool = false, stopKeepAlive: Bool = true) {
        guard connectActive else { return }
        connectEpoch += 1
        connectPausedSince = nil
        connectActive = false
        connectDeviceId = ""
        connectDeviceName = ""
        connectTrackId = ""
        connectPollWork?.cancel(); connectPollWork = nil
        connectPausedTimer?.cancel(); connectPausedTimer = nil
        connectBurstRemaining = []
        connectPollInFlight = false
        connectCommandSeq += 1
        connectPendingCmd = nil
        connectEmptyPolls = 0
        connectNullItemRetries = 0
        onDebug?("connect-exit clear=\(clearCard)")
        if clearCard {
            clearMedia()
        } else if stopKeepAlive && currentFile.isEmpty && !webPlaying {
            setKeepAlive(false)
        }
    }

    private func ensureConnectKeepAlive(playing: Bool) {
        if playing {
            connectPausedSince = nil
            connectPausedTimer?.cancel(); connectPausedTimer = nil
            keepAliveOff?.cancel(); keepAliveOff = nil
            ensureKeepAlivePlayer()
            keepAliveActive = true
            claimAudioSession(force: true)
            if !interruptionActive, keepAlivePlayer?.timeControlStatus != .playing {
                keepAlivePlayer?.play()
            }
        } else {
            // Deadline absoluto desde la primera pausa: los polls pausados cada 10 s NO lo re-arman.
            if connectPausedSince == nil { connectPausedSince = Date() }
            guard let since = connectPausedSince else { return }
            let remaining = 120 - Date().timeIntervalSince(since)
            connectPausedTimer?.cancel(); connectPausedTimer = nil
            if remaining <= 0 {
                connectPausedSince = nil
                keepAliveActive = false
                keepAlivePlayer?.pause()
                if UIApplication.shared.applicationState != .active {
                    connectPollWork?.cancel(); connectPollWork = nil
                }
                return
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.connectActive, !self.isPlayingNow else { return }
                if let ps = self.connectPausedSince, Date().timeIntervalSince(ps) < 120 {
                    self.ensureConnectKeepAlive(playing: false)
                    return
                }
                self.connectPausedSince = nil
                self.keepAliveActive = false
                self.keepAlivePlayer?.pause()
                if UIApplication.shared.applicationState != .active {
                    self.connectPollWork?.cancel(); self.connectPollWork = nil
                }
            }
            connectPausedTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
    }

    private func remainingConnectSec() -> TimeInterval {
        guard durationSec > 0 else { return 4.5 }
        return max(0, durationSec - elapsedNow())
    }

    private func applyConnectMeta(title newTitle: String, artist newArtist: String, cover newCover: String,
                                  durationMs: Double, posMs: Double, playing: Bool,
                                  trackId: String, coverBase explicitBase: String?, forcePublish: Bool) {
        let newBase = Self.canonicalCoverBase(explicitBase ?? newCover)
        let sameCover = (newBase != nil && newBase == self.coverBase)
            || (newCover == self.coverRef && !newCover.isEmpty)
            || (newCover.isEmpty && self.coverRef.isEmpty)
        let trackChanged = (!trackId.isEmpty && trackId != connectTrackId)
            || newTitle != self.title
            || newArtist != self.artist
            || !sameCover
        let playingChanged = (playing != isPlayingNow)
        let newPosSec = max(0, posMs / 1000.0)
        let drift = abs(elapsedNow() - newPosSec)

        deferPublish = true
        if !trackId.isEmpty { connectTrackId = trackId }
        self.title = newTitle
        self.artist = newArtist
        self.coverRef = newCover
        self.coverBase = newBase
        if durationMs > 0 { self.durationSec = durationMs / 1000.0 }
        else if trackChanged { self.durationSec = 0 }

        if trackChanged || playingChanged || drift > 1.8 || forcePublish {
            baseElapsed = newPosSec
            startedAt = playing ? Date() : nil
        }
        isPlayingNow = playing
        webPlaying = false

        if trackChanged && !sameCover {
            artworkImage = nil
            resolvedCache = nil
        }
        if (trackChanged || artworkImage == nil), !newCover.isEmpty, (!sameCover || artworkImage == nil) {
            loadArtwork(cover: newCover)
        } else if let img = artworkImage, trackChanged || forcePublish {
            let startedAsync = resolveFullBleedAsync(image: img, hash: artHash())
            if !startedAsync { ensureAnimatedClips() }
        }
        ensureConnectKeepAlive(playing: playing)
        deferPublish = false

        if trackChanged || playingChanged || drift > 1.8 || forcePublish {
            publish()
            if trackChanged || forcePublish || playing {
                requestPrimary27(force: trackChanged || forcePublish)
            }
        } else {
            refreshElapsed()
        }

        if trackChanged {
            fetchConnectQueue()
        }
    }

    private func startConnectBurst(_ delays: [TimeInterval], preTrackId: String, prePlaying: Bool?) {
        connectBurstRemaining = delays
        connectBurstPreTrackId = preTrackId
        connectBurstPrePlaying = prePlaying
        if let first = connectBurstRemaining.first {
            connectBurstRemaining.removeFirst()
            scheduleConnectPoll(delay: first)
        }
    }

    private func scheduleConnectPoll(delay: TimeInterval) {
        connectPollWork?.cancel(); connectPollWork = nil
        guard connectActive else { return }
        let d = max(0.25, delay)
        let work = DispatchWorkItem { [weak self] in self?.pollConnectNow() }
        connectPollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: work)
    }

    private func requestFreshSpotifyTokenIfNeeded(force: Bool = false) {
        let now = Date()
        guard force || now >= connectTokenExpiresAt.addingTimeInterval(-90) else { return }
        guard now.timeIntervalSince(connectTokenRefreshRequestedAt) > 15 else { return }
        connectTokenRefreshRequestedAt = now
        onNeedSpotifyToken?()
    }

    private func handleConnectRemoteCommand(_ effectiveCmd: String, rawCmd: String) {
        connectCommandSeq += 1
        connectLastCmdAt = Date()
        let preTrack = connectTrackId
        let prePlay = isPlayingNow

        if effectiveCmd == "play" {
            baseElapsed = elapsedNow()
            isPlayingNow = true
            startedAt = Date()
            ensureConnectKeepAlive(playing: true)
            publish()
            requestPrimary27(force: true)
            sendConnectAPI(path: "/v1/me/player/play", method: "PUT", preferDeviceId: false) { [weak self] in
                self?.startConnectBurst([0.5, 1.2, 2.4], preTrackId: preTrack, prePlaying: prePlay)
            }
            return
        }
        if effectiveCmd == "pause" {
            baseElapsed = elapsedNow()
            startedAt = nil
            isPlayingNow = false
            ensureConnectKeepAlive(playing: false)
            publish()
            sendConnectAPI(path: "/v1/me/player/pause", method: "PUT", preferDeviceId: false) { [weak self] in
                self?.startConnectBurst([0.5, 1.2, 2.4], preTrackId: preTrack, prePlaying: prePlay)
            }
            return
        }
        if effectiveCmd == "next" {
            beginStreamBackgroundTask()
            sendConnectAPI(path: "/v1/me/player/next", method: "POST", preferDeviceId: false) { [weak self] in
                self?.startConnectBurst([0.45, 1.05, 2.1, 3.6], preTrackId: preTrack, prePlaying: nil)
            }
            return
        }
        if effectiveCmd == "prev" {
            if durationSec > 0 && elapsedNow() > 3.5 {
                baseElapsed = 0
                startedAt = isPlayingNow ? Date() : nil
                publish()
                refreshElapsed()
                sendConnectAPI(path: "/v1/me/player/seek?position_ms=0", method: "PUT", preferDeviceId: false) { [weak self] in
                    self?.startConnectBurst([0.65, 1.6], preTrackId: preTrack, prePlaying: nil)
                }
            } else {
                beginStreamBackgroundTask()
                sendConnectAPI(path: "/v1/me/player/previous", method: "POST", preferDeviceId: false) { [weak self] in
                    self?.startConnectBurst([0.45, 1.05, 2.1, 3.6], preTrackId: preTrack, prePlaying: nil)
                }
            }
            return
        }
        if rawCmd.hasPrefix("seek:") {
            let rawMs = max(0, Double(rawCmd.dropFirst(5)) ?? 0)
            let clampedMs = durationSec > 0 ? min(rawMs, durationSec * 1000.0) : rawMs
            baseElapsed = clampedMs / 1000.0
            startedAt = isPlayingNow ? Date() : nil
            publish()
            refreshElapsed()
            sendConnectAPI(path: "/v1/me/player/seek?position_ms=\(Int(clampedMs))", method: "PUT", preferDeviceId: false) { [weak self] in
                self?.startConnectBurst([0.7, 1.8], preTrackId: preTrack, prePlaying: nil)
            }
            return
        }
        onMediaCommand?(rawCmd)
    }

    private func sendConnectAPI(path: String, method: String, preferDeviceId: Bool, didRetry: Bool = false, completion: @escaping () -> Void) {
        let epoch = connectEpoch
        requestFreshSpotifyTokenIfNeeded()
        guard !connectAccessToken.isEmpty else {
            connectPendingCmd = (path, method, preferDeviceId)
            requestFreshSpotifyTokenIfNeeded(force: true)
            completion()
            return
        }
        let useDev = preferDeviceId && !connectDeviceId.isEmpty
        let fullPath: String
        if useDev {
            let sep = path.contains("?") ? "&" : "?"
            let enc = connectDeviceId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? connectDeviceId
            fullPath = path + sep + "device_id=" + enc
        } else {
            fullPath = path
        }
        guard let url = URL(string: "https://api.spotify.com" + fullPath) else { completion(); return }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(connectAccessToken)", forHTTPHeaderField: "Authorization")
        connectSession.dataTask(with: req) { [weak self] _, resp, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, epoch == self.connectEpoch else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 {
                    self.connectPendingCmd = (path, method, preferDeviceId)
                    self.requestFreshSpotifyTokenIfNeeded(force: true)
                } else if code == 429, let raStr = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"), let ra = Double(raStr) {
                    self.connectBackoffUntil = Date().addingTimeInterval(min(60, max(3, ra)))
                } else if code == 404, !didRetry, !self.connectDeviceId.isEmpty {
                    self.sendConnectAPI(path: path, method: method, preferDeviceId: !preferDeviceId, didRetry: true, completion: completion)
                    return
                }
                self.onDebug?("connect-cmd \(method) \(path.prefix(26)) -> \(code)")
                completion()
            }
        }.resume()
    }

    private func pollConnectNow() {
        guard connectActive else { return }
        let now = Date()
        if now < connectBackoffUntil {
            scheduleConnectPoll(delay: connectBackoffUntil.timeIntervalSince(now) + 0.5)
            return
        }
        requestFreshSpotifyTokenIfNeeded()
        guard !connectAccessToken.isEmpty else {
            scheduleConnectPoll(delay: 3.0)
            return
        }
        guard !connectPollInFlight else {
            scheduleConnectPoll(delay: 1.5)
            return
        }
        connectPollInFlight = true
        let reqSeq = connectCommandSeq
        let epoch = connectEpoch
        let t0 = Date()
        guard let url = URL(string: "https://api.spotify.com/v1/me/player?additional_types=track,episode") else {
            connectPollInFlight = false
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(connectAccessToken)", forHTTPHeaderField: "Authorization")

        connectSession.dataTask(with: req) { [weak self] data, resp, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Solo la epoca duena del poll limpia el flag y toca estado (exit/re-entry descartan stale).
                if epoch == self.connectEpoch { self.connectPollInFlight = false }
                guard self.connectActive, epoch == self.connectEpoch else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let lagMs = Int(Date().timeIntervalSince(t0) * 1000)

                if code == 429 {
                    let ra = Double((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 6
                    self.connectBackoffUntil = Date().addingTimeInterval(min(60, max(3, ra)))
                    self.onDebug?("connect-429 retry=\(Int(ra))s")
                    self.scheduleConnectPoll(delay: self.connectBackoffUntil.timeIntervalSinceNow + 0.5)
                    return
                }
                if code == 401 {
                    self.requestFreshSpotifyTokenIfNeeded(force: true)
                    self.scheduleConnectPoll(delay: 3.0)
                    return
                }
                if code == 204 {
                    self.connectEmptyPolls += 1
                    if self.connectEmptyPolls <= 2 {
                        self.scheduleConnectPoll(delay: 3.5)
                        return
                    }
                    // Alexa en standby o transición larga: reflejar pausa sin borrar UI ni salir al primer bache
                    if self.isPlayingNow {
                        self.baseElapsed = self.elapsedNow()
                        self.startedAt = nil
                        self.isPlayingNow = false
                        self.ensureConnectKeepAlive(playing: false)
                        self.publish()
                    }
                    if self.connectEmptyPolls >= 12 {
                        self.endStreamBackgroundTask()
                        self.onConnectState?("{\"ended\":true}")
                        self.exitConnectMode(clearCard: true)
                        return
                    }
                    self.scheduleConnectPoll(delay: UIApplication.shared.applicationState == .active ? 8.0 : 12.0)
                    return
                }
                guard code == 200, let data,
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    self.scheduleConnectPoll(delay: 5.0)
                    return
                }

                if reqSeq != self.connectCommandSeq {
                    self.scheduleConnectPoll(delay: 0.45)
                    return
                }
                self.connectEmptyPolls = 0
                let dev = obj["device"] as? [String: Any]
                let devId = dev?["id"] as? String ?? ""
                let devName = dev?["name"] as? String ?? ""

                if !devId.isEmpty, !self.connectLocalSdkDeviceId.isEmpty, devId == self.connectLocalSdkDeviceId {
                    self.endStreamBackgroundTask()
                    self.onConnectState?("{\"movedLocal\":true}")
                    self.exitConnectMode(clearCard: false)
                    return
                }
                if !devId.isEmpty { self.connectDeviceId = devId }
                if !devName.isEmpty { self.connectDeviceName = devName }

                let playing = (obj["is_playing"] as? Bool) ?? false
                let progressMs = (obj["progress_ms"] as? NSNumber)?.doubleValue ?? 0
                let item = obj["item"] as? [String: Any]
                let tid = item?["id"] as? String ?? ""
                let name = item?["name"] as? String ?? ""
                let durMs = (item?["duration_ms"] as? NSNumber)?.doubleValue ?? 0

                // Alexa suele devolver item:null durante 1-3 s al cambiar pista o en grupos Echo: NO vaciar la app
                if name.isEmpty {
                    self.connectNullItemRetries += 1
                    if self.connectNullItemRetries <= 6 {
                        let d: TimeInterval = self.connectNullItemRetries <= 3 ? 1.4 : 4.5
                        self.scheduleConnectPoll(delay: d)
                        return
                    }
                    self.connectEmptyPolls += 1
                    self.connectNullItemRetries = 0
                    if self.connectEmptyPolls >= 12 {
                        self.onConnectState?("{\"ended\":true}")
                        self.exitConnectMode(clearCard: true)
                        return
                    }
                    self.scheduleConnectPoll(delay: 5.0)
                    return
                }
                self.connectNullItemRetries = 0

                let artistStr: String = {
                    if let arts = item?["artists"] as? [[String: Any]] {
                        return arts.compactMap { $0["name"] as? String }.joined(separator: ", ")
                    }
                    if let show = item?["show"] as? [String: Any], let sn = show["name"] as? String { return sn }
                    return ""
                }()
                let coverStr: String = {
                    let imgs = ((item?["album"] as? [String: Any])?["images"] as? [[String: Any]])
                        ?? (item?["images"] as? [[String: Any]]) ?? []
                    if let best = imgs.first(where: { (($0["width"] as? Int) ?? 0) >= 500 }) ?? imgs.first {
                        return best["url"] as? String ?? ""
                    }
                    return ""
                }()

                let prevTid = self.connectTrackId
                let prevPlaying = self.isPlayingNow
                let compPos = progressMs + (playing ? Double(lagMs) * 0.5 : 0)
                self.applyConnectMeta(title: name, artist: artistStr, cover: coverStr,
                                      durationMs: durMs, posMs: compPos, playing: playing,
                                      trackId: tid, coverBase: nil, forcePublish: false)

                // Foto cruda a JS con ts (JSONSerialization: intercalar sin escapar rompe el JSON)
                if let rawStr = String(data: data, encoding: .utf8) {
                    let changed = (tid != prevTid) || (playing != prevPlaying)
                    let tsMs = Int(Date().timeIntervalSince1970 * 1000)
                    if changed || UIApplication.shared.applicationState == .active,
                       let pktData = try? JSONSerialization.data(withJSONObject: ["raw": rawStr, "lag": lagMs, "ts": tsMs]),
                       let pkt = String(data: pktData, encoding: .utf8) {
                        self.onConnectState?(pkt)
                    }
                }

                let trackFlipped = !self.connectBurstPreTrackId.isEmpty && !tid.isEmpty && tid != self.connectBurstPreTrackId
                let playFlipped = self.connectBurstPrePlaying.map { $0 != playing } ?? false
                if trackFlipped || playFlipped {
                    self.connectBurstRemaining = []
                    self.endStreamBackgroundTask()
                }

                if let nextBurst = self.connectBurstRemaining.first {
                    self.connectBurstRemaining.removeFirst()
                    self.scheduleConnectPoll(delay: nextBurst)
                    return
                }
                self.endStreamBackgroundTask()

                if playing {
                    let rem = self.remainingConnectSec()
                    var nextDelay = (rem > 0.3 && rem < 4.5) ? (rem + 0.85) : 4.5
                    if UIApplication.shared.applicationState != .active, rem >= 10 { nextDelay = 15.0 } /* §79: bloqueado no hay prisa por refrescar el Lock */
                    self.scheduleConnectPoll(delay: nextDelay)
                } else if UIApplication.shared.applicationState == .active {
                    self.scheduleConnectPoll(delay: 6.0)
                } else if self.keepAliveActive {
                    self.scheduleConnectPoll(delay: 10.0)
                }
            }
        }.resume()
    }

    private func fetchConnectQueue() {
        guard connectActive, !connectAccessToken.isEmpty else { return }
        let epoch = connectEpoch
        let now = Date()
        guard now >= connectBackoffUntil else { return }
        if !connectTrackId.isEmpty, connectTrackId == connectLastQueueTrackId, now.timeIntervalSince(connectLastQueueAt) < 15 { return }
        guard now.timeIntervalSince(connectLastQueueAt) > 6 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) { [weak self] in self?.fetchConnectQueue() }
            return
        }
        connectLastQueueTrackId = connectTrackId
        connectLastQueueAt = now
        guard let url = URL(string: "https://api.spotify.com/v1/me/player/queue") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(connectAccessToken)", forHTTPHeaderField: "Authorization")
        connectSession.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self, epoch == self.connectEpoch, (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let qAny = obj["queue"] as? [Any] else { return }
            let q = qAny.compactMap { $0 as? [String: Any] }
            var urls: [String] = []
            var seen = Set<String>()
            for it in q.prefix(8) {
                let imgs = ((it["album"] as? [String: Any])?["images"] as? [[String: Any]])
                    ?? (it["images"] as? [[String: Any]]) ?? []
                guard let best = imgs.first(where: { (($0["width"] as? Int) ?? 0) >= 500 }) ?? imgs.first,
                      let u = best["url"] as? String, !u.isEmpty else { continue }
                let h = Self.stableHash(Self.canonicalCoverBase(u) ?? u)
                if seen.insert(h).inserted {
                    urls.append(u)
                    if urls.count >= 4 { break }
                }
            }
            guard !urls.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectActive else { return }
                for u in urls { self.prefetchCover(urlString: u) }
            }
        }.resume()
    }
}

// MARK: - DJ Offline (doble AVPlayer + crossfade de potencia constante)

extension LocalPlayer {

    func startOfflineDJ(mode: OfflineDJMode, crossfadeSec: Double, completion: @escaping (String) -> Void) {
        let clampedFade = min(max(crossfadeSec, 0.0), 12.0)
        djSessionEpoch += 1
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        let myDjEpoch = djSessionEpoch
        OfflineDJ.shared.prepareSet(mode: mode, avoidFiles: [], keepFirst: nil) { [weak self] tracks, total in
            guard let self else { completion("{}"); return }
            guard self.djSessionEpoch == myDjEpoch else { completion("{}"); return } /* parado/rearrancado durante el análisis */
            guard let first = tracks.first else {
                completion("{\"ok\":false,\"error\":\"Necesitas al menos 2 canciones descargadas\"}")
                return
            }
            self.cancelDJCrossfade()
            self.djActive = true
            self.djPendingNextAtEmpty = false
            self.djMode = mode
            self.djCrossfadeSec = clampedFade
            self.djTotalCount = total
            self.djIsMixing = false
            self.djMixNextTitle = ""
            self.djMixNextArtist = ""
            self.nextLocalRepeatTrack = false
            self.nextLocalCtx = true
            self.nativeHist = []
            self.djPlayedFiles = []
            self.djPlayedFiles = []
            self.djPlayedFiles = []
            self.djPlayedFiles = []
            self.djPlayedFiles = []
            self.nextLocalList = Array(tracks.dropFirst())
            self.installDJTimeObserver()
            self.playMirror(first)
            self.pushDJState()

            let payload: [String: Any] = [
                "ok": true,
                "active": true,
                "mode": mode.rawValue,
                "modeLabel": mode.label,
                "fadeSec": clampedFade,
                "count": total,
                "firstFile": first.f,
                "firstTitle": first.t,
                "firstArtist": first.a,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let str = String(data: data, encoding: .utf8) {
                completion(str)
            } else {
                completion("{\"ok\":true,\"firstFile\":\"\(first.f)\"}")
            }
        }
    }

    func updateOfflineDJ(mode: OfflineDJMode?, crossfadeSec: Double?, completion: @escaping (String) -> Void) {
        if let f = crossfadeSec, f >= 0 {
            djCrossfadeSec = min(max(f, 0.0), 12.0)
        }
        guard djActive else {
            pushDJState()
            completion(djStateJSON())
            return
        }
        if let newMode = mode, newMode != djMode {
            djMode = newMode
            let cur = currentFile
            let avoid = nativeHist.suffix(8).map(\.f) + (cur.isEmpty ? [] : [cur])
            djSessionEpoch += 1
            let myDjEpoch = djSessionEpoch
            OfflineDJ.shared.prepareSet(mode: newMode, avoidFiles: avoid, keepFirst: nil) { [weak self] tracks, total in
                guard let self, self.djActive, self.djSessionEpoch == myDjEpoch else { completion("{}"); return }
                self.djTotalCount = total
                self.nextLocalList = tracks.filter { $0.f != self.currentFile } /* el actual al completar, no el capturado */
                self.djPrerolledForFile = ""
                self.djPrerollReady = false
                self.pushDJState()
                completion(self.djStateJSON())
            }
        } else {
            djPrerolledForFile = ""
            djPrerollReady = false
            pushDJState()
            completion(djStateJSON())
        }
    }

    func stopOfflineDJMode(keepPlayback: Bool) {
        djSessionEpoch += 1
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        OfflineDJ.shared.cancelPendingAnalysis()
        let wasActive = djActive
        cancelDJCrossfade()
        removeDJTimeObserver()
        djActive = false
        djPendingNextAtEmpty = false
        djIsMixing = false
        djMixNextTitle = ""
        djMixNextArtist = ""
        djPrerolledForFile = ""
        djTriggerFiredForFile = ""
        djPrerollReady = false
        if keepPlayback {
            player.volume = djCurrentGain * userVolume /* §79: sin salto de volumen al detener */
        }
        if wasActive {
            pushDJState()
        }
    }

    func djNext() {
        guard djActive else { return }
        if nextLocalList.isEmpty {
            djPendingNextAtEmpty = true
            userWantsPlaying = true // next explícito: debe saltar aunque la pista actual siga sonando
            replenishDJQueueIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.djActive, self.djPendingNextAtEmpty, self.nextLocalList.first != nil else { return }
                self.djPendingNextAtEmpty = false
                if self.userWantsPlaying { self.nativeNext() }
            }
            return
        }
        nativeNext()
    }

    func djPrev() {
        guard djActive else { return }
        nativePrev()
    }

    func djSkipMix() {
        guard djActive, djIsMixing else { return }
        finishDJCrossfade()
    }

    func djSkipMix() {
        guard djActive, djIsMixing else { return }
        finishDJCrossfade()
    }

    func djSkipMix() {
        guard djActive, djIsMixing else { return }
        finishDJCrossfade()
    }

    func djSkipMix() {
        guard djActive, djIsMixing else { return }
        finishDJCrossfade()
    }

    func djSkipMix() {
        guard djActive, djIsMixing else { return }
        finishDJCrossfade()
    }

    func djStateJSON() -> String {
        let next = nextLocalList.first
        let dict: [String: Any] = [
            "active": djActive,
            "mode": djMode.rawValue,
            "modeLabel": djMode.label,
            "fadeSec": djCrossfadeSec,
            "mixing": djIsMixing,
            "mixProgress": djIsMixing ? djFadeProgress : 0,
            "mixProgress": djIsMixing ? djFadeProgress : 0,
            "mixProgress": djIsMixing ? djFadeProgress : 0,
            "mixProgress": djIsMixing ? djFadeProgress : 0,
            "mixProgress": djIsMixing ? djFadeProgress : 0,
            "mixTitle": djIsMixing ? djMixNextTitle : "",
            "mixArtist": djIsMixing ? djMixNextArtist : "",
            "nextTitle": next?.t ?? "",
            "nextArtist": next?.a ?? "",
            "count": djTotalCount,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    func pushDJState() {
        onDJState?(djStateJSON())
    }

    private func installDJTimeObserver() {
        removeDJTimeObserver()
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        djTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            self?.checkDJCrossfadeTick(currentTime: time)
        }
    }

    private func removeDJTimeObserver() {
        if let obs = djTimeObserver {
            player.removeTimeObserver(obs)
            djTimeObserver = nil
        }
    }

    private func checkDJCrossfadeTick(currentTime: CMTime) {
        guard djActive, isPlayingNow, !djIsMixing,
              djCrossfadeSec >= 1.5,
              !currentFile.isEmpty, !currentFile.hasPrefix("stream:"),
              !nextLocalRepeatTrack,
              nextLocalList.first != nil,
              currentTime.isNumeric, currentTime.seconds.isFinite else { return }

        let elapsed = currentTime.seconds
        let itemDur = player.currentItem?.duration.seconds ?? 0
        let refDur = durationSec > 0 ? durationSec : (itemDur.isFinite && itemDur > 0 ? itemDur : 0)
        guard let triggerSec = OfflineDJ.shared.crossfadeTriggerSec(
            for: currentFile,
            durationSec: refDur,
            crossfadeSec: djCrossfadeSec
        ) else { return }

        // 2.2s antes del punto de mezcla: pre-cargar y hacer preroll del deck saliente
        if elapsed >= triggerSec - 2.2, djPrerolledForFile != currentFile {
            prepareDJFadeOutDeck(for: currentFile, targetSec: triggerSec)
        }

        // Llegó el punto de mezcla: disparar crossfade (con el deck listo; si no, margen de 1.2s) (§79)
        if elapsed >= triggerSec, djTriggerFiredForFile != currentFile, djPrerollReady || elapsed >= triggerSec + 1.2 {
            triggerDJCrossfade(currentTime: currentTime)
        }
    }

    private func prepareDJFadeOutDeck(for fileName: String, targetSec: Double) {
        let url = MusSchemeHandler.musDir.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            djFadeOutPlayer?.pause(); djFadeOutPlayer?.replaceCurrentItem(with: nil); djFadeOutPlayer = nil
            djPrerolledForFile = fileName
            djPrerollReady = false
            return
        }
        djPrerolledForFile = fileName
        djPrerollTargetSec = targetSec
        djPrerollReady = false

        djFadeOutPlayer?.pause()
        let deck = AVPlayer(url: url)
        deck.automaticallyWaitsToMinimizeStalling = false
        deck.volume = 0.0
        djFadeOutPlayer = deck

        let t = CMTime(seconds: targetSec, preferredTimescale: 600)
        deck.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak deck] finished in
            guard let self, let deck, finished else { return }
            DispatchQueue.main.async {
                guard self.djFadeOutPlayer === deck, self.currentFile == fileName,
                      deck.status == .readyToPlay, deck.currentItem?.status == .readyToPlay else { return }
                deck.preroll(atRate: 1.0) { [weak self, weak deck] ok in
                    DispatchQueue.main.async {
                        guard let self, let deck, self.djFadeOutPlayer === deck, self.currentFile == fileName else { return }
                        self.djPrerollReady = ok
                    }
                }
            }
        }
    }

    private func triggerDJCrossfade(currentTime: CMTime) {
        guard let nextTrack = nextLocalList.first, !nextTrack.f.hasPrefix("stream:") else { return }
        let nextURL = MusSchemeHandler.musDir.appendingPathComponent(nextTrack.f)
        guard FileManager.default.fileExists(atPath: nextURL.path) else {
            nextLocalList.removeFirst()
            return
        }

        djTriggerFiredForFile = currentFile
        let outgoingGain = djCurrentGain

        // Guardar saliente en historial y avanzar cola
        nativeHist.append(currentMirrorTrack())
        if nativeHist.count > 100 { nativeHist.removeFirst() }
        nextLocalList.removeFirst()

        djIsMixing = true
        djMixNextTitle = nextTrack.t
        djMixNextArtist = nextTrack.a
        djFadeOutGain = outgoingGain
        djFadeInGain = OfflineDJ.shared.gain(for: nextTrack.f)
        let deckRemain = (player.currentItem?.duration.seconds ?? 0) - currentTime.seconds
        djFadeDuration = deckRemain > 0.5 ? min(max(1.5, djCrossfadeSec), max(0.5, deckRemain - 0.3)) : max(1.5, djCrossfadeSec)
        djFadeStartedAt = nil
        djFadePausedElapsed = 0
        djFadeHadStarted = false
        djFadePausedAt = nil
        djFadeWaitSince = Date()

        // Arrancar deck saliente exactamente en el tiempo actual de player
        if let deck = djFadeOutPlayer {
            deck.volume = outgoingGain * userVolume
            if djPrerollReady && abs(currentTime.seconds - djPrerollTargetSec) <= 0.35 {
                let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
                deck.setRate(1.0, time: currentTime, atHostTime: hostNow)
            } else {
                let tol = CMTime(seconds: 0.05, preferredTimescale: 600)
                deck.seek(to: currentTime, toleranceBefore: tol, toleranceAfter: tol) { [weak self, weak deck] _ in
                    DispatchQueue.main.async {
                        guard let self, let deck, self.djFadeOutPlayer === deck, self.djIsMixing else { return }
                        deck.play()
                    }
                }
            }
        }

        onDebug?("dj crossfade -> \(nextTrack.t) (\(String(format: "%.1f", djFadeDuration))s)")

        // Cargar pista entrante en el player principal (Lock Screen 3:4 + estado actualizados al instante)
        playMirror(nextTrack)
        startDJFadeTimer()
        pushDJState()
    }

    private func startDJFadeTimer() {
        djFadeTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.stepDJCrossfade()
        }
        RunLoop.main.add(timer, forMode: .common)
        djFadeTimer = timer
    }

    private func stepDJCrossfade() {
        guard djIsMixing else { finishDJCrossfade(); return }

        // Esperar a que la pista entrante quede lista y con seek de intro aplicado (máx 0.65s)
        if djFadeStartedAt == nil {
            let ready = (player.currentItem?.status == .readyToPlay) && pendingStartMs <= 0
            let waited = djFadeWaitSince.map { Date().timeIntervalSince($0) } ?? 0
            if !ready && waited < 1.5 { return }
            djFadeStartedAt = Date().addingTimeInterval(-djFadePausedElapsed)
        }

        guard let started = djFadeStartedAt else { return }
        let elapsed = Date().timeIntervalSince(started)
        let p = min(1.0, max(0.0, elapsed / max(0.5, djFadeDuration)))

        djFadeProgress = p
        if abs(p - djLastPushedProgress) >= 0.05 { djLastPushedProgress = p; pushDJState() }
        djFadeProgress = p
        if abs(p - djLastPushedProgress) >= 0.05 { djLastPushedProgress = p; pushDJState() }
        djFadeProgress = p
        if abs(p - djLastPushedProgress) >= 0.05 { djLastPushedProgress = p; pushDJState() }
        djFadeProgress = p
        if abs(p - djLastPushedProgress) >= 0.05 { djLastPushedProgress = p; pushDJState() }
        djFadeProgress = p
        if abs(p - djLastPushedProgress) >= 0.05 { djLastPushedProgress = p; pushDJState() }
        // Curva de potencia constante (coseno saliente / seno entrante)
        let angle = p * (.pi * 0.5)
        djFadeOutPlayer?.volume = djFadeOutGain * Float(cos(angle)) * userVolume
        player.volume = djFadeInGain * Float(sin(angle)) * userVolume

        if p >= 1.0 {
            finishDJCrossfade()
        }
    }

    func finishDJCrossfade() {
        djFadeTimer?.invalidate()
        djFadeTimer = nil
        djFadeOutPlayer?.pause()
        djFadeOutPlayer?.replaceCurrentItem(with: nil)
        djFadeOutPlayer = nil
        djFadeStartedAt = nil
        djFadePausedElapsed = 0
        djFadeHadStarted = false
        djFadePausedAt = nil
        djFadeWaitSince = nil
        djPrerollReady = false
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djIsMixing = false
        djMixNextTitle = ""
        djMixNextArtist = ""
        player.volume = (djActive ? djCurrentGain : 1.0) * userVolume
        pushDJState()
    }

    func cancelDJCrossfade() {
        let wasMixing = djIsMixing
        djFadeTimer?.invalidate()
        djFadeTimer = nil
        djFadeOutPlayer?.pause()
        djFadeOutPlayer?.replaceCurrentItem(with: nil)
        djFadeOutPlayer = nil
        djFadeStartedAt = nil
        djFadePausedElapsed = 0
        djFadeHadStarted = false
        djFadePausedAt = nil
        djFadeWaitSince = nil
        djPrerollReady = false
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djFadeProgress = 0
        djLastPushedProgress = -1
        djIsMixing = false
        djMixNextTitle = ""
        djMixNextArtist = ""
        player.volume = (djActive ? djCurrentGain : 1.0) * userVolume
        if wasMixing { pushDJState() }
    }

    func pauseDJCrossfadeIfNeeded() {
        guard djIsMixing, djFadePausedAt == nil else { return } /* idempotente: una 2ª pausa no recalcula el elapsed */
        if let started = djFadeStartedAt {
            djFadePausedElapsed = max(0, Date().timeIntervalSince(started))
            djFadeHadStarted = true
        }
        djFadePausedAt = Date()
        djFadeTimer?.invalidate()
        djFadeTimer = nil
        djFadeOutPlayer?.pause()
    }

    func resumeDJCrossfadeIfNeeded() {
        guard djIsMixing else { return }
        if let pausedAt = djFadePausedAt, Date().timeIntervalSince(pausedAt) > 12.0 {
            finishDJCrossfade()
            return
        }
        djFadePausedAt = nil
        if djFadeHadStarted { djFadeStartedAt = Date().addingTimeInterval(-djFadePausedElapsed) } else { djFadeWaitSince = Date() }
        djFadeOutPlayer?.play()
        startDJFadeTimer()
    }

    func replenishDJQueueIfNeeded() {
        guard djActive, !djRefilling, nextLocalList.count <= 2 else { return }
        djRefilling = true
        let mode = djMode
        let myDjEpoch = djSessionEpoch
        let avoid = Array(djPlayedFiles) + [currentFile] + nextLocalList.map(\.f)
        OfflineDJ.shared.prepareSet(mode: mode, avoidFiles: avoid, keepFirst: nil) { [weak self] tracks, total in
            guard let self else { return }
            self.djRefilling = false
            guard self.djActive, self.djSessionEpoch == myDjEpoch else { return }
            self.djTotalCount = total
            let existing = Set(self.nextLocalList.map(\.f) + [self.currentFile])
            let add = tracks.filter { !existing.contains($0.f) }
            if !add.isEmpty {
                self.nextLocalList.append(contentsOf: add)
            } else {
                self.djPlayedFiles.removeAll() /* ciclo completo: se puede volver a empezar */
            } else {
                self.djPlayedFiles.removeAll() /* ciclo completo: se puede volver a empezar */
            } else {
                self.djPlayedFiles.removeAll() /* ciclo completo: se puede volver a empezar */
            } else {
                self.djPlayedFiles.removeAll() /* ciclo completo: se puede volver a empezar */
            } else {
                self.djPlayedFiles.removeAll() /* ciclo completo: se puede volver a empezar */
            }
            self.pushDJState()
            if self.djPendingNextAtEmpty, self.djActive, !self.nextLocalList.isEmpty {
                self.djPendingNextAtEmpty = false
                if self.userWantsPlaying { self.nativeNext() }
            }
        }
    }
}
