import Foundation
import FoundationModels

/// What a schema asks of a decision model: a question for every decision in
/// it, and how each answer goes back into the content the schema describes.
///
/// Decisions are the decision types (``Probability``, ``Probability/Of``,
/// ``Choice`` and ``Score``), plus `Bool`s and string enums, which get the
/// likelier answer. They can sit at the root of the schema or anywhere in a
/// tree of `@Generable` structs. Anything else, a decision model can't
/// write.
struct DecisionPlan: Sendable {
  struct Decision: Sendable {
    /// The property names from the root to the decision. Empty when the
    /// decision is the whole schema.
    var path: [String]
    var kind: Kind
    /// Every description on the way to the decision, outermost first: the
    /// enclosing types' and properties', then the decision's own guide.
    var framing: [String]

    /// The question's ID in a request: its path, or `answer` at the root.
    var id: String { path.isEmpty ? "answer" : path.joined(separator: ".") }
  }

  enum Kind: Sendable, Equatable {
    /// A ``Probability``: written as `{"yes": p, "no": 1 - p}`.
    case probability(whenTrue: String, whenFalse: String)
    /// A ``Choice``: each option's probability, keyed by name.
    case choice([Outcome])
    /// A ``Score``: each level's probability, keyed by name, lowest first.
    case score([Outcome])
    /// A `Bool`: the likelier answer.
    case boolean
    /// A string enum: the likeliest case.
    case enumeration([String])
  }

  struct Outcome: Sendable, Equatable {
    var name: String
    var criterion: String
  }

  /// The shape of the content: objects of decisions, as the schema nests
  /// them.
  indirect enum Shape: Sendable {
    case object([(name: String, shape: Shape)])
    case decision(Int)
  }

  var decisions: [Decision]
  var shape: Shape

  /// Reads `schema`.
  ///
  /// - Parameter skippingOthers: Whether to pass over what a decision model
  ///   can't write, to find the decisions in a schema a generative model
  ///   answers. Otherwise it's an error.
  /// - Throws: ``SystemOneLanguageModel/RequestError/unsupportedSchema(_:)``
  ///   naming the first property a decision model can't write.
  init(_ schema: GenerationSchema, skippingOthers: Bool = false) throws {
    let root = try JSON(parsing: JSONEncoder().encode(schema))
    var reader = Reader(definitions: root["$defs"] ?? .object([]), skipsOthers: skippingOthers)
    shape = try reader.visit(root, path: [], framing: [])
    decisions = reader.decisions
    guard !decisions.isEmpty || skippingOthers else {
      throw SystemOneLanguageModel.RequestError.unsupportedSchema(
        "The schema has nothing for a decision model to decide.")
    }
    var ids = Set<String>()
    for decision in decisions where !ids.insert(decision.id).inserted {
      throw SystemOneLanguageModel.RequestError.unsupportedSchema(
        "Two decisions would share the question ID “\(decision.id)”.")
    }
  }

  private struct Reader {
    let definitions: JSON
    let skipsOthers: Bool
    var decisions: [Decision] = []

    mutating func visit(_ raw: JSON, path: [String], framing: [String]) throws -> Shape {
      do {
        return try read(raw, path: path, framing: framing)
      } catch SystemOneLanguageModel.RequestError.unsupportedSchema(_) where skipsOthers {
        return .object([])
      }
    }

    private mutating func read(_ raw: JSON, path: [String], framing: [String]) throws -> Shape {
      let (node, guide) = try resolve(raw, at: path)
      let description = node["description"]?.string
      let types = Self.types(of: node)

      func decision(_ kind: Kind, framedBy own: String?) -> Shape {
        let framing = framing + [own].compactMap(\.self).filter { !$0.isEmpty }
        decisions.append(Decision(path: path, kind: kind, framing: framing))
        return .decision(decisions.count - 1)
      }

      if types == ["object"] {
        if description == Marker.probability {
          let outcomes = Self.outcomes(of: node)
          return decision(
            .probability(
              whenTrue: outcomes.first { $0.name == "yes" }?.criterion ?? "",
              whenFalse: outcomes.first { $0.name == "no" }?.criterion ?? ""),
            framedBy: guide)
        }
        if description == Marker.choice {
          return decision(.choice(try Self.outcomes(of: node, at: path, kind: "choice")), framedBy: guide)
        }
        if description == Marker.score {
          return decision(.score(try Self.outcomes(of: node, at: path, kind: "score")), framedBy: guide)
        }
        let inner = framing + [guide ?? description].compactMap(\.self).filter { !$0.isEmpty }
        var children: [(name: String, shape: Shape)] = []
        for name in Self.order(of: node) {
          guard let child = node["properties"]?[name] else { continue }
          children.append((name: name, shape: try visit(child, path: path + [name], framing: inner)))
        }
        return .object(children)
      }
      if types == ["boolean"] {
        return decision(.boolean, framedBy: guide ?? description)
      }
      if types == ["string"], case .array(let values)? = node["enum"], !values.isEmpty {
        let cases = values.compactMap(\.string)
        guard cases.count == values.count else {
          throw unsupported(path, "lists options that aren't names", advice: "Use a Choice.")
        }
        return decision(.enumeration(cases), framedBy: guide ?? description)
      }
      if types == ["string"] {
        throw unsupported(path, "is free text", advice: "Ask for a Probability, a Choice or a Score.")
      }
      if types == ["array"] {
        throw unsupported(
          path, "is a list",
          advice: "Ask a Probability for each thing that could be true, or a Choice of one.")
      }
      if types == ["number"] || types == ["integer"] {
        throw unsupported(
          path, "is a number", advice: "Ask for a Probability, or a Score on a scale of named levels.")
      }
      throw SystemOneLanguageModel.RequestError.unsupportedSchema(
        "\(Self.label(path)) has a type a decision model can't write. Ask for a Probability, a Choice or a Score.")
    }

