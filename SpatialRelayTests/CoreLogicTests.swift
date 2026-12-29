import CoreAudio
import CoreMedia
import XCTest
@testable import SpatialRelay

final class CoreLogicTests: XCTestCase {
    func testSourceProcessMatcherAcceptsMainAppAndHelpers() {
        XCTAssertTrue(
            SourceProcessMatcher.matches(
                bundleIdentifier: "com.soda.music",
                applicationName: "汽水音乐"
            )
        )
        XCTAssertTrue(
            SourceProcessMatcher.matches(
                bundleIdentifier: "com.soda.music.helper",
                applicationName: "汽水音乐 Helper (Renderer)"
            )
        )
    }

    func testSourceProcessMatcherRejectsUnrelatedAudioApps() {
        XCTAssertFalse(
            SourceProcessMatcher.matches(
                bundleIdentifier: "com.apple.Safari",
                applicationName: "Safari"
            )
        )
        XCTAssertFalse(
            SourceProcessMatcher.matches(
                bundleIdentifier: "com.example.notsource",
                applicationName: "Not 汽水音乐"
            )
        )
        XCTAssertFalse(
            SourceProcessMatcher.matches(
                bundleIdentifier: "com.example.audio",
                applicationName: "汽水音乐"
            )
        )
    }

    func testSourceProcessMatcherUsesNameOnlyWhenBundleIdentifierIsUnavailable() {
        XCTAssertTrue(
            SourceProcessMatcher.matches(
                bundleIdentifier: "",
                applicationName: "汽水音乐 Helper (Renderer)"
            )
        )
    }

    private let player = AudioProcessInfo(
        id: 101,
        pid: 201,
        bundleIdentifier: "com.soda.music",
        applicationName: "汽水音乐",
        isRunningOutput: true
    )
    private let helper = AudioProcessInfo(
        id: 102,
        pid: 202,
        bundleIdentifier: "com.soda.music.helper",
        applicationName: "汽水音乐 Helper (Renderer)",
        isRunningOutput: false
    )

    func testSourceTapUsesSelectedDeviceStreamWithoutMixdown() {
        let processes = [player, helper]
        let output = OutputDeviceInfo(
            id: 301,
            uid: "selected-airpods-output",
            name: "AirPods Max",
            sampleRate: 48_000
        )

        // Inspect the description without creating a HAL tap or starting capture.
        let description = AudioHardwareClient.sourceTapDescription(
            processes: processes,
            outputDevice: output
        )

        XCTAssertEqual(description.deviceUID, output.uid)
        XCTAssertEqual(description.stream, 0)
        XCTAssertFalse(
            description.isMixdown,
            "Mixdown selects a different capture path that can glitch on Bluetooth output"
        )
        XCTAssertFalse(description.isMono)
        XCTAssertEqual(description.processes, processes.map(\.id))
        XCTAssertFalse(description.isExclusive, "Only the supplied 汽水音乐 processes should be tapped")
        XCTAssertTrue(description.isPrivate)
        XCTAssertEqual(description.muteBehavior, .mutedWhenTapped)
    }

    func testAirPodsMaxUSBTapKeepsSpatialPlaybackOnDefaultOutput() {
        let usbUID = "AppleUSBAudioEngine:Apple Inc.:AirPods Max USB Audio:TEST:4"
        let output = OutputDeviceInfo(
            id: 301,
            uid: "headphones:output",
            name: "My headphones",
            sampleRate: 48_000,
            airPodsMaxUSBUID: usbUID
        )

        let tap = AudioHardwareClient.sourceTapDescription(processes: [player], outputDevice: output)

        XCTAssertEqual(tap.deviceUID, usbUID)
        XCTAssertEqual(output.uid, "headphones:output")
        XCTAssertTrue(output.isLikelySpatialAudioHeadphones)
        XCTAssertEqual(tap.stream, 0)
        XCTAssertFalse(tap.isMixdown)
        XCTAssertEqual(tap.processes, [player.id])
        XCTAssertEqual(tap.muteBehavior, .mutedWhenTapped)
    }

