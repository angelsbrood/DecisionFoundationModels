import CoreGraphics
@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Synchronization
import Testing

// MARK: - A rubric for job listings

enum CanWorkThere: Proposition {
  static let whenTrue = "It's in one of her cities, or remote from one."
  static let whenFalse = "It's somewhere she can't work."
}

enum Discipline: String, Outcome {
  case brand, product, strategy

  var criterion: String {
    switch self {
    case .brand: "Identity, campaigns and packaging"
    case .product: "Apps, websites and interfaces"
    case .strategy: ""
    }
  }
}

enum Fit: String, Outcome {
  case poor, fair, strong

  var criterion: String {
    switch self {
    case .poor: "Outside her field, or somewhere she can't work"
    case .fair: "In her field, with real gaps"
    case .strong: "Her field, her places and her level"
    }
  }
}

@Generable
enum Seniority {
  case junior, senior, principal
}

@Generable
struct CompanyChecks {
  @Guide(description: "Is it a design studio or an agency?")
  var studio: Probability
}

@Generable(description: "A screening of one job listing.")
struct Screening {
  @Guide(description: "Should she apply?")
  var apply: Probability
  @Guide(description: "Could she take the job, given where it is?")
  var location: Probability.Of<CanWorkThere>
  @Guide(description: "What kind of design is it?")
  var discipline: Choice<Discipline>
  @Guide(description: "How well does it fit her?")
  var fit: Score<Fit>
  @Guide(description: "How senior is the role?")
  var seniority: Seniority
  @Guide(description: "Does it give a salary?")
  var listsSalary: Bool
  @Guide(description: "About the company.")
  var company: CompanyChecks
}

@Generable
struct Listing {
  var title: String
  var company: String
}

