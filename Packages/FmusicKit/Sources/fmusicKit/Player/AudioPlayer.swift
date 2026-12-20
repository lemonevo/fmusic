//
//  AudioPlayer.swift
//  fmusicKit
//
//  Created by Maximilian Bauer on 09.03.19.
//  Copyright (c) 2019 Maximilian Bauer. All rights reserved.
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

import AVFoundation
import Foundation
import MediaPlayer
import os.log

// MARK: - WeakMusicPlayable

final class WeakMusicPlayable {
  weak var value: MusicPlayable?
  init(_ value: MusicPlayable) {
    self.value = value
  }
}

// MARK: - AudioPlayer

@MainActor
public class AudioPlayer: NSObject, BackendAudioPlayerNotifiable {
  public static let replayInsteadPlayPreviousTimeInSec = 5.0
  nonisolated static let progressTimeStartThreshold: Double = 15.0
  nonisolated static let progressTimeEndThreshold: Double = 15.0

  var currentlyPlaying: AbstractPlayable? {
    queueHandler.currentlyPlaying
  }

  var currentMusicItem: AbstractPlayable? {
    queueHandler.currentMusicItem
  }

  var currentPodcastItem: AbstractPlayable? {
    queueHandler.currentPodcastItem
  }

  var isShouldPauseAfterFinishedPlaying = false {
    didSet { backendAudioPlayer.refreshPreload() }
  }
  private var autoplayTask: Task<Void, Never>?

  private func cancelAutoplay() {
    autoplayTask?.cancel()
    autoplayTask = nil
  }

  var autoplayCB: (@MainActor (Song) async throws -> [Song])?

  private var playerStatus: PlayerStatusPersistent
  private var queueHandler: PlayQueueHandler
  private let backendAudioPlayer: BackendAudioPlayer
  private var settings: fmusicSettings
  private let userStatistics: UserStatistics
  private var notifierList: [WeakMusicPlayable] = []
  public private(set) var currentRadioNowPlaying: RadioNowPlayingInfo?
  private var lastRadioStreamTitle: String?
  private var recovery = PlaybackRecovery<String>()
  private var pendingPlay: AbstractPlayable?
  private var lastSavedProgress: Double = -.infinity

  init(
    coreData: PlayerStatusPersistent,
    queueHandler: PlayQueueHandler,
    backendAudioPlayer: BackendAudioPlayer,
    settings: fmusicSettings,
    userStatistics: UserStatistics
  ) {
    self.playerStatus = coreData
    self.queueHandler = queueHandler
    self.backendAudioPlayer = backendAudioPlayer
    self.backendAudioPlayer.isAutoCachePlayedItems = coreData.isAutoCachePlayedItems
    self.settings = settings
    self.userStatistics = userStatistics
    super.init()
    self.backendAudioPlayer.responder = self
    self.backendAudioPlayer.nextPlayablePreloadCB = { [weak self] in
      guard let self else { return nil }
      guard !self.isShouldPauseAfterFinishedPlaying else { return nil }
      guard self.playerStatus.repeatMode != .single else { return nil }
      guard let nextPlayerIndex = self.nextPlayerIndex else { return nil }
      return self.queueHandler.getPlayable(at: nextPlayerIndex)
    }
  }

  func persistVolume(_ value: Float) {
    var user = settings.user
    guard user.playerVolume != value else { return }
    user.playerVolume = value
    settings.user = user
  }

  private func shouldCurrentItemReplayedInsteadOfPrevious() -> Bool {
    if let currentlyPlaying = currentlyPlaying,
       currentlyPlaying.isRadio {
      return false
    }
    if !backendAudioPlayer.canBeContinued {
      return false
    }
    return backendAudioPlayer.elapsedTime >= Self.replayInsteadPlayPreviousTimeInSec
  }

  private func replayCurrentItem() {
    os_log(.debug, "Replay")
    if let currentPlayable = currentlyPlaying {
      currentPlayable.playProgress = 0
      insertIntoPlayer(playable: currentPlayable)
    }
  }

  private func insertIntoPlayer(playable: AbstractPlayable, recovering: Bool = false) {
    if !recovering { recovery = PlaybackRecovery() }
    cancelAutoplay()
    lastSavedProgress = -.infinity
    userStatistics.playedItem(
      repeatMode: playerStatus.repeatMode,
      isShuffle: playerStatus.isShuffle
    )
    pendingPlay = playable.isSong ? playable : nil
    if !playable.isSong { playable.countPlayed() }
    backendAudioPlayer.crossfadeDuration = Double(settings.user.crossfadeSeconds)
    backendAudioPlayer.requestToPlay(
      playable: playable,
      playbackRate: playerStatus.playbackRate,
      autoStartPlayback: !settings.user.isPlaybackStartOnlyOnPlay
    )
  }

