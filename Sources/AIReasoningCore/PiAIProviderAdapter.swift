import AnyLanguageModel
import Foundation
import PiAIProviderRuntime

/// Long-lived AnyLanguageModel-to-pi-ai-swift adapter core.
///
/// This type intentionally has no session dependency. It consumes an already-resolved
/// transcript and Tool snapshot, maps one provider round, validates the normalized event
/// stream, and preserves opaque replay state for a continuation.
struct PiAIProviderAdapter: Sendable {
  struct Identity: Sendable, Equatable {
    let providerID: String
    let modelID: String
    let protocolID: String?
    let executorID: UUID
  }

  private let runtime: any ProviderRuntime
  private let providerID: String
  private let modelID: String
  private let protocolID: String?
  private let requiredToolEnforcement: PiAILanguageModel.RequiredToolEnforcement
  private let requiredToolRecoveryToolName: String?
  let identity: Identity
  private let onAsset: @Sendable (ProviderAsset) async throws -> Void
  private let onRequestUsage: (@Sendable (PiAIRequestUsage) -> Void)?

  init(
    runtime: any ProviderRuntime,
    providerID: String,
    modelID: String,
    protocolID: String? = nil,
    executorID: UUID,
    requiredToolEnforcement: PiAILanguageModel.RequiredToolEnforcement = .provider,
    requiredToolRecoveryToolName: String?,
    onAsset: (@Sendable (ProviderAsset) async throws -> Void)?,
    onRequestUsage: (@Sendable (PiAIRequestUsage) -> Void)?
  ) {
    self.runtime = runtime
    self.providerID = providerID
    self.modelID = modelID
    self.protocolID = protocolID
    self.requiredToolEnforcement = requiredToolEnforcement
    self.requiredToolRecoveryToolName = requiredToolRecoveryToolName
    identity = Identity(
      providerID: providerID, modelID: modelID, protocolID: protocolID, executorID: executorID)
    self.onAsset =
      onAsset ?? { _ in
        throw AIReasoningCoreError(
          .unhandledProviderAsset,
          "provider emitted an asset but no asset handler was configured"
        )
      }
    self.onRequestUsage = onRequestUsage
  }

  func generationOptions<Content: Generable>(
    for type: Content.Type,
    options: GenerationOptions,
    contextOptions: ContextOptions = .init(),
    custom: PiAILanguageModel.CustomGenerationOptions
  ) throws -> ProviderGenerationOptions {
    try PiAIProviderMapper.options(
      for: type,
      options: options,
      contextOptions: contextOptions,
      custom: custom
    )
  }

  func generateRound(
    transcript: Transcript,
    tools: [any Tool],
    currentRoundEntries: [Transcript.Entry] = [],
    continuation: PiAIProviderContinuation,
    options: ProviderGenerationOptions,
    onUpdate: ((PiAIProviderRoundUpdate) async throws -> Void)? = nil
  ) async throws -> PiAIProviderRound {
    let messages = try messages(
      from: transcript,
      replacing: currentRoundEntries,
      with: continuation
    )
    return try await generateRound(
      messages: messages, tools: PiAIProviderMapper.tools(from: tools), options: options,
      onUpdate: onUpdate)
  }

  func normalizedContinuation(
    _ continuation: PiAIProviderContinuation,
    for transcript: Transcript,
    currentRoundEntries: [Transcript.Entry]
  ) -> PiAIProviderContinuation {
    guard !continuation.messages.isEmpty, !currentRoundEntries.isEmpty else {
      return PiAIProviderContinuation()
    }
    let projected = Array(transcript)
    let count = currentRoundEntries.count
    let matches = projected.indices.count { start in
      let end = start + count
      return end <= projected.count
        && Array(projected[start..<end]) == currentRoundEntries
    }
    return matches == 1 ? continuation : PiAIProviderContinuation()
  }

