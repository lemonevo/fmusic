import AVFoundation
import Foundation

/// Keep original separators and NUL-delimited artist fields until ArtistCredits resolves them.
struct AudioTags: Sendable {
  var title: String?
  var artist: String?
  var album: String?
  var albumArtist: String?
  var genre: String?
  var year: Int?
  var track: Int?
  var disc: Int?
  var lyrics: String?
  var replayGain: Float?
  var duration: Int?
  var picture: Data?
  static func read(_ url: URL, probeFormat: Bool = false) async -> Self {
    let native: Self?
    if probeFormat {
      // Cached files can have generic extensions.
      native = FlacTagReader.read(url: url) ?? MP3TagReader.read(url: url)
    } else {
      native = switch url.pathExtension.lowercased() {
      case "flac": FlacTagReader.read(url: url)
      case "mp3": MP3TagReader.read(url: url)
      default: nil
      }
    }
    var tags = native ?? Self()
    if tags.duration != nil { return tags }
    let asset = AVURLAsset(url: url)
    tags.duration = await mediaDurationSeconds(asset: asset)
    guard native == nil else { return tags }
    let common = (try? await asset.load(.commonMetadata)) ?? []
    let raw = (try? await asset.load(.metadata)) ?? []
    tags.title = await stringValue(in: common, identifier: .commonIdentifierTitle)
    tags.artist = await stringValue(in: common, identifier: .commonIdentifierArtist)
    tags.album = await stringValue(in: common, identifier: .commonIdentifierAlbumName)
    tags.albumArtist = await stringValue(in: raw, identifier: .iTunesMetadataAlbumArtist)
    let image = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork).first
    if let data = try? await image?.load(.dataValue), ArtworkImageEncoder.isDecodable(data) {
      tags.picture = data
    }
    return tags
  }

  nonisolated private static func mediaDurationSeconds(asset: AVURLAsset) async -> Int? {
    guard let duration = try? await asset.load(.duration) else { return nil }
    let seconds = CMTimeGetSeconds(duration)
    guard seconds.isFinite, seconds > 0 else { return nil }
    return max(1, Int(seconds.rounded()))
  }

  nonisolated static func stringValue(
    in metadata: [AVMetadataItem],
    identifier: AVMetadataIdentifier
  ) async
    -> String? {
    var values = [String]()
    for item in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier) {
      if let string = try? await item.load(.stringValue), !string.isEmpty {
        values.append(string)
      } else if let string = try? await item.load(.value) as? String, !string.isEmpty {
        values.append(string)
      }
      if identifier != .commonIdentifierArtist, let first = values.first { return first }
    }
    return values.isEmpty ? nil : values.joined(separator: "\0")
  }
}