  // BackendAudioPlayerNotifiable
  func notifyItemPreparationFinished() {
    handleRadioStartIfNeeded()
    notifyItemStartedPlayingFromBeginning()
    notifyItemStartedPlaying()
  }

  // BackendAudioPlayerNotifiable
  func didItemFinishedPlaying() {
    currentlyPlaying?.playProgress = 0
    if isShouldPauseAfterFinishedPlaying {
      isShouldPauseAfterFinishedPlaying = false
      pause()
    } else if playerStatus
      .repeatMode == .single ||
      (
        // repeat mode all and only one song is in player -> repeat
        playerStatus.repeatMode == .all && queueHandler.prevQueueCount == 0 && queueHandler
          .userQueueCount == 0 && queueHandler
          .nextQueueCount == 0
      ) {
      replayCurrentItem()
    } else if !settings.user.isPlaybackStartOnlyOnPlay {
      playNext()
    }
  }

  func play() {
    cancelAutoplay()
    if !backendAudioPlayer.canBeContinued {
      if let currentPlayable = currentlyPlaying {
        insertIntoPlayer(playable: currentPlayable)
      }
    } else {
      backendAudioPlayer.continuePlay()
      notifyItemStartedPlaying()
    }
  }

  public func play(context: PlayContext) {
    guard let activePlayable = context.getActivePlayable() else { return }
    let topUserQueueItem = queueHandler.getUserQueueItem(at: 0)
    let wasUserQueuePlaying = queueHandler.isUserQueuePlaying
    queueHandler.clearActiveQueue()
    queueHandler.appendActiveQueue(playables: context.playables)
    if context.type == .music {
      queueHandler.setContextName(context.name)
    }

    if queueHandler.isUserQueuePlaying {
      play(playerIndex: PlayerIndex(queueType: .next, index: context.index))
      if !wasUserQueuePlaying, let topUserQueueItem = topUserQueueItem {
        queueHandler.insertUserQueue(playables: [topUserQueueItem])
      }
    } else if context.index == 0 {
      insertIntoPlayer(playable: activePlayable)
    } else {
      play(playerIndex: PlayerIndex(queueType: .next, index: context.index - 1))
    }
  }

  func play(playerIndex: PlayerIndex) {
    guard queueHandler.getPlayable(at: playerIndex) != nil else { return }
    saveCurrentProgress()
    guard let playable = queueHandler.markAndGetPlayableAsPlaying(at: playerIndex) else { return }
    insertIntoPlayer(playable: playable)
  }

  func playPreviousOrReplay() {
    if shouldCurrentItemReplayedInsteadOfPrevious() {
      replayCurrentItem()
    } else {
      playPrevious()
    }
  }

  // BackendAudioPlayerNotifiable
  func playPrevious() {
    if queueHandler.prevQueueCount > 0 {
      play(playerIndex: PlayerIndex(queueType: .prev, index: queueHandler.prevQueueCount - 1))
    } else if playerStatus.repeatMode == .all, queueHandler.nextQueueCount > 0 {
      play(playerIndex: PlayerIndex(queueType: .next, index: queueHandler.nextQueueCount - 1))
    } else {
      replayCurrentItem()
    }
  }

  // BackendAudioPlayerNotifiable
  func playNext() {
    if let nextPlayerIndex = nextPlayerIndex {
      play(playerIndex: nextPlayerIndex)
    } else if settings.user.isAutoplayEnabled,
              let song = currentlyPlaying?.asSong,
              let cb = autoplayCB,
              !backendAudioPlayer.isOfflineMode {
      guard autoplayTask == nil else { return }
      autoplayTask = Task { @MainActor [weak self] in
        guard let self, !Task.isCancelled else { return }
        defer { if !Task.isCancelled { autoplayTask = nil } }
        do {
          let similarSongs = try await cb(song)
          guard !Task.isCancelled, currentlyPlaying == song,
                settings.user.isAutoplayEnabled, !backendAudioPlayer.isOfflineMode else { return }
          if let nextPlayerIndex {
            play(playerIndex: nextPlayerIndex)
            return
          }
          guard !similarSongs.isEmpty else { stop(); return }
          queueHandler.appendContextQueue(playables: similarSongs)
          play(playerIndex: PlayerIndex(queueType: .next, index: 0))
        } catch {
          guard !Task.isCancelled, currentlyPlaying == song else { return }
          if let nextPlayerIndex { play(playerIndex: nextPlayerIndex) } else { stop() }
        }
      }
    } else {
      stop()
    }
  }

