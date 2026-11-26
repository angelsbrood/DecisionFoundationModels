@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Testing

@Suite struct TranslationTests {
  @Test func `every decision in a schema becomes a question, in order`() throws {
    let plan = try DecisionPlan(Screening.generationSchema)
    let questions = try plan.questions(instructions: "Screen listings for Vanessa.")
    let frame = "Screen listings for Vanessa.\n\nA screening of one job listing.\n\n"

    #expect(
      questions.keys == [
        "apply", "location", "discipline", "fit", "seniority", "listsSalary", "company.studio",
      ])
    #expect(
      questions["apply"]
        == .object([
          (key: "type", value: .string("noul")),
          (key: "instructions", value: .string(frame + "Should she apply?")),
        ]))
    #expect(
      questions["location"]?["criteria"]
        == .object([
          (key: "true", value: .string(CanWorkThere.whenTrue)),
          (key: "false", value: .string(CanWorkThere.whenFalse)),
        ]))
    #expect(
      questions["discipline"]
        == .object([
          (key: "type", value: .string("choice")),
          (key: "instructions", value: .string(frame + "What kind of design is it?")),
          (key: "criteria", value: .object([
            (key: "brand", value: .string("Identity, campaigns and packaging")),
            (key: "product", value: .string("Apps, websites and interfaces")),
            (key: "strategy", value: .null),
          ])),
        ]))
    #expect(
      questions["fit"]?["criteria"]
        == .array(Fit.allCases.map { .string($0.criterion) }))
    #expect(questions["fit"]?["type"] == .string("score"))
    #expect(
      questions["seniority"]?["criteria"]
        == .object(["junior", "senior", "principal"].map { (key: $0, value: .null) }))
    #expect(
      questions["listsSalary"]
        == .object([
          (key: "type", value: .string("noul")),
          (key: "instructions", value: .string(frame + "Does it give a salary?")),
        ]))
    #expect(
      questions["company.studio"]?["instructions"]
        == .string(frame + "About the company.\n\nIs it a design studio or an agency?"))
  }

  @Test func `the request lists the questions as the schema does`() throws {
    let plan = try DecisionPlan(Screening.generationSchema)
    let text = try plan.questions(instructions: nil).text
    let apply = try #require(text.range(of: #""apply""#))
    let studio = try #require(text.range(of: #""company.studio""#))
    #expect(apply.lowerBound < studio.lowerBound)
    #expect(text.hasPrefix(#"{"apply":{"type":"noul","instructions":"A screening of one job listing.\n\nShould she apply?"}"#))
  }

  @Test func `a decision can be the whole response`() throws {
    let plan = try DecisionPlan(Choice<Discipline>.generationSchema)
    let questions = try plan.questions(instructions: "What kind of design is this listing for?")
    #expect(questions.keys == ["answer"])
    #expect(questions["answer"]?["instructions"] == .string("What kind of design is this listing for?"))

    let content = try plan.content(
      from: JSON(parsing: Data(#"{"answer": {"type": "choice", "probabilities": {"brand": 0.6, "product": 0.3, "strategy": 0.1}}}"#.utf8)))
    #expect(try Choice<Discipline>(GeneratedContent(json: content.text)).value == .brand)
  }

  @Test func `a lone probability needs something to say what it asks`() throws {
    let plan = try DecisionPlan(Probability.generationSchema)
    #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try plan.questions(instructions: nil)
    }
    #expect(try plan.questions(instructions: "Is this spam?")["answer"]?["instructions"] == .string("Is this spam?"))
    // A definition is enough on its own.
    #expect(try DecisionPlan(Probability.Of<CanWorkThere>.generationSchema).questions(instructions: nil).keys == ["answer"])
    // A Bool has no definition to give, so it needs the instructions.
    #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try DecisionPlan(Bool.generationSchema).questions(instructions: nil)
    }
    #expect(try DecisionPlan(Bool.generationSchema).questions(instructions: "Is this spam?").keys == ["answer"])
  }

  @Test func `a field without a guide is asked by its name`() throws {
    let plan = try DecisionPlan(Unguided.generationSchema)
    let questions = try plan.questions(instructions: nil)
    // With nothing to say, the question goes without instructions, and the
    // server asks it by its ID.
    #expect(questions["urgent"] == .object([(key: "type", value: .string("noul"))]))
  }

  @Test(arguments: ["summary", "tags", "stars"])
  func `what a decision model can't write is named`(field: String) throws {
    let (schema, problem) =
      switch field {
      case "summary": (Wordy.generationSchema, "“summary” is free text")
      case "tags": (Tagged.generationSchema, "“tags” is a list")
      default: (Rated.generationSchema, "“stars” is a number")
      }
    let error = #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try DecisionPlan(schema)
    }
    #expect(error?.errorDescription?.hasPrefix(problem) == true)
  }

  @Test func `a schema built at run time works the same`() throws {
    let root = DynamicGenerationSchema(
      name: "Triage",
      properties: [
        .init(name: "job01", description: "Is job 1 worth a closer look?", schema: .probability(named: "job01")),
        .init(
          name: "location", description: "Could she work there?",
          schema: .probability(named: "location", whenTrue: CanWorkThere.whenTrue, whenFalse: CanWorkThere.whenFalse)),
        .init(
          name: "discipline", description: "What kind of design is it?",
          schema: .choice(named: "discipline", options: Discipline.allCases.map { ($0.name, $0.criterion) })),
        .init(
          name: "fit", description: "How well does it fit her?",
          schema: .score(named: "fit", levels: Fit.allCases.map { ($0.name, $0.criterion) })),
      ]
    )
    let schema = try GenerationSchema(root: root, dependencies: [])
    let plan = try DecisionPlan(schema)
    let questions = try plan.questions(instructions: nil)
    #expect(questions.keys == ["job01", "location", "discipline", "fit"])
    #expect(questions["job01"]?["instructions"] == .string("Is job 1 worth a closer look?"))
    #expect(questions["location"]?["criteria"]?["false"] == .string(CanWorkThere.whenFalse))
    #expect(questions["discipline"]?["type"] == .string("choice"))
    #expect(questions["fit"]?["criteria"] == .array(Fit.allCases.map { .string($0.criterion) }))

    let answers = try JSON(parsing: Data(#"""
      {"job01": {"type": "noul", "noul": 0.12}, "location": {"type": "noul", "noul": 0.9},
       "discipline": {"type": "choice", "choice": "brand", "probabilities": {"brand": 0.7, "product": 0.1, "strategy": 0.2}},
       "fit": {"type": "score", "score": 1.5, "probabilities": {"0": 0.1, "1": 0.3, "2": 0.6}}}
      """#.utf8))
    let content = try GeneratedContent(json: try plan.content(from: answers).text)
    #expect(try content.value(Probability.self, forProperty: "job01") == 0.12)
    #expect(try content.value(Choice<Discipline>.self, forProperty: "discipline").value == .brand)
    #expect(try content.value(Score<Fit>.self, forProperty: "fit").mostLikely == .strong)
  }

  @Test func `content is written from the answers, in the schema's shape`() throws {
    let plan = try DecisionPlan(Screening.generationSchema)
    let content = try plan.content(from: try #require(JSON(parsing: Data(screeningAnswers.utf8))["answers"]))
    #expect(content.keys == ["apply", "location", "discipline", "fit", "seniority", "listsSalary", "company"])
    #expect(content["fit"] == .object([
      (key: "poor", value: .number(0.1)), (key: "fair", value: .number(0.3)), (key: "strong", value: .number(0.6)),
    ]))
    #expect(content["seniority"] == .string("senior"))
    #expect(content["listsSalary"] == .bool(false))
    #expect(content["company"]?["studio"]?["yes"] == .number(0.9944))
  }

  @Test func `a missing answer isn't filled in`() throws {
    let plan = try DecisionPlan(Screening.generationSchema)
    var answers = try JSON(parsing: Data(screeningAnswers.utf8))["answers"]!
    guard case .object(let members) = answers else { return }
    answers = .object(members.filter { $0.key != "fit" })
    let error = #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try plan.content(from: answers)
    }
    #expect(error == .invalidAnswer("The model returned no answer for “fit”."))
  }

  @Test func `an answer of the wrong kind is rejected`() throws {
    let plan = try DecisionPlan(Choice<Discipline>.generationSchema)
    #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try plan.content(from: JSON(parsing: Data(#"{"answer": {"type": "noul", "noul": 0.5}}"#.utf8)))
    }
    #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try plan.content(from: JSON(parsing: Data(#"{"answer": {"type": "choice", "probabilities": {"brand": 1}}}"#.utf8)))
    }
  }

  @Generable struct Unguided {
    var urgent: Bool
  }

  @Generable struct Wordy {
    var summary: String
  }

  @Generable struct Tagged {
    var tags: [String]
  }

  @Generable struct Rated {
    var stars: Int
  }
}
