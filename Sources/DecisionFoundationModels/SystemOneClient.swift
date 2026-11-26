import Foundation
import FoundationModels

/// Sends System One requests and reads the replies, turning a server's
/// errors into the framework's where they mean the same thing.
struct SystemOneClient: Sendable {
  var endpoint: URL
  var headers: [String: String]
  var session: URLSession

  struct Reply: Sendable {
    /// The model that answered, as the server names it.
    var model: String?
    /// The answers, keyed by question ID.
    var answers: JSON
    var inputTokens: Int?
    var outputTokens: Int?
  }

  func decide(_ body: JSON) async throws -> Reply {
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.httpBody = body.data
    for (field, value) in headers {
      request.setValue(value, forHTTPHeaderField: field)
    }

    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw SystemOneLanguageModel.RequestError.invalidResponse("The server's reply wasn't HTTP.")
    }
    guard (200..<300).contains(http.statusCode) else {
      throw Self.error(
        statusCode: http.statusCode, body: data,
        retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    // oMLX keeps a long request's connection open by sending spaces, which
    // JSON allows before a value. Once it has, the status is already 200,
    // so a failure can only arrive as an error in the body.
    guard let reply = try? JSON(parsing: data) else {
      throw SystemOneLanguageModel.RequestError.invalidResponse(
        "The server's reply isn't JSON: \(Self.excerpt(data))")
    }
    if reply["error"] != nil || (reply["detail"] != nil && reply["answers"] == nil) {
      throw Self.error(statusCode: nil, body: data, retryAfter: nil)
    }
    guard let answers = reply["answers"], case .object = answers else {
      throw SystemOneLanguageModel.RequestError.invalidResponse(
        "The server's reply has no answers: \(Self.excerpt(data))")
    }
    return Reply(
      model: reply["model"]?.string,
      answers: answers,
      inputTokens: reply["usage"]?["input_tokens"]?.number.map { Int($0) },
      outputTokens: reply["usage"]?["output_tokens"]?.number.map { Int($0) }
    )
  }

  // MARK: Errors

  /// The error a failed request means.
  ///
  /// - A state too long for the model becomes
  ///   `LanguageModelError.contextSizeExceeded`: oMLX's 413 (with
  ///   `truncate: false`), TypeSafe's `max_tokens_exceeded`, and the
  ///   OpenAI-style `context_length_exceeded`.
  /// - 429, 503 (oMLX's queue is full, or it's busy) and 529 (TypeSafe is
  ///   overloaded) become `LanguageModelError.rateLimited`, with the time
  ///   from `Retry-After`.
  /// - Anything else is a ``SystemOneLanguageModel/ServerError`` with the
  ///   server's message.
  static func error(statusCode: Int?, body: Data, retryAfter: String?) -> any Error {
    let (message, type, code) = describe(body, statusCode: statusCode)
    let raw = String(decoding: body, as: UTF8.self)

    if raw.contains("max_tokens_exceeded") || code == "context_length_exceeded"
      || message.localizedCaseInsensitiveContains("maximum context length")
      || ((statusCode == 413 || statusCode == nil) && message.contains("tokens") && message.contains("limit is"))
    {
      // oMLX: "the request needs 17021 tokens; the limit is 16384".
      let numbers = message.matches(of: /\d+/).compactMap { Int($0.output) }
      return LanguageModelError.contextSizeExceeded(
        LanguageModelError.ContextSizeExceeded(
          contextSize: numbers.count > 1 ? numbers[1] : 0,
          tokenCount: numbers.first ?? 0,
          debugDescription: message
        ))
    }

    if [429, 503, 529].contains(statusCode) || type == "rate_limit_error" {
      return LanguageModelError.rateLimited(
        LanguageModelError.RateLimited(
          resetDate: retryAfter.flatMap(resetDate),
          debugDescription: message
        ))
    }

    return SystemOneLanguageModel.ServerError(
      statusCode: statusCode, message: message, type: type, code: code)
  }

  /// The message, type and code in an error body, in any of the shapes
  /// servers use: OpenAI's `{"error": {…}}`, FastAPI's `{"detail": …}`, or
  /// plain text.
  private static func describe(
    _ body: Data, statusCode: Int?
  ) -> (message: String, type: String?, code: String?) {
    let fallback = statusCode.map { "The server answered \($0)." } ?? "The server reported an error."
    guard let json = try? JSON(parsing: body) else {
      let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return (text.isEmpty ? fallback : text, nil, nil)
    }

    func text(_ value: JSON?) -> String? {
      switch value {
      case .string(let string)?: string
      case .number(let number)?:
        number == number.rounded() && abs(number) < 1e15 ? String(Int64(number)) : "\(number)"
      default: nil
      }
    }

    switch json["error"] {
    case .object?:
      return (
        text(json["error"]?["message"]) ?? json["error"]!.text,
        text(json["error"]?["type"]),
        text(json["error"]?["code"])
      )
    case .string(let message)?:
      return (message, nil, nil)
    default:
      break
    }

    switch json["detail"] {
    case .string(let message)?:
      return (message, nil, nil)
    case .array(let problems)?:
      // FastAPI's validation errors: where, and what's wrong.
      let lines = problems.map { problem -> String in
        var location: [String] = []
        if case .array(let parts)? = problem["loc"] { location = parts.compactMap { text($0) } }
        let message = text(problem["msg"]) ?? problem.text
        return location.isEmpty ? message : "\(location.joined(separator: ".")): \(message)"
      }
      return (lines.joined(separator: "; "), nil, nil)
    case let detail?:
      return (text(detail["message"]) ?? detail.text, text(detail["type"]), text(detail["code"]))
    case nil:
      return (json.text, nil, nil)
    }
  }

  /// `Retry-After` is a number of seconds or an HTTP date.
  private static func resetDate(_ value: String) -> Date? {
    if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) {
      return Date.now.addingTimeInterval(seconds)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: value)
  }

  private static func excerpt(_ data: Data) -> String {
    let text = String(decoding: data.prefix(300), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? "(empty)" : text
  }
}
