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
/// model, which thinks before it answers. ``Escalation`` decides, from the
/// intuition's answer, whether to ask it.
///
/// The deliberation model can answer in one of two ways:
///
/// - **In the intuition's place.** It answers the same type, and its answer
///   is the response. The intuition's answer is kept in the metadata. This
///   suits a larger model of the same kind, such as `clef-oQ4e` after
///   `clef-flash-oQ4e`.
/// - **With a part of its own.** Name a type with `deliberating:`, and give
///   the response type an optional property of that type. The intuition
///   answers everything else, the deliberation model answers only that
///   property, and the response holds both. This suits a second opinion of
///   a different kind: a decision and the sentence that explains it, beside
///   a decision model's probabilities.
///
/// ```swift
/// @Generable struct SecondOpinion {
///     @Guide(description: "One or two sentences naming the deciding factor.")
///     var assessment: String
///     var decision: Call // apply, pass or unsure
/// }
///
/// @Generable struct Screening {
///     @Guide(description: "Should she apply for the job in `listing`?")
///     var apply: Probability
///     var secondOpinion: SecondOpinion?
/// }
///
/// let cascade = CascadeLanguageModel(
///     intuition: clef, instructions: Instructions(brief),
///     deliberation: inkling, instructions: Instructions(candidate),
///     deliberating: SecondOpinion.self,
///     escalating: .when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
/// )
/// let session = LanguageModelSession(model: cascade)
/// let screening = try await session.respond(to: listing, generating: Screening.self).content
/// ```
///
/// Each model can have instructions of its own, which it reads in place of
/// the conversation's: a short brief for a decision model, which reads its
/// whole input on every request, and the full description for a chat model,
/// which caches it. Without them, both read the conversation's.
///
/// The response's metadata says whether the cascade escalated, under
/// ``Escalation/MetadataKey``, and keeps the other model's metadata. Its
/// usage counts every token either model read or wrote. The intuition's
/// answer arrives whole, once the cascade knows it's kept. The deliberation
/// model's streams as it's written.
///
/// A request can defer deliberation, or resume it from an answer kept
/// earlier (see ``Escalation/RequestKey``), so a batch can be answered by
/// the intuition first and deliberated after, each model kept busy, and
/// loaded, for its whole turn.
///
/// Both models see the whole conversation, as a session would give it to
/// them. Neither can call tools, and an error from either is the cascade's:
/// it doesn't answer with the other model instead.
public struct CascadeLanguageModel<Intuition: LanguageModel, Deliberation: LanguageModel>: LanguageModel {
  /// The model that answers first.
  public var intuition: Intuition

  /// Instructions the intuition reads in place of the conversation's.
  public var intuitionInstructions: Instructions?

  /// The model that answers when the intuition's answer calls for it.
  public var deliberation: Deliberation

  /// Instructions the deliberation model reads in place of the
  /// conversation's.
  public var deliberationInstructions: Instructions?

  /// The schema name of the type the deliberation model answers within each
  /// response, or `nil` when it answers the whole response in the
  /// intuition's place.
  public var deliberationPart: String?

  /// When to ask the deliberation model.
  public var escalation: Escalation

  /// Creates a cascade whose deliberation model answers in the intuition's
  /// place.
  ///
  /// - Parameters:
  ///   - intuition: The model that answers first, usually a decision model.
  ///   - intuitionInstructions: Instructions for the intuition alone.
  ///   - deliberation: The model that answers when the intuition's answer
  ///     calls for it, usually a reasoning model.
  ///   - deliberationInstructions: Instructions for the deliberation model
  ///     alone.
  ///   - escalation: When to ask the deliberation model. Defaults to
  ///     ``Escalation/unsure(below:)`` at 0.7.
  public init(
    intuition: Intuition,
    instructions intuitionInstructions: Instructions? = nil,
    deliberation: Deliberation,
    instructions deliberationInstructions: Instructions? = nil,
    escalating escalation: Escalation = .unsure()
  ) {
    self.intuition = intuition
    self.intuitionInstructions = intuitionInstructions
    self.deliberation = deliberation
    self.deliberationInstructions = deliberationInstructions
    self.escalation = escalation
  }