    func testSourceOutputSelectionIgnoresIdleHelpersAndRejectsAmbiguousDevices() {
        let selected = AudioHardwareClient.sourceOutputDeviceID(processes: [helper, player]) { id in
            id == player.id ? [302] : [301]
        }
        XCTAssertEqual(selected, 302)
        XCTAssertNil(AudioHardwareClient.sourceOutputDeviceID(processes: [player]) { _ in [301, 302] })
        XCTAssertNil(AudioHardwareClient.sourceOutputDeviceID(processes: [player]) { _ in [] })
        XCTAssertEqual(AudioHardwareClient.sourceOutputDeviceID(processes: [helper]) { _ in [302] }, 302)
    }

    func testAirPodsOutputDetectionIsCaseInsensitive() {
        let airPods = OutputDeviceInfo(
            id: 1,
            uid: "airpods",
            name: "TEST AIRPODS PRO",
            sampleRate: 48_000
        )
        let speakers = OutputDeviceInfo(
            id: 2,
            uid: "speakers",
            name: "MacBook Pro Speakers",
            sampleRate: 48_000
        )

        XCTAssertTrue(airPods.isLikelySpatialAudioHeadphones)
        XCTAssertFalse(speakers.isLikelySpatialAudioHeadphones)
    }

    func testOSStatusDescriptionShowsFourCharacterCode() {
        let status = OSStatus(bitPattern: 0x666D743F) // 'fmt?'
        XCTAssertEqual(CoreAudioFailure.describe(status), "'fmt?' / 1718449215")
        XCTAssertEqual(CoreAudioFailure.describe(-50), "-50")
    }

