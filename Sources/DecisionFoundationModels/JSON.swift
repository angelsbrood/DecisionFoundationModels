import Foundation
import FoundationModels

/// A JSON value whose objects keep their keys in order, so a request lists
/// its questions in the order the schema declares them.
enum JSON: Sendable, Equatable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSON])
  case object([(key: String, value: JSON)])

  static func == (lhs: JSON, rhs: JSON) -> Bool {
    switch (lhs, rhs) {
    case (.null, .null): true
    case (.bool(let a), .bool(let b)): a == b
    case (.number(let a), .number(let b)): a == b
    case (.string(let a), .string(let b)): a == b
    case (.array(let a), .array(let b)): a == b
    case (.object(let a), .object(let b)):
      a.count == b.count && zip(a, b).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    default: false
    }
  }

  /// The value of `key`, if this is an object that has it.
  subscript(key: String) -> JSON? {
    guard case .object(let members) = self else { return nil }
    return members.first { $0.key == key }?.value
  }

  var string: String? {
    if case .string(let value) = self { value } else { nil }
  }

  var number: Double? {
    if case .number(let value) = self { value } else { nil }
  }

  /// An object's keys, in order.
  var keys: [String] {
    if case .object(let members) = self { members.map(\.key) } else { [] }
  }
}

// MARK: - Writing

extension JSON {
  /// Compact JSON text.
  var text: String {
    var output = ""
    write(to: &output)
    return output
  }

  var data: Data { Data(text.utf8) }

  private func write(to output: inout String) {
    switch self {
    case .null:
      output += "null"
    case .bool(let value):
      output += value ? "true" : "false"
    case .number(let value):
      output += Self.text(for: value)
    case .string(let value):
      Self.write(value, to: &output)
    case .array(let values):
      output += "["
      for (index, value) in values.enumerated() {
        if index > 0 { output += "," }
        value.write(to: &output)
      }
      output += "]"
    case .object(let members):
      output += "{"
      for (index, member) in members.enumerated() {
        if index > 0 { output += "," }
        Self.write(member.key, to: &output)
        output += ":"
        member.value.write(to: &output)
      }
      output += "}"
    }
  }

  private static func text(for number: Double) -> String {
    guard number.isFinite else { return "null" }
    if number == number.rounded(), abs(number) < 1e15 {
      return String(Int64(number))
    }
    return "\(number)"
  }

  private static func write(_ string: String, to output: inout String) {
    output += "\""
    for scalar in string.unicodeScalars {
      switch scalar {
      case "\"": output += "\\\""
      case "\\": output += "\\\\"
      case "\n": output += "\\n"
      case "\r": output += "\\r"
      case "\t": output += "\\t"
      case "\u{08}": output += "\\b"
      case "\u{0C}": output += "\\f"
      case _ where scalar.value < 0x20:
        output += "\\u" + String(repeating: "0", count: 4 - String(scalar.value, radix: 16).count)
          + String(scalar.value, radix: 16)
      default:
        output.unicodeScalars.append(scalar)
      }
    }
    output += "\""
  }
}

// MARK: - Reading

extension JSON: Decodable {
  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSON].self) {
      self = .array(value)
    } else {
      // Objects arrive unordered; sort their keys so they read the same way
      // every time.
      let members = try container.decode([String: JSON].self)
      self = .object(members.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) })
    }
  }

  init(parsing data: Data) throws {
    self = try JSONDecoder().decode(JSON.self, from: data)
  }
}

// MARK: - Generated content

extension JSON {
  /// The same value as `content`, with its keys in the content's order.
  init(_ content: GeneratedContent) throws {
    switch content.kind {
    case .null:
      self = .null
    case .bool(let value):
      self = .bool(value)
    case .number(let value):
      self = .number(value)
    case .string(let value):
      self = .string(value)
    case .array(let values):
      self = .array(try values.map(JSON.init))
    case .structure(let properties, let orderedKeys):
      let order = orderedKeys + properties.keys.filter { !orderedKeys.contains($0) }.sorted()
      self = .object(
        try order.compactMap { key in try properties[key].map { (key: key, value: try JSON($0)) } })
    @unknown default:
      self = try JSON(parsing: Data(content.jsonString.utf8))
    }
  }

  /// This value as generated content, for a response's metadata.
  var generatedContent: GeneratedContent {
    switch self {
    case .null:
      GeneratedContent(kind: .null)
    case .bool(let value):
      GeneratedContent(kind: .bool(value))
    case .number(let value):
      GeneratedContent(kind: .number(value))
    case .string(let value):
      GeneratedContent(kind: .string(value))
    case .array(let values):
      GeneratedContent(kind: .array(values.map(\.generatedContent)))
    case .object(let members):
      GeneratedContent(
        kind: .structure(
          properties: Dictionary(
            members.map { ($0.key, $0.value.generatedContent) },
            uniquingKeysWith: { first, _ in first }),
          orderedKeys: members.map(\.key)
        ))
    }
  }
}