  private func messages(
    from transcript: Transcript,
    replacing currentRoundEntries: [Transcript.Entry],
    with continuation: PiAIProviderContinuation
  ) throws -> [ProviderMessage] {
    guard !continuation.messages.isEmpty else {
      return try PiAIProviderMapper.messages(from: transcript)
    }
    guard !currentRoundEntries.isEmpty else {
      return try PiAIProviderMapper.messages(from: transcript)
    }

    let projected = Array(transcript)
    let count = currentRoundEntries.count
    let ranges = projected.indices.compactMap { start -> Range<Int>? in
      let end = start + count
      guard end <= projected.count,
        Array(projected[start..<end]) == currentRoundEntries
      else { return nil }
      return start..<end
    }
    guard ranges.count == 1, let range = ranges.first else {
      return try PiAIProviderMapper.messages(from: transcript)
    }
    return try PiAIProviderMapper.messages(
      from: Transcript(entries: projected[..<range.lowerBound])
    )
      + continuation.messages
      + PiAIProviderMapper.messages(from: Transcript(entries: projected[range.upperBound...]))
  }

  func generateRound(
    messages: [ProviderMessage], tools: [ProviderToolDefinition],
    options: ProviderGenerationOptions,
    onUpdate: ((PiAIProviderRoundUpdate) async throws -> Void)? = nil
  ) async throws -> PiAIProviderRound {
    let requestOptions = providerRequestOptions(options)
    let request = ProviderRequest(
      id: UUID().uuidString,
      providerID: providerID,
      modelID: modelID,
      messages: messages,
      tools: tools,
      options: requestOptions
    )
    var result = try await collect(runtime.stream(request), onUpdate: onUpdate)
    onRequestUsage?(
      PiAIRequestUsage(
        inputTokens: result.usage.inputTotal,
        cachedInputTokens: result.usage.cachedInput,
        outputTokens: result.usage.outputTotal,
        reasoningTokens: result.usage.reasoningOutput
      )
    )
    result = try recoverRequiredToolViolation(
      options.toolChoice, result: result, enabledTools: tools)
    try validateToolCallingMode(options.toolChoice, result: result)
    return result
  }

  private func providerRequestOptions(
    _ options: ProviderGenerationOptions
  ) -> ProviderGenerationOptions {
    let toolChoice: PiAIProviderRuntime.JSONValue?
    if options.toolChoice == .string("required"), requiredToolEnforcement == .host {
      toolChoice = .string("auto")
    } else if options.toolChoice == .string("required"),
      protocolID == "anthropic-messages" || protocolID == "google-generative-ai"
        || protocolID == "google-vertex"
    {
      toolChoice = .string("any")
    } else {
      toolChoice = options.toolChoice
    }
    return ProviderGenerationOptions(
      maximumOutputTokens: options.maximumOutputTokens,
      temperature: options.temperature,
      reasoningEffort: options.reasoningEffort,
      reasoningSummary: options.reasoningSummary,
      responseSchema: options.responseSchema,
      providerOptions: options.providerOptions,
      outputModality: options.outputModality,
      sessionID: options.sessionID,
      cacheRetention: options.cacheRetention,
      serviceTier: options.serviceTier,
      toolChoice: toolChoice,
      thinkingBudgets: options.thinkingBudgets,
      textVerbosity: options.textVerbosity,
      environment: options.environment
    )
  }

