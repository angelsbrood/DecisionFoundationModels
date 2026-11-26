import Foundation
public import FoundationModels

/// When a ``CascadeLanguageModel`` asks its deliberation model, given what
/// its intuition answered.
///
/// ```swift
/// // When the decision model isn't sure of something.
/// .unsure(below: 0.7)
///
/// // When the probability of applying falls in the band that needs a closer look.
/// .when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
/// ```
///
/// Rules compare as their values: `.unsure(below: 0.7)` is the same rule
/// wherever it's made. A rule of your own is the same only as itself.
public struct Escalation: Sendable, Hashable {
  private let identity: Identity
  private let condition: @Sendable (GeneratedContent, GenerationSchema?) throws -> Bool

  private enum Identity: Hashable {
    case unsure(below: Double)
    case always
    case custom(UUID)
  }

  private init(
    _ identity: Identity = .custom(UUID()),
    _ condition: @escaping @Sendable (GeneratedContent, GenerationSchema?) throws -> Bool
  ) {
    self.identity = identity
    self.condition = condition
  }

  /// Whether the intuition's answer needs deliberating.
  func escalates(_ content: GeneratedContent, schema: GenerationSchema?) throws -> Bool {
    try condition(content, schema)
  }

  /// Escalates when the intuition isn't sure: when the likeliest answer to
  /// any ``Probability``, ``Choice`` or ``Score`` in its response has a
  /// probability below `probability`.
  ///
  /// At the default, 0.7, a yes-or-no answer between 0.3 and 0.7 goes to
  /// deliberation. It's a place to start: the right threshold depends on the
  /// model and the task, so tune it against answers you've checked. `Bool`
  /// and enum properties carry no probability, so they can't make a response
  /// unsure; neither can a response with no decisions in it.
  public static func unsure(below probability: Double = 0.7) -> Escalation {
    Escalation(.unsure(below: probability)) { content, schema in
      guard let schema else { return false }
      let plan = try DecisionPlan(schema, skippingOthers: true)
      return try plan.decisions.contains { decision in
        guard let value = content.value(at: decision.path) else { return false }
        return try likeliest(of: decision.kind, in: value).map { $0 < probability } ?? false
      }
    }
  }

  /// Escalates when `condition` says so, given the intuition's response as
  /// `Content`.
  ///
  /// - Throws: An error when the response isn't a `Content`, as when the
  ///   cascade is asked for another type.
  public static func when<Content: Generable>(
    _ type: Content.Type,
    _ condition: @escaping @Sendable (Content) throws -> Bool
  ) -> Escalation {
    Escalation { content, _ in try condition(Content(content)) }
  }

  /// Escalates when `condition` says so, given the intuition's response as
  /// generated content.
  public static func when(
    _ condition: @escaping @Sendable (GeneratedContent) throws -> Bool
  ) -> Escalation {
    Escalation { content, _ in try condition(content) }
  }

  /// Always asks the deliberation model too, to compare the two. The
  /// intuition's answer is kept in the response's metadata.
  public static let always = Escalation(.always) { _, _ in true }

  public static func == (lhs: Escalation, rhs: Escalation) -> Bool { lhs.identity == rhs.identity }
  public func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  /// The probability of a decision's likeliest answer, or `nil` for a
  /// decision that has no probabilities.
  private static func likeliest(of kind: DecisionPlan.Kind, in content: GeneratedContent) throws -> Double? {
    switch kind {
    case .probability:
      let yes = try Probability(content).value
      return max(yes, 1 - yes)
    case .choice(let outcomes), .score(let outcomes):
      let values = try Distribution.probabilities(
        of: outcomes.map(\.name), in: content, for: GeneratedContent.self)
      return values.compactMap(\.self).max()
    case .boolean, .enumeration:
      return nil
    }
  }
}

extension Escalation {
  /// Keys for what a ``CascadeLanguageModel`` adds to each response's
  /// metadata, beside the answering models' own.
  public enum MetadataKey {
    /// Whether the deliberation model answered (`Bool`).
    public static let escalated = "cascade.escalated"

    /// The intuition's answer (`GeneratedContent`), kept when the response
    /// is the deliberation model's.
    public static let intuition = "cascade.intuition"

    /// The metadata of the intuition's response, an object keyed as the
    /// response's metadata was, kept when the response is the deliberation
    /// model's.
    public static let intuitionMetadata = "cascade.intuition.metadata"
  }
}

extension GeneratedContent {
  /// The content at `path`, a property name at each level.
  fileprivate func value(at path: [String]) -> GeneratedContent? {
    var content = self
    for name in path {
      guard case .structure(let properties, _) = content.kind, let next = properties[name] else {
        return nil
      }
      content = next
    }
    return content
  }
}
