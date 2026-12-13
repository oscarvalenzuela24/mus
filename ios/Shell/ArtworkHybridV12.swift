// ArtworkHybridV12.swift
// Deterministic, content-aware 3:4 artwork analysis for mus iOS.
// REVISIÓN 15 (drop-in): mismo API que v12 (`analyze`, `Decision`), el enum conserva el
// nombre para no tocar ningún call site. Cambios: ver SMART-CROP-V13.md.
// Requires iOS 17+ (Vision, CoreGraphics, CoreVideo).

import Foundation
import CoreGraphics
import CoreVideo
import Vision

/// One analysis for every output of an album cover (JPEG, video, Lock Screen preview).
/// This type deliberately does not use a UI preference to decide whether cropping is safe.
enum ArtworkHybridV12 {
    static let revision = 15

    struct Decision {
        let useCrop: Bool
        let offX: CGFloat
        let offY: CGFloat
        let anchorX: CGFloat
        let anchorY: CGFloat
        let zoom: CGFloat
        let confidence: Float
        let reason: String
        let topSafeFadeFrac: CGFloat
        let hasTopTextOrFace: Bool
        /// true = decisión tomada sin análisis completo (térmica/ahorro): NO persistir como final
        /// (p. ej. no escribir un clip «a» con nombre permanente).
        let provisional: Bool
        /// Tiempos por etapa de esta llamada (solo diagnóstico; no se persiste).
        let stats: String

        init(
            useCrop: Bool,
            offX: CGFloat,
            offY: CGFloat,
            anchorX: CGFloat,
            anchorY: CGFloat,
            zoom: CGFloat,
            confidence: Float,
            reason: String,
            topSafeFadeFrac: CGFloat = 0.32,
            hasTopTextOrFace: Bool = false,
            provisional: Bool = false,
            stats: String = ""
        ) {
            self.useCrop = useCrop
            self.offX = offX
            self.offY = offY
            self.anchorX = anchorX
            self.anchorY = anchorY
            self.zoom = zoom
            self.confidence = confidence
            self.reason = reason
            self.topSafeFadeFrac = topSafeFadeFrac
            self.hasTopTextOrFace = hasTopTextOrFace
            self.provisional = provisional
            self.stats = stats
        }
    }

    private enum RegionKind {
        case face
        case text
        /// Texto pequeño y corto (créditos, «Parental Advisory», firma). Se acepta
        /// conservado entero o quitado limpio; lo único prohibido es partirlo.
        case minorText
        /// Cara claramente secundaria (< 40 % del área de la cara dominante): puede quedar
        /// entera o quitada limpia, nunca partida. Permite centrar el sujeto principal.
        case secondaryFace
        case person
        case salientObject

        var minimumCoverage: CGFloat {
            switch self {
            case .face: return 0.96
            case .text: return 0.94
            case .minorText: return 0.94
            case .secondaryFace: return 0.94
            case .person: return 0.86
            case .salientObject: return 0.80
            }
        }

        var isCritical: Bool {
            switch self {
            case .face, .text: return true
            case .minorText, .secondaryFace, .person, .salientObject: return false
            }
        }

        var allowsCleanRemoval: Bool { self == .minorText || self == .secondaryFace }
    }

    private struct Region {
        /// Vision normalized coordinates, lower-left origin, matching the validated
        /// heat-grid convention used by the previous mus implementation.
        let rect: CGRect
        let kind: RegionKind
        let weight: Float
        let confidence: Float
    }

    private struct Raster {
        let width: Int
        let height: Int
        let rgba: [UInt8]
        let luminance: [Float]
        let saturation: [Float]
    }

    private struct VisionData {
        let saliency: [Float]
        let regions: [Region]
        let confidence: Float
        /// Cara dominante (rect expandido, coordenadas Vision) y área de su caja; 0 = no hay.
        let dominantFaceRect: CGRect?
        let dominantFaceBoxArea: CGFloat
    }

    private struct NormalizedSaliency {
        let values: [Float]
        let strength: Float
    }

    /// Estadística de una fila/columna del raster (color medio y dispersión máxima por canal).
    private struct LineStat {
        let r: Float
        let g: Float
        let b: Float
        let spread: Float
        var luma: Float { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    }

    private final class DecisionBox: NSObject {
        let value: Decision
        init(_ value: Decision) { self.value = value }
    }


    /// Decisiones finales persistidas en Caches (JSON, máx. 600): misma portada + misma
    /// versión de algoritmo = misma decisión entre sesiones, sin repetir Vision.
    /// Las decisiones provisionales y los fallos transitorios nunca se guardan.
    private final class DecisionStore: @unchecked Sendable {
        static let shared = DecisionStore()

        private struct Stored: Codable {
            var useCrop: Bool
            var offX: Double
            var offY: Double
            var anchorX: Double
            var anchorY: Double
            var zoom: Double
            var confidence: Float
            var reason: String
            var topSafeFadeFrac: Double
            var hasTopTextOrFace: Bool

            init(_ d: Decision) {
                useCrop = d.useCrop
                offX = Double(d.offX); offY = Double(d.offY)
                anchorX = Double(d.anchorX); anchorY = Double(d.anchorY)
                zoom = Double(d.zoom)
                confidence = d.confidence
                reason = d.reason
                topSafeFadeFrac = Double(d.topSafeFadeFrac)
                hasTopTextOrFace = d.hasTopTextOrFace
            }

            var decision: Decision {
                Decision(
                    useCrop: useCrop,
                    offX: CGFloat(offX), offY: CGFloat(offY),
                    anchorX: CGFloat(anchorX), anchorY: CGFloat(anchorY),
                    zoom: CGFloat(zoom), confidence: confidence, reason: reason,
                    topSafeFadeFrac: CGFloat(topSafeFadeFrac),
                    hasTopTextOrFace: hasTopTextOrFace
                )
            }
        }

        private struct Payload: Codable {
            var table: [String: Stored]
            var order: [String]
        }

        private let lock = NSLock()
        private let queue = DispatchQueue(label: "mus.artwork.decisions", qos: .utility)
        private var table: [String: Stored] = [:]
        private var order: [String] = []
        private var saveScheduled = false
        private let url: URL?

        private init() {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            url = base?.appendingPathComponent("artwork-decisions-v\(ArtworkHybridV12.revision).json")
            if let url = url,
               let data = try? Data(contentsOf: url),
               let payload = try? JSONDecoder().decode(Payload.self, from: data) {
                table = payload.table
                order = payload.order
            }
        }

        func get(_ key: String) -> Decision? {
            lock.lock(); defer { lock.unlock() }
            return table[key]?.decision
        }

        func set(_ key: String, _ decision: Decision) {
            lock.lock()
            if table[key] == nil { order.append(key) }
            table[key] = Stored(decision)
            while order.count > 600 {
                let oldest = order.removeFirst()
                table[oldest] = nil
            }
            let schedule = !saveScheduled
            saveScheduled = true
            lock.unlock()
            if schedule {
                queue.asyncAfter(deadline: .now() + 2) { [self] in flush() }
            }
        }

