public import FoundationModels

extension DynamicGenerationSchema {
  /// A ``Probability``, for a schema built at run time: the answer to a
  /// yes-or-no question, with what yes and no mean when they need saying.
  ///
  /// ```swift
  /// let screening = DynamicGenerationSchema(
  ///   name: "Screening",
  ///   properties: questions.map { question in
  ///     DynamicGenerationSchema.Property(
  ///       name: question.id,
  ///       description: question.text,
  ///       schema: .probability(named: question.id)
  ///     )
  ///   }
  /// )
  /// let schema = try GenerationSchema(root: screening, dependencies: [])
  /// let content = try await session.respond(to: listing, schema: schema).content
  /// let apply = try content.value(Probability.self, forProperty: "apply")
  /// ```
  ///
  /// - Parameter name: A name for the schema, unique among the schemas you
  ///   build it with.
  public static func probability(
    named name: String,
    whenTrue: String = "",
    whenFalse: String = ""
  ) -> DynamicGenerationSchema {
    distribution(
      named: name, description: Marker.probability,
      outcomes: [(name: "yes", criterion: whenTrue), (name: "no", criterion: whenFalse)])
  }

  /// A ``Choice``, for a schema built at run time: one option of several,
  /// each with when it applies (or an empty string, to let its name speak
  /// for itself).
  ///
  /// - Parameter name: A name for the schema, unique among the schemas you
  ///   build it with.
  public static func choice(
    named name: String,
    options: [(name: String, criterion: String)]
  ) -> DynamicGenerationSchema {
    distribution(named: name, description: Marker.choice, outcomes: options)
  }

  /// A ``Score``, for a schema built at run time: a level on an ordered
  /// scale, lowest first, each with what it means.
  ///
  /// - Parameter name: A name for the schema, unique among the schemas you
  ///   build it with.
  public static func score(
    named name: String,
    levels: [(name: String, criterion: String)]
  ) -> DynamicGenerationSchema {
    distribution(named: name, description: Marker.score, outcomes: levels)
  }

  private static func distribution(
    named name: String,
    description: String,
    outcomes: [(name: String, criterion: String)]
  ) -> DynamicGenerationSchema {
    DynamicGenerationSchema(
      name: name,
      description: description,
      properties: outcomes.map { outcome in
        DynamicGenerationSchema.Property(
          name: outcome.name,
          description: outcome.criterion.isEmpty ? nil : outcome.criterion,
          schema: DynamicGenerationSchema(type: Double.self, guides: [.range(0...1)])
        )
      }
    )
  }
}
