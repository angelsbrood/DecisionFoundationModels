@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import ImageIO
import Testing

/// Tests that talk to the mock server, which they share, so one at a time.
@Suite(.serialized) struct ServerTests {
  // MARK: Requests

  @Test(arguments: [
    ("https://systemone.test/v1", "https://systemone.test/v1/systemone"),
    ("https://systemone.test", "https://systemone.test/v1/systemone"),
    ("https://systemone.test/api/v2", "https://systemone.test/api/v2/systemone"),
    ("https://systemone.test/v1/systemone", "https://systemone.test/v1/systemone"),
  ])
  func `the endpoint follows the base URL`(base: String, endpoint: String) async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel(url: base))
    _ = try await session.respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.lastRequest.url?.absoluteString == endpoint)
    #expect(try MockServer.lastRequest.httpMethod == "POST")
  }

  @Test func `the key is a bearer token, unless a header says otherwise`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    _ = try await LanguageModelSession(model: makeModel())
      .respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.lastRequest.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    #expect(try MockServer.lastRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")

    _ = try await LanguageModelSession(model: makeModel(headers: ["Authorization": "Token other"]))
      .respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.lastRequest.value(forHTTPHeaderField: "Authorization") == "Token other")

    _ = try await LanguageModelSession(model: makeModel(apiKey: nil))
      .respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.lastRequest.value(forHTTPHeaderField: "Authorization") == nil)
  }

  @Test func `a text prompt is the state`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    _ = try await session.respond(to: "Senior Designer at Landor, Los Angeles", generating: Screening.self)
    let body = try MockServer.body
    let text = String(decoding: try #require(try MockServer.lastRequest.httpBody), as: UTF8.self)
    #expect(text.hasPrefix(#"{"model":"clef-oQ4e","state":"Senior Designer at Landor, Los Angeles","questions":{"apply":"#))
    #expect(Set(body.keys) == ["model", "state", "questions"])
    #expect(body["state"] == .string("Senior Designer at Landor, Los Angeles"))
    #expect(body["questions"]?.keys.count == 7)
  }

  @Test func `a Generable prompt is the state, with its fields named`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    _ = try await session.respond(generating: Screening.self) {
      Listing(title: "Senior Designer", company: "Landor")
    }
    #expect(
      try MockServer.body["state"]
        == .object([(key: "company", value: .string("Landor")), (key: "title", value: .string("Senior Designer"))]))
  }

  @Test func `a prompt of several parts is an array`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    _ = try await session.respond(generating: Screening.self) {
      "Her notes: she'd move for the right studio."
      Listing(title: "Senior Designer", company: "Landor")
    }
    guard case .array(let parts)? = try MockServer.body["state"] else {
      Issue.record("The state isn't an array.")
      return
    }
    #expect(parts.count == 2)
    #expect(parts[0] == .string("Her notes: she'd move for the right studio."))
    #expect(parts[1]["company"] == .string("Landor"))
  }

  @Test func `instructions frame every question`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel(), instructions: "Screen listings for Vanessa.")
    _ = try await session.respond(to: "A listing", generating: Screening.self)
    let questions = try #require(try MockServer.body["questions"])
    for id in questions.keys {
      #expect(questions[id]?["instructions"]?.string?.hasPrefix("Screen listings for Vanessa.\n\n") == true)
    }
    #expect(try MockServer.body["state"] == .string("A listing"))
  }

  @Test func `each response decides about its own prompt`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    _ = try await session.respond(to: "The first listing", generating: Screening.self)
    _ = try await session.respond(to: "The second listing", generating: Screening.self)
    #expect(try MockServer.body["state"] == .string("The second listing"))
    #expect(session.transcript.count == 4)
  }

  @Test func `a standard server gets the System One API alone`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    _ = try await LanguageModelSession(model: makeModel(server: .standard))
      .respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.body["truncate"] == nil)
    #expect(makeModel(server: .standard).capabilities.contains(.vision) == false)
  }

  @Test func `oMLX is asked to report a state too long rather than cut it`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    _ = try await LanguageModelSession(model: makeModel(server: .omlx))
      .respond(to: "A listing", generating: Screening.self)
    #expect(try MockServer.body["truncate"] == .bool(false))
  }

  @Test func `oMLX gets images as data URIs`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let model = makeModel(server: .omlx)
    #expect(model.capabilities.contains(.vision))
    _ = try await LanguageModelSession(model: model).respond(generating: Screening.self) {
      "A photo of the listing"
      Attachment(makeImage(), orientation: .right)
    }
    let body = try MockServer.body
    #expect(body["state"] == .string("A photo of the listing"))
    guard case .array(let images)? = body["images"], images.count == 1,
      let uri = images[0].string, uri.hasPrefix("data:image/jpeg;base64,"),
      let data = Data(base64Encoded: String(uri.dropFirst("data:image/jpeg;base64,".count))),
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
      Issue.record("No JPEG data URI in \(try MockServer.body.text.prefix(200))")
      return
    }
    // Turned upright: the 8 × 4 image was on its side.
    #expect(image.width == 4)
    #expect(image.height == 8)
  }

  @Test func `a decision model can't write text`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    await #expect(throws: SystemOneLanguageModel.RequestError.schemaRequired) {
      try await session.respond(to: "Hello!")
    }
    #expect(MockServer.requests.isEmpty)
  }

  // MARK: Responses

  @Test func `answers arrive typed`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    let screening = try await session.respond(to: "A listing", generating: Screening.self).content
    #expect(screening.apply == 0.8312)
    #expect(screening.location > 0.85)
    #expect(screening.discipline.value == .brand)
    #expect(screening.discipline[.strategy] == 0.2)
    #expect(screening.fit.mostLikely == .strong)
    #expect(abs(screening.fit.value - 1.5) < 1e-9)
    #expect(screening.seniority == .senior)
    #expect(screening.listsSalary == false)
    #expect(screening.company.studio > 0.99)
  }

  @Test func `kept answers make the response again`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    let response = try await session.respond(to: "A listing", generating: Screening.self)
    let entry = try #require(session.transcript.compactMap(\.response).last)
    let answers = try #require(entry.metadata[SystemOneLanguageModel.MetadataKey.answers])

    let content = try SystemOneLanguageModel.content(of: Screening.generationSchema, answers: answers)
    let again = try Screening(content)
    #expect(again.apply == response.content.apply)
    #expect(again.discipline == response.content.discipline)
    #expect(again.fit == response.content.fit)
    #expect(again.company.studio == response.content.company.studio)
  }

  @Test func `a response records the questions, the answers and the tokens`() async throws {
    MockServer.reset(.init(body: screeningAnswers))
    let session = LanguageModelSession(model: makeModel())
    let response = try await session.respond(to: "A listing", generating: Screening.self)

    let entry = try #require(session.transcript.compactMap(\.response).last)
    #expect(try entry.metadata[SystemOneLanguageModel.MetadataKey.model]?.value(String.self) == "clef-oQ4e")
    let answers = try #require(entry.metadata[SystemOneLanguageModel.MetadataKey.answers])
    // The server's own confidence, which the decision types leave out.
    #expect(try JSON(answers)["discipline"]?["confidence"] == .number(0.7))
    let questions = try #require(entry.metadata[SystemOneLanguageModel.MetadataKey.questions])
    #expect(try JSON(questions)["apply"]?["type"] == .string("noul"))
    #expect(response.content.apply.value == 0.8312)
    #expect(response.usage.input.totalTokenCount == 1834)
    #expect(response.usage.output.totalTokenCount == 0)
  }

  @Test func `spaces before the reply are fine`() async throws {
    MockServer.reset(.init(body: "   " + screeningAnswers))
    let screening = try await LanguageModelSession(model: makeModel())
      .respond(to: "A listing", generating: Screening.self).content
    #expect(screening.apply == 0.8312)
  }

  @Test func `an answer the server left out is an error`() async throws {
    MockServer.reset(.init(body: #"{"model": "clef-oQ4e", "answers": {"apply": {"type": "noul", "noul": 0.5}}}"#))
    let session = LanguageModelSession(model: makeModel())
    await #expect(throws: SystemOneLanguageModel.RequestError.invalidAnswer("The model returned no answer for “location”.")) {
      try await session.respond(to: "A listing", generating: Screening.self)
    }
  }

  // MARK: Errors

  @Test func `a rejected key is the server's error`() async throws {
    MockServer.reset(.init(
      status: 401,
      body: #"{"error": {"message": "Invalid API key", "type": "authentication_error", "param": null, "code": null}}"#))
    let error = await #expect(throws: SystemOneLanguageModel.ServerError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
    #expect(error == .init(statusCode: 401, message: "Invalid API key", type: "authentication_error"))
  }

  @Test func `oMLX's state too long for Clef exceeds the context`() async throws {
    MockServer.reset(.init(
      status: 413,
      body: #"{"error": {"message": "the request needs 17021 tokens; the limit is 16384", "type": "invalid_request_error"}}"#))
    let error = await #expect(throws: LanguageModelError.self) {
      try await LanguageModelSession(model: makeModel(server: .omlx)).respond(to: "A listing", generating: Screening.self)
    }
    guard case .contextSizeExceeded(let exceeded)? = error else {
      Issue.record("Expected contextSizeExceeded, got \(String(describing: error))")
      return
    }
    #expect(exceeded.tokenCount == 17021)
    #expect(exceeded.contextSize == 16384)
  }

  @Test func `TypeSafe's state too long exceeds the context`() async throws {
    MockServer.reset(.init(status: 400, body: #"{"detail": "max_tokens_exceeded: the request is too long for jev-1.14"}"#))
    let error = await #expect(throws: LanguageModelError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
    guard case .contextSizeExceeded? = error else {
      Issue.record("Expected contextSizeExceeded, got \(String(describing: error))")
      return
    }
  }

  @Test(arguments: [429, 503, 529])
  func `a busy server rate-limits`(status: Int) async throws {
    MockServer.reset(.init(
      status: status, body: #"{"error": {"message": "Busy", "type": "server_error"}}"#,
      headers: ["Retry-After": "30"]))
    let error = await #expect(throws: LanguageModelError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
    guard case .rateLimited(let limited)? = error else {
      Issue.record("Expected rateLimited, got \(String(describing: error))")
      return
    }
    let wait = try #require(limited.resetDate).timeIntervalSinceNow
    #expect((25...31).contains(wait))
  }

  @Test func `an error after oMLX has started its reply is still an error`() async throws {
    MockServer.reset(.init(
      body: "  " + #"{"error": {"message": "this model has no vision tower", "type": "invalid_request_error", "param": null, "code": null}}"#))
    let error = await #expect(throws: SystemOneLanguageModel.ServerError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
    #expect(error?.statusCode == nil)
    #expect(error?.message == "this model has no vision tower")
  }

  @Test func `validation errors name what's wrong`() async throws {
    MockServer.reset(.init(
      status: 422,
      body: #"{"detail": [{"loc": ["body", "questions", "fit", "criteria"], "msg": "List should have at most 10 items", "type": "too_long"}]}"#))
    let error = await #expect(throws: SystemOneLanguageModel.ServerError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
    #expect(error?.message == "body.questions.fit.criteria: List should have at most 10 items")
  }

  @Test func `a reply that isn't System One is an error`() async throws {
    MockServer.reset(.init(body: "<html>Not here</html>"))
    await #expect(throws: SystemOneLanguageModel.RequestError.self) {
      try await LanguageModelSession(model: makeModel()).respond(to: "A listing", generating: Screening.self)
    }
  }
}
