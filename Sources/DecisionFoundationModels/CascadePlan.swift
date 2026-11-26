public import Foundation
import FoundationModels

/// How a request divides between a cascade's two models.
///
/// Without a part, both models answer the whole request, and the
/// deliberation model's answer, when it's asked, takes the intuition's
/// place. With one, the deliberation model answers only that part of the
/// response, an optional property of the response type, and the intuition
/// answers the rest.
struct CascadePlan: Sendable {
  /// What the intuition is asked.
  var intuitionSchema: GenerationSchema?
  /// What the deliberation model is asked.
  var deliberationSchema: GenerationSchema?
  /// Where the deliberation model's answer goes, when it answers a part.
  var part: Part?

  struct Part: Sendable {
    /// The property that holds the part.
    var key: String
    /// The response type's properties, in order.
    var order: [String]

    /// `intuition` with `part` in its place.
    func merge(_ part: GeneratedContent, into intuition: GeneratedContent) -> GeneratedContent {
      guard case .structure(var properties, _) = intuition.kind else { return intuition }
      properties[key] = part
      return GeneratedContent(
        kind: .structure(properties: properties, orderedKeys: order.filter { properties[$0] != nil }))
    }

    /// `content` without the part, as the intuition answers it.
    func removing(from content: GeneratedContent) -> GeneratedContent {
      guard case .structure(var properties, let keys) = content.kind, properties[key] != nil else {
        return content
      }
      properties[key] = nil
      return GeneratedContent(kind: .structure(properties: properties, orderedKeys: keys.filter { $0 != key }))
    }
  }

  /// - Parameters:
  ///   - schema: What the request asks for.
  ///   - name: The schema name of the type the deliberation model answers,
  ///     or `nil` for the whole response.
  init(schema: GenerationSchema?, part name: String?) throws {
    guard let name else {
      intuitionSchema = schema
      deliberationSchema = schema
      return
    }
    guard let schema else {
      throw CascadeError.invalidRequest(
        "The deliberation model answers a \(name) within each response, so ask for a type that has one.")
    }

    let root = try JSON(parsing: JSONEncoder().encode(schema))
    let typeName = root["title"]?.string ?? "the response"
    let reference = "#/$defs/\(name)"
    guard case .object(let properties)? = root["properties"] else {
      throw CascadeError.invalidRequest(
        "The deliberation model answers a \(name) within each response, and \(typeName) has no properties to hold one.")
    }
    let keys = properties.filter { $0.value["$ref"]?.string == reference }.map(\.key)
    guard let key = keys.first else {
      throw CascadeError.invalidRequest(
        "The deliberation model answers a \(name) within each response, and \(typeName) has no \(name) property. It needs one, optional, of its own.")
    }
    guard keys.count == 1 else {
      throw CascadeError.invalidRequest(
        "\(typeName) has \(keys.count) \(name) properties (\(keys.joined(separator: ", "))). The deliberation model answers one.")
    }
    let required = root["required"]?.strings ?? []
    guard !required.contains(key) else {
      throw CascadeError.invalidRequest(
        "\(typeName).\(key) must be optional: it's empty when the deliberation model isn't asked.")
    }
    guard case .object(var definition)? = root["$defs"]?[name] else {
      throw CascadeError.invalidRequest("\(typeName)'s schema doesn't define \(name).")
    }

    // The intuition answers the response without the part.
    var intuitionRoot = root
    intuitionRoot.set(
      "properties", to: .object(properties.filter { $0.key != key }))
    if let order = root["x-order"]?.strings {
      intuitionRoot.set("x-order", to: .array(order.filter { $0 != key }.map(JSON.string)))
    }
    // The deliberation model answers the part alone, framed by the
    // property's guide when it has one.
    if let guide = properties.first(where: { $0.key == key })?.value["description"] {
      definition.removeAll { $0.key == "description" }
      definition.append((key: "description", value: guide))
    }
    if let definitions = root["$defs"] {
      definition.append((key: "$defs", value: definitions))
    }

    intuitionSchema = try JSONDecoder().decode(GenerationSchema.self, from: intuitionRoot.data)
    deliberationSchema = try JSONDecoder().decode(GenerationSchema.self, from: JSON.object(definition).data)
    part = Part(key: key, order: root["x-order"]?.strings ?? properties.map(\.key))
  }

  /// The schema name of `type`, which the response type's schema uses to
  /// refer to it.
  static func name(of type: any Generable.Type) -> String {
    let schema = try? JSON(parsing: JSONEncoder().encode(type.generationSchema))
    return schema?["title"]?.string ?? String(describing: type)
  }
}

/// Why a cascade couldn't answer a request.
public enum CascadeError: LocalizedError, Sendable, Equatable {
  /// The request can't be answered the way the cascade is set up. The
  /// description says why.
  case invalidRequest(String)

  public var errorDescription: String? {
    switch self {
    case .invalidRequest(let description): description
    }
  }
}

extension JSON {
  /// The strings in an array.
  fileprivate var strings: [String]? {
    guard case .array(let items) = self else { return nil }
    return items.compactMap(\.string)
  }

  /// Sets an object's member, keeping its place.
  fileprivate mutating func set(_ key: String, to value: JSON) {
    guard case .object(var members) = self else { return }
    if let index = members.firstIndex(where: { $0.key == key }) {
      members[index].value = value
    } else {
      members.append((key: key, value: value))
    }
    self = .object(members)
  }
}
