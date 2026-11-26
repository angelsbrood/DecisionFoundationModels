@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

/// The decision types are ordinary `Generable` types, so a generative model
/// can answer them too, by writing the numbers down.
@Suite struct GenerativeTests {
  let written = #"""
    {"apply": {"yes": 0.7, "no": 0.3}, "location": {"yes": 0.9, "no": 0.1},
     "discipline": {"brand": 0.6, "product": 0.3, "strategy": 0.1},
     "fit": {"poor": 0.2, "fair": 0.2, "strong": 0.6},
     "seniority": "principal", "listsSalary": true,
     "company": {"studio": {"yes": 0.5, "no": 0.5}}}
    """#

  @Test func `a generative model answers the same type`() async throws {
    let session = LanguageModelSession(model: ScriptedModel(writing: written))
    let screening = try await session.respond(to: "A listing", generating: Screening.self).content
    #expect(screening.apply == 0.7)
    #expect(screening.discipline.value == .brand)
    #expect(abs(screening.fit.value - 1.4) < 1e-9)
    #expect(screening.seniority == .principal)
    #expect(screening.listsSalary)
  }

  @Test func `its numbers are read as weights when they don't add up`() async throws {
    let session = LanguageModelSession(
      model: ScriptedModel(writing: #"{"brand": 6, "product": 3, "strategy": 1}"#))
    let discipline = try await session.respond(to: "A listing", generating: Choice<Discipline>.self).content
    #expect(abs(discipline[.brand] - 0.6) < 1e-12)
    #expect(abs(discipline[.strategy] - 0.1) < 1e-12)
  }

  @Test func `a streamed answer fills in as it arrives`() async throws {
    let session = LanguageModelSession(model: ScriptedModel(writing: written, inPiecesOf: 7))
    var snapshots = 0
    var sawPartialChoice = false
    let stream = session.streamResponse(to: "A listing", generating: Screening.self)
    for try await snapshot in stream {
      snapshots += 1
      if let discipline = snapshot.content.discipline, discipline.probabilities.count < 3 {
        sawPartialChoice = true
      }
    }
    #expect(snapshots > 5)
    #expect(sawPartialChoice)
    let screening = try await stream.collect().content
    #expect(screening.apply == 0.7)
    #expect(screening.company.studio == 0.5)
  }
}