  private var nextPlayerIndex: PlayerIndex? {
    Self.nextIndex(
      queued: queueHandler.userQueueCount, upcoming: queueHandler.nextQueueCount,
      previous: queueHandler.prevQueueCount, repeatAll: playerStatus.repeatMode == .all
    )
  }

  nonisolated static func nextIndex(
    queued: Int, upcoming: Int, previous: Int, repeatAll: Bool
  ) -> PlayerIndex? {
    if queued > 0 { return PlayerIndex(queueType: .user, index: 0) }
    if upcoming > 0 { return PlayerIndex(queueType: .next, index: 0) }
    if repeatAll && previous > 0 { return PlayerIndex(queueType: .prev, index: 0) }
    return nil
  }

  func pause() {
    cancelAutoplay()
    saveCurrentProgress()
    if let currentlyPlaying = currentlyPlaying,
       currentlyPlaying.isRadio {
      stopButRemainIndex()
    } else {
      backendAudioPlayer.pause()
      notifyItemPaused()
    }
  }

  // BackendAudioPlayerNotifiable
  func stop() {
    cancelAutoplay()
    pendingPlay = nil
    saveCurrentProgress()
    backendAudioPlayer.stop()
    playerStatus.stop()
    notifyPlayerStopped()
  }

  func stopButRemainIndex() {
    cancelAutoplay()
    pendingPlay = nil
    saveCurrentProgress()
    backendAudioPlayer.stop()
    notifyPlayerStopped()
  }

  func togglePlayPause() {
    if backendAudioPlayer.isPlaying {
      pause()
    } else {
      play()
    }
  }

  private func seekToLastStoppedPlayTime() {
    if let playable = currentlyPlaying,
       playable.playProgress > 0,
       playable
       .isPodcastEpisode ||
       (
         (playable.isSong || backendAudioPlayer.isErrorOccurred) && settings.user
           .isPlayerSongPlaybackResumeEnabled
       ) {
      let saved = Double(playable.playProgress)
      if playable.isSong && !backendAudioPlayer.isErrorOccurred,
         !Self.canRestore(saved, duration: Double(playable.duration)) {
        playable.playProgress = 0
        return
      }
      backendAudioPlayer.restorePositionIfNeeded(saved)
    }
  }

  // BackendAudioPlayerNotifiable
  func didElapsedTimeChange() {
    notifyElapsedTimeChanged()
    // The tick runs at 5 Hz; refreshing the resume position on every tick is not needed for
    // the whole-second UI. Update it every 5 s of playback instead.
    let elapsed = backendAudioPlayer.elapsedTime
    if let pendingPlay, elapsed.isFinite, elapsed > 0,
       !pendingPlay.playableManagedObject.isDeleted, currentlyPlaying == pendingPlay,
       backendAudioPlayer.isRendering(pendingPlay) {
      recovery = PlaybackRecovery()
      self.pendingPlay = nil
      pendingPlay.countPlayed()
      if let context = pendingPlay.playableManagedObject.managedObjectContext {
        do {
          try context.save()
          NotificationCenter.default.post(name: ListeningList.changed, object: nil)
        } catch {
          NSLog("Unable to persist playback history: %@", error.localizedDescription)
        }
      }
    }
    guard abs(elapsed - lastSavedProgress) >= 5 else { return }
    lastSavedProgress = elapsed
    if let currentItem = currentlyPlaying {
      savePlayInformation(of: currentItem)
    }
  }

  // BackendAudioPlayerNotifiable
  func didLyricsTimeChange(time: CMTime) {
    notifyLyricsTimeChanged(time: time)
  }

  // BackendAudioPlayerNotifiable
  func didReadStreamMetadata(_ metadata: [String: String]) {
    guard let radio = currentlyPlaying?.asRadio else { return }
    updateRadioNowPlaying(from: metadata, radio: radio)
  }

  private func saveCurrentProgress() {
    if let playable = currentlyPlaying { savePlayInformation(of: playable) }
  }

  nonisolated static func canRestore(_ saved: Double, duration: Double) -> Bool {
    saved.isFinite && saved > 0 && (duration <= 0 || saved < duration - progressTimeEndThreshold)
  }

  nonisolated static func resumePosition(elapsed: Double, duration: Double) -> Int? {
    guard duration.isFinite, duration > 0, duration < Double(Int.max),
          elapsed.isFinite, elapsed > 0, elapsed <= duration else { return nil }
    guard elapsed > progressTimeStartThreshold, elapsed < duration - progressTimeEndThreshold
    else { return 0 }
    return Int(elapsed)
  }

