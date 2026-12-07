import Foundation
import FoundationModels

/// Single-slot prewarmed session store for `AppleOnDeviceProvider`.
///
/// Holds at most one freshly prewarmed `LanguageModelSession` for the current
/// in-flight dictation and consumes it atomically on first use, so no transcript
/// history ever carries over between dictations.
@available(macOS 26.0, *)
private actor AppleSessionStore {
    static let shared = AppleSessionStore()

    private var pending: (instructions: String, session: LanguageModelSession)?

    private func makeModel() -> SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    func prewarm(instructions: String, promptPrefix: String) {
        let model = makeModel()
        guard model.isAvailable else { return }
        let session = LanguageModelSession(model: model, instructions: instructions)
        session.prewarm(promptPrefix: promptPrefix.isEmpty ? nil : Prompt(promptPrefix))
        pending = (instructions: instructions, session: session)
    }

    func discard() {
        pending = nil
    }

    func respond(instructions: String, prompt: String, options: ChatOptions) async throws -> String {
        let session: LanguageModelSession
        if let cached = pending, cached.instructions == instructions {
            session = cached.session
            pending = nil
        } else {
            pending = nil
            session = LanguageModelSession(model: makeModel(), instructions: instructions)
        }
        let greedy = options.temperature == 0
        let generation = GenerationOptions(
            samplingMode: greedy ? .greedy : nil,
            temperature: greedy ? nil : options.temperature,
            maximumResponseTokens: options.maxTokens
        )
        let response = try await session.respond(to: prompt, options: generation)
        return response.content
    }
}

/// Apple's on-device language model (the one behind Apple Intelligence),
/// through the Foundation Models framework. It runs on this Mac, needs no
/// server, and loads only when used.
///
/// Privacy: Dictum uses `SystemLanguageModel` only. The same framework can also
/// send prompts to Apple's cloud or to third-party server models; Dictum never
/// uses either, and `PrivacyTests` enforces it.
@available(macOS 26.0, *)
public struct AppleOnDeviceProvider: LLMProvider {
    public let id = LLMProviderID.appleOnDevice

    public init() {}

    /// Permissive guardrails are Apple's setting for transforming the user's
    /// own text, which is what cleanup and rewrites do, so dictated case notes
    /// about crimes or injuries aren't refused.
    private static var model: SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    /// Whether Apple Intelligence is on and the model is downloaded.
    public static var isAvailable: Bool { model.isAvailable }

    public func availableModels() async throws -> [LLMModel] {
        let availability = Self.model.availability
        guard case .available = availability else { throw LLMError.unavailable(Self.explain(availability)) }
        return ModelCatalog.chatModels(for: .appleOnDevice)
    }

    public func prewarm(instructions: String, promptPrefix: String) async {
        await AppleSessionStore.shared.prewarm(instructions: instructions, promptPrefix: promptPrefix)
    }

    public func discardPrewarmed() async {
        await AppleSessionStore.shared.discard()
    }

    /// System messages become the session's instructions and the rest the
    /// prompt. A fresh session per call (or a single-use prewarmed session for
    /// this dictation), so nothing carries over between dictations. The reply
    /// arrives whole (cleanup output is short).
    public func streamChat(messages: [ChatMessage], model _: LLMModel, options: ChatOptions) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let instructions = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
                    let prompt = messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n\n")
                    let content = try await AppleSessionStore.shared.respond(
                        instructions: instructions,
                        prompt: prompt,
                        options: options
                    )
                    continuation.yield(content)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func explain(_ availability: SystemLanguageModel.Availability) -> String {
        switch availability {
        case .available:
            "Apple's model is ready."
        case .unavailable(.appleIntelligenceNotEnabled):
            "Turn on Apple Intelligence in System Settings to use Apple's model."
        case .unavailable(.modelNotReady):
            "Apple's model is still downloading. Try again in a few minutes."
        case .unavailable(.deviceNotEligible):
            "This Mac can't run Apple's model."
        case .unavailable:
            "Apple's model isn't available right now."
        }
    }
}
