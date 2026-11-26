@testable import DecisionFoundationModels
import Foundation
import FoundationModels
import Security
import Testing

/// Live tests against a running System One server.
///
/// ```
/// SYSTEMONE_TEST_ENDPOINT=http://127.0.0.1:8000/v1 \
/// SYSTEMONE_TEST_API_KEY=<your key> \
/// swift test --filter Live
/// ```
///
/// `SYSTEMONE_TEST_MODEL` defaults to `clef-oQ4e`, and
/// `SYSTEMONE_TEST_SERVER` to `omlx` (or `standard`). Instead of
/// `SYSTEMONE_TEST_API_KEY`, `SYSTEMONE_TEST_KEYCHAIN_SERVICE` names a
/// Keychain item to read the key from, whose account is the endpoint's
/// `host:port`; Sift's is `studio.moon.Sift`. That keeps the key out of the
/// scheme.
@Suite(
  "Live",
  .enabled(
    if: ProcessInfo.processInfo.environment["SYSTEMONE_TEST_ENDPOINT"] != nil,
    "Set SYSTEMONE_TEST_ENDPOINT to run."
  )
)
struct LiveTests {
  let model: SystemOneLanguageModel
  let isOMLX: Bool

  init() throws {
    let environment = ProcessInfo.processInfo.environment
    let url = try #require(environment["SYSTEMONE_TEST_ENDPOINT"].flatMap(URL.init(string:)))
    isOMLX = environment["SYSTEMONE_TEST_SERVER"] != "standard"
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 300
    model = SystemOneLanguageModel(
      name: environment["SYSTEMONE_TEST_MODEL"] ?? "clef-oQ4e",
      url: url,
      apiKey: environment["SYSTEMONE_TEST_API_KEY"]
        ?? environment["SYSTEMONE_TEST_KEYCHAIN_SERVICE"].flatMap { Self.storedKey(service: $0, for: url) },
      server: isOMLX ? .omlx : .standard,
      urlSessionConfiguration: configuration
    )
  }

  let listing = Listing(title: "Senior Brand Designer, remote (US)", company: "Landor")

  @Test func `a decision model screens a listing`() async throws {
    let session = LanguageModelSession(
      model: model,
      instructions: "Vanessa is a senior brand designer in Los Angeles, open to remote work."
    )
    let response = try await session.respond(generating: Screening.self) { listing }
    let screening = response.content

    for (name, total) in [
      ("discipline", Discipline.allCases.reduce(0) { $0 + screening.discipline[$1] }),
      ("fit", Fit.allCases.reduce(0) { $0 + screening.fit[$1] }),
    ] {
      #expect(abs(total - 1) < 0.01, "\(name) adds up to \(total)")
    }
    #expect(screening.discipline.value == .brand)
    #expect(response.usage.input.totalTokenCount > 0)
    report(
      "apply \(screening.apply.value), location \(screening.location.value),",
      "\(screening.discipline.value) \(screening.discipline[screening.discipline.value]),",
      "fit \(screening.fit.value) (\(screening.fit.mostLikely)), \(screening.seniority),",
      "salary \(screening.listsSalary), studio \(screening.company.studio.value);",
      "\(response.usage.input.totalTokenCount) tokens"
    )
  }

  @Test func `the decision types carry what the server reported`() async throws {
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(generating: Screening.self) { listing }
    let entry = try #require(session.transcript.compactMap(\.response).last)
    let answers = try JSON(try #require(entry.metadata[SystemOneLanguageModel.MetadataKey.answers]))

    #expect(answers["apply"]?["noul"]?.number == response.content.apply.value)
    for option in Discipline.allCases {
      #expect(answers["discipline"]?["probabilities"]?[option.name]?.number == response.content.discipline[option])
    }
    #expect(answers["discipline"]?["choice"]?.string == response.content.discipline.value.name)
    for (index, level) in Fit.allCases.enumerated() {
      #expect(answers["fit"]?["probabilities"]?[String(index)]?.number == response.content.fit[level])
    }
    let reported = try #require(answers["fit"]?["score"]?.number)
    #expect(abs(reported - response.content.fit.value) < 0.001)
  }

  @Test func `a state too long for the model exceeds the context`() async throws {
    try #require(isOMLX, "Only oMLX can be asked not to shorten the state.")
    let session = LanguageModelSession(model: model)
    let long = String(repeating: "A listing that goes on and on. ", count: 12_000)
    let error = await #expect(throws: LanguageModelError.self) {
      try await session.respond(to: long, generating: Screening.self)
    }
    guard case .contextSizeExceeded(let exceeded)? = error else {
      Issue.record("Expected contextSizeExceeded, got \(String(describing: error))")
      return
    }
    #expect(exceeded.tokenCount > exceeded.contextSize)
    report("\(exceeded.tokenCount) tokens; the limit is \(exceeded.contextSize)")
  }

  /// The key in the Keychain item for `url`'s `host:port`.
  private static func storedKey(service: String, for url: URL) -> String? {
    let host = url.host() ?? url.absoluteString
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: url.port.map { "\(host):\($0)" } ?? host,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
      return nil
    }
    return String(decoding: data, as: UTF8.self)
  }

  /// Prints a result, and keeps it in `.build/live.txt` to read after a run
  /// in Xcode.
  private func report(_ parts: String...) {
    let line = "[Live] " + parts.joined(separator: " ")
    print(line)
    let file = URL(filePath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: ".build/live.txt")
    if let handle = try? FileHandle(forWritingTo: file) {
      handle.seekToEndOfFile()
      handle.write(Data((line + "\n").utf8))
      try? handle.close()
    } else {
      try? Data((line + "\n").utf8).write(to: file)
    }
  }
}