    func testRendererRecoveryRebasesAtLatestValidOutputTime() {
        let timescale: CMTimeScale = 48_000
        let currentTime = CMTime(value: 96_000, timescale: timescale)

        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: currentTime,
                suggestedFlushTime: CMTime(value: 72_000, timescale: timescale),
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            96_000,
            "Flushed renderer timestamps must not force the live timeline backwards"
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: currentTime,
                suggestedFlushTime: CMTime(value: 120_000, timescale: timescale),
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            120_000,
            "A later automatic-flush timestamp must remain eligible as the restart anchor"
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: .invalid,
                suggestedFlushTime: nil,
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            150_000
        )
    }

    func testRendererRecoveryRoundsUpToTheNextAudioFrame() {
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: CMTime(value: 1, timescale: 1_000),
                suggestedFlushTime: nil,
                timescale: 44_100,
                fallbackFrame: 0
            ),
            45
        )
    }

    func testPlaybackBuffersFortyMillisecondsAndBoundsRecoveryBacklog() {
        XCTAssertEqual(PlaybackBufferingPolicy.prebufferFrameCount(sampleRate: 48_000), 1_920)
        XCTAssertEqual(PlaybackBufferingPolicy.prebufferFrameCount(sampleRate: 44_100), 1_764)
        XCTAssertEqual(
            PlaybackBufferingPolicy.recoveryDiscardFrameCount(availableFrames: 10_000, sampleRate: 48_000),
            8_080
        )
        XCTAssertEqual(
            PlaybackBufferingPolicy.recoveryDiscardFrameCount(availableFrames: 1_000, sampleRate: 48_000),
            0
        )
    }

    func testShortAudioBurstStartsAtBoundedWaitWithoutStartingEmptyPlayback() {
        XCTAssertFalse(
            PlaybackBufferingPolicy.shouldStartPlayback(
                enqueuedFrames: 0, targetFrames: 1_920, elapsedMilliseconds: 80
            )
        )
        XCTAssertFalse(
            PlaybackBufferingPolicy.shouldStartPlayback(
                enqueuedFrames: 512, targetFrames: 1_920, elapsedMilliseconds: 79
            )
        )
        XCTAssertTrue(
            PlaybackBufferingPolicy.shouldStartPlayback(
                enqueuedFrames: 512, targetFrames: 1_920, elapsedMilliseconds: 80
            )
        )
        XCTAssertTrue(
            PlaybackBufferingPolicy.shouldStartPlayback(
                enqueuedFrames: 1_920, targetFrames: 1_920, elapsedMilliseconds: 0
            )
        )
    }

    func testRecoveryRecognizesPlaybackWithTwoHundredMillisecondsStillQueued() {
        let playhead = CMTime(value: 1_001, timescale: 48_000)
        XCTAssertEqual(
            RendererRecoveryTimeline.bufferedFrameCount(
                currentTime: playhead,
                segmentStartFrame: 1_000,
                nextFrame: 10_601,
                timescale: 48_000
            ),
            9_600,
            "Renderer queue lead must not be confused with a stopped output clock"
        )
        XCTAssertTrue(
            RendererRecoveryTimeline.hasPlaybackProgress(
                currentTime: playhead,
                rate: 1,
                segmentStartFrame: 1_000,
                timescale: 48_000
            )
        )
    }

    func testRecoveryRecognizesShortBurstBeforeFortyMillisecondsHavePlayed() {
        for playedFrames: Int64 in [1, 128, 512, 1_919] {
            XCTAssertTrue(
                RendererRecoveryTimeline.hasPlaybackProgress(
                    currentTime: CMTime(value: 1_000 + playedFrames, timescale: 48_000),
                    rate: 1,
                    segmentStartFrame: 1_000,
                    timescale: 48_000
                ),
                "Even a short rendered burst confirms that the output has resumed"
            )
        }
    }

    func testRecoveryRequiresAdvancingValidTimeAndRunningClock() {
        func hasProgress(at time: CMTime, rate: Double = 1, timescale: CMTimeScale = 48_000) -> Bool {
            RendererRecoveryTimeline.hasPlaybackProgress(
                currentTime: time,
                rate: rate,
                segmentStartFrame: 1_000,
                timescale: timescale
            )
        }

        XCTAssertFalse(hasProgress(at: CMTime(value: 1_000, timescale: 48_000)))
        XCTAssertFalse(hasProgress(at: CMTime(value: 999, timescale: 48_000)))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), rate: 0))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), rate: .nan))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), timescale: 0))
        for time in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            XCTAssertFalse(hasProgress(at: time))
        }
    }

    func testPauseConfirmationRequiresBothStoppedRateAndRequestedTime() {
        XCTAssertTrue(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 100, timescale: 48_000),
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 99, timescale: 48_000),
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 100, timescale: 48_000),
                rate: 1,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: .invalid,
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
    }

    func testPlaybackBufferIncludesPendingRendererFramesAndClampsPlayhead() {
        func buffered(at time: CMTime) -> Int64 {
            RendererRecoveryTimeline.bufferedFrameCount(
                currentTime: time,
                segmentStartFrame: 1_000,
                nextFrame: 3_000,
                timescale: 48_000
            )
        }

        XCTAssertEqual(buffered(at: CMTime(value: 1_500, timescale: 48_000)), 1_500)
        XCTAssertEqual(buffered(at: CMTime(value: 4_000, timescale: 48_000)), 0)
        XCTAssertEqual(buffered(at: CMTime(value: 500, timescale: 48_000)), 2_000)
        XCTAssertEqual(buffered(at: .invalid), 2_000)
    }

    func testRendererRecoveryRejectsNonNumericAndNegativeAnchors() {
        for currentTime in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            XCTAssertEqual(
                RendererRecoveryTimeline.restartFrame(
                    currentTime: currentTime,
                    suggestedFlushTime: .indefinite,
                    timescale: 48_000,
                    fallbackFrame: 123
                ),
                123
            )
        }
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: CMTime(value: -100, timescale: 48_000),
                suggestedFlushTime: nil,
                timescale: 48_000,
                fallbackFrame: 123
            ),
            0
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: .zero,
                suggestedFlushTime: nil,
                timescale: 0,
                fallbackFrame: -100
            ),
            0
        )
    }

    func testOutputReconfigurationGraceIncludesFiveSecondBoundary() {
        let start: UInt64 = 10_000
        XCTAssertTrue(
            OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: start,
                nowUptimeNanoseconds: start + OutputReconfigurationGrace.durationNanoseconds
            )
        )
        XCTAssertFalse(
            OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: start,
                nowUptimeNanoseconds: start + OutputReconfigurationGrace.durationNanoseconds + 1
            )
        )
    }

    func testCaptureRingPreservesStereoFramesAndConsumesPeak() throws {
        let bridge = SRAudioCaptureBridge()
        let input: [Float] = [0.25, -0.5, 0.75, -0.125, -0.2, 0.4]
        let data = input.withUnsafeBytes { Data($0) }

        bridge.debugEnqueueInterleavedFloat(data)

        XCTAssertEqual(bridge.availableFrameCount, 3)
        XCTAssertEqual(bridge.capturedFrameCount, 3)
        XCTAssertEqual(bridge.peakLevel, 0.75, accuracy: 0.0001)
        XCTAssertEqual(bridge.peakLevel, 0, accuracy: 0.0001)

        let firstChunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 2))
        XCTAssertEqual(firstChunk.frameCount, 2)
        XCTAssertEqual(floatArray(from: firstChunk.data), Array(input.prefix(4)))

        let secondChunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 8))
        XCTAssertEqual(secondChunk.frameCount, 1)
        XCTAssertEqual(floatArray(from: secondChunk.data), Array(input.suffix(2)))
        XCTAssertEqual(bridge.availableFrameCount, 0)
    }

    func testCaptureRingIgnoresPartialStereoFramesAndZeroLengthReads() throws {
        let bridge = SRAudioCaptureBridge()
        bridge.debugEnqueueInterleavedFloat(Data())
        bridge.debugEnqueueInterleavedFloat([Float(0.8)].withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 0)
        XCTAssertNil(bridge.dequeueChunk(withMaximumFrameCount: 1))

        let input: [Float] = [0.25, -0.5, 0.75]
        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 0)
        bridge.debugEnqueueInterleavedFloat(Array(input.prefix(2)).withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 1)
        XCTAssertNil(bridge.dequeueChunk(withMaximumFrameCount: 0))
        XCTAssertEqual(bridge.availableFrameCount, 1)
        let chunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 1))
        XCTAssertEqual(floatArray(from: chunk.data), [0.25, -0.5])
    }

    func testCapturePeakRetainsLoudestCallbackUntilRead() {
        let bridge = SRAudioCaptureBridge()
        bridge.debugEnqueueInterleavedFloat([Float(0.9), -0.7].withUnsafeBytes { Data($0) })
        bridge.debugEnqueueInterleavedFloat([Float(0.1), -0.05].withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.peakLevel, 0.9, accuracy: 0.0001)
        XCTAssertEqual(bridge.peakLevel, 0, accuracy: 0.0001)
    }

    func testCaptureDiscardKeepsNewestFramesWithoutReportingOverflow() throws {
        let bridge = SRAudioCaptureBridge()
        let input: [Float] = [1, -1, 2, -2, 3, -3, 4, -4]
        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: 0), 0)
        XCTAssertEqual(bridge.availableFrameCount, 4)
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: 2), 2)
        XCTAssertEqual(bridge.availableFrameCount, 2)
        let tail = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 1))
        XCTAssertEqual(floatArray(from: tail.data), [3, -3])
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: UInt32.max), 1)
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: UInt32.max), 0)
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 4)
        XCTAssertEqual(bridge.droppedFrameCount, 0)
    }

    func testCaptureRingBoundsOverflowAndReportsDroppedFrames() {
        let bridge = SRAudioCaptureBridge()
        let capacity = 524_288
        let extraFrames = 17
        let input = [Float](repeating: 0.1, count: (capacity + extraFrames) * 2)

        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.availableFrameCount, UInt32(capacity))
        XCTAssertEqual(bridge.capturedFrameCount, UInt64(capacity))
        XCTAssertEqual(bridge.droppedFrameCount, UInt64(extraFrames))

        bridge.reset()
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 0)
        XCTAssertEqual(bridge.droppedFrameCount, 0)
    }

    func testCaptureRingPreservesOrderAcrossStorageWrap() throws {
        let bridge = SRAudioCaptureBridge()
        let capacity = 524_288
        let initialFrameCount = capacity - 2
        var initial = [Float]()
        initial.reserveCapacity(initialFrameCount * 2)
        for frame in 0..<initialFrameCount {
            initial.append(Float(frame))
            initial.append(-Float(frame))
        }
        bridge.debugEnqueueInterleavedFloat(initial.withUnsafeBytes { Data($0) })

        _ = try XCTUnwrap(
            bridge.dequeueChunk(withMaximumFrameCount: UInt32(initialFrameCount - 2))
        )

        let wrapped: [Float] = [
            1_000_001, -1_000_001,
            1_000_002, -1_000_002,
            1_000_003, -1_000_003,
            1_000_004, -1_000_004,
            1_000_005, -1_000_005,
            1_000_006, -1_000_006
        ]
        bridge.debugEnqueueInterleavedFloat(wrapped.withUnsafeBytes { Data($0) })

        let output = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 8))
        let expected = Array(initial.suffix(4)) + wrapped
        XCTAssertEqual(output.frameCount, 8)
        XCTAssertEqual(floatArray(from: output.data), expected)
    }

    func testApplicationBundleContainsStablePrivacyIdentity() throws {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "local.universal.SpatialRelay")
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription"))
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundlePackageType") as? String, "APPL")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String, "AppIcon")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSUIElement") as? Bool, true)
        XCTAssertNotNil(Bundle.main.url(forResource: "container-migration", withExtension: "plist"))
        XCTAssertEqual(Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String, "Huan")
        for name in ["MenuBarOn", "MenuBarOff"] {
            let image = try XCTUnwrap(NSImage(named: name))
            XCTAssertTrue(image.isTemplate, "Follows the light or dark menu bar")
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        }
        for (language, name) in ["zh-Hans": "Huan", "en": "Huan"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: language))
            let strings = try XCTUnwrap(NSDictionary(contentsOf: url))
            XCTAssertEqual(strings["CFBundleDisplayName"] as? String, name)
        }
    }

    private func floatArray(from data: Data) -> [Float] {
        data.withUnsafeBytes { bytes in
            Array(bytes.bindMemory(to: Float.self))
        }
    }
}

