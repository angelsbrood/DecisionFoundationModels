@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

@Suite struct DecisionTypeTests {
  // MARK: Probability

  @Test func `a probability compares with numbers`() {
    let apply: Probability = 0.83
    #expect(apply > 0.4)
    #expect(apply < 1)
    #expect(apply.value == 0.83)
    let location: Probability.Of<CanWorkThere> = 0.9
    #expect(location > 0.5)
    #expect(location.probability == 0.9)
  }

  @Test func `a probability's schema says what yes and no mean`() throws {
    let schema = try JSON(parsing: JSONEncoder().encode(Probability.Of<CanWorkThere>.generationSchema))
    #expect(schema["description"]?.string == Marker.probability)
    #expect(schema["x-order"] == .array([.string("yes"), .string("no")]))
    #expect(schema["properties"]?["yes"]?["description"]?.string == CanWorkThere.whenTrue)
    #expect(schema["properties"]?["no"]?["description"]?.string == CanWorkThere.whenFalse)

    let bare = try JSON(parsing: JSONEncoder().encode(Probability.generationSchema))
    #expect(bare["properties"]?["yes"]?["description"] == nil)
  }

  @Test func `a probability round-trips through generated content`() throws {
    let probability: Probability = 0.25
    #expect(try Probability(probability.generatedContent) == probability)
    #expect(try JSON(probability.generatedContent).text == #"{"yes":0.25,"no":0.75}"#)
  }

  @Test func `a generative model's yes and no are scaled to add up to 1`() throws {
    let content = try GeneratedContent(json: #"{"yes": 0.8, "no": 0.4}"#)
    let probability = try Probability(content)
    #expect(abs(probability.value - 0.8 / 1.2) < 1e-12)
  }

  @Test func `a decision model's rounded probabilities are kept as reported`() throws {
    let content = try GeneratedContent(json: #"{"brand": 0.3333, "product": 0.3333, "strategy": 0.3333}"#)
    let choice = try Choice<Discipline>(content)
    #expect(choice[.brand] == 0.3333)
  }

  @Test func `content that isn't a distribution is rejected`() {
    #expect(throws: DecodingError.self) {
      try Probability(GeneratedContent(json: #"{"yes": 0, "no": 0}"#))
    }
    #expect(throws: DecodingError.self) {
      try Probability(GeneratedContent(json: #"{"yes": -0.2, "no": 1.2}"#))
    }
    #expect(throws: DecodingError.self) {
      try Choice<Discipline>(GeneratedContent(json: #"{"brand": 0.5, "product": 0.5}"#))
    }
    #expect(throws: DecodingError.self) {
      try Score<Fit>(GeneratedContent(json: #"0.5"#))
    }
  }

  // MARK: Choice

  @Test func `a choice's value is its likeliest option`() {
    let choice = Choice<Discipline>([.brand: 0.2, .product: 0.5, .strategy: 0.3])
    #expect(choice.value == .product)
    #expect(choice[.strategy] == 0.3)
  }

  @Test func `of equally likely options, a choice takes the first`() {
    let choice = Choice<Discipline>([.brand: 0.4, .product: 0.4, .strategy: 0.2])
    #expect(choice.value == .brand)
  }

  @Test func `options left out have no probability`() {
    let choice = Choice<Discipline>([.product: 1])
    #expect(choice[.brand] == 0)
    #expect(choice.value == .product)
  }

  @Test func `a choice's schema carries every option's criterion, in order`() throws {
    let schema = try JSON(parsing: JSONEncoder().encode(Choice<Discipline>.generationSchema))
    #expect(schema["description"]?.string == Marker.choice)
    #expect(schema["x-order"] == .array(["brand", "product", "strategy"].map(JSON.string)))
    #expect(schema["properties"]?["brand"]?["description"]?.string == "Identity, campaigns and packaging")
    #expect(schema["properties"]?["strategy"]?["description"] == nil)
  }

  // MARK: Score

  @Test func `a score's value is its expected level`() {
    let fit = Score<Fit>([.poor: 0.1, .fair: 0.3, .strong: 0.6])
    #expect(abs(fit.value - 1.5) < 1e-12)
    #expect(fit.mostLikely == .strong)
  }

  @Test func `of equally likely levels, a score takes the lowest`() {
    let fit = Score<Fit>([.poor: 0.5, .strong: 0.5])
    #expect(fit.mostLikely == .poor)
    #expect(fit.value == 1)
  }

  // MARK: Partial content

  @Test func `partial content gives what has arrived`() throws {
    let choice = try Choice<Discipline>.PartiallyGenerated(GeneratedContent(json: #"{"brand": 0.7, "prod"#))
    #expect(choice.probabilities == [.brand: 0.7])

    let nothing = try Probability.PartiallyGenerated(GeneratedContent(json: #"{"#))
    #expect(nothing.value == nil)
    let yes = try Probability.PartiallyGenerated(GeneratedContent(json: #"{"yes": 0.6"#))
    #expect(yes.value == 0.6)
  }

  // MARK: Codable

  @Test func `decision types encode as their probabilities`() throws {
    let screening = Stored(
      apply: 0.83,
      discipline: Choice([.brand: 0.7, .product: 0.1, .strategy: 0.2]),
      fit: Score([.poor: 0.1, .fair: 0.3, .strong: 0.6])
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(screening)
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"apply":0.83,"discipline":{"brand":0.7,"product":0.1,"strategy":0.2},"fit":{"fair":0.3,"poor":0.1,"strong":0.6}}"#
    )
    #expect(try JSONDecoder().decode(Stored.self, from: data) == screening)
  }

  @Test func `decoding a choice with an unknown option fails`() {
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(Choice<Discipline>.self, from: Data(#"{"brand": 0.5, "motion": 0.5}"#.utf8))
    }
  }

  struct Stored: Codable, Equatable {
    var apply: Probability
    var discipline: Choice<Discipline>
    var fit: Score<Fit>
  }
}