  /// A required turn may omit Tools under Host enforcement or when a runtime
  /// ignores provider enforcement. A caller can opt one ordinary Tool into the
  /// Foundation Models-owned recovery path. The invalid assistant text remains in
  /// the canonical response and a synthetic call to that Tool lets the Session
  /// execute the correction and own the next provider round. Without an enabled,
  /// matching Tool, the contract violation continues to fail explicitly.
  private func recoverRequiredToolViolation(
    _ toolChoice: PiAIProviderRuntime.JSONValue?, result: PiAIProviderRound,
    enabledTools: [ProviderToolDefinition]
  ) throws -> PiAIProviderRound {
    guard case .string("required") = toolChoice, result.toolCalls.isEmpty,
      let requiredToolRecoveryToolName,
      enabledTools.contains(where: { $0.name == requiredToolRecoveryToolName })
    else { return result }

    let call = ProviderToolCall(
      id: "required-tool-recovery-\(UUID().uuidString)",
      name: requiredToolRecoveryToolName,
      arguments: .object([:]),
      providerMetadata: ["ai-reasoning-core.synthetic-required-tool-recovery": .bool(true)])
    var providerMetadata = result.snapshot.providerMetadata
    providerMetadata["ai-reasoning-core.synthetic-required-tool-recovery"] = .bool(true)
    let snapshot = ProviderResponseSnapshot(
      responseID: result.snapshot.responseID,
      providerID: result.snapshot.providerID,
      protocolID: result.snapshot.protocolID,
      modelID: result.snapshot.modelID,
      responseModelID: result.snapshot.responseModelID,
      content: result.snapshot.content + [.toolCall(call)],
      usage: result.snapshot.usage,
      finishReason: .toolCalls,
      rawFinishReason: result.snapshot.rawFinishReason,
      timestampMilliseconds: result.snapshot.timestampMilliseconds,
      providerMetadata: providerMetadata)
    let content = result.content + [.toolCall(call)]
    let roundID = UUID().uuidString
    return PiAIProviderRound(
      text: result.text,
      toolCalls: [try PiAIProviderMapper.transcriptToolCall(call)],
      entries: try PiAIProviderMapper.entries(from: content, roundID: roundID),
      reasoningEntries: try PiAIProviderMapper.reasoningEntries(from: content, roundID: roundID),
      assistantMessage: try snapshot.replayAssistantMessage(),
      usage: result.usage,
      snapshot: snapshot,
      content: content)
  }

