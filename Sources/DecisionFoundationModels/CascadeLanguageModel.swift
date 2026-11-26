import Foundation
public import FoundationModels
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A `LanguageModel` that answers with a fast model, and asks a slower one
/// only when the fast one's answer calls for it.
///
/// The intuition is usually a decision model: it answers in one forward
/// pass, with probabilities. The deliberation model is usually a reasoning
/// model, which thinks before it answers the same type. ``Escalation``
/// decides, from the intuition's answer, whether to ask it.
///
/// ```swift
/// let cascade = CascadeLanguageModel(
///     intuition: SystemOneLanguageModel(name: "clef-oQ4e", url: server, apiKey: key, server: .omlx),
///     deliberation: OMLXLanguageModel(
///         name: "Inkling-2-Mini-oQ4e-mtp", url: server, apiKey: key,
///         structuredOutput: .afterReasoning
///     ),
///     escalating: .when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
/// )
///
/// let session = LanguageModelSession(model: cascade, instructions: brief)
/// let screening = try await session.respond(generating: Screening.self) { listing }.content
/// ```
///
/// A response is the deliberation model's when it was asked, and the
/// intuition's otherwise, with that model's reasoning. Its metadata says
/// which, under ``Escalation/MetadataKey``, and keeps the intuition's answer
/// and metadata when it was passed over. Its usage counts every token either
/// model read or wrote.
///
/// The intuition's answer arrives whole, once the cascade knows it's the one
/// to keep. The deliberation model's streams as it's written.
///
/// Both models see the whole conversation, as a session would give it to
/// them. Neither can call tools, and an error from either is the cascade's:
/// it doesn't answer with the other model instead.
public struct CascadeLanguageModel<Intuition: LanguageModel, Deliberation: LanguageModel>: LanguageModel {
  /// The model that answers first.
  public var intuition: Intuition

  /// The model that answers when the intuition's answer calls for it.
  public var deliberation: Deliberation

  /// When to ask the deliberation model.
  public var escalation: Escalation

  /// Creates a cascade from a fast model and a slower one.
  ///
  /// - Parameters:
  ///   - intuition: The model that answers first, usually a decision model.
  ///   - deliberation: The model that answers when the intuition's answer
  ///     calls for it, usually a reasoning model.
  ///   - escalation: When to ask the deliberation model. Defaults to
  ///     ``Escalation/unsure(below:)`` at 0.7.
  public init(
    intuition: Intuition,
    deliberation: Deliberation,
    escalating escalation: Escalation = .unsure()
  ) {
    self.intuition = intuition
    self.deliberation = deliberation
    self.escalation = escalation
  }

  /// What both models can do, since both may be asked; and reasoning, if
  /// either can. A model that can't reason is asked without a reasoning
  /// level.
  public var capabilities: LanguageModelCapabilities {
    var capabilities: [LanguageModelCapabilities.Capability] = []
    for capability in [LanguageModelCapabilities.Capability.guidedGeneration, .vision]
    where intuition.capabilities.contains(capability) && deliberation.capabilities.contains(capability) {
      capabilities.append(capability)
    }
    if intuition.capabilities.contains(.reasoning) || deliberation.capabilities.contains(.reasoning) {
      capabilities.append(.reasoning)
    }
    return LanguageModelCapabilities(capabilities)
  }

  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      intuition: intuition.executorConfiguration,
      deliberation: deliberation.executorConfiguration,
      escalation: escalation
    )
  }
}

// MARK: - Executor

extension CascadeLanguageModel {
  public struct Executor: LanguageModelExecutor {
    public typealias Model = CascadeLanguageModel<Intuition, Deliberation>

    public struct Configuration: Hashable, Sendable {
      let intuition: Intuition.Executor.Configuration
      let deliberation: Deliberation.Executor.Configuration
      let escalation: Escalation
    }

    public init(configuration: Configuration) {}

    public func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: Model,
      streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
      let turn = try Turn(request)
      var relay = Relay(into: channel, structured: request.schema != nil)

