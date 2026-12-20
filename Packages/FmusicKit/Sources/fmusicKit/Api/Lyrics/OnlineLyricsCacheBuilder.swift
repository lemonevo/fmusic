//
//  OnlineLyricsCacheBuilder.swift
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

// MARK: - OnlineLyricsLanguage

enum OnlineLyricsLanguage {
  private static let simplifiedTransform = StringTransform("Traditional-Simplified")

  /// Every Han character the ICU table rewrites. Their presence means the text
  /// needs conversion; the transform alone would also rewrite valid Simplified
  /// words such as 俱乐部 into 具乐部.
  private static let traditionalMarkers: Set<Character> = {
    var markers = Set<Character>()
    for value in 0x3400 ... 0x9FFF {
      guard let scalar = Unicode.Scalar(value) else { continue }
      let text = String(Character(scalar))
      guard let simplified = text.applyingTransform(simplifiedTransform, reverse: false),
            simplified != text
      else { continue }
      markers.insert(Character(scalar))
    }
    // Variants missing from the ICU table, handled as suffix replacements below.
    markers.formUnion("淩祕")
    return markers
  }()

  /// Characters that are valid in Simplified Chinese but mapped differently by
  /// the ICU table (俱→具, 藉→借, 瞭→了).
  private static let protectedCharacters: Set<Character> = ["俱", "藉", "瞭"]

  /// Chinese when the text contains Han characters and no kana or Hangul. A
  /// Chinese song with English words still counts as Chinese.
  static func isChinese(_ text: String) -> Bool {
    var hasHan = false
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x1100 ... 0x11FF, 0x3040 ... 0x30FF,
           0x3130 ... 0x318F, 0x31F0 ... 0x31FF, 0xAC00 ... 0xD7AF:
        return false
      case 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF:
        hasHan = true
      default:
        break
      }
    }
    return hasHan
  }

  static func simplifiedIfChinese(_ text: String) -> String {
    guard isChinese(text), text.contains(where: traditionalMarkers.contains)
    else { return text }

    var converted = ""
    var segment = ""
    for character in text {
      if protectedCharacters.contains(character) {
        converted += segment.applyingTransform(simplifiedTransform, reverse: false)
          ?? segment
        segment = ""
        converted.append(character)
      } else {
        segment.append(character)
      }
    }
    converted += segment.applyingTransform(simplifiedTransform, reverse: false) ?? segment

    return converted
      .replacingOccurrences(of: "瞭解", with: "了解")
      .replacingOccurrences(of: "明瞭", with: "明了")
      .replacingOccurrences(of: "藉口", with: "借口")
      .replacingOccurrences(of: "憑藉", with: "凭借")
      .replacingOccurrences(of: "藉此", with: "借此")
      // Variants the ICU table leaves untouched.
      .replacingOccurrences(of: "淩", with: "凌")
      .replacingOccurrences(of: "祕", with: "秘")
      // 乾 has a gān (乾燥) and a qián (乾隆) reading; the table always maps it to 干.
      .replacingOccurrences(of: "干隆", with: "乾隆")
      .replacingOccurrences(of: "干坤", with: "乾坤")
      // 著 is used for both zhe (走著) and zhù (著名); only restore the zhù words.
      .replacingOccurrences(of: "着名", with: "著名")
      .replacingOccurrences(of: "着作", with: "著作")
      .replacingOccurrences(of: "显着", with: "显著")
      .replacingOccurrences(of: "土着", with: "土著")
      .replacingOccurrences(of: "昭着", with: "昭著")
      .replacingOccurrences(of: "卓着", with: "卓著")
      .replacingOccurrences(of: "着述", with: "著述")
      .replacingOccurrences(of: "着录", with: "著录")
      .replacingOccurrences(of: "编着", with: "编著")
      .replacingOccurrences(of: "论着", with: "论著")
      .replacingOccurrences(of: "原着", with: "原著")
      .replacingOccurrences(of: "名着", with: "名著")
      .replacingOccurrences(of: "巨着", with: "巨著")
      .replacingOccurrences(of: "遗着", with: "遗著")
      .replacingOccurrences(of: "着者", with: "著者")
      .replacingOccurrences(of: "着称", with: "著称")
      .replacingOccurrences(of: "着书", with: "著书")
      .replacingOccurrences(of: "撰着", with: "撰著")
      .replacingOccurrences(of: "专着", with: "专著")
      .replacingOccurrences(of: "合着", with: "合著")
      .replacingOccurrences(of: "译着", with: "译著")
      .replacingOccurrences(of: "着文", with: "著文")
  }
}

