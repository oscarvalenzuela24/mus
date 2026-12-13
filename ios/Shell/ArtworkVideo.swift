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
//   art-<hash>_3x4v15a/b.mp4 (720x960, canvas ambiental / recorte seguro)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let ditherTile: CGImage? = {
        let n = 128
        var bytes = [UInt8](repeating: 0, count: n * n)
        var seed: UInt32 = 0x9E3779B9
        for i in 0..<bytes.count {
            seed = seed &* 1664525 &+ 1013904223
            bytes[i] = UInt8(((seed >> 24) & 1) + ((seed >> 25) & 1)) // 0,1,2 (25/50/25 %)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: n,
                       space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()

    private static func addBandDither(_ ctx: CGContext, rect: CGRect) {
        guard let tile = ditherTile, rect.width > 0, rect.height > 0 else { return }
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setBlendMode(.plusLighter)
        ctx.draw(tile, in: CGRect(x: rect.minX, y: rect.minY, width: 128, height: 128), byTiling: true)
        ctx.restoreGState()
    }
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
    static func memoizedLayers(for image: UIImage, size: CGSize, soft: Bool, fullBleed: Bool, hash: String, decision: ArtworkHybridV12.Decision? = nil) -> Layers? {
        let key = "\(hash)|\(Int(size.width))x\(Int(size.height))|\(soft ? "s" : "h")|\(fullBleed ? "b" : "a")|\(decision?.useCrop == true ? "C" : (decision == nil ? "-" : "A"))|\(Int(((decision?.offX ?? 0) / 16).rounded()))x\(Int(((decision?.offY ?? 0) / 16).rounded()))"
        if let hit = layersCache.object(forKey: key as NSString) as? _LayersBox { return hit.v }
        let wasBg = isBackgrounded
        guard let L = layers(for: image, size: size, soft: soft, fullBleed: fullBleed, givenDecision: decision) else { return nil }
        // Sin Vision (background al entrar O al salir): NO memoizar — la
        // entrada envenenaria la regeneracion en primer plano (recorte .nv
        // rehecho devolveria el recorte pobre cacheado). Solo layersCache
        // (NSCache con countLimit): nada de retener capas 720x960 a mano.
        let degraded = ProcessInfo.processInfo.thermalState != .nominal || ProcessInfo.processInfo.isLowPowerModeEnabled
        if !wasBg && !isBackgrounded && !degraded && decision?.provisional != true {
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



    /// Normalizada para decidir (misma que usa layers): expuesta para que
    /// LocalPlayer resuelva el nombre de fichero sin recomponer.
    static func normalizedForDecision(_ image: UIImage) -> CGImage? { normalized(image) }

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1
        let srcAI = image.cgImage?.alphaInfo
        f.opaque = !(srcAI == .premultipliedLast || srcAI == .premultipliedFirst || srcAI == .last || srcAI == .first) // con alfa: no componer sobre negro
        var size = image.size
        let longest = max(size.width, size.height)
        if longest > 2048 {
            let sc = 2048 / longest
            size = CGSize(width: (size.width * sc).rounded(), height: (size.height * sc).rounded())
        }
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in ctx.cgContext.interpolationQuality = .high; image.draw(in: CGRect(origin: .zero, size: size)) }.cgImage.map { ArtworkHybridV12.trimmedContent($0) }
    }

    /// Decisión v12 única y automática por portada: hay crop 3:4 solo si la
    /// ventana conjunta conserva caras/texto/objetos (ArtworkHybridV12).
    /// `preferFull` se conserva por compatibilidad de llamadas pero ya no
    /// autoriza ni fuerza ningún recorte (sin selector A/B).
    static func resolvedDecision(cg: CGImage, preferFull: Bool, shouldCancel: (() -> Bool)? = nil) -> ArtworkHybridV12.Decision {
        _ = preferFull
        if isBackgrounded {
            return ArtworkHybridV12.Decision(useCrop: false, offX: 0, offY: 0, anchorX: 0.5, anchorY: 0.5, zoom: 1, confidence: 0, reason: "background", provisional: true)
        }
        return ArtworkHybridV12.analyze(cg, targetAspect: 0.75, allowVision: true, shouldCancel: shouldCancel)
    }

    static func resolvedFullBleed(cg: CGImage, preferFull: Bool, debugLog: ((String) -> Void)? = nil) -> Bool {
        let d = resolvedDecision(cg: cg, preferFull: preferFull)
        debugLog?("smart15 crop=\(d.useCrop) conf=\(String(format: "%.2f", d.confidence)) reason=\(d.reason)\(d.provisional ? " provisional" : "") \(d.stats)")
        return d.useCrop
    }

    static func layers(for image: UIImage, size: CGSize, soft: Bool = true, fullBleed: Bool = false, givenDecision: ArtworkHybridV12.Decision? = nil) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion extendida horneada una sola vez (dos
        // variantes de suavidad para el respiro lento); el album no se mueve.
        // `soft: false` omite la segunda variante: la preview solo usa la primera.
        guard let cg = normalized(image) else { return nil }
        if size.height > size.width {
            // Una sola decisión para este lienzo (antes: resolvedFullBleed + smartCrop
            // analizaban dos veces). Sin crop seguro -> canvas ambiental íntegro.
            let decision = givenDecision ?? ArtworkHybridV12.analyze(cg, targetAspect: size.width / size.height, allowVision: !isBackgrounded)
            if fullBleed && isBackgrounded && !decision.useCrop { return nil } // no corromper el _12b con ambiental
            if decision.useCrop, let fb = aspectFill(cg, size: size, offX: decision.offX, offY: decision.offY) {
                return Layers(cover: fb, ext: fb, extSoft: nil, fullBleed: true, anchorX: decision.anchorX, anchorY: decision.anchorY, zoomFactor: decision.zoom)
            }
            guard let pair = unifiedTall(
                cg, size: size, soft: soft,
                topSafeFadeFrac: decision.topSafeFadeFrac,
                hasTopCritical: decision.hasTopTextOrFace
            ) ?? ambientTall(cg, size: size, soft: soft) else { return nil }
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
        var topEdgeFrac = 0.0
        if let tc = CGContext(data: nil, width: W, height: coverH, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo), let td = tc.data {
            tc.interpolationQuality = .high
            tc.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: coverH))
            let tp = td.bindMemory(to: UInt8.self, capacity: W * coverH * 4)
            let rows12 = max(2, Int(Double(coverH) * 0.12))
            var eng = 0.0, edges = 0, cnt = 0
            for yy in 0..<min(rows12, coverH) { for xx in 0..<(W - 1) {
                let i0 = yy * W * 4 + xx * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(tp[i0 + 2]) + 0.587 * Double(tp[i0 + 1]) + 0.114 * Double(tp[i0])
                let l1 = 0.299 * Double(tp[i1 + 2]) + 0.587 * Double(tp[i1 + 1]) + 0.114 * Double(tp[i1])
                let d = abs(l1 - l0)
                eng += d
                if d > 22 { edges += 1 }
                cnt += 1
            } }
            if cnt > 0 {
                topDetail = eng / Double(cnt)
                topEdgeFrac = Double(edges) / Double(cnt)
            }
        }
        let hasTopDetailA = topEdgeFrac > 0.025 || topDetail > 12.0
        let fhEff = min(coverH, hasTopDetailA ? 12 : fh)
        let seamRowsEff = hasTopDetailA ? max(1, Int(Double(coverH) * 0.015)) : max(1, Int(Double(coverH) * 0.04))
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
            // Recorte geométrico de la zona del reloj (el buffer CGContext va top-down:
            // leer H-topBand..<H medía el borde INFERIOR de la portada, anotado §32).
            if let snap = ctx.makeImage(),
               let strip = snap.cropping(to: CGRect(x: 0, y: 0, width: W, height: topBand)),
               let provider = strip.dataProvider,
               let sd = provider.data,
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
                ctx.saveGState(); ctx.clip(to: CGRect(x: 0, y: seamY, width: W, height: bandH), mask: mTopBand)
                ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: seamY, width: W, height: bandH))
                ctx.restoreGState()
            }
        }
        guard let img = ctx.makeImage() else { return nil }
        return (img, nil)
    }

    private static func unifiedTall(
        _ cg: CGImage,
        size: CGSize,
        soft: Bool,
        neutral: Bool = false,
        topSafeFadeFrac: CGFloat = 0.32,
        hasTopCritical: Bool = false
    ) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width.rounded()), H = Int(size.height.rounded())
        guard W > 2, H > 2 else { return nil }
        let coverH = Int((CGFloat(cg.height) * CGFloat(W) / CGFloat(max(1, cg.width))).rounded())
        guard coverH >= 2 else { return nil }
        let bot = 8
        let bandH = H - coverH - bot
        let ciCtx = isBackgrounded ? ciSoft : ci

        // Portada casi tan alta como el lienzo: sin banda útil. Portada íntegra (centrada,
        // sin tocar) sobre fondo difuminado. Igual que v12.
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
            return (canvas, nil)
        }

        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb, bitmapInfo: bitmapInfo),
              let rawBase = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let coverRect = CGRect(x: 0, y: bot, width: W, height: coverH)

        // 1) Franja inferior (bot px): reflejo del borde inferior de la portada.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: W, height: bot))
        ctx.translateBy(x: 0, y: CGFloat(2 * bot))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: coverRect)
        ctx.restoreGState()

        // 2) La portada, entera, opaca, sin máscara.
        ctx.draw(cg, in: coverRect)

        // 3) Extensión superior generada desde la fila real de la portada.
        let bpr = ctx.bytesPerRow
        let px = rawBase.bindMemory(to: UInt8.self, capacity: bpr * H)
        let seamY = bot + coverH
        let bandTop = H - seamY                       // filas por encima de la portada
        guard bandTop > 0 else {
            guard let flat = ctx.makeImage() else { return nil }
            return (flat, nil)
        }
        let isBGRA = (bitmapInfo & CGBitmapInfo.byteOrderMask.rawValue) == CGBitmapInfo.byteOrder32Little.rawValue
        let chIdx: [Int] = isBGRA ? [2, 1, 0] : [0, 1, 2]   // R, G, B
        let alphaIdx = 3
        let coverTopRow = bandTop                     // fila de memoria (top-down) del borde superior de la portada

        func luma(_ x: Int, _ row: Int) -> Float {
            let o = row * bpr + x * 4
            return 0.299 * Float(px[o + chIdx[0]]) + 0.587 * Float(px[o + chIdx[1]]) + 0.114 * Float(px[o + chIdx[2]])
        }

        // Detalle pegado al borde superior (medido sobre píxeles reales, 15 % superior).
        let rows15 = max(2, min(coverH, Int(Double(coverH) * 0.15)))
        var eng: Float = 0
        var edges = 0, cnt = 0
        for r in 0..<rows15 {
            var x = 0
            while x < W - 2 {
                let d = abs(luma(x + 2, coverTopRow + r) - luma(x, coverTopRow + r))
                eng += d
                if d > 20 { edges += 1 }
                cnt += 1
                x += 2
            }
        }
        let topDetail = cnt > 0 ? Double(eng) / Double(cnt) : 0
        let topEdgeFrac = cnt > 0 ? Double(edges) / Double(cnt) : 0
        let hasTopDetail = hasTopCritical || topEdgeFrac > 0.025 || topDetail > 12.0

        // Filas semilla: la fila superior exacta y el promedio del 6 % superior.
        var seed = [[Float]](repeating: [Float](repeating: 0, count: W), count: 3)
        var seedAvg = [[Float]](repeating: [Float](repeating: 0, count: W), count: 3)
        let avgRows = max(2, min(coverH, Int(Double(coverH) * 0.06)))
        for x in 0..<W {
            for c in 0..<3 {
                seed[c][x] = Float(px[coverTopRow * bpr + x * 4 + chIdx[c]])
                var acc: Float = 0
                for r in 0..<avgRows { acc += Float(px[(coverTopRow + r) * bpr + x * 4 + chIdx[c]]) }
                seedAvg[c][x] = acc / Float(avgRows)
            }
        }

        // Niveles de desenfoque horizontal de la fila exacta y campo lejano.
        let sigmas: [Float] = [0, 2, 5, 11, 22, 44, 88, 160]
        var levels: [[[Float]]] = []
        for s in sigmas {
            if s == 0 { levels.append(seed); continue }
            let r = max(1, Int(s.rounded()))
            levels.append((0..<3).map { boxBlurRow(seed[$0], radius: r) })
        }
        let farRadius = max(12, Int(Double(W) * 0.14 * (hasTopDetail ? Double(max(CGFloat(0.35), 1 - topSafeFadeFrac)) : 1.0))) // detalle medido manda (§67)
        let far: [[Float]] = (0..<3).map { boxBlurRow(seedAvg[$0], radius: farRadius) }
        let cornerSpan = max(4, W / 8)
        var corner = [Float](repeating: 0, count: 3)
        for c in 0..<3 {
            var acc: Float = 0
            for x in 0..<cornerSpan { acc += far[c][x] + far[c][W - 1 - x] }
            corner[c] = acc / Float(cornerSpan * 2)
        }

        func sstep(_ v: Float) -> Float { let u = min(1, max(0, v)); return u * u * (3 - 2 * u) }

        // Clasificación del borde superior → tratamiento:
        //  · plano/rampa (poco detalle): continúa el degradado (pendiente vertical de las filas
        //    superiores, suavizada y con decaimiento) en vez de congelar el color;
        //  · textura fina: el blur crece rápido (el grano no se vuelve barro ni columnas);
        //  · alto contraste (letras, pelo, líneas): se disuelve en pocos píxeles al color medio
        //    local, sin estirar el trazo.
        let smoothTop = topDetail < 5.0 && topEdgeFrac < 0.01
        var slope = [[Float]](repeating: [Float](repeating: 0, count: W), count: 3)
        if smoothTop, coverH >= 12 {
            for c in 0..<3 {
                var raw = [Float](repeating: 0, count: W)
                for x in 0..<W {
                    var a: Float = 0, b: Float = 0
                    for r in 0..<3 { a += Float(px[(coverTopRow + r) * bpr + x * 4 + chIdx[c]]) }
                    for r in 8..<11 { b += Float(px[(coverTopRow + r) * bpr + x * 4 + chIdx[c]]) }
                    raw[x] = ((a - b) / 3) / 8            // niveles por píxel hacia fuera
                }
                slope[c] = boxBlurRow(raw, radius: max(4, W / 24)).map { max(-1.2, min(1.2, $0)) }
            }
        }
        // Portada gráfica (fondo de color + letras/figuras que tocan el borde, p. ej. STARBOY):
        // el destino de la extensión es el COLOR DE FONDO, la moda (histograma 16³) de la portada
        // completa, no la media de la fila (rojo+blanco = rosa) ni el color de cada columna
        // (arrastraría las letras hacia arriba). Debe aparecer también en la fila superior.
        var histogram = [Int](repeating: 0, count: 4096)
        var sampled = 0
        var yy = 0
        while yy < coverH {
            let rowBase = (coverTopRow + yy) * bpr
            var xx = 0
            while xx < W {
                let o = rowBase + xx * 4
                let key = (Int(px[o + chIdx[0]]) >> 4) * 256 + (Int(px[o + chIdx[1]]) >> 4) * 16 + (Int(px[o + chIdx[2]]) >> 4)
                histogram[key] += 1
                sampled += 1
                xx += 6
            }
            yy += 6
        }
        var modeKey = 0, modeCount = 0
        for k in 0..<4096 where histogram[k] > modeCount { modeCount = histogram[k]; modeKey = k }
        let bgShare = sampled > 0 ? Float(modeCount) / Float(sampled) : 0
        var bgColor = [Float](repeating: 0, count: 3)
        var bgN: Float = 0
        var topHits = 0
        yy = 0
        while yy < coverH {
            let rowBase = (coverTopRow + yy) * bpr
            var xx = 0
            while xx < W {
                let o = rowBase + xx * 4
                let key = (Int(px[o + chIdx[0]]) >> 4) * 256 + (Int(px[o + chIdx[1]]) >> 4) * 16 + (Int(px[o + chIdx[2]]) >> 4)
                if key == modeKey {
                    for c in 0..<3 { bgColor[c] += Float(px[o + chIdx[c]]) }
                    bgN += 1
                }
                xx += 6
            }
            yy += 6
        }
        if bgN > 0 { for c in 0..<3 { bgColor[c] /= bgN } }
        for x in 0..<W {
            let o = coverTopRow * bpr + x * 4
            let key = (Int(px[o + chIdx[0]]) >> 4) * 256 + (Int(px[o + chIdx[1]]) >> 4) * 16 + (Int(px[o + chIdx[2]]) >> 4)
            if key == modeKey { topHits += 1 }
        }
        let graphicTop = hasTopDetail && !smoothTop && bgShare >= 0.35 && Float(topHits) / Float(W) >= 0.03

        var useSlope = false
        for c in 0..<3 { for x in 0..<W where abs(slope[c][x]) > 0.02 { useSlope = true; break } }

        let growth: Float = hasTopDetail ? 3.2 : 1.3       // σ del blur por px de distancia
        let farD = Float(min(bandTop, hasTopDetail ? 90 : 150))
        let washMax: Float = hasTopDetail ? 0.55 : 0.30

        // Color (sin oscurecer) de la fila a distancia d de la costura.
        func composeRow(_ d: Int) -> [[Float]] {
            let s = Float(d) * growth
            var k = 1
            while k < sigmas.count - 1, sigmas[k] < s { k += 1 }
            let sA = sigmas[k - 1], sB = sigmas[k]
            let t = min(1, max(0, (s - sA) / (sB - sA)))
            let wFar = sstep(Float(d) / max(1, farD))
            let u = Float(d) / Float(max(1, bandTop - 1))
            if graphicTop {
                // Disolver en ~12 px al color de fondo; sin far, sin esquinas, sin pendiente.
                let wBg = sstep(Float(d) / 12)
                var g = [[Float]](repeating: [Float](repeating: 0, count: W), count: 3)
                for c in 0..<3 {
                    let a = levels[k - 1][c], b = levels[k][c]
                    for x in 0..<W {
                        let r = a[x] + (b[x] - a[x]) * t
                        g[c][x] = r + (bgColor[c] - r) * wBg
                    }
                }
                return g
            }
            let wash = washMax * sstep((u - 0.25) / 0.75)
            let wMean: Float = hasTopDetail ? sstep(Float(d) / 14) : 0
            let slopeOffset: Float = 40 * (1 - exp(-Float(d) / 40)) * (1 - 0.6 * wash)
            var out = [[Float]](repeating: [Float](repeating: 0, count: W), count: 3)
            for c in 0..<3 {
                let a = levels[k - 1][c], b = levels[k][c], f = far[c], m = levels[5][c]
                for x in 0..<W {
                    var row = a[x] + (b[x] - a[x]) * t
                    if wMean > 0 { row += (m[x] - row) * wMean }
                    let base = row + (f[x] - row) * wFar
                    var v = base + (corner[c] - base) * wash
                    if useSlope { v += slope[c][x] * slopeOffset }
                    out[c][x] = v
                }
            }
            return out
        }

        // Luminancia media de la zona del reloj (tercio superior de la extensión).
        var alphaT: Float = 0
        do {
            var lAcc: Float = 0
            var lN = 0
            let startD = (bandTop * 2) / 3
            var d = startD
            while d < bandTop {
                let row = composeRow(d)
                var x = 0
                while x < W {
                    lAcc += 0.299 * row[0][x] + 0.587 * row[1][x] + 0.114 * row[2][x]
                    lN += 1
                    x += 4
                }
                d += max(1, bandTop / 8)
            }
            let Lb = lN > 0 ? lAcc / Float(lN) : 110
            alphaT = max(0, min(0.75, 1 - 42 / max(Lb, 1)))
            if neutral { alphaT = min(alphaT, 0.4) }
        }

        // Dither triangular (±1 nivel) determinista, igual para los tres canales.
        func noise(_ x: Int, _ y: Int) -> Float {
            var h = UInt32(truncatingIfNeeded: x) &* 374761393 &+ UInt32(truncatingIfNeeded: y) &* 668265263
            h = (h ^ (h >> 13)) &* 1274126177
            h ^= h >> 16
            let a = Float(h & 0xFFFF) / 65535
            let b = Float((h >> 16) & 0xFFFF) / 65535
            return a + b - 1
        }

        for d in 0..<bandTop {
            let row = composeRow(d)
            let u = Float(d) / Float(max(1, bandTop - 1))
            // Oscurecido: 0 en la costura → alphaT arriba (stops 0 / 0.35→45 % / 1).
            let dark: Float = u <= 0.35
                ? alphaT * 0.45 * (u / 0.35)
                : alphaT * (0.45 + 0.55 * ((u - 0.35) / 0.65))
            let keep = 1 - dark
            let memRow = bandTop - 1 - d
            for x in 0..<W {
                // d == 0 es la fila real de la portada: sin dither (costura idéntica, ±0).
                let n: Float = d == 0 ? 0 : noise(x, d)
                let o = memRow * bpr + x * 4
                for c in 0..<3 {
                    let v = (row[c][x] * keep + n).rounded()
                    px[o + chIdx[c]] = UInt8(max(0, min(255, v)))
                }
                px[o + alphaIdx] = 255
            }
        }

        guard let img = ctx.makeImage() else { return nil }
        return (img, nil)
    }

    /// Box-blur de 3 pasadas (≈ gaussiano de σ ≈ radius) sobre una fila, con borde replicado.
    private static func boxBlurRow(_ input: [Float], radius r: Int) -> [Float] {
        guard r > 0, input.count > 1 else { return input }
        let n = input.count
        var src = input
        var out = input
        let inv = 1 / Float(2 * r + 1)
        var prefix = [Float](repeating: 0, count: n + 2 * r + 1)
        for _ in 0..<3 {
            for i in 0..<(n + 2 * r) {
                let idx = min(n - 1, max(0, i - r))
                prefix[i + 1] = prefix[i] + src[idx]
            }
            for i in 0..<n { out[i] = (prefix[i + 2 * r + 1] - prefix[i]) * inv }
            src = out
        }
        return out
    }

    private static func aspectFill(_ cg: CGImage, size: CGSize, offX: CGFloat = -1, offY: CGFloat = -1) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let sc = max(size.width / CGFloat(max(1, cg.width)), size.height / CGFloat(max(1, cg.height)))
        let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
        let ovX = max(0, w - size.width), ovY = max(0, h - size.height)
        let cx = offX >= 0 ? offX * sc : ovX / 2
        let cy = offY >= 0 ? offY * sc : ovY / 2
        // X e Y simétricos: offX/offY miden el recorte desde la izquierda/abajo
        // (convención del motor Hybrid, origen inferior-izquierdo). El contexto
        // es bottom-up: desplazar la imagen hacia abajo-izquierda recorta la
        // franja de origen deseada. (Antes Y sumaba al revés: invertía el recorte
        // vertical en fuentes más altas que 3:4.)
        ctx.draw(cg, in: CGRect(x: -cx, y: -cy, width: w, height: h))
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
                // Tall estático: un solo dibujo (extSoft ya no existe; mezclar la
                // misma imagen sobre sí misma era coste sin efecto visible).
                ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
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
    static func makeClips(image: UIImage, hash: String, dir: URL, fullBleed: Bool = false, allowBackground: Bool = false, onTallDone: (() -> Void)? = nil) {
        let bgEntry = ArtworkComposer.isBackgrounded
        if bgEntry && !allowBackground { return }
        if bgEntry, FileManager.default.fileExists(atPath: dir.appendingPathComponent("art-\(hash)_3x4v15b.mp4").path) { return } // _b final: no escribir un _a provisional al lado
        // El nombre lo decide la imagen QUE SE GENERA (resuelta), no la preferencia del llamador.
        let dec: ArtworkHybridV12.Decision?
        if let cg0 = ArtworkComposer.normalizedForDecision(image) {
            dec = ArtworkComposer.resolvedDecision(cg: cg0, preferFull: fullBleed)
        } else { dec = nil }
        let resolved = dec?.useCrop ?? fullBleed
        let provisionalDec = dec?.provisional ?? false
        let tallURL = dir.appendingPathComponent("art-\(hash)_3x4v15\(resolved ? "b" : "a").mp4")
        let tallJpegURL = dir.appendingPathComponent("art-\(hash)_tall15\(resolved ? "b" : "a").jpg")
        let tallOk = render(image: image, size: CGSize(width: 720, height: 960), mode: .tall, fullBleed: resolved,
                            allowBackground: allowBackground, out: tallURL, jpegOut: tallJpegURL, decision: dec)
        if tallOk {
            let nvMarker = dir.appendingPathComponent("art-\(hash)_3x4v15a.nv")
            if !resolved && (bgEntry || ArtworkComposer.isBackgrounded || provisionalDec) {
                try? Data().write(to: nvMarker) // _a provisional sin Vision: reevaluar al despertar (§44)
            } else {
                try? FileManager.default.removeItem(at: nvMarker)
                if resolved {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent("art-\(hash)_3x4v15a.mp4"))
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent("art-\(hash)_tall15a.jpg"))
                }
            }
            onTallDone?()
        }
        if ArtworkComposer.isBackgrounded && !allowBackground { return }
        _ = render(image: image, size: CGSize(width: 720, height: 720), mode: .square,
                   allowBackground: allowBackground, out: dir.appendingPathComponent("art-\(hash)_1x1v3.mp4"))
    }

    @discardableResult
    private static func render(image: UIImage, size: CGSize, mode: ArtworkMode, fullBleed: Bool = false,
                               allowBackground: Bool = false, out: URL, jpegOut: URL? = nil, decision: ArtworkHybridV12.Decision? = nil) -> Bool {
        if ArtworkComposer.isBackgrounded && !allowBackground { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) {
            if mode != .tall || jpegOut == nil || fm.fileExists(atPath: jpegOut!.path) { return true }
            // mp4 sí, jpeg no: regenerar solo el JPEG y salir (antes quedaba perdido para siempre)
            if let L = ArtworkComposer.layers(for: image, size: size, soft: mode == .tall, fullBleed: fullBleed, givenDecision: decision),
               let jpegOut, let frame = ArtworkComposer.firstFrame(L, size: size, mode: .tall),
               let data = frame.jpegData(compressionQuality: 0.90) {
                try? data.write(to: jpegOut, options: .atomic)
            }
            return true
        }
        guard let L = ArtworkComposer.layers(for: image, size: size, soft: mode == .tall, fullBleed: fullBleed, givenDecision: decision) else { return false }
        if mode == .tall, let jpegOut, !fm.fileExists(atPath: jpegOut.path),
           let frame = ArtworkComposer.firstFrame(L, size: size, mode: .tall),
           let data = frame.jpegData(compressionQuality: 0.90) {
            try? data.write(to: jpegOut, options: .atomic)
        }
        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp-" + UUID().uuidString + ".mp4")
        try? fm.removeItem(at: tmpOut)
        guard let writer = try? AVAssetWriter(outputURL: tmpOut, fileType: .mp4) else { return false }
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
        guard let pool = adaptor.pixelBufferPool else { writer.cancelWriting(); try? fm.removeItem(at: tmpOut); return false }

        // Tall ESTATICO: se rasteriza UNA vez y se copia a cada buffer (6 fps x 5 s).
        let fps = mode == .tall ? 6 : 12, frames = fps * 5
        var staticFrame: Data?
        var staticBpr = 0
        if mode == .tall {
            let sw = Int(size.width), sh = Int(size.height), sbpr = sw * 4
            var sbuf = [UInt8](repeating: 0, count: sbpr * sh)
            sbuf.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let sctx = CGContext(data: base, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sbpr, space: ArtworkComposer.srgb, bitmapInfo: ArtworkComposer.bitmapInfo) else { return }
                sctx.interpolationQuality = .high
                sctx.draw(L.ext, in: CGRect(x: 0, y: 0, width: sw, height: sh))
                staticFrame = Data(bytes: base, count: sbpr * sh)
                staticBpr = sbpr
            }
        }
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
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { abort = true; break }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            if let sf = staticFrame {
                if let dst = CVPixelBufferGetBaseAddress(buffer) {
                    let dstBpr = CVPixelBufferGetBytesPerRow(buffer)
                    let hh = Int(size.height)
                    sf.withUnsafeBytes { raw in
                        guard let src = raw.baseAddress else { return }
                        if dstBpr == staticBpr {
                            memcpy(dst, src, staticBpr * hh)
                        } else {
                            let copyBpr = min(dstBpr, staticBpr)
                            for row in 0..<hh { memcpy(dst.advanced(by: row * dstBpr), src.advanced(by: row * staticBpr), copyBpr) }
                        }
                    }
                }
            } else {
                guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                          width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                          bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                          space: ArtworkComposer.srgb, bitmapInfo: ArtworkComposer.bitmapInfo) else { abort = true; break }
                ArtworkComposer.draw(L, in: ctx, size: size, phase: Double(f) / Double(frames), mode: mode)
            }
            if adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(fps))) { written += 1 }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { [writer] in
            _ = writer // retenerlo hasta que el sistema confirme el fin
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            writer.cancelWriting()
            if sem.wait(timeout: .now() + 20) == .timedOut { try? fm.removeItem(at: tmpOut); return false }
        }
        if writer.status == .completed && written == frames && !abort {
            do {
                _ = try fm.replaceItemAt(out, withItemAt: tmpOut)
            } catch {
                try? fm.removeItem(at: out)
                try? fm.moveItem(at: tmpOut, to: out)
            }
            return fm.fileExists(atPath: out.path)
        } else {
            try? fm.removeItem(at: tmpOut)
            return false
        }
    }
}
