public import Foundation
public import FoundationModels

/// A `LanguageModel` backed by a decision model, through the
/// [System One API](https://docs.typesafe.ai/api/system-one).
///
/// A decision model doesn't write text. It reads a state and answers typed
/// questions about it, with a probability for every allowed answer, in one
/// forward pass. This model asks those questions with the Foundation
/// Models framework's own parts:
///
/// - The `@Generable` type you ask for holds the questions. Each
///   ``Probability``, ``Choice`` or ``Score`` property is one, and its guide
///   is the question. `Bool` and string-enum properties work too, and get
///   the likelier answer.
/// - The prompt is the state: the thing being decided about.
/// - The session's instructions frame every question, or join the state to
///   be read once (see ``InstructionsPlacement``).
///
/// ```swift
/// let model = SystemOneLanguageModel(
///     name: "clef-oQ4e",
///     url: URL(string: "http://my-mac.local:8000/v1")!,
///     apiKey: apiKey, // read from the Keychain
///     server: .omlx
/// )
///
/// let session = LanguageModelSession(model: model)
/// let triage = try await session.respond(to: ticket, generating: Triage.self).content
/// ```
///
/// Each response decides about the latest prompt alone; earlier prompts and
/// responses aren't part of the state. To decide about a conversation, put
/// the conversation in the prompt.
public struct SystemOneLanguageModel: Sendable, LanguageModel {
  /// The model's name, sent in the `model` field of each request.
  public var name: String

  /// The server's base URL. `/v1/systemone` is appended, or just
  /// `/systemone` when the URL already has a version segment such as `v1`.
  /// A URL that already ends in `/systemone` is used as it is.
  public var url: URL

  /// What the server supports beyond the System One API.
  public var server: Server

  /// Where the session's instructions go in each request.
  public var instructionsPlacement: InstructionsPlacement

  /// Headers added to every request, on top of the defaults.
  public var additionalHeaders: [String: String]

  /// One session for every request, so connections to the server are reused.
  let urlSession: URLSession

  /// Creates a model backed by a System One server.
  ///
  /// - Parameters:
  ///   - name: The model's name, as the server lists it.
  ///   - url: The server's base URL, for example
  ///     `http://my-mac.local:8000/v1`.
  ///   - apiKey: An API key, sent as a bearer token.
  ///   - server: What the server supports beyond the System One API.
  ///     Defaults to ``Server/standard``.
  ///   - instructionsPlacement: Where the session's instructions go.
  ///     Defaults to ``InstructionsPlacement/questions``.
  ///   - additionalHeaders: Headers to merge on top of the defaults. An
  ///     `Authorization` header here wins over `apiKey`.
  ///   - urlSessionConfiguration: Configures the `URLSession` that sends
  ///     requests. When `nil`, an ephemeral configuration is used.
  public init(
    name: String,
    url: URL,
    apiKey: String? = nil,
    server: Server = .standard,
    instructionsPlacement: InstructionsPlacement = .questions,
    additionalHeaders: [String: String] = [:],
    urlSessionConfiguration: URLSessionConfiguration? = nil
  ) {
    self.name = name
    self.url = url
    self.server = server
    self.instructionsPlacement = instructionsPlacement
    var headers = additionalHeaders
    if let apiKey, !apiKey.isEmpty, headers["Authorization"] == nil {
      headers["Authorization"] = "Bearer \(apiKey)"
    }
    self.additionalHeaders = headers
    self.urlSession = URLSession(configuration: urlSessionConfiguration ?? .ephemeral)
  }

  public var capabilities: LanguageModelCapabilities {
    server.acceptsImages
      ? LanguageModelCapabilities([.guidedGeneration, .vision])
      : LanguageModelCapabilities([.guidedGeneration])
  }

  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      modelName: name,
      endpoint: Self.endpoint(for: url),
      headers: additionalHeaders,
      server: server,
      instructionsPlacement: instructionsPlacement,
      urlSession: urlSession
    )
  }

  static func endpoint(for url: URL) -> URL {
    if url.lastPathComponent == "systemone" { return url }
    let isVersioned = url.pathComponents.contains { $0.wholeMatch(of: /v\d+/) != nil }
    return url.appending(path: isVersioned ? "systemone" : "v1/systemone")
  }
}

// MARK: - Server

extension SystemOneLanguageModel {
  /// What a server supports beyond the System One API.
  public struct Server: Hashable, Sendable {
    /// Prompts can include images, sent as data URIs in an `images` field.
    let acceptsImages: Bool
    /// Requests carry `truncate: false`, so the server reports a state too
    /// long for the model instead of shortening it.
    let reportsOverflow: Bool
    /// Prewarming sends a small request that loads the model.
    let loadsOnPrewarm: Bool

    /// The System One API as TypeSafe defines it, which most servers
    /// implement: text and structured states.
    public static let standard = Server(
      acceptsImages: false, reportsOverflow: false, loadsOnPrewarm: false)

