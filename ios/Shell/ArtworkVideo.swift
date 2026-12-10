import AVFoundation
import UIKit
import Vision

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. Smart Crop Hybrid v12 (motor ArtworkHybridV12):
// una sola decisión automática por portada, sin selector A/B. Si la ventana
// 2D conjunta conserva caras/texto/objetos, lienzo a sangre completa y
// estático. Si no, canvas ambiental de geometría única: fondo y frente
// parten del mismo bitmap escalado (clamp + blur), fundido smoothstep
// largo (~30% del alto) solo en nitidez. Oscurecido
// adaptativo arriba para el reloj. El clip tall es ESTÁTICO (sin Ken Burns
// ni cambios de brillo, decisión de producto): el primer fotograma es el
// lienzo y el bucle no salta. Se genera una vez por portada y se cachea:
//   art-<hash>_1x1v3.mp4   (720x720, zoom suave histórico)
//   art-<hash>_3x4v12a/b.mp4 (720x960, canvas ambiental / recorte seguro)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Layers { let cover: CGImage; let ext: CGImage; let extSoft: CGImage?; let fullBleed: Bool; let anchorX: CGFloat; let anchorY: CGFloat; let zoomFactor: CGFloat }
    /// Memo de Layers por hash+modo+size (JPEG/clip/preview ya no recomponen 3 veces).
    private static let layersCache: NSCache<NSString, AnyObject> = {
        let c = NSCache<NSString, AnyObject>()
        c.countLimit = 8
        c.totalCostLimit = 72 * 1024 * 1024
        return c
    }()
    private static let layersLock = NSLock()
    static func memoizedLayers(for image: UIImage, size: CGSize, soft: Bool, fullBleed: Bool, hash: String) -> Layers? {
        let key = "\(hash)|\(Int(size.width))x\(Int(size.height))|\(soft ? "s" : "h")|\(fullBleed ? "b" : "a")"
        if let hit = layersCache.object(forKey: key as NSString) as? _LayersBox { return hit.v }
        let wasBg = isBackgrounded
        guard let L = layers(for: image, size: size, soft: soft, fullBleed: fullBleed) else { return nil }
        // Sin Vision (background al entrar O al salir): NO memoizar — la
        // entrada envenenaria la regeneracion en primer plano (recorte .nv
        // rehecho devolveria el recorte pobre cacheado). Solo layersCache
        // (NSCache con countLimit): nada de retener capas 720x960 a mano.
        if !wasBg && !isBackgrounded {
            layersLock.lock()
            let cost = max(1, L.ext.bytesPerRow * L.ext.height + L.cover.bytesPerRow * L.cover.height)
            layersCache.setObject(_LayersBox(L), forKey: key as NSString, cost: cost)
            layersLock.unlock()
        }
        return L
    }
    private final class _LayersBox: NSObject { let v: Layers; init(_ v: Layers) { self.v = v } }
    private static let ci = CIContext()
    private static let ciSoft = CIContext(options: [.useSoftwareRenderer: true])
    /// Flag de ciclo de vida para no generar en segundo plano (GPU revocada mataria la app).
    private static let bgLock = NSLock()
    private static var _backgrounded = false
    static var isBackgrounded: Bool { bgLock.lock(); defer { bgLock.unlock() }; return _backgrounded }
    static func setBackgrounded(_ v: Bool) { bgLock.lock(); _backgrounded = v; bgLock.unlock() }
    private static let warmLock = NSLock()
    private static var visionWarmed = false
    /// Precalienta los modelos de Vision una vez (la primera petición de cada
    /// tipo paga la carga del modelo): imagen gris 96x96 en cola utility.
    static func warmUpVision() {
        warmLock.lock(); if visionWarmed { warmLock.unlock(); return }; visionWarmed = true; warmLock.unlock()
        DispatchQueue.global(qos: .utility).async {
            guard let ctx = CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 96 * 4, space: srgb, bitmapInfo: bitmapInfo) else { return }
            ctx.setFillColor(CGColor(gray: 0.5, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
            guard let img = ctx.makeImage() else { return }
            let att = VNGenerateAttentionBasedSaliencyImageRequest()
            att.revision = VNGenerateAttentionBasedSaliencyImageRequestRevision1
            let obj = VNGenerateObjectnessBasedSaliencyImageRequest()
            obj.revision = VNGenerateObjectnessBasedSaliencyImageRequestRevision1
            let face = VNDetectFaceRectanglesRequest()
            if let rev = VNDetectFaceRectanglesRequest.supportedRevisions.max() { face.revision = rev }
            let human = VNDetectHumanRectanglesRequest()
            human.revision = VNDetectHumanRectanglesRequestRevision2
            let textReq = VNRecognizeTextRequest()
            textReq.revision = VNRecognizeTextRequestRevision3
            textReq.recognitionLevel = .fast
            textReq.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: img, orientation: .up, options: [:])
            try? handler.perform([att, obj, face, human])
            try? handler.perform([textReq])
        }
    }
    private static let blurSigmas: [Double] = [28, 40, 56, 72]
    /// Bandas ancladas en px desde la costura (no % de bandH). La sigma mas
    /// fuerte empieza MUCHO antes (160px) para que en 1:1 (bandH=232) el
    /// tope SI se alcance; antes (280px) nunca llegaba en 1:1.
    private static let blurBandsPx: [(CGFloat, CGFloat)] = [(0, 70), (40, 130), (100, 200), (160, 10_000)]

    /// Normalizada para decidir (misma que usa layers): expuesta para que
    /// LocalPlayer resuelva el nombre de fichero sin recomponer.
    static func normalizedForDecision(_ image: UIImage) -> CGImage? { normalized(image) }

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        var size = image.size
        let longest = max(size.width, size.height)
        if longest > 2048 {
            let sc = 2048 / longest
            size = CGSize(width: (size.width * sc).rounded(), height: (size.height * sc).rounded())
        }
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in ctx.cgContext.interpolationQuality = .high; image.draw(in: CGRect(origin: .zero, size: size)) }.cgImage
    }


    /// Decisión v12 única y automática por portada: hay crop 3:4 solo si la
    /// ventana conjunta conserva caras/texto/objetos (ArtworkHybridV12).
    /// `preferFull` se conserva por compatibilidad de llamadas pero ya no
    /// autoriza ni fuerza ningún recorte (sin selector A/B).
    static func resolvedFullBleed(cg: CGImage, preferFull: Bool, debugLog: ((String) -> Void)? = nil) -> Bool {
        _ = preferFull
        if isBackgrounded {
            debugLog?("smart12 ambient crop=false reason=background")
            return false
        }
        let d = ArtworkHybridV12.analyze(cg, targetAspect: 0.75, allowVision: true)
        debugLog?("smart12 crop=\(d.useCrop) conf=\(String(format: "%.2f", d.confidence)) reason=\(d.reason)")
        return d.useCrop
    }

    static func layers(for image: UIImage, size: CGSize, soft: Bool = true, fullBleed: Bool = false) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion extendida horneada una sola vez (dos
        // variantes de suavidad para el respiro lento); el album no se mueve.
        // `soft: false` omite la segunda variante: la preview solo usa la primera.
        guard let cg = normalized(image) else { return nil }
        if size.height > size.width {
            let useFullBleed = resolvedFullBleed(cg: cg, preferFull: fullBleed)
            if useFullBleed {
                // Modo B inteligente: recorte por importancia; si no hay ventana
                // segura (texto/logos en ambos bordes), cae a la composicion entera.
                let dec = smartCrop(cg, targetAspect: size.width / size.height)
                if dec.useFull, let fb = aspectFill(cg, size: size, offX: dec.offX, offY: dec.offY) {
                    return Layers(cover: fb, ext: fb, extSoft: nil, fullBleed: true, anchorX: dec.ax, anchorY: dec.ay, zoomFactor: dec.zoom)
                }
                let pair = unifiedTall(cg, size: size, soft: soft, neutral: true) ?? ambientTall(cg, size: size, soft: false, neutral: true)
                guard let pair else { return nil }
                return Layers(cover: cg, ext: pair.ext, extSoft: pair.soft, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
            }
            // Sin composicion vertical valida: nil (antes se devolvia la portada cuadrada y se estiraba a 3:4).
            guard let pair = unifiedTall(cg, size: size, soft: soft) ?? ambientTall(cg, size: size, soft: soft) else { return nil }
            return Layers(cover: cg, ext: pair.ext, extSoft: pair.soft, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
        }
        return Layers(cover: cg, ext: cg, extSoft: nil, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
    }

    /// Mascara vertical con stops arbitrarios (0=abajo ... 1=arriba).
    private static func vMask(_ w: Int, _ h: Int, stops: [(CGFloat, CGFloat)]) -> CGImage? {
        guard let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        var comps: [CGFloat] = [], locs: [CGFloat] = []
        for (p, v) in stops { comps += [v, 1]; locs.append(p) }
        guard let grad = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(), colorComponents: comps, locations: locs, count: stops.count) else { return nil }
        g.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: CGFloat(h)), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        return g.makeImage()
    }

    /// Extension AMBIENTE (modo A nuevo): fondo 2D suave (portada a 1/4 +
    /// blur fuerte) + campo de costura (promedio del 4% superior con paso
    /// bajo horizontal) y la PORTADA con su propia mascara suave de 36px
    /// (se disuelve ella, no se le superpone nada: sin linea ni reflejo).
    private static func ambientTall(_ cg: CGImage, size: CGSize, soft: Bool, neutral: Bool = false) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width), H = Int(size.height)
        let coverW = W
        let coverH = Int((CGFloat(cg.height) * CGFloat(W) / CGFloat(max(1, cg.width))).rounded())
        guard coverH >= 2, coverH < H - 8 else { return nil }
        let bot = 8
        let bandH = H - coverH - bot
        let fh = 36
        let seamY = bot + coverH
        // Detalle pegado al borde superior (letras/pelo): con fh corto y
        // campo desde 1 fila, el campo coincide con la fila real de los
        // glifos y la mascara propia apenas los toca.
        var topDetail = 0.0
        if let tc = CGContext(data: nil, width: W, height: coverH, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo), let td = tc.data {
            tc.interpolationQuality = .high
            tc.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: coverH))
            let tp = td.bindMemory(to: UInt8.self, capacity: W * coverH * 4)
            let rows10 = max(2, Int(Double(coverH) * 0.10))
            var eng = 0.0, cnt = 0
            for yy in 0..<rows10 { for xx in 0..<(W - 1) {
                let i0 = yy * W * 4 + xx * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(tp[i0 + 2]) + 0.587 * Double(tp[i0 + 1]) + 0.114 * Double(tp[i0])
                let l1 = 0.299 * Double(tp[i1 + 2]) + 0.587 * Double(tp[i1 + 1]) + 0.114 * Double(tp[i1])
                eng += abs(l1 - l0); cnt += 1
            } }
            if cnt > 0 { topDetail = eng / Double(cnt) }
        }
        let fhEff = topDetail > 40 ? 12 : fh
        let seamRowsEff = topDetail > 40 ? max(1, Int(Double(coverH) * 0.015)) : max(1, Int(Double(coverH) * 0.04))
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        let ciCtx = isBackgrounded ? ciSoft : ci
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // 1) Fondo 2D: aspect-fill a 1/4 + blur sigma ~36 real a resolucion plena
        let bgSmall = aspectFill(cg, size: CGSize(width: W / 4, height: H / 4)) ?? cg
        if let bgB = ciCtx.createCGImage(CIImage(cgImage: bgSmall).clampedToExtent().applyingGaussianBlur(sigma: 9).cropped(to: CGRect(x: 0, y: 0, width: W / 4, height: H / 4)), from: CGRect(x: 0, y: 0, width: W / 4, height: H / 4), format: .BGRA8, colorSpace: srgb) {
            ctx.draw(bgB, in: CGRect(x: 0, y: 0, width: W, height: H))
        }
        // 2) Campo de costura: fila promedio del 4% superior, blur horizontal,
        //    estirada vertical DILUYENDOSE hacia la media de esquinas del propio
        //    campo con la altura (mata la columna rosa/cromática sin tocar la costura)
        let seamRows = seamRowsEff
        var seamRowStore = [UInt8](repeating: 0, count: W * 4)
        if let sc = CGContext(data: nil, width: W, height: coverH, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo), let sd = sc.data {
            sc.interpolationQuality = .high
            sc.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: coverH))
            let sp = sd.bindMemory(to: UInt8.self, capacity: W * coverH * 4)
            for i in 0..<(W * 4) {
                var sAcc = 0.0
                for r in 0..<seamRows { sAcc += Double(sp[r * W * 4 + i]) }
                seamRowStore[i] = UInt8(max(0, min(255, sAcc / Double(seamRows))))
            }
            if let seamImg = CGContext(data: &seamRowStore, width: W, height: 1, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo)?.makeImage() {
                let smoothRow = ciCtx.createCGImage(CIImage(cgImage: seamImg).clampedToExtent().applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: 24, kCIInputAngleKey: 0]).cropped(to: CGRect(x: 0, y: 0, width: W, height: 1)), from: CGRect(x: 0, y: 0, width: W, height: 1), format: .BGRA8, colorSpace: srgb) ?? seamImg
                // Media de esquinas del propio campo (robusta: mediana de los dos
                // extremos tras el blur horizontal)
                let cornerW = max(8, W / 8)
                var eR = 0.0, eG = 0.0, eB = 0.0, eN = 0
                if let sd2 = smoothRow.dataProvider?.data as CFData?, CFDataGetLength(sd2) >= smoothRow.bytesPerRow * smoothRow.height {
                    let bp2 = CFDataGetBytePtr(sd2)!
                    for xx in 0..<cornerW { for baseX in [0, W - cornerW] {
                        let idx = (baseX + xx) * 4
                        eB += Double(bp2[idx]); eG += Double(bp2[idx + 1]); eR += Double(bp2[idx + 2]); eN += 1
                    } }
                }
                let cornerMean = eN > 0 ? (r: eR / Double(eN), g: eG / Double(eN), b: eB / Double(eN)) : (r: 110.0, g: 110.0, b: 110.0)
                let topH = H - seamY + fhEff
                if topH > 0, let mSeam = vMask(W, topH, stops: [(0, 1), (0.55, 1), (1, 0)]) {
                    // Franja generada fila a fila: campo en la costura -> esquinas arriba
                    var franja = [UInt8](repeating: 0, count: W * topH * 4)
                    if let rd = smoothRow.dataProvider?.data as CFData?, CFDataGetLength(rd) >= smoothRow.bytesPerRow * smoothRow.height {
                        let rp = CFDataGetBytePtr(rd)!
                        for yy in 0..<topH {
                            let t = Double(yy) / Double(max(1, topH - 1)) // 0 abajo (costura) -> 1 arriba
                            let wgt = min(0.85, t * 0.85)
                            for xx in 0..<W {
                                let si = xx * 4
                                let o = (yy * W + xx) * 4
                                franja[o] = UInt8(max(0, min(255, Double(rp[si]) * (1 - wgt) + cornerMean.b * wgt)))
                                franja[o + 1] = UInt8(max(0, min(255, Double(rp[si + 1]) * (1 - wgt) + cornerMean.g * wgt)))
                                franja[o + 2] = UInt8(max(0, min(255, Double(rp[si + 2]) * (1 - wgt) + cornerMean.r * wgt)))
                                franja[o + 3] = rp[si + 3]
                            }
                        }
                        if let franjaImg = CGContext(data: &franja, width: W, height: topH, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo)?.makeImage() {
                            ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: seamY - fhEff, width: W, height: topH), mask: mSeam)
                            ctx.draw(franjaImg, in: CGRect(x: 0, y: seamY - fhEff, width: W, height: topH))
                            ctx.restoreGState()
                        }
                    }
                }
            }
        }
        // 3) Portada con mascara propia: opaca abajo, transparente en sus fhEff px superiores
        let coverHInt = coverH
        if let mCov = vMask(W, coverHInt, stops: [(0, 1), (1 - CGFloat(fhEff) / CGFloat(max(1, coverHInt)), 1), (1, 0)]) {
            ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: bot, width: W, height: coverHInt), mask: mCov)
            ctx.draw(cg, in: CGRect(x: 0, y: bot, width: W, height: coverHInt))
            ctx.restoreGState()
        }
        // 4) Oscurecido adaptativo superior (reloj legible), salvo neutro (fallback B: sin cambios)
        if !neutral {
            let topBand = max(1, bandH / 3)
            var Lb = 110.0
            if let bd = ctx.data as? UnsafeMutableRawPointer {
                let bp = bd.bindMemory(to: UInt8.self, capacity: W * H * 4)
                var sAcc = 0.0, n = 0
                let y0L = max(0, H - topBand)
                for yy in y0L..<H { for xx in Swift.stride(from: 0, to: W, by: 4) {
                    let idx = yy * W * 4 + xx * 4
                    sAcc += 0.299 * Double(bp[idx + 2]) + 0.587 * Double(bp[idx + 1]) + 0.114 * Double(bp[idx]); n += 1
                } }
                if n > 0 { Lb = sAcc / Double(n) }
            }
            let alphaT = CGFloat(max(0, min(0.75, 1 - 42 / max(Lb, 1))))
            if alphaT > 0, let mTopBand = vMask(W, bandH, stops: [(0, 0), (0.35, alphaT * 0.45), (1, alphaT)]) {
                ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: seamY, width: W, height: bandH), mask: mTopBand)
                ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: seamY, width: W, height: bandH))
                ctx.restoreGState()
            }
        }
        guard let img = ctx.makeImage() else { return nil }
        return (img, soft ? img : nil)
    }

    /// Canvas ambiental v12: fondo y frente parten del MISMO bitmap ya
    /// escalado (misma escala y ancla abajo); el fondo es ese bitmap
    /// extendido por clamp + blur a media resolución. El fundido smoothstep
    /// solo cambia nitidez, nunca geometría: sin costura por construcción
    /// (sustituye al fondo aspect-fill torcido de v11, de otra escala).
    private static func unifiedTall(_ cg: CGImage, size: CGSize, soft: Bool, neutral: Bool = false) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width.rounded()), H = Int(size.height.rounded())
        guard W > 2, H > 2 else { return nil }
        let coverH = Int((CGFloat(cg.height) * CGFloat(W) / CGFloat(max(1, cg.width))).rounded())
        guard coverH >= 2 else { return nil }
        let bot = 8
        let bandH = H - coverH - bot
        let ciCtx = isBackgrounded ? ciSoft : ci
        // Fuente ya vertical o banda mínima: jamás recortar el frente a ciegas.
        // Fondo = aspectFill difuminado; frente = arte entero (aspect-fit centrado).
        if bandH < 48 || coverH >= H - bot {
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
            ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
            if let fill = aspectFill(cg, size: size) {
                let blurred = CIImage(cgImage: fill).clampedToExtent().applyingGaussianBlur(sigma: 22).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
                if let bg = ciCtx.createCGImage(blurred, from: CGRect(x: 0, y: 0, width: W, height: H), format: .BGRA8, colorSpace: srgb) {
                    ctx.draw(bg, in: CGRect(x: 0, y: 0, width: W, height: H))
                }
            }
            let fit = min(CGFloat(W) / CGFloat(max(1, cg.width)), CGFloat(H) / CGFloat(max(1, cg.height)))
            let fw = CGFloat(cg.width) * fit, fh = CGFloat(cg.height) * fit
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: (CGFloat(W) - fw) * 0.5, y: (CGFloat(H) - fh) * 0.5, width: fw, height: fh))
            guard let canvas = ctx.makeImage() else { return nil }
            return (canvas, soft ? canvas : nil)
        }
        // Mismo bitmap a media resolución: ancho completo, anclado abajo.
        let W2 = max(2, W / 2), H2 = max(2, H / 2)
        let bottom2 = max(0, Int((CGFloat(bot) * CGFloat(H2) / CGFloat(H)).rounded()))
        let coverH2 = max(2, min(H2 - 1, Int((CGFloat(coverH) * CGFloat(H2) / CGFloat(H)).rounded())))
        guard let coverContext = CGContext(data: nil, width: W2, height: coverH2, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        coverContext.interpolationQuality = .high
        coverContext.draw(cg, in: CGRect(x: 0, y: 0, width: W2, height: coverH2))
        guard let coverSmall = coverContext.makeImage() else { return nil }
        let smallCanvas = CGRect(x: 0, y: 0, width: W2, height: H2)
        let aligned = CIImage(cgImage: coverSmall).transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(bottom2)))
        let ambient = aligned.clampedToExtent().applyingGaussianBlur(sigma: 18).cropped(to: smallCanvas)
        let bgSmall = ciCtx.createCGImage(ambient, from: smallCanvas, format: .BGRA8, colorSpace: srgb)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.draw(bgSmall ?? coverSmall, in: CGRect(x: 0, y: 0, width: W, height: H))
        // Frente nítido con el MISMO encuadre que el fondo; fundido smoothstep
        // largo en su borde superior (se difumina EN el fondo, no sobre otra escala).
        let fadePx = min(280, max(36, Int(Double(coverH) * 0.32)))
        let fadeFrac = CGFloat(fadePx) / CGFloat(max(1, coverH))
        var stops: [(CGFloat, CGFloat)] = [(0, 1), (1 - fadeFrac, 1)]
        for u in [0.25, 0.5, 0.75, 1.0] {
            let sm = u * u * (3 - 2 * u)
            stops.append((1 - fadeFrac + CGFloat(u) * fadeFrac, CGFloat(1 - sm)))
        }
        if let mCov = vMask(W, coverH, stops: stops) {
            ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: bot, width: W, height: coverH), mask: mCov)
            ctx.draw(cg, in: CGRect(x: 0, y: bot, width: W, height: coverH))
            ctx.restoreGState()
        } else {
            ctx.draw(cg, in: CGRect(x: 0, y: bot, width: W, height: coverH))
        }
        // Oscurecido adaptativo superior (reloj legible), salvo neutro. Lb se
        // mide recortando la zona superior ya compuesta (geometría explícita).
        if !neutral, bandH > 0, let snap = ctx.makeImage() {
            let stripH = max(1, H / 3)
            var Lb = 110.0
            if let strip = snap.cropping(to: CGRect(x: 0, y: 0, width: W, height: stripH)),
               let sd = strip.dataProvider?.data as CFData?,
               CFDataGetLength(sd) >= strip.bytesPerRow * strip.height, strip.bytesPerRow >= strip.width * 4 {
                let bp = CFDataGetBytePtr(sd)!
                var sAcc = 0.0, n = 0
                for yy in 0..<strip.height { for xx in Swift.stride(from: 0, to: strip.width, by: 4) {
                    let idx = yy * strip.bytesPerRow + xx * 4
                    sAcc += 0.299 * Double(bp[idx + 2]) + 0.587 * Double(bp[idx + 1]) + 0.114 * Double(bp[idx]); n += 1
                } }
                if n > 0 { Lb = sAcc / Double(n) }
            }
            let alphaT = CGFloat(max(0, min(0.75, 1 - 42 / max(Lb, 1))))
            if alphaT > 0, let mTopBand = vMask(W, bandH, stops: [(0, 0), (0.35, alphaT * 0.45), (1, alphaT)]) {
                ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: bot + coverH, width: W, height: bandH), mask: mTopBand)
                ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: bot + coverH, width: W, height: bandH))
                ctx.restoreGState()
            }
        }
        guard let img = ctx.makeImage() else { return nil }
        return (img, soft ? img : nil)
    }

    /// Máscara vertical lineal: negro abajo (`from`) → blanco arriba (`to`).
    /// Como d=0 es la costura (abajo) y d=1 el extremo lejano (arriba), el
    /// gradiente va de y=h*from a y=h*to: los niveles de desenfoque entran con
    /// la distancia, y la mezcla de paleta solo actúa lejos del álbum.
    private static var maskCache: [String: CGImage] = [:]
    private static let maskLock = NSLock()

    private static func rampMask(width: Int, height: Int, from: CGFloat, to: CGFloat) -> CGImage? {
        let maskKey = "\(width)x\(height)x\(from)x\(to)"
        maskLock.lock(); let maskHit = maskCache[maskKey]; maskLock.unlock()
        if let maskHit { return maskHit }
        let gray = CGColorSpaceCreateDeviceGray()
        guard from < to,
              let m = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let g = CGGradient(colorsSpace: gray,
                                 colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0.156, alpha: 1), CGColor(gray: 0.5, alpha: 1), CGColor(gray: 0.844, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray,
                                 locations: [0, 0.25, 0.5, 0.75, 1]) else { return nil }
        let h = CGFloat(height)
        m.drawLinearGradient(g, start: CGPoint(x: 0, y: h * from), end: CGPoint(x: 0, y: h * to),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        guard let made = m.makeImage() else { return nil }
        maskLock.lock(); maskCache[maskKey] = made; maskLock.unlock()
        return made
    }

    /// Aspect-fill al tamaño dado con recorte desde (offX, offY) en píxeles de
    /// la fuente (modo B). Sin offsets, centrado.
    private static func aspectFill(_ cg: CGImage, size: CGSize, offX: CGFloat = -1, offY: CGFloat = -1) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let sc = max(size.width / CGFloat(max(1, cg.width)), size.height / CGFloat(max(1, cg.height)))
        let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
        let ovX = max(0, w - size.width), ovY = max(0, h - size.height)
        let cx = offX >= 0 ? offX * sc : ovX / 2
        let cy = offY >= 0 ? offY * sc : ovY / 2
        // X: recortar más por la izquierda desplaza la imagen a la izquierda.
        // Y (contexto bottom-up): recortar más por arriba desplaza la imagen abajo.
        ctx.draw(cg, in: CGRect(x: -cx, y: cy + size.height - h, width: w, height: h))
        return ctx.makeImage()
    }


    /// Recorte inteligente v12: delega en ArtworkHybridV12 (evaluación conjunta
    /// de la ventana 2D, cobertura completa por región, saliency con fuerza
    /// absoluta). Fail-closed: sin Vision usable, useFull=false (canvas
    /// ambiental; nunca un crop centrado a ciegas).
    private static func smartCrop(_ cg: CGImage, targetAspect: CGFloat) -> (offX: CGFloat, offY: CGFloat, ax: CGFloat, ay: CGFloat, zoom: CGFloat, useFull: Bool) {
        let d = ArtworkHybridV12.analyze(cg, targetAspect: targetAspect, allowVision: !isBackgrounded)
        return (offX: d.offX, offY: d.offY, ax: d.anchorX, ay: d.anchorY, zoom: d.zoom, useFull: d.useCrop)
    }

    private static func blurred(_ img: CGImage, sigma: Double) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        let b = CIImage(cgImage: img).clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        return ci.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb)
    }

    /// Portada pegada abajo; arriba, los colores siguen en un fade detallado:
    /// promedio por columna de las filas superiores con ventana creciente
    /// (exacto en la costura, disolviéndose lejos), desenfoque progresivo,
    /// mezcla de paleta y oscurecido para el reloj. Sin espejo ni filas estiradas.
    private static func extendedTall(_ cg: CGImage, size: CGSize, soft: Bool, neutral: Bool = false) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width), H = Int(size.height)
        let coverH = Int((CGFloat(cg.height) * size.width / CGFloat(max(1, cg.width))).rounded())
        guard coverH >= 2 else { return nil }
        let _bandHPre = Int(size.height) - coverH - 8
        if _bandHPre < 48 { // sliver: aspect-fill con offset Y por importancia (no centrado ciego)
            let tmpCtx = CGContext(data: nil, width: 96, height: max(16, Int(96.0 * CGFloat(cg.height) / CGFloat(max(1, cg.width)))), bitsPerComponent: 8, bytesPerRow: 96 * 4, space: srgb, bitmapInfo: bitmapInfo)
            if let tctx = tmpCtx, let td = tctx.data {
                tctx.interpolationQuality = .medium
                tctx.draw(cg, in: CGRect(x: 0, y: 0, width: 96, height: tctx.height))
                let tp = td.bindMemory(to: UInt8.self, capacity: 96 * tctx.height * 4)
                var rowImp = [Float](repeating: 0, count: tctx.height)
                for yy in 0..<tctx.height { for xx in 0..<96 {
                    let i = (yy * 96 + xx) * 4
                    let l = (0.299 * Float(tp[i + 2]) + 0.587 * Float(tp[i + 1]) + 0.114 * Float(tp[i])) / 255
                    let xm = max(0, xx - 1), xp = min(95, xx + 1)
                    let g = abs(l - (0.299 * Float(tp[(yy * 96 + xp) * 4 + 2]) + 0.587 * Float(tp[(yy * 96 + xp) * 4 + 1]) + 0.114 * Float(tp[(yy * 96 + xp) * 4])))
                    rowImp[yy] += g * g; _ = xm
                } }
                let visH = min(CGFloat(tctx.height), 96.0 * CGFloat(H) / CGFloat(W))
                var bestY = 0, bestV = Float.greatestFiniteMagnitude
                var pref = [Float](repeating: 0, count: tctx.height + 1)
                for i in 0..<tctx.height { pref[i + 1] = pref[i] + rowImp[i] }
                let win = max(1, Int(visH.rounded()))
                if win < tctx.height {
                    for cand in 0...(tctx.height - win) {
                        let lost = 1 - (pref[cand + win] - pref[cand]) / max(1e-6, pref[tctx.height])
                        if lost < bestV { bestV = lost; bestY = cand }
                    }
                }
                let offY = CGFloat(bestY) / CGFloat(tctx.height) * CGFloat(cg.height)
                if let af = aspectFill(cg, size: CGSize(width: CGFloat(W), height: CGFloat(H)), offY: offY) { return (af, af) }
            }
            return nil
        }
        if coverH >= H - 8 { // con 1..8 px de margen bandH <= 0 y se caia al fallback estirado
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: srgb, bitmapInfo: bitmapInfo) else { return nil }
            ctx.interpolationQuality = .high
            let sc = max(size.width / CGFloat(cg.width), size.height / CGFloat(cg.height))
            let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
            ctx.draw(cg, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
            guard let img = ctx.makeImage() else { return nil }
            return (img, img)
        }
        let bot = 8
        let bandH = H - coverH - bot
        guard bandH > 0 else { return nil }
        let stride = W * 4

        // 1) portada a ancho de lienzo (fila 0 = arriba de la imagen)
        guard let cctx = CGContext(data: nil, width: W, height: coverH, bitsPerComponent: 8, bytesPerRow: stride,
                                   space: srgb, bitmapInfo: bitmapInfo), let cdata = cctx.data else { return nil }
        cctx.interpolationQuality = .high
        cctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: coverH))
        let cp = cdata.bindMemory(to: UInt8.self, capacity: stride * coverH)

        // 2) extension como fade detallado: cada fila destino es el promedio por
        //    columna de las primeras w(k) filas (w crece ~k^2 desde la costura):
        //    el color sigue hacia arriba y el detalle se disuelve sin estirar
        //    filas concretas ni espejar formas. Ventana deslizante: O(W) por fila.
        let L = max(8.0, 0.07 * Double(coverH))
        let topRows = min(coverH, max(2, Int(Double(coverH) * 0.20)))
        // Marco solido superior (letterbox/borde): si las primeras filas son
        // casi uniformes y difieren mucho del contenido al 8% de profundidad,
        // la extension se construye desde el inicio del contenido (y0), no
        // desde el marco. Sin deteccion fiable, y0=0 (como antes).
        func rowLumVar(_ y: Int) -> (mean: Double, varr: Double) {
            var m = 0.0
            for i in Swift.stride(from: 0, to: stride, by: 4) { m += 0.299 * Double(cp[y * stride + i + 2]) + 0.587 * Double(cp[y * stride + i + 1]) + 0.114 * Double(cp[y * stride + i]) }
            m /= Double(max(1, stride / 4))
            var v = 0.0
            for i in Swift.stride(from: 0, to: stride, by: 4) {
                let l = 0.299 * Double(cp[y * stride + i + 2]) + 0.587 * Double(cp[y * stride + i + 1]) + 0.114 * Double(cp[y * stride + i])
                v += (l - m) * (l - m)
            }
            return (m, v / Double(max(1, stride / 4)))
        }
        var frameY0 = 0
        if coverH >= 24 {
            let (m0, v0) = rowLumVar(0)
            let y8d = min(coverH - 1, max(2, Int(Double(coverH) * 0.08)))
            let (m8, _) = rowLumVar(y8d)
            let sd0 = sqrt(max(0, v0))
            if sd0 < 12, abs(m8 - m0) > 30 {
                // Exigir ESCALON entre filas consecutivas (un degradado suave
                // acumula >30 sin saltar y no es un marco).
                var y = 1
                var prevM = m0
                while y < coverH * 15 / 100 {
                    let (my, vy) = rowLumVar(y)
                    if sqrt(max(0, vy)) >= 12 || abs(my - prevM) > 18 { break }
                    prevM = my
                    y += 1
                }
                if y > 1 && y < coverH * 15 / 100 { frameY0 = y }
            }
        }
        var far = [Double](repeating: 0, count: stride)
        let farEnd = min(coverH, frameY0 + topRows)
        let farRows = max(1, farEnd - frameY0)
        for y in frameY0..<farEnd { for i in 0..<stride { far[i] += Double(cp[y * stride + i]) } }
        for i in 0..<stride { far[i] /= Double(farRows) }
        // Levantar el fondo lejano si es casi negro (retratos oscuros): hacia la media de la portada.
        var farLum = 0.0, farCnt = 0
        for i in Swift.stride(from: 0, to: stride, by: 4) { farLum += 0.299 * far[i + 2] + 0.587 * far[i + 1] + 0.114 * far[i]; farCnt += 1 }
        farLum /= Double(max(1, farCnt))
        if farLum < 50 {
            // Levantado continuo hacia la media LOCAL (filas 20-60%), sin salto en el umbral.
            var meanRGB = [Double](repeating: 0, count: 4)
            var mCnt = 0
            let yA = min(coverH - 1, max(frameY0, Int(Double(coverH) * 0.20)))
            let yB = min(coverH - 1, max(yA + 1, Int(Double(coverH) * 0.60)))
            for y in Swift.stride(from: yA, through: yB, by: 4) { for i in 0..<stride { meanRGB[i % 4] += Double(cp[y * stride + i]) }; mCnt += 1 }
            if mCnt > 0 {
                for c in 0..<4 { meanRGB[c] /= Double(mCnt) }
                let alpha = min(0.55, max(0, (50 - farLum) / 50) * 0.55)
                for i in 0..<stride where i % 4 != 3 { far[i] = far[i] * (1 - alpha) + meanRGB[i % 4] * alpha }
            }
        }
        // Tendencia vertical (gradientes suaves sin texto): continuar la
        // pendiente desde la costura con decaimiento en vez de replicar filas.
        var topEdgeEnergy2 = 0.0
        var topEdgeCnt2 = 0
        for y in frameY0..<min(coverH, frameY0 + topRows) {
            for x in 0..<(W - 1) {
                let i0 = y * stride + x * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(cp[i0 + 2]) + 0.587 * Double(cp[i0 + 1]) + 0.114 * Double(cp[i0])
                let l1 = 0.299 * Double(cp[i1 + 2]) + 0.587 * Double(cp[i1 + 1]) + 0.114 * Double(cp[i1])
                topEdgeEnergy2 += abs(l1 - l0); topEdgeCnt2 += 1
            }
        }
        let smoothTop = topEdgeCnt2 > 0 && topEdgeEnergy2 / Double(topEdgeCnt2) <= 16
        var topV = [Double](repeating: 0, count: stride)
        var slopeV = [Double](repeating: 0, count: stride)
        if smoothTop {
            // Pendiente por REGRESION sobre el 10% superior (min. 32 filas) con
            // suavizado horizontal: 2 filas solas amplificaban ruido JPEG.
            let regN = max(32, min(coverH - frameY0, Int(Double(coverH) * 0.10)))
            let y0r = frameY0
            let y1r = min(coverH - 1, frameY0 + regN - 1)
            let ym = Double(y0r + y1r) / 2
            var sxx = 0.0
            for y in y0r...y1r { let d = Double(y) - ym; sxx += d * d }
            var rawSlope = [Double](repeating: 0, count: stride)
            var rawBase = [Double](repeating: 0, count: stride)
            for i in 0..<stride {
                topV[i] = Double(cp[(frameY0) * stride + i])
                var sxy = 0.0, sy = 0.0
                for y in y0r...y1r { let v = Double(cp[y * stride + i]); sy += v; sxy += (Double(y) - ym) * v }
                rawBase[i] = sy / Double(y1r - y0r + 1)
                rawSlope[i] = sxx > 0 ? sxy / sxx : 0
            }
            for x in 0..<W {
                let xm = max(0, x - 1) * 4, xp = min(W - 1, x + 1) * 4, x0 = x * 4
                for c in 0..<3 {
                    let sAvg = (rawSlope[xm + c] + rawSlope[x0 + c] + rawSlope[xp + c]) / 3
                    slopeV[x0 + c] = max(-2, min(2, sAvg))
                }
                slopeV[x0 + 3] = 0
            }
            for i in 0..<stride where i % 4 != 3 {
                // Valor en la costura (y=frameY0) desde la recta de regresion.
                let atSeam = rawBase[i] + slopeV[i] * (Double(frameY0) - ym)
                let asym = atSeam - slopeV[i] * 80.0 * (1.0 - exp(-Double(bandH) / 80.0))
                far[i] = max(0, min(255, asym))
                topV[i] = atSeam
            }
        }
        guard let sctx = CGContext(data: nil, width: W, height: bandH, bitsPerComponent: 8, bytesPerRow: stride,
                                   space: srgb, bitmapInfo: bitmapInfo), let sdata = sctx.data else { return nil }
        let sp = sdata.bindMemory(to: UInt8.self, capacity: stride * bandH)
        let maxW = min(coverH, max(2, Int(Double(coverH) * 0.45)))
        var sums = [Float](repeating: 0, count: stride)
        var curW = 0
        // De la costura hacia arriba: la ventana solo crece (k aumenta con el bucle).
        for y in (0..<bandH).reversed() { // la variable local `stride` sombrea a stride(from:...)
            let k = Double(bandH - 1 - y)                           // distancia a la costura
            let wdt = min(maxW, 1 + Int(k * k / (2 * L)))
            while curW < wdt {
                let rowOff = (frameY0 + curW) * stride
                for i in 0..<stride { sums[i] += Float(cp[rowOff + i]) }
                curW += 1
            }
            let scale = Float(1.0 / Double(wdt))
            let x = min(max((k - 0.8 * L) / (2.2 * L), 0), 1), wf = x * x * (3 - 2 * x)
            let tk = Double(k)
            let trendW: Double = smoothTop ? { let u = min(max((tk - 40) / 120, 0), 1); let s = u * u * (3 - 2 * u); return 1 - s }() : 0
            for i in 0..<stride {
                let avg = Double(sums[i] * scale)
                var v = avg * (1 - wf) + far[i] * wf
                if smoothTop, trendW > 0 {
                    let trendV = topV[i] - slopeV[i] * 80.0 * (1.0 - exp(-tk / 80.0))
                    v = trendV * trendW + v * (1 - trendW)
                }
                sp[y * stride + i] = UInt8(max(0, min(255, v)))
            }
        }
        guard let stretchedRaw = sctx.makeImage() else { return nil }
        var stretched = stretchedRaw
        // Texto arriba (mucha energia de borde horizontal): fundir la extension
        // en horizontal para que el titulo no se duplique en fantasma.
        var edgeEnergy = 0.0
        var edgeCnt = 0
        var hotCnt = 0
        for y in frameY0..<min(coverH, frameY0 + topRows) {
            for x in 0..<(W - 1) {
                let i0 = y * stride + x * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(cp[i0 + 2]) + 0.587 * Double(cp[i0 + 1]) + 0.114 * Double(cp[i0])
                let l1 = 0.299 * Double(cp[i1 + 2]) + 0.587 * Double(cp[i1 + 1]) + 0.114 * Double(cp[i1])
                let d = abs(l1 - l0)
                edgeEnergy += d; edgeCnt += 1
                if d > 40 { hotCnt += 1 }
            }
        }
        // Fraccion caliente (titulo disperso sobre cielo): la media no lo ve.
        let hotFrac = edgeCnt > 0 ? Double(hotCnt) / Double(edgeCnt) : 0
        if hotFrac > 0.02 || (edgeCnt > 0 && edgeEnergy / Double(edgeCnt) > 16) {
            let sw = max(1, W / 4)
            if let sctx2 = CGContext(data: nil, width: sw, height: bandH, bitsPerComponent: 8, bytesPerRow: sw * 4, space: srgb, bitmapInfo: bitmapInfo) {
                sctx2.interpolationQuality = .high
                sctx2.draw(stretchedRaw, in: CGRect(x: 0, y: 0, width: sw, height: bandH))
                if let small = sctx2.makeImage(), let bigCtx = CGContext(data: nil, width: W, height: bandH, bitsPerComponent: 8, bytesPerRow: stride, space: srgb, bitmapInfo: bitmapInfo) {
                    bigCtx.interpolationQuality = .high
                    bigCtx.draw(small, in: CGRect(x: 0, y: 0, width: W, height: bandH))
                    if let smeared = bigCtx.makeImage() { stretched = smeared }
                }
            }
        }

        // 3) dos composiciones: normal y una mas suave (el "respiro" del Lock
        //    cruza entre ambas; la portada es identica en las dos, no se mueve).
        guard let normal = tallComposition(cg, stretched: stretched, sigmas: blurSigmas,
                                           W: W, H: H, coverH: coverH, bot: bot, bandH: bandH, neutral: neutral) else { return nil }
        if !soft { return (normal, nil) }
        // La pluma usa SIEMPRE levels[0] (sigma 10 base): misma imagen en
        // ambas variantes para que el respiro no pulse la portada.
        let softImg = tallComposition(cg, stretched: stretched, sigmas: blurSigmas.map { $0 * 1.6 },
                                      W: W, H: H, coverH: coverH, bot: bot, bandH: bandH, neutral: neutral, featherSigmaBase: true)
        return (normal, softImg)
    }

    /// Compone la portada pegada abajo + extension con los niveles de desenfoque
    /// dados, paleta y sombra. La portada se dibuja igual en ambas variantes.
    private static func tallComposition(_ cg: CGImage, stretched: CGImage, sigmas: [Double],
                                        W: Int, H: Int, coverH: Int, bot: Int, bandH: Int, neutral: Bool = false, featherSigmaBase: Bool = false) -> CGImage? {
        let ciCtx = isBackgrounded ? ciSoft : ci
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let rect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bandH))
        let bandRect = CGRect(x: 0, y: CGFloat(coverH + bot), width: CGFloat(W), height: CGFloat(bandH))
        // Desenfoque HORIZONTAL fuerte previo: las rayas verticales (letras,
        // pelo) vienen de la extension columna a columna; sin esto, las
        // bandas gaussianas (isotropas, sigma 10 cerca de la costura) no las
        // disuelven. Con motion blur horizontal 30px las columnas se funden
        // antes de los niveles y la base ya nace sin rayas.
        let stretchedSmooth: CGImage
        if sigmas.first ?? 0 >= 20, let hzImg = ciCtx.createCGImage(
            CIImage(cgImage: stretched).clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: 30, kCIInputAngleKey: 0])
                .cropped(to: rect),
            from: rect, format: .BGRA8, colorSpace: srgb) {
            stretchedSmooth = hzImg
        } else { stretchedSmooth = stretched }
        let base = CIImage(cgImage: stretchedSmooth)
        var levels: [CGImage] = []
        for sig in sigmas {
            if sig >= 8 {
                // Los desenfoques fuertes a media resolucion: al ampliarlos con
                // interpolacion alta el resultado es el mismo y va mucho mas rapido.
                let hw = max(1, W / 2), hh = max(1, bandH / 2)
                let smallRect = CGRect(x: 0, y: 0, width: hw, height: hh)
                let b = base.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)).clampedToExtent().applyingGaussianBlur(sigma: sig * 0.5).cropped(to: smallRect)
                guard let o = ciCtx.createCGImage(b, from: smallRect, format: .BGRA8, colorSpace: srgb) else { return nil }
                levels.append(o)
            } else {
                let b = base.clampedToExtent().applyingGaussianBlur(sigma: sig).cropped(to: rect)
                guard let o = ciCtx.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb) else { return nil }
                levels.append(o)
            }
        }
        ctx.draw(stretchedSmooth, in: bandRect)
        for (i, lv) in levels.enumerated() {
            let (aPx, bPx) = blurBandsPx[i]
            let a = CGFloat(aPx) / CGFloat(max(1, bandH)), b = min(1, CGFloat(bPx) / CGFloat(max(1, bandH)))
            if b > a, let m = rampMask(width: W, height: bandH, from: a, to: b) {
                ctx.saveGState(); ctx.clip(to: bandRect, mask: m); ctx.draw(lv, in: bandRect); ctx.restoreGState()
            }
        }
        // Funde el tope hacia la MEDIA de las esquinas superiores de la propia
        // extension: sin esto, un circulo brillante en el centro (Adore You)
        // deja una columna de color hasta arriba. La mezcla crece con la
        // altura (mask 0 en la costura -> 1 arriba), nunca toca la costura.
        if !neutral, let mTop = rampMask(width: W, height: bandH, from: 0.55, to: 1) {
            let sd = stretchedSmooth
            if let sdData = sd.dataProvider?.data as CFData?, CFDataGetLength(sdData) >= sd.bytesPerRow * sd.height {
                let bp = CFDataGetBytePtr(sdData)!
                let corner = max(8, sd.width / 8); let rowsC = max(4, sd.height / 8)
                var cr = 0.0, cg2 = 0.0, cb = 0.0, cn = 0
                for yy in 0..<rowsC { for xx in 0..<corner {
                    for baseX in [0, sd.width - corner] {
                        let idx = yy * sd.bytesPerRow + (baseX + xx) * 4
                        cb += Double(bp[idx]); cg2 += Double(bp[idx + 1]); cr += Double(bp[idx + 2]); cn += 1
                    }
                } }
                if cn > 0 {
                    let mc = (r: UInt8(max(0, min(255, cr / Double(cn)))), g: UInt8(max(0, min(255, cg2 / Double(cn)))), b: UInt8(max(0, min(255, cb / Double(cn)))))
                    if let cctx2 = CGContext(data: nil, width: sd.width, height: sd.height, bitsPerComponent: 8, bytesPerRow: sd.width * 4, space: srgb, bitmapInfo: bitmapInfo), let cd2 = cctx2.data {
                        cctx2.setFillColor(red: CGFloat(mc.r) / 255, green: CGFloat(mc.g) / 255, blue: CGFloat(mc.b) / 255, alpha: 1)
                        cctx2.fill(CGRect(x: 0, y: 0, width: sd.width, height: sd.height))
                        let cp2 = cd2.bindMemory(to: UInt8.self, capacity: sd.width * sd.height * 4)
                        let src = bp
                        var out = [UInt8](repeating: 0, count: sd.width * sd.height * 4)
                        let hh = sd.height
                        for yy in 0..<hh {
                            let t = Double(yy) / Double(max(1, hh - 1))
                            let wgt = t < 0.55 ? 0.0 : (t - 0.55) / 0.45
                            let sw = wgt * wgt * (3 - 2 * wgt) * 0.85
                            for xx in 0..<sd.width {
                                let idx = yy * sd.bytesPerRow + xx * 4
                                let o = (yy * sd.width + xx) * 4
                                out[o] = UInt8(max(0, min(255, Double(src[idx]) * (1 - sw) + Double(cp2[idx]) * sw)))
                                out[o + 1] = UInt8(max(0, min(255, Double(src[idx + 1]) * (1 - sw) + Double(cp2[idx + 1]) * sw)))
                                out[o + 2] = UInt8(max(0, min(255, Double(src[idx + 2]) * (1 - sw) + Double(cp2[idx + 2]) * sw)))
                                out[o + 3] = src[idx + 3]
                            }
                        }
                        if let blended = CGContext(data: &out, width: sd.width, height: sd.height, bitsPerComponent: 8, bytesPerRow: sd.width * 4, space: srgb, bitmapInfo: bitmapInfo)?.makeImage() {
                            ctx.saveGState(); ctx.clip(to: bandRect, mask: mTop); ctx.draw(blended, in: bandRect); ctx.restoreGState()
                        }
                    }
                }
            }
        }
        if !neutral {
        // Luminancia de la banda ya construida (cuarto superior): paleta y
        // oscurecido ADAPTATIVOS (en cielo claro el 0.40 fijo dejaba ~3:1).
        var Lb = 110.0
        // Desde `stretched` (sin motion blur, bytesPerRow propio sin padding
        // sorpresa) y comparando contra bytesPerRow*height.
        if let bd = stretched.dataProvider?.data as CFData?, CFDataGetLength(bd) >= stretched.bytesPerRow * stretched.height {
            let bp = CFDataGetBytePtr(bd)!
            let qTop = max(1, stretched.height / 4)
            var s = 0.0, n = 0
            for yy in 0..<qTop { for xx in Swift.stride(from: 0, to: stretched.width, by: 4) {
                let idx = yy * stretched.bytesPerRow + xx * 4
                s += 0.299 * Double(bp[idx + 2]) + 0.587 * Double(bp[idx + 1]) + 0.114 * Double(bp[idx]); n += 1
            } }
            if n > 0 { Lb = s / Double(n) }
        }
        let palAlpha: CGFloat = Lb >= 160 ? 0.08 : Lb >= 90 ? 0.12 : Lb >= 50 ? 0.18 : 0.24
        let alphaT = CGFloat(max(0, min(0.75, 1 - 42 / max(Lb, 1))))
        // paleta global de la portada (miniatura aplastada), calculada con sigma 60
        let pw = max(8, W / 8), ph = max(8, bandH / 8)
        var amb = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: CGFloat(pw) / CGFloat(cg.width),
                                                                         y: CGFloat(ph) / CGFloat(cg.height)))
        amb = amb.clampedToExtent().applyingGaussianBlur(sigma: 7.5).cropped(to: CGRect(x: 0, y: 0, width: pw, height: ph))
        if let ambCG = ciCtx.createCGImage(amb, from: CGRect(x: 0, y: 0, width: pw, height: ph), format: .BGRA8, colorSpace: srgb),
           let m = rampMask(width: W, height: bandH, from: 0, to: 1) {
            ctx.saveGState(); ctx.clip(to: bandRect, mask: m); ctx.setAlpha(palAlpha)
            ctx.draw(ambCG, in: bandRect); ctx.restoreGState()
        }
        // oscurecer hacia arriba (reloj legible): rampa ~t^0.7 con tope adaptativo
        ctx.saveGState(); ctx.clip(to: bandRect)
        if let g = CGGradient(colorsSpace: srgb,
                             colors: [UIColor.black.withAlphaComponent(0).cgColor,
                                      UIColor.black.withAlphaComponent(alphaT * 0.38).cgColor,
                                      UIColor.black.withAlphaComponent(alphaT * 0.62).cgColor,
                                      UIColor.black.withAlphaComponent(alphaT * 0.82).cgColor,
                                      UIColor.black.withAlphaComponent(alphaT).cgColor] as CFArray,
                             locations: [0, 0.25, 0.5, 0.75, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: CGFloat(coverH + bot)), end: CGPoint(x: 0, y: CGFloat(H)), options: [])
        }
        ctx.restoreGState()
        }
        // borde inferior (8 px): media de las ultimas 4 filas si la ultima
        // difiere mucho (marco/esquina): evita la franja solida de 1 fila.
        var botRowY = max(0, cg.height - 1)
        if cg.height >= 4, let probe = cg.cropping(to: CGRect(x: 0, y: cg.height - 4, width: cg.width, height: 4)),
           let pd = probe.dataProvider?.data as CFData?, CFDataGetLength(pd) == probe.width * probe.height * 4 {
            let pp = CFDataGetBytePtr(pd)!
            let rowLum: (Int) -> Double = { r in
                var s = 0.0
                for xx in Swift.stride(from: 0, to: probe.width, by: 8) {
                    let idx = r * probe.bytesPerRow + xx * 4
                    s += 0.299 * Double(pp[idx + 2]) + 0.587 * Double(pp[idx + 1]) + 0.114 * Double(pp[idx])
                }
                return s / Double(max(1, probe.width / 8))
            }
            if abs(rowLum(3) - rowLum(0)) > 25 { botRowY = cg.height - 4 } // la crop abajo usa 1 fila: la de arriba de las 4
        }
        if let last = cg.cropping(to: CGRect(x: 0, y: botRowY, width: cg.width, height: 1)) {
            ctx.draw(last, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bot)))
        }
        ctx.draw(cg, in: CGRect(x: 0, y: CGFloat(bot), width: CGFloat(W), height: CGFloat(coverH)))
        // Pluma (modo A): la extension difuminada se solapa sobre el borde
        // superior de la portada con rampa alfa suave para disolver la costura.
        let featherH = min(bandH, Int(CGFloat(coverH) * 0.12))
        // En la variante soft, la pluma usa el blur BASE (sigma 10): la portada
        // queda identica entre variantes y el respiro no la pulsa.
        var featherImg: CGImage? = levels.first
        if featherSigmaBase, let baseCI = Optional(CIImage(cgImage: stretched)) {
            let b = baseCI.clampedToExtent().applyingGaussianBlur(sigma: 10).cropped(to: rect)
            featherImg = ciCtx.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb)
        }
        if featherH > 2, let fimg = featherImg, let m = rampMask(width: W, height: featherH, from: 0, to: 1) {
            let strip = CGRect(x: 0, y: CGFloat(bot + coverH - featherH), width: CGFloat(W), height: CGFloat(featherH))
            ctx.saveGState(); ctx.clip(to: strip, mask: m)
            let esc = CGFloat(fimg.width) / CGFloat(max(1, W))
            if let stripImg = fimg.cropping(to: CGRect(x: 0, y: CGFloat(bandH - featherH) * esc, width: CGFloat(fimg.width), height: CGFloat(featherH) * esc)) {
                // La tira se dibuja VOLTEADA: la fila pegada a la costura es la
                // ultima de la extension (y=bandH-1 en la fuente), no la
                // primera. Sin voltear, la costura mezcla con la fila que esta
                // featherH px mas arriba y se ve una linea dura.
                ctx.translateBy(x: 0, y: strip.minY + strip.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(stripImg, in: strip)
            }
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }

    private static func fill(_ img: CGImage, _ size: CGSize, zoom: Double) -> CGRect {
        let a = CGFloat(img.width) / CGFloat(max(1, img.height)), t = size.width / size.height
        var w = size.width, h = size.height
        if a > t { w = h * a } else { h = w / a }
        w *= CGFloat(zoom); h *= CGFloat(zoom)
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    static func draw(_ L: Layers, in ctx: CGContext, size: CGSize, phase: Double, mode: ArtworkMode) {
        let e = 0.5 - 0.5 * cos(2 * Double.pi * phase)   // 0→1→0: el bucle cierra sin salto
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        if mode == .tall {
            if L.fullBleed {
                // Modo B estatico: sin zoom ni cruce (sin movimiento ni cambio de brillo).
                ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
            } else {
                // Sin movimiento del album: la extension respira entre dos niveles de
                // suavidad (cruce lento) y el encuadre queda fijo.
                ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
                let a = CGFloat(0.45 * e)
                if a > 0.002, let softImg = L.extSoft {
                    ctx.setAlpha(a)
                    ctx.draw(softImg, in: CGRect(origin: .zero, size: size))
                    ctx.setAlpha(1)
                }
            }
        } else {
            ctx.draw(L.cover, in: fill(L.cover, size, zoom: 1.0 + 0.07 * e))
        }
    }

    /// Primer fotograma (idéntico al clip): sirve de vista previa estática.
    static func firstFrame(_ L: Layers, size: CGSize, mode: ArtworkMode) -> UIImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        draw(L, in: ctx, size: size, phase: 0, mode: mode)
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }

    /// Último recurso para la preview animada: imagen con el ratio del lienzo
    /// destino (nunca la cuadrada original para una variante 3:4).
    static func fillPreview(_ image: UIImage, size: CGSize) -> UIImage {
        if let cg = normalized(image), let f = aspectFill(cg, size: size) { return UIImage(cgImage: f) }
        return image
    }
}