final class RelayViewModelTests: XCTestCase {
    @MainActor
    func testDiscoveryKeepsMainActorResponsiveAndCoalescesRefreshes() async throws {
        let controller = FakeRelayController()
        let gate = RelayOperationGate()
        controller.discoveryGate = gate
        defer { gate.release() }
        let viewModel = RelayViewModel(coordinator: controller)

        let refreshStart = DispatchTime.now().uptimeNanoseconds
        viewModel.refresh()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - refreshStart, 250_000_000)
        try await waitUntil { controller.discoveryCount == 1 }
        viewModel.refresh()
        XCTAssertEqual(controller.discoveryCount, 1)
        XCTAssertFalse(viewModel.canToggleRelay)

        gate.release()
        try await waitUntil { viewModel.canToggleRelay }
        XCTAssertEqual(viewModel.sourceState, .ready)
    }

    @MainActor
    func testRepeatedTogglesDoNotDuplicateBlockedStartOrStop() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }

        let startGate = RelayOperationGate()
        controller.startGate = startGate
        defer { startGate.release() }
        let startTime = DispatchTime.now().uptimeNanoseconds
        viewModel.toggleRelay()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - startTime, 250_000_000)
        try await waitUntil { controller.startCount == 1 }
        viewModel.toggleRelay()
        XCTAssertTrue(viewModel.isBusy)
        XCTAssertFalse(viewModel.isRelaying)

        startGate.release()
        try await waitUntil { viewModel.isRelaying && !viewModel.isBusy }
        XCTAssertEqual(controller.startCount, 1)

        let stopGate = RelayOperationGate()
        controller.stopGate = stopGate
        defer { stopGate.release() }
        let stopTime = DispatchTime.now().uptimeNanoseconds
        viewModel.toggleRelay()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - stopTime, 250_000_000)
        try await waitUntil { controller.stopCount == 1 }
        viewModel.toggleRelay()
        XCTAssertTrue(viewModel.isBusy)

        stopGate.release()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy }
        XCTAssertEqual(controller.stopCount, 1)
    }

    @MainActor
    func testFailureFromStoppedSessionCannotStopRestartedRelay() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }
        let firstFailure = try XCTUnwrap(controller.failureHandler(at: 0))

        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying && controller.startCount == 2 }

        firstFailure(FakeRelayFailure.pipeline)
        // Let the callback's main-actor task run before inspecting the new session.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(viewModel.isRelaying)
        XCTAssertNotEqual(viewModel.message?.kind, .error)

        let currentFailure = try XCTUnwrap(controller.failureHandler(at: 1))
        currentFailure(FakeRelayFailure.pipeline)
        try await waitUntil { !viewModel.isRelaying && viewModel.message?.kind == .error }
        try await waitUntil { !viewModel.isRefreshing }
        let failureMessage = viewModel.message
        viewModel.refresh(preservingError: true)
        try await waitUntil { !viewModel.isRefreshing }
        XCTAssertEqual(viewModel.message, failureMessage)
        viewModel.refresh()
        try await waitUntil { !viewModel.isRefreshing }
        #if arch(arm64)
        XCTAssertNil(viewModel.message)
        #else
        XCTAssertEqual(
            viewModel.message,
            RelayViewModel.Message(kind: .error, text: RelayError.unsupportedMac.localizedDescription),
            "Refreshing clears the pipeline error but preserves the Intel compatibility warning"
        )
        #endif
    }

    @MainActor
    func testTerminationDuringStartupWaitsForCleanupAndIgnoresLateStart() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }

        let gate = RelayOperationGate()
        controller.startGate = gate
        defer { gate.release() }
        viewModel.toggleRelay()
        try await waitUntil { controller.startCount == 1 }
        var completions = 0
        viewModel.prepareForTermination { completions += 1 }
        viewModel.prepareForTermination { completions += 1 }
        XCTAssertFalse(viewModel.isReadyToTerminate)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(controller.stopCount, 0)

        gate.release()
        try await waitUntil { completions == 2 }
        XCTAssertTrue(viewModel.isReadyToTerminate)
        XCTAssertFalse(viewModel.isRelaying)
        XCTAssertFalse(viewModel.isBusy)
        XCTAssertEqual(controller.stopCount, 1)
        XCTAssertEqual(controller.events, ["start", "started", "stop"])
    }

    @MainActor
    func testSilenceShowsStandbyWithoutStoppingRelay() async throws {
        let controller = FakeRelayController()
        controller.setPeak(0.3)
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.idleDelay = 0.4
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying && viewModel.meters.level > 0 }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(viewModel.isIdle, "Audible playback is not standby")

        controller.setPeak(0)
        try await waitUntil { viewModel.isIdle }
        XCTAssertTrue(viewModel.isRelaying)
        XCTAssertEqual(controller.stopCount, 0)

        controller.setPeak(0.01)
        try await waitUntil { !viewModel.isIdle }
        XCTAssertEqual(controller.startCount, 1, "Resuming must reuse the open channel")
        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy }
    }

    @MainActor
    func testSwitchingSourceWhileRelayingReconnects() async throws {
        let prefs = AppPreferences.store
        prefs.removeObject(forKey: "sourceModeV2")
        defer { prefs.removeObject(forKey: "sourceModeV2") }
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }
        let other = try XCTUnwrap(viewModel.sources.keys.first { $0 != viewModel.selectedID })

        viewModel.selectSource(viewModel.selectedID)
        XCTAssertFalse(viewModel.isBusy, "Choosing the current source does nothing")
        viewModel.selectSource(other)
        try await waitUntil { controller.startCount == 2 && viewModel.isRelaying && !viewModel.isBusy }
        XCTAssertEqual(viewModel.selectedID, other)
        XCTAssertEqual(controller.events, ["start", "started", "stop", "start", "started"])

        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy && !viewModel.isRefreshing }
        XCTAssertEqual(controller.startCount, 2, "A normal stop must not restart")
    }

    @MainActor
    func testPermissionHintOnlyAppearsBeforeFirstSignal() async throws {
        let prefs = AppPreferences.store
        prefs.removeObject(forKey: "heardSignalBuild")
        defer { prefs.removeObject(forKey: "heardSignalBuild") }
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.idleDelay = 0.2
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.suggestsPermission }

        controller.setPeak(0.3)
        try await waitUntil { !viewModel.isIdle && viewModel.meters.level > 0 }
        controller.setPeak(0)
        try await waitUntil { viewModel.isIdle }
        XCTAssertFalse(viewModel.suggestsPermission)
        XCTAssertTrue(RelayViewModel(coordinator: FakeRelayController()).hasHeardSignal, "Remembered across launches")
        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy }
    }

    @MainActor
    func testSourceListOnlyShowsPlayersAudibleAppsAndSelection() {
        let apps = [("com.typora", "Typora"), ("com.google.Chrome", "Google Chrome"), ("com.soda.music", "汽水音乐")]
        let audible: Set = ["com.google.Chrome.helper", "com.soda.music.helper"]
        let players: Set = [SourceProcessMatcher.automatic, "com.soda.music", "com.spotify.client"]

        let auto = RelayViewModel.sourceList(apps: apps, audible: audible, selected: SourceProcessMatcher.automatic)
        XCTAssertEqual(Set(auto.keys), players.union(["com.google.Chrome"]))
        XCTAssertEqual(auto["com.google.Chrome"], "Google Chrome")

        let silent = RelayViewModel.sourceList(apps: apps, audible: [], selected: "com.typora")
        XCTAssertEqual(Set(silent.keys), players.union(["com.typora"]), "The current choice stays visible")
    }

    @MainActor
    func testErrorsShowShortTextAndKeepTechnicalDetailSeparate() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }
        try XCTUnwrap(controller.failureHandler(at: 0))(RelayError.captureFailed("callback stopped"))
        try await waitUntil { !viewModel.isRelaying && !viewModel.isRefreshing }
        XCTAssertEqual(viewModel.message?.text, "音频接收中断")
        XCTAssertEqual(viewModel.errorDetail, "callback stopped")

        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }
        XCTAssertNil(viewModel.errorDetail, "A successful start clears the old error")
        try XCTUnwrap(controller.failureHandler(at: 1))(RelayError.sourceReplaced("new process"))
        try await waitUntil { !viewModel.isRelaying && !viewModel.isRefreshing }
        #if arch(arm64)
        XCTAssertNil(viewModel.message, "Automatic mode reattaches silently")
        #else
        XCTAssertEqual(viewModel.message?.text, RelayError.unsupportedMac.localizedDescription)
        #endif
    }

    func testLevelSmootherMovesGraduallyAndSettles() {
        let smoother = LevelSmoother()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var previous = smoother.step(to: 1, at: now)
        for _ in 0..<60 {
            now += 1.0 / 60
            let next = smoother.step(to: 1, at: now)
            XCTAssertGreaterThanOrEqual(next, previous)
            XCTAssertLessThan(next - previous, 0.3, "No single-frame jump")
            previous = next
        }
        XCTAssertEqual(previous, 1, accuracy: 0.01)
        for _ in 0..<90 { now += 1.0 / 60; previous = smoother.step(to: 0, at: now) }
        XCTAssertEqual(previous, 0, accuracy: 0.01)
    }

    func testAppleHeadphonesAreRecognisedByModelNotName() {
        func recognised(_ model: String, _ name: String = "我的耳机") -> Bool {
            OutputDeviceInfo(id: 1, uid: "x", name: name, sampleRate: 48_000, modelUID: model).isLikelySpatialAudioHeadphones
        }
        for model in ["201b 4c", "2014 4C", "2024 4c", "202f 4c"] { XCTAssertTrue(recognised(model), model) }
        for model in ["201b 75", "0220 4c", "Speaker", "", "4c", "zzzz 4c"] { XCTAssertFalse(recognised(model), model) }
        XCTAssertTrue(recognised("", "小明的 AirPods Pro"))
    }

    @MainActor
    func testAutoStartSwitchControlsAutomaticRelay() async throws {
        let prefs = AppPreferences.store
        XCTAssertFalse(prefs === UserDefaults.standard, "Tests must not touch the user's settings")
        prefs.removeObject(forKey: "autoStart")
        defer { prefs.removeObject(forKey: "autoStart") }
        let controller = FakeRelayController()
        controller.output = OutputDeviceInfo(id: 20, uid: "speaker", name: "扬声器", sampleRate: 48_000, modelUID: "Speaker")
        let viewModel = RelayViewModel(coordinator: controller)
        XCTAssertTrue(viewModel.autoStart)

        viewModel.autoStart = false
        viewModel.autoCheck()
        try await waitUntil { controller.discoveryCount == 1 && viewModel.canToggleRelay }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.startCount, 0)
        XCTAssertFalse(RelayViewModel(coordinator: FakeRelayController()).autoStart, "The choice is remembered")

        viewModel.autoStart = true
        viewModel.autoCheck()
        try await waitUntil { controller.discoveryCount == 2 && viewModel.canToggleRelay }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.startCount, 0, "Speakers never start the relay")

        controller.output = OutputDeviceInfo(id: 21, uid: "any-airpods", name: "小明的耳机", sampleRate: 48_000, modelUID: "2024 4c")
        viewModel.autoCheck()
        try await waitUntil { viewModel.isRelaying }
        XCTAssertEqual(controller.startCount, 1)
        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy }
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !condition() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                XCTFail("Timed out waiting for relay state", file: file, line: line)
                throw FakeRelayFailure.timeout
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private enum FakeRelayFailure: LocalizedError {
    case pipeline
    case timeout

    var errorDescription: String? { "Test relay failure" }
}