  /// Creates a cascade whose deliberation model answers a part of each
  /// response: the response type's optional `Part` property.
  ///
  /// - Parameters:
  ///   - intuition: The model that answers first, usually a decision model.
  ///   - intuitionInstructions: Instructions for the intuition alone.
  ///   - deliberation: The model that answers the part, when the
  ///     intuition's answer calls for it, usually a reasoning model.
  ///   - deliberationInstructions: Instructions for the deliberation model
  ///     alone.
  ///   - part: The type the deliberation model answers.
  ///   - escalation: When to ask the deliberation model. Defaults to
  ///     ``Escalation/unsure(below:)`` at 0.7.
  public init<Part: Generable>(
    intuition: Intuition,
    instructions intuitionInstructions: Instructions? = nil,
    deliberation: Deliberation,
    instructions deliberationInstructions: Instructions? = nil,
    deliberating part: Part.Type,
    escalating escalation: Escalation = .unsure()
  ) {
    self.init(
      intuition: intuition, instructions: intuitionInstructions,
      deliberation: deliberation, instructions: deliberationInstructions,
      deliberating: CascadePlan.name(of: part), escalating: escalation)
  }

  /// Creates a cascade whose deliberation model answers a part of each
  /// response, named as a schema built at run time names it.
  ///
  /// - Parameter partName: The name of the `DynamicGenerationSchema` the
  ///   deliberation model answers, which the response's schema refers to.
  public init(
    intuition: Intuition,
    instructions intuitionInstructions: Instructions? = nil,
    deliberation: Deliberation,
    instructions deliberationInstructions: Instructions? = nil,
    deliberating partName: String,
    escalating escalation: Escalation = .unsure()
  ) {
    self.init(
      intuition: intuition, instructions: intuitionInstructions,
      deliberation: deliberation, instructions: deliberationInstructions, escalating: escalation)
    self.deliberationPart = partName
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
      deliberationPart: deliberationPart,
      escalation: escalation
    )
  }
}

// MARK: - Executor

extension CascadeLanguageModel {
  /// Answers a cascade's requests. It keeps no state: the instructions,
  /// the part and the rule are read from the model it's given.
  public struct Executor: LanguageModelExecutor {
    public typealias Model = CascadeLanguageModel<Intuition, Deliberation>

    public struct Configuration: Hashable, Sendable {
      let intuition: Intuition.Executor.Configuration
      let deliberation: Deliberation.Executor.Configuration
      let deliberationPart: String?
      let escalation: Escalation
    }

    public init(configuration: Configuration) {}

    public func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: Model,
      streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
      let turn = try Turn(request)
      let plan = try CascadePlan(schema: request.schema, part: model.deliberationPart)
      var relay = Relay(into: channel, structured: request.schema != nil)

      // The intuition's answer: given back, to resume from, or asked for.
      let intuition: Answer
      if let kept = turn.keptIntuition {
        intuition = Answer(kept: plan.part?.removing(from: kept) ?? kept)
      } else {
        intuition = try await turn.answer(
          with: model.intuition, instructions: model.intuitionInstructions, schema: plan.intuitionSchema)
      }
      let escalates = try model.escalation.escalates(
        intuition.content, schema: plan.intuitionSchema, sampleKey: turn.sampleKey)

      guard escalates, !turn.defers else {
        var metadata = intuition.metadata
        metadata[Escalation.MetadataKey.escalated] = GeneratedContent(false)
        if turn.defers { metadata[Escalation.MetadataKey.deferred] = GeneratedContent(escalates) }
        await relay.finish(
          intuition.entries, content: intuition.content, usage: intuition.usage, total: intuition.usage,
          metadata: metadata)
        return
      }

