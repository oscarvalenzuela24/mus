import AuthenticationServices
import CoreMotion
import SwiftUI
import WebKit

// MARK: - Puente --------------------------------------------------------------
// El JS llama window.NativeBridge.<metodo>(...) igual que en Android.
// WKScriptMessageHandler es asíncrono, así que un shim inyectado en
// document-start expone la misma API síncrona/aparente: los métodos con
// retorno leen de una caché que el nativo rellena con __bridgePush(...),
// y los de "disparar y olvidar" hacen postMessage al handler Swift.
//
// Métodos que usa index.html (verificado por grep):
//   isTv, openAuth, clearHistory, consumeCode, deviceModel, setKeepAwake,
//   setFullscreen, setPanelOpen, showKeyboard, hideKeyboard, openExternal,
//   listDownloads, saveFile, ytSearchAsync, ytSearchResult, ytDownload,
//   downloadStatus, deleteDownload, playLocalFileNative, pauseLocalNative,
//   resumeLocalNative, seekLocalNative, stopLocalNative, localState,
//   setMediaInfo, clearMedia

private let bridgeShim = """
window.__musIOS = 1;
if (!window.NativeBridge) {
  var __pending = {}, __seq = 0, __cache = {};
  window.__bridgeReply = function(id, v, gen){ if (typeof gen !== 'undefined' && typeof window.__bridgeGen !== 'undefined' && gen !== window.__bridgeGen) return; if (__pending[id]) { __pending[id](v); delete __pending[id]; } };
  window.__bridgePush = function(k, v){ __cache[k] = v; if (k === 'bridgeGen') window.__bridgeGen = parseInt(v, 10) || 0; if (k === 'tilt') { try { window.dispatchEvent(new CustomEvent('mus-tilt', { detail: v })); } catch (e) {} } };
  function call(m, a, t) {
    return new Promise(function(res) {
      var id = ++__seq; __pending[id] = res;
      window.webkit.messageHandlers.musBridge.postMessage({ id: id, m: m, a: a || [] });
      setTimeout(function(){ if (__pending[id]) { var fn = __pending[id]; delete __pending[id]; fn(''); } }, t || 10000);
    });
  }
  /* Base canonica de portada (variable de clausura: las propiedades de un
     literal de objeto NO crean identificadores; llamarla suelta lanzaba
     ReferenceError y setMediaInfo nunca llegaba a nativo). */
  var __musCoverBase = function(c){ try { if (!c) return ''; var u = String(c); if (u.indexOf('/local/') >= 0) { var nm = decodeURIComponent(u.split('/local/').pop().split('?')[0].split('#')[0]); if (nm.indexOf('alb-') === 0) return 'img-' + nm.slice(4).replace(/\\.[^.]+$/, ''); return nm; } if (u.indexOf('musapp://') === 0) { var mp = u.split('/').pop(); if (mp.indexOf('alb-') === 0) return 'img-' + mp.slice(4).replace(/\\.[^.]+$/, ''); return mp; } if (/^https?:\\/\\//.test(u)) { var seg = u.split('?')[0].split('#')[0].split('/').pop().split('.'); if (seg.length > 1) seg.pop(); var stem = seg.join('.'); if (stem) return 'img-' + stem; } return u; } catch (e) { return String(c || ''); } };
  window.NativeBridge = {
    isTv: function(){ return false; },
    deviceModel: function(){ return __cache.deviceModel || 'iPhone'; },
    openAuth: function(u){ call('openAuth', [u]); },
    clearHistory: function(){ call('clearHistory'); },
    migrateStorage: function(j){ call('migrateStorage', [j]); },
    consumeCode: function(){ var v = __cache.oauthCode || ''; __cache.oauthCode = ''; call('consumeCode', []); return v; },
    oauthState: function(){ return __cache.oauthState || ''; },
    clearCookies: function(){ call('clearCookies'); },
    setKeepAwake: function(on){ call('setKeepAwake', [on ? 1 : 0]); },
    setArtMode: function(m){ call('setArtMode', [m]); },
    setFullscreen: function(f){ call('setFullscreen', [f ? 1 : 0]); },
    setPanelOpen: function(o){ call('setPanelOpen', [o ? 1 : 0]); },
    showKeyboard: function(){ call('showKeyboard'); return false; },
    hideKeyboard: function(){ call('hideKeyboard'); },
    openExternal: function(u){ call('openExternal', [u]); },
    listDownloads: function(){ var nw = Date.now(); if (!window.__listDlAt || nw - window.__listDlAt > 5000) { window.__listDlAt = nw; call('listDownloads'); } return __cache.downloads || '[]'; },
    saveFile: function(f, b){ return call('saveFile', [f, b]); }, // Promise<"1"|"">: resultado real (§43)
    ytSearchAsync: function(q){ var id = ++__seq; call('ytSearchAsync', [q, id]); return id; },
    ytSearchResult: function(id){ return __cache['search:' + id] || ''; },
    ytDownload: function(v, b, d){ var id = ++__seq; call('ytDownload', [v, b, id, d || 0]); return id; },
    ytCancel: function(id){ call('ytCancel', [id]); },
    playOnlineStreamNative: function(q, t, a, c, d, s2, tk, tid){ var cb = ''; try { cb = __musCoverBase(c); } catch (ex) {} return call('playOnlineStreamNative', [q, t, a, c, d || 0, s2 || 0, tk || '', cb, tid || '']); },
    prefetchOnlineStream: function(q, c, d, t){ call('prefetchOnlineStream', [q, c || '', d || 0, t || '']); },
    downloadStatus: function(id){ return __cache['dl:' + id] || 'working'; },
    deleteDownload: function(f){ window.__listDlAt = 0; call('deleteDownload', [f]); },
    playLocalFileNative: function(f, s, d){ call('playLocalFileNative', [f, s || 0, d || 0]); },
    setNextLocal: function(f, r){ call('setNextLocal', [f, r]); },
    regenArtwork: function(){ call('regenArtwork', []); },
    pauseLocalNative: function(){ call('pauseLocalNative'); },
    resumeLocalNative: function(){ call('resumeLocalNative'); },
    seekLocalNative: function(ms){ call('seekLocalNative', [ms]); },
    stopLocalNative: function(){ call('stopLocalNative'); },
    localState: function(){ return __cache.localState || 'none'; },
    // Base canonic de portada para el hash nativo (misma forma venga de donde venga):
    // URL remota 640 => la URL; fichero local => solo el nombre. Sin esto, la misma
    // portada online/offline generaba dos hashes y duplicaba caches.
    musCoverBase: __musCoverBase,
    debugNowPlaying: function(){ return __cache.nowPlayingDebug || ''; },
    debugRing: function(){ return __cache.debugRing || ''; },
    setMediaInfo: function(t, a, c, d, p, n, e){ var cb = ''; try { cb = __musCoverBase(c); } catch (ex) {} call('setMediaInfo', [t, a, c, d, p, n, e, cb]); },
    clearMedia: function(){ call('clearMedia'); },
    setSpotifyAuth: function(t, e){ call('setSpotifyAuth', [t || '', e || 0]); },
    enterConnectMode: function(did, dname, t, a, c, d, p, n, tid, lid){
      var cb = ''; try { cb = __musCoverBase(c); } catch (ex) {}
      call('enterConnectMode', [did || '', dname || '', t || '', a || '', c || '', d || 0, p || 0, n ? 1 : 0, tid || '', cb, lid || '']);
    },
    exitConnectMode: function(clr){ call('exitConnectMode', [clr ? 1 : 0]); },
    connectCommand: function(cmd){ call('connectCommand', [cmd || '']); },
    connectPoke: function(){ call('connectPoke'); },
    connectState: function(){ return __cache.connectState || ''; },
    prefetchCover: function(u){ call('prefetchCover', [u]); },
    prepareArtwork: function(u){ call('prepareArtwork', [u]); },
    haptic: function(){ call('haptic'); },
    syncDock: function(j){ call('syncDock', [j || '{}']); },
    fetchLyrics: function(t, a, al, d, force){ return call('fetchLyrics', [t || '', a || '', al || '', d || 0, force ? 1 : 0], 60000); },
    getMusicSources: function(){ return __cache.musicSources || '{}'; },
    setMusicSources: function(j){ return call('setMusicSources', [j || '{}']); },
    audioTechInfo: function(){ return __cache.audioTech || '{}'; },
    setNativeVolume: function(v){ call('setNativeVolume', [v || 0]); },
    setTilt: function(on){ call('setTilt', [on ? 1 : 0]); },
    djState: function(){ return __cache.djState || '{}'; },
    startOfflineDJ: function(mode, fadeSec, norm, skipI){ return call('startOfflineDJ', [mode || 'flow', fadeSec != null ? fadeSec : 6, norm != null ? norm : -1, skipI != null ? skipI : -1], 60000); },
    updateOfflineDJ: function(mode, fadeSec, norm, skipI){ return call('updateOfflineDJ', [mode || '', fadeSec != null ? fadeSec : -1, norm != null ? norm : -1, skipI != null ? skipI : -1], 45000); },
    stopOfflineDJ: function(){ call('stopOfflineDJ', []); },
    djNext: function(){ call('djNext', []); },
    djSkipMix: function(){ call('djSkipMix', []); },
    djPrev: function(){ call('djPrev', []); },
    lowPower: function(){ return __cache.lowPower === '1'; }
  };
}
"""