/// What oMLX's Clef answers for a ``Screening``, rounded the way Clef rounds.
let screeningAnswers = #"""
  {
    "model": "clef-oQ4e",
    "answers": {
      "apply": {"type": "noul", "noul": 0.8312},
      "location": {"type": "noul", "noul": 0.9},
      "discipline": {"type": "choice", "choice": "brand", "confidence": 0.7,
        "probabilities": {"brand": 0.7, "product": 0.1, "strategy": 0.2}},
      "fit": {"type": "score", "score": 1.5, "confidence": 0.6,
        "legend": {"0": "Outside her field, or somewhere she can't work",
          "1": "In her field, with real gaps", "2": "Her field, her places and her level"},
        "probabilities": {"0": 0.1, "1": 0.3, "2": 0.6}},
      "seniority": {"type": "choice", "choice": "senior", "confidence": 0.5,
        "probabilities": {"junior": 0.2, "senior": 0.5, "principal": 0.3}},
      "listsSalary": {"type": "noul", "noul": 0.35},
      "company.studio": {"type": "noul", "noul": 0.9944}
    },
    "usage": {"input_tokens": 1834, "output_tokens": 0}
  }
  """#

// MARK: - A mock System One server

final class MockServer: URLProtocol, @unchecked Sendable {
  struct Reply: Sendable {
    var status = 200
    var body: String
    var headers: [String: String] = [:]
  }

  nonisolated(unsafe) static var reply = Reply(body: "{}")
  nonisolated(unsafe) static var requests: [URLRequest] = []

  static func reset(_ reply: Reply) {
    self.reply = reply
    requests = []
  }

  static var lastRequest: URLRequest {
    get throws { try #require(requests.last) }
  }

  /// The last request's body.
  static var body: JSON {
    get throws { try JSON(parsing: try #require(lastRequest.httpBody)) }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "systemone.test"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    // URLSession hands protocols the body as a stream; read it back.
    var request = request
    if let stream = request.httpBodyStream {
      stream.open()
      var body = Data()
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
      defer { buffer.deallocate() }
      while stream.hasBytesAvailable {
        let count = stream.read(buffer, maxLength: 4096)
        if count > 0 { body.append(buffer, count: count) }
      }
      stream.close()
      request.httpBody = body
    }
    Self.requests.append(request)
    let reply = Self.reply
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: reply.status,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"].merging(reply.headers) { $1 }
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

func makeModel(
  url: String = "https://systemone.test/v1",
  apiKey: String? = "test-key",
  server: SystemOneLanguageModel.Server = .standard,
  instructionsPlacement: SystemOneLanguageModel.InstructionsPlacement = .questions,
  headers: [String: String] = [:]
) -> SystemOneLanguageModel {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [MockServer.self]
  return SystemOneLanguageModel(
    name: "clef-oQ4e",
    url: URL(string: url)!,
    apiKey: apiKey,
    server: server,
    instructionsPlacement: instructionsPlacement,
    additionalHeaders: headers,
    urlSessionConfiguration: configuration
  )
}

/// A small solid image.
func makeImage(width: Int = 8, height: Int = 4) -> CGImage {
  let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  return context.makeImage()!
}

// MARK: - A generative model that writes what it's told

/// Stands in for a generative model answering the same types, the way the
/// on-device model or an oMLX chat model would.
struct ScriptedModel: LanguageModel {
  struct Configuration: Hashable, Sendable {
    /// The text to write, in pieces.
    var chunks: [String]
    /// Reasoning to write first, in pieces.
    var reasoning: [String]
    /// How long to wait before each piece, as a model thinking would.
    var pacing: Duration?
    /// A signature for the reasoning, as some providers give.
    var signature: Data?

    var key: String { (chunks + ["|"] + reasoning).joined() }
  }

  var executorConfiguration: Configuration

  init(
    writing text: String, inPiecesOf size: Int? = nil, reasoning: String? = nil, signature: Data? = nil,
    pacing: Duration? = nil
  ) {
    func pieces(_ text: String) -> [String] {
      let size = size ?? max(text.count, 1)
      var pieces: [String] = []
      var rest = Substring(text)
      while !rest.isEmpty {
        pieces.append(String(rest.prefix(size)))
        rest = rest.dropFirst(size)
      }
      return pieces
    }
    executorConfiguration = Configuration(
      chunks: pieces(text), reasoning: reasoning.map(pieces) ?? [], pacing: pacing, signature: signature)
  }

  var capabilities: LanguageModelCapabilities {
    executorConfiguration.reasoning.isEmpty
      ? LanguageModelCapabilities([.guidedGeneration])
      : LanguageModelCapabilities([.guidedGeneration, .reasoning])
  }

  /// What a script was asked.
  struct Asked: Sendable {
    /// The latest prompt, as text.
    var prompt: String
    /// The instructions, as text.
    var instructions: String?
    /// The schema's title and description, when there's a schema.
    var schema: String?
    var schemaDescription: String?
    /// The request's metadata keys.
    var metadataKeys: [String]
  }

  /// What each script was last asked, by the text it writes.
  static let asked = Mutex<[String: Asked]>([:])

  /// What this model was last asked.
  var lastAsked: Asked? {
    let key = executorConfiguration.key
    return Self.asked.withLock { $0[key] }
  }

  /// The latest prompt this model was asked, as text.
  var lastPrompt: String? { lastAsked?.prompt }

  struct Executor: LanguageModelExecutor {
    typealias Model = ScriptedModel
    let configuration: Configuration

    init(configuration: Configuration) {
      self.configuration = configuration
    }

    func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: ScriptedModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
      func text(of segments: [Transcript.Segment]) -> String {
        segments.map { segment in
          switch segment {
          case .text(let text): text.content
          case .structure(let structure): structure.content.jsonString
          default: "(attachment)"
          }
        }.joined(separator: "\n")
      }
      if case .prompt(let prompt)? = request.transcript.last(where: { if case .prompt = $0 { true } else { false } }) {
        var instructions: String?
        if case .instructions(let entry)? = request.transcript.first(where: {
          if case .instructions = $0 { true } else { false }
        }) {
          instructions = text(of: entry.segments)
        }
        var title: String?
        var description: String?
        if let schema = request.schema, let json = try? JSON(parsing: JSONEncoder().encode(schema)) {
          title = json["title"]?.string
          description = json["description"]?.string
        }
        let asked = Asked(
          prompt: text(of: prompt.segments), instructions: instructions, schema: title,
          schemaDescription: description, metadataKeys: request.metadata.keys.sorted())
        ScriptedModel.asked.withLock { $0[configuration.key] = asked }
      }
      let reasoningID = UUID().uuidString
      for piece in configuration.reasoning {
        if let pacing = configuration.pacing { try await Task.sleep(for: pacing) }
        await channel.send(.reasoning(entryID: reasoningID, action: .appendText(piece, tokenCount: 1)))
      }
      if let signature = configuration.signature {
        await channel.send(.reasoning(entryID: reasoningID, action: .updateSignature(signature, tokenCount: 0)))
      }
      let entryID = UUID().uuidString
      for chunk in configuration.chunks {
        if let pacing = configuration.pacing { try await Task.sleep(for: pacing) }
        await channel.send(.response(entryID: entryID, action: .appendText(chunk, tokenCount: 1)))
      }
      await channel.send(
        .response(
          entryID: entryID,
          action: .updateUsage(
            input: .init(totalTokenCount: 100, cachedTokenCount: 0),
            output: .init(totalTokenCount: 40, reasoningTokenCount: configuration.reasoning.isEmpty ? 0 : 25)
          )))
      await channel.send(.response(entryID: entryID, action: .updateMetadata(["scripted.model": "scripted"])))
    }
  }
}

extension Transcript.Entry {
  var response: Transcript.Response? {
    if case .response(let response) = self { response } else { nil }
  }

  var reasoningEntry: Transcript.Reasoning? {
    if case .reasoning(let reasoning) = self { reasoning } else { nil }
  }
}