    /// [oMLX](https://github.com/jundot/omlx), which also takes images
    /// (for models with a vision tower), reports a state too long for Clef as
    /// `LanguageModelError.contextSizeExceeded` rather than silently cutting
    /// it to fit, and loads the model when you prewarm a session.
    public static let omlx = Server(
      acceptsImages: true, reportsOverflow: true, loadsOnPrewarm: true)
  }
}

// MARK: - Instructions

extension SystemOneLanguageModel {
  /// Where a session's instructions go in each request.
  ///
  /// A System One request has a state and questions, and nothing else to hold
  /// instructions. Put before every question, they're read once per question,
  /// which suits a sentence or two. Long material, like a description of who
  /// you're screening for, belongs in the state, where it's read once:
  ///
  /// ```swift
  /// let model = SystemOneLanguageModel(
  ///     name: "clef-oQ4e", url: server, apiKey: apiKey, server: .omlx,
  ///     instructionsPlacement: .state(key: "candidate", promptKey: "listing")
  /// )
  /// // The state is {"candidate": <the instructions>, "listing": <the prompt>}.
  /// ```
  public enum InstructionsPlacement: Hashable, Sendable {
    /// Before each question's own instructions, as its frame.
    case questions

    /// Once, in the state, under `key`. A `Generable` prompt's fields go
    /// beside the instructions; any other prompt goes beside them under
    /// `promptKey`. Without instructions, the state is the prompt alone.
    case state(key: String, promptKey: String = "prompt")

    /// The frame for each question and the state, given the instructions
    /// and the prompt's state.
    func place(_ instructions: String?, in state: JSON) throws -> (frame: String?, state: JSON) {
      guard case .state(let key, let promptKey) = self else { return (instructions, state) }
      guard let instructions else { return (nil, state) }
      let placed = (key: key, value: JSON.string(instructions))
      if case .object(let members) = state {
        guard !members.contains(where: { $0.key == key }) else {
          throw RequestError.invalidRequest(
            "The prompt already has a “\(key)” field, where the instructions go.")
        }
        return (nil, .object([placed] + members))
      }
      guard promptKey != key else {
        throw RequestError.invalidRequest(
          "The instructions and the prompt can't both go under “\(key)”.")
      }
      return (nil, .object([placed, (key: promptKey, value: state)]))
    }
  }
}

// MARK: - Metadata

extension SystemOneLanguageModel {
  /// Keys for what this model adds to each response's metadata.
  ///
  /// ```swift
  /// if case .response(let response)? = session.transcript.last {
  ///   let answers = response.metadata[SystemOneLanguageModel.MetadataKey.answers]
  /// }
  /// ```
  public enum MetadataKey {
    /// The model that answered, as the server names it (`String`).
    public static let model = "systemone.model"

    /// The questions the model was asked, keyed by ID (`GeneratedContent`):
    /// what the schema, the instructions and the guides became.
    public static let questions = "systemone.questions"

    /// The answers as the server sent them (`GeneratedContent`), including
    /// figures the decision types don't carry, such as each answer's
    /// `confidence`. Servers compute confidence differently, so the decision
    /// types leave it out; read it here to see a server's own.
    public static let answers = "systemone.answers"
  }
}

// MARK: - Answers kept

extension SystemOneLanguageModel {
  /// The content a response to `schema` holds, written from the answers a
  /// server sent for it, as a response's metadata keeps them under
  /// ``MetadataKey/answers``.
  ///
  /// Keep a decision model's answers as the server sent them, and this
  /// turns them back into the response: to apply an ``Escalation`` to them
  /// again, or to resume a cascade from them.
  ///
  /// - Throws: ``RequestError/invalidAnswer(_:)`` when an answer is missing
  ///   or doesn't fit its question, and ``RequestError/unsupportedSchema(_:)``
  ///   when the schema asks for something a decision model can't answer.
  public static func content(of schema: GenerationSchema, answers: GeneratedContent) throws -> GeneratedContent {
    try DecisionPlan(schema).content(from: JSON(answers)).generatedContent
  }
}

// MARK: - Errors

extension SystemOneLanguageModel {
  /// Why a request couldn't be made, or its answers couldn't be used.
  public enum RequestError: LocalizedError, Sendable, Equatable {
    /// The request asked for text. A decision model answers questions, so
    /// ask for a `Generable` type with ``Probability``, ``Choice`` or
    /// ``Score`` properties.
    case schemaRequired

    /// The schema asks for something a decision model can't answer. The
    /// description names the property.
    case unsupportedSchema(String)

    /// The transcript can't be made into a request.
    case invalidRequest(String)

    /// An answer is missing, or doesn't fit its question. Nothing is filled
    /// in for it.
    case invalidAnswer(String)

    /// The server's reply isn't a System One response.
    case invalidResponse(String)

    public var errorDescription: String? {
      switch self {
      case .schemaRequired:
        "A decision model can't write text. Ask for a Generable type, with Probability, Choice or Score properties."
      case .unsupportedSchema(let description), .invalidRequest(let description),
        .invalidAnswer(let description), .invalidResponse(let description):
        description
      }
    }
  }

