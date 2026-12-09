import SwiftUI

// mus — shell iOS (esqueleto para abrir en Xcode).
// La UI y la lógica viven en web/index.html (el mismo archivo que la APK Android);
// este shell solo aporta: WKWebView, puente JS↔Swift, AVPlayer local y Now Playing.

@main
struct MusApp: App {
    init() {
        // Una sola vez: borrar los clips del diseño anterior (recorte duro + negro)
        // para que se regeneren con el fondo mezclado al volver a sonar cada portada.
        if !UserDefaults.standard.bool(forKey: "artClipsV10") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: MusSchemeHandler.musDir.path)) ?? []
            for name in names where name.hasPrefix("art-") && (name.hasSuffix("_1x1.mp4") || name.hasSuffix("_3x4.mp4")) {
                try? FileManager.default.removeItem(at: MusSchemeHandler.musDir.appendingPathComponent(name))
            }
            UserDefaults.standard.set(true, forKey: "artClipsV10")
        }
    }
    var body: some Scene {
        WindowGroup {
            WebShellView()
                .ignoresSafeArea()
                .onOpenURL { url in
                    WKWebViewController.shared?.handleOAuth(url)
                }
        }
    }
}