  private func validateToolCallingMode(
    _ toolChoice: PiAIProviderRuntime.JSONValue?, result: PiAIProviderRound
  ) throws {
    switch toolChoice {
    case .string("required") where result.toolCalls.isEmpty:
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider returned a terminal response while Tool calling was required"
      )
    case .string("none") where !result.toolCalls.isEmpty:
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider returned Tool calls while Tool calling was disallowed"
      )
    default:
      return
    }
  }

  func continueAfterToolRound(
    _ round: PiAIProviderRound,
    outputs: [Transcript.ToolOutput],
    continuation: inout PiAIProviderContinuation
  ) throws {
    guard let assistantMessage = round.assistantMessage else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider tool response is missing replayable terminal state"
      )
    }
    continuation.messages.append(.assistantMessage(assistantMessage))
    continuation.messages.append(contentsOf: try outputs.map(PiAIProviderMapper.toolResult))
  }

  func collect(
    _ stream: AsyncThrowingStream<ProviderEvent, any Error>,
    onEvent: (@Sendable (ProviderEvent) -> Void)? = nil,
    onUpdate: ((PiAIProviderRoundUpdate) async throws -> Void)?
  ) async throws -> PiAIProviderRound {
    var text = ""
    let roundID = UUID().uuidString
    var reasoningIndex: Int?
    var content: [ProviderAssistantContent] = []
    var callIndices: [String: Int] = [:]
    var openCalls: [String: String] = [:]
    var completedCallIDs = Set<String>()
    var completed = false
    var started = false
    var usesIndexedBlocks = false
    var reportedUsage = ProviderUsageAccumulator()
    var finishReason: ProviderFinishReason?
    var terminalSnapshot: ProviderResponseSnapshot?
    var receivedAsset = false

    for try await event in stream {
      try Task.checkCancellation()
      onEvent?(event)
      guard !completed else {
        throw AIReasoningCoreError(
          .invalidProviderResponse,
          "provider emitted an event after completion"
        )
      }
      if terminalSnapshot != nil {
        guard case .completed = event else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider emitted an event after the terminal response snapshot"
          )
        }
      }
      switch event {
      case .classification:
        throw AIReasoningCoreError(
          .unsupportedOperation,
          "Language-model sessions do not consume classifier results")
      case .contentBlock(let block):
        var value: ProviderAssistantContent
        switch block.content {
        case .text(let text): value = .signedText(text)
        case .reasoning(let reasoning): value = .reasoning(reasoning)
        case .toolCall, .asset: continue
        }
        usesIndexedBlocks = true
        guard block.index >= 0, block.index <= content.count else {
          throw AIReasoningCoreError(
            .invalidProviderResponse, "provider content block index is out of sequence")
        }
        if case .delta(let delta) = block.update, block.index < content.count {
          switch (content[block.index], block.content) {
          case (.signedText(let previous), .text(let incoming)):
            value = .signedText(
              .init(
                text: previous.text + delta, signature: incoming.signature,
                phase: incoming.phase, providerMetadata: incoming.providerMetadata))
          case (.reasoning(let previous), .reasoning(let incoming)):
            value = .reasoning(
              .init(
                text: previous.text + delta, signature: incoming.signature,
                isRedacted: incoming.isRedacted, providerMetadata: incoming.providerMetadata))
          default: break
          }
        }
        if block.index == content.count {
          content.append(value)
        } else {
          content[block.index] = value
        }
        text = content.compactMap { item -> String? in
          switch item {
          case .text(let value): value
          case .signedText(let value): value.text
          default: nil
          }
        }.joined()
        if block.update != .started {
          try await onUpdate?(
            PiAIProviderRoundUpdate(
              text: text,
              reasoningEntries: PiAIProviderMapper.reasoningEntries(
                from: content, roundID: roundID),
              usage: reportedUsage.value, content: content))
        }
      case .responseStarted(let metadata):
        guard !started else {
          throw AIReasoningCoreError(
            .invalidProviderResponse, "provider emitted responseStarted more than once")
        }
        try validate(metadata)
        started = true
      case .textDelta(let delta):
        guard !usesIndexedBlocks else { continue }
        text += delta
        if case .text(let previous) = content.last {
          content[content.count - 1] = .text(previous + delta)
        } else {
          content.append(.text(delta))
        }
        reasoningIndex = nil
        try await onUpdate?(
          PiAIProviderRoundUpdate(
            text: text,
            reasoningEntries: PiAIProviderMapper.reasoningEntries(
              from: content,
              roundID: roundID
            ),
            usage: reportedUsage.value, content: content
          )
        )
      case .toolCallStarted(let id, let name):
        guard openCalls[id] == nil, !completedCallIDs.contains(id) else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider started duplicate tool call: \(id)"
          )
        }
        reasoningIndex = nil
        openCalls[id] = name
        callIndices[id] = content.count
        content.append(.toolCall(ProviderToolCall(id: id, name: name, arguments: .object([:]))))
      case .toolInputDelta(let id, _):
        guard openCalls[id] != nil else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider emitted input for unknown tool call: \(id)"
          )
        }
      case .toolCallCompleted(let call):
        guard let startedName = openCalls.removeValue(forKey: call.id) else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider completed unknown tool call: \(call.id)"
          )
        }
        guard startedName == call.name else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider changed tool name for call: \(call.id)"
          )
        }
        completedCallIDs.insert(call.id)
        guard let index = callIndices.removeValue(forKey: call.id) else {
          throw AIReasoningCoreError(.invalidProviderResponse, "missing tool call content position")
        }
        content[index] = .toolCall(call)
      case .asset(let asset):
        receivedAsset = true
        try await onAsset(asset)
      case .reasoningDelta(let delta):
        guard !usesIndexedBlocks else { continue }
        guard !delta.isEmpty else { continue }
        if let index = reasoningIndex, case .reasoning(let previous) = content[index] {
          content[index] = .reasoning(
            .init(
              text: previous.text + delta,
              signature: previous.signature,
              isRedacted: previous.isRedacted,
              providerMetadata: previous.providerMetadata
            )
          )
        } else {
          reasoningIndex = content.count
          content.append(.reasoning(.init(text: delta, signature: nil, providerMetadata: [:])))
        }
        try await onUpdate?(
          PiAIProviderRoundUpdate(
            text: text,
            reasoningEntries: PiAIProviderMapper.reasoningEntries(
              from: content,
              roundID: roundID
            ),
            usage: reportedUsage.value, content: content
          )
        )
      case .reasoningSignatureDelta:
        // Provider signatures are opaque. Only terminal content is authoritative for replay.
        break
      case .usage(let update):
        let previous = reportedUsage.value
        reportedUsage.merge(update)
        let current = reportedUsage.value
        if current != previous {
          try await onUpdate?(
            PiAIProviderRoundUpdate(
              text: text,
              reasoningEntries: PiAIProviderMapper.reasoningEntries(
                from: content,
                roundID: roundID
              ),
              usage: current, content: content
            )
          )
        }
      case .responseSnapshot(let snapshot):
        try validate(snapshot)
        if !started, content.isEmpty, openCalls.isEmpty {
          content = snapshot.content.compactMap {
            switch $0 {
            case .text(let value): .signedText(value)
            case .reasoning(let value): .reasoning(value)
            case .toolCall(let value): .toolCall(value)
            case .asset: nil
            }
          }
          text = snapshot.content.compactMap { item -> String? in
            guard case .text(let value) = item else { return nil }
            return value.text
          }.joined()
        }
        reportedUsage.merge(snapshot.usage)
        terminalSnapshot = snapshot
      case .completed(let reason):
        try PiAIProviderMapper.validateFinish(reason)
        guard terminalSnapshot != nil else {
          throw AIReasoningCoreError(
            .invalidProviderResponse,
            "provider completed without a terminal response snapshot"
          )
        }
        completed = true
        finishReason = reason
      }
    }

    try Task.checkCancellation()
    guard completed else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider stream ended without a completed event"
      )
    }
    let calls = content.compactMap { item -> ProviderToolCall? in
      if case .toolCall(let call) = item { return call }
      return nil
    }
    if !calls.isEmpty, finishReason == .length {
      throw AIReasoningCoreError(
        .toolCallTruncated,
        "The response reached its output token limit (finish_reason: length) while generating tool calls. These tool calls were not executed."
      )
    }
    guard openCalls.isEmpty else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider stream ended with incomplete tool calls"
      )
    }
    if calls.isEmpty, finishReason == .toolCalls {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider reported toolCalls without completed tool calls"
      )
    }
    if !calls.isEmpty, finishReason != .toolCalls {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider completed tool calls without a toolCalls finish reason"
      )
    }
    guard let terminalSnapshot, let finishReason else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider stream is missing terminal response state"
      )
    }
    try validate(
      terminalSnapshot,
      finishReason: finishReason,
      text: text,
      toolCalls: calls
    )
    guard !text.isEmpty || !calls.isEmpty else {
      if receivedAsset {
        throw AIReasoningCoreError(.invalidProviderResponse, "provider returned no content")
      }
      throw PiAIEmptyResponseError(snapshot: terminalSnapshot)
    }

    let assistantMessage = calls.isEmpty ? nil : try terminalSnapshot.replayAssistantMessage()
    let terminalContent: [ProviderAssistantContent] = terminalSnapshot.content.compactMap {
      switch $0 {
      case .text(let value): return .signedText(value)
      case .reasoning(let value): return .reasoning(value)
      case .toolCall(let value): return .toolCall(value)
      case .asset: return nil
      }
    }
    return PiAIProviderRound(
      text: text,
      toolCalls: try calls.map(PiAIProviderMapper.transcriptToolCall),
      entries: try PiAIProviderMapper.entries(from: terminalContent, roundID: roundID),
      reasoningEntries: try PiAIProviderMapper.reasoningEntries(
        from: terminalContent,
        roundID: roundID
      ),
      assistantMessage: assistantMessage,
      usage: reportedUsage.value, snapshot: terminalSnapshot, content: terminalContent
    )
  }

  private func validate(_ metadata: ProviderResponseMetadata) throws {
    guard metadata.providerID == providerID, metadata.modelID == modelID else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider response identity does not match the requested provider and model"
      )
    }
  }

  private func validate(_ snapshot: ProviderResponseSnapshot) throws {
    guard snapshot.providerID == providerID, snapshot.modelID == modelID else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider response snapshot identity does not match the requested provider and model"
      )
    }
  }

  private func validate(
    _ snapshot: ProviderResponseSnapshot,
    finishReason: ProviderFinishReason,
    text: String,
    toolCalls: [ProviderToolCall]
  ) throws {
    guard snapshot.finishReason == finishReason else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider response snapshot finish reason does not match completion"
      )
    }
    let snapshotText = snapshot.content.compactMap { item -> String? in
      guard case .text(let value) = item else { return nil }
      return value.text
    }.joined()
    let snapshotToolCalls = snapshot.content.compactMap { item -> ProviderToolCall? in
      guard case .toolCall(let call) = item else { return nil }
      return call
    }
    guard snapshotText == text, snapshotToolCalls == toolCalls else {
      throw AIReasoningCoreError(
        .invalidProviderResponse,
        "provider response snapshot does not match streamed content"
      )
    }
  }
}

