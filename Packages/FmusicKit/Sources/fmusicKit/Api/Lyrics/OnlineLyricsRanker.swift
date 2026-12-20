//
//  OnlineLyricsRanker.swift
//  fmusicKit
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <http://www.gnu.org/licenses/>.
//
//  Online lookup and candidate ranking are independently implemented after studying
//  LyricsX-Next (MPL-2.0); no source code is copied from that project.
//

import Foundation

// MARK: - OnlineLyricsRanker

enum OnlineLyricsRanker {
  /// Returns nil when the candidate is not a plausible match.
  static func score(candidate: OnlineLyricsCandidate, query: OnlineLyricsQuery) -> Int? {
    guard var score = identityScore(
      title: query.title, artist: query.artist,
      candidateTitle: candidate.title, candidateArtist: candidate.artist
    ) else { return nil }

    // A provider may put the recording version only in its album field.
    if !query.album.isEmpty, !candidate.album.isEmpty {
      let expected = LyricsRecording.versions(query.title).union(LyricsRecording.versions(query.album))
      let actual = LyricsRecording.versions(candidate.title).union(LyricsRecording.versions(candidate.album))
      guard expected == actual else { return nil }
    }
    let queryAlbum = albumKey(query.album)
    let candidateAlbum = albumKey(candidate.album)
    if !queryAlbum.isEmpty, !candidateAlbum.isEmpty {
      if queryAlbum == candidateAlbum {
        score += 15
      } else {
        score -= 10
      }
    }

    if query.duration > 0, candidate.duration > 0 {
      let deltaMs = abs(query.duration - candidate.duration)
      let toleranceMs = LyricsRecording.durationTolerance(query.duration)
      guard deltaMs <= toleranceMs else { return nil }
      score += max(0, 10 - deltaMs / 1000)
    }

    // Without timing evidence, a different release cannot establish identity.
    if !queryAlbum.isEmpty, !candidateAlbum.isEmpty, queryAlbum != candidateAlbum,
       query.duration <= 0 || candidate.duration <= 0 { return nil }
    if artistNames(query.artist).isEmpty {
      guard !queryAlbum.isEmpty, queryAlbum == candidateAlbum,
            query.duration > 0, candidate.duration > 0 else { return nil }
    }
    return score + candidate.source.priorityBonus
  }

  static func albumKey(_ name: String) -> String {
    normalized(FileSourceLibraryWriter.strippedReleaseSuffix(name))
  }

  static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
    let key = albumKey(lhs)
    return !key.isEmpty && key == albumKey(rhs)
  }

  // Apply the same checks when a provider performs a second lookup for the lyric file.
  static func identityScore(
    title: String, artist: String, candidateTitle: String, candidateArtist: String
  ) -> Int? {
    guard LyricsRecording.versionsMatch(title, candidateTitle) else { return nil }
    let titles = titleVariants(title)
    let alternatives = titleVariants(candidateTitle)
    let exact = !titles.isDisjoint(with: alternatives)
    guard exact || hasLatinEquivalent(titles, alternatives) else { return nil }

    let score = exact ? 60 : 48
    let expected = artistNames(artist)
    guard !expected.isEmpty else { return score }
    let actual = artistNames(candidateArtist)
    guard expected == actual else { return nil }
    return score + 25
  }

  // MARK: Text normalization

  private static let simplifiedTransform = StringTransform("Traditional-Simplified")

  private static func normalized(_ text: String) -> String {
    let simplified = text.applyingTransform(simplifiedTransform, reverse: false) ?? text
    let folded = simplified.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: .current
    )
    let scalars = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
    return String(String.UnicodeScalarView(scalars))
  }

  private static func latinNormalized(_ text: String) -> String {
    let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
    return normalized(latin)
  }

  private static func containsNonASCII(_ text: String) -> Bool {
    text.unicodeScalars.contains { !$0.isASCII }
  }

  private static func hasLatinEquivalent(_ lhs: Set<String>, _ rhs: Set<String>) -> Bool {
    // Transliteration is for cross-script aliases, never two homophones in Han script.
    guard lhs.contains(where: containsNonASCII) != rhs.contains(where: containsNonASCII)
    else { return false }
    let latinLHS = Set(lhs.map(latinNormalized).filter { $0.count >= 3 })
    let latinRHS = Set(rhs.map(latinNormalized).filter { $0.count >= 3 })
    return !latinLHS.isDisjoint(with: latinRHS)
  }

  private static func titleVariants(_ raw: String) -> Set<String> {
    let stripped = LyricsRecording.removingVersionLabels(raw)
    let withoutFeatures = stripped.replacingOccurrences(
      of: #"(?i)\b(?:feat|ft|prod)\.?\s+.*$"#,
      with: "",
      options: .regularExpression
    )
    return Set([raw, stripped, withoutFeatures].map(normalized).filter { !$0.isEmpty })
  }

  private static func artistNames(_ raw: String) -> Set<String> {
    let credits = raw.replacingOccurrences(
      of: #"(?i)\s+(?:feat|ft|vs)\.?\s+|\s+with\s+"#, with: ",", options: .regularExpression
    )
    let names = credits.components(separatedBy: CharacterSet(charactersIn: ",，/&;；、+"))
    return Set(names.map(normalized).filter { !$0.isEmpty })
  }
}
