import Darwin
import Foundation
import CoreML
import Observation
import Embeddings

/// Status of the semantic model for the UI (downloading / ready / no network). @MainActor singleton:
/// the loading actors write, SwiftUI reads ("search is by words for now — semantics are downloading").
@MainActor
@Observable
final class EmbeddingStatusStore {
    static let shared = EmbeddingStatusStore()
    enum Status: Equatable { case idle, loading, ready, failed }
    private(set) var status: Status = .idle
    fileprivate func set(_ s: Status) { if status != s { status = s } }
}

/// Process-wide owner of the single shared `multilingual-e5-small` `XLMRoberta.ModelBundle`.
///
/// Previously each `EmbeddingService` (background `VectorBackfill` + foreground `SearchService`)
/// loaded its own `XLMRoberta.ModelBundle`, pinning TWO copies of all 199 CoreML `IOSurfaceStorage`
/// weight tensors (~1.1-1.3 GB of non-purgeable `IOSurface`s, including 2 x 366.3 MB vocabulary
/// tables), and `SearchService` never unloaded its copy.
///
/// `XLMRoberta.ModelBundle` is an immutable `Sendable` value, so foreground search and background
/// indexing safely share one weight bundle through `SharedModelBundlePool` without head-of-line
/// actor serialization, and lease-counted idle eviction releases that single bundle after 60s.
enum E5ModelProvider {
    static let shared = SharedModelBundlePool<XLMRoberta.ModelBundle>(
        retryInterval: .seconds(60),
        idleTTL: .seconds(35),
        onStatusChange: { event in
            let mapped: EmbeddingStatusStore.Status = switch event {
            case .loading: .loading
            case .ready: .ready
            case .failed: .failed
            }
            Task { @MainActor in
                EmbeddingStatusStore.shared.set(mapped)
            }
        },
        onEvict: { reason in
            malloc_zone_pressure_relief(nil, 0)
            Log.app.info("e5: shared model unloaded (\(reason, privacy: .public))")
        },
        loader: {
            do {
                if let base = Self.modelsDirectory() {
                    return try await XLMRoberta.loadModelBundle(
                        from: "intfloat/multilingual-e5-small",
                        downloadBase: base
                    )
                } else {
                    return try await XLMRoberta.loadModelBundle(
                        from: "intfloat/multilingual-e5-small"
                    )
                }
            } catch {
                Log.app.error("e5 load failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    )

    static func modelsDirectory() -> URL? {
        guard let dir = try? ZBSEyeSupport.directory().appendingPathComponent("models", isDirectory: true)
        else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        migrateLegacyCacheIfNeeded(to: dir)
        copyBundledModelIfNeeded(to: dir)
        return dir
    }

    /// The model packaged into the .app (scripts/build-release.sh puts it in Resources/models) → cache.
    /// Closes the last egress: first-run works entirely offline, nothing is downloaded.
    private static func copyBundledModelIfNeeded(to base: URL) {
        let repo = "models/intfloat/multilingual-e5-small"
        let fm = FileManager.default
        let target = base.appendingPathComponent(repo, isDirectory: true)
        guard !fm.fileExists(atPath: target.path),
              let bundled = Bundle.main.resourceURL?.appendingPathComponent(repo, isDirectory: true),
              fm.fileExists(atPath: bundled.path) else { return }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: bundled, to: target)
            Log.app.info("e5: model copied from the app bundle (offline first-run)")
        } catch {
            // don't stay silent: otherwise first-run goes to the network for 300MB while the log says "offline" (a lie)
            Log.app.error("e5: failed to copy the model from the bundle (\(error.localizedDescription)) — will fall back to network")
        }
    }

    /// Previously HubApi downloaded into ~/Documents/huggingface (risk of iCloud-syncing a private model + 300MB
    /// re-download on a base change). We move ONLY OUR model repository once — the shared HF cache may be used by
    /// other apps, so we must not confiscate it wholesale.
    private static func migrateLegacyCacheIfNeeded(to base: URL) {
        let fm = FileManager.default
        let repo = "models/intfloat/multilingual-e5-small"
        let legacy = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/huggingface/\(repo)", isDirectory: true)
        let target = base.appendingPathComponent(repo, isDirectory: true)
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: target.path) else { return }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: legacy, to: target)
    }
}

/// Cross-lingual embeddings via multilingual-e5-small (384-dim) on top of swift-embeddings
/// (Apple MLTensor, no MLX/Python). Weights are shared process-wide via `E5ModelProvider.shared`
/// and automatically evicted on idle so search and background indexing never duplicate ~600MB of
/// CoreML `IOSurface` weights.
actor EmbeddingService: SearchEmbeddingProviding {
    static let shared = EmbeddingService()

    var isReady: Bool {
        get async { await E5ModelProvider.shared.isReadyOrRecoverable }
    }

    var isResident: Bool {
        get async { await E5ModelProvider.shared.isResident }
    }

    /// Release the shared model from RAM when no active embedding lease is running.
    func unload() async {
        await E5ModelProvider.shared.requestUnload()
    }

    /// Embedding of a search query (prefix "query: ").
    nonisolated func embed(query text: String) async -> [Float]? {
        await Self.encodeStatic("query: " + text)
    }

    /// Embedding of indexed content (prefix "passage: ").
    nonisolated func embed(passage text: String) async -> [Float]? {
        await Self.encodeStatic("passage: " + text)
    }

    /// Compatibility: by default content = passage.
    nonisolated func embed(_ text: String) async -> [Float]? {
        await embed(passage: text)
    }

    private static func encodeStatic(_ text: String) async -> [Float]? {
        let t = String(text.prefix(1800)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > "passage: ".count,
              let bundle = await E5ModelProvider.shared.acquire() else { return nil }

        // Fixed-bucket padding ([32, 64, 128, 256, 512]) + masked mean pooling:
        // 1) Avoids compiling and caching 512 separate MPSGraph/E5RT tensor plans.
        // 2) Wraps synchronous tokenization and MLTensor graph construction in `autoreleasepool`
        //    so temporary CoreML/MPS objects drain immediately on cooperative worker threads.
        var realTokenCount = 0
        let summedTensor: MLTensor? = autoreleasepool {
            guard let rawTokens = try? bundle.tokenizer.tokenizeText(
                t,
                maxLength: EmbeddingTokenBucketing.maxTokens
            ),
            let bucketed = EmbeddingTokenBucketing.prepare(
                tokens: rawTokens,
                padTokenID: Int32(bundle.defaultEncodeOptions.padTokenId ?? 1)
            ) else {
                return nil
            }
            realTokenCount = bucketed.realTokenCount
            let shape = [1, bucketed.bucketLength]
            let inputIds = MLTensor(shape: shape, scalars: bucketed.paddedTokens)
            let attentionMask = MLTensor(shape: shape, scalars: bucketed.attentionMask)
            let sequence = bundle.model(
                inputIds: inputIds,
                attentionMask: attentionMask
            ).sequenceOutput
            let masked = sequence * attentionMask.expandingShape(at: 2)
            return masked.sum(alongAxes: 1)
        }
        guard let summedTensor else {
            await E5ModelProvider.shared.release()
            return nil
        }
        let shaped = await summedTensor.shapedArray(of: Float.self)
        let scalars = shaped.scalars
        await E5ModelProvider.shared.release()
        return EmbeddingTokenBucketing.normalizeMeanFromMaskedSum(
            scalars,
            realTokenCount: realTokenCount,
            expectedDim: ZBSEyeDatabase.embeddingDim
        )
    }
}
