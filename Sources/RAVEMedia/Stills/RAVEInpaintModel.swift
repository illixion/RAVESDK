/*
 RAVEMedia - Inpaint Model

 The learned fill behind AI 3D plates: big-lama (Apache-2.0), 6-bit palettized
 fp16 Core ML, 512×512 window, from `Dadm-n/lama-dilated-coreml`. Downloaded on
 demand from its Hugging Face repo and never re-hosted, like the depth models.

 Measured 2026-12-05 (512 crop; Mac M2 Max, Vision Pro):
   - GPU: Vision Pro load 1.5 s, first crop 3.2 s, then 0.15 s, 391 MB peak.
   - Neural Engine: the first load compiles for 305 s (Mac), 16.7 s afterwards,
     0.65 s a crop and 0.9-1.3 GB. Slower and heavier than the GPU, so it is
     only the battery choice, and only once a warm-up has paid the compile.

 The compiled model is kept in Application Support so neither the Core ML
 compile nor the Neural Engine's specialization is repeated at every launch.
 */

import CoreML
import DebugLog
import Foundation
import RAVEMediaCore
import VergenceApple

public enum RAVEInpaintModel {
    public static let repo = "Dadm-n/lama-dilated-coreml"
    static let files = [
        "Resources/LaMa.mlpackage/Manifest.json",
        "Resources/LaMa.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "Resources/LaMa.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
    ]
    static let weightsBytes: Int64 = 38_000_000

    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InpaintModel", isDirectory: true)
    }
    private static var packageURL: URL { root.appendingPathComponent("LaMa.mlpackage", isDirectory: true) }
    private static var compiledURL: URL { root.appendingPathComponent("LaMa.mlmodelc", isDirectory: true) }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: compiledURL.path) }
    public static var isDownloaded: Bool { FileManager.default.fileExists(atPath: packageURL.path) || isInstalled }

    public static func delete() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removeObject(forKey: warmKey)
    }

    /// Fetches the three files, rebuilds the package, compiles it once into Application Support.
    public static func install(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        if isInstalled { return }
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        let staging = packageURL
        for (index, file) in files.enumerated() {
            let url = URL(string: "https://huggingface.co/\(repo)/resolve/main/\(file)")!
            let downloader = ModelFileDownloader(expectedBytes: file.hasSuffix("weight.bin") ? weightsBytes : 1_000_000) { fraction in
                progress((Double(index) + fraction) / Double(files.count))
            }
            let temp = try await downloader.download(from: url)
            let dest = staging.appendingPathComponent(String(file.dropFirst("Resources/LaMa.mlpackage/".count)))
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: temp, to: dest)
        }
        let compiled = try await MLModel.compileModel(at: staging)
        try? fm.removeItem(at: compiledURL)
        try fm.moveItem(at: compiled, to: compiledURL)
        try? fm.removeItem(at: staging)
        progress(1)
        RAVEMediaLog.stills.info("Inpaint model installed")
    }

    // MARK: Compute choice

    public enum Compute: String, Sendable { case gpu, neuralEngine, classical }

    /// GPU whenever the model is installed, Low Power Mode is off, and there is memory headroom
    /// (Vision Pro: 1.5 s load, 0.15 s/crop, 391 MB peak). The Neural Engine path is never chosen
    /// automatically because its Core ML ANE specialization takes 17–150+ s per load, peaks at
    /// 0.9–1.3 GB, and contends with live video depth / frame interpolation on the ANE.
    @MainActor
    public static func chooseCompute(availableMemoryBytes: Int = RAVEMemoryProbe.availableBytes()) -> Compute {
        guard isInstalled else { return .classical }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return .classical }
        return availableMemoryBytes > 1_500_000_000 ? .gpu : .classical
    }

    // MARK: Neural Engine warm-up

    private static let warmKey = "RAVEInpaintModel.neuralEngineWarmFor"
    private static var osBuild: String { ProcessInfo.processInfo.operatingSystemVersionString }
    public static var isNeuralEngineWarm: Bool { UserDefaults.standard.string(forKey: warmKey) == osBuild }

    /// Retained for source compatibility; GPU is now used directly without ANE pre-compilation.
    public static func warmNeuralEngineIfNeeded() async {}

    private struct ModelBox: @unchecked Sendable {
        let model: MLModel
    }

    /// Idle-released cache so swiping between AI 3D photos reuses the GPU-loaded model without
    /// paying the 1.5 s load cost on every photo, while releasing memory after 30 s idle.
    private actor ModelCache {
        static let shared = ModelCache()
        private var box: ModelBox?
        private var compute: Compute?
        private var generation = 0
        private var releaseTask: Task<Void, Never>?

        func load(_ target: Compute) async throws -> ModelBox {
            generation += 1
            let token = generation
            releaseTask?.cancel()
            defer {
                releaseTask = Task {
                    try? await Task.sleep(for: .seconds(30))
                    self.releaseIfIdle(token)
                }
            }
            if let box, compute == target { return box }
            box = nil
            let configuration = MLModelConfiguration()
            configuration.computeUnits = target == .neuralEngine ? .cpuAndNeuralEngine : .cpuAndGPU
            let loaded = ModelBox(model: try await MLModel.load(contentsOf: compiledURL, configuration: configuration))
            self.box = loaded
            self.compute = target
            return loaded
        }

        private func releaseIfIdle(_ token: Int) {
            guard generation == token, box != nil else { return }
            box = nil
            compute = nil
            RAVEMediaLog.stills.debug("Inpaint model released after idle")
        }
    }

    static func load(_ compute: Compute) async throws -> MLModel {
        try await ModelCache.shared.load(compute).model
    }
}

