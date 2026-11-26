public import FoundationModels

/// A level on an ordered scale, with the probability of each level.
///
/// ```swift
/// enum Fit: String, Outcome {
///   case poor, fair, strong
///
///   var criterion: String {
///     switch self {
///     case .poor: "Outside her field, or somewhere she can't work"
///     case .fair: "In her field, with real gaps"
///     case .strong: "Her field, her places and her level"
///     }
///   }
/// }
///
/// @Guide(description: "How well does the job fit her?")
/// var fit: Score<Fit>
/// ```
///
/// The levels come from `Level`, an ``Outcome`` whose cases are declared
/// lowest first.
public struct Score<Level: Outcome>: Sendable, Hashable {
  /// The probability of each level.
  public let probabilities: [Level: Double]

  /// Creates a score from the probability of each level. Levels you leave
  /// out have a probability of 0.
  public init(_ probabilities: [Level: Double]) {
    Distribution.validate(probabilities.values, of: Self.self)
    self.probabilities = probabilities
  }

  init(unchecked probabilities: [Level: Double]) {
    self.probabilities = probabilities
  }

  /// The expected level, from 0 for the lowest: each level's position
  /// weighted by its probability. It can fall between levels.
  public var value: Double {
    Level.allCases.enumerated().reduce(0) { $0 + Double($1.offset) * self[$1.element] }
  }

  /// The likeliest level. Of levels that are equally likely, the lowest.
  public var mostLikely: Level {
    Level.allCases.max { self[$0] < self[$1] }!
  }

  /// The probability of `level`.
  public subscript(level: Level) -> Double {
    probabilities[level, default: 0]
  }

  /// A score that a model is still writing: the probabilities that have
  /// arrived so far.
  public struct PartiallyGenerated: Sendable, Hashable, ConvertibleFromGeneratedContent {
    /// The probability of each level the model has written.
    public let probabilities: [Level: Double]

    public init(_ content: GeneratedContent) throws {
      probabilities = try Outcomes<Level>.probabilities(in: content, for: Score.self)
    }
  }
}

extension Score: Generable {
  public static var generationSchema: GenerationSchema {
    Outcomes<Level>.schema(for: Self.self, description: Marker.score)
  }

  public init(_ content: GeneratedContent) throws {
    self.init(unchecked: try Outcomes<Level>.probabilities(in: content, for: Self.self))
  }

  public var generatedContent: GeneratedContent {
    Outcomes<Level>.content(probabilities)
  }

  public func asPartiallyGenerated() -> PartiallyGenerated {
    try! PartiallyGenerated(generatedContent)
  }
}

extension Score: Codable {
  /// Encodes the score as each level's probability, keyed by the level's
  /// name.
  public func encode(to encoder: any Encoder) throws {
    try Outcomes<Level>.encode(probabilities, to: encoder)
  }

  public init(from decoder: any Decoder) throws {
    self.init(unchecked: try Outcomes<Level>.decode(from: decoder, for: Self.self))
  }
}
