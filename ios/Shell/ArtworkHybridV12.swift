// ArtworkHybridV12.swift
// Deterministic, content-aware 3:4 artwork analysis for mus iOS.
// Integrado en §33 (HEAD): ArtworkComposer.smartCrop delega aquí; decisión automática sin preferencia A/B.
// Requires iOS 17+ (Vision, CoreGraphics, CoreVideo).

import Foundation
import CoreGraphics
import CoreVideo
import Vision

/// One analysis for every output of an album cover (JPEG, video, Lock Screen preview).
/// This type deliberately does not use a UI preference to decide whether cropping is safe.
enum ArtworkHybridV12 {
    static let revision = 12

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
            hasTopTextOrFace: Bool = false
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
        }
    }

    private enum RegionKind {
        case face
        case text
        case person
        case salientObject

        var minimumCoverage: CGFloat {
            switch self {
            case .face: return 0.96
            case .text: return 0.94
            case .person: return 0.86
            case .salientObject: return 0.80
            }
        }

        var isCritical: Bool {
            switch self {
            case .face, .text: return true
            case .person, .salientObject: return false
            }
        }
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
    }

    private struct NormalizedSaliency {
        let values: [Float]
        let strength: Float
    }

    private final class DecisionBox: NSObject {
        let value: Decision
        init(_ value: Decision) { self.value = value }
    }

    private static let decisionCache: NSCache<NSString, DecisionBox> = {
        let cache = NSCache<NSString, DecisionBox>()
        cache.countLimit = 96
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    // Avoid duplicate neural inference when JPEG, preview and video request the
    // same cover at almost the same time. NSCache itself remains thread-safe.
    private static let analysisLock = NSLock()

    private static let rgbaInfo = CGBitmapInfo.byteOrder32Big.rawValue |
        CGImageAlphaInfo.premultipliedLast.rawValue
    private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Analyze a cover for a target aspect ratio. If Vision is unavailable, this
    /// intentionally rejects cropping and asks the caller to use the ambient canvas.
    static func analyze(
        _ image: CGImage,
        targetAspect: CGFloat,
        allowVision: Bool = true
    ) -> Decision {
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
                confidence: 0, reason: "background-vision-skipped"
            )
        }

        // Keep the analysis grid geometrically faithful for square, landscape,
        // and portrait source art. Capping only one dimension used to distort
        // very tall scans and shifted the selected crop by a few pixels.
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
                confidence: 0, reason: "raster-unavailable"
            )
        }

        let cacheKey = contentKey(raster, targetAspect: safeAspect)
        if let cached = decisionCache.object(forKey: cacheKey as NSString) {
            return cached.value
        }

        // Vision corre FUERA del lock (una descarga en background ya no bloquea el
        // encuadre de la pista actual); el lock solo protege leer/escribir la caché.
        // Dos hilos pueden analizar la misma portada a la vez (trabajo redundante
        // acotado por la caché, sin serializar portadas distintas).

        guard let vision = runVision(image, mapWidth: mapWidth, mapHeight: mapHeight) else {
            return Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: 0, reason: "vision-unavailable"
            )
        }

        var importance = buildImportanceMap(raster, saliency: vision.saliency)
        addRegionPriors(vision.regions, to: &importance, width: mapWidth, height: mapHeight)
        importance = smooth(importance, width: mapWidth, height: mapHeight)

        let totalEnergy = importance.reduce(0, +)
        guard totalEnergy.isFinite, totalEnergy > 0.0005 else {
            let rejected = Decision(
                useCrop: false, offX: centered.offX, offY: centered.offY,
                anchorX: 0.5, anchorY: 0.5, zoom: 1,
                confidence: vision.confidence, reason: "low-information-map"
            )
            analysisLock.lock(); decisionCache.setObject(DecisionBox(rejected), forKey: cacheKey as NSString, cost: 128); analysisLock.unlock()
            return rejected
        }

        // Convert the destination aspect into a window on the source-proportional grid.
        // Map pixels are square samples, so this preserves the real source geometry.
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

        let integral = summedArea(importance, width: mapWidth, height: mapHeight)
        let allRegions = vision.regions
        let hasCriticalRegion = allRegions.contains { $0.kind.isCritical }
        var best: (x: Int, y: Int, score: Float, loss: Float, coverage: Float, critical: Float)?

        // Search the complete 2D window. The prior implementation optimized each axis
        // independently, which could combine two individually good cuts into one bad box.
        for y in 0...slackY {
            for x in 0...slackX {
                let retained = rectSum(
                    integral, stride: mapWidth + 1,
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
                for region in allRegions {
                    let coverage = regionCoverage(region.rect, in: cropRect)
                    // Los salientObject son señal blanda: con caras/texto presentes
                    // pesan 0.4 en la puerta de cobertura (no vetan un retrato limpio
                    // por un objeto secundario pegado al borde opuesto).
                    let effW = (region.kind == .salientObject && hasCriticalRegion) ? region.weight * 0.4 : region.weight
                    regionWeight += effW
                    retainedRegionWeight += effW * Float(coverage)
                    if region.kind.isCritical {
                        worstCritical = min(worstCritical, Float(coverage))
                        // A text line wider than the crop is still a critical
                        // miss. Do not call it fully retained just because the
                        // crop rectangle happens to fit inside the OCR box.
                        if coverage < region.kind.minimumCoverage {
                            hardMiss = true
                        }
                    }
                }
                let weightedCoverage = regionWeight > 0
                    ? retainedRegionWeight / regionWeight : 1
                let edge = boundaryEnergy(
                    importance, width: mapWidth, height: mapHeight,
                    x: x, y: y, windowWidth: winWidth, windowHeight: winHeight,
                    insideEnergy: retained
                )
                let dx = slackX > 0
                    ? abs((Float(x) + Float(winWidth) * 0.5) / Float(mapWidth) - 0.5) /
                        max(0.001, Float(slackX) / Float(mapWidth) * 0.5)
                    : 0
                let dy = slackY > 0
                    ? abs((Float(y) + Float(winHeight) * 0.5) / Float(mapHeight) - 0.5) /
                        max(0.001, Float(slackY) / Float(mapHeight) * 0.5)
                    : 0
                let centerPenalty = min(1, dx * dx + dy * dy)
                let regionLoss = 1 - weightedCoverage
                // Prefer a feasible candidate that fully protects every critical
                // face/text region over a slightly better saliency-only score.
                let hardMissPenalty: Float = hardMiss ? 10 : 0
                let score = 0.64 * loss + 0.28 * regionLoss + 0.05 * edge +
                    0.03 * centerPenalty + hardMissPenalty

                if best == nil || score < best!.score {
                    best = (x, y, score, loss, weightedCoverage, worstCritical)
                }
            }
        }

        guard let chosen = best else { return centered }

        let hasCritical = allRegions.contains { $0.kind.isCritical }
        let hasMeaningfulVision = vision.confidence >= 0.08 || !allRegions.isEmpty
        let accepted = hasMeaningfulVision &&
            chosen.loss <= 0.215 &&
            chosen.coverage >= 0.91 &&
            (!hasCritical || chosen.critical >= 0.92)

        // Margen superior libre de regiones criticas (coordenadas Vision: y=1 arriba)
        // para que el canvas ambiental nunca diluya titulos ni caras pegados arriba.
        let criticalTopMaxY = allRegions
            .filter { $0.kind.isCritical && $0.rect.maxY > 0.62 }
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

        guard accepted else {
            let reason = !hasMeaningfulVision ? "weak-vision" :
                chosen.loss > 0.215 ? "saliency-loss" :
                chosen.coverage < 0.91 ? "region-retention" : "critical-region-cut"
            let rejected = Decision(
                useCrop: false,
                offX: centered.offX,
                offY: centered.offY,
                anchorX: 0.5,
                anchorY: 0.5,
                zoom: 1,
                confidence: vision.confidence,
                reason: reason,
                topSafeFadeFrac: topSafeFadeFrac,
                hasTopTextOrFace: hasTopTextOrFace
            )
            analysisLock.lock(); decisionCache.setObject(DecisionBox(rejected), forKey: cacheKey as NSString, cost: 128); analysisLock.unlock()
            return rejected
        }

        let focus = weightedCentroid(
            importance, width: mapWidth, height: mapHeight,
            x0: chosen.x, y0: chosen.y,
            widthInMap: winWidth, heightInMap: winHeight
        )
        let localX = (focus.x - CGFloat(chosen.x)) / CGFloat(winWidth)
        let localY = (focus.y - CGFloat(chosen.y)) / CGFloat(winHeight)
        let result = Decision(
            useCrop: true,
            offX: CGFloat(chosen.x) / CGFloat(mapWidth) * sourceWidth,
            offY: CGFloat(chosen.y) / CGFloat(mapHeight) * sourceHeight,
            anchorX: min(0.82, max(0.18, localX)),
            // The rendering context is bottom-up while the UI anchor is top-down.
            anchorY: min(0.82, max(0.18, 1 - localY)),
            zoom: 1, // Never add a second, unscored zoom after selecting the crop.
            confidence: min(1, max(0, vision.confidence * chosen.coverage * (1 - chosen.loss))),
            reason: "safe-joint-window"
        )
        analysisLock.lock(); decisionCache.setObject(DecisionBox(result), forKey: cacheKey as NSString, cost: 128); analysisLock.unlock()
        return result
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

    private static func contentKey(_ raster: Raster, targetAspect: CGFloat) -> String {
        // Stable FNV-1a over every thumbnail pixel, all RGB channels, dimensions,
        // destination ratio, and algorithm revision. No sparse grayscale collisions.
        var hash: UInt64 = 14_695_981_039_346_656_037
        func feed(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        for byte in raster.rgba { feed(byte) }
        for byte in "|\(raster.width)x\(raster.height)|\(Int((targetAspect * 10_000).rounded()))|v\(revision)".utf8 {
            feed(byte)
        }
        return String(hash, radix: 16)
    }

    // MARK: - Vision

    private static func runVision(_ image: CGImage, mapWidth: Int, mapHeight: Int) -> VisionData? {
        let longest = CGFloat(max(image.width, image.height))
        let source: CGImage
        if longest > 768 {
            let scale = 768 / longest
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
            guard let downsampled = ctx.makeImage() else { return nil }
            source = downsampled
        } else {
            source = image
        }

        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        attention.revision = VNGenerateAttentionBasedSaliencyImageRequestRevision1
        let objectness = VNGenerateObjectnessBasedSaliencyImageRequest()
        objectness.revision = VNGenerateObjectnessBasedSaliencyImageRequestRevision1
        let face = VNDetectFaceRectanglesRequest()
        if let supported = VNDetectFaceRectanglesRequest.supportedRevisions.max() {
            face.revision = supported
        }
        let person = VNDetectHumanRectanglesRequest()
        person.revision = VNDetectHumanRectanglesRequestRevision2
        let text = VNRecognizeTextRequest()
        text.revision = VNRecognizeTextRequestRevision3
        text.recognitionLevel = .fast // §31: solo importan las cajas; .accurate era el cuello de botella
        text.usesLanguageCorrection = false
        text.minimumTextHeight = 0.018

        let handler = VNImageRequestHandler(cgImage: source, orientation: .up, options: [:])
        // Grupo principal en un perform; el OCR (el paso más frágil) aparte:
        // si lanza, no se pierden saliency/caras/personas ya detectadas.
        do {
            try handler.perform([attention, objectness, face, person])
        } catch {
            return nil
        }
        try? handler.perform([text])

        let attentionMap = (attention.results?.first as? VNSaliencyImageObservation)
            .flatMap { heatGrid($0.pixelBuffer, width: mapWidth, height: mapHeight) }
        let objectMap = (objectness.results?.first as? VNSaliencyImageObservation)
            .flatMap { heatGrid($0.pixelBuffer, width: mapWidth, height: mapHeight) }
        let normalizedAttention = attentionMap.flatMap(normalizeSaliency)
        let normalizedObjects = objectMap.flatMap(normalizeSaliency)

        let count = mapWidth * mapHeight
        var saliency = [Float](repeating: 0, count: count)
        switch (normalizedAttention, normalizedObjects) {
        case let (a?, o?):
            for i in 0..<count { saliency[i] = 0.68 * a.values[i] + 0.32 * o.values[i] }
        case let (a?, nil): saliency = a.values
        case let (nil, o?): saliency = o.values
        case (nil, nil): break // face / OCR / person boxes can still guide a safe crop
        }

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

        for observation in face.results ?? [] where observation.confidence >= 0.40 {
            let box = observation.boundingBox
            addRegion(
                expanded(box, x: 0.20, y: 0.24),
                kind: .face,
                weight: 5.0 * max(0.65, observation.confidence),
                confidence: observation.confidence
            )
        }
        for observation in text.results ?? [] {
            guard let candidate = try? observation.topCandidates(1).first,
                  candidate.confidence >= 0.30 else { continue }
            addRegion(
                expanded(observation.boundingBox, x: 0.08, y: 0.12),
                kind: .text,
                weight: 4.4 * max(0.55, Float(candidate.confidence)),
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

        // Confidence reflects signal strength before normalization. Using the
        // normalized map's maximum (almost always 1.0) made weak/noisy heatmaps
        // look certain and caused unsafe crops to pass the first gate.
        let attentionStrength = normalizedAttention?.strength ?? 0
        let objectStrength = normalizedObjects?.strength ?? 0
        let regionConfidence = regions.map { $0.confidence }.max() ?? 0
        let confidence = min(1, max(max(attentionStrength, objectStrength), regionConfidence * 0.90))
        guard confidence >= 0.045 || !regions.isEmpty else { return nil }
        return VisionData(saliency: saliency, regions: regions, confidence: confidence)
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
        // Absolute strength rejects nearly-flat heatmaps; percentile spread
        // rejects maps whose normalization would amplify random low-level noise.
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
        // raster CGContext va top-down: el componente raster se muestrea espejado
        // en Y para que las tres señales compartan índice espacial real.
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
        // Separable binomial blur (1,4,6,4,1)/16; cheaper and less boxy than
        // the previous nested radius-two arithmetic mean.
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
        // Dividing by min(region,crop) falsely returned 100% when a long text
        // region was wider than the crop and the crop only showed its middle.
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
        // Perimeter-only work. Iterating the entire candidate window here would
        // turn the 2D search into hundreds of millions of redundant pixel visits.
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