// MARK: - OnlineLyricsCacheBuilder

enum OnlineLyricsCacheBuilder {
  static func build(from payload: OnlineLyricsPayload) -> String? {
    let parsed = LyricsTextParser.parse(payload.text)
    guard let lyrics = parsed.getFirstSyncedLyricsOrUnsyncedAsDefault() else { return nil }

    let lines = lyrics.line.filter { line in
      let value = line.value.trimmingCharacters(in: .whitespacesAndNewlines)
      return !value.isEmpty && !LyricsCreditFilter.isCreditLine(value)
    }
    guard lines.count >= 2 else { return nil }

    let isChinese = OnlineLyricsLanguage.isChinese(
      lines.map(\.value).joined(separator: " ")
    )
    let translations = isChinese ? [] : translationMap(from: payload.translation)
    let isWordTimed = payload.isWordTimed || lines.contains { !$0.words.isEmpty }
    var output = [String]()

    if isWordTimed {
      for (index, line) in lines.enumerated() {
        guard let start = line.start, !line.words.isEmpty else { continue }
        let translated = isChinese ? nil : translatedText(
          at: start,
          translations: translations,
          fallback: line.translation
        )
        let words = line.words.map { word in
          // Word tokens carry meaningful spaces in English lines; only strip
          // characters that would break the one-line YRC format.
          let text = word.value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
          let cleaned = isChinese
            ? OnlineLyricsLanguage.simplifiedIfChinese(text)
            : text
          return "(\(word.start),\(word.duration),0)\(cleaned)"
        }.joined()
        let nextStart = lines[(index + 1)...].first { $0.start != nil }?.start
        let wordEnd = line.words.map(\.end).max() ?? start + 1
        let duration = max(wordEnd - start, (nextStart ?? start + 1) - start, 1)
        var row = "[\(start),\(duration)]\(words)"
        if let translated {
          row += "\t" + sanitized(
            translated,
            chinese: OnlineLyricsLanguage.isChinese(translated)
          )
        }
        output.append(row)
      }
    } else {
      if lyrics.offset != 0 {
        output.append("[offset:\(lyrics.offset)]")
      }
      for line in lines {
        let value = sanitized(line.value, chinese: isChinese)
        if let start = line.start {
          let translated = isChinese ? nil : translatedText(
            at: start,
            translations: translations,
            fallback: line.translation
          )
          var row = "[\(timestamp(start))]\(value)"
          if let translated {
            row += "\t" + sanitized(
              translated,
              chinese: OnlineLyricsLanguage.isChinese(translated)
            )
          }
          output.append(row)
        } else {
          var row = value
          if let translation = line.translation, !isChinese {
            row += "\t" + sanitized(
              translation,
              chinese: OnlineLyricsLanguage.isChinese(translation)
            )
          }
          output.append(row)
        }
      }
    }

    guard output.count >= 2 else { return nil }
    return output.joined(separator: "\n")
  }

  private static func translationMap(from text: String?) -> [(start: Int, text: String)] {
    guard let text else { return [] }
    let parsed = LyricsTextParser.parse(text)
    guard let lyrics = parsed.getFirstSyncedLyricsOrUnsyncedAsDefault() else { return [] }
    return lyrics.line.compactMap { line in
      guard let start = line.start else { return nil }
      let value = line.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { return nil }
      return (start, value)
    }.sorted { $0.start < $1.start }
  }

  private static func translatedText(
    at start: Int,
    translations: [(start: Int, text: String)],
    fallback: String?
  )
    -> String? {
    var best: (start: Int, text: String)?
    for item in translations {
      let delta = abs(item.start - start)
      guard delta <= 300 else { continue }
      if best == nil || delta < abs(best!.start - start) {
        best = item
      }
    }
    let value = best?.text ?? fallback
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func sanitized(_ text: String, chinese: Bool) -> String {
    let cleaned = text
      .replacingOccurrences(of: "\t", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return chinese ? OnlineLyricsLanguage.simplifiedIfChinese(cleaned) : cleaned
  }

  private static func timestamp(_ milliseconds: Int) -> String {
    let minutes = milliseconds / 60_000
    let seconds = (milliseconds / 1_000) % 60
    let millis = milliseconds % 1_000
    return String(format: "%02d:%02d.%03d", minutes, seconds, millis)
  }
}