    /// Follows a reference. The description at the reference site is the
    /// property's guide; a definition's own description is its type's.
    private func resolve(_ raw: JSON, at path: [String]) throws -> (node: JSON, guide: String?) {
      var node = raw
      var guide: String?
      // An optional property can arrive as its schema or null.
      if case .array(let branches)? = raw["anyOf"] {
        let present = branches.filter { Self.types(of: $0) != ["null"] }
        guard present.count == 1 else {
          throw unsupported(path, "can be one of several types", advice: "Use a Choice.")
        }
        node = present[0]
        guide = raw["description"]?.string
      }
      if let reference = node["$ref"]?.string {
        guide = guide ?? node["description"]?.string
        let name = String(reference.dropFirst("#/$defs/".count))
        guard reference.hasPrefix("#/$defs/"), let definition = definitions[name] else {
          throw SystemOneLanguageModel.RequestError.unsupportedSchema(
            "\(Self.label(path)) refers to “\(reference)”, which the schema doesn't define.")
        }
        node = definition
      }
      return (node, guide)
    }

    private static func types(of node: JSON) -> Set<String> {
      switch node["type"] {
      case .string(let type)?: [type]
      case .array(let types)?: Set(types.compactMap(\.string)).subtracting(["null"])
      default: []
      }
    }

    /// An object's properties in declaration order.
    private static func order(of node: JSON) -> [String] {
      if case .array(let names)? = node["x-order"] { return names.compactMap(\.string) }
      return node["properties"]?.keys ?? []
    }

    private static func outcomes(of node: JSON) -> [Outcome] {
      order(of: node).map { name in
        Outcome(name: name, criterion: node["properties"]?[name]?["description"]?.string ?? "")
      }
    }

    private static func outcomes(of node: JSON, at path: [String], kind: String) throws -> [Outcome] {
      let outcomes = outcomes(of: node)
      guard !outcomes.isEmpty else {
        throw SystemOneLanguageModel.RequestError.unsupportedSchema(
          "\(label(path)) is a \(kind) with nothing to choose from.")
      }
      var names = Set<String>()
      for outcome in outcomes where !names.insert(outcome.name).inserted {
        throw SystemOneLanguageModel.RequestError.unsupportedSchema(
          "\(label(path)) has two outcomes named “\(outcome.name)”.")
      }
      return outcomes
    }

    private func unsupported(
      _ path: [String], _ problem: String, advice: String
    ) -> SystemOneLanguageModel.RequestError {
      .unsupportedSchema(
        "\(Self.label(path)) \(problem), which a decision model can't write. \(advice)")
    }

    static func label(_ path: [String]) -> String {
      path.isEmpty ? "The response" : "“\(path.joined(separator: "."))”"
    }
  }
}

// MARK: - Questions

extension DecisionPlan {
  /// The System One questions, keyed by ID in the schema's order.
  ///
  /// - Parameter instructions: The session's instructions, which frame every
  ///   question.
  func questions(instructions: String?) throws -> JSON {
    .object(
      try decisions.map { decision in
        (key: decision.id, value: try question(for: decision, instructions: instructions))
      })
  }