// MARK: - Scheme handler (como serveAsset/serveLocalFile en Android) ---------
// musapp://app/index.html        -> web/index.html del bundle
// musapp://app/local/<fichero>   -> <Documents>/mus/<fichero> (audio/portadas)

final class MusSchemeHandler: NSObject, WKURLSchemeHandler {
    private var cancelledTasks: Set<ObjectIdentifier> = []
    private var activeTasks: [ObjectIdentifier: WKURLSchemeTask] = [:]
    private let cancelledLock = NSRecursiveLock()
    private func isCancelled(_ task: WKURLSchemeTask) -> Bool {
        cancelledLock.lock(); defer { cancelledLock.unlock() }
        return cancelledTasks.contains(ObjectIdentifier(task))
    }
    // Envio atomico check+call bajo el mismo lock que marca stop():
    // llamar didReceive/didFinish en una tarea parada lanza NSException.
    /// WKURLSchemeTask NO es thread-safe: toda llamada didReceive/didFinish/didFail va en main (mismo hilo que stop:).
    private func runOnMainSync(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.sync(execute: body) }
    }
    private func sendLocked(_ task: WKURLSchemeTask, _ body: @escaping () -> Void) -> Bool {
        var ok = false
        runOnMainSync {
            self.cancelledLock.lock(); defer { self.cancelledLock.unlock() }
            if !self.cancelledTasks.contains(ObjectIdentifier(task)) { body(); ok = true }
        }
        return ok
    }
    private func finishTask(_ task: WKURLSchemeTask) {
        runOnMainSync {
            self.cancelledLock.lock(); defer { self.cancelledLock.unlock() }
            let id = ObjectIdentifier(task)
            if !self.cancelledTasks.contains(id) { task.didFinish() }
            self.activeTasks.removeValue(forKey: id)
            self.cancelledTasks.remove(id)
        }
    }
    /// Limpia el registro de una tarea cancelada por WebKit (stop) que el pump abandona:
    /// sin esto activeTasks retenia cada tarea cancelada para siempre.
    private func releaseTask(_ task: WKURLSchemeTask) {
        cancelledLock.lock(); defer { cancelledLock.unlock() }
        let id = ObjectIdentifier(task)
        activeTasks.removeValue(forKey: id)
        cancelledTasks.remove(id)
    }
    private func failTask(_ task: WKURLSchemeTask, _ err: Error) {
        runOnMainSync {
            self.cancelledLock.lock(); defer { self.cancelledLock.unlock() }
            let id = ObjectIdentifier(task)
            if !self.cancelledTasks.contains(id) { task.didFailWithError(err) }
            self.activeTasks.removeValue(forKey: id)
            self.cancelledTasks.remove(id)
        }
    }
    static let musDir: URL = {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("mus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var d = dir
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        try? d.setResourceValues(vals)
        return dir
    }()

    /// Nombre plano seguro: sin rutas, sin "..", sin "/" (los ficheros de mus son planos).
    static func safeName(_ raw: String) -> String? {
        let dec = raw.removingPercentEncoding ?? raw
        if dec.isEmpty || dec == "." || dec == ".." || dec.hasPrefix(".")
            || dec.contains("/") || dec.contains("\\") || dec.contains("\0") { return nil }
        return dec
    }

    func webView(_ webView: WKWebView, start urlSchemeHandlerTask: WKURLSchemeTask) {
        guard let url = urlSchemeHandlerTask.request.url else {
            urlSchemeHandlerTask.didFailWithError(NSError(domain: "mus", code: 400))
            return
        }
        let path = url.path
        if path.hasPrefix("/local/") {
            streamLocalFile(task: urlSchemeHandlerTask, url: url, rawName: String(path.dropFirst("/local/".count)))
            return
        }
        let fileURL: URL?
        let mime: String
        var isIndex = false
        if path.hasSuffix("/migrate.html") {
            fileURL = Bundle.main.url(forResource: "migrate", withExtension: "html")
            mime = "text/html; charset=utf-8"
        } else if path == "/" || path.hasSuffix("/index.html") {
            fileURL = Bundle.main.url(forResource: "index", withExtension: "html")
            mime = "text/html; charset=utf-8"
            isIndex = true
        } else if path.hasSuffix("favicon.ico") {
            if let resp = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "0"]) {
                urlSchemeHandlerTask.didReceive(resp)
                urlSchemeHandlerTask.didReceive(Data())
                urlSchemeHandlerTask.didFinish()
            }
            return
        } else {
            urlSchemeHandlerTask.didFailWithError(NSError(domain: "mus", code: 404))
            return
        }
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else {
            urlSchemeHandlerTask.didFailWithError(NSError(domain: "mus", code: 404))
            return
        }
        // Range (AVPlayer pide rangos para seek): sin Range, respuesta completa
        // como siempre; con Range valido, 206 con el subrango; si no, 416.
        var bodyData = data
        var statusCode = 200
        var extra: [String: String] = [:]
        if !isIndex {
            extra["Accept-Ranges"] = "bytes"
            if let range = urlSchemeHandlerTask.request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
                let spec = String(range.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                if parts.count == 2 {
                    let total = data.count
                    var start = 0, end = total - 1, okRange = true
                    if parts[0].isEmpty {
                        if let suffix = Int(parts[1]), suffix > 0 { start = max(0, total - suffix) } else { okRange = false }
                    } else if let st = Int(parts[0]) {
                        start = st
                        end = parts[1].isEmpty ? total - 1 : (Int(parts[1]) ?? -1)
                    } else { okRange = false }
                    if !okRange || start < 0 || start >= total || end < start {
                        let h416 = ["Content-Type": mime, "Content-Length": "0", "X-Content-Type-Options": "nosniff", "Content-Range": "bytes */\(total)", "Accept-Ranges": "bytes"]
                        if let r416 = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: h416) {
                            urlSchemeHandlerTask.didReceive(r416)
                            urlSchemeHandlerTask.didFinish()
                            return
                        }
                    } else {
                        if end >= total { end = total - 1 }
                        bodyData = data.subdata(in: start..<(end + 1))
                        statusCode = 206
                        extra["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                    }
                }
            }
        }
        var headers = ["Content-Type": mime, "Content-Length": "\(bodyData.count)", "X-Content-Type-Options": "nosniff"]
        for (k, v) in extra { headers[k] = v }
        if isIndex { headers["Cache-Control"] = "no-cache" }
        guard let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeHandlerTask.didFailWithError(NSError(domain: "mus", code: 500))
            return
        }
        urlSchemeHandlerTask.didReceive(resp)
        urlSchemeHandlerTask.didReceive(bodyData)
        urlSchemeHandlerTask.didFinish()
    }

    // Overflow -> saturacion (nil solo si la sintaxis no es numerica en el inicio).
    private static func parseRange(_ header: String, total: UInt64) -> (UInt64, UInt64)? {
        guard header.hasPrefix("bytes="), total > 0 else { return nil }
        let spec = String(header.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        func u64(_ s: Substring) -> UInt64? { UInt64(s.trimmingCharacters(in: .whitespaces)) }
        var start: UInt64 = 0, end: UInt64 = total - 1
        if parts[0].isEmpty {
            let suffix = u64(parts[1]) ?? UInt64.max
            guard suffix > 0 else { return nil }
            start = suffix >= total ? 0 : total - suffix
        } else {
            guard let st = u64(parts[0]) else { return nil }
            start = st
            if !parts[1].isEmpty { end = u64(parts[1]) ?? UInt64.max }
        }
        if start > end || start >= total { return nil }
        if end >= total { end = total - 1 }
        return (start, end)
    }

    // Streaming por chunks (sin cargar el fichero entero en memoria).
    private func streamLocalFile(task: WKURLSchemeTask, url: URL, rawName: String) {
        // Registrar primero (retencion fuerte: el identificador no se reutiliza
        // mientras la tarea vive) y limpiar cualquier rastro heredado.
        cancelledLock.lock()
        cancelledTasks.remove(ObjectIdentifier(task))
        activeTasks[ObjectIdentifier(task)] = task
        cancelledLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.pumpStream(task: task, url: url, rawName: rawName)
        }
    }

    private func pumpStream(task: WKURLSchemeTask, url: URL, rawName: String) {
        guard let name = Self.safeName(rawName) else {
            failTask(task, NSError(domain: "mus", code: 403))
            return
        }
        let fileURL = Self.musDir.appendingPathComponent(name)
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            failTask(task, NSError(domain: "mus", code: 404))
            return
        }
        defer { try? handle.close() }
        let total = (try? handle.seekToEnd()) ?? 0 // throwing: sin NSException si el fichero desaparece
        let mime = Self.mime(for: name)
        var start: UInt64 = 0
        var end: UInt64 = total > 0 ? total - 1 : 0
        var statusCode = 200
        var unsatisfiable = false
        if total > 0, let range = task.request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
            if let r = Self.parseRange(range, total: total) {
                start = r.0; end = r.1; statusCode = 206
            } else {
                unsatisfiable = true
            }
        }
        if unsatisfiable {
            let h416 = ["Content-Type": mime, "Content-Length": "0", "X-Content-Type-Options": "nosniff", "Content-Range": "bytes */\(total)", "Accept-Ranges": "bytes"]
            if let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: h416) {
                _ = sendLocked(task) { task.didReceive(resp) }
            }
            finishTask(task)
            return
        }
        try? handle.seek(toOffset: start)
        let length: UInt64 = total > 0 ? (end - start + 1) : 0
        var headers = ["Content-Type": mime, "Content-Length": "\(length)", "X-Content-Type-Options": "nosniff", "Accept-Ranges": "bytes"]
        if name.hasPrefix("art-") { headers["Cache-Control"] = "no-cache" }
        if statusCode == 206 { headers["Content-Range"] = "bytes \(start)-\(end)/\(total)" }
        guard let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) else {
            failTask(task, NSError(domain: "mus", code: 500))
            return
        }
        guard sendLocked(task, { task.didReceive(resp) }) else { releaseTask(task); return }
        var remaining = length
        while remaining > 0 {
            if isCancelled(task) { releaseTask(task); return }
            let chunkSize = Int(min(remaining, 256 * 1024))
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            if !sendLocked(task, { task.didReceive(chunk) }) { releaseTask(task); return }
            remaining -= UInt64(chunk.count)
        }
        finishTask(task)
    }

    func webView(_ webView: WKWebView, stop urlSchemeHandlerTask: WKURLSchemeTask) {
        cancelledLock.lock()
        let stopId = ObjectIdentifier(urlSchemeHandlerTask)
        if activeTasks[stopId] != nil { cancelledTasks.insert(stopId) }
        cancelledLock.unlock()
    }

    static func mime(for name: String) -> String {
        let p = name.lowercased()
        if p.hasSuffix(".m4a") || p.hasSuffix(".mp4") { return "audio/mp4" }
        if p.hasSuffix(".webm") { return "audio/webm" }
        if p.hasSuffix(".mp3") { return "audio/mpeg" }
        if p.hasSuffix(".ogg") { return "audio/ogg" }
        if p.hasSuffix(".jpg") || p.hasSuffix(".jpeg") { return "image/jpeg" }
        if p.hasSuffix(".png") { return "image/png" }
        if p.hasSuffix(".wav") { return "audio/wav" }
        if p.hasSuffix(".webp") { return "image/webp" }
        if p.hasSuffix(".gif") { return "image/gif" }
        if p.hasSuffix(".svg") { return "image/svg+xml" }
        return "application/octet-stream"
    }
}

