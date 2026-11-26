import Foundation
import FoundationModels

/// The options of a ``Choice``, or the levels of a ``Score``: an enum whose
/// cases name the outcomes and say when each one applies.
///
/// ```swift
/// enum Team: String, Outcome {
///   case billing, technical, account
///
///   var criterion: String {
///     switch self {
///     case .billing: "Charges, refunds, invoices and plans"
///     case .technical: "Bugs, outages and anything that won't load"
///     case .account: "Signing in, passwords and profile changes"
///     }
///   }
/// }
/// ```
///
/// The cases' order is the outcomes' order. For a ``Score``, declare the
/// levels lowest first.
public protocol Outcome: CaseIterable, Hashable, Sendable {
  /// The name the model sees and answers with. Defaults to the case's raw
  /// value, or its name.
  var name: String { get }

  /// When this outcome applies. Empty by default, which lets the name speak
  /// for itself; a ``Score``'s levels usually need one.
  var criterion: String { get }
}

extension Outcome {
  public var name: String { String(describing: self) }
  public var criterion: String { "" }
}

extension Outcome where Self: RawRepresentable, RawValue == String {
  public var name: String { rawValue }
}

/// What yes and no mean, for a yes-or-no question whose answer needs them
/// spelled out.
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
public protocol Proposition: Sendable {
  /// What it means for the answer to be yes.
  static var whenTrue: String { get }

  /// What it means for the answer to be no.
  static var whenFalse: String { get }
}

extension Proposition {
  public static var whenTrue: String { "" }
  public static var whenFalse: String { "" }
}

/// How the decision types describe themselves in a schema. A decision model
/// recognizes them by these descriptions; a generative model reads them as
/// instructions for the numbers it writes.
enum Marker {
  static let probability = "The probability that the answer is yes, and that it's no. They add up to 1."
  static let choice = "The probability of each option. They add up to 1."
  static let score = "The probability of each level, lowest first. They add up to 1."
}

/// The probabilities of a set of named outcomes, read from generated content.
enum Distribution {
  /// The properties every outcome's probability is written to.
  static func properties(
    _ outcomes: [(name: String, criterion: String)]
  ) -> [GenerationSchema.Property] {
    outcomes.map { outcome in
      GenerationSchema.Property(
        name: outcome.name,
        description: outcome.criterion.isEmpty ? nil : outcome.criterion,
        type: Double.self,
        guides: [.range(0...1)]
      )
    }
  }

  /// One probability per name, in the names' order.
  ///
  /// A decision model's probabilities are kept as it reported them. A
  /// generative model writes its own numbers; if they don't add up to 1 they
  /// are taken as weights and scaled so they do. While a response streams,
  /// partial content gives the probabilities that have arrived and `nil` for
  /// the rest.
  static func probabilities(
    of names: [String],
    in content: GeneratedContent,
    for type: Any.Type
  ) throws -> [Double?] {
    guard case .structure(let properties, _) = content.kind else {
      throw failure(type, "expected an object with a probability for each of \(list(names))")
    }
    var values: [Double?] = []
    for name in names {
      guard let property = properties[name] else {
        if content.isComplete { throw failure(type, "no probability for “\(name)”") }
        values.append(nil)
        continue
      }
      guard case .number(let value) = property.kind, value.isFinite, value >= 0 else {
        if content.isComplete {
          throw failure(type, "“\(name)” isn't a probability: \(property.jsonString)")
        }
        values.append(nil)
        continue
      }
      values.append(value)
    }
    guard content.isComplete else { return values.map { $0.map { min($0, 1) } } }

    let total = values.reduce(0) { $0 + ($1 ?? 0) }
    guard total > 0 else { throw failure(type, "every probability is 0") }
    // A decision model reports each probability to four places or so, so
    // its total can be a hair off 1. Keep those as reported.
    if (0.99...1.01).contains(total) { return values }
    return values.map { $0.map { $0 / total } }
  }

  /// One number per outcome, in the outcomes' order.
  static func content(_ probabilities: [(name: String, value: Double)]) -> GeneratedContent {
    var properties: [String: GeneratedContent] = [:]
    for (name, value) in probabilities { properties[name] = GeneratedContent(value) }
    return GeneratedContent(
      kind: .structure(properties: properties, orderedKeys: probabilities.map(\.name)))
  }

  /// Checks probabilities given in code.
  static func validate(_ values: some Collection<Double>, of type: Any.Type) {
    precondition(
      values.allSatisfy { $0.isFinite && (0...1).contains($0) },
      "Each probability of a \(type) is between 0 and 1."
    )
    precondition(
      (0.99...1.01).contains(values.reduce(0, +)),
      "The probabilities of a \(type) add up to 1."
    )
  }

  private static func failure(_ type: Any.Type, _ problem: String) -> DecodingError {
    DecodingError.dataCorrupted(
      DecodingError.Context(codingPath: [], debugDescription: "Can't read a \(type): \(problem).")
    )
  }

  private static func list(_ names: [String]) -> String {
    names.map { "“\($0)”" }.formatted(.list(type: .and))
  }
}
