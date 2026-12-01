//
//  AudioPlayerService.swift
//  Kurn
//
//  AVAudioPlayer wrapper for transcript-synced playback. Exposes observable
//  position/duration and supports seeking to a segment timestamp.
//
//  Beyond the player itself this owns the two things that make playback behave
//  like a media app rather than a sound effect: the system transport surfaces
//  (`NowPlayingController`) and audio-session events. The recorder has handled
//  interruptions and route changes since it was written; the player did not, so
//  an incoming call left `isPlaying` true over a stopped `AVAudioPlayer` — the
//  scrubber frozen, the button showing pause, and nothing resuming afterwards.
//

import AVFoundation
import KurnCore
import Foundation
import Observation

/// The slice of `AVAudioPlayer` the service drives. A seam so tests never build a real
/// player, which hangs the CI simulator.
protocol AudioPlaybackPlayer: AnyObject {
    var delegate: (any AVAudioPlayerDelegate)? { get set }
    var currentTime: TimeInterval { get set }
    var duration: TimeInterval { get }
    var rate: Float { get set }
    @discardableResult func play() -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: AudioPlaybackPlayer {}

@MainActor
@Observable
final class AudioPlayerService: NSObject {
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// File name currently loaded, so the UI can highlight the active recording.
    private(set) var loadedFileName: String?
    /// Current playback speed multiplier (e.g. 0.5, 1.0, 1.5, 2.0). Persists
    /// across loads/seeks so the user's choice sticks for the session.
    private(set) var playbackRate: Float = 1.0
    /// Whether the file currently open is the enhanced copy rather than the
    /// original.
    private(set) var isPlayingEnhanced = false

    /// Speeds the user can cycle through, mirroring WhatsApp's voice-note control.
    static var rateOptions: [Float] { PlaybackTransport.rateOptions }

    /// How far the skip controls move, in both the app and the Lock Screen.
    static var skipInterval: TimeInterval { NowPlayingController.skipInterval }

    private var player: (any AudioPlaybackPlayer)?
    private let positionStore: PlaybackPositionStore
    @ObservationIgnored private var positionSession: PlaybackPositionSession?
    private var timer: Timer?
    private let nowPlaying = NowPlayingController()
    private let isRecordingActive: @MainActor () -> Bool
    /// Seam over the audio session (category and `setActive`) so tests can observe and stall it.
    private let setSessionActive: @Sendable (Bool, AVAudioSession.SetActiveOptions) async throws -> Void
    /// Seam over `setCategory`; runs synchronously on the main actor before the first `await` in `load`.
    /// Moved after an await, a load still in flight can set `.playback` after a recording
    /// that started meanwhile has set up the mic, and the recording stops capturing.
    private let setPlaybackCategory: @MainActor () throws -> Void
    /// Seam over building and priming the player for a file at a rate.
    private let makePlayer: @MainActor (URL, Float) async throws -> any AudioPlaybackPlayer
    private var nowPlayingTitle: String?
    private var nowPlayingSubtitle: String?
    /// Whether playback was interrupted mid-play, so `.shouldResume` knows there
    /// is something to resume.
    private var wasPlayingBeforeInterruption = false
    /// Bumped by every load and every teardown; a load that finds it changed after
    /// an await was overtaken (stop, or another load) and must not install anything.
    private var loadGeneration = 0
    private var loadInFlight = false
    /// Whether this player activated the shared session and so owes it back.
    private var sessionActivatedByPlayer = false

