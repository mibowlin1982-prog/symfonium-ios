import AudioToolbox
import AVFoundation
import MediaPlayer
import os
import UIKit
import XCTest
@testable import AudioEngine
@testable import Core

@MainActor
final class PlaybackAndDSPTests: XCTestCase {
    private func makeTracks(count: Int) -> [Track] {
        let serverID = UUID()
        return (1...count).map { index in
            Track(
                serverID: serverID,
                title: "Track \(index)",
                artistName: "Artist \(index)",
                albumTitle: "Album",
                trackNumber: index,
                duration: 180,
                filePath: "/music/track_\(index).flac"
            )
        }
    }

    // MARK: - PlaybackQueue Tests

    func testQueueRepeatModesOffAllOne() {
        let queue = PlaybackQueue()
        let tracks = makeTracks(count: 3)
        queue.setQueue(tracks, startIndex: 0)

        // Repeat Off
        queue.setRepeatMode(.off)
        XCTAssertEqual(queue.currentTrack?.title, "Track 1")
        XCTAssertEqual(queue.advanceToNext()?.track.title, "Track 2")
        XCTAssertEqual(queue.advanceToNext()?.track.title, "Track 3")
        XCTAssertNil(queue.advanceToNext())

        // Repeat All wraps around
        queue.setRepeatMode(.all)
        XCTAssertEqual(queue.advanceToNext()?.track.title, "Track 1")
        XCTAssertEqual(queue.moveToPrevious()?.track.title, "Track 3")

        // Repeat One repeats current on auto-advance, advances on manual skip
        queue.jump(to: 1)
        queue.setRepeatMode(.one)
        XCTAssertEqual(queue.currentTrack?.title, "Track 2")
        XCTAssertEqual(queue.peekNextItem(forAutoAdvance: true)?.track.title, "Track 2")
        XCTAssertEqual(queue.advanceToNext(forAutoAdvance: true)?.track.title, "Track 2")
        XCTAssertEqual(queue.advanceToNext(forAutoAdvance: false)?.track.title, "Track 3")
    }

    func testQueueShufflePreservesCurrentAndRestoresOrder() {
        let queue = PlaybackQueue()
        let tracks = makeTracks(count: 10)
        queue.setQueue(tracks, startIndex: 3)

        XCTAssertEqual(queue.currentTrack?.title, "Track 4")

        queue.setShuffled(true)
        XCTAssertTrue(queue.isShuffled)
        XCTAssertEqual(queue.currentIndex, 0)
        XCTAssertEqual(queue.currentTrack?.title, "Track 4")
        XCTAssertEqual(queue.count, 10)

        // Unshuffling restores original order and keeps Track 4 as current
        queue.setShuffled(false)
        XCTAssertFalse(queue.isShuffled)
        XCTAssertEqual(queue.currentTrack?.title, "Track 4")
        XCTAssertEqual(queue.currentIndex, 3)
        XCTAssertEqual(queue.items.map(\.track.title), tracks.map(\.title))
    }

    func testQueueDragReorderUpdatesCurrentIndex() {
        let queue = PlaybackQueue()
        let tracks = makeTracks(count: 4)
        queue.setQueue(tracks, startIndex: 1) // Track 2 is current

        // Move Track 4 (index 3) before Track 2 (index 1)
        queue.move(fromOffsets: IndexSet(integer: 3), toOffset: 1)
        XCTAssertEqual(queue.items.map(\.track.title), ["Track 1", "Track 4", "Track 2", "Track 3"])
        XCTAssertEqual(queue.currentIndex, 2)
        XCTAssertEqual(queue.currentTrack?.title, "Track 2")

        // Move current item (Track 2, index 2) to index 0
        queue.move(from: 2, to: 0)
        XCTAssertEqual(queue.items.map(\.track.title), ["Track 2", "Track 1", "Track 4", "Track 3"])
        XCTAssertEqual(queue.currentIndex, 0)
        XCTAssertEqual(queue.currentTrack?.title, "Track 2")
    }

