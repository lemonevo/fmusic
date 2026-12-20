import AudioStreaming
import Foundation

enum PlaybackFailure: LocalizedError, Equatable {
  case missing, unsupported, offline, access, interrupted

  static func classify(_ error: Error) -> Self {
    if let failure = error as? Self { return failure }
    if let http = error as? StreamHTTPFailure {
      switch http.status {
      case 401, 403: return .access
      case 404, 410: return .missing
      default: return .interrupted
      }
    }
    if let player = error as? AudioStreaming.AudioPlayerError {
      switch player {
      case .codecError, .streamParseBytesFailure, .dataNotFound, .audioSystemError(.fileStreamError): return .unsupported
      case .networkError(.failure(let cause)): return classify(cause)
      default: return .interrupted
      }
    }
    if let system = error as? AudioSystemError, case .playerStartError = system { return .unsupported }
    if let cocoa = error as? CocoaError {
      if cocoa.code == .fileReadNoSuchFile { return .missing }
      if cocoa.code == .fileReadNoPermission { return .access }
    }
    if let backend = error as? BackendError, case .noCredentials = backend { return .access }
    if let url = error as? URLError {
      switch url.code {
      case .fileDoesNotExist: return .missing
      case .userAuthenticationRequired, .noPermissionsToReadFile: return .access
      default: break
      }
    }
    return .interrupted
  }

  var errorDescription: String? {
    switch self {
    case .missing: return "文件不存在或已移动，请检查音乐来源。"
    case .unsupported: return "音频文件损坏或格式不支持。"
    case .offline: return "离线模式下没有可用的本地副本。"
    case .access: return "无法访问音乐来源，请检查账号或读取权限。"
    case .interrupted: return "播放中断，请检查网络或音频设备后重试。"
    }
  }
}

// Never wrap around to a failed song, even under repeat-all. A manual
// selection or confirmed rendering starts a fresh sequence.
struct PlaybackRecovery<ID: Hashable> {
  private var failed = Set<ID>()

  mutating func shouldAdvance(_ reason: PlaybackFailure, current: ID, next: ID?) -> Bool {
    guard reason == .missing || reason == .unsupported || reason == .offline,
          failed.insert(current).inserted, failed.count < 5,
          let next, !failed.contains(next) else { return false }
    return true
  }
}

extension PlaybackRecovery where ID == String {
  mutating func advance(in queue: PlayQueueHandler, failure: PlaybackFailure,
                        repeatAll: Bool) -> AbstractPlayable? {
    guard let current = queue.currentlyPlaying,
          let index = AudioPlayer.nextIndex(queued: queue.userQueueCount, upcoming: queue.nextQueueCount,
                                            previous: queue.prevQueueCount, repeatAll: repeatAll),
          let next = queue.getPlayable(at: index),
          shouldAdvance(failure, current: current.id, next: next.id) else { return nil }
    return queue.markAndGetPlayableAsPlaying(at: index)
  }
}