      let intuition = try await turn.answer(with: model.intuition)
      guard try model.escalation.escalates(intuition.content, schema: request.schema) else {
        await relay.finish(
          intuition, usage: intuition.usage,
          metadata: intuition.metadata.merging([Escalation.MetadataKey.escalated: GeneratedContent(false)]) { $1 })
        return
      }

      let deliberation = try await turn.answer(with: model.deliberation, relayingInto: &relay)
      var cascade: [String: GeneratedContent] = [
        Escalation.MetadataKey.escalated: GeneratedContent(true),
        Escalation.MetadataKey.intuition: intuition.content,
      ]
      if !intuition.metadata.isEmpty {
        cascade[Escalation.MetadataKey.intuitionMetadata] = GeneratedContent(
          kind: .structure(properties: intuition.metadata, orderedKeys: intuition.metadata.keys.sorted()))
      }
      await relay.finish(
        deliberation, usage: intuition.usage + deliberation.usage,
        metadata: deliberation.metadata.merging(cascade) { $1 })
    }

    public func prewarm(model: Model, transcript: Transcript) {
      if let executor = try? Intuition.Executor(configuration: model.intuition.executorConfiguration) {
        executor.prewarm(model: model.intuition, transcript: transcript)
      }
      if let executor = try? Deliberation.Executor(configuration: model.deliberation.executorConfiguration) {
        executor.prewarm(model: model.deliberation, transcript: transcript)
      }
    }
  }
}

// MARK: - Answers

/// What one model answered.
struct Answer: Sendable {
  var content: GeneratedContent
  /// The model's reasoning and response.
  var entries: [Transcript.Entry]
  var usage: Tokens
  /// The response's metadata.
  var metadata: [String: GeneratedContent]

  init<Content>(_ response: LanguageModelSession.Response<Content>) {
    content = response.rawContent
    entries = Array(response.transcriptEntries)
    usage = Tokens(response.usage)
    metadata = entries.reduce(into: [:]) { metadata, entry in
      if case .response(let response) = entry {
        metadata.merge(response.metadata) { $1 }
      }
    }
  }
}

/// Tokens counted across models.
struct Tokens: Sendable {
  var input = 0
  var cached = 0
  var output = 0
  var reasoning = 0

  init(_ usage: LanguageModelSession.Usage) {
    input = usage.input.totalTokenCount
    cached = usage.input.cachedTokenCount
    output = usage.output.totalTokenCount
    reasoning = usage.output.reasoningTokenCount
  }

  private init() {}

  static func + (lhs: Tokens, rhs: Tokens) -> Tokens {
    var sum = Tokens()
    sum.input = lhs.input + rhs.input
    sum.cached = lhs.cached + rhs.cached
    sum.output = lhs.output + rhs.output
    sum.reasoning = lhs.reasoning + rhs.reasoning
    return sum
  }
}

extension Turn {
  /// Asks `model` this turn's question in a session of its own, holding the
  /// same conversation, and waits for the whole answer.
  func answer(with model: some LanguageModel) async throws -> Answer {
    let session = LanguageModelSession(model: model, transcript: Transcript(entries: history))
    let options = options(for: model)
    if let schema = request.schema {
      return Answer(
        try await session.respond(
          to: prompt, schema: schema, options: request.generationOptions,
          contextOptions: options, metadata: metadata))
    }
    return Answer(
      try await session.respond(
        to: prompt, options: request.generationOptions, contextOptions: options, metadata: metadata))
  }

  /// Asks `model` this turn's question, relaying its answer as it arrives.
  func answer(with model: some LanguageModel, relayingInto relay: inout Relay) async throws -> Answer {
    let session = LanguageModelSession(model: model, transcript: Transcript(entries: history))
    let options = options(for: model)
    if let schema = request.schema {
      return try await relay.stream(
        session.streamResponse(
          to: prompt, schema: schema, options: request.generationOptions,
          contextOptions: options, metadata: metadata))
    }
    return try await relay.stream(
      session.streamResponse(
        to: prompt, options: request.generationOptions, contextOptions: options, metadata: metadata))
  }