  private func savePlayInformation(of playable: AbstractPlayable) {
    guard backendAudioPlayer.hasActiveClock(for: playable) else { return }
    let duration = backendAudioPlayer.duration
    guard let position = Self.resumePosition(elapsed: backendAudioPlayer.elapsedTime, duration: duration)
    else { return }
    if playable.playDuration != Int(duration) { playable.playDuration = Int(duration) }
    if playable.playProgress != position { playable.playProgress = position }
  }

  var audioAnalyzer: AudioAnalyzer { backendAudioPlayer.audioAnalyzer }

  func addNotifier(notifier: MusicPlayable) {
    notifierList.append(WeakMusicPlayable(notifier))
  }

  private func compactNotifiers() {
    // Notifications fire at the 60 Hz lyrics rate; avoid rebuilding the array
    // unless a weak target actually disappeared.
    guard notifierList.contains(where: { $0.value == nil }) else { return }
    notifierList.removeAll { $0.value == nil }
  }

  func notifyItemStartedPlayingFromBeginning() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didStartPlayingFromBeginning()
    }
    seekToLastStoppedPlayTime()
  }

  func notifyItemStartedPlaying() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didStartPlaying()
    }
  }

  // BackendAudioPlayerNotifiable
  func playbackFailed(_ reason: PlaybackFailure, for item: AbstractPlayable, advance: Bool) {
    guard currentlyPlaying == item else { return }
    pendingPlay = nil
    guard advance, !isShouldPauseAfterFinishedPlaying, item.isSong,
          let selected = recovery.advance(in: queueHandler, failure: reason,
                                          repeatAll: playerStatus.repeatMode == .all) else {
      isShouldPauseAfterFinishedPlaying = false
      stopButRemainIndex()
      return
    }
    insertIntoPlayer(playable: selected, recovering: true)
  }

  func notifyErrorOccurred(error: Error) {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.errorOccurred(error: error)
    }
  }

  func notifyItemPaused() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didPause()
    }
  }

  func notifyPlayerStopped() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didStopPlaying()
    }
  }

  func notifyElapsedTimeChanged() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didElapsedTimeChange()
    }
  }

  func notifyLyricsTimeChanged(time: CMTime) {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didLyricsTimeChange(time: time)
    }
  }

  func notifyPlaylistUpdated() {
    backendAudioPlayer.refreshPreload()
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didPlaylistChange()
    }
  }

  func notifyNowPlayingInfoChanged() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didNowPlayingInfoChange()
    }
  }

  func notifyShuffleUpdated() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didShuffleChange()
    }
  }

  func notifyRepeatUpdated() {
    backendAudioPlayer.refreshPreload()
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didRepeatChange()
    }
  }

  func notifyPlaybackRateUpdated() {
    compactNotifiers()
    for notifier in notifierList {
      notifier.value?.didPlaybackRateChange()
    }
  }

  private func handleRadioStartIfNeeded() {
    guard (currentlyPlaying?.asRadio) != nil else {
      if currentRadioNowPlaying != nil {
        currentRadioNowPlaying = nil
        lastRadioStreamTitle = nil
        notifyNowPlayingInfoChanged()
      }
      return
    }

    currentRadioNowPlaying = nil
    lastRadioStreamTitle = nil
    notifyNowPlayingInfoChanged()
  }

  private func updateRadioNowPlaying(from metadata: [String: String], radio: Radio) {
    guard let currentRadio = currentlyPlaying?.asRadio,
          currentRadio.managedObject == radio.managedObject else { return }
    let streamTitleKey = metadata.keys.first { $0.lowercased() == "streamtitle" }
    guard let streamTitleKey,
          let rawStreamTitle = metadata[streamTitleKey]
    else { return }
    let streamTitle = rawStreamTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !streamTitle.isEmpty else { return }
    guard streamTitle != lastRadioStreamTitle else { return }

    let parsedInfo = parseStreamTitle(streamTitle)
    guard let parsedInfo, !parsedInfo.isEmpty else { return }

    lastRadioStreamTitle = streamTitle
    currentRadioNowPlaying = parsedInfo
    notifyNowPlayingInfoChanged()
  }

  private func parseStreamTitle(_ streamTitle: String) -> RadioNowPlayingInfo? {
    let cleaned = streamTitle.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    let parts = cleaned.components(separatedBy: " - ")
    if parts.count >= 2 {
      let artist = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let title = parts.dropFirst().joined(separator: " - ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return RadioNowPlayingInfo(title: title, artist: artist)
    }
    return RadioNowPlayingInfo(title: cleaned, artist: "")
  }
}