    func testQueuePlayNextInjection() {
        let queue = PlaybackQueue()
        let tracks = makeTracks(count: 3)
        queue.setQueue(tracks, startIndex: 0)

        let injected1 = Track(serverID: tracks[0].serverID, title: "Injected A", artistName: "A", filePath: "/a.flac")
        let injected2 = Track(serverID: tracks[0].serverID, title: "Injected B", artistName: "B", filePath: "/b.flac")

        queue.playNext(injected1)
        XCTAssertEqual(queue.items.map(\.track.title), ["Track 1", "Injected A", "Track 2", "Track 3"])
        XCTAssertTrue(queue.items[1].isUpNextInjected)

        queue.playNext([injected2])
        XCTAssertEqual(queue.items.map(\.track.title), ["Track 1", "Injected B", "Injected A", "Track 2", "Track 3"])
        XCTAssertEqual(queue.currentIndex, 0)
    }

    func testGaplessNextTrackPreselectionAt15Seconds() {
        let queue = PlaybackQueue(gaplessPreselectThreshold: 15.0)
        let tracks = makeTracks(count: 2)
        queue.setQueue(tracks, startIndex: 0)

        // > 15s remaining -> nil
        XCTAssertNil(queue.evaluateGaplessPreselection(elapsed: 160, duration: 180))
        XCTAssertNil(queue.preselectedNextItem)

        // == 15s remaining -> preselects Track 2
        let preselected = queue.evaluateGaplessPreselection(elapsed: 165, duration: 180)
        XCTAssertEqual(preselected?.track.title, "Track 2")
        XCTAssertEqual(queue.preselectedNextItem?.track.title, "Track 2")

        // Scrubbing backward > 15s remaining -> clears preselection
        XCTAssertNil(queue.evaluateGaplessPreselection(elapsed: 100, duration: 180))
        XCTAssertNil(queue.preselectedNextItem)
    }

    // MARK: - ReplayGainProcessor Tests