/// Learned fill: the made-up pixels in 512 px windows, colour from the model and depth from the
/// classical fill (the model paints colour only). Needs the picture at a working size whose made-up
/// pixels fit a few windows.
public struct CoreMLInpaintFiller: PlateFiller {
    let compute: RAVEInpaintModel.Compute
    public init(compute: RAVEInpaintModel.Compute) { self.compute = compute }

    public func fill(_ request: PlateFillRequest) async throws -> PlateFillRequest {
        var result = try await PushPullFiller().fill(request)
        let windows = PlateCropPlanner.windows(fill: request.fill, width: request.width, height: request.height)
        guard !windows.isEmpty else { return result }
        let model = try await RAVEInpaintModel.load(compute)
        let size = 512
        for window in windows {
            let image = try MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float32)
            let mask = try MLMultiArray(shape: [1, 1, NSNumber(value: size), NSNumber(value: size)], dataType: .float32)
            let plane = size * size
            let colour = result.rgba
            let pixels = image.dataPointer.assumingMemoryBound(to: Float.self)
            let holes = mask.dataPointer.assumingMemoryBound(to: Float.self)
            for y in 0..<size {
                let sy = min(window.y + y, request.height - 1)
                for x in 0..<size {
                    let sx = min(window.x + x, request.width - 1)
                    let i = sy * request.width + sx
                    let padded = window.y + y >= request.height || window.x + x >= request.width
                    // Colour from the source; the model zeroes whatever the mask covers.
                    pixels[y * size + x] = Float(colour[i * 4]) / 255
                    pixels[plane + y * size + x] = Float(colour[i * 4 + 1]) / 255
                    pixels[2 * plane + y * size + x] = Float(colour[i * 4 + 2]) / 255
                    holes[y * size + x] = (!padded && request.source[i] == 0) ? 1 : 0
                }
            }
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "image": MLFeatureValue(multiArray: image), "mask": MLFeatureValue(multiArray: mask),
            ])
            let output = try await model.prediction(from: input)
            guard let name = output.featureNames.first, let out = output.featureValue(for: name)?.multiArrayValue else { continue }
            let painted = out.dataPointer.assumingMemoryBound(to: Float.self)
            for y in 0..<size where window.y + y < request.height {
                for x in 0..<size where window.x + x < request.width {
                    let i = (window.y + y) * request.width + window.x + x
                    guard request.fill[i] == 1 else { continue }
                    for c in 0..<3 {
                        let v = painted[c * plane + y * size + x]
                        result.rgba[i * 4 + c] = UInt8(max(0, min(255, v * 255 + 0.5)))
                    }
                }
            }
        }
        return result
    }
}
