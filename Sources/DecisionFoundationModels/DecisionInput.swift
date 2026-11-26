import Foundation
import FoundationModels
import UniformTypeIdentifiers
#if canImport(CoreImage)
import CoreImage
import ImageIO
#endif

/// What a decision model reads, taken from a session's transcript.
///
/// The latest prompt is the state, the thing being decided about. Text stays
/// text; a `Generable` value becomes its JSON object, so its fields keep their
/// names; a prompt of several segments becomes an array of them. The
/// instructions are read as text, for the model to place (see
/// `SystemOneLanguageModel.InstructionsPlacement`). Earlier prompts and
/// responses aren't read: each response is a decision about one state.
struct DecisionInput: Sendable {
  /// The session's instructions, as text.
  var instructions: String?
  var state: JSON
  /// Images from the prompt and instructions, as data URIs.
  var images: [String] = []

  init(_ transcript: some BidirectionalCollection<Transcript.Entry>, acceptsImages: Bool) throws {
    var images: [String] = []

    func value(of segment: Transcript.Segment, in entry: Transcript.Entry) throws -> JSON? {
      switch segment {
      case .text(let text):
        return .string(text.content)
      case .structure(let structure):
        return try JSON(structure.content)
      case .attachment(let attachment):
        switch attachment.content {
        case .image(let image) where acceptsImages:
          images.append(try Self.dataURI(for: image, in: entry))
          return nil
        case .image:
          throw Self.unsupported(entry, "This model doesn't read images.")
        case .data(let data):
          throw Self.unsupported(entry, "A decision model can't read \(data.contentType.identifier) attachments.")
        @unknown default:
          throw Self.unsupported(entry, "A decision model can't read this attachment.")
        }
      @unknown default:
        throw Self.unsupported(entry, "A decision model can't read this kind of segment.")
      }
    }

    if let entry = transcript.first(where: \.isInstructions), case .instructions(let instructions) = entry {
      let parts = try instructions.segments.compactMap { segment -> String? in
        switch try value(of: segment, in: entry) {
        case .string(let text)?: text
        case let value?: value.text
        case nil: nil
        }
      }
      self.instructions = parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    guard let entry = transcript.last(where: \.isPrompt), case .prompt(let prompt) = entry else {
      throw SystemOneLanguageModel.RequestError.invalidRequest("There's no prompt to decide about.")
    }
    let values = try prompt.segments.compactMap { try value(of: $0, in: entry) }
    switch values.count {
    case 0: state = .string("")
    case 1: state = values[0]
    default: state = .array(values)
    }
    self.images = images
  }

  private static func unsupported(_ entry: Transcript.Entry, _ description: String) -> LanguageModelError {
    .unsupportedTranscriptContent(
      LanguageModelError.UnsupportedTranscriptContent(
        unsupportedContent: [entry], debugDescription: description))
  }

  /// The image, turned upright, as a JPEG data URI.
  private static func dataURI(for image: Transcript.ImageAttachment, in entry: Transcript.Entry) throws -> String {
    #if canImport(CoreImage)
    let upright = CIImage(cgImage: image.cgImage).oriented(image.orientation)
    guard
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let data = imageContext.jpegRepresentation(
        of: upright,
        colorSpace: colorSpace,
        options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9]
      )
    else {
      throw unsupported(entry, "The image couldn't be encoded as a JPEG.")
    }
    return "data:image/jpeg;base64," + data.base64EncodedString()
    #else
    throw unsupported(entry, "Images need Core Image to encode them.")
    #endif
  }
}

#if canImport(CoreImage)
/// Core Image contexts are expensive to make and safe to share.
private let imageContext = CIContext()
#endif

extension Transcript.Entry {
  fileprivate var isInstructions: Bool {
    if case .instructions = self { true } else { false }
  }

  fileprivate var isPrompt: Bool {
    if case .prompt = self { true } else { false }
  }
}