      if let part = plan.part {
        // The intuition's answer stands, and the deliberation model adds its
        // part to it.
        await relay.send(intuition.entries, content: intuition.content, usage: intuition.usage)
        let deliberation = try await turn.answer(
          with: model.deliberation, instructions: model.deliberationInstructions,
          schema: plan.deliberationSchema, relayingInto: &relay, after: intuition.usage
        ) { part.merge($0, into: intuition.content) }

        var metadata = intuition.metadata
        metadata[Escalation.MetadataKey.escalated] = GeneratedContent(true)
        if !deliberation.metadata.isEmpty {
          metadata[Escalation.MetadataKey.deliberationMetadata] = GeneratedContent(object: deliberation.metadata)
        }
        let total = intuition.usage + deliberation.usage
        await relay.finish(
          intuition.entries + deliberation.entries,
          content: part.merge(deliberation.content, into: intuition.content),
          usage: total, total: total, metadata: metadata)
      } else {
        // The deliberation model answers in the intuition's place.
        let deliberation = try await turn.answer(
          with: model.deliberation, instructions: model.deliberationInstructions,
          schema: plan.deliberationSchema, relayingInto: &relay, after: .zero)

        var metadata = deliberation.metadata
        metadata[Escalation.MetadataKey.escalated] = GeneratedContent(true)
        metadata[Escalation.MetadataKey.intuition] = intuition.content
        if !intuition.metadata.isEmpty {
          metadata[Escalation.MetadataKey.intuitionMetadata] = GeneratedContent(object: intuition.metadata)
        }
        await relay.finish(
          deliberation.entries, content: deliberation.content, usage: deliberation.usage,
          total: intuition.usage + deliberation.usage, metadata: metadata)
      }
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

  /// An answer kept from an earlier response, which cost nothing now.
  init(kept content: GeneratedContent) {
    self.content = content
    entries = []
    usage = .zero
    metadata = [:]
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

  static var zero: Tokens { Tokens() }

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
  func answer(
    with model: some LanguageModel, instructions: Instructions?, schema: GenerationSchema?
  ) async throws -> Answer {
    let session = session(for: model, instructions: instructions)
    let options = options(for: model)
    if let schema {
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
  ///
  /// - Parameters:
  ///   - tokens: What's already been relayed for this response.
  ///   - shape: Makes the response from the model's answer so far.
  func answer(
    with model: some LanguageModel, instructions: Instructions?, schema: GenerationSchema?,
    relayingInto relay: inout Relay, after tokens: Tokens,
    shape: @escaping @Sendable (GeneratedContent) -> GeneratedContent = { $0 }
  ) async throws -> Answer {
    let session = session(for: model, instructions: instructions)
    let options = options(for: model)
    if let schema {
      return try await relay.stream(
        session.streamResponse(
          to: prompt, schema: schema, options: request.generationOptions,
          contextOptions: options, metadata: metadata),
        after: tokens, shape: shape)
    }
    return try await relay.stream(
      session.streamResponse(
        to: prompt, options: request.generationOptions, contextOptions: options, metadata: metadata),
      after: tokens, shape: shape)
  }

  /// A session for `model` holding the conversation so far, with its own
  /// instructions in place of the conversation's, when it has them.
  private func session(for model: some LanguageModel, instructions: Instructions?) -> LanguageModelSession {
    guard let instructions else {
      return LanguageModelSession(model: model, transcript: Transcript(entries: history))
    }
    return LanguageModelSession(
      model: model, dynamicInstructions: instructions, history: history.filter { !$0.isInstructions })
  }

  /// The request's context options, leaving out a reasoning level for a
  /// model that can't reason.
  private func options(for model: some LanguageModel) -> ContextOptions {
    ContextOptions(
      includeSchemaInPrompt: request.contextOptions.includeSchemaInPrompt,
      reasoningLevel: model.capabilities.contains(.reasoning) ? request.contextOptions.reasoningLevel : nil
    )
  }

  /// The request's metadata, without what was meant for the cascade.
  private var metadata: [String: any ConvertibleToGeneratedContent] {
    request.metadata.filter { !$0.key.hasPrefix("cascade.") }.mapValues { $0 }
  }
}

// MARK: - Relaying

/// Writes the answering models' reasoning and response into the cascade's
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
  ///
  /// - Parameters:
  ///   - tokens: What's already been relayed for this response, by another
  ///     model.
  ///   - shape: Makes the response from the model's answer so far.
  mutating func stream<Content>(
    _ stream: LanguageModelSession.ResponseStream<Content>,
    after tokens: Tokens,
    shape: (GeneratedContent) -> GeneratedContent
  ) async throws -> Answer {
    for try await snapshot in stream {
      await send(
        snapshot.transcriptEntries, content: shape(snapshot.rawContent), usage: tokens + Tokens(snapshot.usage))
    }
    return Answer(try await stream.collect())
  }

  /// Sends the rest of the response, and then what's known once it's done:
  /// each reasoning entry's signature and metadata, and the response's usage
  /// and metadata.
  ///
  /// - Parameters:
  ///   - usage: What was spent on what's sent, for relaying the last of it.
  ///   - total: The response's usage.
  mutating func finish(
    _ entries: [Transcript.Entry], content: GeneratedContent, usage: Tokens, total: Tokens,
    metadata: [String: GeneratedContent]
  ) async {
    await send(entries, content: content, usage: usage)
    for case .reasoning(let entry) in entries {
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
          input: .init(totalTokenCount: total.input, cachedTokenCount: total.cached),
          output: .init(totalTokenCount: total.output, reasoningTokenCount: total.reasoning)
        )))
    await channel.send(.response(entryID: id, action: .updateMetadata(metadata.mapValues { $0 })))
  }