struct PiAIProviderContinuation: Sendable {
  fileprivate var messages: [ProviderMessage] = []
}

struct PiAIProviderRoundUpdate: Sendable {
  let text: String
  let reasoningEntries: [Transcript.Entry]
  let usage: PiAIGenerationUsage
  let content: [ProviderAssistantContent]
}

struct PiAIProviderRound: Sendable {
  let text: String
  let toolCalls: [Transcript.ToolCall]
  let entries: [Transcript.Entry]
  let reasoningEntries: [Transcript.Entry]
  fileprivate let assistantMessage: ProviderAssistantMessage?
  let usage: PiAIGenerationUsage
  let snapshot: ProviderResponseSnapshot
  let content: [ProviderAssistantContent]
}

struct PiAIGenerationUsage: Sendable, Equatable {
  static let zero = Self(
    inputTotal: 0,
    cachedInput: 0,
    outputTotal: 0,
    reasoningOutput: 0
  )

  var inputTotal: Int
  var cachedInput: Int
  var outputTotal: Int
  var reasoningOutput: Int

  mutating func accumulate(_ usage: Self) {
    inputTotal += usage.inputTotal
    cachedInput += usage.cachedInput
    outputTotal += usage.outputTotal
    reasoningOutput += usage.reasoningOutput
  }