    func testReplayGainDBToLinearConversion() {
        XCTAssertEqual(ReplayGainProcessor.dbToLinear(0.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(ReplayGainProcessor.dbToLinear(-6.0), 0.501187, accuracy: 0.0001)
        XCTAssertEqual(ReplayGainProcessor.dbToLinear(6.0), 1.995262, accuracy: 0.0001)

        XCTAssertEqual(ReplayGainProcessor.parseGainDB(from: "-6.42 dB") ?? 0, -6.42, accuracy: 0.0001)
        XCTAssertEqual(ReplayGainProcessor.parseGainDB(from: "+2.10 dB") ?? 0, 2.10, accuracy: 0.0001)
        XCTAssertEqual(ReplayGainProcessor.parseGainDB(from: "-3.5") ?? 0, -3.5, accuracy: 0.0001)
    }

    func testReplayGainModeSelectionAndPreamp() {
        let off = ReplayGainProcessor.computeGain(
            trackGainDB: -7.5,
            albumGainDB: -5.0,
            mode: .off
        )
        XCTAssertEqual(off, .unity)

        let trackMode = ReplayGainProcessor.computeGain(
            trackGainDB: -6.0,
            albumGainDB: -3.0,
            mode: .track,
            preampDB: 1.0
        )
        XCTAssertEqual(trackMode.appliedGainDB, -5.0, accuracy: 0.0001)
        XCTAssertEqual(Double(trackMode.linearGain), ReplayGainProcessor.dbToLinear(-5.0), accuracy: 0.0001)
        XCTAssertFalse(trackMode.wasClipLimited)

        let albumMode = ReplayGainProcessor.computeGain(
            trackGainDB: -6.0,
            albumGainDB: -3.0,
            mode: .album,
            preampDB: 0.0
        )
        XCTAssertEqual(albumMode.appliedGainDB, -3.0, accuracy: 0.0001)
    }

    func testReplayGainPeakClippingClamp() {
        // +6 dB (~1.995x) with peak 0.8 -> 1.596 > 1.0, so must clamp to 1.0 / 0.8 = 1.25
        let clamped = ReplayGainProcessor.computeGain(
            trackGainDB: 6.0,
            albumGainDB: nil,
            peakLinear: 0.8,
            mode: .track,
            preventClipping: true,
            ceilingLinear: 1.0
        )
        XCTAssertTrue(clamped.wasClipLimited)
        XCTAssertEqual(Double(clamped.linearGain), 1.25, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(Double(clamped.linearGain) * 0.8, 1.0001)

        // With preventClipping = false, no clamp occurs
        let unclamped = ReplayGainProcessor.computeGain(
            trackGainDB: 6.0,
            albumGainDB: nil,
            peakLinear: 0.8,
            mode: .track,
            preventClipping: false
        )
        XCTAssertFalse(unclamped.wasClipLimited)
        XCTAssertEqual(Double(unclamped.linearGain), ReplayGainProcessor.dbToLinear(6.0), accuracy: 0.0001)
    }

    func testRemoteStreamDecoderFileTypeHints() {
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.flac", audioFormat: "FLAC"),
            kAudioFileFLACType
        )
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.mp3", audioFormat: "MP3"),
            kAudioFileMP3Type
        )
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.m4a", audioFormat: "ALAC"),
            kAudioFileM4AType
        )
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.wav", audioFormat: "WAV"),
            kAudioFileWAVEType
        )
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.aiff", audioFormat: "AIFF"),
            kAudioFileAIFFType
        )
        XCTAssertEqual(
            RemoteStreamTrackDecoder.fileTypeHint(filePath: "/music/a.aac", audioFormat: "AAC"),
            kAudioFileAAC_ADTSType
        )
    }

    func testMediaArtworkRequestHandlerSafeOnBackgroundQueue() async {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        let image = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let artwork = NowPlayingBridge.makeMediaArtwork(for: image)
        let fetched = OSAllocatedUnfairLock(initialState: false)
        let exp = expectation(description: "Background artwork fetch")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = artwork.image(at: CGSize(width: 16, height: 16))
            fetched.withLock { $0 = (result != nil) }
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 5.0)
        XCTAssertTrue(fetched.withLock { $0 })
    }

    func testRemoteReadContextPartialPrefixHitAndSlidingMP3Reads() {
        let totalSize = 300_000
        let fileBytes = Data((0..<totalSize).map { UInt8(($0 &* 17 &+ 3) & 0xFF) })
        let track = Track(
            serverID: UUID(),
            title: "MP3 Context Test",
            artistName: "Artist",
            filePath: "/music/test.mp3",
            fileSize: Int64(totalSize),
            audioFormat: "MP3"
        )
        let dummySource = BufferedRemoteInputSource(track: track, provider: NoopRemoteProvider())
        let context = RemoteReadContext(source: dummySource)

        // Mirror exact diagnostic log layout:
        // segments[1] = [119463 ..< 184999) (65536 bytes from initial MP3 frame probe)
        // recentData  = [117415 ..< 182951) (65536 bytes from ExtAudioFileSeek(0) preroll)
        let segStart = 119_463
        let segLen = 65_536
        fileBytes.subdata(in: segStart..<(segStart + segLen)).withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            context.storeSegment(at: Int64(segStart), bytes: base, count: segLen)
        }
        let recentStart = 117_415
        let recentLen = 65_536
        fileBytes.subdata(in: recentStart..<(recentStart + recentLen)).withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            context.recordRecentRead(at: Int64(recentStart), bytes: base, count: recentLen)
        }
        context.finishHeaderProbe()

        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { out.deallocate() }

        // 1. Read [119463 ..< 184999) stitches recentData + segments[1] for a full 65,536-byte hit.
        let fullHit = context.readCachedPrefix(position: Int64(segStart), maxLength: segLen, into: out)
        XCTAssertEqual(fullHit, segLen)
        XCTAssertEqual(Data(bytes: out, count: fullHit), fileBytes.subdata(in: segStart..<(segStart + segLen)))

        // 2. Sliding read [127823 ..< 193359) returns 57,176 cached prefix bytes instead of missing completely.
        let slidePos1 = 127_823
        let expectedPrefix1 = (segStart + segLen) - slidePos1
        let partialHit1 = context.readCachedPrefix(position: Int64(slidePos1), maxLength: 65_536, into: out)
        XCTAssertEqual(partialHit1, expectedPrefix1)
        XCTAssertEqual(Data(bytes: out, count: partialHit1), fileBytes.subdata(in: slidePos1..<(slidePos1 + expectedPrefix1)))

        // 3. Extend recentData contiguously from recentEnd (182951) to 193359 (simulating sequential tail read).
        let tailStart1 = recentStart + recentLen
        let tailEnd1 = slidePos1 + 65_536
        fileBytes.subdata(in: tailStart1..<tailEnd1).withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            context.recordRecentRead(at: Int64(tailStart1), bytes: base, count: tailEnd1 - tailStart1)
        }
        let slidePos2 = 136_182
        let expectedPrefix2 = tailEnd1 - slidePos2
        let partialHit2 = context.readCachedPrefix(position: Int64(slidePos2), maxLength: 65_536, into: out)
        XCTAssertEqual(partialHit2, expectedPrefix2)
        XCTAssertEqual(Data(bytes: out, count: partialHit2), fileBytes.subdata(in: slidePos2..<tailEnd1))

        // 4. Overlapping backward read ([110000..<120000) overlaps recentOffset=117415) preserves newer tail bytes up to 193359.
        let backStart = 110_000
        let backLen = 10_000
        fileBytes.subdata(in: backStart..<(backStart + backLen)).withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            context.recordRecentRead(at: Int64(backStart), bytes: base, count: backLen)
        }
        let mergedLen = tailEnd1 - backStart
        let mergedOut = UnsafeMutablePointer<UInt8>.allocate(capacity: mergedLen)
        defer { mergedOut.deallocate() }
        let mergedHit = context.readCachedPrefix(position: Int64(backStart), maxLength: mergedLen, into: mergedOut)
        XCTAssertEqual(mergedHit, mergedLen)
        XCTAssertEqual(Data(bytes: mergedOut, count: mergedHit), fileBytes.subdata(in: backStart..<tailEnd1))
    }

    // MARK: - AudioRouteChangePolicy Tests

    func testRouteChangeDisconnectToSpeakerPausesSafely() {
        let speaker = AudioRoutePortDescriptor(uid: "Speaker", portName: "iPhone 揚聲器", isExternal: false)
        let action = AudioRouteChangePolicy.evaluate(
            reason: .oldDeviceUnavailable,
            lastExternalUID: "bt-airpods-uid",
            currentOutputs: [speaker]
        )
        XCTAssertEqual(action, .pauseForDisconnect)
    }

    func testRouteChangeAtomicBluetoothSwitchResumesOnNewDevice() {
        let sony = AudioRoutePortDescriptor(uid: "bt-sony-uid", portName: "Sony WH-1000XM5", isExternal: true)
        let action = AudioRouteChangePolicy.evaluate(
            reason: .oldDeviceUnavailable,
            lastExternalUID: "bt-airpods-uid",
            currentOutputs: [sony]
        )
        XCTAssertEqual(action, .externalRouteSwitched(portName: "Sony WH-1000XM5", uid: "bt-sony-uid"))
    }

    func testRouteChangeNewBluetoothDeviceAndAutoResumeWindow() {
        let carBT = AudioRoutePortDescriptor(uid: "bt-car-uid", portName: "Car Audio", isExternal: true)
        let switchAction = AudioRouteChangePolicy.evaluate(
            reason: .newDeviceAvailable,
            lastExternalUID: nil,
            currentOutputs: [carBT]
        )
        XCTAssertEqual(switchAction, .externalRouteSwitched(portName: "Car Audio", uid: "bt-car-uid"))

        // Same device firing another event should be ignored.
        let sameDeviceAction = AudioRouteChangePolicy.evaluate(
            reason: .categoryChange,
            lastExternalUID: "bt-car-uid",
            currentOutputs: [carBT]
        )
        XCTAssertEqual(sameDeviceAction, .ignore)

        // Auto-resume window: 5s after disconnect with external output -> resume; 60s -> stay paused; manual pause (nil) -> stay paused.
        let now = Date()
        XCTAssertTrue(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: now.addingTimeInterval(-5), hasExternalOutput: true, now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: now.addingTimeInterval(-60), hasExternalOutput: true, now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: nil, hasExternalOutput: true, now: now))
    }

    func testDisconnectToBuiltInSpeakerConfigChangeDoesNotAutoResume() {
        let now = Date()
        let pausedAt = now.addingTimeInterval(-0.9) // Mirrors build 61 log: 16:51:49.701 -> 16:51:50.607
        let speaker = AudioRoutePortDescriptor(uid: "Speaker", portName: "擴音", isExternal: false)
        let receiver = AudioRoutePortDescriptor(uid: "Receiver", portName: "聽筒", isExternal: false)

        // Built-in speaker output after disconnect must pause safely.
        let disconnectAction = AudioRouteChangePolicy.evaluate(
            reason: .oldDeviceUnavailable,
            lastExternalUID: "beoplay-h9i-uid",
            currentOutputs: [speaker]
        )
        XCTAssertEqual(disconnectAction, .pauseForDisconnect)

        // Subsequent AVAudioEngineConfigurationChange while routed to built-in speaker/receiver/empty MUST NOT auto-resume.
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, hasExternalOutput: false, now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [speaker], now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [receiver], now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [], now: now))
        XCTAssertFalse(AudioRouteChangePolicy.hasExternalOutput(in: [speaker, receiver]))
    }

    func testDisconnectToExternalDeviceConfigChangeAutoResumes() {
        let now = Date()
        let pausedAt = now.addingTimeInterval(-0.9)
        let btDevice = AudioRoutePortDescriptor(
            uid: "bt-sony-uid",
            portName: "Sony WH-1000XM5",
            isExternal: AudioRouteChangePolicy.isExternalAudioOutput(.bluetoothA2DP)
        )
        let carPlayDevice = AudioRoutePortDescriptor(
            uid: "carplay-uid",
            portName: "CarPlay",
            isExternal: AudioRouteChangePolicy.isExternalAudioOutput(.carAudio)
        )
        let airPlayDevice = AudioRoutePortDescriptor(
            uid: "airplay-uid",
            portName: "Living Room",
            isExternal: AudioRouteChangePolicy.isExternalAudioOutput(.airPlay)
        )

        XCTAssertTrue(AudioRouteChangePolicy.hasExternalOutput(in: [btDevice]))
        XCTAssertTrue(AudioRouteChangePolicy.hasExternalOutput(in: [carPlayDevice]))
        XCTAssertTrue(AudioRouteChangePolicy.hasExternalOutput(in: [airPlayDevice]))

        // Within the 20s disconnect window on an external output -> auto-resume is allowed.
        XCTAssertTrue(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [btDevice], now: now))
        XCTAssertTrue(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [carPlayDevice], now: now))
        XCTAssertTrue(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: pausedAt, currentOutputs: [airPlayDevice], now: now))

        // Outside the 20s window or manual pause (nil) -> stays paused even on external output.
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: now.addingTimeInterval(-25), currentOutputs: [btDevice], now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: now.addingTimeInterval(5), currentOutputs: [btDevice], now: now))
        XCTAssertFalse(AudioRouteChangePolicy.shouldAutoResume(pausedByDisconnectAt: nil, currentOutputs: [btDevice], now: now))
        XCTAssertTrue(AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: pausedAt, now: now))
        XCTAssertFalse(AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: now.addingTimeInterval(-25), now: now))
        XCTAssertFalse(AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: nil, now: now))
    }

    func testRouteChangeToBuiltInSpeakerNeverAutoResumes() {
        let speaker = AudioRoutePortDescriptor(uid: "Speaker", portName: "iPhone 揚聲器", isExternal: false)
        let action = AudioRouteChangePolicy.evaluate(
            reason: .newDeviceAvailable,
            lastExternalUID: "bt-airpods-uid",
            currentOutputs: [speaker]
        )
        XCTAssertEqual(action, .ignore)
    }

    func testExternalAudioOutputClassification() {
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.bluetoothA2DP))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.bluetoothLE))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.bluetoothHFP))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.headphones))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.carAudio))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.airPlay))
        XCTAssertTrue(AudioRouteChangePolicy.isExternalAudioOutput(.HDMI))
        XCTAssertFalse(AudioRouteChangePolicy.isExternalAudioOutput(.builtInSpeaker))
        XCTAssertFalse(AudioRouteChangePolicy.isExternalAudioOutput(.builtInReceiver))
    }

    // MARK: - NowPlayingBridge Tests

    func testNowPlayingResolvedPlaybackState() {
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: false, playbackRate: 0.0), .stopped)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: false, playbackRate: 1.0), .stopped)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: true, playbackRate: 0.0), .paused)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: true, playbackRate: -0.5), .paused)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: true, playbackRate: .nan), .paused)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: true, playbackRate: 1.0), .playing)
        XCTAssertEqual(NowPlayingBridge.resolvedPlaybackState(hasTrack: true, playbackRate: 1.5), .playing)
    }

    func testPlaybackQueueModeChangedCallback() {
        let queue = PlaybackQueue()
        let track1 = Track(serverID: UUID(), title: "T1", artistName: "A1", filePath: "/1.m4a", fileSize: 100, audioFormat: "AAC")
        let track2 = Track(serverID: UUID(), title: "T2", artistName: "A1", filePath: "/2.m4a", fileSize: 100, audioFormat: "AAC")
        queue.setQueue([track1, track2], startIndex: 0)

        var events: [(RepeatMode, Bool)] = []
        queue.onPlaybackModeChanged = { repeatMode, isShuffled in
            events.append((repeatMode, isShuffled))
        }

        // Redundant no-op does not emit.
        queue.setRepeatMode(.off)
        XCTAssertTrue(events.isEmpty)

        XCTAssertEqual(queue.cycleRepeatMode(), .all)
        XCTAssertEqual(queue.cycleRepeatMode(), .one)
        XCTAssertTrue(queue.toggleShuffle())
        XCTAssertEqual(queue.cycleRepeatMode(), .off)

        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].0, .all)
        XCTAssertEqual(events[0].1, false)
        XCTAssertEqual(events[1].0, .one)
        XCTAssertEqual(events[1].1, false)
        XCTAssertEqual(events[2].0, .one)
        XCTAssertEqual(events[2].1, true)
        XCTAssertEqual(events[3].0, .off)
        XCTAssertEqual(events[3].1, true)
    }

    func testShouldResumeAfterInterruptionRequiresPriorPlayback() {
        XCTAssertFalse(
            AudioRouteChangePolicy.shouldResumeAfterInterruption(
                wasPlayingBeforeInterruption: false,
                systemShouldResume: true
            )
        )
        XCTAssertFalse(
            AudioRouteChangePolicy.shouldResumeAfterInterruption(
                wasPlayingBeforeInterruption: false,
                systemShouldResume: false
            )
        )
        XCTAssertFalse(
            AudioRouteChangePolicy.shouldResumeAfterInterruption(
                wasPlayingBeforeInterruption: true,
                systemShouldResume: false
            )
        )
        XCTAssertTrue(
            AudioRouteChangePolicy.shouldResumeAfterInterruption(
                wasPlayingBeforeInterruption: true,
                systemShouldResume: true
            )
        )
    }

    func testSetQueueResetsShuffleAndRepeatModesAndNotifies() {
        let queue = PlaybackQueue()
        let firstAlbum = makeTracks(count: 3)
        queue.setQueue(firstAlbum, startIndex: 0)
        queue.setRepeatMode(.one)
        queue.setShuffleMode(.smart)

        var events: [(RepeatMode, Bool)] = []
        queue.onPlaybackModeChanged = { repeatMode, isShuffled in
            events.append((repeatMode, isShuffled))
        }

        let secondAlbum = [
            Track(serverID: firstAlbum[0].serverID, title: "New 1", artistName: "Artist B", filePath: "/new1.flac"),
            Track(serverID: firstAlbum[0].serverID, title: "New 2", artistName: "Artist B", filePath: "/new2.flac")
        ]
        queue.setQueue(secondAlbum, startIndex: 0)

        XCTAssertEqual(queue.repeatMode, .off)
        XCTAssertEqual(queue.shuffleMode, .off)
        XCTAssertFalse(queue.isShuffled)
        XCTAssertEqual(queue.items.map(\.track.title), ["New 1", "New 2"])
        XCTAssertEqual(queue.currentIndex, 0)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].0, .off)
        XCTAssertEqual(events[0].1, false)
    }

    func testCycleShuffleModeAndSmartShufflePreservesOriginalOrder() {
        let queue = PlaybackQueue()
        let album = makeTracks(count: 4)
        queue.setQueue(album, startIndex: 1) // Track 2
        let serverID = album[0].serverID

        // 1st tap: .off -> .queue
        XCTAssertEqual(queue.cycleShuffleMode(), .queue)
        XCTAssertEqual(queue.shuffleMode, .queue)
        XCTAssertTrue(queue.isShuffled)
        XCTAssertEqual(queue.currentTrack?.title, "Track 2")
        XCTAssertEqual(queue.count, 4)

        // 2nd tap: .queue -> .smart
        XCTAssertEqual(queue.cycleShuffleMode(), .smart)
        XCTAssertEqual(queue.shuffleMode, .smart)
        let smartTracks = [
            Track(serverID: serverID, title: "Smart 1", artistName: "Similar A", genre: "Pop", filePath: "/s1.flac"),
            album[1], // duplicate of current track should be skipped
            Track(serverID: serverID, title: "Smart 2", artistName: "Similar B", genre: "Pop", filePath: "/s2.flac"),
            Track(serverID: serverID, title: "Smart 3", artistName: "Artist 2", genre: "Pop", filePath: "/s3.flac")
        ]
        queue.applySmartShuffleTracks(smartTracks)
        XCTAssertEqual(queue.items.map(\.track.title), ["Track 2", "Smart 1", "Smart 2", "Smart 3"])
        XCTAssertEqual(queue.currentIndex, 0)

        // 3rd tap: .smart -> .off restores original album order and current index
        XCTAssertEqual(queue.cycleShuffleMode(), .off)
        XCTAssertEqual(queue.shuffleMode, .off)
        XCTAssertFalse(queue.isShuffled)
        XCTAssertEqual(queue.items.map(\.track.title), album.map(\.title))
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertEqual(queue.currentTrack?.title, "Track 2")
    }

    func testSmartShuffleOffAfterAutoAdvanceKeepsCurrentTrack() {
        let queue = PlaybackQueue()
        let album = makeTracks(count: 3)
        queue.setQueue(album, startIndex: 0)
        let smart = Track(serverID: album[0].serverID, title: "Smart Only", artistName: "Sim", filePath: "/sim.flac")

        _ = queue.cycleShuffleMode() // .queue
        _ = queue.cycleShuffleMode() // .smart
        queue.applySmartShuffleTracks([smart])

        // Advance into the smart-recommended track
        XCTAssertEqual(queue.advanceToNext()?.track.title, "Smart Only")

        // Turning shuffle off keeps Smart Only playing at index 0 followed by restored original album
        XCTAssertEqual(queue.cycleShuffleMode(), .off)
        XCTAssertEqual(queue.currentTrack?.title, "Smart Only")
        XCTAssertEqual(queue.currentIndex, 0)
        XCTAssertEqual(queue.items.map(\.track.title), ["Smart Only", "Track 1", "Track 2", "Track 3"])
    }

    func testSmartShuffleEmptyRecommendationsKeepsQueue() {
        let queue = PlaybackQueue()
        let album = makeTracks(count: 3)
        queue.setQueue(album, startIndex: 0)

        queue.applySmartShuffleTracks([])
        XCTAssertEqual(queue.shuffleMode, .smart)
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.currentTrack?.title, "Track 1")
    }

    func testCueRangeTrackDecoderSlicesAndSeeksRelatively() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 1000, channels: 1)!
        let fake = FakeLinearPCMDecoder(format: format, totalFrames: 20_000) // 20s total at 1000 Hz
        let cue = try CueRangeTrackDecoder(underlying: fake, startSeconds: 5.0, endSeconds: 8.5)

        XCTAssertEqual(cue.durationSeconds, 3.5, accuracy: 0.001)
        XCTAssertEqual(fake.positionFrame, 5000)

        var totalDecoded = 0
        while true {
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            try cue.decode(into: buf)
            if buf.frameLength == 0 { break }
            totalDecoded += Int(buf.frameLength)
        }
        XCTAssertEqual(totalDecoded, 3500)

        // Seeking relative 1.2s jumps underlying decoder to 6.2s and yields 2.3s remaining.
        try cue.seek(toSeconds: 1.2)
        XCTAssertEqual(fake.positionFrame, 6200)
        var remainingDecoded = 0
        while true {
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            try cue.decode(into: buf)
            if buf.frameLength == 0 { break }
            remainingDecoded += Int(buf.frameLength)
        }
        XCTAssertEqual(remainingDecoded, 2300)
    }
}

