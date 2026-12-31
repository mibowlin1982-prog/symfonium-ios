import AudioToolbox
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
}
