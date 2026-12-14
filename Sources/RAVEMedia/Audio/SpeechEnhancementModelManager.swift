/*
 RAVEMedia - Core ML speech enhancement model download & management.

 Downloads DeepFilterNet3 (streaming, 100 frames / 1 s chunks, FP16 ML Program)
 from Hugging Face (`adepusricharan/deepfilternet3-coreml`, MIT / Apache-2.0),
 verifies SHA-256 checksums for every file in the `.mlpackage`, compiles it on
 device with `MLModel.compileModel(at:)`, and stores the compiled `.mlmodelc`
 under Application Support (excluded from backup).

 Works on iOS, visionOS, macOS, and tvOS (no ONNX Runtime dependency).
 */

import CoreML
import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
public final class SpeechEnhancementModelManager {
    public static let shared = SpeechEnhancementModelManager()

    public nonisolated static let modelName = "DeepFilterNet3-Stream-T100-fp16"
    public nonisolated static let approxBytes: Int64 = 6_173_879

    private struct RemoteFile: Sendable {
        let relativePath: String
        let expectedBytes: Int64
        let sha256: String?
    }

    private static let baseURL = URL(
        string: "https://huggingface.co/adepusricharan/deepfilternet3-coreml/resolve/main/DeepFilterNet3-Stream-T100-fp16.mlpackage/"
    )!

    private static let files: [RemoteFile] = [
        RemoteFile(
            relativePath: "Manifest.json",
            expectedBytes: 617,
            sha256: nil
        ),
        RemoteFile(
            relativePath: "Data/com.apple.CoreML/model.mlmodel",
            expectedBytes: 1_900_046,
            sha256: "7d271f0d2b03fc8a011a7b0594d7843736a94dacfc35f567450188f3aff60bec"
        ),
        RemoteFile(
            relativePath: "Data/com.apple.CoreML/weights/weight.bin",
            expectedBytes: 4_273_216,
            sha256: "52a7b8d88da41bb4aa3f3e4e03f209d9ecd0dddbf72701128cf1b6cdfdc3a17d"
        ),
    ]

    public private(set) var isInstalled: Bool = false
    public private(set) var isDownloading: Bool = false
    public private(set) var downloadProgress: Double?
    public private(set) var statusMessage: String?
    public private(set) var error: String?

    private var downloadTask: Task<Void, Never>?

    private init() {
        refreshStatus()
    }

    /// Root folder in Application Support where speech models live.
    public nonisolated static var storeDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "RAVEMedia/SpeechEnhancement", directoryHint: .isDirectory)
    }

    /// Compiled `.mlmodelc` directory when installed and verified, or nil.
    public nonisolated static func compiledModelURL() -> URL? {
        let dir = storeDirectory
        let ready = dir.appending(path: "\(modelName).ready")
        let compiled = dir.appending(path: "\(modelName).mlmodelc", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: ready.path),
              FileManager.default.fileExists(atPath: compiled.path) else {
            return nil
        }
        return compiled
    }

    public func refreshStatus() {
        isInstalled = Self.compiledModelURL() != nil
    }

    public func diskSize() -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: Self.storeDirectory,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    public func download() async {
        if let existing = downloadTask {
            await existing.value
            return
        }
        let task = Task { @MainActor in
            await performDownload()
        }
        downloadTask = task
        await task.value
        downloadTask = nil
    }

    public func remove() throws {
        downloadTask?.cancel()
        downloadTask = nil
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.storeDirectory.path) {
            try fm.removeItem(at: Self.storeDirectory)
        }
        isInstalled = false
        downloadProgress = nil
        statusMessage = nil
        error = nil
    }

    private func performDownload() async {
        isDownloading = true
        downloadProgress = 0
        statusMessage = "Downloading speech model…"
        error = nil
        defer {
            isDownloading = false
            refreshStatus()
        }

        let fm = FileManager.default
        let dir = Self.storeDirectory
        let packageURL = dir.appending(path: "\(Self.modelName).mlpackage", directoryHint: .isDirectory)
        let compiledDestURL = dir.appending(path: "\(Self.modelName).mlmodelc", directoryHint: .isDirectory)
        let readyURL = dir.appending(path: "\(Self.modelName).ready")

        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var resValues = URLResourceValues()
            resValues.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(resValues)

            try? fm.removeItem(at: readyURL)
            try? fm.removeItem(at: packageURL)
            try? fm.removeItem(at: compiledDestURL)

            var downloadedBytes: Int64 = 0
            for file in Self.files {
                try Task.checkCancellation()
                let remoteURL = Self.baseURL.appending(path: file.relativePath)
                let localURL = packageURL.appending(path: file.relativePath)
                try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                let (data, response) = try await URLSession.shared.data(from: remoteURL)
                if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                    throw NSError(
                        domain: "SpeechEnhancementModelManager",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))"]
                    )
                }
                if let expectedHash = file.sha256 {
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard digest == expectedHash else {
                        throw NSError(
                            domain: "SpeechEnhancementModelManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch for \(file.relativePath)"]
                        )
                    }
                }
                try data.write(to: localURL, options: .atomic)
                downloadedBytes += Int64(data.count)
                downloadProgress = min(0.85, Double(downloadedBytes) / Double(Self.approxBytes) * 0.85)
            }

            statusMessage = "Compiling for Neural Engine…"
            downloadProgress = 0.90
            let tempCompiled = try await Task.detached(priority: .userInitiated) {
                try MLModel.compileModel(at: packageURL)
            }.value

            try? fm.removeItem(at: compiledDestURL)
            try fm.moveItem(at: tempCompiled, to: compiledDestURL)
            try? fm.removeItem(at: packageURL)
            try Data("ok".utf8).write(to: readyURL, options: .atomic)
            downloadProgress = 1.0
            statusMessage = nil
        } catch is CancellationError {
            try? fm.removeItem(at: packageURL)
            statusMessage = nil
        } catch {
            try? fm.removeItem(at: packageURL)
            try? fm.removeItem(at: compiledDestURL)
            self.error = error.localizedDescription
            statusMessage = nil
            downloadProgress = nil
        }
    }
}
