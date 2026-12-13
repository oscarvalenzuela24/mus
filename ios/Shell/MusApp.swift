import SwiftUI

// mus — shell iOS (esqueleto para abrir en Xcode).
// La UI y la lógica viven en web/index.html (el mismo archivo que la APK Android);
// este shell solo aporta: WKWebView, puente JS↔Swift, AVPlayer local y Now Playing.

@main
struct MusApp: App {
    init() {
        // Una sola vez: borrar los clips del diseño anterior (recorte duro + negro)
        // para que se regeneren con el fondo mezclado al volver a sonar cada portada.
        // Barrido consolidado v22 en segundo plano: cualquier art-* que no sea de
        // la generación vigente se borra (incluye olvidados v8/v11). Los bloques
        // históricos V12–V21 ya corrieron en su día; este los sustituye para
        // instalaciones nuevas sin repetir 8 listados en el arranque.
        DispatchQueue.global(qos: .utility).async {
            if !UserDefaults.standard.bool(forKey: "artClipsV22") {
                let dir = MusSchemeHandler.musDir
                if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                    let namesSet = Set(names)
                    let keepSuffixes = ["_1x1v3.mp4", "_3x4v15a.mp4", "_3x4v15b.mp4", "_tall15a.jpg", "_tall15b.jpg"]
                    for n in names where n.hasPrefix("art-") {
                        if n.contains(".tmp-") { continue }
                        if n.hasSuffix(".nv") {
                            let stemNv = String(n.dropLast(3))
                            if namesSet.contains(stemNv + ".mp4") || namesSet.contains(stemNv + ".jpg") { continue } // provisional conservado con su par
                        }
                        let isBaseCover = n.hasSuffix(".jpg") && !n.contains("_")
                        let isCurrent = isBaseCover || keepSuffixes.contains(where: { n.hasSuffix($0) })
                        if !isCurrent {
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
                        }
                    }
                }
                UserDefaults.standard.set(true, forKey: "artClipsV22")
            }
            // Temporales de chunks de descargas interrumpidas por crash.
            let tmpDir = FileManager.default.temporaryDirectory
            if let tmpNames = try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path) {
                for n in tmpNames where n.hasPrefix("mus-chunk-") && n.hasSuffix(".tmp") {
                    try? FileManager.default.removeItem(at: tmpDir.appendingPathComponent(n))
                }
            }
        }
        // Barrer descargas interrumpidas (.part) de sesiones anteriores. Síncrono
        // a propósito: en async podría borrar el .part de una descarga temprana.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path) {
            for name in names where name.contains(".part-") || (name.hasPrefix("art-") && name.contains(".tmp-")) {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
        }
    }
    var body: some Scene {
        WindowGroup {
            WebShellView()
                .ignoresSafeArea()
                .onOpenURL { url in
                    guard url.scheme == "mus" else { return }
                    if let shared = WKWebViewController.shared {
                        shared.handleOAuth(url)
                    } else {
                        // Cold start por deep-link: guardar para el VC al crearse.
                        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                        if let code = comps?.queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty {
                            UserDefaults.standard.set(code, forKey: "mus_oauth_code")
                            UserDefaults.standard.set(comps?.queryItems?.first(where: { $0.name == "state" })?.value ?? "", forKey: "mus_oauth_state")
                        }
                    }
                }
        }
    }
}
