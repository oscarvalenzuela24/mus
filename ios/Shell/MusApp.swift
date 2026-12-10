import SwiftUI

// mus — shell iOS (esqueleto para abrir en Xcode).
// La UI y la lógica viven en web/index.html (el mismo archivo que la APK Android);
// este shell solo aporta: WKWebView, puente JS↔Swift, AVPlayer local y Now Playing.

@main
struct MusApp: App {
    init() {
        // Una sola vez: borrar los clips del diseño anterior (recorte duro + negro)
        // para que se regeneren con el fondo mezclado al volver a sonar cada portada.
        if !UserDefaults.standard.bool(forKey: "artClipsV12") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasPrefix("art-") && (name.hasSuffix("_1x1.mp4") || name.hasSuffix("_3x4.mp4")) {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV12")
        }
        // Una sola vez: borrar los clips del algoritmo anterior (filas estiradas)
        // para que se regeneren con el fade detallado por columna.
        if !UserDefaults.standard.bool(forKey: "artClipsV13") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasPrefix("art-") && (name.hasSuffix("_1x1.mp4") || name.hasSuffix("_3x4.mp4")) {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV13")
        }
        // Una sola vez: borrar los clips v2 (bug de ventana en el fade: franja blanca).
        if !UserDefaults.standard.bool(forKey: "artClipsV14") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasPrefix("art-") && (name.hasSuffix("_1x1v2.mp4") || name.hasSuffix("_3x4v2.mp4")) {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV14")
        }
        // v4: el tall pasa a _3x4v4a/_3x4v4b segun el modo de portada elegido (A entera / B completa)
        // y el JPEG vertical a _tallA/_tallB; barrer el v3 tall y el tall suelto anterior.
        if !UserDefaults.standard.bool(forKey: "artClipsV16") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasSuffix("_3x4v3.mp4") || name.hasSuffix("_tall.jpg") {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV16")
        }
        // v5: recorte inteligente del modo B y tall generados en prefetch/descarga; barrer v4 y tallA/B.
        if !UserDefaults.standard.bool(forKey: "artClipsV17") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasSuffix("_3x4v4a.mp4") || name.hasSuffix("_3x4v4b.mp4") || name.hasSuffix("_tallA.jpg") || name.hasSuffix("_tallB.jpg") {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV17")
        }
        // v6: smart-crop con Vision y B estatico; barrer v5 y _tallA5/_tallB5.
        if !UserDefaults.standard.bool(forKey: "artClipsV18") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasSuffix("_3x4v5a.mp4") || name.hasSuffix("_3x4v5b.mp4") || name.hasSuffix("_tallA5.jpg") || name.hasSuffix("_tallB5.jpg") {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV18")
        }
        // v7/v8: deteccion saneada + decision auto A/B (ambiente); barrer v6/v7.
        if !UserDefaults.standard.bool(forKey: "artClipsV20") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasSuffix("_tallB6.jpg") || name.hasSuffix("_tallA6.jpg") || name.hasSuffix("_tallB7.jpg") || name.hasSuffix("_tallA7.jpg") || name.hasSuffix("_3x4v6a.mp4") || name.hasSuffix("_3x4v6b.mp4") || name.hasSuffix("_3x4v7a.mp4") || name.hasSuffix("_3x4v7b.mp4") || name.hasSuffix(".nv") {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV20")
        }
        // v21: barrido consolidado — cualquier art-* que no sea de la generación
        // vigente (_1x1v3, _3x4v12a/b, _tall12a/b, base art-<hash>.jpg) se borra,
        // incluidos los olvidados v8 (_tall8*, _3x4v8*) y v11 (_tall11*, _3x4v11*).
        if !UserDefaults.standard.bool(forKey: "artClipsV21") {
            let dir = MusSchemeHandler.musDir
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                let keepSuffixes = ["_1x1v3.mp4", "_3x4v12a.mp4", "_3x4v12b.mp4", "_tall12a.jpg", "_tall12b.jpg"]
                for n in names where n.hasPrefix("art-") {
                    let isBaseCover = n.hasSuffix(".jpg") && !n.contains("_")
                    let isCurrent = isBaseCover || keepSuffixes.contains(where: { n.hasSuffix($0) })
                    if !isCurrent {
                        try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
                    }
                }
            }
            UserDefaults.standard.set(true, forKey: "artClipsV21")
        }
        // Barrer descargas interrumpidas (.part) de sesiones anteriores.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path) {
            for name in names where name.contains(".part-") {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
        }
    }
    var body: some Scene {
        WindowGroup {
            WebShellView()
                .ignoresSafeArea()
                .onOpenURL { url in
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