    init(
        isRecordingActive: @escaping @MainActor () -> Bool = { RecordingCommandRouter.shared.hasActiveSession },
        setPlaybackCategory: @escaping @MainActor () throws -> Void = {
            // `.spokenAudio` is what tells the system this is speech rather than
            // music: it ducks other audio correctly, and CarPlay and AirPods
            // apply their speech-tuned behaviour to it.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        },
        setSessionActive: @escaping @Sendable (Bool, AVAudioSession.SetActiveOptions) async throws -> Void = { active, options in
            try await AudioSessionActivation.setActive(active, options: options)
        },
        positionStore: PlaybackPositionStore = PlaybackPositionStore(),
        makePlayer: @escaping @MainActor (URL, Float) async throws -> any AudioPlaybackPlayer = {
            // A real AVAudioPlayer hangs the CI simulator for minutes; unit tests inject a fake.
            precondition(
                ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
                "Unit tests must pass makePlayer: a real AVAudioPlayer hangs the CI simulator"
            )
            return try await AudioPlayerService.preparedPlayer(contentsOf: $0, rate: $1)
        }
    ) {
        self.isRecordingActive = isRecordingActive
        self.setPlaybackCategory = setPlaybackCategory
        self.setSessionActive = setSessionActive
        self.makePlayer = makePlayer
        self.positionStore = positionStore
        super.init()
        registerNotifications()
    }

    /// Load a recording, optionally its enhanced listening copy.
    ///
    /// `loadedFileName` always reports the **logical** recording name, never the
    /// physical file opened. The whole UI keys row-to-player identity off
    /// `player.loadedFileName == recording.fileName`, so reporting the enhanced
    /// copy's location here would make the scrubber vanish and the play/pause
    /// button stop tracking — the variant is an internal detail of which URL to
    /// open, not a different recording.
    ///
    /// Reuses the existing player only when both the recording *and* the variant
    /// match; comparing the name alone would silently ignore a variant switch.
    ///
    /// `title`/`subtitle` are what the Lock Screen, CarPlay and the Watch show.
    /// They are optional so playback still works if a caller has nothing to say,
    /// and are remembered across a `reload` into the other variant.
    func load(
        fileName: String,
        recordingID: UUID? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        enhanced: Bool = false
    ) async throws {
        if let blocked = PlaybackTransport.blockReason(sessionActive: isRecordingActive()) {
            throw AppError.audioError(blocked.message)
        }
        if loadedFileName == fileName, isPlayingEnhanced == enhanced, player != nil { return }
        // Not `stop()`: that hands the audio session back to whatever was playing
        // before, and this is about to take it again. Switching recordings — or
        // flipping to the enhanced copy mid-listen — would otherwise let a paused
        // music app resume for the length of the swap.
        // A variant swap of the same recording keeps the old player running (and
        // answering play/pause/seek) until the new one is ready, then hands over.
        let isSwap = loadedFileName == fileName && player != nil
        if isSwap { loadGeneration += 1 } else { teardown(deactivatingSession: false) }
        let generation = loadGeneration
        loadInFlight = true
        defer { if generation == loadGeneration { loadInFlight = false } }

        // Resolve through the shared store, which prefers the protected
        // `Documents/Recordings/` directory (where the recorder writes) and only
        // falls back to legacy `Documents/`. Building the path straight from
        // `documentsURL` misses every file in the protected subdirectory, so
        // playback failed with an OSStatus "operation could not be completed".
        let url = enhanced
            ? AudioFileStore.enhancedURL(fileName: fileName)
            : AudioFileStore.resolveURL(fileName: fileName)
        do {
            try setPlaybackCategory()
            try await setSessionActive(true, [])
            sessionActivatedByPlayer = true
            try checkCurrent(generation)
            // `AVAudioPlayer`'s initializer and `prepareToPlay()` both touch
            // `AVAudioSession` internally (the same synchronous, blocking check
            // `AudioSessionActivation` exists for above), so building the player
            // is offloaded the same way.
            let player = try await makePlayer(url, playbackRate)
            try checkCurrent(generation)
            player.delegate = self
            // On a swap, carry over what the listener intends *now* (they may have
            // paused or seeked while the new file was loading).
            if !isSwap, let recordingID {
                positionSession = PlaybackPositionSession(
                    id: recordingID, store: positionStore, duration: player.duration, now: ProcessInfo.processInfo.systemUptime
                )
            }
            let resumeAt = isSwap ? (self.player?.currentTime ?? 0) : (positionSession?.position ?? 0)
            let resume = isSwap && isPlaying
            player.currentTime = PlaybackTransport.clampedPosition(resumeAt, duration: player.duration)
            // Do not discard the working player until its replacement can
            // actually resume playback. A refused swap leaves it untouched.
            if resume {
                guard !isRecordingActive(), player.play() else {
                    player.delegate = nil
                    player.stop()
                    throw AppError.audioError(NSLocalizedString("player.play_failed", comment: "Playback could not start"))
                }
                player.rate = playbackRate
            }
            if let old = self.player { old.delegate = nil; old.stop() }
            self.player = player
            self.duration = player.duration
            self.currentTime = player.currentTime
            self.loadedFileName = fileName
            self.isPlayingEnhanced = enhanced
            if let title { nowPlayingTitle = title }
            if let subtitle { nowPlayingSubtitle = subtitle }
            nowPlaying.activate(handlers: makeHandlers())
            if resume { startTimer() }
            publishNowPlaying()
        } catch where error is CancellationError || generation != loadGeneration {
            // Overtaken by stop() or a newer load (a stale failure counts too: it must not
            // be reported against the newer request). Hand the session back only if
            // nobody holds it: no newer load in flight and no player installed
            // (a newer load that already finished owns the session now).
            if !loadInFlight, player == nil { releaseSessionIfOwed() }
            throw CancellationError()
        } catch {
            // A failed swap leaves the working old player alone.
            if generation == loadGeneration, !isSwap { teardown(deactivatingSession: true) }
            throw AppError.audioError(error.localizedDescription)
        }
    }

    private func checkCurrent(_ generation: Int) throws {
        if generation != loadGeneration { throw CancellationError() }
    }

    private func releaseSessionIfOwed() {
        // Recording takes the session over: ownership moves with it, so a later
        // stop() must not deactivate what the player no longer holds.
        if isRecordingActive() { sessionActivatedByPlayer = false }
        guard PlaybackTransport.shouldDeactivateSession(
            playerActivated: sessionActivatedByPlayer, recordingActive: isRecordingActive()
        ) else { return }
        sessionActivatedByPlayer = false
        // Hand the route back so whatever was playing before can resume. Fire-and-forget:
        // best-effort, and off the main actor so the blocking `setActive` can't stall callers.
        let setActive = setSessionActive
        Task { try? await setActive(false, .notifyOthersOnDeactivation) }
    }

    /// `nonisolated` so `await`-ing it from this main-actor class hops onto the
    /// cooperative thread pool for the duration of the call — see
    /// `AudioSessionActivation` for why the construction/priming can't just be
    /// synchronous here.
    nonisolated static func preparedPlayer(contentsOf url: URL, rate: Float) async throws -> AVAudioPlayer {
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.rate = rate
        try requirePrepared(player.prepareToPlay())
        return player
    }

    /// `prepareToPlay()` returning false means the file cannot be played; treating it as
    /// success installed a player that stays silent. Failing here makes a fresh load
    /// report it and a variant swap keep the old player.
    nonisolated static func requirePrepared(_ prepared: Bool) throws {
        guard prepared else {
            throw AppError.audioError(NSLocalizedString("player.prepare_failed", comment: "The audio file could not be prepared for playback"))
        }
    }

    @discardableResult
    func play() -> Bool {
        guard !isRecordingActive(), let player else { return false }
        // Re-claims the Lock Screen controls after `yieldToOtherAudio()` handed
        // them to read-aloud; a no-op while this player already holds them.
        nowPlaying.activate(handlers: makeHandlers())
        // AVAudioPlayer refuses some routes and sessions; showing "playing" then would freeze the UI on a silent player.
        guard player.play() else {
            pause()
            return false
        }
        player.rate = playbackRate
        isPlaying = true
        startTimer()
        publishNowPlaying()
        return true
    }

    /// Set the playback speed, applying it live if a player is loaded.
    func setRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
        publishNowPlaying()
    }