  /// An error the server reported.
  public struct ServerError: LocalizedError, Sendable, Equatable {
    /// The HTTP status code. `nil` when the error arrived in the body of a
    /// response already under way, as oMLX reports failures of long
    /// requests.
    public var statusCode: Int?

    /// The server's explanation.
    public var message: String

    /// The error's category, when the server gives one (for example
    /// `"authentication_error"`).
    public var type: String?

    /// A short machine-readable code, when the server gives one.
    public var code: String?

    public init(statusCode: Int?, message: String, type: String? = nil, code: String? = nil) {
      self.statusCode = statusCode
      self.message = message
      self.type = type
      self.code = code
    }

    public var errorDescription: String? { message }
  }
}

// MARK: - Executor

extension SystemOneLanguageModel {
  public struct Executor: LanguageModelExecutor {
    public typealias Model = SystemOneLanguageModel

    private let configuration: Configuration

    public init(configuration: Configuration) {
      self.configuration = configuration
    }

    public struct Configuration: Hashable, Sendable {
      fileprivate let modelName: String
      fileprivate let endpoint: URL
      fileprivate let headers: [String: String]
      fileprivate let server: Server
      fileprivate let instructionsPlacement: InstructionsPlacement
      fileprivate let urlSession: URLSession

      public static func == (lhs: Configuration, rhs: Configuration) -> Bool {
        lhs.modelName == rhs.modelName
          && lhs.endpoint == rhs.endpoint
          && lhs.headers == rhs.headers
          && lhs.server == rhs.server
          && lhs.instructionsPlacement == rhs.instructionsPlacement
      }

      public func hash(into hasher: inout Hasher) {
        hasher.combine(modelName)
        hasher.combine(endpoint)
        hasher.combine(headers)
        hasher.combine(server)
        hasher.combine(instructionsPlacement)
      }
    }

    private var client: SystemOneClient {
      let headers = [
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": Bundle.main.bundleIdentifier ?? "DecisionFoundationModels",
      ].merging(configuration.headers) { _, custom in custom }
      return SystemOneClient(
        endpoint: configuration.endpoint,
        headers: headers,
        session: configuration.urlSession
      )
    }

    public func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: SystemOneLanguageModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
      guard let schema = request.schema else { throw RequestError.schemaRequired }
      let plan = try DecisionPlan(schema)
      let input = try DecisionInput(
        request.transcript, acceptsImages: configuration.server.acceptsImages)
      let placed = try configuration.instructionsPlacement.place(input.instructions, in: input.state)
      let questions = try plan.questions(instructions: placed.frame)

      let reply = try await client.decide(
        body(state: placed.state, questions: questions, images: input.images))
      let content = try plan.content(from: reply.answers)
      try Task.checkCancellation()

      // A decision model generates no tokens: the answer arrives whole.
      let entryID = UUID().uuidString
      await channel.send(
        .response(entryID: entryID, action: .appendText(content.text, tokenCount: 0)))
      if let inputTokens = reply.inputTokens {
        await channel.send(
          .response(
            entryID: entryID,
            action: .updateUsage(
              input: .init(totalTokenCount: inputTokens, cachedTokenCount: 0),
              output: .init(totalTokenCount: reply.outputTokens ?? 0, reasoningTokenCount: 0)
            )
          ))
      }
      var metadata: [String: any ConvertibleToGeneratedContent] = [
        MetadataKey.questions: questions.generatedContent,
        MetadataKey.answers: reply.answers.generatedContent,
      ]
      if let name = reply.model { metadata[MetadataKey.model] = name }
      await channel.send(.response(entryID: entryID, action: .updateMetadata(metadata)))
    }

    /// On oMLX, loads the model ahead of the first request with a small
    /// one. Elsewhere, prewarming does nothing: a hosted server's requests
    /// cost money, and it keeps its models loaded.
    public func prewarm(model: SystemOneLanguageModel, transcript: Transcript) {
      guard configuration.server.loadsOnPrewarm else { return }
      let warmup = body(
        state: .string(""),
        questions: .object([
          (key: "ready", value: .object([
            (key: "type", value: .string("noul")),
            (key: "instructions", value: .string("Is the state empty?")),
          ]))
        ]),
        images: []
      )
      let client = client
      Task {
        // Best effort: a failed warm-up surfaces on the first real request.
        _ = try? await client.decide(warmup)
      }
    }

    private func body(state: JSON, questions: JSON, images: [String]) -> JSON {
      var members: [(key: String, value: JSON)] = [
        (key: "model", value: .string(configuration.modelName)),
        (key: "state", value: state),
        (key: "questions", value: questions),
      ]
      if !images.isEmpty {
        members.append((key: "images", value: .array(images.map(JSON.string))))
      }
      if configuration.server.reportsOverflow {
        members.append((key: "truncate", value: .bool(false)))
      }
      return .object(members)
    }
  }
}
