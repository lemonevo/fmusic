//
//  MP3TagReader.swift
//  fmusicKit
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//

import Foundation
@preconcurrency import ID3TagEditor

// MARK: - MP3TagReader

enum MP3TagReader {
  // ID3TagEditor skips a sole frame whose size equals the entire unpadded
  // tag. Decode that TPE1 frame directly, retaining interior NUL separators.
  private static func singleArtistFrame(_ url: URL) -> String? {
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? file.close() }
    guard let header = try? file.read(upToCount: 20), header.count == 20,
          header.prefix(6) == Data([73, 68, 51, 4, 0, 0]),
          header[10..<14] == Data("TPE1".utf8), header[19] == 0,
          header[6..<10].allSatisfy({ $0 < 128 }), header[14..<18].allSatisfy({ $0 < 128 }) else { return nil }
    let size = header[14..<18].reduce(0) { ($0 << 7) | Int($1) }
    let tag = header[6..<10].reduce(0) { ($0 << 7) | Int($1) }
    guard size + 10 == tag, (2...65536).contains(size),
          let data = try? file.read(upToCount: size), data.count == size else { return nil }
    let encodings: [String.Encoding] = [.isoLatin1, .utf16, .utf16BigEndian, .utf8]
    guard data[0] < encodings.count else { return nil }
    return String(data: data.dropFirst(), encoding: encodings[Int(data[0])])?
      .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
  }

  static func read(url: URL) -> AudioTags? {
    guard let tag = try? ID3TagEditor().read(from: url.path) else { return nil }
    let reader = ID3TagContentReader(id3Tag: tag)
    let pictures = reader.attachedPictures()
    let picture = pictures.first(where: { $0.type == .frontCover && ArtworkImageEncoder.isDecodable($0.picture) })?.picture
      ?? pictures.first(where: { $0.type != .frontCover && ArtworkImageEncoder.isDecodable($0.picture) })?.picture

    return AudioTags(
      title: reader.title(),
      artist: reader.artist() ?? singleArtistFrame(url),
      album: reader.album(),
      albumArtist: reader.albumArtist(),
      genre: reader.genre()?.description,
      year: reader.recordingYear(),
      track: reader.trackPosition()?.position,
      disc: reader.discPosition()?.position,
      lyrics: reader.unsynchronizedLyrics().first?.content,
      picture: picture
    )
  }
}