private final class FakeLinearPCMDecoder: PCMTrackDecoder, @unchecked Sendable {
    let outputFormat: AVAudioFormat
    let sourceSampleRate: Double
    let durationSeconds: TimeInterval
    let supportsSeeking = true
    let totalFrames: AVAudioFramePosition
    var positionFrame: AVAudioFramePosition = 0

    init(format: AVAudioFormat, totalFrames: AVAudioFramePosition) {
        self.outputFormat = format
        self.sourceSampleRate = format.sampleRate
        self.totalFrames = totalFrames
        self.durationSeconds = Double(totalFrames) / format.sampleRate
    }

    func seek(toSeconds seconds: TimeInterval) throws {
        positionFrame = max(0, min(totalFrames, AVAudioFramePosition(seconds * sourceSampleRate)))
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        let remaining = max(0, totalFrames - positionFrame)
        let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), remaining))
        buffer.frameLength = count
        positionFrame += AVAudioFramePosition(count)
    }
}

private final class NoopRemoteProvider: RemoteMediaProvider, @unchecked Sendable {
    let profile = ServerProfile(name: "Noop", protocolType: .webdav, primaryHost: "127.0.0.1")
    func testConnection() async throws -> ServerCapabilities { ServerCapabilities(supportsRangeRequests: true) }
    func listDirectory(path: String) async throws -> [RemoteFileEntry] { [] }
    func stat(path: String) async throws -> RemoteFileEntry {
        RemoteFileEntry(name: path, path: path, isDirectory: false, size: 0)
    }
    func readRange(path: String, offset: Int64, length: Int) async throws -> Data { Data() }
    func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