  private func question(for decision: Decision, instructions: String?) throws -> JSON {
    let text = ([instructions].compactMap(\.self) + decision.framing)
      .filter { !$0.isEmpty }
      .joined(separator: "\n\n")
    var question: [(key: String, value: JSON)] = []

    // A field can be asked by its name, but a yes-or-no question that's the
    // whole response has no name to ask by.
    func checkAsked(hasCriteria: Bool) throws {
      if text.isEmpty, !hasCriteria, decision.path.isEmpty {
        throw RequestError.unsupportedSchema(
          "Nothing says what to decide. Give the session instructions that ask the question.")
      }
    }

    switch decision.kind {
    case .probability(let whenTrue, let whenFalse):
      question.append(("type", .string("noul")))
      let criteria = [("true", whenTrue), ("false", whenFalse)].filter { !$0.1.isEmpty }
      try checkAsked(hasCriteria: !criteria.isEmpty)
      if !text.isEmpty { question.append(("instructions", .string(text))) }
      if !criteria.isEmpty {
        question.append(("criteria", .object(criteria.map { (key: $0.0, value: .string($0.1)) })))
      }

    case .boolean:
      question.append(("type", .string("noul")))
      try checkAsked(hasCriteria: false)
      if !text.isEmpty { question.append(("instructions", .string(text))) }

    case .choice(let options):
      question.append(("type", .string("choice")))
      if !text.isEmpty { question.append(("instructions", .string(text))) }
      question.append(
        ("criteria",
         .object(options.map { (key: $0.name, value: $0.criterion.isEmpty ? .null : .string($0.criterion)) })))

    case .enumeration(let cases):
      question.append(("type", .string("choice")))
      if !text.isEmpty { question.append(("instructions", .string(text))) }
      question.append(("criteria", .object(cases.map { (key: $0, value: .null) })))

    case .score(let levels):
      question.append(("type", .string("score")))
      if !text.isEmpty { question.append(("instructions", .string(text))) }
      // A score's criteria are its levels' descriptions, lowest first.
      question.append(
        ("criteria", .array(levels.map { .string($0.criterion.isEmpty ? $0.name : $0.criterion) })))
    }
    return .object(question)
  }

  private typealias RequestError = SystemOneLanguageModel.RequestError
}

// MARK: - Answers

extension DecisionPlan {
  /// The content the schema describes, written from the model's answers.
  ///
  /// - Throws: ``SystemOneLanguageModel/RequestError/invalidAnswer(_:)`` when
  ///   an answer is missing or doesn't fit its question. Nothing is filled in.
  func content(from answers: JSON) throws -> JSON {
    try content(of: shape, answers: answers)
  }

  private func content(of shape: Shape, answers: JSON) throws -> JSON {
    switch shape {
    case .object(let children):
      return .object(
        try children.map { (key: $0.name, value: try content(of: $0.shape, answers: answers)) })
    case .decision(let index):
      return try value(for: decisions[index], answers: answers)
    }
  }

  private func value(for decision: Decision, answers: JSON) throws -> JSON {
    let id = decision.id
    guard let answer = answers[id], case .object = answer else {
      throw RequestError.invalidAnswer("The model returned no answer for “\(id)”.")
    }

    func expect(_ type: String) throws {
      if let actual = answer["type"]?.string, actual != type {
        throw RequestError.invalidAnswer("“\(id)” was asked as a \(type) but answered as a \(actual).")
      }
    }

    func noul() throws -> Double {
      try expect("noul")
      guard let p = answer["noul"]?.number, p.isFinite, (-1e-9...(1 + 1e-9)).contains(p) else {
        throw RequestError.invalidAnswer("“\(id)” has no probability: \(answer.text)")
      }
      return min(max(p, 0), 1)
    }

    func probabilities(_ keys: [String]) throws -> [Double] {
      guard let reported = answer["probabilities"] else {
        throw RequestError.invalidAnswer("“\(id)” has no probabilities: \(answer.text)")
      }
      return try keys.map { key in
        guard let p = reported[key]?.number, p.isFinite, p >= 0 else {
          throw RequestError.invalidAnswer("“\(id)” has no probability for “\(key)”: \(answer.text)")
        }
        return p
      }
    }

    switch decision.kind {
    case .probability:
      let p = try noul()
      return .object([(key: "yes", value: .number(p)), (key: "no", value: .number(1 - p))])

    case .boolean:
      return .bool(try noul() >= 0.5)

    case .choice(let options):
      try expect("choice")
      let values = try probabilities(options.map(\.name))
      return .object(zip(options, values).map { (key: $0.name, value: .number($1)) })

    case .enumeration(let cases):
      try expect("choice")
      if let choice = answer["choice"]?.string {
        guard cases.contains(choice) else {
          throw RequestError.invalidAnswer("“\(id)” chose “\(choice)”, which isn't one of its options.")
        }
        return .string(choice)
      }
      let values = try probabilities(cases)
      return .string(cases[values.indices.max { values[$0] < values[$1] }!])

    case .score(let levels):
      try expect("score")
      // System One keys a score's probabilities by level, from "0".
      let values = try probabilities(levels.indices.map(String.init))
      return .object(zip(levels, values).map { (key: $0.name, value: .number($1)) })
    }
  }
}