    func pause() {
        player?.pause()
        if let player { currentTime = player.currentTime }
        checkpointPosition(force: true)
        isPlaying = false
        stopTimer()
        publishNowPlaying()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    /// Seek to an absolute time within the loaded file.
    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = PlaybackTransport.clampedPosition(time, duration: player.duration)
        currentTime = player.currentTime
        checkpointPosition(force: true)
        publishNowPlaying()
    }

    /// Jump by `interval` seconds, clamped to the file. Negative goes back.
    func skip(by interval: TimeInterval) {
        guard player != nil else { return }
        seek(to: currentTime + interval)
    }

    /// Switch between the original and the enhanced copy without losing the
    /// listener's place: `load` keeps the old player live during the swap and
    /// carries its position and play state across.
    /// No-op unless `fileName` is still the loaded recording: a render that finishes
    /// after the user moved to another recording must not reload that one.
    func reload(enhanced: Bool, ifLoaded expected: String) async throws {
        guard let fileName = loadedFileName,
              PlaybackTransport.shouldReload(loadedFileName: fileName, for: expected),
              isPlayingEnhanced != enhanced else { return }
        let title = nowPlayingTitle
        let subtitle = nowPlayingSubtitle
        try await load(fileName: fileName, title: title, subtitle: subtitle, enhanced: enhanced)
    }

