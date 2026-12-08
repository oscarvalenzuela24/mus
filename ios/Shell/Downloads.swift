import Foundation

// Descargas YouTube (Innertube) en iOS — PENDIENTE DE PORTAR desde Java.
// Android: Innertube.java (clientes VISIONOS/ANDROID_VR/TVHTML5 con
// visitorData de sw.js_data, resolveAudio, descarga por chunks con Range
// y verificación de tamaño). En iOS la lógica es la misma con URLSession;
// las descargas por URL googlevideo desde JS/WKWebView no sirven por CORS,
// por eso esto va en nativo. Hasta portarlo, download() publica un error
// claro en vez de fingir éxito.

final class DownloadManager {
    var onStatus: ((Int, String) -> Void)?
    var onSearchResult: ((Int, String) -> Void)?
    private var seq = 0

    func saveFile(name: String, base64: String) {
        guard let data = Data(base64Encoded: base64) else { return }
        let dest = MusSchemeHandler.musDir.appendingPathComponent(name)
        try? data.write(to: dest)
        // TODO(iOS): si el nombre es la portada de la pista en curso,
        // generar el clip de arte animado (ArtworkVideoMaker, ver README).
    }

    func search(query: String, id: Int) {
        // TODO(iOS): portar Innertube.search (POST youtubei/v1/search,
        // parsear compactVideoRenderer con lengthText como runs).
        // Devolver JSON: [{id,title,author,durationSec}]
        onSearchResult?(id, "[]")
    }

    func download(videoId: String, baseName: String, id: Int) {
        // TODO(iOS): portar Innertube.resolveAudio + download con Range,
        // verificación Content-Range/Content-Length y borrado de parciales.
        onStatus?(id, "error:port Innertube iOS pendiente")
        _ = videoId; _ = baseName
    }
}