enum ArtworkVideoMaker {
    static func makeClips(image: UIImage, hash: String, dir: URL, fullBleed: Bool = false, onTallDone: (() -> Void)? = nil) {
        if ArtworkComposer.isBackgrounded { return }
        // El nombre lo decide la imagen QUE SE GENERA (resuelta), no la
        // preferencia del llamador: si no, con auto-B el clip se escribe
        // como v8a y los lectores lo buscan como v8b (nunca aparece).
        let resolved: Bool
        if let cg0 = ArtworkComposer.normalizedForDecision(image) {
            resolved = ArtworkComposer.resolvedFullBleed(cg: cg0, preferFull: fullBleed)
        } else { resolved = fullBleed }
        render(image: image, size: CGSize(width: 720, height: 960), mode: .tall, fullBleed: resolved,
               out: dir.appendingPathComponent("art-\(hash)_3x4v12\(resolved ? "b" : "a").mp4"))
        onTallDone?() // el vertical es el que se ve en el Lock: publicar ya, sin esperar al cuadrado
        if ArtworkComposer.isBackgrounded { return }
        render(image: image, size: CGSize(width: 720, height: 720), mode: .square,
               out: dir.appendingPathComponent("art-\(hash)_1x1v3.mp4"))
    }

    private static func render(image: UIImage, size: CGSize, mode: ArtworkMode, fullBleed: Bool = false, out: URL) {
        if ArtworkComposer.isBackgrounded { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) { return }
        guard let L = ArtworkComposer.layers(for: image, size: size, soft: mode == .tall, fullBleed: fullBleed) else { return }
        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp-" + UUID().uuidString + ".mp4")
        try? fm.removeItem(at: tmpOut)
        guard let writer = try? AVAssetWriter(outputURL: tmpOut, fileType: .mp4) else { return }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: mode == .tall ? 5_000_000 : 2_500_000,
                AVVideoMaxKeyFrameIntervalKey: 24,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { writer.cancelWriting(); return }

        let fps = 12, frames = fps * 5 // el respiro es lento: 12 fps sobran y el clip se genera en la mitad de tiempo
        var written = 0, abort = false
        for f in 0..<frames {
            var ticks = 0
            while !input.isReadyForMoreMediaData {
                ticks += 1
                if ticks > 1000 || writer.status != .writing { abort = true; break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if abort { break }
            var pb: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: ArtworkComposer.srgb, bitmapInfo: ArtworkComposer.bitmapInfo) else { break }
            ArtworkComposer.draw(L, in: ctx, size: size, phase: Double(f) / Double(frames), mode: mode)
            if adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(fps))) { written += 1 }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { [writer] in
            _ = writer // retenerlo hasta que el sistema confirme el fin: soltarlo antes puede colgar el pipeline
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            writer.cancelWriting()
            if sem.wait(timeout: .now() + 20) == .timedOut { return }
        }
        if writer.status == .completed && written == frames && !abort {
            try? fm.removeItem(at: out); try? fm.moveItem(at: tmpOut, to: out)
        } else { try? fm.removeItem(at: tmpOut) }
    }
}
