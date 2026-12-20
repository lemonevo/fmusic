# Local patches to AudioStreaming

Source: https://github.com/dimitris-c/AudioStreaming, tag `1.4.4`
(revision `a729ee28fece29d80a749419d96df0693200f124`), MIT.

Only `AudioCodecs/` and `AudioStreaming/` are vendored; the sample app and tests are not.
`Package.swift` is trimmed to the two library targets.

## FLAC seek position (`AudioFileStreamProcessor.swift`)

The upstream seek converts the requested time to a byte offset with the file's average
bitrate (`AudioFileStreamSeek` flags the offset as estimated for VBR streams) and then
reports the requested time as the playback position (`AudioEntry.progress` returns
`seekRequest.time` while the seek is pending). For VBR FLAC the byte estimate can be
several seconds off: on a 23 MB test file a seek to 193.8 s started decoding at 186.6 s
while the clock said 193.8 s, so lyrics scrolled ~7 s ahead of the audio.

The patch parses the first FLAC frame header that arrives after a seek (RFC 9639 §9.1,
CRC-8 validated) and:

1. sets `seekTime` to the frame's real sample position, so the reported time matches the
   audio that is actually decoded;
2. if the landing is more than 0.25 s away from the request, re-requests data at a
   corrected byte offset (local bytes/second from two frames, global average as fallback)
   up to two times. The test file converges to <0.1 s.

Ogg Vorbis and the other decoders are untouched. `closeFileStreamIfNeeded()` clears the
pending correction.

### Frame-aligned restart (`AudioFileStreamProcessor.swift`, `RemoteAudioSource.swift`)

`AudioFileStreamParseBytes` does not reliably resync when the first bytes after a seek start
inside an FLAC frame. With small network chunks (slow WebDAV, small TCP reads) the parser
returns `memFullErr` (-108) on some data, which the app shows as “Couldn't parse the bytes
from the stream. Status: An unknown error occurred” because -108 is not one of the
AudioFileStream error codes. Reproduced offline: feeding 512 byte / 1 KB chunks from a
mid-frame offset fails at a fixed position; feeding the same chunks from the next frame sync
never fails.

The correction now drops chunks until a complete, CRC-validated frame header is found and
then parses only from that header onward (previously the leading fragment was passed to the
parser). After 512 KB without a plausible frame the ±30 s plausibility window is widened so
a wildly off bitrate estimate still converges. `RemoteAudioSource` also stamps each stream
request with a generation and ignores chunks that arrive after `close()`, so late data from
a replaced seek request cannot reach the parser.

## Seek requested while paused (`AudioPlayer.swift`)

`seek(to:)` only records `seekRequest`, and `processSource()` returns immediately while
the player is `.paused`, so a seek made during a pause is never applied.
`resume()` used to restart the engine and the source without looking at the request:
the position stayed at `seekRequest.time` forever, or the already read-ahead entry ran
out and the app replayed the track from the start.

`resume()` now checks `audioPlayingEntry.seekRequest.requested`. When a seek is pending
it does not start the player hardware directly, but runs `processSource()` on the source
queue after the engine/source are resumed: with `readingEntry === playingEntry` this
applies the seek in place, otherwise `processSource` rebuilds the reading entry and the
seek is applied when the first packets of the new stream arrive. Playback starts
afterwards, guarded by the new `isPlayerHardwareRunning` flag (set in `startPlayer`,
cleared in `pauseEngine`/`stopEngine`) so the paths that already started the player are
not started twice.

## Symlinked local files (`FileAudioSource.swift`, `AudioEntry.swift`)

Local folders and files opened from Finder are exposed to the player as symlinks in the app
container. `FileManager.attributesOfItem` reports the link itself (the target path string,
e.g. 37 bytes), while `InputStream` reads the target file. A resume seek then computed
`UInt(source.length) - UInt(dataOffset)`, where `dataOffset` is the FLAC metadata offset, and
trapped on arithmetic underflow (`SIGTRAP` in `AudioEntry.audioDataLengthBytes()`).

`FileAudioSource` now reads the file size from `url.resolvingSymlinksInPath()`, and
`audioDataLengthBytes()` returns 0 instead of underflowing when `dataOffset >= length`.
This also fixes resume playback for the regular local-folder library.

## When updating the vendored copy

Re-apply these patches and bump the revision above. Keep the dependency pointing at
`Vendor/AudioStreaming` (`XCLocalSwiftPackageReference` in `fmusic.xcodeproj`).

## Catalyst test-build compatibility (`AudioPlayerRenderProcessor.swift`)

`AUAudioUnitBusArray.isEmpty` is not available when the package is compiled for the test
target with the current Catalyst SDK. `count > 0` is equivalent and keeps `build-for-testing`
working.

## Remote playback and queued tracks

RemoteAudioSource owns retries for transient failures during the initial range probe
and playback. It waits 1, 2 and 4 seconds, invalidates callbacks on close or seek,
and checks the HTTP range before passing resumed data to the decoder. A failed
preload with no queued PCM is removed separately from the playing entry. Keep
the AudioPlayerDelegate callback in sync with BackendAudioPlayer when upgrading.
The URLProtocol fixtures are in Packages/FmusicKit/Tests/FmusicKitTests/RemotePlaybackTests.swift.

## Stream lifetime

NetworkDataStream unregisters from NetworkingClient on cancellation or completion.
RemoteMp4Restructure shares the source generation lock and cancels both header and
tail requests when the source closes. The previous standalone Retrier is unused
after the bounded retry change and has been removed.