// MARK: - Vista ---------------------------------------------------------------

struct WebShellView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> MusTabBarController {
        MusTabBarController(web: WKWebViewController())
    }
    func updateUIViewController(_ uiViewController: MusTabBarController, context: Context) {}
    static func dismantleUIViewController(_ uiViewController: MusTabBarController, coordinator: ()) {
        uiViewController.web.teardownBridge()
    }
}

/// Proxy débil: sin esto WKUserContentController retiene al VC (ciclo hasta teardown).
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

final class WKWebViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate {
    private var webView: WKWebView!
    private let scheme = MusSchemeHandler()
    private let player = LocalPlayer()
    private let downloader = DownloadManager()
    /// Estado del Dock nativo (lo observa MusTabBarController).
    let dockState = LiquidGlassDockState()
    private var pendingDockTab: String?
    private let lyricsService = LyricsService()
    private let dockArtCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        return c
    }()
    private var dockArtKey: String = ""
    private var dockArtFailedAt: Date? = nil
    private let tiltMotion = CMMotionManager()
    private var tiltOn = false
    private var tiltBasePitch: Double? = nil
    private var tiltBaseRoll: Double? = nil
    private var lastTiltPushAt: Date = .distantPast
    private var lastTiltRX: Double = 99
    private var lastTiltRY: Double = 99
    private var dockArtTask: URLSessionDataTask?
    private var lastDockInsetPx: Int = -1
    private var authSession: ASWebAuthenticationSession?
    static weak var shared: WKWebViewController?

    override func viewDidLoad() {
        super.viewDidLoad()
        WKWebViewController.shared = self
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(scheme, forURLScheme: "musapp")
        config.websiteDataStore = .default() // localStorage persistente (tokens mus)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.dataDetectorTypes = []
        // Sin esto el SDK de Spotify no tiene gesto para autoplay en iOS;
        // aun así, construir el Player en un gesto del usuario (ver README).
        config.userContentController.addUserScript(
            WKUserScript(source: bridgeShim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(WeakScriptMessageHandler(self), name: "musBridge")

        // Al volver a primer plano, avisar al JS: puede haber perdido el
        // dispositivo Connect (404) y necesita reconectar/reanudar.
        shellTokens.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // iOS cierra los sockets de escucha al suspender la app: revivir el servidor local.
            LocalServer.shared.ensureRunning()
            self?.player.forcePushLocalState() // estado fresco en pendingCache y enviado SIN rebote async
            // Estado fresco ANTES que cualquier entrega (un solo conductor):
            self?.replayPending()
            self?.dispatchPendingOAuth()
            if let term = self?.pendingConnectTerminal { self?.deliverConnectState(term, isTerminal: true) }
            self?.webView?.evaluateJavaScript("window.__musForeground && window.__musForeground()", completionHandler: nil)
            // El fin/error pendiente va ANTES que los comandos Y solo se limpia
            // si la entrega tiene exito confirmado; si lo hubo, los next/prev/toggle
            // encolados se descartan en el callback (ya fueron consumidos por el avance).
            let hadPendFg = self?.deliverPendingEndedError() ?? false
            self?.flushDebugRing(force: true)
            if !hadPendFg { self?.flushPendingMediaCmds() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if !self.pendingLocalEnded && self.pendingLocalError == nil { self.flushPendingMediaCmds() }
            }
        })
        webView = WKWebView(frame: view.bounds, configuration: config)
        view.backgroundColor = .black
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        view.addSubview(webView)

        player.onMediaCommand = { [weak self] cmd in self?.execMediaCommand(cmd) }
        shellTokens.append(NotificationCenter.default.addObserver(forName: Notification.Name("NSProcessInfoPowerStateDidChangeNotification"), object: nil, queue: .main) { [weak self] _ in self?.pushLowPower() })
        shellTokens.append(NotificationCenter.default.addObserver(forName: Notification.Name("NSProcessInfoThermalStateDidChangeNotification"), object: nil, queue: .main) { [weak self] _ in self?.pushLowPower() })
        pushLowPower()
        player.onEnded = { [weak self] endedFile in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Offline bloqueado: no despertar WebContent; se entrega en didBecomeActive.
                if UIApplication.shared.applicationState != .active, !endedFile.hasPrefix("stream:") {
                    self.pendingEndedFile = endedFile
                    self.pendingLocalEnded = true
                    self.pendingDeliverRetries = 0
                    return
                }
                if endedFile.hasPrefix("stream:") {
                    // Registrar ANTES de entregar (sin reintento pre-programado: duplicaba
                    // la entrega si el callback no volvia, §66; el dedupe va en JS).
                    self.pendingEndedFile = endedFile
                    self.pendingLocalEnded = true
                }
                self.webView?.evaluateJavaScript("window.__localNativeEnded ? window.__localNativeEnded(\(jsQuote(endedFile))) : (() => { throw new Error('no-handler') })()") { [weak self] _, error in
                    guard let self else { return }
                    if error == nil {
                        if self.pendingEndedFile == endedFile { self.pendingLocalEnded = false; self.pendingEndedFile = ""; self.pendingDeliverRetries = 0 }
                        return
                    }
                    self.pendingEndedFile = endedFile
                    self.pendingLocalEnded = true
                    self.pendingDeliverRetries = 0
                    for d in [2.0, 6.0, 15.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                            guard let self, self.pendingLocalEnded, self.pendingEndedFile == endedFile else { return }
                            self.webView?.evaluateJavaScript("window.__localNativeEnded ? window.__localNativeEnded(\(jsQuote(endedFile))) : (() => { throw new Error('no-handler') })()") { [weak self] _, e2 in
                                if e2 == nil, self?.pendingEndedFile == endedFile { self?.pendingLocalEnded = false; self?.pendingEndedFile = "" }
                            }
                        }
                    }
                }
            }
        }
        player.onError = { [weak self] msg, failedFile in
            guard let self else { return }
            let js = "window.__localNativeError ? window.__localNativeError(\(jsQuote(msg)), \(jsQuote(failedFile))) : (() => { throw new Error('no-handler') })()"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if UIApplication.shared.applicationState != .active, !failedFile.hasPrefix("stream:") {
                    self.pendingLocalError = (msg, failedFile)
                    self.pendingDeliverRetries = 0
                    return
                }
                if failedFile.hasPrefix("stream:") {
                    self.pendingLocalError = (msg, failedFile)
                }
                self.webView?.evaluateJavaScript(js) { [weak self] _, error in
                    guard let self else { return }
                    if error == nil {
                        if self.pendingLocalError?.1 == failedFile { self.pendingLocalError = nil; self.pendingDeliverRetries = 0 }
                        return
                    }
                    self.pendingLocalError = (msg, failedFile)
                    self.pendingDeliverRetries = 0
                    for d in [2.0, 6.0, 15.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                            guard let self, let err = self.pendingLocalError, err.1 == failedFile else { return }
                            self.webView?.evaluateJavaScript("window.__localNativeError ? window.__localNativeError(\(jsQuote(err.0)), \(jsQuote(err.1))) : (() => { throw new Error('no-handler') })()") { [weak self] _, e2 in
                                if e2 == nil, self?.pendingLocalError?.1 == failedFile { self?.pendingLocalError = nil }
                            }
                        }
                    }
                }
            }
        }
        player.onLocalState = { [weak self] s in
            guard let self else { return }
            let parts = s.split(separator: "|", omittingEmptySubsequences: false)
            let fNow = parts.count > 3 ? String(parts[3]) : ""
            if !fNow.isEmpty, fNow != self.lastLocalStateFile {
                self.lastLocalStateFile = fNow
                self.audioTechGen += 1 /* cambio de pista nativo: invalida inspecciones en vuelo (§68) */
            }
            self.push(cacheKey: "localState", value: s)
        }
        player.onDebug = { [weak self] s in
            guard let self else { return }
            self.ringAppend("[\(Date())] \(s)")
            self.push(cacheKey: "nowPlayingDebug", value: s) // deduplicado por push()
            self.flushDebugRing(force: false)
        }
        player.onTallReady = { [weak self] hash in
            DispatchQueue.main.async { [weak self] in
                // En nativo manda el disco (no despertar WebContent); en SDK solo en foreground.
                guard let self, UIApplication.shared.applicationState == .active, !self.player.isNativeActive else { return }
                self.webView?.evaluateJavaScript("window.__tallReady && window.__tallReady(\(jsQuote(hash)))", completionHandler: nil)
            }
        }
        player.onConnectState = { [weak self] json in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let isTerminal = json.contains("\"ended\":true") || json.contains("\"movedLocal\":true")
                if isTerminal {
                    self.pendingConnectTerminal = json
                    self.pendingCache.removeValue(forKey: "connectState")
                    self.webView?.evaluateJavaScript("window.__bridgePush && window.__bridgePush('connectState', '')", completionHandler: nil)
                } else {
                    self.push(cacheKey: "connectState", value: json)
                }
                guard UIApplication.shared.applicationState == .active || isTerminal else { return }
                self.deliverConnectState(json, isTerminal: isTerminal)
            }
        }
        player.onNeedSpotifyToken = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.webView?.evaluateJavaScript(
                    "window.__refreshSpotifyTokenForNative && window.__refreshSpotifyTokenForNative(true)",
                    completionHandler: nil
                )
            }
        }
        downloader.onStatus = { [weak self] id, status in
            guard let self else { return }
            if status.hasPrefix("error:") || status.hasPrefix("done:") {
                let tag = status.hasPrefix("done:") ? "dl-ok" : "dl-err"
                self.ringAppend("[\(Date())] \(tag) \(status)")
                self.flushDebugRing(force: false)
            }
            self.push(cacheKey: "dl:\(id)", value: status)
        }
        downloader.onSearchResult = { [weak self] id, json in self?.push(cacheKey: "search:\(id)", value: json) }
        downloader.onChanged = { [weak self] in self?.refreshDownloadsCache(sync: true) } // determinista al terminar descarga (§43)
        Innertube.debugLog = { [weak self] msg in self?.player.onDebug?(msg) }
        player.onStreamAudioTech = { [weak self] track in
            let isHLS = track.mime.contains("mpegurl")
            let codec = isHLS ? "AAC" : (track.mime.contains("webm") ? "Opus" : (track.mime.contains("mp4") ? "AAC" : track.mime))
            let tech = AudioTechInspector.encode(source: "YouTube Music (Innertube)", codec: codec, container: isHLS ? "HLS" : (track.mime.contains("webm") ? "WebM" : "M4A"), bitrateKbps: track.bitrate > 0 ? Int((Double(track.bitrate) / 1000.0).rounded()) : 0, sampleRateHz: 44100, channels: 2, isLossless: false)
            self?.push(cacheKey: "audioTech", value: tech)
        }
        LyricsService.debugLog = { [weak self] msg in self?.player.onDebug?(msg) }
        MusicSources.debugLog = { [weak self] msg in self?.player.onDebug?(msg) }
        OfflineDJ.debugLog = { [weak self] msg in self?.player.onDebug?(msg) }
        player.onDJState = { [weak self] json in
            self?.push(cacheKey: "djState", value: json)
        }
        push(cacheKey: "musicSources", value: MusicSources.shared.publicConfigJSON())
        push(cacheKey: "djState", value: player.djStateJSON())
        push(cacheKey: "deviceModel", value: UIDevice.current.model)
        if LocalServer.shared.start() { serverOrigin = "http://127.0.0.1:\(LocalServer.shared.boundPort)" }
        shellTokens.append(NotificationCenter.default.addObserver(forName: Notification.Name("musLocalServerPortChanged"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let nu = "http://127.0.0.1:\(LocalServer.shared.boundPort)"
            if self.serverOrigin != nu {
                self.serverOrigin = nu
                if self.webView != nil { self.loadApp(code: nil) }
            }
        })
        refreshDownloadsCache()
        startApp()
        flushStoredOAuthCode()
    }

    func teardownBridge() {
        webReassertWork?.cancel(); webReassertWork = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "musBridge")
        for t in shellTokens { NotificationCenter.default.removeObserver(t) }
        shellTokens.removeAll()
    }

    deinit {
        webReassertWork?.cancel()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "musBridge")
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.webView.frame = CGRect(origin: .zero, size: size)
        }, completion: { [weak self] _ in
            guard let self else { return }
            self.webView.frame = CGRect(origin: .zero, size: size)
            self.webView?.evaluateJavaScript("window.dispatchEvent(new Event('resize'))", completionHandler: nil)
        })
    }

    private func loadApp(code: String?, state: String? = nil) {
        bridgePageGen += 1
        push(cacheKey: "bridgeGen", value: String(bridgePageGen))
        pendingCache = pendingCache.filter { !$0.key.hasPrefix("dl:") && !$0.key.hasPrefix("search:") }
        dockState.isVisible = false
        lastDockInsetPx = -1
        if LocalServer.shared.running { serverOrigin = "http://127.0.0.1:\(LocalServer.shared.boundPort)" }
        var url = URL(string: (serverOrigin ?? "musapp://app") + "/index.html")!
        var items: [URLQueryItem] = []
        if let code, !code.isEmpty { items.append(URLQueryItem(name: "code", value: code)) }
        if let state, !state.isEmpty { items.append(URLQueryItem(name: "state", value: state)) }
        if !items.isEmpty { url = url.appending(queryItems: items) }
        if serverOrigin != nil, migrationScript == nil,
           let mig = UserDefaults.standard.string(forKey: "musMigratedStorage"), !mig.isEmpty {
            let sc = WKUserScript(source: "try { if (!localStorage.getItem('sp_migrated_v1')) { window.__migratedStorage = JSON.parse(\(jsQuote(mig))); } } catch (e) {}", injectionTime: .atDocumentStart, forMainFrameOnly: true)
            webView.configuration.userContentController.addUserScript(sc)
            migrationScript = sc
            migrationPending = true
        }
        webView.load(URLRequest(url: url))
    }

    // Primer arranque: pasar del origen musapp:// al servidor local sin perder
    // la sesion guardada (migrate.html lee el localStorage antiguo y lo envia).
    private func startApp() {
        if serverOrigin != nil, !UserDefaults.standard.bool(forKey: "musOriginMigrated") {
            webView.load(URLRequest(url: URL(string: "musapp://app/migrate.html")!))
            func scheduleMigCheck(_ left: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, !UserDefaults.standard.bool(forKey: "musOriginMigrated") else { return }
                    if left > 0 {
                        self.webView.load(URLRequest(url: URL(string: "musapp://app/migrate.html")!))
                        scheduleMigCheck(left - 1)
                    } else {
                        self.loadApp(code: nil) // sin marcar migrado: al próximo arranque se reintenta con los datos intactos
                    }
                }
            }
            scheduleMigCheck(3)
            return
        }
        loadApp(code: nil)
    }

    private var serverOrigin: String?
    private var migrationScript: WKUserScript?
    private var migrationPending = false
    private var pendingCache: [String: String] = [:]
    private var pendingMediaCmds: [(String, Date, String)] = []
    private var pendingLocalEnded = false
    private var pendingEndedFile = ""
    private var pendingLocalError: (String, String)?
    private var pendingDeliverRetries = 0
    private var bridgePageGen = 0
    private var audioTechGen = 0
    private var lastLocalStateFile = ""
    private var pendingConnectTerminal: String?
    private var shellTokens: [NSObjectProtocol] = []
    private var debugRing: [String] = []
    private let ringLock = NSLock()
    private var ringSeq = 0
    private func ringAppend(_ line: String) {
        ringLock.lock()
        ringSeq += 1
        debugRing.append(line)
        if debugRing.count > 300 { debugRing.removeFirst(debugRing.count - 300) }
        ringLock.unlock()
    }
    private var lastRecoverAt: Date = .distantPast
    private var recoverAttempts = 0
    private var recoverScheduled = false
    private var recoverWorkItem: DispatchWorkItem?
    private var lastDidFinishAt: Date = .distantPast
    private var webReassertWork: DispatchWorkItem?

    /// Debounce 220 ms tras un comando remoto online (SDK): reaplica sesión web
    /// con force para pisar un pulso "Spotify Embedded" del iframe de la misma pista.
    private func scheduleWebMediaReassert() {
        webReassertWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.player.isNativeActive else { return }
            self.webView?.evaluateJavaScript("window.reassertTopSession && window.reassertTopSession(true, true)", completionHandler: nil)
        }
        webReassertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    private func push(cacheKey: String, value: String, force: Bool = false) {
        let apply = { [weak self] in
            guard let self else { return }
            // Sin cambios no hay que despertar al WebContent (localState/debug se empujaban 0,5-2 s sin parar).
            if !force, self.pendingCache[cacheKey] == value { return }
            if self.pendingCache.count > 80 {
                let stale = self.pendingCache.keys.filter { k in
                    guard k.hasPrefix("dl:") || k.hasPrefix("search:") else { return false }
                    let v = self.pendingCache[k] ?? ""
                    return !(v.hasPrefix("done:") || v.hasPrefix("error:"))
                }.sorted {
                    let na = Int($0.split(separator: ":").last ?? "") ?? 0
                    let nb = Int($1.split(separator: ":").last ?? "") ?? 0
                    return na < nb
                }
                for k in stale {
                    self.pendingCache.removeValue(forKey: k)
                    if self.pendingCache.count <= 60 { break }
                }
            }
            self.pendingCache[cacheKey] = value
            // Bloqueado: guardar sin despertar WKWebView en offline/nativo ni telemetría pasiva.
            if UIApplication.shared.applicationState != .active {
                let passive = (cacheKey == "nowPlayingDebug" || cacheKey == "debugRing" || cacheKey == "lowPower" || cacheKey == "downloads" || cacheKey == "connectState")
                if passive || self.player.isOfflineNativeActive || (cacheKey == "localState" && self.player.isNativeActive) {
                    return
                }
            }
            let js = "window.__bridgePush && window.__bridgePush(\(jsQuote(cacheKey)), \(jsQuote(value)))"
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func replayPending() {
        for (k, v) in Array(pendingCache) { push(cacheKey: k, value: v, force: true) } /* dl:/search: SI se replayan (§77): si no, el terminal se pierde bloqueado y el JS cancela su propia descarga */
    }

    private func reply(id: Int, value: String?, gen: Int) {
        guard gen == bridgePageGen else { return } /* reply de una página anterior: descartar, no resolver promesas nuevas */
        let v = value ?? ""
        let js = "window.__bridgeReply && window.__bridgeReply(\(id), \(jsQuote(v)), \(gen))"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func enqueueMediaCmd(_ cmd: String, at: Date = Date(), pressId: String = "") {
        // Sin duplicados por press-id: el watchdog y el evaluate tardío no
        // deben encolar dos veces el mismo toque (el JS también deduplica,
        // pero la cola no debe llevar copias).
        if !pressId.isEmpty, pendingMediaCmds.contains(where: { $0.2 == pressId }) { return }
        if cmd.hasPrefix("seek:") { pendingMediaCmds.removeAll { $0.0.hasPrefix("seek:") } }
        pendingMediaCmds.append((cmd, at, pressId))
        if pendingMediaCmds.count > 8 { pendingMediaCmds.removeFirst(pendingMediaCmds.count - 8) }
    }

    private func cmdTTL(_ cmd: String) -> TimeInterval {
        // Intenciones de estado/tiempo: caducidad corta (evita ejecutarlas
        // contra otra pista al desbloquear mucho despues). next/prev: mas
        // amplios (son el gesto principal en Lock).
        if cmd == "next" || cmd == "prev" || cmd == "togglePlayPause" { return 300 }
        return 60
    }

    private var lastDebugRingCount = -1
    /// El anillo completo (300 líneas) solo se empuja en primer plano y solo si
    /// creció desde el último envío (o forzado al volver a primer plano): antes
    /// despertaba al WebContent cada 2 s aunque estuviera bloqueado.
    private func flushDebugRing(force: Bool) {
        guard UIApplication.shared.applicationState == .active else { return }
        ringLock.lock()
        let snapSeq = ringSeq
        let needs = force || snapSeq != lastDebugRingCount
        let joined = needs ? debugRing.joined(separator: "\n") : ""
        if needs { lastDebugRingCount = snapSeq }
        ringLock.unlock()
        guard needs else { return }
        push(cacheKey: "debugRing", value: joined, force: true)
    }

    /// Entrega fin/error pendientes con handler obligatorio (throw si falta):
    /// solo se limpian las flags (y solo se descartan comandos de avance) con exito confirmado.
    @discardableResult
    private func schedulePendingRedeliver() {
        guard pendingDeliverRetries < 3 else { return }
        pendingDeliverRetries += 1
        let delays = [2.0, 6.0, 15.0]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[pendingDeliverRetries - 1]) { [weak self] in _ = self?.deliverPendingEndedError() }
    }

    private func deliverPendingEndedError() -> Bool {
        guard pendingLocalEnded || pendingLocalError != nil else { return false }
        let wasEnded = pendingLocalEnded
        let f = pendingEndedFile
        let err = pendingLocalError
        let dropAdvance = { [weak self] in
            self?.pendingMediaCmds.removeAll { $0.0 == "next" || $0.0 == "prev" || $0.0 == "togglePlayPause" }
        }
        if wasEnded {
            webView?.evaluateJavaScript("window.__localNativeEnded ? window.__localNativeEnded(\(jsQuote(f))) : (() => { throw new Error('no-handler') })()") { [weak self] _, e in
                guard let self else { return }
                if e != nil { self.schedulePendingRedeliver(); return }
                guard self.pendingEndedFile == f else { return }
                self.pendingDeliverRetries = 0
                self.pendingLocalEnded = false; self.pendingEndedFile = ""
                dropAdvance()
            }
        }
        if let err {
            webView?.evaluateJavaScript("window.__localNativeError ? window.__localNativeError(\(jsQuote(err.0)), \(jsQuote(err.1))) : (() => { throw new Error('no-handler') })()") { [weak self] _, e2 in
                guard let self else { return }
                if e2 != nil { self.schedulePendingRedeliver(); return }
                guard self.pendingLocalError?.1 == err.1 else { return }
                self.pendingDeliverRetries = 0
                self.pendingLocalError = nil
                dropAdvance()
            }
        }
        return true
    }

    /// Pestaña tocada en el tab bar nativo -> JS.
    @MainActor
    func dockSelectTab(_ tab: DockTab) {
        if webView == nil { pendingDockTab = tab.rawValue; return } /* antes de viewDidLoad: se entrega en didFinish (§77) */
        webView?.evaluateJavaScript(
            "window.__musDockTab && window.__musDockTab(\(jsQuote(tab.rawValue)))",
            completionHandler: nil
        )
    }

    @MainActor
    func dockEvalJS(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Acción del mini-player nativo -> JS: expand | playPause | next | prev.
    @MainActor
    func dockAction(_ action: String) {
        webView?.evaluateJavaScript(
            "window.__musDockAction && window.__musDockAction(\(jsQuote(action)))",
            completionHandler: nil
        )
    }

    @MainActor
    func setTiltEnabled(_ on: Bool) {
        guard tiltMotion.isDeviceMotionAvailable else { return }
        if on {
            guard !tiltOn else { return }
            tiltOn = true
            tiltBasePitch = nil; tiltBaseRoll = nil; lastTiltRX = 99; lastTiltRY = 99
            tiltMotion.deviceMotionUpdateInterval = 0.05
            tiltMotion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
                guard let self, let dm = data, self.tiltOn else { return }
                if UIApplication.shared.applicationState != .active {
                    self.tiltMotion.stopDeviceMotionUpdates()
                    self.tiltOn = false
                    return
                }
                let pitch = dm.attitude.pitch, roll = dm.attitude.roll
                if self.tiltBasePitch == nil { self.tiltBasePitch = pitch; self.tiltBaseRoll = roll }
                let baseP = self.tiltBasePitch ?? pitch, baseR = self.tiltBaseRoll ?? roll
                let toDeg = 180.0 / Double.pi
                let rx = max(-14.0, min(14.0, (pitch - baseP) * toDeg * 0.35))
                let ry = max(-14.0, min(14.0, (roll - baseR) * toDeg * 0.35))
                let now = Date()
                if abs(rx - self.lastTiltRX) < 0.5 && abs(ry - self.lastTiltRY) < 0.5 && now.timeIntervalSince(self.lastTiltPushAt) < 0.25 { return }
                self.lastTiltRX = rx; self.lastTiltRY = ry; self.lastTiltPushAt = now
                self.push(cacheKey: "tilt", value: "\(ry),\(rx)")
            }
        } else if tiltOn {
            tiltOn = false
            tiltMotion.stopDeviceMotionUpdates()
        }
    }

    @MainActor
    private func updateDockFromJS(_ json: String) {
        guard let data = json.data(using: .utf8),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }

        let visible = (d["visible"] as? Bool) ?? false
        if let rawTab = d["tab"] as? String, let tab = DockTab(rawValue: rawTab) {
            if dockState.activeTab != tab { dockState.activeTab = tab }
        }
        let title = d["title"] as? String ?? ""
        let artist = d["artist"] as? String ?? ""
        let playing = (d["playing"] as? Bool) ?? false
        let showMini = ((d["mini"] as? Bool) ?? false) && !title.isEmpty
        let progress = min(max((d["progress"] as? Double) ?? 0, 0), 1)
        let edge = d["edge"] as? String ?? ""
        let cover = d["cover"] as? String ?? ""

        if dockState.isVisible != visible { dockState.isVisible = visible }
        if dockState.showMiniPlayer != showMini { dockState.showMiniPlayer = showMini }
        if dockState.trackTitle != title { dockState.trackTitle = title }
        if dockState.trackArtist != artist { dockState.trackArtist = artist }
        if dockState.isPlaying != playing { dockState.isPlaying = playing }
        if dockState.progress != progress { dockState.progress = progress }
        if dockState.edgeHex != edge { dockState.edgeHex = edge }

        let inset = dockState.reservedBottomInsetPx
        if inset != lastDockInsetPx {
            lastDockInsetPx = inset
            webView?.evaluateJavaScript(
                "document.documentElement.style.setProperty('--mus-dock-h', '\(inset)px')",
                completionHandler: nil
            )
        }

        if showMini {
            loadDockArtwork(cover)
        } else if title.isEmpty {
            dockArtKey = ""
            dockState.artwork = nil
        }
    }

    @MainActor
    private func loadDockArtwork(_ raw: String) {
        if raw.isEmpty {
            dockArtKey = ""
            dockState.artwork = nil
            return
        }
        if raw == dockArtKey {
            if dockState.artwork != nil { return }
            if let fa = dockArtFailedAt, Date().timeIntervalSince(fa) < 30 { return }
            /* fallo anterior hace >30s: reintentar una vez (§79) */
        }
        dockArtKey = raw
        dockArtTask?.cancel()
        dockArtTask = nil

        if let cached = dockArtCache.object(forKey: raw as NSString) {
            dockState.artwork = cached
            return
        }

        // Ruta local (/local/... o musapp://...): lectura directa en disco sin pasar por HTTP
        if raw.contains("/local/") || raw.hasPrefix("musapp://") {
            let tail = raw.hasPrefix("musapp://") ? (raw.components(separatedBy: "/").last ?? raw) : (raw.components(separatedBy: "/local/").last ?? raw)
            let clean = tail.components(separatedBy: "?").first?.components(separatedBy: "#").first?.removingPercentEncoding ?? tail
            if let safe = MusSchemeHandler.safeName(clean) {
                let fileURL = MusSchemeHandler.musDir.appendingPathComponent(safe)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let data = try? Data(contentsOf: fileURL),
                          let img = UIImage(data: data) else {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.dockArtKey == raw else { return }
                            self.dockArtFailedAt = Date(); self.dockState.artwork = nil
                        }
                        return
                    }
                    DispatchQueue.main.async {
                        guard let self, self.dockArtKey == raw else { return }
                        self.dockArtCache.setObject(img, forKey: raw as NSString)
                        self.dockState.artwork = img
                    }
                }
                return
            }
        }

        guard let url = URL(string: raw),
              let scheme = url.scheme, scheme == "https" || scheme == "http" else {
            dockArtFailedAt = Date(); dockState.artwork = nil
            return
        }
        let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let img = UIImage(data: data) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.dockArtKey == raw else { return }
                    self.dockArtFailedAt = Date(); self.dockState.artwork = nil
                }
                return
            }
            DispatchQueue.main.async {
                guard let self, self.dockArtKey == raw else { return }
                self.dockArtCache.setObject(img, forKey: raw as NSString)
                self.dockState.artwork = img
            }
        }
        dockArtTask = task
        task.resume()
    }

    private func flushPendingMediaCmds() {
        let now = Date()
        let fresh = pendingMediaCmds.filter { now.timeIntervalSince($0.1) < cmdTTL($0.0) }
        pendingMediaCmds = []
        var last: String? = nil
        for (cmd, at, pid) in fresh {
            if (cmd == "play" || cmd == "pause"), cmd == last { continue }
            last = cmd
            execMediaCommand(cmd, pressId: pid, originalAt: at)
        }
    }

    private func execMediaCommand(_ cmd: String, pressId: String = "", originalAt: Date? = nil) {
        // Online el comando se ejecuta en JS. Se intenta TAMBIEN en segundo
        // plano (Lock Screen): si el WebContent esta vivo, se ejecuta al
        // momento; si esta suspendido, evaluate responde error y el comando
        // se encola (FIFO, coalesciendo seeks) para el regreso a primer plano.
        // (Antes se encolaba sin intentar en bg: los controles del Lock no
        // servian nunca, solo se aplicaban al desbloquear la app.)
        // Press-id extremo a extremo: watchdog + evaluate tardio no duplican.
        let pid = pressId.isEmpty ? String(UUID().uuidString.prefix(8)) : pressId
        let pressedAt = originalAt ?? Date()
        let js = "window.__mediaCommand ? window.__mediaCommand(\(jsQuote(cmd)), '\(pid)') : (() => { throw new Error('no-handler') })()"
        DispatchQueue.main.async { [weak self] in
            if originalAt == nil { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            var answered = false
            self?.webView?.evaluateJavaScript(js) { [weak self] _, error in
                answered = true
                guard let self else { return }
                if error != nil {
                    self.enqueueMediaCmd(cmd, at: pressedAt, pressId: pid)
                    if UIApplication.shared.applicationState == .active {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.flushPendingMediaCmds() }
                    }
                    return
                }
                if !self.player.isNativeActive { self.scheduleWebMediaReassert() }
            }
            // Watchdog 2 s: con el WebContent suspendido el callback puede no
            // volver nunca (ni exito ni error) y el toque se perderia: encolar
            // una sola vez en ese caso (B9). El press-id deduplica si el
            // evaluate original despierta despues.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, !answered else { return }
                self.enqueueMediaCmd(cmd, at: pressedAt, pressId: pid)
                if UIApplication.shared.applicationState == .active {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.flushPendingMediaCmds() }
                }
            }
        }
    }

    private func pushLowPower() {
        let pi = ProcessInfo.processInfo
        let low = pi.isLowPowerModeEnabled || pi.thermalState == .serious || pi.thermalState == .critical
        push(cacheKey: "lowPower", value: low ? "1" : "0")
    }

    private let fsQueue = DispatchQueue(label: "mus.fs.cache", qos: .utility)

    private func refreshDownloadsCache(sync: Bool = false) {
        let run = { [weak self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            // Solo canciones descargadas: fuera clips de arte (art-*.mp4), portadas cacheadas (art-*.jpg) y keepalive.
            let audio = names.filter {
                !$0.hasPrefix("art-") && $0 != "keepalive.wav" && !$0.contains(".part") &&
                ($0.hasSuffix(".m4a") || $0.hasSuffix(".webm") || $0.hasSuffix(".mp3") || $0.hasSuffix(".ogg"))
            }
            let objs: [[String: Any]] = audio.sorted().map { name in
                let size = (try? FileManager.default.attributesOfItem(atPath: MusSchemeHandler.musDir.appendingPathComponent(name).path)[.size] as? Int) ?? 0
                return ["name": name, "size": size]
            }
            let json = (try? JSONSerialization.data(withJSONObject: objs)) ?? Data("[]".utf8)
            self?.push(cacheKey: "downloads", value: String(data: json, encoding: .utf8) ?? "[]")
        }
        if sync { run() } else { fsQueue.async(execute: run) }
    }

    // MARK: Login Spotify (ASWebAuthenticationSession, callback mus://)

    private func openAuth(urlString: String) {
        guard authSession == nil, let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else { return }
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "mus") { [weak self] callback, error in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.authSession = nil
                if let callback { self.handleOAuth(callback) }
                else if error != nil { self.webView?.evaluateJavaScript("window.__spotifyAuthError && window.__spotifyAuthError()", completionHandler: nil) }
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        if !session.start() { authSession = nil; webView?.evaluateJavaScript("window.__spotifyAuthError && window.__spotifyAuthError()", completionHandler: nil) }
    }

    // Callback OAuth que llego antes de existir el VC (cold start por deep-link).
    private func flushStoredOAuthCode() {
        let d = UserDefaults.standard
        guard let code = d.string(forKey: "mus_oauth_code"), !code.isEmpty else { return }
        let state = d.string(forKey: "mus_oauth_state") ?? ""
        d.removeObject(forKey: "mus_oauth_code")
        d.removeObject(forKey: "mus_oauth_state")
        var comps = URLComponents(string: "mus://callback")
        comps?.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state)]
        if let u = comps?.url { handleOAuth(u) }
    }

    /// Entrega un estado de Connect; si es terminal, solo se olvida tras éxito confirmado del evaluate.
    private func deliverConnectState(_ json: String, isTerminal: Bool) {
        let js = "window.__connectNativeState ? window.__connectNativeState(\(jsQuote(json))) : (() => { throw new Error('no-handler') })()"
        webView?.evaluateJavaScript(js) { [weak self] _, error in
            guard let self, error == nil else { return }
            if isTerminal, self.pendingConnectTerminal == json { self.pendingConnectTerminal = nil }
        }
    }

    /// Entrega el código OAuth SOLO tras éxito confirmado del evaluate (handler presente), y solo en la página principal.
    private func dispatchPendingOAuth() {
        guard let code = pendingCache["oauthCode"], !code.isEmpty,
              let wv = webView, let u = wv.url, (u.path == "/" || u.path.contains("index.html")) else { return }
        let state = pendingCache["oauthState"] ?? ""
        let js = "window.__spotifyCode ? window.__spotifyCode(\(jsQuote(code)),\(jsQuote(state))) : (() => { throw new Error('no-handler') })()"
        wv.evaluateJavaScript(js) { [weak self] _, error in
            guard let self, error == nil, self.pendingCache["oauthCode"] == code else { return }
            self.pendingCache.removeValue(forKey: "oauthCode")
            self.pendingCache.removeValue(forKey: "oauthState")
            self.webView?.evaluateJavaScript("window.__bridgePush && (window.__bridgePush('oauthCode', ''), window.__bridgePush('oauthState', ''))", completionHandler: nil)
        }
    }

    func handleOAuth(_ url: URL) {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let code = comps?.queryItems?.first { $0.name == "code" }?.value ?? ""
        let state = comps?.queryItems?.first { $0.name == "state" }?.value ?? ""
        if code.isEmpty {
            if comps?.queryItems?.first(where: { $0.name == "error" }) != nil {
                DispatchQueue.main.async { [weak self] in self?.webView?.evaluateJavaScript("window.__spotifyAuthError && window.__spotifyAuthError()", completionHandler: nil) }
            }
            return
        }
        push(cacheKey: "oauthCode", value: code)
        push(cacheKey: "oauthState", value: state)
        DispatchQueue.main.async { [weak self] in self?.dispatchPendingOAuth() } /* único camino: éxito confirmado + limpieza (§68) */
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let secOrigin = message.frameInfo.securityOrigin
        let fromMusapp = secOrigin.protocol == "musapp" && secOrigin.host == "app"
        let fromLocal = secOrigin.protocol == "http" && secOrigin.host == "127.0.0.1"
        guard message.frameInfo.isMainFrame, fromMusapp || fromLocal else { return }
        guard let body = message.body as? [String: Any],
              let m = body["m"] as? String else { return }
        let id = body["id"] as? Int ?? 0
        let callGen = bridgePageGen /* capturada al despachar: un reply viejo se descarta abajo (§67) */
        let a = body["a"] as? [Any] ?? []
        func s(_ i: Int) -> String { a.indices.contains(i) ? (a[i] as? String ?? "") : "" }
        func n(_ i: Int) -> Double { a.indices.contains(i) ? (a[i] as? NSNumber)?.doubleValue ?? 0 : 0 }

        switch m {
        case "openAuth": openAuth(urlString: s(0))
        case "migrateStorage":
            if !UserDefaults.standard.bool(forKey: "musOriginMigrated") {
                UserDefaults.standard.set(s(0), forKey: "musMigratedStorage")
                UserDefaults.standard.set(true, forKey: "musOriginMigrated")
                loadApp(code: nil)
            }
        case "setArtMode": player.setArtMode(s(0))
        case "consumeCode": pendingCache.removeValue(forKey: "oauthCode"); pendingCache.removeValue(forKey: "oauthState")
        case "clearCookies":
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                for c in cookies where c.domain.contains("spotify") {
                    WKWebsiteDataStore.default().httpCookieStore.delete(c) {}
                }
            }
        case "clearHistory": break // WKWebView no expone clearHistory público; el ?code= ya se limpió en JS
        case "setKeepAwake": UIApplication.shared.isIdleTimerDisabled = n(0) > 0
        case "setFullscreen", "setPanelOpen", "showKeyboard": break // iOS gestiona teclado/sistema
        case "hideKeyboard":
            webView?.evaluateJavaScript("if (document.activeElement && document.activeElement.blur) document.activeElement.blur()", completionHandler: nil)
        case "openExternal":
            if let u = URL(string: s(0)), let sch = u.scheme, (sch == "http" || sch == "https") { UIApplication.shared.open(u) }
        case "listDownloads": refreshDownloadsCache()
        case "saveFile":
            let fname = s(0), b64 = s(1)
            fsQueue.async { [weak self] in
                guard let self else { return }
                let okSave = self.downloader.saveFile(name: fname, base64: b64)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if !okSave {
                        self.ringAppend("[\(Date())] save-err \(fname)")
                        self.flushDebugRing(force: false)
                    }
                    self.reply(id: id, value: okSave ? "1" : "", gen: callGen)
                }
            }
        case "ytSearchAsync": downloader.search(query: s(0), id: Int(n(1)))
        case "ytDownload": downloader.download(videoId: s(0), baseName: s(1), id: Int(n(2)), expectedMs: n(3))
        case "ytCancel": downloader.cancelDownload(id: Int(n(0)))
        case "playOnlineStreamNative":
            audioTechGen += 1
            webReassertWork?.cancel(); webReassertWork = nil
            pendingLocalEnded = false; pendingEndedFile = ""; pendingLocalError = nil
            pendingDeliverRetries = 0
            pendingMediaCmds.removeAll()
            pendingCache.removeValue(forKey: "connectState")
            webView?.evaluateJavaScript("window.__exitConnectFromNative && window.__exitConnectFromNative()", completionHandler: nil)
            player.playOnlineStream(query: s(0), title: s(1), artist: s(2), cover: s(3),
                                     durationMs: n(4), startMs: n(5), token: s(6),
                                     coverBase: s(7).isEmpty ? nil : s(7), trackId: s(8))
            // Sin ficha inventada: la real llega por onStreamAudioTech al adjuntar el item.
        case "setTilt":
            setTiltEnabled(n(0) > 0)
        case "setNativeVolume":
            player.setUserVolume(Float(n(0)))
        case "prefetchOnlineStream":
            player.prefetchOnlineStream(query: s(0), coverUrl: s(1), expectedMs: n(2), trackId: s(3))
        case "deleteDownload":
            if let safe = MusSchemeHandler.safeName(s(0)) {
                let fm = FileManager.default
                let targets = safe.hasSuffix(".dlmeta.json") ? [safe] : [safe, safe + ".dlmeta.json"]
                for n in targets {
                    try? fm.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(n))
                }
            }
            refreshDownloadsCache()
        case "playLocalFileNative":
            if let safe = MusSchemeHandler.safeName(s(0)) {
                webReassertWork?.cancel(); webReassertWork = nil
                pendingLocalEnded = false; pendingEndedFile = ""; pendingLocalError = nil
            pendingDeliverRetries = 0
                pendingMediaCmds.removeAll()
                pendingCache.removeValue(forKey: "connectState")
                webView?.evaluateJavaScript("window.__exitConnectFromNative && window.__exitConnectFromNative()", completionHandler: nil)
                player.play(fileName: safe, startMs: n(1), durationMs: n(2))
                audioTechGen += 1
                let myTechGen = audioTechGen
                let fileURL = MusSchemeHandler.musDir.appendingPathComponent(safe)
                Task.detached(priority: .utility) { [weak self] in
                    let tech = await AudioTechInspector.inspectLocalFile(at: fileURL, source: "Descarga local")
                    await MainActor.run { [weak self] in
                        guard let self, self.audioTechGen == myTechGen else { return } /* skip/cambio mientras inspeccionaba: descartar */
                        self.push(cacheKey: "audioTech", value: tech)
                    }
                }
            }
        case "setNextLocal":
            player.setNextLocal(file: s(0), repeatTrack: s(1) == "1")
        case "regenArtwork":
            player.regenArtworkCache()
        case "pauseLocalNative": player.pause()
        case "resumeLocalNative": player.resume()
        case "seekLocalNative": player.seek(milliseconds: n(0))
        case "stopLocalNative": player.stop()
        case "setMediaInfo":
            player.setMediaInfo(title: s(0), artist: s(1), cover: s(2),
                                durationMs: n(3), posMs: n(5), playing: n(4) > 0, coverBase: s(7).isEmpty ? nil : s(7))
        case "clearMedia":
            audioTechGen += 1
            player.clearMedia()
            push(cacheKey: "audioTech", value: "{}")
        case "setSpotifyAuth":
            player.setSpotifyAuth(token: s(0), expiresAtMs: n(1))
        case "enterConnectMode":
            audioTechGen += 1
            webReassertWork?.cancel(); webReassertWork = nil
            pendingMediaCmds.removeAll()
            pendingCache.removeValue(forKey: "connectState")
            player.enterConnectMode(
                deviceId: s(0), deviceName: s(1),
                title: s(2), artist: s(3), cover: s(4),
                durationMs: n(5), posMs: n(6), playing: n(7) > 0,
                trackId: s(8), coverBase: s(9).isEmpty ? nil : s(9),
                localSdkDeviceId: s(10)
            )
            let devLabel = s(1).isEmpty ? "Spotify Connect" : "Spotify Connect (\(s(1)))"
            let tech = AudioTechInspector.encode(source: devLabel, codec: "Spotify Stream", container: "Connect", isLossless: false)
            push(cacheKey: "audioTech", value: tech)
        case "exitConnectMode":
            pendingCache.removeValue(forKey: "connectState")
            player.exitConnectMode(clearCard: n(0) > 0)
        case "connectCommand":
            player.handleRemoteCommand(s(0))
        case "connectPoke":
            player.connectPoke()
        case "prefetchCover": player.prefetchCover(urlString: s(0))
        case "prepareArtwork": player.prepareArtwork(cover: s(0))
        case "haptic": UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "syncDock":
            updateDockFromJS(s(0))
        case "fetchLyrics":
            lyricsService.fetch(
                id: id,
                title: s(0),
                artist: s(1),
                album: s(2),
                durationMs: n(3),
                forceRefresh: n(4) > 0
            ) { [weak self] reqId, json in
                self?.reply(id: reqId, value: json, gen: callGen)
            }
        case "setMusicSources":
            let saved = MusicSources.shared.updateFromJSON(s(0))
            push(cacheKey: "musicSources", value: saved)
            reply(id: id, value: saved, gen: callGen)
        case "startOfflineDJ":
            webReassertWork?.cancel(); webReassertWork = nil
            pendingLocalEnded = false; pendingEndedFile = ""; pendingLocalError = nil
            pendingDeliverRetries = 0
            pendingMediaCmds.removeAll()
            pendingCache.removeValue(forKey: "connectState")
            webView?.evaluateJavaScript("window.__exitConnectFromNative && window.__exitConnectFromNative()", completionHandler: nil)
            let mode = OfflineDJMode(rawValue: s(0)) ?? .flow
            let fade = n(1)
            let normArg = n(2), skipArg = n(3)
            player.startOfflineDJ(mode: mode, crossfadeSec: fade, normalize: normArg >= 0 ? normArg > 0 : true, skipIntro: skipArg >= 0 ? skipArg > 0 : true) { [weak self] json in
                self?.reply(id: id, value: json, gen: callGen)
            }
        case "updateOfflineDJ":
            let mode = s(0).isEmpty ? nil : OfflineDJMode(rawValue: s(0))
            let fadeArg = n(1)
            let fade: Double? = fadeArg >= 0 ? fadeArg : nil
            let normArgU = n(2), skipArgU = n(3)
            player.updateOfflineDJ(mode: mode, crossfadeSec: fade, normalize: normArgU >= 0 ? normArgU > 0 : nil, skipIntro: skipArgU >= 0 ? skipArgU > 0 : nil) { [weak self] json in
                self?.reply(id: id, value: json, gen: callGen)
            }
        case "stopOfflineDJ":
            player.stopOfflineDJMode(keepPlayback: true)
        case "djNext":
            player.djNext()
        case "djPrev":
            player.djPrev()
        case "djSkipMix":
            player.djSkipMix()
        default: break
        }
        _ = id // las respuestas largas vuelven por __bridgePush; reply() se usa si hace falta
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Los push hechos antes de que cargara la página se pierden en el shim:
        // se repiten aquí (deviceModel, downloads, oauthCode, localState…).
        refreshDownloadsCache()
        replayPending() // ya incluye deviceModel/lowPower/downloads cacheados
        if let pTab = pendingDockTab { pendingDockTab = nil; webView.evaluateJavaScript("window.__musDockTab && window.__musDockTab(\(jsQuote(pTab)))", completionHandler: nil) }
        recoverWorkItem?.cancel(); recoverWorkItem = nil; recoverScheduled = false
        if Date().timeIntervalSince(lastRecoverAt) > 20 { recoverAttempts = 0 }
        lastDidFinishAt = Date()
        if migrationPending {
            migrationPending = false
            UserDefaults.standard.removeObject(forKey: "musMigratedStorage")
            migrationScript = nil // no removible de WKUserContentController: queda inerte por el marcador sp_migrated_v1
        }
        dispatchPendingOAuth()
        if let term = pendingConnectTerminal { deliverConnectState(term, isTerminal: true) }
        if !deliverPendingEndedError() { flushPendingMediaCmds() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled || (nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102) { return }
        recoverWebContent()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled || (nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102) { return }
        if webView.url == nil { recoverWebContent() }
    }
    func webView(_ webView: WKWebView, webContentProcessDidTerminate _: WKWebView) { recoverWebContent() }

    private func recoverWebContent() {
        let now = Date()
        let delays: [TimeInterval] = [5, 15, 60, 300]
        let delay = delays[min(recoverAttempts, delays.count - 1)]
        if now.timeIntervalSince(lastRecoverAt) < delay {
            if !recoverScheduled {
                recoverScheduled = true
                let remain = delay - now.timeIntervalSince(lastRecoverAt)
                let workR = DispatchWorkItem { [weak self] in
                    self?.recoverScheduled = false
                    self?.recoverWorkItem = nil
                    self?.recoverWebContent()
                }
                recoverWorkItem = workR
                DispatchQueue.main.asyncAfter(deadline: .now() + remain, execute: workR)
            }
            return
        }
        lastRecoverAt = now
        recoverAttempts += 1
        UIApplication.shared.isIdleTimerDisabled = false
        LocalServer.shared.ensureRunning()
        loadApp(code: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
        if url.scheme == "mus" { handleOAuth(url); decisionHandler(.cancel); return }
        let isLocalServer = url.scheme == "http" && url.host == "127.0.0.1" && url.port == Int(LocalServer.shared.boundPort)
        if navigationAction.targetFrame?.isMainFrame ?? true, url.scheme != "musapp", !isLocalServer {
            if url.scheme == "http" || url.scheme == "https" { UIApplication.shared.open(url) }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

private func jsQuote(_ s: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: [s])
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
    return String(json.dropFirst().dropLast())
}

extension WKWebViewController: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let win = view.window { return win }
        if let ws = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) {
            return UIWindow(windowScene: ws)
        }
        return ASPresentationAnchor()
    }
}
