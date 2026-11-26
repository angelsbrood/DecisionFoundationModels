@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

@Generable
enum Call {
  case apply, pass, unsure
}

@Generable
struct SecondOpinion {
  @Guide(description: "One or two sentences naming the deciding factor.")
  var assessment: String
  var decision: Call
}

@Generable
struct Screened {
  @Guide(description: "Should she apply?")
  var apply: Probability
  @Guide(description: "Is it her field?")
  var field: Probability
  @Guide(description: "A second look, when the first isn't clear.")
  var secondOpinion: SecondOpinion?
}

/// A type with nowhere to put a second opinion.
@Generable
struct Unopined {
  @Guide(description: "Should she apply?")
  var apply: Probability
}

/// A type that can't do without one.
@Generable
struct Insisting {
  @Guide(description: "Should she apply?")
  var apply: Probability
  var secondOpinion: SecondOpinion
}

/// What a decision model answers for a ``Screened``, without its second
/// opinion.
func screenedAnswers(apply: Double, field: Double = 0.8) -> String {
  #"""
  {"model": "clef-oQ4e", "answers": {
    "apply": {"type": "noul", "noul": \#(apply)},
    "field": {"type": "noul", "noul": \#(field)}},
   "usage": {"input_tokens": 600, "output_tokens": 0}}
  """#
}

extension ServerTests {
  /// A cascade whose deliberation model answers a part of each response.
  @Suite struct CascadeParts {
    func opinion(_ tag: String = #function, pacing: Duration? = nil) -> ScriptedModel {
      ScriptedModel(
        writing: #"{"assessment": "It's brand work, in Los Angeles.", "decision": "apply"}"#,
        inPiecesOf: 7,
        reasoning: "Brand systems are her work. (\(tag))",
        pacing: pacing
      )
    }

    let band = Escalation.when(Screened.self) { (0.1..<0.4).contains($0.apply.value) }

    func cascade(
      _ escalation: Escalation? = nil, deliberation: ScriptedModel
    ) -> CascadeLanguageModel<SystemOneLanguageModel, ScriptedModel> {
      CascadeLanguageModel(
        intuition: makeModel(), deliberation: deliberation, deliberating: SecondOpinion.self,
        escalating: escalation ?? band)
    }

    func lastEntry(of session: LanguageModelSession) throws -> Transcript.Response {
      try #require(session.transcript.compactMap(\.response).last)
    }

    @Test func `the deliberation model answers its part alone`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let deliberation = opinion()
      let session = LanguageModelSession(
        model: cascade(deliberation: deliberation), instructions: "Screen listings for Vanessa.")
      let response = try await session.respond(to: "A listing", generating: Screened.self)

      // The decision model answers everything but the second opinion.
      #expect(try MockServer.body["questions"]?.keys == ["apply", "field"])
      // The deliberation model answers the second opinion alone, framed by its guide.
      let asked = try #require(deliberation.lastAsked)
      #expect(asked.schema == "SecondOpinion")
      #expect(asked.schemaDescription == "A second look, when the first isn't clear.")
      #expect(asked.prompt == "A listing")
      #expect(asked.instructions == "Screen listings for Vanessa.")

      // The response holds both.
      #expect(response.content.apply == 0.25)
      #expect(response.content.field == 0.8)
      #expect(response.content.secondOpinion?.decision == .apply)
      #expect(response.content.secondOpinion?.assessment == "It's brand work, in Los Angeles.")
      #expect(response.usage.input.totalTokenCount == 700)
      #expect(
        session.transcript.compactMap(\.reasoningEntry).only?.text.hasPrefix("Brand systems are her work.")
          == true)

      // The decision model's metadata is the response's own, and the
      // deliberation model's is kept beside it.
      let entry = try lastEntry(of: session)
      #expect(try entry.metadata[Escalation.MetadataKey.escalated]?.value(Bool.self) == true)
      #expect(entry.metadata[SystemOneLanguageModel.MetadataKey.answers] != nil)
      #expect(entry.metadata[Escalation.MetadataKey.intuition] == nil)
      let deliberated = try #require(entry.metadata[Escalation.MetadataKey.deliberationMetadata])
      #expect(try deliberated.value(String.self, forProperty: "scripted.model") == "scripted")
    }

    @Test func `a clear answer has no second opinion`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.9)))
      let deliberation = opinion()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let response = try await session.respond(to: "A listing", generating: Screened.self)

      #expect(response.content.apply == 0.9)
      #expect(response.content.secondOpinion == nil)
      #expect(deliberation.lastAsked == nil)
      #expect(try lastEntry(of: session).metadata[Escalation.MetadataKey.escalated]?.value(Bool.self) == false)
    }

    @Test func `the second opinion streams into the answer`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let session = LanguageModelSession(model: cascade(deliberation: opinion(pacing: .milliseconds(15))))
      let stream = session.streamResponse(to: "A listing", generating: Screened.self)
      var partial = false
      for try await snapshot in stream
      where snapshot.content.apply?.value == 0.25 && snapshot.content.secondOpinion?.decision == nil {
        partial = true
      }
      #expect(partial)
      #expect(try await stream.collect().content.secondOpinion?.decision == .apply)
    }

    @Test func `a type needs a place for the part`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let session = LanguageModelSession(model: cascade(.always, deliberation: opinion()))
      let error = await #expect(throws: CascadeError.self) {
        try await session.respond(to: "A listing", generating: Unopined.self)
      }
      #expect(error?.localizedDescription.contains("has no SecondOpinion property") == true)
    }

    @Test func `the part must be optional`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let session = LanguageModelSession(model: cascade(.always, deliberation: opinion()))
      let error = await #expect(throws: CascadeError.self) {
        try await session.respond(to: "A listing", generating: Insisting.self)
      }
      #expect(error?.localizedDescription.contains("must be optional") == true)
    }

    @Test func `a part built at run time works the same`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let opinion = DynamicGenerationSchema(
        name: "Opinion",
        properties: [
          .init(name: "assessment", schema: DynamicGenerationSchema(type: String.self)),
          .init(name: "decision", schema: DynamicGenerationSchema(name: "Decision", anyOf: ["apply", "pass", "unsure"])),
        ])
      let screened = DynamicGenerationSchema(
        name: "Screened",
        properties: [
          .init(name: "apply", description: "Should she apply?", schema: .probability(named: "Apply")),
          .init(name: "field", description: "Is it her field?", schema: .probability(named: "Field")),
          .init(name: "opinion", schema: DynamicGenerationSchema(referenceTo: "Opinion"), isOptional: true),
        ])
      let schema = try GenerationSchema(root: screened, dependencies: [opinion])
      let deliberation = self.opinion()
      let model = CascadeLanguageModel(
        intuition: makeModel(), deliberation: deliberation, deliberating: "Opinion", escalating: .always)

      let content = try await LanguageModelSession(model: model).respond(to: "A listing", schema: schema).content
      #expect(try content.value(Probability.self, forProperty: "apply") == 0.25)
      let second = try content.value(GeneratedContent.self, forProperty: "opinion")
      #expect(try second.value(String.self, forProperty: "decision") == "apply")
      #expect(deliberation.lastAsked?.schema == "Opinion")
    }

    @Test func `a static part fits in a schema built at run time`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let screened = DynamicGenerationSchema(
        name: "Screened",
        properties: [
          .init(name: "apply", description: "Should she apply?", schema: .probability(named: "Apply")),
          .init(name: "field", description: "Is it her field?", schema: .probability(named: "Field")),
          .init(
            name: "secondOpinion", description: "A second look.",
            schema: DynamicGenerationSchema(type: SecondOpinion.self), isOptional: true),
        ])
      let schema = try GenerationSchema(root: screened, dependencies: [])
      let deliberation = opinion()
      let model = CascadeLanguageModel(
        intuition: makeModel(), deliberation: deliberation, deliberating: SecondOpinion.self, escalating: .always)

      let content = try await LanguageModelSession(model: model).respond(to: "A listing", schema: schema).content
      let second = try content.value(SecondOpinion.self, forProperty: "secondOpinion")
      #expect(second.decision == .apply)
      #expect(try MockServer.body["questions"]?.keys == ["apply", "field"])
    }

    @Test func `each model reads its own instructions`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let deliberation = opinion()
      let model = CascadeLanguageModel(
        intuition: makeModel(), instructions: Instructions("Her rules, briefly."),
        deliberation: deliberation, instructions: Instructions("Everything about her."),
        deliberating: SecondOpinion.self, escalating: .always)
      let session = LanguageModelSession(model: model, instructions: "Screen listings.")
      _ = try await session.respond(to: "A listing", generating: Screened.self)

      let frame = try MockServer.body["questions"]?["apply"]?["instructions"]?.string
      #expect(frame?.hasPrefix("Her rules, briefly.") == true)
      #expect(frame?.contains("Screen listings.") == false)
      #expect(deliberation.lastAsked?.instructions == "Everything about her.")
    }
  }

  /// Answering with the intuition first and deliberating later.
  @Suite struct CascadeDeferral {
    func opinion(_ tag: String = #function) -> ScriptedModel {
      ScriptedModel(
        writing: #"{"assessment": "It's brand work, in Los Angeles.", "decision": "apply"}"#,
        reasoning: "Brand systems are her work. (\(tag))")
    }

    func cascade(
      _ escalation: Escalation = .when(Screened.self) { (0.1..<0.4).contains($0.apply.value) },
      deliberation: ScriptedModel
    ) -> CascadeLanguageModel<SystemOneLanguageModel, ScriptedModel> {
      CascadeLanguageModel(
        intuition: makeModel(), deliberation: deliberation, deliberating: SecondOpinion.self,
        escalating: escalation)
    }

    func metadata(of session: LanguageModelSession) throws -> [String: GeneratedContent] {
      try #require(session.transcript.compactMap(\.response).last).metadata
    }

    @Test(arguments: [(0.25, true), (0.9, false)])
    func `deferring answers with the intuition alone`(apply: Double, due: Bool) async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: apply)))
      let deliberation = opinion("deferring \(apply)")
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let response = try await session.respond(
        to: "A listing", generating: Screened.self, metadata: [Escalation.RequestKey.deferring: true])

      #expect(response.content.apply.value == apply)
      #expect(response.content.secondOpinion == nil)
      #expect(deliberation.lastAsked == nil)
      let metadata = try metadata(of: session)
      #expect(try metadata[Escalation.MetadataKey.deferred]?.value(Bool.self) == due)
      #expect(try metadata[Escalation.MetadataKey.escalated]?.value(Bool.self) == false)
    }

    @Test func `resuming asks only the deliberation model`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let first = try await LanguageModelSession(model: cascade(deliberation: opinion("first")))
        .respond(to: "A listing", generating: Screened.self, metadata: [Escalation.RequestKey.deferring: true])

      // The decision model isn't asked again.
      MockServer.reset(.init(status: 500, body: #"{"error": {"message": "Not now"}}"#))
      let deliberation = opinion()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let second = try await session.respond(
        to: "A listing", generating: Screened.self,
        metadata: [Escalation.RequestKey.intuition: first.rawContent])

      #expect(MockServer.requests.isEmpty)
      #expect(second.content.apply == 0.25)
      #expect(second.content.secondOpinion?.decision == .apply)
      #expect(second.usage.input.totalTokenCount == 100)
      #expect(try metadata(of: session)[Escalation.MetadataKey.escalated]?.value(Bool.self) == true)
    }

    @Test func `resuming applies the rule again`() async throws {
      MockServer.reset(.init(status: 500, body: #"{"error": {"message": "Not now"}}"#))
      let kept = Screened(apply: 0.9, field: 0.8, secondOpinion: nil).generatedContent
      let deliberation = opinion()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let response = try await session.respond(
        to: "A listing", generating: Screened.self, metadata: [Escalation.RequestKey.intuition: kept])

      #expect(MockServer.requests.isEmpty)
      #expect(deliberation.lastAsked == nil)
      #expect(response.content.apply == 0.9)
      #expect(response.usage.input.totalTokenCount == 0)
    }

    @Test(arguments: [("audit:lever:figma:a1b2", true), ("audit:greenhouse:landor:8303534", false)])
    func `a sample is drawn by the key it's given`(key: String, drawn: Bool) async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.05)))
      let rule = Escalation.when(Screened.self) { $0.apply < 0.1 }.sampled(0.1)
      let session = LanguageModelSession(model: cascade(rule, deliberation: opinion("sample \(key)")))
      let response = try await session.respond(
        to: "A listing", generating: Screened.self, metadata: [Escalation.RequestKey.sampleKey: key])
      #expect((response.content.secondOpinion != nil) == drawn)
    }

    @Test(arguments: [(0.3, false), (0.4, true)])
    func `without a key, the prompt is drawn`(rate: Double, drawn: Bool) async throws {
      // "A listing" draws 0.3224.
      MockServer.reset(.init(body: screenedAnswers(apply: 0.05)))
      let session = LanguageModelSession(
        model: cascade(Escalation.always.sampled(rate), deliberation: opinion("prompt \(rate)")))
      let response = try await session.respond(to: "A listing", generating: Screened.self)
      #expect((response.content.secondOpinion != nil) == drawn)
    }

    @Test func `what's meant for the cascade isn't passed on`() async throws {
      MockServer.reset(.init(body: screenedAnswers(apply: 0.25)))
      let deliberation = opinion()
      let session = LanguageModelSession(model: cascade(.always, deliberation: deliberation))
      _ = try await session.respond(
        to: "A listing", generating: Screened.self,
        metadata: [Escalation.RequestKey.sampleKey: "listing-1", "sift.listing": "listing-1"])
      #expect(deliberation.lastAsked?.metadataKeys == ["sift.listing"])
    }
  }

  /// Where a decision model's instructions go.
  @Suite struct Placement {
    func model() -> SystemOneLanguageModel {
      makeModel(instructionsPlacement: .state(key: "candidate", promptKey: "listing"))
    }

    @Test func `instructions can join the state, to be read once`() async throws {
      MockServer.reset(.init(body: screeningAnswers))
      let session = LanguageModelSession(model: model(), instructions: "Her rules, briefly.")
      _ = try await session.respond(to: "A listing", generating: Screening.self)

      let body = try MockServer.body
      #expect(
        body["state"]
          == .object([
            (key: "candidate", value: .string("Her rules, briefly.")),
            (key: "listing", value: .string("A listing")),
          ]))
      // The questions keep their own framing, without the instructions.
      #expect(
        body["questions"]?["apply"]?["instructions"]?.string
          == "A screening of one job listing.\n\nShould she apply?")
    }

    @Test func `a Generable prompt's fields go beside the instructions`() async throws {
      MockServer.reset(.init(body: screeningAnswers))
      let session = LanguageModelSession(model: model(), instructions: "Her rules, briefly.")
      _ = try await session.respond(generating: Screening.self) {
        Listing(title: "Senior Designer", company: "Landor")
      }
      #expect(try MockServer.body["state"]?.keys == ["candidate", "company", "title"])
    }

    @Test func `the prompt can't already hold the instructions' key`() async throws {
      MockServer.reset(.init(body: screeningAnswers))
      let session = LanguageModelSession(model: model(), instructions: "Her rules, briefly.")
      await #expect(throws: SystemOneLanguageModel.RequestError.self) {
        try await session.respond(generating: Screening.self) { Candidacy(candidate: "Someone else") }
      }
      #expect(MockServer.requests.isEmpty)
    }

    @Test func `without instructions, the state is the prompt`() async throws {
      MockServer.reset(.init(body: screeningAnswers))
      _ = try await LanguageModelSession(model: model()).respond(to: "A listing", generating: Screening.self)
      #expect(try MockServer.body["state"] == .string("A listing"))
    }
  }
}

@Generable
struct Candidacy {
  var candidate: String
}
