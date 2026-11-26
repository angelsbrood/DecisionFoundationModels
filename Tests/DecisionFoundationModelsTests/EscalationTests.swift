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

  @Test func `a kept answer can be judged again`() throws {
    #expect(try Escalation.unsure().escalates(screening(apply: 0.5)))
    #expect(try !Escalation.unsure().escalates(screening()))
  }

  @Test func `rules combine`() throws {
    let low = Escalation.when(Screening.self) { $0.apply < 0.5 }
    let unclear = Escalation.when(Screening.self) { $0.discipline[$0.discipline.value] < 0.7 }
    let muddled = [Discipline.brand: 0.6, .product: 0.3, .strategy: 0.1]

    #expect(try (low || unclear).escalates(screening(apply: 0.4)))
    #expect(try !(low && unclear).escalates(screening(apply: 0.4)))
    #expect(try (low && unclear).escalates(screening(apply: 0.4, discipline: muddled)))
    #expect(try !(low || unclear).escalates(screening()))
  }

  @Test func `combinations compare as their rules`() {
    let narrow = Escalation.unsure(below: 0.6)
    let wide = Escalation.unsure(below: 0.9)
    #expect(((narrow || .always) || wide) == (narrow || (.always || wide)))
    #expect((narrow || wide) != (wide || narrow))
    #expect((narrow || wide) != (narrow && wide))
    #expect(narrow.sampled(0.1) == Escalation.unsure(below: 0.6).sampled(0.1))
    #expect(narrow.sampled(0.1) != narrow.sampled(0.2))
  }

  @Test func `a sample is the same every time, and grows with its rate`() throws {
    let keys = (0..<2000).map { "listing-\($0)" }
    func drawn(_ rate: Double) throws -> Set<String> {
      Set(try keys.filter { try Escalation.always.sampled(rate).escalates(GeneratedContent("x"), sampleKey: $0) })
    }
    let tenth = try drawn(0.1)
    #expect(try drawn(0.1) == tenth)
    #expect(tenth.isSubset(of: try drawn(0.2)))
    #expect((150...250).contains(tenth.count))
  }

  /// Computed separately, with the hash Sift draws its audits by.
  @Test(arguments: [
    ("audit:greenhouse:landor:8303534", 0.42890106876634915),
    ("audit:lever:figma:a1b2", 0.07030195769087122),
    ("audit:ashby:linear:42", 0.6264846152399551),
    ("A listing", 0.3224067646299651),
    ("", 0.93676944839044),
  ])
  func `samples are drawn as Sift draws them`(key: String, draw: Double) {
    #expect(Escalation.draw(key) == draw)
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
