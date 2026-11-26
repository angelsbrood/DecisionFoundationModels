public import FoundationModels

/// The answer to a yes-or-no question: the probability that it's yes.
///
/// Use it as a property of a `@Generable` type, with the question in its
/// guide:
///
/// ```swift
/// @Generable
/// struct Triage {
///   @Guide(description: "Is the customer asking for their money back?")
///   var refund: Probability
/// }
///
/// let triage = try await session.respond(to: ticket, generating: Triage.self).content
/// if triage.refund > 0.8 { … }
/// ```
///
/// A decision model answers with its own calibrated probability, from a
/// single forward pass. A generative model can answer the same type by writing
/// the probability down. When yes and no need spelling out, use
/// ``Probability/Of``.
public struct Probability: Sendable, Hashable {
  /// The probability that the answer is yes, from 0 to 1.
  public let value: Double

  /// Creates a probability of yes, from 0 to 1.
  public init(_ value: Double) {
    precondition(value.isFinite && (0...1).contains(value), "A probability is between 0 and 1.")
    self.value = value
  }

  /// The answer to a yes-or-no question whose yes and no mean what
  /// `Definition` says.
  ///
  /// ```swift
  /// enum CanWorkThere: Proposition {
  ///   static let whenTrue = "It's in one of her cities, or remote from one."
  ///   static let whenFalse = "It's somewhere she can't work."
  /// }
  ///
  /// @Guide(description: "Could she take the job, given where it is?")
  /// var location: Probability.Of<CanWorkThere>
  /// ```
  public struct Of<Definition: Proposition>: Sendable, Hashable {
    /// The probability that the answer is yes, from 0 to 1.
    public let value: Double

    /// Creates a probability of yes, from 0 to 1.
    public init(_ value: Double) {
      precondition(value.isFinite && (0...1).contains(value), "A probability is between 0 and 1.")
      self.value = value
    }

    /// The same probability, without its definition.
    public var probability: Probability { Probability(value) }
  }

  /// A probability that a model is still writing.
  public struct PartiallyGenerated: Sendable, Hashable, ConvertibleFromGeneratedContent {
    /// The probability of yes, once the model has written it.
    public let value: Double?

    public init(_ content: GeneratedContent) throws {
      value = try YesOrNo.value(in: content, for: Probability.self)
    }
  }
}

// MARK: - Generable

extension Probability: Generable {
  public static var generationSchema: GenerationSchema {
    YesOrNo.schema(for: Self.self, whenTrue: "", whenFalse: "")
  }

  public init(_ content: GeneratedContent) throws {
    self.init(try YesOrNo.completeValue(in: content, for: Self.self))
  }

  public var generatedContent: GeneratedContent { YesOrNo.content(value) }

  public func asPartiallyGenerated() -> PartiallyGenerated {
    try! PartiallyGenerated(generatedContent)
  }
}

extension Probability.Of: Generable {
  public typealias PartiallyGenerated = Probability.PartiallyGenerated

  public static var generationSchema: GenerationSchema {
    YesOrNo.schema(
      for: Self.self, whenTrue: Definition.whenTrue, whenFalse: Definition.whenFalse)
  }

  public init(_ content: GeneratedContent) throws {
    self.init(try YesOrNo.completeValue(in: content, for: Self.self))
  }

  public var generatedContent: GeneratedContent { YesOrNo.content(value) }

  public func asPartiallyGenerated() -> PartiallyGenerated {
    try! PartiallyGenerated(generatedContent)
  }
}

/// What ``Probability`` and ``Probability/Of`` share: a probability for yes
/// and for no.
enum YesOrNo {
  static func schema(
    for type: any Generable.Type,
    whenTrue: String,
    whenFalse: String
  ) -> GenerationSchema {
    GenerationSchema(
      type: type,
      description: Marker.probability,
      properties: Distribution.properties([(name: "yes", criterion: whenTrue), (name: "no", criterion: whenFalse)])
    )
  }

  /// The probability of yes. `nil` only while the content is partial and
  /// neither number has arrived.
  static func value(in content: GeneratedContent, for type: Any.Type) throws -> Double? {
    let values = try Distribution.probabilities(of: ["yes", "no"], in: content, for: type)
    switch (values[0], values[1]) {
    case (let yes?, _): return yes
    case (nil, let no?): return 1 - no
    case (nil, nil): return nil
    }
  }

  /// The probability of yes, from complete content.
  static func completeValue(in content: GeneratedContent, for type: Any.Type) throws -> Double {
    guard let value = try value(in: content, for: type) else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: [], debugDescription: "Can't read a \(type): no probability yet."))
    }
    return value
  }

  static func content(_ value: Double) -> GeneratedContent {
    Distribution.content([(name: "yes", value: value), (name: "no", value: 1 - value)])
  }
}

// MARK: - Conveniences

extension Probability: Comparable {
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

extension Probability.Of: Comparable {
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

extension Probability: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral {
  public init(floatLiteral value: Double) { self.init(value) }
  public init(integerLiteral value: Int) { self.init(Double(value)) }
}

extension Probability.Of: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral {
  public init(floatLiteral value: Double) { self.init(value) }
  public init(integerLiteral value: Int) { self.init(Double(value)) }
}

extension Probability: Codable {
  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer().decode(Double.self)
    guard value.isFinite, (0...1).contains(value) else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: decoder.codingPath, debugDescription: "\(value) isn't a probability."))
    }
    self.init(value)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}

extension Probability.Of: Codable {
  public init(from decoder: any Decoder) throws {
    self.init(try Probability(from: decoder).value)
  }

  public func encode(to encoder: any Encoder) throws {
    try probability.encode(to: encoder)
  }
}