  /// The request's context options, leaving out a reasoning level for a
  /// model that can't reason.
  private func options(for model: some LanguageModel) -> ContextOptions {
    ContextOptions(
      includeSchemaInPrompt: request.contextOptions.includeSchemaInPrompt,
      reasoningLevel: model.capabilities.contains(.reasoning) ? request.contextOptions.reasoningLevel : nil
    )
  }

  private var metadata: [String: any ConvertibleToGeneratedContent] {
    request.metadata.mapValues { $0 }
  }
}

// MARK: - Relaying

/// Writes the answering model's reasoning and response into the cascade's
/// channel, sending only what's changed since it last did.
///
/// What's sent carries the tokens the model spent on it. A session shows a
/// response as it streams only when its tokens advance, and counts them as
/// it goes.
struct Relay {
  private let channel: LanguageModelExecutorGenerationChannel
  /// Whether the response is JSON, rather than text.
  private let structured: Bool
  private var responseID: String?
  private let segmentID = UUID().uuidString
  /// The text sent so far, by reasoning entry and then by segment.
  private var reasoning: [String: [String: String]] = [:]
  /// The response text sent so far.
  private var response: String?
  /// The reasoning and response tokens sent so far.
  private var reasoningTokens = 0
  private var responseTokens = 0

  init(into channel: LanguageModelExecutorGenerationChannel, structured: Bool) {
    self.channel = channel
    self.structured = structured
  }

  /// Relays a model's answer as it streams, and returns the whole of it.
  mutating func stream<Content>(_ stream: LanguageModelSession.ResponseStream<Content>) async throws -> Answer {
    for try await snapshot in stream {
      await send(snapshot.transcriptEntries, content: snapshot.rawContent, usage: Tokens(snapshot.usage))
    }
    return Answer(try await stream.collect())
  }

  /// Sends the rest of `answer`, and then what's known once it's done: each
  /// reasoning entry's signature and metadata, and the response's usage and
  /// metadata.
  mutating func finish(_ answer: Answer, usage: Tokens, metadata: [String: GeneratedContent]) async {
    await send(answer.entries, content: answer.content, usage: answer.usage)
    for case .reasoning(let entry) in answer.entries {
      if let signature = entry.signature {
        await channel.send(.reasoning(entryID: entry.id, action: .updateSignature(signature, tokenCount: 0)))
      }
      if !entry.metadata.isEmpty {
        await channel.send(.reasoning(entryID: entry.id, action: .updateMetadata(entry.metadata.mapValues { $0 })))
      }
    }
    let id = responseID ?? UUID().uuidString
    await channel.send(
      .response(
        entryID: id,
        action: .updateUsage(
          input: .init(totalTokenCount: usage.input, cachedTokenCount: usage.cached),
          output: .init(totalTokenCount: usage.output, reasoningTokenCount: usage.reasoning)
        )))
    await channel.send(.response(entryID: id, action: .updateMetadata(metadata.mapValues { $0 })))
  }