    func stop() {
        teardown(deactivatingSession: true)
    }

    /// Pause and release the Lock Screen controls, keeping the loaded file and
    /// position, because other in-app audio (read-aloud) is taking over. The
    /// audio session stays active — the other player is using it now.
    func yieldToOtherAudio() {
        guard player != nil else { return }
        // Deactivate first so `pause()` publishes nothing over the metadata
        // the other player has just put on the Lock Screen.
        nowPlaying.deactivate()
        pause()
    }

    private func teardown(deactivatingSession: Bool) {
        loadGeneration += 1
        loadInFlight = false
        checkpointPosition(force: true)
        positionSession = nil
        player?.stop()
        player = nil
        isPlaying = false
        wasPlayingBeforeInterruption = false
        stopTimer()
        nowPlaying.deactivate()
        currentTime = 0
        duration = 0
        loadedFileName = nil
        isPlayingEnhanced = false
        nowPlayingTitle = nil
        nowPlayingSubtitle = nil
        if deactivatingSession { releaseSessionIfOwed() }
    }

    // MARK: - System transport

    private func makeHandlers() -> NowPlayingController.Handlers {
        NowPlayingController.Handlers(
            play: { [weak self] in _ = self?.play() },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.togglePlayPause() },
            skip: { [weak self] interval in self?.skip(by: interval) },
            seek: { [weak self] position in self?.seek(to: position) },
            setRate: { [weak self] rate in self?.setRate(rate) }
        )
    }

    /// Push the state the system renders. Deliberately *not* called from the
    /// 0.1 s tick — Now Playing extrapolates the position from the rate, so the
    /// only moments that need publishing are the ones where that extrapolation
    /// would go wrong.
    private func publishNowPlaying() {
        nowPlaying.update(
            title: nowPlayingTitle,
            subtitle: nowPlayingSubtitle,
            duration: duration,
            position: currentTime,
            rate: isPlaying ? playbackRate : 0
        )
    }

    // MARK: - Session events

    private func registerNotifications() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private nonisolated func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            // The system has already stopped the player. Without this the app's
            // own state stays "playing" over silence.
            Task { @MainActor in
                self.wasPlayingBeforeInterruption = self.isPlaying
                if self.isPlaying { self.pause() }
            }
        case .ended:
            let shouldResume: Bool
            if let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                shouldResume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
            } else {
                shouldResume = false
            }
            Task { @MainActor in
                if self.wasPlayingBeforeInterruption, shouldResume, self.player != nil {
                    try? await AudioSessionActivation.setActive(true)
                    self.play()
                }
                self.wasPlayingBeforeInterruption = false
            }
        @unknown default:
            break
        }
    }

    @objc private nonisolated func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        // Unplugging headphones or losing a Bluetooth device must not dump a
        // meeting out of the speaker. This is the one route change that has to
        // pause; the rest (a new device arriving, a category change) do not.
        guard reason == .oldDeviceUnavailable else { return }
        Task { @MainActor in
            if self.isPlaying { self.pause() }
        }
    }

    private func checkpointPosition(force: Bool = false) {
        guard let player else { return }
        positionSession?.checkpoint(
            player.currentTime, duration: player.duration, now: ProcessInfo.processInfo.systemUptime, force: force
        )
    }

    // MARK: - Timer

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                self.checkpointPosition()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

extension AudioPlayerService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(
        _ player: AVAudioPlayer,
        successfully flag: Bool
    ) {
        let finishedPlayer = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finishedPlayer else { return }
            if flag { self.positionSession?.finish() } else { self.checkpointPosition(force: true) }
            self.isPlaying = false
            self.currentTime = 0
            self.stopTimer()
            self.publishNowPlaying()
        }
    }
}
