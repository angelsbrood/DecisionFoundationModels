@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

@Generable
struct Reviewed {
  @Guide(description: "Should she apply?")
  var apply: Probability
  @Guide(description: "Why, in a sentence.")
  var reason: String
}

struct EscalationTests {
  func screening(
    apply: Double = 0.95,
    location: Double = 0.9,
    discipline: [Discipline: Double] = [.brand: 0.9, .product: 0.05, .strategy: 0.05],
    fit: [Fit: Double] = [.poor: 0.05, .fair: 0.1, .strong: 0.85],
    studio: Double = 0.9
  ) -> Screening {
    Screening(
      apply: Probability(apply),
      location: Probability.Of(location),
      discipline: Choice(discipline),
      fit: Score(fit),
      seniority: .senior,
      listsSalary: true,
      company: CompanyChecks(studio: Probability(studio))
    )
  }

  func escalates(_ screening: Screening, by escalation: Escalation = .unsure()) throws -> Bool {
    try escalation.escalates(screening.generatedContent, schema: Screening.generationSchema)
  }

  @Test func `a sure answer isn't escalated`() throws {
    #expect(try !escalates(screening()))
  }

  @Test(arguments: ["apply", "location", "discipline", "fit", "company.studio"])
  func `any unsure decision is escalated`(field: String) throws {
    let unsure =
      switch field {
      case "apply": screening(apply: 0.5)
      case "location": screening(location: 0.35)
      case "discipline": screening(discipline: [.brand: 0.6, .product: 0.3, .strategy: 0.1])
      case "fit": screening(fit: [.poor: 0.1, .fair: 0.45, .strong: 0.45])
      default: screening(studio: 0.55)
      }
    #expect(try escalates(unsure))
  }

  @Test func `a no is as sure as a yes`() throws {
    #expect(try !escalates(screening(apply: 0.05)))
  }

  @Test func `the threshold is yours`() throws {
    #expect(try escalates(screening(), by: .unsure(below: 0.95)))
    #expect(try !escalates(screening(apply: 0.4), by: .unsure(below: 0.55)))
  }

  @Test func `text beside the decisions is passed over`() throws {
    let schema = Reviewed.generationSchema
    let unsure = Reviewed(apply: 0.5, reason: "It's brand work, but the pay is low.")
    let sure = Reviewed(apply: 0.99, reason: "It's brand work, in Los Angeles.")
    #expect(try Escalation.unsure().escalates(unsure.generatedContent, schema: schema))
    #expect(try !Escalation.unsure().escalates(sure.generatedContent, schema: schema))
  }

  @Test func `text alone is never unsure`() throws {
    #expect(try !Escalation.unsure().escalates(GeneratedContent("Maybe."), schema: nil))
  }

  @Test func `a rule for another type fails`() {
    let rule = Escalation.when(Listing.self) { _ in true }
    #expect(throws: (any Error).self) {
      try rule.escalates(screening().generatedContent, schema: Screening.generationSchema)
    }
  }

  @Test func `rules compare as their values`() {
    #expect(Escalation.unsure() == .unsure(below: 0.7))
    #expect(Escalation.unsure(below: 0.6) != .unsure())
    #expect(Escalation.always == .always)
    let rule = Escalation.when { _ in true }
    #expect(rule == rule)
    #expect(rule != .when { _ in true })
  }
}