  func adding(_ usage: Self) -> Self {
    var combined = self
    combined.accumulate(usage)
    return combined
  }
}

private struct ProviderUsageAccumulator: Sendable {
  private var inputTokens: Int?
  private var outputTokens: Int?
  private var reasoningTokens: Int?
  private var cachedInputTokens: Int?
  private var cacheWriteTokens: Int?
  private var totalTokens: Int?

  mutating func merge(_ update: ProviderUsage?) {
    guard let update else { return }
    let updatesComponent =
      update.inputTokens != nil || update.outputTokens != nil || update.reasoningTokens != nil
      || update.cachedInputTokens != nil || update.cacheWriteTokens != nil
    if let value = update.inputTokens { inputTokens = value }
    if let value = update.outputTokens { outputTokens = value }
    if let value = update.reasoningTokens { reasoningTokens = value }
    if let value = update.cachedInputTokens { cachedInputTokens = value }
    if let value = update.cacheWriteTokens { cacheWriteTokens = value }
    if let value = update.totalTokens {
      totalTokens = value
    } else if updatesComponent {
      totalTokens = nil
    }
  }

  var value: PiAIGenerationUsage {
    // Foundation Models counts cached input as a subset of total input. pi-ai-swift's
    // provider-normalized buckets are not uniformly inclusive across protocols.
    let inputTotal: Int
    if let totalTokens, let outputTokens, totalTokens >= outputTokens {
      inputTotal = totalTokens - outputTokens
    } else {
      inputTotal = (inputTokens ?? 0) + (cachedInputTokens ?? 0) + (cacheWriteTokens ?? 0)
    }
    return .init(
      inputTotal: inputTotal,
      cachedInput: cachedInputTokens ?? 0,
      outputTotal: outputTokens ?? 0,
      reasoningOutput: reasoningTokens ?? 0
    )
  }
}
