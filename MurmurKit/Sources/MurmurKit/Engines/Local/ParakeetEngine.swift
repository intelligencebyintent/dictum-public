@preconcurrency import CoreML
import FluidAudio
import Foundation

/// Local transcription via FluidAudio's Parakeet TDT (CoreML / Apple Silicon).
/// Models auto-download from Hugging Face on first `prepare`.
///
/// An actor: it owns the `AsrManager` and a reusable decoder state. Sync
/// protocol metadata (`id`, etc.) is satisfied by `nonisolated` members and the
/// protocol's default implementations.
public actor ParakeetEngine: TranscriptionEngine {
    public nonisolated let id = TranscriptionEngineID.parakeet

    private let version: AsrModelVersion
    private var manager: AsrManager?

    public init(model: TranscriptionModel) {
        self.version = Self.modelVersion(for: model)
    }

    private static func modelVersion(for model: TranscriptionModel) -> AsrModelVersion {
        switch model.id {
        case "parakeet-tdt-0.6b-v2": return .v2
        default: return .v3
        }
    }

    /// True when the compiled CoreML model files and vocabulary for `model` are
    /// already present on disk, so `prepare` can warm them without network access.
    public static func hasLocalModels(for model: TranscriptionModel) -> Bool {
        AsrModels.modelsExist(at: ModelStorage.parakeetDirectory, version: modelVersion(for: model))
    }

    public func prepare(model: TranscriptionModel, progress: @Sendable @escaping (Double) -> Void) async throws {
        if manager != nil { progress(1); return }

        // Download into Dictum's own Application Support models directory (not
        // FluidAudio's library default) so all on-device models live in one place
        // that uninstall/cleanup can reason about. See `ModelStorage`.
        //
        // On Apple Silicon Macs, placing the conformer encoder on the GPU
        // (`.cpuAndGPU`) is faster to both load and run than ANE while remaining
        // WER-identical; the preprocessor stays on CPU and decoder/joint stay on ANE.
        let models = try await AsrModels.downloadAndLoad(
            to: ModelStorage.parakeetDirectory,
            version: version,
            encoderComputeUnits: .cpuAndGPU,
            progressHandler: { p in progress(min(1, max(0, p.fractionCompleted))) }
        )
        let manager = AsrManager()
        try await manager.loadModels(models)

        // Warm up CoreML/Metal pipelines with a short silent pass (0.5 s — above
        // the 300 ms minimum, below the 2 s recovery threshold) so the very first
        // real dictation hits warm kernels.
        if var warmState = try? TdtDecoderState() {
            let silence = [Float](repeating: 0, count: 8_000)
            _ = try? await manager.transcribe(silence, decoderState: &warmState, language: nil)
        }

        self.manager = manager
        progress(1)
        Log.engine.info("Parakeet \(String(describing: self.version), privacy: .public) ready (GPU encoder)")
    }

    public func transcribe(samples: [Float], options: TranscriptionOptions) async throws -> TranscriptionResult {
        guard !samples.isEmpty else { throw TranscriptionError.emptyAudio }
        guard let manager else { throw TranscriptionError.modelNotPrepared }

        // A FRESH decoder state per dictation. The TDT decoder state is meant for
        // a continuous stream; reusing it across separate one-shot utterances
        // bleeds prior context in and produces garbled/empty output on the 2nd+
        // dictation.
        var state = try TdtDecoderState()
        let language = options.language.flatMap { Language(rawValue: $0) }
        let result = try await manager.transcribe(samples, decoderState: &state, language: language)

        return TranscriptionResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            language: options.language,
            confidence: Double(result.confidence),
            duration: result.duration
        )
    }

    public func unload() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }
}
