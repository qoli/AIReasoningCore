import Foundation
import PiAIProviderRuntime

public struct PiAIEmptyResponseError: Error, Sendable, Equatable, LocalizedError {
  public let finishReason: ProviderFinishReason
  public let outputTokens: Int?
  public let reasoningTokens: Int?
  public let reasoningCharacters: Int

  init(snapshot: ProviderResponseSnapshot) {
    finishReason = snapshot.finishReason
    outputTokens = snapshot.usage?.outputTokens
    reasoningTokens = snapshot.usage?.reasoningTokens
    reasoningCharacters = snapshot.content.reduce(into: 0) { count, content in
      if case .reasoning(let value) = content { count += value.text.count }
    }
  }

  public var errorDescription: String? { "provider returned no content" }
}

/// Moves the adapter's validation into a Host's buffered ProviderRuntime retry
/// boundary. Events remain live for previews; consumers must await termination
/// before committing output or dispatching tools.
public struct PiAIResponseValidationRuntime: ProviderRuntime {
  private let base: any ProviderRuntime

  public init(base: any ProviderRuntime) { self.base = base }

  public func catalog() async throws -> ProviderCatalog { try await base.catalog() }

  public func authorize(
    _ operation: AuthorizationOperation,
    interaction: @escaping AuthorizationInteraction
  ) async throws -> AuthorizationState {
    try await base.authorize(operation, interaction: interaction)
  }

  public func stream(_ request: ProviderRequest) -> AsyncThrowingStream<ProviderEvent, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let adapter = PiAIProviderAdapter(
            runtime: base, providerID: request.providerID, modelID: request.modelID,
            executorID: UUID(), requiredToolRecoveryToolName: nil,
            // Validation observes assets; delivery remains with the consuming adapter.
            onAsset: { _ in }, onRequestUsage: nil)
          _ = try await adapter.collect(
            base.stream(request), onEvent: { continuation.yield($0) }, onUpdate: nil)
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}
