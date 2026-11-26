import Foundation
public import FoundationModels

/// When a ``CascadeLanguageModel`` asks its deliberation model, given what
/// its intuition answered.
///
/// ```swift
/// // When the decision model isn't sure of something.
/// .unsure(below: 0.7)
///
/// // When the probability of applying falls in the band that needs a closer
/// // look, and a tenth of what falls below it, to check what's missed.
/// .when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
///     || .when(Screening.self) { $0.apply < 0.1 }.sampled(0.1)
/// ```
///
/// A rule is a pure function of an answer. The cascade applies it as each
/// answer arrives, and ``escalates(_:schema:sampleKey:)`` applies it to one
/// you kept, so where an answer goes can be worked out again later from the
/// answer alone: after a threshold moves, say, without asking a model
/// anything again.
///
/// Rules compare as their values: `.unsure(below: 0.7)` is the same rule
/// wherever it's made. A rule of your own is the same only as itself.
public struct Escalation: Sendable, Hashable {
  private let identity: Identity
  private let condition: @Sendable (Context) throws -> Bool

  /// What a rule decides from.
  struct Context {
    var content: GeneratedContent
    var schema: GenerationSchema?
    /// What a sample is drawn by.
    var sampleKey: String
  }

  fileprivate indirect enum Identity: Hashable, Sendable {
    case unsure(below: Double)
    case always
    case custom(UUID)
    case either([Identity])
    case both([Identity])
    case sampled(Identity, rate: Double)
  }

  private init(
    _ identity: Identity = .custom(UUID()),
    _ condition: @escaping @Sendable (Context) throws -> Bool
  ) {
    self.identity = identity
    self.condition = condition
  }

  // MARK: Applying a rule

  /// Whether this rule sends `answer` to the deliberation model.
  ///
  /// - Parameters:
  ///   - answer: What the intuition answered.
  ///   - schema: The schema it answered, which ``unsure(below:)`` reads to
  ///     find the decisions. The other rules don't need it.
  ///   - sampleKey: What ``sampled(_:)`` draws by: the same key a cascade
  ///     was given under ``RequestKey/sampleKey``, or the prompt's text.
  /// - Throws: An error from a rule of your own, or when the answer isn't
  ///   the type a rule expects.
  public func escalates(
    _ answer: GeneratedContent, schema: GenerationSchema? = nil, sampleKey: String = ""
  ) throws -> Bool {
    try condition(Context(content: answer, schema: schema, sampleKey: sampleKey))
  }

  /// Whether this rule sends `answer` to the deliberation model.
  public func escalates(_ answer: some Generable, sampleKey: String = "") throws -> Bool {
    try escalates(
      answer.generatedContent, schema: type(of: answer).generationSchema, sampleKey: sampleKey)
  }

  // MARK: Rules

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
    Escalation(.unsure(below: probability)) { answer in
      guard let schema = answer.schema else { return false }
      let plan = try DecisionPlan(schema, skippingOthers: true)
      return try plan.decisions.contains { decision in
        guard let value = answer.content.value(at: decision.path) else { return false }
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
    Escalation { try condition(Content($0.content)) }
  }

  /// Escalates when `condition` says so, given the intuition's response as
  /// generated content.
  public static func when(
    _ condition: @escaping @Sendable (GeneratedContent) throws -> Bool
  ) -> Escalation {
    Escalation { try condition($0.content) }
  }

  /// Always asks the deliberation model too, to compare the two.
  public static let always = Escalation(.always) { _ in true }

  /// Escalates a fixed share of the answers this rule escalates: always the
  /// same ones, so asking again draws the same sample, and raising `rate`
  /// only adds to it.
  ///
  /// An answer is drawn when a stable hash of its sample key falls below
  /// `rate`. Pass a cascade a key that stays with what's being decided, like
  /// a listing's ID, under ``RequestKey/sampleKey``; without one, the
  /// prompt's text is the key, and a prompt written differently is drawn
  /// afresh. The hash is 64-bit FNV-1a of the key's UTF-8, finished with
  /// MurmurHash3's `fmix64`; its top 53 bits, as a fraction of 2⁵³, are the
  /// draw.
  ///
  /// ```swift
  /// // A blind second look at a tenth of what the intuition turns down.
  /// .when(Screening.self) { $0.apply < 0.1 }.sampled(0.1)
  /// ```
  public func sampled(_ rate: Double) -> Escalation {
    let base = self
    return Escalation(.sampled(identity, rate: rate)) { answer in
      try base.condition(answer) && Self.draw(answer.sampleKey) < rate
    }
  }

  /// Escalates when either rule does.
  public static func || (lhs: Escalation, rhs: Escalation) -> Escalation {
    Escalation(.either(lhs.identity.members(of: .either) + rhs.identity.members(of: .either))) {
      try lhs.condition($0) || rhs.condition($0)
    }
  }

  /// Escalates when both rules do.
  public static func && (lhs: Escalation, rhs: Escalation) -> Escalation {
    Escalation(.both(lhs.identity.members(of: .both) + rhs.identity.members(of: .both))) {
      try lhs.condition($0) && rhs.condition($0)
    }
  }

  public static func == (lhs: Escalation, rhs: Escalation) -> Bool { lhs.identity == rhs.identity }
  public func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  // MARK: Helpers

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

  /// A number in [0, 1) fixed for `key`.
  static func draw(_ key: String) -> Double {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in key.utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x0000_0100_0000_01b3
    }
    // FNV barely moves its high bits for a change near the end of a key, and
    // keys often differ only there; fmix64 spreads every bit.
    hash ^= hash >> 33
    hash &*= 0xff51_afd7_ed55_8ccd
    hash ^= hash >> 33
    hash &*= 0xc4ce_b9fe_1a85_ec53
    hash ^= hash >> 33
    return Double(hash >> 11) / Double(UInt64(1) << 53)
  }
}