  /// Sends what's changed in `entries` and `content`, on which `usage` has
  /// been spent so far.
  mutating func send(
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
/// before it; and what the request asks of the cascade.
struct Turn: Sendable {
  var request: LanguageModelExecutorGenerationRequest
  var history: [Transcript.Entry]
  var prompt: Prompt
  /// What ``Escalation/sampled(_:)`` draws by.
  var sampleKey: String
  /// Whether to answer with the intuition alone.
  var defers: Bool
  /// The intuition's answer from an earlier response, to resume from.
  var keptIntuition: GeneratedContent?

  init(_ request: LanguageModelExecutorGenerationRequest) throws {
    self.request = request
    let entries = Array(request.transcript)
    guard let index = entries.lastIndex(where: \.isPrompt), case .prompt(let prompt) = entries[index] else {
      throw CascadeError.invalidRequest("There's no prompt to answer.")
    }
    history = Array(entries[..<index])
    self.prompt = Prompt(try prompt.segments.map { try Self.prompt(for: $0, in: entries[index]) })

    let metadata = request.metadata
    if let key = metadata[Escalation.RequestKey.sampleKey] {
      guard let key = try? key.value(String.self) else {
        throw CascadeError.invalidRequest("\(Escalation.RequestKey.sampleKey) should be a string.")
      }
      sampleKey = key
    } else {
      sampleKey = try prompt.segments.map(Self.text(of:)).joined(separator: "\n")
    }
    if let defers = metadata[Escalation.RequestKey.deferring] {
      guard let defers = try? defers.value(Bool.self) else {
        throw CascadeError.invalidRequest("\(Escalation.RequestKey.deferring) should be true or false.")
      }
      self.defers = defers
    } else {
      defers = false
    }
    keptIntuition = metadata[Escalation.RequestKey.intuition]
  }

  /// A segment as text: what a sample is drawn by when no key is given.
  private static func text(of segment: Transcript.Segment) throws -> String {
    switch segment {
    case .text(let text): text.content
    case .structure(let structure): try JSON(structure.content).text
    case .attachment(let attachment): attachment.label ?? ""
    @unknown default: ""
    }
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

  fileprivate var isInstructions: Bool {
    if case .instructions = self { true } else { false }
  }
}

extension GeneratedContent {
  /// An object holding `members`, in the order of their keys.
  init(object members: [String: GeneratedContent]) {
    self.init(kind: .structure(properties: members, orderedKeys: members.keys.sorted()))
  }
}