private final class RelayOperationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isReleased = false

    func wait() {
        condition.lock()
        let deadline = Date().addingTimeInterval(2)
        while !isReleased, condition.wait(until: deadline) {}
        condition.unlock()
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class FakeRelayController: AudioRelayControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var storedDiscoveryCount = 0
    private var storedStartCount = 0
    private var storedStopCount = 0
    private var storedPeak: Float = 0
    func setPeak(_ peak: Float) { lock.withLock { storedPeak = peak } }
    private var storedEvents: [String] = []
    private var failureHandlers: [@Sendable (Error) -> Void] = []
    // Gates are set before their operation is submitted to the serial worker queue.
    var discoveryGate: RelayOperationGate?
    var output: OutputDeviceInfo?
    var startGate: RelayOperationGate?
    var stopGate: RelayOperationGate?

    var discoveryCount: Int { lock.withLock { storedDiscoveryCount } }
    var startCount: Int { lock.withLock { storedStartCount } }
    var stopCount: Int { lock.withLock { storedStopCount } }
    var events: [String] { lock.withLock { storedEvents } }

    func outputBundleIDs() -> Set<String> { [] }

    func discover() throws -> RelayDiscovery {
        lock.withLock { storedDiscoveryCount += 1 }
        discoveryGate?.wait()
        return currentDiscovery
    }

    func start(onFailure: @escaping @Sendable (Error) -> Void) throws -> RelayDiscovery {
        lock.withLock {
            storedStartCount += 1
            failureHandlers.append(onFailure)
            storedEvents.append("start")
        }
        startGate?.wait()
        lock.withLock { storedEvents.append("started") }
        return currentDiscovery
    }

    func stop() -> Error? {
        lock.withLock {
            storedStopCount += 1
            storedEvents.append("stop")
        }
        stopGate?.wait()
        return nil
    }

    func metrics() -> RelayMetrics {
        RelayMetrics(peakLevel: lock.withLock { storedPeak }, bufferedMilliseconds: 40, droppedFrameCount: 0)
    }

    func healthFailure() -> Error? { nil }

    func failureHandler(at index: Int) -> (@Sendable (Error) -> Void)? {
        lock.withLock { index < failureHandlers.count ? failureHandlers[index] : nil }
    }

    private var currentDiscovery: RelayDiscovery {
        RelayDiscovery(
            sourceProcesses: Self.discovery.sourceProcesses,
            outputDevice: output ?? Self.discovery.outputDevice
        )
    }

    private static let discovery = RelayDiscovery(
        sourceProcesses: [
            AudioProcessInfo(
                id: 10,
                pid: 42,
                bundleIdentifier: "com.soda.music",
                applicationName: "汽水音乐",
                isRunningOutput: true
            )
        ],
        outputDevice: OutputDeviceInfo(id: 20, uid: "test-airpods", name: "AirPods Pro", sampleRate: 48_000)
    )
}