  /// Sends what's changed in `entries` and `content`, which the model has
  /// spent `usage` on so far.
  private mutating func send(
    _ entries: some Sequence<Transcript.Entry>, content: GeneratedContent, usage: Tokens
  ) async {
    for entry in entries {
      switch entry {
      case .reasoning(let entry):
        for case .text(let segment) in entry.segments {
          let sent = reasoning[entry.id]?[segment.id]
          guard let change = Self.change(from: sent, to: segment.content) else { continue }
          let tokens = max(usage.reasoning - reasoningTokens, 0)
          await channel.send(
            .reasoning(
              entryID: entry.id,
              action: change.appends
                ? .appendText(change.text, segmentID: segment.id, tokenCount: tokens)
                : .replaceTextSegment(change.text, segmentID: segment.id, tokenCount: tokens)))
          reasoning[entry.id, default: [:]][segment.id] = segment.content
          reasoningTokens += tokens
        }
      case .response(let entry):
        responseID = responseID ?? entry.id
      default:
        break
      }
    }

    let text: String
    if !structured, case .string(let string) = content.kind {
      text = string
    } else {
      text = content.jsonString
    }
    guard let change = Self.change(from: response, to: text) else { return }
    let id = responseID ?? UUID().uuidString
    // A model's output counts its reasoning; the rest is the response's.
    let tokens = max(usage.output - usage.reasoning - responseTokens, 0)
    responseID = id
    await channel.send(
      .response(
        entryID: id,
        action: change.appends
          ? .appendText(change.text, segmentID: segmentID, tokenCount: tokens)
          : .replaceTextSegment(change.text, segmentID: segmentID, tokenCount: tokens)))
    response = text
    responseTokens += tokens
  }

  /// What to send to turn `sent` into `text`: what follows it, when `text`
  /// goes on from it, or the whole of `text` to replace it.
  static func change(from sent: String?, to text: String) -> (appends: Bool, text: String)? {
    guard let sent else { return (true, text) }
    guard sent != text else { return nil }
    if text.unicodeScalars.starts(with: sent.unicodeScalars) {
      return (true, String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(sent.unicodeScalars.count))))
    }
    return (false, text)
  }
}

// MARK: - The turn being answered

/// The request's latest prompt, as a `Prompt` again, and the conversation
/// before it.
struct Turn: Sendable {
  var request: LanguageModelExecutorGenerationRequest
  var history: [Transcript.Entry]
  var prompt: Prompt

  init(_ request: LanguageModelExecutorGenerationRequest) throws {
    self.request = request
    let entries = Array(request.transcript)
    guard let index = entries.lastIndex(where: \.isPrompt), case .prompt(let prompt) = entries[index] else {
      throw SystemOneLanguageModel.RequestError.invalidRequest("There's no prompt to answer.")
    }
    history = Array(entries[..<index])
    self.prompt = Prompt(try prompt.segments.map { try Self.prompt(for: $0, in: entries[index]) })
  }

  private static func prompt(for segment: Transcript.Segment, in entry: Transcript.Entry) throws -> Prompt {
    switch segment {
    case .text(let text):
      return Prompt(text.content)
    case .structure(let structure):
      return Prompt(structure.content)
    case .attachment(let segment):
      switch segment.content {
      case .image(let image):
        let attachment = Attachment(image.cgImage, orientation: image.orientation)
        return Prompt(segment.label.map { attachment.label($0) } ?? attachment)
      case .data(let data):
        if #available(iOS 27.2, macOS 27.2, visionOS 27.2, *) {
          let attachment = Attachment(SameData(data))
          return Prompt(segment.label.map { attachment.label($0) } ?? attachment)
        }
        throw unsupported(entry, "Data attachments need iOS, macOS or visionOS 27.2.")
      @unknown default:
        throw unsupported(entry, "A cascade can't pass this attachment on.")
      }
    @unknown default:
      throw unsupported(entry, "A cascade can't pass this kind of segment on.")
    }
  }

  private static func unsupported(_ entry: Transcript.Entry, _ description: String) -> LanguageModelError {
    .unsupportedTranscriptContent(
      LanguageModelError.UnsupportedTranscriptContent(unsupportedContent: [entry], debugDescription: description))
  }
}

/// A data attachment passed on as it is.
@available(iOS 27.2, macOS 27.2, visionOS 27.2, *)
private struct SameData: DataAttachmentRepresentable {
  let transcriptRepresentation: Transcript.DataAttachment

  init(_ attachment: Transcript.DataAttachment) {
    transcriptRepresentation = attachment
  }
}

extension Transcript.Entry {
  fileprivate var isPrompt: Bool {
    if case .prompt = self { true } else { false }
  }
}