        private func flush() {
            lock.lock()
            let payload = Payload(table: table, order: order)
            saveScheduled = false
            lock.unlock()
            guard let url = url, let data = try? JSONEncoder().encode(payload) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    // NSCache es thread-safe; no hace falta lock propio.
    private static let decisionCache: NSCache<NSString, DecisionBox> = {
        let cache = NSCache<NSString, DecisionBox>()
        cache.countLimit = 96
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    /// Una sola portada con Vision/morfología a la vez: menos picos de CPU y de calor.
    private static let heavyLock = NSLock()

    private static let rgbaInfo = CGBitmapInfo.byteOrder32Big.rawValue |
        CGImageAlphaInfo.premultipliedLast.rawValue
    private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    // MARK: - Pre-proceso: barras de letterbox / pillarbox

    /// Quita barras negras (o blancas) de letterbox/pillarbox típicas de miniaturas de
    /// vídeo (p. ej. YouTube hqdefault 4:3 con bandas). Muy conservador: solo recorta si
    /// hay barras simétricas en UN solo eje, perfectamente lisas, de grosor creíble, y el
    /// contenido junto a la barra difiere claramente de ella. Una portada minimalista
    /// (fondo negro con texto) no cumple estas condiciones y se devuelve intacta.
    /// Debe aplicarse en el mismo punto para decisión y composición (ver `normalized`).
    static func trimmedContent(_ original: CGImage) -> CGImage {
        // Alfa: se compone sobre el color medio de los píxeles opacos (nunca sobre negro).
        let image = flattenedOnMeanColor(original)
        let w = image.width, h = image.height
        guard w >= 96, h >= 96 else { return image }
        let rw = min(w, 256), rh = min(h, 256)
        guard let ras = makeRaster(image, width: rw, height: rh) else { return image }

        let maxFrac: Float = 0.26
        let tol: Float = 0.03
        func isBar(_ s: LineStat) -> Bool {
            s.spread <= tol && (s.luma <= 0.06 || s.luma >= 0.94)
        }
        let maxV = Int(Float(rh) * maxFrac)
        let maxH = Int(Float(rw) * maxFrac)

        var top = 0
        while top < maxV, isBar(rowStat(ras, y: top, x0: 0, x1: rw)) { top += 1 }
        var bottom = 0
        while bottom < maxV, isBar(rowStat(ras, y: rh - 1 - bottom, x0: 0, x1: rw)) { bottom += 1 }
        var left = 0
        while left < maxH, isBar(colStat(ras, x: left, y0: 0, y1: rh)) { left += 1 }
        var right = 0
        while right < maxH, isBar(colStat(ras, x: rw - 1 - right, y0: 0, y1: rh)) { right += 1 }

        let minBarV = max(2, Int(Float(rh) * 0.03))
        let minBarH = max(2, Int(Float(rw) * 0.03))
        func symmetric(_ a: Int, _ b: Int) -> Bool {
            Float(max(a, b)) / Float(max(1, min(a, b))) <= 1.8
        }
        // Barras que tocan el tope de búsqueda no son barras: es un fondo liso grande.
        let vertical = top >= minBarV && bottom >= minBarV && top < maxV && bottom < maxV && symmetric(top, bottom)
        let horizontal = left >= minBarH && right >= minBarH && left < maxH && right < maxH && symmetric(left, right)
        // Ninguna, o barras en ambos ejes (marco): no tocar (el marco lo gestiona `isFramed`).
        guard vertical != horizontal else { return image }

        func lum(_ x: Int, _ y: Int) -> Float { ras.luminance[y * rw + x] }

        if vertical {
            let barA = rowStat(ras, y: 0, x0: 0, x1: rw).luma
            let barB = rowStat(ras, y: rh - 1, x0: 0, x1: rw).luma
            guard abs(barA - barB) <= 0.10 else { return image }
            let bar = (barA + barB) * 0.5
            func differs(_ y: Int) -> Float {
                guard y >= 0, y < rh else { return 0 }
                var n = 0
                for x in 0..<rw where abs(lum(x, y) - bar) > 0.06 { n += 1 }
                return Float(n) / Float(rw)
            }
            let fTop = max(differs(top), differs(top + 1), differs(top + 2))
            let fBottom = max(differs(rh - 1 - bottom), differs(rh - 2 - bottom), differs(rh - 3 - bottom))
            guard fTop >= 0.35, fBottom >= 0.35, rh - top - bottom >= Int(Float(rh) * 0.35) else { return image }
            let sy = CGFloat(h) / CGFloat(rh)
            let t = Int((CGFloat(top) * sy).rounded(.up)) + 1
            let b = Int((CGFloat(bottom) * sy).rounded(.up)) + 1
            let newH = h - t - b
            guard newH >= 64 else { return image }
            return image.cropping(to: CGRect(x: 0, y: t, width: w, height: newH)) ?? image
        } else {
            let barA = colStat(ras, x: 0, y0: 0, y1: rh).luma
            let barB = colStat(ras, x: rw - 1, y0: 0, y1: rh).luma
            guard abs(barA - barB) <= 0.10 else { return image }
            let bar = (barA + barB) * 0.5
            func differs(_ x: Int) -> Float {
                guard x >= 0, x < rw else { return 0 }
                var n = 0
                for y in 0..<rh where abs(lum(x, y) - bar) > 0.06 { n += 1 }
                return Float(n) / Float(rh)
            }
            let fLeft = max(differs(left), differs(left + 1), differs(left + 2))
            let fRight = max(differs(rw - 1 - right), differs(rw - 2 - right), differs(rw - 3 - right))
            guard fLeft >= 0.35, fRight >= 0.35, rw - left - right >= Int(Float(rw) * 0.35) else { return image }
            let sx = CGFloat(w) / CGFloat(rw)
            let l = Int((CGFloat(left) * sx).rounded(.up)) + 1
            let r = Int((CGFloat(right) * sx).rounded(.up)) + 1
            let newW = w - l - r
            guard newW >= 64 else { return image }
            return image.cropping(to: CGRect(x: l, y: 0, width: newW, height: h)) ?? image
        }
    }


    /// Portadas con transparencia (PNG) se aplanan sobre el color medio de sus píxeles
    /// opacos: así ni el análisis ni la extensión ven un halo negro.
    private static func flattenedOnMeanColor(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: break
        }
        let w = image.width, h = image.height
        guard w >= 8, h >= 8,
              let probe = makeRaster(image, width: min(w, 64), height: min(h, 64)) else { return image }
        var sr: Float = 0, sg: Float = 0, sb: Float = 0, n: Float = 0
        var minAlpha: UInt8 = 255
        for i in 0..<(probe.width * probe.height) {
            let a = probe.rgba[i * 4 + 3]
            minAlpha = min(minAlpha, a)
            if a >= 230 {
                let af = Float(a) / 255
                sr += min(1, Float(probe.rgba[i * 4]) / 255 / af)
                sg += min(1, Float(probe.rgba[i * 4 + 1]) / 255 / af)
                sb += min(1, Float(probe.rgba[i * 4 + 2]) / 255 / af)
                n += 1
            }
        }
        guard minAlpha < 250 else { return image }
        let mr = n > 0 ? CGFloat(sr / n) : 0.5
        let mg = n > 0 ? CGFloat(sg / n) : 0.5
        let mb = n > 0 ? CGFloat(sb / n) : 0.5
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        ctx.setFillColor(red: mr, green: mg, blue: mb, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    // MARK: - Analysis

    /// Analyze a cover for a target aspect ratio. If Vision is unavailable, this
    /// intentionally rejects cropping and asks the caller to use the ambient canvas.
    static func analyze(
        _ image: CGImage,
        targetAspect: CGFloat,
        allowVision: Bool = true,
        shouldCancel: (() -> Bool)? = nil
    ) -> Decision {
        var lapMark = CFAbsoluteTimeGetCurrent()
        var timing = ""
        func lap(_ name: String) {
            let now = CFAbsoluteTimeGetCurrent()
            timing += "\(name)=\(Int((now - lapMark) * 1000))ms "
            lapMark = now
        }
        let safeAspect = targetAspect.isFinite && targetAspect > 0.1 ? targetAspect : 0.75
        let sourceWidth = CGFloat(max(1, image.width))
        let sourceHeight = CGFloat(max(1, image.height))
        let sourceAspect = sourceWidth / sourceHeight

        let cropWidth = min(sourceWidth, sourceHeight * safeAspect)
        let cropHeight = min(sourceHeight, sourceWidth / safeAspect)
        let centered = Decision(
            useCrop: false,
            offX: max(0, (sourceWidth - cropWidth) * 0.5),
            offY: max(0, (sourceHeight - cropHeight) * 0.5),
            anchorX: 0.5,
            anchorY: 0.5,
            zoom: 1,
            confidence: 0,
            reason: "ambient-fallback"
        )

        // No crop is required when the source already matches the destination.
        if abs(sourceAspect - safeAspect) < 0.004 {
            return Decision(
                useCrop: true, offX: 0, offY: 0,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 1, reason: "aspect-already-matches"
            )
        }

        guard allowVision else {
            return Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "background-vision-skipped", provisional: true
            )
        }

        // Keep the analysis grid geometrically faithful for square, landscape,
        // and portrait source art.
        let mapLongSide = 160
        let mapWidth: Int
        let mapHeight: Int
        if sourceAspect >= 1 {
            mapWidth = mapLongSide
            mapHeight = max(16, Int((CGFloat(mapLongSide) / sourceAspect).rounded()))
        } else {
            mapHeight = mapLongSide
            mapWidth = max(16, Int((CGFloat(mapLongSide) * sourceAspect).rounded()))
        }
        guard let raster = makeRaster(image, width: mapWidth, height: mapHeight) else {
            return Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "raster-unavailable", provisional: true
            )
        }

        // Convert the destination aspect into a window on the source-proportional grid.
        let winWidth: Int
        let winHeight: Int
        if safeAspect < sourceAspect {
            winWidth = max(8, min(mapWidth, Int((CGFloat(mapHeight) * safeAspect).rounded())))
            winHeight = mapHeight
        } else {
            winWidth = mapWidth
            winHeight = max(8, min(mapHeight, Int((CGFloat(mapWidth) / safeAspect).rounded())))
        }
        let slackX = mapWidth - winWidth
        let slackY = mapHeight - winHeight
        guard slackX >= 0, slackY >= 0 else { return centered }

        let cacheKey = contentKey(raster, targetAspect: safeAspect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        if let cached = decisionCache.object(forKey: cacheKey as NSString) {
            return cached.value
        }
        if let persisted = DecisionStore.shared.get(cacheKey) {
            decisionCache.setObject(DecisionBox(persisted), forKey: cacheKey as NSString, cost: 128)
            return persisted
        }
        func store(_ d: Decision) -> Decision {
            decisionCache.setObject(DecisionBox(d), forKey: cacheKey as NSString, cost: 128)
            if !d.provisional { DecisionStore.shared.set(cacheKey, d) } // provisional NUNCA se persiste como final (§67)
            return d
        }

        // Portada con marco liso en los 4 lados (polaroid, borde blanco/negro de diseño):
        // recortar solo laterales dejaría el marco cortado a la izquierda/derecha y
        // intacto arriba/abajo. Siempre canvas ambiental con la portada íntegra.
        if isFramed(raster) {
            return store(Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 1, reason: "framed-cover"
            ))
        }

        // Fuente de baja resolución: un full-bleed la amplía ~1.33× más que la extensión;
        // se prefiere la portada entera (más nítida) sobre el recorte.
        if min(sourceWidth, sourceHeight) < 420 {
            return store(Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 1, reason: "low-resolution"
            ))
        }

        // Análisis barato a 384 px (sin Vision): estructura fina de alto contraste y contraste
        // local. Sirve para (a) camino rápido, (b) veto de líneas de corte, (c) detectar texto
        // estilizado que Vision no etiqueta.
        let structure = StructureMap.make(image)
        if let s = structure {
            let x0f = Float(slackX) * 0.5 / Float(mapWidth)
            let y0f = Float(slackY) * 0.5 / Float(mapHeight)
            // Franjas que se tirarían + guarda del 3 % hacia dentro: sin trazos finos y con
            // contraste local casi nulo (cielo, degradado, fondo liso) = nada que proteger.
            if s.isQuiet(
                x0: x0f, x1: x0f + Float(winWidth) / Float(mapWidth),
                y0: y0f, y1: y0f + Float(winHeight) / Float(mapHeight),
                guardX: slackX > 0 ? 0.03 : 0, guardY: slackY > 0 ? 0.03 : 0
            ) {
                return store(Decision(
                    useCrop: true,
                    offX: CGFloat(slackX) * 0.5 / CGFloat(mapWidth) * sourceWidth,
                    offY: CGFloat(slackY) * 0.5 / CGFloat(mapHeight) * sourceHeight,
                    anchorX: 0.5, anchorY: 0.5, zoom: 1,
                    confidence: 1, reason: "quiet-strips"
                ))
            }
        }

        lap("struct")

        // Sin decisión previa y con térmica seria/ahorro de energía: ambiental provisional,
        // sin Vision y sin guardarla (la próxima reproducción en frío la decide bien).
        let process = ProcessInfo.processInfo
        if process.thermalState == .serious || process.thermalState == .critical || process.isLowPowerModeEnabled {
            return Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "thermal-provisional", provisional: true
            )
        }

