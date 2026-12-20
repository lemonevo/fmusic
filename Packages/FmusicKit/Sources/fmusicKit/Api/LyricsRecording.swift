import Foundation

/// Compare recording labels before title normalization removes parentheses.
public enum LyricsRecording {
  private static let markers: [NSRegularExpression] = [
    #"\blive\b|现场|現場|演唱会|演唱會|ライブ"#,
    #"\b(?:instrumental|karaoke|off[ -]?vocal|backing track)\b|伴奏|纯音乐|純音樂"#,
    #"\bcover\b|翻唱"#,
    #"\b(?:remix|dj|club mix)\b|混音"#,
    #"\b(?:acoustic|unplugged)\b|不插电|不插電"#,
    #"\bremaster(?:ed)?\b|重制|重製"#,
    #"\b(?:radio edit|short ver(?:sion)?)\b|剪辑版|剪輯版"#,
    #"\bsped[ -]?up\b|加速版"#,
    #"\bslowed\b|降速版|慢速版"#,
    #"粤语|粵語|广东话|廣東話|\bcantonese\b"#,
    #"国语|國語|普通话|普通話|\bmandarin\b"#,
    #"英文版|英语版|英語版|\benglish\b"#,
    #"韩文版|韩语版|韓語版|韓文版|\bkorean\b"#,
    #"清唱|\ba[ -]?cap+pella\b"#,
    #"钢琴版|鋼琴版|\bpiano (?:ver|version)\b"#,
    #"日文版|日语版|日語版|\bjapanese\b"#,
  ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

  private static let label = try! NSRegularExpression(
    pattern: #"[\(（\[【]([^\)）\]】]+)[\)）\]】]|(?:\s+[-–—~～〜]\s+)(.+)$|\s+((?:live|remix|instrumental|acoustic|remastered|cover)(?: version)?)$|((?:现场|現場|翻唱|伴奏|混音|粤语|粵語|国语|國語|英文|日文|韩文|韓文|清唱|钢琴|鋼琴|加速|慢速)版)$"#,
    options: [.caseInsensitive]
  )

  static func versions(_ title: String) -> Set<Int> {
    var result = Set<Int>()
    let range = NSRange(title.startIndex..., in: title)
    for match in label.matches(in: title, range: range) {
      for (index, expression) in markers.enumerated()
        where expression.firstMatch(in: title, range: match.range) != nil {
        result.insert(index)
      }
    }
    return result
  }

  /// Keep subtitles and movement numbers that distinguish works with a common prefix.
  static func removingVersionLabels(_ title: String) -> String {
    var result = title as NSString
    for match in label.matches(in: title, range: NSRange(title.startIndex..., in: title)).reversed() {
      guard markers.contains(where: { $0.firstMatch(in: title, range: match.range) != nil })
      else { continue }
      result = result.replacingCharacters(in: match.range, with: " ") as NSString
    }
    return result as String
  }

  public static func versionsMatch(_ first: String, _ second: String) -> Bool {
    guard versions(first) == versions(second) else { return false }
    // Dates, venues and remix credits distinguish recordings even within one category.
    return qualifiers(first) == qualifiers(second)
  }

  static func qualifiers(_ title: String) -> Set<String> {
    var values = Set<String>()
    for match in label.matches(in: title, range: NSRange(title.startIndex..., in: title)) {
      let raw = (title as NSString).substring(with: match.range)
      var text = raw
      for marker in markers {
        text = marker.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
      }
      guard text != raw else { continue }
      text = text.replacingOccurrences(of: #"(?i)\b(?:ver|version)\b|版本|版"#, with: "", options: .regularExpression)
      let key = (text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text)
        .lowercased().filter { $0.isLetter || $0.isNumber }
      if !key.isEmpty { values.insert(key) }
    }
    return values
  }

  static func durationTolerance(_ milliseconds: Int) -> Int {
    min(8_000, max(3_000, milliseconds / 50))
  }
}

/// A failed provider should not suppress automatic matching for the rest of the session.
struct LyricsRetryPolicy {
  private var deadlines = [String: Date]()

  mutating func record(_ key: String, transient: Bool, now: Date = Date()) {
    deadlines[key] = now.addingTimeInterval(transient ? 90 : 86_400)
  }

  mutating func allows(_ key: String, now: Date = Date()) -> Bool {
    if let deadline = deadlines[key], deadline > now { return false }
    deadlines[key] = nil
    return true
  }

  mutating func clear(_ key: String) { deadlines[key] = nil }
}
