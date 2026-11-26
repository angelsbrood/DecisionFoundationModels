@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

@Generable
struct Triage {
  @Guide(description: "Should she apply?")
  var apply: Probability
  @Guide(description: "What kind of design is it?")
  var discipline: Choice<Discipline>
}

/// What a decision model answers for a ``Triage``.
func triageAnswers(apply: Double, brand: Double) -> String {
  #"""
  {"model": "clef-oQ4e", "answers": {
    "apply": {"type": "noul", "noul": \#(apply)},
    "discipline": {"type": "choice", "choice": "brand", "confidence": \#(brand),
      "probabilities": {"brand": \#(brand), "product": \#(1 - brand), "strategy": 0}}},
   "usage": {"input_tokens": 600, "output_tokens": 0}}
  """#
}

extension ServerTests {
  /// A decision model on the mock server, and a scripted reasoning model.
  @Suite struct Cascade {
    static let deliberated =
      #"{"apply": {"yes": 0.2, "no": 0.8}, "discipline": {"brand": 0.1, "product": 0.8, "strategy": 0.1}}"#

    func deliberation(_ tag: String = #function, signature: Data? = nil, pacing: Duration? = nil) -> ScriptedModel {
      ScriptedModel(
        writing: Self.deliberated,
        inPiecesOf: 9,
        reasoning: "The role is product design, not brand. She'd be a stretch. (\(tag))",
        signature: signature,
        pacing: pacing
      )
    }

    func cascade(
      _ escalation: Escalation = .unsure(),
      deliberation: ScriptedModel
    ) -> CascadeLanguageModel<SystemOneLanguageModel, ScriptedModel> {
      CascadeLanguageModel(intuition: makeModel(), deliberation: deliberation, escalating: escalation)
    }

    @Test func `a sure answer is the intuition's`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.95, brand: 0.9)))
      let deliberation = deliberation()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let response = try await session.respond(to: "A listing", generating: Triage.self)

      #expect(response.content.apply == 0.95)
      #expect(response.content.discipline.value == .brand)
      #expect(deliberation.lastPrompt == nil)
      #expect(session.transcript.compactMap(\.reasoningEntry).isEmpty)

      let entry = try #require(session.transcript.compactMap(\.response).last)
      #expect(try entry.metadata[Escalation.MetadataKey.escalated]?.value(Bool.self) == false)
      #expect(entry.metadata[SystemOneLanguageModel.MetadataKey.answers] != nil)
      #expect(response.usage.input.totalTokenCount == 600)
    }

    @Test func `an unsure answer goes to deliberation`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.5, brand: 0.9)))
      let deliberation = deliberation()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      let response = try await session.respond(to: "A listing", generating: Triage.self)

      #expect(response.content.apply == 0.2)
      #expect(response.content.discipline.value == .product)
      #expect(deliberation.lastPrompt == "A listing")

      let entry = try #require(session.transcript.compactMap(\.response).last)
      #expect(try entry.metadata[Escalation.MetadataKey.escalated]?.value(Bool.self) == true)
      #expect(try entry.metadata["scripted.model"]?.value(String.self) == "scripted")

      // What the intuition answered is kept apart from the response's own.
      let intuition = try #require(entry.metadata[Escalation.MetadataKey.intuition])
      #expect(try Triage(intuition).apply == 0.5)
      #expect(entry.metadata[SystemOneLanguageModel.MetadataKey.answers] == nil)
      let intuitionMetadata = try #require(entry.metadata[Escalation.MetadataKey.intuitionMetadata])
      #expect(try intuitionMetadata.value(String.self, forProperty: SystemOneLanguageModel.MetadataKey.model) == "clef-oQ4e")
      // And both models' tokens are counted.
      #expect(response.usage.input.totalTokenCount == 700)
      #expect(response.usage.output.totalTokenCount == 40)
      #expect(response.usage.output.reasoningTokenCount == 25)
    }

    @Test func `an unsure choice escalates too`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.95, brand: 0.55)))
      let session = LanguageModelSession(model: cascade(deliberation: deliberation()))
      let response = try await session.respond(to: "A listing", generating: Triage.self)
      #expect(response.content.discipline.value == .product)
    }

    @Test(arguments: [(0.25, true), (0.5, false), (0.05, false)])
    func `a rule of your own decides`(apply: Double, escalates: Bool) async throws {
      MockServer.reset(.init(body: triageAnswers(apply: apply, brand: 0.9)))
      let rule = Escalation.when(Triage.self) { (0.1..<0.4).contains($0.apply.value) }
      let session = LanguageModelSession(model: cascade(rule, deliberation: deliberation()))
      let response = try await session.respond(to: "A listing", generating: Triage.self)
      #expect(response.content.apply == (escalates ? 0.2 : Probability(apply)))
    }

    @Test func `always asks both`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.99, brand: 0.99)))
      let session = LanguageModelSession(model: cascade(.always, deliberation: deliberation()))
      let response = try await session.respond(to: "A listing", generating: Triage.self)
      #expect(response.content.apply == 0.2)
    }

    @Test func `both models get the same turn`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.5, brand: 0.9)))
      let deliberation = deliberation()
      let session = LanguageModelSession(
        model: cascade(deliberation: deliberation), instructions: "Screen listings for Vanessa.")
      _ = try await session.respond(generating: Triage.self) {
        Listing(title: "Senior Designer", company: "Landor")
      }

      // The decision model gets the listing as an object, and the
      // instructions as each question's frame.
      let body = try MockServer.body
      #expect(body["state"]?["company"] == .string("Landor"))
      #expect(body["questions"]?["apply"]?["instructions"]?.string?.hasPrefix("Screen listings for Vanessa.") == true)
      #expect(deliberation.lastPrompt?.contains("Landor") == true)
    }

    @Test func `the response has the deliberation model's reasoning, as it was`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.5, brand: 0.9)))
      let signature = Data("signed".utf8)
      let session = LanguageModelSession(model: cascade(deliberation: deliberation(signature: signature)))
      _ = try await session.respond(to: "A listing", generating: Triage.self)

      let reasoning = try #require(session.transcript.compactMap(\.reasoningEntry).only)
      #expect(reasoning.text.hasPrefix("The role is product design, not brand. She'd be a stretch."))
      #expect(reasoning.signature == signature)
    }

    @Test func `deliberation streams its answer as it's written`() async throws {
      MockServer.reset(.init(body: triageAnswers(apply: 0.5, brand: 0.9)))
      let session = LanguageModelSession(model: cascade(deliberation: deliberation(pacing: .milliseconds(15))))
      let stream = session.streamResponse(to: "A listing", generating: Triage.self)
      var partial = false
      for try await snapshot in stream where snapshot.content.discipline?.probabilities.count ?? 0 < 3 {
        partial = true
      }
      #expect(partial)
      let response = try await stream.collect()
      #expect(response.content.apply == 0.2)
      #expect(response.content.discipline.value == .product)
      // Both models' tokens, though only the deliberation model's streamed.
      #expect(response.usage.input.totalTokenCount == 700)
      #expect(response.usage.output.totalTokenCount == 40)
    }

    @Test func `a cascade can write text`() async throws {
      let intuition = ScriptedModel(writing: "Maybe.", reasoning: "Hard to say.")
      let deliberation = ScriptedModel(
        writing: "Yes: the role asks for brand systems, which is her work.", inPiecesOf: 8,
        pacing: .milliseconds(10))
      let unsure = Escalation.when { try $0.value(String.self) == "Maybe." }

      let session = LanguageModelSession(
        model: CascadeLanguageModel(intuition: intuition, deliberation: deliberation, escalating: unsure))
      let stream = session.streamResponse(to: "Should she apply?")
      var texts: [String] = []
      for try await snapshot in stream { texts.append(snapshot.content) }
      let response = try await stream.collect()

      #expect(response.content == "Yes: the role asks for brand systems, which is her work.")
      #expect(texts.contains { $0.count < response.content.count })
      #expect(texts.allSatisfy { response.content.hasPrefix($0) })
      // The reasoning is the model's that answered; the intuition's goes with its answer.
      #expect(session.transcript.compactMap(\.reasoningEntry).isEmpty)
      let entry = try #require(session.transcript.compactMap(\.response).last)
      #expect(try entry.metadata[Escalation.MetadataKey.intuition]?.value(String.self) == "Maybe.")
    }

    @Test func `an intuition kept keeps its reasoning`() async throws {
      let intuition = ScriptedModel(writing: "No.", reasoning: "It's a sales role.")
      let session = LanguageModelSession(
        model: CascadeLanguageModel(
          intuition: intuition, deliberation: ScriptedModel(writing: "Unasked."),
          escalating: .when { try $0.value(String.self) == "Maybe." }))
      let response = try await session.respond(to: "Should she apply?")
      #expect(response.content == "No.")
      #expect(session.transcript.compactMap(\.reasoningEntry).only?.text == "It's a sales role.")
      #expect(response.usage.output.reasoningTokenCount == 25)
    }

    @Test func `a cascade can do what both its models can`() {
      let capabilities = cascade(deliberation: deliberation()).capabilities
      #expect(capabilities.contains(.guidedGeneration))
      #expect(capabilities.contains(.reasoning))
      #expect(!capabilities.contains(.vision))
    }

    @Test func `an intuition that fails isn't passed over`() async throws {
      MockServer.reset(.init(status: 401, body: #"{"error": {"message": "Invalid API key"}}"#))
      let deliberation = deliberation()
      let session = LanguageModelSession(model: cascade(deliberation: deliberation))
      await #expect(throws: SystemOneLanguageModel.ServerError.self) {
        try await session.respond(to: "A listing", generating: Triage.self)
      }
      #expect(deliberation.lastPrompt == nil)
    }
  }
}

@Suite struct RelayTests {
  @Test(arguments: [
    (nil, "{\"a\"", true, "{\"a\""),
    ("{\"a\"", "{\"a\": 1}", true, ": 1}"),
    ("{\"a\": 1}", "{\"a\": 1}", nil, nil),
    ("{\"b\": 1}", "{\"a\": 1, \"b\": 1}", false, "{\"a\": 1, \"b\": 1}"),
    ("cafe", "cafe\u{301}", true, "\u{301}"),
  ] as [(String?, String, Bool?, String?)])
  func `only what's changed is sent`(sent: String?, text: String, appends: Bool?, change: String?) {
    let result = Relay.change(from: sent, to: text)
    #expect(result?.appends == appends)
    #expect(result?.text == change)
  }
}

extension Transcript.Reasoning {
  var text: String {
    segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }.joined()
  }
}

extension Collection {
  var only: Element? { count == 1 ? first : nil }
}