        func cancelled() -> Decision {
            Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "cancelled", provisional: true
            )
        }
        if shouldCancel?() == true { return cancelled() }

        // Vision serializado: una portada pesada a la vez (el lock se libera al salir).
        heavyLock.lock()
        defer { heavyLock.unlock() }
        if shouldCancel?() == true { return cancelled() }
        if let cached2 = decisionCache.object(forKey: cacheKey as NSString) { return cached2.value }
        if let persisted2 = DecisionStore.shared.get(cacheKey) {
            decisionCache.setObject(DecisionBox(persisted2), forKey: cacheKey as NSString, cost: 128)
            return persisted2
        }
        guard let vision = runVision(image, mapWidth: mapWidth, mapHeight: mapHeight, shouldCancel: shouldCancel) else {
            // Fallo real de Vision (transitorio): no se cachea.
            return Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "vision-unavailable", provisional: true
            )
        }

        lap("vision")
        let baseImportance = buildImportanceMap(raster, saliency: vision.saliency)
        var importance = baseImportance /* copia: addRegionPriors muta importance, base queda intacto */
        addRegionPriors(vision.regions, to: &importance, width: mapWidth, height: mapHeight)
        importance = smooth(importance, width: mapWidth, height: mapHeight)

        let totalEnergy = importance.reduce(0, +)
        guard totalEnergy.isFinite else {
            return store(Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: vision.confidence, reason: "invalid-map"
            ))
        }
        // Portada totalmente lisa (color sólido/degradado sin estructura): no hay nada
        // que cortar, el full-bleed centrado es la respuesta correcta (antes: ambiental).
        if totalEnergy <= 0.0005 {
            return store(Decision(
                useCrop: true,
                offX: CGFloat(slackX) * 0.5 / CGFloat(mapWidth) * sourceWidth,
                offY: CGFloat(slackY) * 0.5 / CGFloat(mapHeight) * sourceHeight,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: vision.confidence, reason: "flat-cover"
            ))
        }

        let grid = Grid(
            mapWidth: mapWidth, mapHeight: mapHeight,
            winWidth: winWidth, winHeight: winHeight,
            slackX: slackX, slackY: slackY
        )
        var regions = vision.regions
        let guardVeto = structure?.guardVetoes(mapWidth: mapWidth, mapHeight: mapHeight)

        func rejected(_ reason: String, _ regs: [Region], provisional: Bool = false) -> Decision {
            // Margen superior libre de regiones críticas (coordenadas Vision: y=1 arriba).
            let criticalTopMaxY = regs
                .filter { ($0.kind.isCritical || $0.kind == .minorText) && $0.rect.maxY > 0.62 }
                .map { $0.rect.maxY }
                .max()
            let topSafeFadeFrac: CGFloat
            let hasTopTextOrFace: Bool
            if let maxY = criticalTopMaxY {
                let clearAbove = max(0, 1.0 - maxY)
                topSafeFadeFrac = min(0.32, max(0.016, clearAbove * 0.85))
                hasTopTextOrFace = maxY > 0.70
            } else {
                topSafeFadeFrac = 0.32
                hasTopTextOrFace = false
            }
            return store(Decision(
                useCrop: false,
                offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: vision.confidence,
                reason: reason,
                topSafeFadeFrac: topSafeFadeFrac,
                hasTopTextOrFace: hasTopTextOrFace,
                provisional: provisional,
                stats: timing
            ))
        }

        // Buscar → verificar lo que se cortaría → (si Vision halla algo nuevo en las
        // franjas eliminadas) añadirlo y buscar otra vez. Máx. 3 rondas.
        for _ in 0..<3 {
            var map = baseImportance
            addRegionPriors(regions, to: &map, width: mapWidth, height: mapHeight)
            map = smooth(map, width: mapWidth, height: mapHeight)
            guard let outcome = searchWindow(map, regions: regions, visionConfidence: vision.confidence, guardVeto: guardVeto, dominantFace: vision.dominantFaceRect, grid: grid) else {
                return rejected("no-window", regions, provisional: process.thermalState == .fair)
            }
            lap("search")
            guard outcome.accepted else { return rejected(outcome.reason, regions, provisional: process.thermalState == .fair) }
            let chosen = outcome.chosen
            if shouldCancel?() == true { return cancelled() }

            // Verificación: con térmica «fair» o franjas casi en calma se omite el OCR .accurate
            // (las caras se siguen verificando: son baratas).
            let cx0 = Float(chosen.x) / Float(mapWidth), cy0 = Float(chosen.y) / Float(mapHeight)
            let winFracH = Float(winHeight) / Float(mapHeight)
            let thermalSkipText = process.thermalState == .fair // degradación real
            let quietSkipText = structure?.isQuiet(
                x0: cx0, x1: cx0 + Float(winWidth) / Float(mapWidth),
                y0: 1 - (cy0 + winFracH), y1: 1 - cy0,
                guardX: slackX > 0 ? 0.03 : 0, guardY: slackY > 0 ? 0.03 : 0,
                relaxed: true
            ) ?? false
            let skipText = thermalSkipText || quietSkipText
            let extra = verifyCutStrips(
                image, chosen: chosen, grid: grid,
                includeText: !skipText, dominantFaceArea: vision.dominantFaceBoxArea, shouldCancel: shouldCancel
            )
            lap("verify")
            if shouldCancel?() == true { return cancelled() }
            if !extra.isEmpty {
                regions.append(contentsOf: extra)
                continue
            }

            let focus = weightedCentroid(
                map, width: mapWidth, height: mapHeight,
                x0: chosen.x, y0: chosen.y,
                widthInMap: winWidth, heightInMap: winHeight
            )
            let localX = (focus.x - CGFloat(chosen.x)) / CGFloat(winWidth)
            let localY = (focus.y - CGFloat(chosen.y)) / CGFloat(winHeight)
            let finalDec = Decision(
                useCrop: true,
                offX: CGFloat(chosen.x) / CGFloat(mapWidth) * sourceWidth,
                offY: CGFloat(chosen.y) / CGFloat(mapHeight) * sourceHeight,
                anchorX: min(0.82, max(0.18, localX)),
                // The rendering context is bottom-up while the UI anchor is top-down.
                anchorY: min(0.82, max(0.18, 1 - localY)),
                zoom: 1, // Never add a second, unscored zoom after selecting the crop.
                confidence: min(1, max(0, vision.confidence * chosen.coverage * (1 - chosen.loss))),
                reason: "safe-joint-window",
                stats: timing
            )
            if thermalSkipText { // provisional SOLO por térmica; quieta limpia con térmica nominal sí persiste (§69)
                // OCR omitido por térmica: recorte no verificado -> provisional, NO persistir como final (§66).
                let provDec = Decision(
                    useCrop: finalDec.useCrop, offX: finalDec.offX, offY: finalDec.offY,
                    anchorX: finalDec.anchorX, anchorY: finalDec.anchorY, zoom: finalDec.zoom,
                    confidence: finalDec.confidence, reason: finalDec.reason,
                    topSafeFadeFrac: finalDec.topSafeFadeFrac, hasTopTextOrFace: finalDec.hasTopTextOrFace,
                    provisional: true, stats: finalDec.stats)
                decisionCache.setObject(DecisionBox(provDec), forKey: cacheKey as NSString, cost: 128)
                return provDec
            }
            return store(finalDec)
        }
        return rejected("verify-cut", regions, provisional: process.thermalState == .fair)
    }

    // MARK: - Ventana conjunta

    private struct Grid {
        let mapWidth: Int
        let mapHeight: Int
        let winWidth: Int
        let winHeight: Int
        let slackX: Int
        let slackY: Int
    }

    private struct Candidate {
        let x: Int
        let y: Int
        let score: Float
        let loss: Float
        let coverage: Float
        let critical: Float
        let sliced: Int
        let vetoed: Bool
    }

    private struct SearchOutcome {
        let chosen: Candidate
        let accepted: Bool
        let reason: String
    }

    private static func searchWindow(
        _ importance: [Float],
        regions allRegions: [Region],
        visionConfidence: Float,
        guardVeto: (x: [Bool], y: [Bool])?,
        dominantFace: CGRect?,
        grid: Grid
    ) -> SearchOutcome? {
        let mapWidth = grid.mapWidth, mapHeight = grid.mapHeight
        let winWidth = grid.winWidth, winHeight = grid.winHeight
        let slackX = grid.slackX, slackY = grid.slackY
        let totalEnergy = importance.reduce(0, +)
        guard totalEnergy.isFinite, totalEnergy > 0.0005 else { return nil }

        let integral = summedArea(importance, width: mapWidth, height: mapHeight)
        var xWeighted = importance
        var yWeighted = importance
        for yy in 0..<mapHeight {
            for xx in 0..<mapWidth {
                let i = yy * mapWidth + xx
                xWeighted[i] = importance[i] * (Float(xx) + 0.5)
                yWeighted[i] = importance[i] * (Float(yy) + 0.5)
            }
        }
        let integralX = summedArea(xWeighted, width: mapWidth, height: mapHeight)
        let integralY = summedArea(yWeighted, width: mapWidth, height: mapHeight)
        let hasCriticalRegion = allRegions.contains { $0.kind.isCritical }
        let stride = mapWidth + 1
        var best: Candidate?
        var bestSafe: Candidate?   // sin hardMiss, sin partir texto y sin veto de estructura

        for y in 0...slackY {
            for x in 0...slackX {
                let retained = rectSum(
                    integral, stride: stride,
                    x0: x, y0: y, x1: x + winWidth, y1: y + winHeight
                )
                let loss = max(0, min(1, 1 - retained / totalEnergy))
                let cropRect = CGRect(
                    x: CGFloat(x) / CGFloat(mapWidth),
                    y: CGFloat(y) / CGFloat(mapHeight),
                    width: CGFloat(winWidth) / CGFloat(mapWidth),
                    height: CGFloat(winHeight) / CGFloat(mapHeight)
                )

                var regionWeight: Float = 0
                var retainedRegionWeight: Float = 0
                var worstCritical: Float = 1
                var hardMiss = false
                var sliced = 0
                var marginPenalty: Float = 0
                for region in allRegions {
                    let coverage = regionCoverage(region.rect, in: cropRect)
                    let effW = (region.kind == .salientObject && hasCriticalRegion) ? region.weight * 0.4 : region.weight
                    var effCoverage = Float(coverage)
                    if region.kind.allowsCleanRemoval {
                        if coverage <= 0.04 {
                            effCoverage = 1
                        } else if coverage < region.kind.minimumCoverage {
                            sliced += 1
                        }
                    }
                    regionWeight += effW
                    retainedRegionWeight += effW * effCoverage
                    if region.kind.isCritical {
                        worstCritical = min(worstCritical, Float(coverage))
                        if coverage < region.kind.minimumCoverage {
                            hardMiss = true
                        } else {
                            var m: CGFloat = 1
                            if slackX > 0 {
                                m = min(m, (region.rect.minX - cropRect.minX) / cropRect.width)
                                m = min(m, (cropRect.maxX - region.rect.maxX) / cropRect.width)
                            }
                            if slackY > 0 {
                                m = min(m, (region.rect.minY - cropRect.minY) / cropRect.height)
                                m = min(m, (cropRect.maxY - region.rect.maxY) / cropRect.height)
                            }
                            marginPenalty = max(marginPenalty, Float(max(0, 0.035 - m) / 0.035))
                        }
                    }
                }
                let weightedCoverage = regionWeight > 0 ? retainedRegionWeight / regionWeight : 1
                let edge = boundaryEnergy(
                    importance, width: mapWidth, height: mapHeight,
                    x: x, y: y, windowWidth: winWidth, windowHeight: winHeight,
                    insideEnergy: retained
                )

                var subjectCenter: Float = 0
                if retained > 0.0001 {
                    if slackX > 0 {
                        let sx = rectSum(integralX, stride: stride, x0: x, y0: y, x1: x + winWidth, y1: y + winHeight)
                        let cx = (sx / retained - Float(x)) / Float(winWidth)
                        subjectCenter += abs(cx - 0.5) * 2
                    }
                    if slackY > 0 {
                        let sy = rectSum(integralY, stride: stride, x0: x, y0: y, x1: x + winWidth, y1: y + winHeight)
                        let cy = (sy / retained - Float(y)) / Float(winHeight)
                        subjectCenter += abs(cy - 0.5) * 2
                    }
                    subjectCenter = min(1, subjectCenter)
                }

                let dx = slackX > 0
                    ? abs((Float(x) + Float(winWidth) * 0.5) / Float(mapWidth) - 0.5) /
                        max(0.001, Float(slackX) / Float(mapWidth) * 0.5)
                    : 0
                let dy = slackY > 0
                    ? abs((Float(y) + Float(winHeight) * 0.5) / Float(mapHeight) - 0.5) /
                        max(0.001, Float(slackY) / Float(mapHeight) * 0.5)
                    : 0
                let centerPenalty = min(1, dx * dx + dy * dy)
                // Sujeto principal (cara dominante) centrado en la ventana.
                var faceCenter: Float = 0
                if let df = dominantFace {
                    var fx: CGFloat = 0, fy: CGFloat = 0
                    if slackX > 0 { fx = abs((df.midX - cropRect.midX) / (cropRect.width * 0.5)) }
                    if slackY > 0 { fy = abs((df.midY - cropRect.midY) / (cropRect.height * 0.5)) }
                    faceCenter = Float(min(1, fx + fy))
                }
                let regionLoss = 1 - weightedCoverage
                let hardMissPenalty: Float = hardMiss ? 10 : 0
                // Veto por estructura fina (texto/trazos sin etiquetar) en la línea de corte.
                var vetoed = false
                if let gv = guardVeto {
                    if slackX > 0 {
                        if x > 0, gv.x[x] { vetoed = true }
                        if x + winWidth < mapWidth, gv.x[x + winWidth] { vetoed = true }
                    }
                    if slackY > 0 {
                        if y > 0, gv.y[y] { vetoed = true }
                        if y + winHeight < mapHeight, gv.y[y + winHeight] { vetoed = true }
                    }
                }
                let score = 0.56 * loss + 0.24 * regionLoss + 0.05 * edge +
                    0.02 * centerPenalty + 0.08 * subjectCenter + 0.10 * faceCenter + 0.05 * marginPenalty +
                    hardMissPenalty + 3.0 * Float(sliced) + (vetoed ? 4 : 0)

                let candidate = Candidate(x: x, y: y, score: score, loss: loss,
                                          coverage: weightedCoverage, critical: worstCritical, sliced: sliced, vetoed: vetoed)
                if best == nil || score < best!.score { best = candidate }
                if !hardMiss && sliced == 0 && !vetoed, bestSafe == nil || score < bestSafe!.score {
                    bestSafe = candidate
                }
            }
        }
        // Los candidatos vetados/inseguros nunca compiten con uno seguro: si existe, gana el
        // mejor seguro (la penalización del score ya lo favorecía; ahora es explícito).
        guard let chosen = bestSafe ?? best else { return nil }

        let weakVision = allRegions.isEmpty && visionConfidence < 0.08
        let baseline = 1 - Float(winWidth * winHeight) / Float(mapWidth * mapHeight)
        let rawLimit: Float
        if hasCriticalRegion {
            rawLimit = max(0.215, baseline * 0.95)
        } else if weakVision {
            rawLimit = max(0.215, baseline * 0.98)
        } else {
            rawLimit = max(0.215, baseline + 0.03)
        }
        let lossLimit = min(0.34, rawLimit)
        let accepted = chosen.loss <= lossLimit &&
            chosen.coverage >= 0.91 &&
            (!hasCriticalRegion || chosen.critical >= 0.92) &&
            chosen.sliced == 0 && !chosen.vetoed
        let reason = chosen.vetoed ? "thin-detail-cut" : chosen.sliced > 0 ? "text-sliced" :
            chosen.loss > lossLimit ? "saliency-loss" :
            chosen.coverage < 0.91 ? "region-retention" : "critical-region-cut"
        return SearchOutcome(chosen: chosen, accepted: accepted, reason: reason)
    }

    // MARK: - Verificación quirúrgica de lo que se corta

    private static func expandRect(_ rect: CGRect, x: CGFloat, y: CGFloat) -> CGRect {
        let dx = max(0.003, rect.width * x)
        let dy = max(0.004, rect.height * y)
        return rect.insetBy(dx: -dx, dy: -dy).intersection(unitRect)
    }

    /// Segunda opinión solo sobre las franjas que el recorte elimina (más un solape del
    /// 10 % hacia dentro para ver los objetos partidos casi enteros): OCR `.accurate` +
    /// caras sobre un recorte pequeño y a escala local, que atrapa texto/caras pequeños
    /// pegados al borde que el pase global (`.fast`, imagen entera) no vio. Devuelve las
    /// regiones nuevas que el recorte cortaría o quitaría; vacío = recorte verificado.
    /// Con térmica seria/crítica se omite (el pase global ya aceptó).
    private static func verifyCutStrips(
        _ image: CGImage, chosen: Candidate, grid: Grid,
        includeText: Bool, dominantFaceArea: CGFloat, shouldCancel: (() -> Bool)? = nil
    ) -> [Region] {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return [] }

        let mw = CGFloat(grid.mapWidth), mh = CGFloat(grid.mapHeight)
        let window = CGRect(
            x: CGFloat(chosen.x) / mw, y: CGFloat(chosen.y) / mh,
            width: CGFloat(grid.winWidth) / mw, height: CGFloat(grid.winHeight) / mh
        )
        let overlapX = window.width * 0.10
        let overlapY = window.height * 0.10
        var probes: [(strip: CGRect, probe: CGRect)] = []
        if window.minX > 0.004 {
            probes.append((
                CGRect(x: 0, y: 0, width: window.minX, height: 1),
                CGRect(x: 0, y: 0, width: min(1, window.minX + overlapX), height: 1)
            ))
        }
        if window.maxX < 0.996 {
            let x0 = max(0, window.maxX - overlapX)
            probes.append((
                CGRect(x: window.maxX, y: 0, width: 1 - window.maxX, height: 1),
                CGRect(x: x0, y: 0, width: 1 - x0, height: 1)
            ))
        }
        if window.minY > 0.004 {
            probes.append((
                CGRect(x: 0, y: 0, width: 1, height: window.minY),
                CGRect(x: 0, y: 0, width: 1, height: min(1, window.minY + overlapY))
            ))
        }
        if window.maxY < 0.996 {
            let y0 = max(0, window.maxY - overlapY)
            probes.append((
                CGRect(x: 0, y: window.maxY, width: 1, height: 1 - window.maxY),
                CGRect(x: 0, y: y0, width: 1, height: 1 - y0)
            ))
        }
        guard !probes.isEmpty else { return [] }

        let imgW = CGFloat(image.width), imgH = CGFloat(image.height)
        var found: [Region] = []
        func isDuplicate(_ r: CGRect) -> Bool {
            found.contains { existing in
                let inter = existing.rect.intersection(r)
                if inter.isNull { return false }
                let union = existing.rect.width * existing.rect.height + r.width * r.height - inter.width * inter.height
                return union > 0 && (inter.width * inter.height) / union > 0.5
            }
        }
        func touches(_ r: CGRect, _ strip: CGRect) -> Bool {
            let i = r.intersection(strip)
            return !i.isNull && i.width * i.height > 0.06 * r.width * r.height
        }

        for (strip, probe) in probes {
            if shouldCancel?() == true { break }
            let pixelRect = CGRect(
                x: (probe.minX * imgW).rounded(.down),
                y: ((1 - probe.maxY) * imgH).rounded(.down),
                width: (probe.width * imgW).rounded(.up),
                height: (probe.height * imgH).rounded(.up)
            ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH)).integral
            guard pixelRect.width >= 24, pixelRect.height >= 24,
                  let crop = image.cropping(to: pixelRect) else { continue }

            let faces = VNDetectFaceRectanglesRequest()
            if let supported = VNDetectFaceRectanglesRequest.supportedRevisions.max() {
                faces.revision = supported
            }
            let texts = VNRecognizeTextRequest()
            texts.recognitionLevel = .accurate
            texts.usesLanguageCorrection = false
            // 1.2 % de la altura de la imagen completa, expresado sobre este recorte.
            texts.minimumTextHeight = Float(min(0.5, 0.012 / max(0.05, probe.height)))
            let handler = VNImageRequestHandler(cgImage: crop, orientation: .up, options: [:])
            try? handler.perform([faces])
            if includeText { try? handler.perform([texts]) }

            func toFull(_ b: CGRect) -> CGRect {
                CGRect(
                    x: probe.minX + b.minX * probe.width,
                    y: probe.minY + b.minY * probe.height,
                    width: b.width * probe.width,
                    height: b.height * probe.height
                )
            }

            for obs in faces.results ?? [] where obs.confidence >= 0.50 {
                let r = toFull(obs.boundingBox)
                let area = r.width * r.height
                if area < 0.0030 { continue }
                guard touches(r, strip) else { continue }
                let cov = regionCoverage(r, in: window)
                let secondary = dominantFaceArea >= 0.012 && area < 0.4 * dominantFaceArea
                if secondary {
                    // Cara secundaria: entera o quitada limpia vale; solo molesta si queda partida.
                    guard cov > 0.04, cov < RegionKind.secondaryFace.minimumCoverage else { continue }
                } else {
                    guard cov < RegionKind.face.minimumCoverage else { continue }
                }
                let e = expandRect(r, x: 0.20, y: 0.24)
                if isDuplicate(e) { continue }
                found.append(Region(rect: e, kind: secondary ? .secondaryFace : .face,
                                    weight: (secondary ? 2.0 : 5.0) * max(0.65, obs.confidence),
                                    confidence: obs.confidence))
            }
            for obs in texts.results ?? [] {
                guard let cand = obs.topCandidates(1).first, cand.confidence >= 0.45,
                      cand.string.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { continue }
                let r = toFull(obs.boundingBox)
                guard touches(r, strip) else { continue }
                let cov = regionCoverage(r, in: window)
                let minor = r.height < 0.026 && r.width < 0.36
                if minor {
                    // Texto pequeño: quitado limpio es válido; solo molesta si queda partido.
                    guard cov > 0.04, cov < RegionKind.minorText.minimumCoverage else { continue }
                } else {
                    guard cov < RegionKind.text.minimumCoverage else { continue }
                }
                let e = expandRect(r, x: 0.08, y: 0.12)
                if isDuplicate(e) { continue }
                found.append(Region(rect: e, kind: minor ? .minorText : .text,
                                    weight: (minor ? 2.2 : 4.4) * max(0.55, Float(cand.confidence)),
                                    confidence: Float(cand.confidence)))
            }
        }
        return found
    }


    // MARK: - Estructura fina (lo que Vision no etiqueta)

    /// Mapa a 384 px de estructura fina de alto contraste (top-hat/black-hat con ventana del
    /// 2.6 % del lado corto: trazos de texto, líneas, logos finos, outlines) y de contraste
    /// local (rango 5×5). Calibrado en pruebas sintéticas (texto fino cruzando el corte sobre
    /// fotos/texturas/fondos lisos): recall ≈ 0.82 con ≈ 0.04 de falsos vetos. Es una red de
    /// seguridad ADICIONAL al OCR/caras, no un sustituto.
    private struct StructureMap {
        let width: Int
        let height: Int
        let thin: [Float]
        let range: [Float]

        static func make(_ image: CGImage) -> StructureMap? {
            let longSide = 384
            let aspect = CGFloat(image.width) / CGFloat(max(1, image.height))
            let w: Int
            let h: Int
            if aspect >= 1 {
                w = longSide
                h = max(32, Int((CGFloat(longSide) / aspect).rounded()))
            } else {
                h = longSide
                w = max(32, Int((CGFloat(longSide) * aspect).rounded()))
            }
            guard let ras = ArtworkHybridV12.makeRaster(image, width: w, height: h) else { return nil }
            let luma = ras.luminance
            let k = max(3, Int((Float(min(w, h)) * 0.026).rounded()) | 1)
            let r = k / 2
            let opened = ArtworkHybridV12.morph(
                ArtworkHybridV12.morph(luma, width: w, height: h, radius: r, takeMax: false),
                width: w, height: h, radius: r, takeMax: true
            )
            let closed = ArtworkHybridV12.morph(
                ArtworkHybridV12.morph(luma, width: w, height: h, radius: r, takeMax: true),
                width: w, height: h, radius: r, takeMax: false
            )
            let hi = ArtworkHybridV12.morph(luma, width: w, height: h, radius: 2, takeMax: true)
            let lo = ArtworkHybridV12.morph(luma, width: w, height: h, radius: 2, takeMax: false)
            let sat = ras.saturation
            let satOpened = ArtworkHybridV12.morph(
                ArtworkHybridV12.morph(sat, width: w, height: h, radius: r, takeMax: false),
                width: w, height: h, radius: r, takeMax: true
            )
            let satClosed = ArtworkHybridV12.morph(
                ArtworkHybridV12.morph(sat, width: w, height: h, radius: r, takeMax: true),
                width: w, height: h, radius: r, takeMax: false
            )
            let satHi = ArtworkHybridV12.morph(sat, width: w, height: h, radius: 2, takeMax: true)
            let satLo = ArtworkHybridV12.morph(sat, width: w, height: h, radius: 2, takeMax: false)
            var thin = [Float](repeating: 0, count: luma.count)
            var range = [Float](repeating: 0, count: luma.count)
            for i in 0..<luma.count {
                thin[i] = max(luma[i] - opened[i], closed[i] - luma[i], (sat[i] - satOpened[i]) * 0.7, (satClosed[i] - sat[i]) * 0.7)
                range[i] = max(hi[i] - lo[i], satHi[i] - satLo[i])
            }
            return StructureMap(width: w, height: h, thin: thin, range: range)
        }

        /// Todo lo que queda fuera del núcleo de la ventana (descartado + guarda) está en calma.
        func isQuiet(x0: Float, x1: Float, y0: Float, y1: Float, guardX: Float, guardY: Float, relaxed: Bool = false) -> Bool {
            let ix0 = (x0 + guardX) * Float(width), ix1 = (x1 - guardX) * Float(width)
            let iy0 = (y0 + guardY) * Float(height), iy1 = (y1 - guardY) * Float(height)
            var total = 0, thinHits = 0, rangeHits = 0
            for y in 0..<height {
                let fy = Float(y) + 0.5
                let yIn = fy >= iy0 && fy < iy1
                for x in 0..<width {
                    let fx = Float(x) + 0.5
                    if yIn && fx >= ix0 && fx < ix1 { continue }
                    let i = y * width + x
                    total += 1
                    if thin[i] >= (relaxed ? 0.30 : 0.22) { thinHits += 1 }
                    if range[i] >= 0.10 { rangeHits += 1 }
                }
            }
            guard total > 0 else { return false }
            return Float(thinHits) / Float(total) < (relaxed ? 0.0015 : 0.002) &&
                Float(rangeHits) / Float(total) < (relaxed ? 0.04 : 0.01)
        }

        /// Para cada posible línea de corte (en unidades de la rejilla de búsqueda): ¿hay
        /// estructura fina densa y anómala (≥ 8 % en una banda de ±3 % × segmento del 8 %,
        /// y ≥ 6× la densidad global, para no vetar texturas) justo en ella?
        func guardVetoes(mapWidth: Int, mapHeight: Int) -> (x: [Bool], y: [Bool]) {
            var flags = [Int32](repeating: 0, count: width * height)
            var hits = 0
            for i in 0..<flags.count where thin[i] >= 0.50 { flags[i] = 1; hits += 1 }
            let glob = Float(hits) / Float(max(1, flags.count))
            let stride = width + 1
            var integral = [Int32](repeating: 0, count: stride * (height + 1))
            for y in 0..<height {
                var row: Int32 = 0
                for x in 0..<width {
                    row += flags[y * width + x]
                    integral[(y + 1) * stride + (x + 1)] = integral[y * stride + (x + 1)] + row
                }
            }
            func rect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Int32 {
                integral[y1 * stride + x1] - integral[y0 * stride + x1] -
                    integral[y1 * stride + x0] + integral[y0 * stride + x0]
            }
            func hot(_ d: Float) -> Bool { d >= 0.08 && d >= 6 * glob }
            let gx = max(2, Int((Float(width) * 0.03).rounded()))
            let gy = max(2, Int((Float(height) * 0.03).rounded()))
            let segY = max(4, Int((Float(height) * 0.08).rounded()))
            let segX = max(4, Int((Float(width) * 0.08).rounded()))

            var vx = [Bool](repeating: false, count: width + 1)
            if width > 2 {
                for x in 1..<width {
                    let a = max(0, x - gx), b = min(width, x + gx)
                    var best: Float = 0
                    var y = 0
                    while y + segY <= height {
                        best = max(best, Float(rect(a, y, b, y + segY)) / Float((b - a) * segY))
                        y += 1
                    }
                    vx[x] = hot(best)
                }
            }
            var vy = [Bool](repeating: false, count: height + 1)
            if height > 2 {
                for y in 1..<height {
                    let a = max(0, y - gy), b = min(height, y + gy)
                    var best: Float = 0
                    var x = 0
                    while x + segX <= width {
                        best = max(best, Float(rect(x, a, x + segX, b)) / Float((b - a) * segX))
                        x += 1
                    }
                    vy[y] = hot(best)
                }
            }
            var outX = [Bool](repeating: false, count: mapWidth + 1)
            for g in 0...mapWidth {
                let sx = min(width, max(0, Int((Float(g) / Float(mapWidth) * Float(width)).rounded())))
                outX[g] = vx[sx]
            }
            var outY = [Bool](repeating: false, count: mapHeight + 1)
            for g in 0...mapHeight {
                let sy = min(height, max(0, Int((Float(g) / Float(mapHeight) * Float(height)).rounded())))
                outY[g] = vy[height - sy]
            }
            return (outX, outY)
        }
    }

    /// Filtro de mínimo/máximo cuadrado (separable) con borde replicado.
    private static func morph(_ src: [Float], width: Int, height: Int, radius r: Int, takeMax: Bool) -> [Float] {
        var tmp = src
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var v = src[row + x]
                let lo = max(0, x - r), hi = min(width - 1, x + r)
                if takeMax {
                    for xx in lo...hi { v = max(v, src[row + xx]) }
                } else {
                    for xx in lo...hi { v = min(v, src[row + xx]) }
                }
                tmp[row + x] = v
            }
        }
        var out = tmp
        for x in 0..<width {
            for y in 0..<height {
                var v = tmp[y * width + x]
                let lo = max(0, y - r), hi = min(height - 1, y + r)
                if takeMax {
                    for yy in lo...hi { v = max(v, tmp[yy * width + x]) }
                } else {
                    for yy in lo...hi { v = min(v, tmp[yy * width + x]) }
                }
                out[y * width + x] = v
            }
        }
        return out
    }

    // MARK: - Raster and identity

    private static func makeRaster(_ image: CGImage, width: Int, height: Int) -> Raster? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: rgbaInfo
        ), let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let rgba = Array(UnsafeBufferPointer(start: bytes, count: width * height * 4))
        var luminance = [Float](repeating: 0, count: width * height)
        var saturation = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let o = i * 4
            let r = Float(rgba[o]) / 255
            let g = Float(rgba[o + 1]) / 255
            let b = Float(rgba[o + 2]) / 255
            luminance[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            saturation[i] = max(r, max(g, b)) - min(r, min(g, b))
        }
        return Raster(width: width, height: height, rgba: rgba, luminance: luminance, saturation: saturation)
    }

    private static func contentKey(_ raster: Raster, targetAspect: CGFloat, sourceWidth: CGFloat, sourceHeight: CGFloat) -> String {
        // Stable FNV-1a over every thumbnail pixel, all RGB channels, dimensions,
        // destination ratio, and algorithm revision. No sparse grayscale collisions.
        var hash: UInt64 = 14_695_981_039_346_656_037
        func feed(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        for byte in raster.rgba { feed(byte) }
        for byte in "|\(raster.width)x\(raster.height)|\(Int(sourceWidth.rounded()))x\(Int(sourceHeight.rounded()))|\(Int((targetAspect * 10_000).rounded()))|v\(revision)".utf8 {
            feed(byte)
        }
        return String(hash, radix: 16)
    }

    // MARK: - Líneas del raster (marcos y barras)

    private static func rowStat(_ ras: Raster, y: Int, x0: Int, x1: Int) -> LineStat {
        guard y >= 0, y < ras.height, x1 > x0, x0 >= 0, x1 <= ras.width else {
            return LineStat(r: 0, g: 0, b: 0, spread: 1)
        }
        var sr: Float = 0, sg: Float = 0, sb: Float = 0
        var minR: Float = 1, maxR: Float = 0
        var minG: Float = 1, maxG: Float = 0
        var minB: Float = 1, maxB: Float = 0
        for x in x0..<x1 {
            let o = (y * ras.width + x) * 4
            let r = Float(ras.rgba[o]) / 255
            let g = Float(ras.rgba[o + 1]) / 255
            let b = Float(ras.rgba[o + 2]) / 255
            sr += r; sg += g; sb += b
            minR = min(minR, r); maxR = max(maxR, r)
            minG = min(minG, g); maxG = max(maxG, g)
            minB = min(minB, b); maxB = max(maxB, b)
        }
        let n = Float(x1 - x0)
        return LineStat(r: sr / n, g: sg / n, b: sb / n,
                        spread: max(maxR - minR, maxG - minG, maxB - minB))
    }

    private static func colStat(_ ras: Raster, x: Int, y0: Int, y1: Int) -> LineStat {
        guard x >= 0, x < ras.width, y1 > y0, y0 >= 0, y1 <= ras.height else {
            return LineStat(r: 0, g: 0, b: 0, spread: 1)
        }
        var sr: Float = 0, sg: Float = 0, sb: Float = 0
        var minR: Float = 1, maxR: Float = 0
        var minG: Float = 1, maxG: Float = 0
        var minB: Float = 1, maxB: Float = 0
        for y in y0..<y1 {
            let o = (y * ras.width + x) * 4
            let r = Float(ras.rgba[o]) / 255
            let g = Float(ras.rgba[o + 1]) / 255
            let b = Float(ras.rgba[o + 2]) / 255
            sr += r; sg += g; sb += b
            minR = min(minR, r); maxR = max(maxR, r)
            minG = min(minG, g); maxG = max(maxG, g)
            minB = min(minB, b); maxB = max(maxB, b)
        }
        let n = Float(y1 - y0)
        return LineStat(r: sr / n, g: sg / n, b: sb / n,
                        spread: max(maxR - minR, maxG - minG, maxB - minB))
    }

    private static func colorDistance(_ a: LineStat, _ b: LineStat) -> Float {
        max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
    }

    /// Marco liso (≥1.2% del lado corto, ≤14%) del mismo color en los cuatro lados, y
    /// justo dentro un contenido distinto. Un fondo liso grande (portada de color sólido
    /// con un objeto pequeño) NO cuenta: el barrido se corta en el 14%.
    private static func isFramed(_ ras: Raster) -> Bool {
        let w = ras.width, h = ras.height
        guard w >= 32, h >= 32 else { return false }
        let shortSide = min(w, h)
        let minT = max(2, Int((Float(shortSide) * 0.012).rounded()))
        let maxT = Int(Float(shortSide) * 0.14)
        let tolerance: Float = 0.07

        func scan(_ stat: (Int) -> LineStat) -> (thickness: Int, edge: LineStat)? {
            let ref = stat(0)
            guard ref.spread <= tolerance else { return nil }
            var t = 1
            while t <= maxT {
                let s = stat(t)
                if s.spread <= tolerance && colorDistance(s, ref) <= 0.08 {
                    t += 1
                } else {
                    return (t, ref)
                }
            }
            return nil
        }
        guard let top = scan({ rowStat(ras, y: $0, x0: 0, x1: w) }),
              let bottom = scan({ rowStat(ras, y: h - 1 - $0, x0: 0, x1: w) }),
              let left = scan({ colStat(ras, x: $0, y0: 0, y1: h) }),
              let right = scan({ colStat(ras, x: w - 1 - $0, y0: 0, y1: h) })
        else { return false }
        guard min(top.thickness, bottom.thickness, left.thickness, right.thickness) >= minT else { return false }
        let ref = top.edge
        return colorDistance(ref, bottom.edge) <= 0.10 &&
            colorDistance(ref, left.edge) <= 0.10 &&
            colorDistance(ref, right.edge) <= 0.10
    }

    // MARK: - Vision

    private static func downsampled(_ image: CGImage, longest limit: CGFloat) -> CGImage? {
        let longest = CGFloat(max(image.width, image.height))
        guard longest > limit else { return image }
        let scale = limit / longest
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: rgbaInfo
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Vision en dos etapas para gastar menos:
    ///  A (barata, 1024 px): caras, personas, texto .fast, animales.
    ///  B (más cara, 512 px): saliency neuronal, SOLO si no hay una cara dominante (con un
    ///    sujeto claro, el score y la protección salen de la cara y los priors de región).
    private static func runVision(
        _ image: CGImage, mapWidth: Int, mapHeight: Int, shouldCancel: (() -> Bool)?
    ) -> VisionData? {
        guard let source = downsampled(image, longest: 1024) else { return nil }

        let face = VNDetectFaceRectanglesRequest()
        if let supported = VNDetectFaceRectanglesRequest.supportedRevisions.max() {
            face.revision = supported
        }
        let person = VNDetectHumanRectanglesRequest()
        person.revision = VNDetectHumanRectanglesRequestRevision2
        let text = VNRecognizeTextRequest()
        text.revision = VNRecognizeTextRequestRevision3
        text.recognitionLevel = .fast // solo importan las cajas
        text.usesLanguageCorrection = false
        text.automaticallyDetectsLanguage = true
        text.minimumTextHeight = 0.018
        let animals = VNRecognizeAnimalsRequest()

        let handler = VNImageRequestHandler(cgImage: source, orientation: .up, options: [:])
        do {
            try handler.perform([face, person])
        } catch {
            return nil
        }
        if shouldCancel?() == true { return nil }
        try? handler.perform([text])
        if shouldCancel?() == true { return nil }
        try? handler.perform([animals])

        var regions: [Region] = []
        func addRegion(_ rect: CGRect, kind: RegionKind, weight: Float, confidence: Float) {
            let bounded = rect.standardized.intersection(unitRect)
            guard !bounded.isNull, bounded.width > 0.004, bounded.height > 0.004 else { return }
            regions.append(Region(rect: bounded, kind: kind, weight: weight, confidence: confidence))
        }
        func expanded(_ rect: CGRect, x: CGFloat, y: CGFloat) -> CGRect {
            let dx = max(0.003, rect.width * x)
            let dy = max(0.004, rect.height * y)
            return rect.insetBy(dx: -dx, dy: -dy).intersection(unitRect)
        }

        // Caras: diminutas = señal blanda; claramente secundarias (< 40 % de la dominante) =
        // pueden quedar enteras o quitadas limpias; la dominante se protege y se centra.
        let faceObs = (face.results ?? []).filter { $0.confidence >= 0.40 }
        let maxFaceArea = faceObs.map { $0.boundingBox.width * $0.boundingBox.height }.max() ?? 0
        let hasDominant = maxFaceArea >= 0.012
        var dominantRect: CGRect?
        var dominantArea: CGFloat = 0
        for observation in faceObs {
            let box = observation.boundingBox
            let area = box.width * box.height
            let kind: RegionKind
            let weight: Float
            if area < 0.0030 {
                kind = .person
                weight = 1.6 * max(0.65, observation.confidence)
            } else if hasDominant && area < 0.4 * maxFaceArea {
                kind = .secondaryFace
                weight = 2.0 * max(0.65, observation.confidence)
            } else {
                kind = .face
                weight = 5.0 * max(0.65, observation.confidence)
            }
            let rect = expanded(box, x: 0.20, y: 0.24)
            addRegion(rect, kind: kind, weight: weight, confidence: observation.confidence)
            if hasDominant, area == maxFaceArea, dominantRect == nil {
                dominantRect = rect
                dominantArea = area
            }
        }
        for observation in text.results ?? [] {
            guard let candidate = try? observation.topCandidates(1).first,
                  candidate.confidence >= 0.30 else { continue }
            let box = observation.boundingBox
            let minor = box.height < 0.026 && box.width < 0.36
            addRegion(
                expanded(box, x: 0.08, y: 0.12),
                kind: minor ? .minorText : .text,
                weight: (minor ? 2.2 : 4.4) * max(0.55, Float(candidate.confidence)),
                confidence: Float(candidate.confidence)
            )
        }
        for observation in person.results ?? [] where observation.confidence >= 0.35 {
            addRegion(
                expanded(observation.boundingBox, x: 0.10, y: 0.09),
                kind: .person,
                weight: 2.5 * Float(observation.confidence),
                confidence: Float(observation.confidence)
            )
        }
        for observation in animals.results ?? [] where observation.confidence >= 0.45 {
            addRegion(
                expanded(observation.boundingBox, x: 0.08, y: 0.08),
                kind: .person,
                weight: 2.2 * Float(observation.confidence),
                confidence: Float(observation.confidence)
            )
        }

        // Etapa B: saliency solo sin sujeto claro.
        let count = mapWidth * mapHeight
        var saliency = [Float](repeating: 0, count: count)
        var attentionStrength: Float = 0
        var objectStrength: Float = 0
        if !hasDominant, shouldCancel?() != true, let small = downsampled(image, longest: 512) {
            let attention = VNGenerateAttentionBasedSaliencyImageRequest()
            attention.revision = VNGenerateAttentionBasedSaliencyImageRequestRevision1
            let objectness = VNGenerateObjectnessBasedSaliencyImageRequest()
            objectness.revision = VNGenerateObjectnessBasedSaliencyImageRequestRevision1
            let h2 = VNImageRequestHandler(cgImage: small, orientation: .up, options: [:])
            try? h2.perform([attention, objectness])

            let attentionMap = (attention.results?.first as? VNSaliencyImageObservation)
                .flatMap { heatGrid($0.pixelBuffer, width: mapWidth, height: mapHeight) }
            let objectMap = (objectness.results?.first as? VNSaliencyImageObservation)
                .flatMap { heatGrid($0.pixelBuffer, width: mapWidth, height: mapHeight) }
            let normalizedAttention = attentionMap.flatMap(normalizeSaliency)
            let normalizedObjects = objectMap.flatMap(normalizeSaliency)
            attentionStrength = normalizedAttention?.strength ?? 0
            objectStrength = normalizedObjects?.strength ?? 0
            switch (normalizedAttention, normalizedObjects) {
            case let (a?, o?):
                for i in 0..<count { saliency[i] = 0.68 * a.values[i] + 0.32 * o.values[i] }
            case let (a?, nil): saliency = a.values
            case let (nil, o?): saliency = o.values
            case (nil, nil): break
            }
            if let observations = objectness.results?.first as? VNSaliencyImageObservation {
                for object in observations.salientObjects ?? [] where object.confidence >= 0.38 {
                    addRegion(
                        expanded(object.boundingBox, x: 0.06, y: 0.06),
                        kind: .salientObject,
                        weight: 1.55 * Float(object.confidence),
                        confidence: Float(object.confidence)
                    )
                }
            }
            if let observations = attention.results?.first as? VNSaliencyImageObservation {
                for object in observations.salientObjects ?? [] where object.confidence >= 0.52 {
                    addRegion(
                        expanded(object.boundingBox, x: 0.04, y: 0.04),
                        kind: .salientObject,
                        weight: 1.10 * Float(object.confidence),
                        confidence: Float(object.confidence)
                    )
                }
            }
        }

        let regionConfidence = regions.map { $0.confidence }.max() ?? 0
        let confidence = min(1, max(max(attentionStrength, objectStrength), regionConfidence * 0.90))
        // Vision corrió bien aunque no encontrara nada (portada difusa/abstracta): se
        // devuelve vacío y `analyze` decide con el mapa de importancia. Solo un fallo real
        // de la etapa A devuelve nil.
        return VisionData(
            saliency: saliency, regions: regions, confidence: confidence,
            dominantFaceRect: dominantRect, dominantFaceBoxArea: dominantArea
        )
    }

    /// Preserve the coordinate transform already validated by mus on-device:
    /// Vision's heat-map buffer is sampled with the vertical row inversion below.
    /// Do not independently invert the observation boxes.
    private static func heatGrid(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [Float]? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float else { return nil }
        let sourceWidth = CVPixelBufferGetWidth(buffer)
        let sourceHeight = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        var output = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let nx = (Float(x) + 0.5) / Float(width)
                let ny = (Float(y) + 0.5) / Float(height)
                let hx = min(sourceWidth - 1, max(0, Int(nx * Float(sourceWidth))))
                let rawY = min(sourceHeight - 1, max(0, Int(ny * Float(sourceHeight))))
                let hy = sourceHeight - 1 - rawY
                let pointer = base.advanced(by: hy * bytesPerRow + hx * 4)
                    .assumingMemoryBound(to: Float.self)
                output[y * width + x] = pointer.pointee.isFinite ? pointer.pointee : 0
            }
        }
        return output
    }

    private static func normalizeSaliency(_ values: [Float]) -> NormalizedSaliency? {
        let finite = values.filter { $0.isFinite && $0 >= 0 }
        guard finite.count >= 16 else { return nil }
        let sorted = finite.sorted()
        let p50 = sorted[min(sorted.count - 1, Int(Float(sorted.count - 1) * 0.50))]
        let p95 = sorted[min(sorted.count - 1, Int(Float(sorted.count - 1) * 0.95))]
        let spread = max(0, p95 - p50)
        let amplitude = min(1, p95 / 0.22)
        let contrast = min(1, spread / 0.10)
        let strength = amplitude * contrast
        guard p95 >= 0.010, strength >= 0.035 else { return nil }
        let normalized = values.map { value in
            min(1, max(0, (value.isFinite ? value : 0) / max(0.0001, p95)))
        }
        return NormalizedSaliency(values: normalized, strength: strength)
    }

    // MARK: - Importance map

    private static func buildImportanceMap(_ raster: Raster, saliency: [Float]) -> [Float] {
        let width = raster.width
        let height = raster.height
        let luma = raster.luminance
        let mean = luma.reduce(0, +) / Float(max(1, luma.count))
        var edge = [Float](repeating: 0, count: luma.count)
        var contrast = [Float](repeating: 0, count: luma.count)
        for y in 0..<height {
            for x in 0..<width {
                let xm = max(0, x - 1), xp = min(width - 1, x + 1)
                let ym = max(0, y - 1), yp = min(height - 1, y + 1)
                let tl = luma[ym * width + xm], tc = luma[ym * width + x], tr = luma[ym * width + xp]
                let ml = luma[y * width + xm], mr = luma[y * width + xp]
                let bl = luma[yp * width + xm], bc = luma[yp * width + x], br = luma[yp * width + xp]
                let gx = (tr + 2 * mr + br - tl - 2 * ml - bl) * 0.125
                let gy = (bl + 2 * bc + br - tl - 2 * tc - tr) * 0.125
                let index = y * width + x
                edge[index] = sqrt(gx * gx + gy * gy)
                contrast[index] = abs(luma[index] - mean)
            }
        }
        let edgeN = percentileNormalize(edge, percentile: 0.94)
        let contrastN = percentileNormalize(contrast, percentile: 0.95)
        let saturationN = percentileNormalize(raster.saturation, percentile: 0.96)
        var result = [Float](repeating: 0, count: luma.count)
        // La rejilla de búsqueda es lower-left (saliency/regiones Vision), pero el
        // raster CGContext va top-down: el componente raster se muestrea espejado en Y.
        for y in 0..<height {
            let ry = height - 1 - y
            for x in 0..<width {
                let i = y * width + x
                let ri = ry * width + x
                let sal = i < saliency.count ? saliency[i] : 0
                result[i] = 0.42 * sal + 0.31 * edgeN[ri] + 0.16 * contrastN[ri] + 0.11 * saturationN[ri]
            }
        }
        return result
    }

    private static func percentileNormalize(_ input: [Float], percentile: Float) -> [Float] {
        let finite = input.filter { $0.isFinite && $0 > 0 }
        guard !finite.isEmpty else { return [Float](repeating: 0, count: input.count) }
        let sorted = finite.sorted()
        let p = sorted[min(sorted.count - 1, Int(Float(sorted.count - 1) * percentile))]
        guard p > 0.0001 else { return [Float](repeating: 0, count: input.count) }
        return input.map { min(1, max(0, $0 / p)) }
    }

    private static func addRegionPriors(_ regions: [Region], to map: inout [Float], width: Int, height: Int) {
        guard !regions.isEmpty else { return }
        for region in regions {
            let x0 = max(0, min(width - 1, Int(region.rect.minX * CGFloat(width))))
            let x1 = max(x0 + 1, min(width, Int(ceil(region.rect.maxX * CGFloat(width)))))
            let y0 = max(0, min(height - 1, Int(region.rect.minY * CGFloat(height))))
            let y1 = max(y0 + 1, min(height, Int(ceil(region.rect.maxY * CGFloat(height)))))
            let floorValue = min(0.92, 0.34 + 0.075 * region.weight)
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let index = y * width + x
                    map[index] = max(map[index], floorValue)
                }
            }
        }
    }

    private static func smooth(_ input: [Float], width: Int, height: Int) -> [Float] {
        // Separable binomial blur (1,4,6,4,1)/16.
        let kernel: [Float] = [1 / 16, 4 / 16, 6 / 16, 4 / 16, 1 / 16]
        var horizontal = [Float](repeating: 0, count: input.count)
        var output = [Float](repeating: 0, count: input.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum: Float = 0
                for k in -2...2 {
                    let sx = min(width - 1, max(0, x + k))
                    sum += input[y * width + sx] * kernel[k + 2]
                }
                horizontal[y * width + x] = sum
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                var sum: Float = 0
                for k in -2...2 {
                    let sy = min(height - 1, max(0, y + k))
                    sum += horizontal[sy * width + x] * kernel[k + 2]
                }
                output[y * width + x] = sum
            }
        }
        return output
    }

    // MARK: - Joint crop scoring

    private static func summedArea(_ map: [Float], width: Int, height: Int) -> [Float] {
        let stride = width + 1
        var integral = [Float](repeating: 0, count: (width + 1) * (height + 1))
        for y in 0..<height {
            var row: Float = 0
            for x in 0..<width {
                row += map[y * width + x]
                integral[(y + 1) * stride + (x + 1)] = integral[y * stride + (x + 1)] + row
            }
        }
        return integral
    }

    private static func rectSum(_ integral: [Float], stride: Int, x0: Int, y0: Int, x1: Int, y1: Int) -> Float {
        integral[y1 * stride + x1] - integral[y0 * stride + x1] -
            integral[y1 * stride + x0] + integral[y0 * stride + x0]
    }

    private static func regionCoverage(_ region: CGRect, in crop: CGRect) -> CGFloat {
        // Coverage is measured against the complete detected subject/text box.
        let sourceArea = max(0.000001, region.width * region.height)
        let intersection = region.intersection(crop)
        let visible = intersection.isNull ? 0 : max(0, intersection.width) * max(0, intersection.height)
        return min(1, max(0, visible / sourceArea))
    }

    private static func boundaryEnergy(
        _ map: [Float], width: Int, height: Int,
        x: Int, y: Int, windowWidth: Int, windowHeight: Int,
        insideEnergy: Float
    ) -> Float {
        // Perimeter-only work.
        guard insideEnergy > 0 else { return 0 }
        let band = min(2, max(1, min(windowWidth, windowHeight) / 4))
        var boundary: Float = 0
        let xEnd = x + windowWidth
        let yEnd = y + windowHeight
        for yy in y..<min(y + band, yEnd) {
            for xx in x..<xEnd { boundary += map[yy * width + xx] }
        }
        for yy in max(y, yEnd - band)..<yEnd {
            for xx in x..<xEnd { boundary += map[yy * width + xx] }
        }
        let middleStart = min(yEnd, y + band)
        let middleEnd = max(middleStart, yEnd - band)
        if middleStart < middleEnd {
            for yy in middleStart..<middleEnd {
                for xx in x..<min(x + band, xEnd) { boundary += map[yy * width + xx] }
                for xx in max(x, xEnd - band)..<xEnd { boundary += map[yy * width + xx] }
            }
        }
        return min(1, boundary / insideEnergy)
    }

    private static func weightedCentroid(
        _ map: [Float], width: Int, height: Int,
        x0: Int, y0: Int, widthInMap: Int, heightInMap: Int
    ) -> CGPoint {
        var sx: Float = 0, sy: Float = 0, total: Float = 0
        for y in y0..<(y0 + heightInMap) {
            for x in x0..<(x0 + widthInMap) {
                let value = map[y * width + x]
                sx += value * Float(x)
                sy += value * Float(y)
                total += value
            }
        }
        guard total > 0 else {
            return CGPoint(x: CGFloat(x0 + widthInMap / 2), y: CGFloat(y0 + heightInMap / 2))
        }
        return CGPoint(x: CGFloat(sx / total), y: CGFloat(sy / total))
    }
}
