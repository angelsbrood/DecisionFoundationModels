public import FoundationModels

/// One of several options, with the probability of each.
///
/// ```swift
/// @Generable
/// struct Triage {
///   @Guide(description: "Which team should handle the ticket?")
///   var team: Choice<Team>
/// }
///
/// switch triage.team.value {
/// case .billing where triage.team[.billing] > 0.9: …
/// }
/// ```
///
/// The options and what each one covers come from `Option`, an ``Outcome``.
/// For several things that can be true at once, ask one ``Probability`` each.
public struct Choice<Option: Outcome>: Sendable, Hashable {
  /// The probability of each option.
  public let probabilities: [Option: Double]

  /// Creates a choice from the probability of each option. Options you leave
  /// out have a probability of 0.
  public init(_ probabilities: [Option: Double]) {
    Distribution.validate(probabilities.values, of: Self.self)
    self.probabilities = probabilities
  }

  init(unchecked probabilities: [Option: Double]) {
    self.probabilities = probabilities
  }

  /// The likeliest option. Of options that are equally likely, the first.
  public var value: Option {
    Option.allCases.max { self[$0] < self[$1] }!
  }

  /// The probability of `option`.
  public subscript(option: Option) -> Double {
    probabilities[option, default: 0]
  }

  /// A choice that a model is still writing: the probabilities that have
  /// arrived so far.
  public struct PartiallyGenerated: Sendable, Hashable, ConvertibleFromGeneratedContent {
    /// The probability of each option the model has written.
    public let probabilities: [Option: Double]

    public init(_ content: GeneratedContent) throws {
      probabilities = try Outcomes<Option>.probabilities(in: content, for: Choice.self)
    }
  }
}

extension Choice: Generable {
  public static var generationSchema: GenerationSchema {
    Outcomes<Option>.schema(for: Self.self, description: Marker.choice)
  }

  public init(_ content: GeneratedContent) throws {
    self.init(unchecked: try Outcomes<Option>.probabilities(in: content, for: Self.self))
  }

  public var generatedContent: GeneratedContent {
    Outcomes<Option>.content(probabilities)
  }

  public func asPartiallyGenerated() -> PartiallyGenerated {
    try! PartiallyGenerated(generatedContent)
  }
}

extension Choice: Codable {
  /// Encodes the choice as each option's probability, keyed by the option's
  /// name.
  public func encode(to encoder: any Encoder) throws {
    try Outcomes<Option>.encode(probabilities, to: encoder)
  }

  public init(from decoder: any Decoder) throws {
    self.init(unchecked: try Outcomes<Option>.decode(from: decoder, for: Self.self))
  }
}

/// What ``Choice`` and ``Score`` share: a probability for each case of an
/// ``Outcome``.
enum Outcomes<Value: Outcome> {
  static func schema(for type: any Generable.Type, description: String) -> GenerationSchema {
    GenerationSchema(
      type: type,
      description: description,
      properties: Distribution.properties(Value.allCases.map { ($0.name, $0.criterion) })
    )
  }

  static func probabilities(
    in content: GeneratedContent,
    for type: Any.Type
  ) throws -> [Value: Double] {
    let cases = Array(Value.allCases)
    let values = try Distribution.probabilities(of: cases.map(\.name), in: content, for: type)
    var probabilities: [Value: Double] = [:]
    for (outcome, value) in zip(cases, values) where value != nil {
      probabilities[outcome] = value
    }
    return probabilities
  }

  static func content(_ probabilities: [Value: Double]) -> GeneratedContent {
    Distribution.content(Value.allCases.map { ($0.name, probabilities[$0, default: 0]) })
  }

  static func encode(_ probabilities: [Value: Double], to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(
      Dictionary(
        Value.allCases.map { ($0.name, probabilities[$0, default: 0]) },
        uniquingKeysWith: { first, _ in first }))
  }

  static func decode(from decoder: any Decoder, for type: Any.Type) throws -> [Value: Double] {
    let byName = try decoder.singleValueContainer().decode([String: Double].self)
    var probabilities: [Value: Double] = [:]
    for outcome in Value.allCases {
      guard let value = byName[outcome.name] else { continue }
      guard value.isFinite, (0...1).contains(value) else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: decoder.codingPath,
            debugDescription: "“\(outcome.name)” has \(value), which isn't a probability."))
      }
      probabilities[outcome] = value
    }
    let unknown = Set(byName.keys).subtracting(Value.allCases.map(\.name))
    guard unknown.isEmpty else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "\(type) has no outcome named \(unknown.sorted().map { "“\($0)”" }.joined(separator: ", "))."
        ))
    }
    return probabilities
  }
}