extension Escalation.Identity {
  fileprivate enum Combination { case either, both }

  /// The rules a combination joins, so `a || b || c` is one combination of
  /// three, whichever way it was grouped.
  fileprivate func members(of combination: Combination) -> [Escalation.Identity] {
    switch (self, combination) {
    case (.either(let members), .either), (.both(let members), .both): members
    default: [self]
    }
  }
}

// MARK: - Keys

extension Escalation {
  /// Keys for what a ``CascadeLanguageModel`` adds to each response's
  /// metadata, beside the answering models' own.
  public enum MetadataKey {
    /// Whether the deliberation model answered (`Bool`).
    public static let escalated = "cascade.escalated"

    /// Whether the rule escalated an answer whose deliberation was
    /// deferred (`Bool`), present when the request asked to defer it.
    public static let deferred = "cascade.deferred"

    /// The intuition's answer (`GeneratedContent`), kept when the response
    /// is the deliberation model's in its place.
    public static let intuition = "cascade.intuition"

    /// The metadata of the intuition's response, an object keyed as that
    /// response's metadata was, kept when the response is the deliberation
    /// model's in its place.
    public static let intuitionMetadata = "cascade.intuition.metadata"

    /// The metadata of the deliberation model's response, an object keyed
    /// as that response's metadata was, when it answered its own part of the
    /// response.
    public static let deliberationMetadata = "cascade.deliberation.metadata"
  }

  /// Keys a request's metadata can hold to steer a ``CascadeLanguageModel``.
  ///
  /// Deferring and resuming split a cascade in two, so many answers can be
  /// had from the intuition first and deliberated afterwards, with each
  /// model kept busy, and loaded, for its whole turn:
  ///
  /// ```swift
  /// let first = try await session.respond(
  ///     to: listing, generating: Screening.self,
  ///     metadata: [Escalation.RequestKey.deferring: true, Escalation.RequestKey.sampleKey: id])
  /// // …later, for the answers whose metadata says they're deferred:
  /// let second = try await session.respond(
  ///     to: listing, generating: Screening.self,
  ///     metadata: [Escalation.RequestKey.intuition: first.rawContent, Escalation.RequestKey.sampleKey: id])
  /// ```
  public enum RequestKey {
    /// `true` to answer with the intuition alone. The response's
    /// ``MetadataKey/deferred`` says whether the rule escalated it.
    public static let deferring = "cascade.deferring"

    /// The intuition's answer from an earlier response (`GeneratedContent`),
    /// to resume from it: the rule is applied to it again, and the
    /// deliberation model asked if the rule says so. The intuition isn't
    /// asked.
    public static let intuition = "cascade.intuition"

    /// What ``Escalation/sampled(_:)`` draws by (`String`): something that
    /// stays with what's being decided, like its ID.
    public static let sampleKey = "cascade.sampleKey"
  }
}

extension GeneratedContent {
  /// The content at `path`, a property name at each level.
  func value(at path: [String]) -> GeneratedContent? {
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
