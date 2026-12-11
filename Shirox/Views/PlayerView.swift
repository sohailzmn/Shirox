import SwiftUI
import AVKit
import MediaPlayer
import Combine

#if os(iOS)
import AVFoundation
#endif
#if canImport(GoogleCast)
import GoogleCast
#endif

// MARK: - Typealiases

typealias WatchNextLoader = (Int) async throws -> (streams: [StreamResult], episodeNumber: Int, episodeHref: String?)?
/// Re-resolves the stream(s) for the episode identified by `episodeNumber`/`episodeHref`.
/// The player passes the *currently playing* episode (from `currentContext`), not the one it
/// launched with — after an in-player auto-advance those differ, and a refetch keyed on the
/// launch episode would swap the wrong episode's video under the new episode's UI.
typealias StreamRefetchLoader = (_ episodeNumber: Int, _ episodeHref: String?) async throws -> [StreamResult]
typealias SequelLoader = () async throws -> (items: [SearchItem], mediaID: Int)

enum SequelNavigation {
    case aniListID(Int)
    case searchItem(SearchItem)
}

// MARK: - Circular Button Style (uniform size & appearance)

struct CircularButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Controls Animation

extension Animation {
    /// Controls appear: a quick, lively spring with a tiny settle (no big overshoot) so the
    /// bars rise into place with some life. Bounded to ~340ms.
    static let playerControlsIn = Animation.spring(duration: 0.34, bounce: 0.18)
    /// Controls disappear: a clean ease-out with no bounce — a settle on the way out reads
    /// as buggy. Asymmetric on purpose: lively in, calm out. Both ≤400ms.
    static let playerControlsOut = Animation.easeOut(duration: 0.26)
}

// MARK: - Player View

private final class CompletionBox {
    var context: PlayerContext?
}

struct PlayerView: View {
    let currentStreamInitial: StreamResult
    let customDismiss: (() -> Void)?
    let onWatchNext: WatchNextLoader?
    let onFinished: ((PlayerContext) -> Void)?
    let onStreamExpired: StreamRefetchLoader?
    let onSequelNeeded: SequelLoader?
    let onSequelAdvanced: ((SequelNavigation) -> Void)?
    let initialStreams: [StreamResult]

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer? = nil
    @State private var isPlaying = false
    /// Last play/pause state pushed to the progress sync, so we report a genuine
    /// play↔pause flip exactly once (nil = nothing reported yet). Dedups the
    /// button, Control Center, and buffering/seek status flaps into one report.
    @State private var lastReportedPaused: Bool? = nil
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var showControls = true
    @State private var isLocked = false
    @State private var isFilled = false
    @State private var isScrubbing = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var autoAdvanceTask: Task<Void, Never>? = nil
    @State private var timeObserver: Any? = nil
    @State private var rateObserver: NSKeyValueObservation? = nil
    /// Owns the Control Center / lock screen transport registration. Held here so a player
    /// rebuild replaces the handlers instead of stacking a second set on top.
    #if os(iOS)
    @State private var remoteCommands = RemoteCommandCoordinator()
    #endif
    /// Non-nil while playback is routed through `CastProxyServer` for an AirPlay receiver,
    /// which is the only way a header-authenticated stream reaches an Apple TV.
    @State private var airPlayProxyURL: URL? = nil
    @State private var isSwappingAirPlayRoute = false
    /// KVO on the current item's `status`. Held so it survives `setupPlayer` returning and is
    /// torn down on the next setup / on exit.
    @State private var statusObserver: NSKeyValueObservation? = nil
    /// Tokens for the current item's end-of-playback notification observers, so each new item
    /// replaces them instead of stacking another pair on top.
    @State private var itemNotificationObservers: [NSObjectProtocol] = []
    @State private var lastSavedSeconds: Double = 0
    @State private var loadingOpacity = 0.8
    @State private var didSeekToResume = false
    /// The position a just-issued resume seek is heading to, until playback actually reaches it.
    /// A stall-recovery nudge targets this instead of `currentTime` (which reads 0 while a deep
    /// seek into an on-demand HLS transcode is still buffering) so the nudge can't reset resume to 0.
    @State private var pendingResumeTarget: Double?
    @State private var skipSegments: SkipSegments?
    @State private var activeSkipSegment: SkipSegmentType?
    @State private var nextEpisodeUnavailable = false
    @State private var skippedSegments: Set<SkipSegmentType> = []
    @State private var skipFetchTask: Task<Void, Never>?
    @State private var didRequestSkipSegments = false
    @State private var skipLookupAttempts = 0
    @State private var nextSkipLookupAt: Date?
    @State private var didAdvanceAfterCredits = false
    @State private var lastCreditsAdvanceAttempt: Date?
    @State private var upcomingEpisodeThumbnail: String?
    @State private var upcomingEpisodeTitle: String?
    @State private var previewEpisodeRequested: Int?
    @State private var nextPreviewTask: Task<Void, Never>?
    @State private var skip85ButtonFrame: CGRect = .zero
    // Netflix/Crunchyroll-style: show Skip Intro by default; automatic seeks
    // remain opt-in under the existing player setting.
    @AppStorage("autoSkipSegments") private var autoSkipSegments: Bool = false

    // AniList tracking
    @ObservedObject private var aniListAuth = AniListAuthManager.shared
    @State private var didTrackEpisode = false
    @State private var completionBox = CompletionBox()

    // Multi-stream / Next episode state
    @State private var currentStream: StreamResult
    @State private var currentContext: PlayerContext?
    @State private var availableStreams: [StreamResult]
    @State private var isLoadingNextEpisode = false
    @State private var isRefetchingStream = false
    @State private var showNextEpisodePicker = false
    @State private var hlsQualities: [HLSQualityLevel] = []
    @State private var selectedQualityBandwidth: Int? = nil
    @State private var nextEpisodeStreams: [StreamResult] = []
    @State private var nextEpisodeNumber: Int = 0
    @State private var nextEpisodeHref: String?
    // Next-episode prefetch (resolve the next stream URL early so the swap is near-instant).
    // The loader is stateful, so we call it at most once per episode and cache the result here;
    // loadAndAdvance consumes the cache rather than calling the loader again.
    @State private var didPrefetchNext = false
    @State private var prefetchTask: Task<(streams: [StreamResult], episodeNumber: Int, episodeHref: String?)?, Never>? = nil
    @State private var prefetchedResult: (streams: [StreamResult], episodeNumber: Int, episodeHref: String?)? = nil
    @State private var showSequelPicker = false
    @State private var sequelResults: [SearchItem] = []
    @State private var pendingSequelMediaID: Int? = nil

    // Settings
    @AppStorage("playerSkipShort") private var skipShort: Int = 10
    @AppStorage("playerSkipLong") private var skipLong: Int = 85
    @AppStorage("autoNextEpisode") private var autoNextEpisode = true
    @AppStorage("watchedPercentage") private var watchedPercentage: Double = 90
    @AppStorage("playerLiquidGlass") private var playerLiquidGlass = true
    @AppStorage("speedBoostTolerance") private var speedBoostTolerance: Int = 10
    @AppStorage("preferredQuality") private var preferredQuality: String = "auto"
    @AppStorage("preferredAudioLanguage") private var preferredAudioLanguage: String = "auto"
    @State private var playbackSpeed: Double = 1.0
    @State private var volume: Float = 1.0
    @State private var showSubtitleSettings = false
    /// True while a bottom-bar pull-down menu is open, so the whole controls overlay is
    /// pinned visible (scheduleHide is gated on this). Set by onMenuOpen (the menu button's
    /// deferred element); cleared on didBecomeKey when the menu is dismissed (see body).
    @State private var overlayActive = false
    @State private var videoReady = false
    @State private var isBuffering = false
    @State private var audioGroup: AVMediaSelectionGroup? = nil
    @State private var bufferProgress: Double = 0

    // Stall recovery watchdog
    @State private var stallWatchdogTask: Task<Void, Never>? = nil
    @State private var stallRecoveryAttempts = 0
    @State private var isRecoveringStall = false
    @State private var showStallRetry = false
    /// A session-only cap after repeated CDN stalls; never changes the user's saved preference.
    @State private var stallQualityReduced = false
    @State private var startupBitrateTask: Task<Void, Never>?
    @State private var firstFrameWatchdog: Task<Void, Never>?
    @State private var failedStreamURLs: Set<URL> = []
    /// Shared budget across failed-item notifications, background recovery and stalled streams.
    @State private var automaticRefetchAttempts = 0
    // When we were truly backgrounded (home/app-switch/lock), so foreground can tell a
    // brief resign-active from a suspension long enough to have killed the source.
    @State private var backgroundedAt: Date? = nil

    // Audio-session interruption (calls, Siri, other media apps)
    @State private var wasPlayingBeforeInterruption = false

    // TVDB episode title
    @State private var tvdbEpisodeTitle: String? = nil

    // Subtitles
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var selectedSubtitleTrack: SubtitleTrack? = nil
    @State private var subtitleTracks: [SubtitleTrack]? = nil
    @ObservedObject var subtitleSettings = SubtitleSettingsManager.shared
    @ObservedObject var castManager = CastManager.shared

    private var isPad: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    @State private var isSpeedBoosted = false
    @State private var gestureHint: String?
    @State private var gestureHintTask: Task<Void, Never>?
    @State private var isVideoScrubbing = false
    @State private var videoScrubTime: Double = 0
    @State private var videoScrubStartTime: Double = 0
    @State private var scrubWasPlaying = false
    @State private var chaseTime: Double = 0
    @State private var isChasing = false
    @State private var artworkCache: [String: MPMediaItemArtwork] = [:]
    // PiP (iOS only)
    #if os(iOS)
    @State private var pipTrigger = 0
    @State private var miniSurfaceRefresh = 0
    #endif

    init(stream: StreamResult, streams: [StreamResult] = [], customDismiss: (() -> Void)? = nil, context: PlayerContext? = nil, onWatchNext: WatchNextLoader? = nil, onStreamExpired: StreamRefetchLoader? = nil, onSequelNeeded: SequelLoader? = nil, onSequelAdvanced: ((SequelNavigation) -> Void)? = nil, onFinished: ((PlayerContext) -> Void)? = nil) {
        self.currentStreamInitial = stream
        self._currentStream = State(initialValue: stream)
        self._currentContext = State(initialValue: context)
        self._subtitleTracks = State(initialValue: stream.allSubtitles)
        self.initialStreams = streams
        self._availableStreams = State(initialValue: streams.isEmpty ? [stream] : streams)
        self.customDismiss = customDismiss
        self.onWatchNext = onWatchNext
        self.onFinished = onFinished
        self.onStreamExpired = onStreamExpired
        self.onSequelNeeded = onSequelNeeded
        self.onSequelAdvanced = onSequelAdvanced
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if castManager.isConnected {
                CastOverlayView(
                    mediaTitle: currentContext?.mediaTitle ?? currentStream.title,
                    episodeNumber: currentContext?.episodeNumber,
                    imageUrl: currentContext?.imageUrl,
                    deviceName: castManager.currentDeviceName ?? "TV",
                    isReconnecting: castManager.outcome == .reconnecting,
                    onDismiss: exitCastMode
                )
                .tint(.red)
                .ignoresSafeArea()
            } else if let player {
                #if os(iOS)
                VideoLayerView(player: player, pipTrigger: pipTrigger,
                               refreshToken: miniSurfaceRefresh,
                               videoGravity: isFilled ? .resizeAspectFill : .resizeAspect,
                               onFirstFrame: {
                                   guard !videoReady else { return }
                                   if let item = player.currentItem,
                                      rejectTruncatedEpisodeIfNeeded(item) { return }
                                   videoReady = true
                                   showStallRetry = false
                                   firstFrameWatchdog?.cancel()
                                   firstFrameWatchdog = nil
                                   PlaybackPerformance.shared.firstFrameReady()
                               })
                    .ignoresSafeArea()
                    .overlay { videoLoadingOverlay }
                #elseif os(tvOS)
                // TODO: add compatible player view
                EmptyView()
                #else
                MacVideoPlayerView(player: player).ignoresSafeArea()
                #endif
            } else {
                loadingViewPlaceholder
            }

            if let player, !castManager.isConnected {
                PlayerSubtitleOverlay(
                    cues: subtitleCues,
                    currentTime: currentTime,
                    showControls: showControls,
                    settings: subtitleSettings
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

                if isBuffering && videoReady && !showStallRetry {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.5)
                        .allowsHitTesting(false)
                }

                #if os(iOS)
                loadingDismissButton
                #endif
            }

            // While the retry modal is up, drop the interaction layer entirely. Its
            // FullScreenSeekView is a UIKit gesture view, and UIKit recognizers keep
            // firing through a SwiftUI overlay z-ordered on top — so without this the
            // Retry button never wins the tap and the tap just toggles the controls.
            if controlsEnabled && !showStallRetry {
                if let player {
                    interactionLayer(player: player)
                } else if castManager.isConnected {
                    castInteractionLayer
                }
            }

            // Kept mounted (not gated on showControls) so toggling never rebuilds the
            // GeometryReader/bars — visibility is driven by opacity+offset inside, which
            // animates smoothly and stays interruptible on rapid taps. Hit-testing is
            // switched off while hidden so taps fall through to the interaction layer.
            if !isLocked && controlsEnabled {
                controlsContent
                    .allowsHitTesting(showControls)
            }

            if !isLocked && controlsEnabled && !castManager.isConnected {
                playPauseButtonView
            }

            if isLocked && controlsEnabled {
                lockOverlayView
            }

            if controlsEnabled, !isLocked, !showStallRetry, !castManager.isConnected,
               activeSkipSegment != nil || showNextEpisodePrompt {
                GeometryReader { geometry in
                    VStack(alignment: .trailing, spacing: 8) {
                        if let segment = activeSkipSegment {
                            PlayerSkipButton(segmentType: segment, onSkip: skipToSegmentEnd)
                        }
                        if showNextEpisodePrompt {
                            Button {
                                guard !isLoadingNextEpisode else { return }
                                Task { @MainActor in await loadAndAdvance(userInitiated: true) }
                            } label: {
                                HStack(spacing: 10) {
                                    if let thumbnail = upcomingEpisodeThumbnail, !showControls {
                                        CachedAsyncImage(urlString: thumbnail)
                                            .frame(width: 62, height: 36)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 7))
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Nächste Folge")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        if let title = upcomingEpisodeTitle, !showControls {
                                            Text(title)
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.8))
                                                .lineLimit(1)
                                        }
                                    }
                                    Image(systemName: "play.fill")
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .frame(minHeight: 44)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 13))
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingNextEpisode)
                            if nextEpisodeUnavailable {
                                Text("Keine nächste Folge verfügbar.")
                                    .font(.caption)
                                    .padding(8)
                                    .background(.regularMaterial, in: Capsule())
                            }
                        }
                    }
                    .frame(maxWidth: max(0, min(geometry.size.width - 40, 560)), alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 20)
                    .frame(maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.bottom, episodeActionsBottomPadding(in: geometry))
                }
                .ignoresSafeArea()
                .allowsHitTesting(true)
            }

            // Top-most modal: must sit above interactionLayer / controls so its
            // Retry button actually receives taps (the full-screen seek layer
            // would otherwise intercept them and just toggle the controls).
            if showStallRetry {
                stallRetryOverlay
            }
        }
        .ignoresSafeArea()
        .onPreferenceChange(Skip85ButtonFramePreferenceKey.self) { frame in
            if frame != .zero { skip85ButtonFrame = frame }
        }
        .onAppear {
            // Sync subtitleTracks from currentStream — safer than relying on init-time @State override
            if subtitleTracks == nil, let tracks = currentStream.allSubtitles, !tracks.isEmpty {
                subtitleTracks = tracks
            }
            setupPlayer()
            loadSubtitles()
            loadTVDBTitle()
            let needsStreamRefresh = availableStreams.count == 1
            let needsTrackRefresh = subtitleTracks == nil
            Logger.shared.log("[Subtitles] onAppear: subtitleTracks=\(subtitleTracks?.count ?? -1) currentStream.allSubtitles=\(currentStream.allSubtitles?.count ?? -1) currentStream.subtitle=\(currentStream.subtitle ?? "nil") needsTrackRefresh=\(needsTrackRefresh) onStreamExpired=\(onStreamExpired != nil)", type: "Debug")
            if (needsStreamRefresh || needsTrackRefresh), let loader = onStreamExpired {
                Task {
                    // Defer this proactive backfill until the first frame is ready. The loader runs
                    // extractStreamUrl on the @MainActor, and firing it during onAppear starves the
                    // player's initial item setup + resume seek (also main-actor), stranding playback
                    // behind a several-second JS extraction even when the stored URL is perfectly
                    // valid — the "long spinner on a fresh Continue Watching resume" symptom. A
                    // genuinely dead URL is recovered separately by the .failed KVO path, so deferring
                    // here only delays metadata backfill (quality list / subtitle tracks), not playback.
                    await waitForVideoReady()
                    do {
                        let streams = try await loader(currentContext?.episodeNumber ?? 1, currentContext?.episodeHref)
                        Logger.shared.log("[Subtitles] onAppear loader returned \(streams.count) streams; allSubtitles counts: \(streams.map { $0.allSubtitles?.count ?? -1 })", type: "Debug")
                        guard !streams.isEmpty else { return }
                        await MainActor.run {
                            if needsStreamRefresh { availableStreams = streams }
                            if needsTrackRefresh,
                               let tracks = streams.compactMap({ $0.allSubtitles }).first(where: { !$0.isEmpty }) {
                                Logger.shared.log("[Subtitles] onAppear populating subtitleTracks with \(tracks.count) tracks", type: "Debug")
                                subtitleTracks = tracks
                                loadSubtitles()
                            } else if needsTrackRefresh {
                                Logger.shared.log("[Subtitles] onAppear loader returned streams but none had allSubtitles", type: "Debug")
                            }
                        }
                    } catch {
                        Logger.shared.log("[Subtitles] onAppear loader failed: \(error)", type: "Error")
                    }
                }
            }
        }
        .onDisappear {
            Logger.shared.log("[Rating] PlayerView.onDisappear: completionBox.context=\(completionBox.context != nil ? "set" : "nil")", type: "Debug")
            if let ctx = completionBox.context {
                Logger.shared.log("[Rating] PlayerView.onDisappear: requesting rating prompt for ep=\(ctx.episodeNumber)", type: "Debug")
                #if os(iOS)
                PlayerPresenter.shared.presentRatingPromptIfNeeded(context: ctx)
                #endif
            }
            hideTask?.cancel()
            autoAdvanceTask?.cancel()
            autoAdvanceTask = nil
            prefetchTask?.cancel()
            skipFetchTask?.cancel()
            firstFrameWatchdog?.cancel()
            startupBitrateTask?.cancel()
            nextPreviewTask?.cancel()
            cancelStallWatchdog(resetAttempts: true)
            if let obs = timeObserver { player?.removeTimeObserver(obs) }
            rateObserver?.invalidate()
            #if os(iOS)
            CastProxyServer.shared.stop(reason: "airplay")
            #endif
            statusObserver?.invalidate()
            statusObserver = nil
            for token in itemNotificationObservers { NotificationCenter.default.removeObserver(token) }
            itemNotificationObservers.removeAll()
            player?.pause()
            saveProgress()
            autoDeleteWatchedDownloadIfEnabled()
            tearDownNowPlaying()
            castManager.disconnect()
            if currentContext?.isLocalPlayback == true {
                LocalPlaybackCoordinator.shared.releaseAll()
            }
            if let jellyfinItemId = JellyfinPlaybackCoordinator.itemId(forStreamURL: currentStream.url)
                ?? currentContext?.jellyfinItemId {
                JellyfinService.shared.reportStopped(itemId: jellyfinItemId, positionSeconds: currentTime)
            }
            #if os(iOS)
            // Give up audio focus on exit so system music (Spotify/Apple Music)
            // can resume. .notifyOthersOnDeactivation triggers their auto-resume.
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("ShiroxMiniPlayerRestored"))) { _ in
            miniSurfaceRefresh += 1
        }
        #endif
        .onChangeOf(volume) { newVolume in
            player?.volume = newVolume
            castManager.setVolume(newVolume)
        }
        #if os(iOS)
        .onChangeOf(player) { newPlayer in
            // Stall recovery can replace the AVPlayer instance while the
            // floating window is open. Rebind without restarting playback.
            if let newPlayer {
                PlayerPresenter.shared.refreshMiniPlayer(player: newPlayer)
            }
        }
        #endif
        .onChangeOf(playbackSpeed) { newSpeed in
            if castManager.isConnected {
                castManager.setPlaybackRate(Float(newSpeed))
                return
            }
            if isPlaying { player?.rate = Float(newSpeed) }
        }
        .onChangeOf(castManager.isConnected) { connected in
            defer { if let p = player { updateNowPlaying(player: p) } }
            if connected {
                castCurrentMedia()
                player?.pause()
                isPlaying = false
            } else {
                // Cast ended by any path — the app's dismiss button, the system Cast
                // UI, or a dropped connection. Resume the local player from where the
                // TV left off. `currentTime` still holds the TV's last position: the
                // position observer above is gated on `isConnected`, so the SDK's
                // reset-to-zero on disconnect can't clobber it.
                #if os(iOS)
                CastProxyServer.shared.stop(reason: "cast")
                #endif
                if let player {
                    player.seek(to: CMTime(seconds: currentTime, preferredTimescale: 600))
                    player.rate = Float(playbackSpeed)
                    isPlaying = true
                    scheduleHide()
                }
            }
        }
        .onChangeOf(castManager.isPlaying) { playing in
            guard castManager.isConnected else { return }
            isPlaying = playing
            // The TV's own remote (or the Google Home app) can pause playback. Without this
            // Control Center keeps advertising the state the phone last set.
            if let p = player { updateNowPlaying(player: p) }
        }
        .onChangeOf(castManager.currentPosition) { pos in
            if castManager.isConnected && !isScrubbing {
                currentTime = pos
                saveProgressIfDue()
                // The periodic time observer that normally refreshes Now Playing is driven by
                // the LOCAL player's timeline, which is parked during a cast — so the receiver's
                // position is the only thing that can move Control Center's scrubber.
                if let p = player { updateNowPlaying(player: p) }
            }
        }
        .onChangeOf(castManager.duration) { dur in
            if castManager.isConnected && dur > 0 { duration = dur }
        }
        .onChangeOf(castManager.finishedMediaCount) { _ in
            // The receiver finished the episode. The local end-of-item notification that
            // normally drives auto-advance can't fire here — the local player is parked for
            // the whole cast — so without this the TV just sat on a finished episode and the
            // queue never moved. Mirror the local path so casting advances the same way.
            guard castManager.isConnected, autoNextEpisode else { return }
            // A swap already in flight re-casts new media, and the receiver reports the
            // outgoing item as finished while it does; advancing again would skip an episode.
            guard !isLoadingNextEpisode, !isRefetchingStream else { return }
            Logger.shared.log("[Cast] Receiver finished the episode — auto-advancing", type: "Player")
            autoAdvanceTask = Task { @MainActor in
                setControlsVisible(true)
                await loadAndAdvance()
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            handleExternalPlaybackChange(Self.isAirPlayRouteActive)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // Persist the live position the moment the user leaves the app — this is
            // the last reliable signal before a swipe-away kill (which never calls
            // onDisappear or applicationWillTerminate). Covers local and cast.
            saveProgress()
            if isSpeedBoosted {
                isSpeedBoosted = false
                player?.rate = isPlaying ? Float(playbackSpeed) : 0
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            // Stamp the moment we're TRULY backgrounded (home / app switch / lock) — not a
            // transient resign-active like Control Center or a banner. The foreground handler
            // reads this to decide whether we were suspended long enough that the source died.
            backgroundedAt = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            guard let player else { return }
            // While casting, `isPlaying` mirrors the Chromecast's state and the local
            // player must stay silent — never resume it on foreground or you get audio
            // from both the device and the TV.
            if castManager.isConnected {
                player.pause()
                return
            }
            // If we return still intending to play, another app may have taken audio focus while
            // we were backgrounded and deactivated our session — a player without an active
            // session wedges in .waitingToPlayAtSpecifiedRate (black frame, no audio, forever).
            // Reclaim focus before the resume-seek below. Gated on isPlaying so returning to a
            // player the user left PAUSED doesn't needlessly silence their music; the paused
            // recovery paths reactivate the session themselves when they actually rebuild.
            if isPlaying {
                try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            }
            // How long we were actually suspended (didEnterBackground → now). A transient
            // resign-active never set backgroundedAt, so it reads 0 and we take the cheap path.
            let suspendedFor = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
            backgroundedAt = nil
            // Once iOS suspends us the forward buffer is evicted and the source dies — a
            // streaming CDN URL expires, a download's localhost HLS proxy loses its sockets. A
            // PAUSED player has no stall watchdog (it never enters .waitingToPlayAtSpecifiedRate),
            // so the resume-seek below just wedges on the dead source: black frame, infinite
            // spinner, no recovery. (The PLAYING case self-heals — the watchdog escalates to a
            // refetch.) So when we come back paused after a real suspension, proactively
            // re-resolve the source. recoverByRefetch preserves position and keeps us paused.
            // Decision (thresholds, paused-only, recoverable) is unit-tested in
            // PlayerForegroundRecoveryTests.
            if PlayerForegroundRecovery.shouldRecoverOnForeground(
                suspendedFor: suspendedFor,
                isPlaying: isPlaying,
                isLocalPlayback: isLocalPlayback,
                canRecoverStream: canRecoverStream
            ) {
                Task { @MainActor in await recoverPlayback() }
                return
            }
            player.seek(
                to: CMTime(seconds: currentTime, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            if isPlaying {
                player.rate = Float(playbackSpeed)
                // After a long suspension the forward buffer is gone and the CDN URL may
                // have expired, so this resume can stall indefinitely. The watchdog armed
                // before suspension ran on a frozen timer and is unreliable; arm a fresh
                // one now that timers run again so an unrecoverable stall escalates to a
                // refetch instead of spinning forever. If playback resumes cleanly the
                // rate observer cancels it (position advances / status goes .playing).
                cancelStallWatchdog(resetAttempts: false)
                startStallWatchdog()
            }
            // A downloaded episode is served by the localhost HLS proxy, whose sockets the OS
            // kills across a long suspension. AVPlayer often surfaces that as a hard .failed
            // (not a stall), which the watchdog never catches — the player just sits dead until
            // the user restarts the episode. Recover immediately when we come back failed.
            if canRecoverStream, player.currentItem?.status == .failed {
                Task { @MainActor in await recoverPlayback() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)) { note in
            // A call, Siri, an alarm, or another media app deactivates our audio session
            // and pauses the player. Without this the player stays dead after the
            // interruption ends — the exact "stops working after returning" symptom when
            // the interruption coincides with backgrounding.
            guard let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            switch type {
            case .began:
                // The system has already paused us; remember whether we owe a resume.
                wasPlayingBeforeInterruption = isPlaying
            case .ended:
                guard wasPlayingBeforeInterruption else { return }
                wasPlayingBeforeInterruption = false
                // While casting, the local player must stay silent (audio comes from the TV).
                if castManager.isConnected { return }
                // Only resume if the system says it's appropriate (e.g. call ended, not
                // a permanent takeover by another media app).
                let shouldResume = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                    .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                guard shouldResume else { return }
                // The session was deactivated during the interruption — reactivate before resuming.
                try? AVAudioSession.sharedInstance().setActive(true)
                player?.rate = Float(playbackSpeed)
                isPlaying = true
            @unknown default:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIWindow.didBecomeKeyNotification)) { _ in
            // A bottom-bar menu is hosted by iOS in its own window; when it closes, our window
            // becomes key again. That's our reliable "menu dismissed" signal (open is handled
            // by onMenuOpen). Resume the auto-hide that onMenuOpen suspended. The UIKit menu
            // never flashes, so this fires exactly once per open/close — no oscillation.
            guard overlayActive else { return }
            overlayActive = false
            scheduleHide()
        }
        .statusBarHidden(true)
        .persistentSystemOverlaysHidden()
        .onChangeOf(videoReady) { ready in
            if ready {
                setControlsVisible(true)
                scheduleHide()
            }
        }
        #endif
        .sheet(isPresented: $showSubtitleSettings) {
            PlayerSubtitleSettingsView(
                settings: subtitleSettings,
                availableTracks: subtitleTracks,
                selectedTrack: $selectedSubtitleTrack,
                // Two different meanings of "local" live in this file. `PlayerContext
                // .isLocalPlayback` is narrow — a file the user picked themselves — while the
                // player's own `isLocalPlayback` also covers a downloaded episode (file:// or
                // the localhost HLS proxy). Gating import on the narrow one meant a downloaded
                // episode with missing or wrong subtitles had no way to take a supplied file.
                allowLocalImport: currentContext?.isLocalPlayback == true || isLocalPlayback,
                onImport: { track in
                    var tracks = subtitleTracks ?? []
                    tracks.append(track)
                    subtitleTracks = tracks
                    selectedSubtitleTrack = track
                }
            )
            .id(subtitleTracks?.count ?? 0)            .adaptivePresentationDetents([.medium, .large])
        }
        .onChangeOf(selectedSubtitleTrack) { loadSubtitles() }
        .sheet(isPresented: $showNextEpisodePicker, onDismiss: {
            nextEpisodeStreams = []
            nextEpisodeNumber = 0
            nextEpisodeHref = nil
        }) {
            PlayerNextEpisodePicker(streams: nextEpisodeStreams) { selected in
                swapStream(selected, episodeNumber: nextEpisodeNumber, allStreams: nextEpisodeStreams, episodeHref: nextEpisodeHref)
            }            .adaptivePresentationDetents([.height(CGFloat(60 + 56 * max(1, nextEpisodeStreams.count)))])
        }
        .sheet(isPresented: $showSequelPicker, onDismiss: {
            sequelResults = []
            pendingSequelMediaID = nil
        }) {
            PlayerSequelPickerSheet(results: sequelResults) { selected in
                advanceToSequel(selected)
            }            .adaptivePresentationDetents([.medium])
        }
        .playerKeyboardShortcuts(
            togglePlayPause: togglePlayPause,
            skip: { skip(by: $0) },
            scheduleHide: scheduleHide,
            skipShort: skipShort,
            skipLong: skipLong
        )
    }

    // MARK: - Extracted UI Components

    @ViewBuilder
    private var videoLoadingOverlay: some View {
        #if os(iOS)
        ZStack {
            if let urlStr = currentContext?.imageUrl, let url = URL(string: urlStr) {
                GeometryReader { geo in
                    AsyncImage(url: url) { phase in
                        if let img = phase.image {
                            img.resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                                .blur(radius: 30, opaque: true)
                        } else { Color.black }
                    }
                }
            } else { Color.black }

            Color.black.opacity(0.6)

            VStack(spacing: 10) {
                Text(currentContext?.mediaTitle ?? currentStream.title)
                    .font(.title3.weight(.semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).lineLimit(2)
                if let ep = currentContext?.sourceEpisodeNumber {
                    Text("Folge \(ep)").font(.subheadline).foregroundStyle(.white.opacity(0.65))
                }

                VStack(spacing: 8) {
                    if bufferProgress > 0 {
                        ProgressView(value: bufferProgress, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(.white)
                            .frame(width: 120)
                            .scaleEffect(x: 1, y: 0.5)
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .opacity(videoReady ? 0 : 1)
        .animation(.easeOut(duration: 0.4), value: videoReady)
        #else
        EmptyView()
        #endif
    }

    private var castInteractionLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                toggleControls()
                if showControls { scheduleHide() }
            }
            .ignoresSafeArea()
    }

    @ViewBuilder
    private func interactionLayer(player: AVPlayer) -> some View {
        ZStack {
            PlayerDoubleTapSeek(
                onSingleTap: {
                    toggleControls()
                    if showControls { scheduleHide() }
                },
                onSeekBackward: { skip(by: -Double(skipShort)); scheduleHide() },
                onSeekForward: { skip(by: Double(skipShort)); scheduleHide() },
                seekAmount: Double(skipShort),
                isLocked: isLocked,
                onVerticalSwipe: { rightSide, delta in
                    #if os(iOS)
                    guard !castManager.isConnected, !isLocked else { return }
                    if rightSide {
                        volume = min(1, max(0, volume + Float(delta)))
                        player.volume = volume
                        gestureHint = "Volume \(Int(volume * 100))%"
                    } else {
                        UIScreen.main.brightness = min(1, max(0, UIScreen.main.brightness + delta))
                        gestureHint = "Brightness \(Int(UIScreen.main.brightness * 100))%"
                    }
                    gestureHintTask?.cancel()
                    gestureHintTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 950_000_000)
                        guard !Task.isCancelled else { return }
                        gestureHint = nil
                    }
                    #endif
                }
            )
            .ignoresSafeArea()

            if let gestureHint {
                Text(gestureHint)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.black.opacity(0.6), in: Capsule())
                    .allowsHitTesting(false)
            }

            #if os(iOS)
            if isSpeedBoosted {
                speedBoostBadge
            }

            if isVideoScrubbing {
                VStack {
                    videoScrubFeedback
                    Spacer()
                }
                .padding(.top, isPad ? 110 : 90)
            }

            SpeedBoostOverlay(
                isLocked: isLocked,
                moveTolerance: CGFloat(speedBoostTolerance),
                onBegan: {
                    if !castManager.isConnected {
                        isSpeedBoosted = true
                        player.rate = 2.0
                        // Hide the controls (title, gradients, play/pause) so the
                        // 2× badge sits cleanly at the top by itself while boosting.
                        setControlsVisible(false)
                    }
                },
                onEnded: {
                    if isSpeedBoosted {
                        isSpeedBoosted = false
                        player.rate = isPlaying ? Float(playbackSpeed) : 0
                    }
                }
            )
            .ignoresSafeArea()

            TwoFingerTapOverlay(isLocked: isLocked, onTap: togglePlayPause)
                .ignoresSafeArea()
            #endif

            if isLoadingNextEpisode || isRefetchingStream {
                Color.black.opacity(0.65).ignoresSafeArea()
                    .overlay(ProgressView().tint(.white).scaleEffect(1.5))
                    .allowsHitTesting(true)
            }
        }
    }

    @ViewBuilder
    private var speedBoostBadge: some View {
        VStack {
            HStack(spacing: 4) {
                Image(systemName: "forward.fill").font(.system(size: 12, weight: .semibold))
                Text("2× Speed").font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6)
            .glassChrome(Capsule(), enabled: playerLiquidGlass, off: .ultraThinMaterial)
            Spacer()
        }
        // Sits just below the Dynamic Island / notch. Controls are hidden while
        // boosting (see onBegan), so the badge owns the top of the screen alone.
        .padding(.top, max(16, safeAreaTopInset + 8)).transition(.opacity)
        .animation(.easeInOut(duration: 0.15), value: isSpeedBoosted)
        .allowsHitTesting(false)
    }

    private var safeAreaTopInset: CGFloat {
        #if os(iOS)
        return (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .windows.first?.safeAreaInsets.top ?? 0
        #else
        return 0
        #endif
    }

    @ViewBuilder
    private var videoScrubFeedback: some View {
        let delta = videoScrubTime - videoScrubStartTime
        let absDelta = abs(delta)
        let sign = delta >= 0 ? "+" : "-"
        HStack(spacing: 8) {
            Text(sign + absDelta.playerTimeString)
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(delta >= 0 ? Color.green : Color.red)
            Text(videoScrubTime.playerTimeString)
                .font(.system(size: 13, weight: .regular).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .glassChrome(Capsule(), enabled: playerLiquidGlass, off: .ultraThinMaterial)
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
        .animation(.easeOut(duration: 0.15), value: isVideoScrubbing)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var controlsContent: some View {
        ZStack {
            Rectangle()
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.7), location: 0.0),
                            .init(color: .clear, location: 0.35),
                            .init(color: .clear, location: 0.65),
                            .init(color: .black.opacity(0.7), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea().allowsHitTesting(false)
                .opacity(showControls ? 1 : 0)

            controlsOverlayBody
        }
    }

    @ViewBuilder
    private var controlsOverlayBody: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let layouts = calculateLayouts(geo: geo, isLandscape: isLandscape)
            
            ZStack {
                VStack(spacing: 0) {
                    topBarView(topPad: layouts.top, isLandscape: isLandscape)
                        .opacity(showControls ? 1 : 0)
                        .offset(y: showControls ? 0 : -14)
                    Spacer()
                    bottomBarView(bottomPad: layouts.bottom)
                        .opacity(showControls ? 1 : 0)
                        .offset(y: showControls ? 0 : 14)
                }
                .padding(.horizontal, layouts.horizontal)

                centerControlsView
                    .opacity(showControls ? 1 : 0)
                    .scaleEffect(showControls ? 1 : 0.96)
            }
        }
    }

    private struct PlayerLayouts {
        let top: CGFloat
        let bottom: CGFloat
        let horizontal: CGFloat
    }

    private func calculateLayouts(geo: GeometryProxy, isLandscape: Bool) -> PlayerLayouts {
        #if os(iOS)
        let uiInsets = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first?.safeAreaInsets ?? .zero
        return PlayerLayouts(
            top: max(16, uiInsets.top + 8),
            bottom: max(16, uiInsets.bottom + 8),
            horizontal: max(16, isLandscape ? max(uiInsets.left, uiInsets.right) : 0)
        )
        #else
        return PlayerLayouts(top: 24, bottom: 24, horizontal: 16)
        #endif
    }

    @ViewBuilder
    private func topBarView(topPad: CGFloat, isLandscape: Bool) -> some View {
        PlayerTopBar(
            title: currentStream.title,
            onDismiss: castManager.isConnected ? exitCastMode : handleDismiss,
            isLocked: $isLocked,
            onPiP: {
                #if os(iOS)
                pipTrigger += 1
                #endif
            },
            onMinimize: {
                #if os(iOS)
                if let player, !castManager.isConnected {
                    PlayerPresenter.shared.minimizePlayer(player: player)
                }
                #endif
            },
            topPadding: topPad,
            isLandscape: isLandscape,
            languageLabel: isLocalPlayback ? nil : PlaybackLanguagePolicy.label(currentStream)
        )
        .buttonStyle(CircularButtonStyle())
    }

    @ViewBuilder
    private func bottomBarView(bottomPad: CGFloat) -> some View {
        PlayerBottomBar(
            currentTime: $currentTime,
            duration: duration,
            bufferProgress: bufferProgress,
            playbackSpeed: Binding(
                get: { Float(playbackSpeed) },
                set: { playbackSpeed = Double($0) }
            ),
            onSeek: { time in seekTo(time) },
            onSliderDragStart: {
                hideTask?.cancel()
                videoScrubStartTime = currentTime
                videoScrubTime = currentTime
                scrubWasPlaying = isPlaying
                player?.pause()
                isPlaying = false
                isScrubbing = true
                isVideoScrubbing = true
                beginScrubbing()
            },
            onSliderDragChange: { dragTime in
                videoScrubTime = dragTime
                // Preview first; seek once on finger-up. Repeated seeks while
                // also requesting video thumbnails cause HLS stalls.
            },
            onSliderDragEnd: {
                isVideoScrubbing = false
                isScrubbing = false
                endScrubbing()
                if scrubWasPlaying && !castManager.isConnected {
                    player?.rate = Float(playbackSpeed)
                    isPlaying = true
                }
                scheduleHide()
            },
            onFillTap: { isFilled.toggle() },
            isFilled: isFilled,
            onSkip85: { skip(by: Double(skipLong)) },
            skipLongAmount: skipLong,
            onSubtitleSettingsTap: { showSubtitleSettings = true },
            hasSubtitles: currentStream.subtitle != nil,
            audioTrackCount: audioGroup?.options.count ?? 0,
            audioMenuItems: audioMenuItems,
            streamCount: availableStreams.count,
            sourceMenuItems: sourceMenuItems,
            qualityCount: hlsQualities.count,
            qualityMenuItems: qualityMenuItems,
            onMenuOpen: { overlayActive = true; hideTask?.cancel() },
            bottomPadding: bottomPad,
            hasActiveSkipSegment: activeSkipSegment != nil,
            skipSegments: skipSegments,
            previewAsset: {
                guard let asset = player?.currentItem?.asset as? AVURLAsset else { return nil }
                // HLS playlists need a sprite/index service; asking the CDN to
                // seek for thumbnail extraction on every drag stalls playback.
                let url = asset.url
                let ext = url.pathExtension.lowercased()
                return url.isFileURL || ["mp4", "mov", "m4v"].contains(ext)
                    ? asset : nil
            }(),
            episodeNumber: currentContext?.episodeNumber,
            tvdbEpisodeTitle: tvdbEpisodeTitle,
            mediaTitle: currentContext?.mediaTitle
        )
        .buttonStyle(CircularButtonStyle())
    }

    @ViewBuilder
    private var centerControlsView: some View {
        PlayerCenterControls(
            isPlaying: $isPlaying,
            skipAmount: Double(skipShort),
            onBackward: { skip(by: -Double(skipShort)); scheduleHide() },
            onPlayPause: { togglePlayPause() },
            onForward: { skip(by: Double(skipShort)); scheduleHide() }
        )
        .buttonStyle(CircularButtonStyle())
    }

    @ViewBuilder
    private var playPauseButtonView: some View {
        Button(action: togglePlayPause) {
            Color.clear.frame(width: isPad ? 100 : 72, height: isPad ? 100 : 72).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var lockOverlayView: some View {
        VStack {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { isLocked = false }
                } label: {
                    Image(systemName: "lock.fill")
                        .font(.system(size: isPad ? 24 : 18, weight: .semibold))
                        .foregroundStyle(.white).padding(isPad ? 16 : 12)
                        .glassChrome(Circle(), enabled: playerLiquidGlass, off: .ultraThinMaterial)
                }
                .buttonStyle(.plain).padding(.leading, isPad ? 30 : 20).padding(.top, isPad ? 30 : 20)
                Spacer()
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var loadingDismissButton: some View {
        #if os(iOS)
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let uiInsets = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first?.safeAreaInsets ?? .zero
            let topPad: CGFloat = max(16, uiInsets.top + (isPad ? 16 : 8))
            let hSafe: CGFloat = isLandscape ? max(uiInsets.left, uiInsets.right) : 0
            let hPad: CGFloat = max(16, hSafe) + (isPad ? 30 : 20)
            VStack {
                HStack {
                    Button(action: castManager.isConnected ? exitCastMode : handleDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: isPad ? 24 : 18, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: isPad ? 56 : 44, height: isPad ? 56 : 44)
                            .glassChrome(Circle(), enabled: playerLiquidGlass, off: Color.white.opacity(0.25))
                            .shadow(color: .black.opacity(0.3), radius: 6)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, hPad).padding(.top, topPad)
                Spacer()
            }
        }
        .ignoresSafeArea().allowsHitTesting(!controlsEnabled || castManager.isConnected)
        .opacity(controlsEnabled && !castManager.isConnected ? 0 : 1)
        .animation(.easeOut(duration: 0.4), value: controlsEnabled)
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private var stallRetryOverlay: some View {
        ZStack {
            // contentShape so the dimmed backdrop swallows stray taps instead of
            // letting them fall through to the player layers underneath.
            Color.black.opacity(0.6).ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { }

            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.white.opacity(0.85))
                Text("Playback stalled")
                    .font(.headline).foregroundStyle(.white)
                Text("Couldn't keep buffering this stream.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                Button(action: manualStallRetry) {
                    Text("Erneut versuchen")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 28).padding(.vertical, 10)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                if availableStreams.contains(where: { $0.url != currentStream.url }) {
                    Menu {
                        ForEach(availableStreams.filter { $0.url != currentStream.url }) { stream in
                            Button(stream.title) {
                                showStallRetry = false
                                failedStreamURLs.removeAll()
                                automaticRefetchAttempts = 0
                                stallRecoveryAttempts = 0
                                switchQuality(stream)
                            }
                        }
                    } label: {
                        Text("Andere Quelle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(32)

            // Keep an escape hatch: while the retry modal is up the normal
            // tap-to-show-controls path is intentionally blocked, so the player's
            // dismiss button wouldn't otherwise be reachable.
            VStack {
                HStack {
                    Button(action: handleDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: isPad ? 24 : 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: isPad ? 56 : 44, height: isPad ? 56 : 44)
                            .glassChrome(Circle(), enabled: playerLiquidGlass, off: Color.white.opacity(0.25))
                            .shadow(color: .black.opacity(0.3), radius: 6)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                Spacer()
            }
            .padding(.horizontal, isPad ? 30 : 20)
            .padding(.top, isPad ? 30 : 20)
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private var loadingViewPlaceholder: some View {
        VStack(spacing: 20) {
            Image(systemName: "play.circle")
                .font(.system(size: 64)).foregroundStyle(.white.opacity(0.6))
                .opacity(loadingOpacity)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        loadingOpacity = 0.2
                    }
                }
            Text("Loading…").font(.subheadline).foregroundStyle(.white.opacity(0.5))
        }
    }

    // MARK: - Tracking

    private var isLastEpisodeNow: Bool {
        guard let ctx = currentContext else { return false }
        if let total = ctx.totalEpisodes { return ctx.episodeNumber >= total }
        if let avail = ctx.availableEpisodes { return ctx.episodeNumber >= avail }
        return false
    }

    /// Deletes the downloaded copy of the episode just finished, when the user has asked for
    /// that in Settings → Downloads.
    ///
    /// Runs on dismiss rather than at the watched threshold: that fires around 90% of the way
    /// through, while the file is still being played from disk, and pulling it out from under
    /// AVPlayer would end the episode the viewer is still watching. `didTrackEpisode` is the
    /// same signal that marked it watched, so this only ever removes something already counted.
    private func autoDeleteWatchedDownloadIfEnabled() {
        #if os(iOS)
        guard didTrackEpisode,
              UserDefaults.standard.bool(forKey: "autoDeleteWatched"),
              let ctx = currentContext else { return }
        guard let download = DownloadManager.shared.downloadItem(
                forEpisodeHref: ctx.episodeHref,
                aniListID: ctx.aniListID,
                moduleId: ctx.moduleId,
                mediaTitle: ctx.mediaTitle,
                episodeNumber: ctx.episodeNumber),
              download.state == .completed else { return }
        Logger.shared.log("[Downloads] Auto-deleting watched episode \(ctx.episodeNumber)", type: "Download")
        DownloadManager.shared.remove(download)
        #endif
    }

    private func trackAniListProgress() {
        guard let ctx = currentContext else {
            Logger.shared.log("[Rating] trackAniListProgress: currentContext nil — bail", type: "Debug")
            return
        }
        let context = MarkContext(
            aniListID: ctx.aniListID,
            malID: ctx.malID,
            moduleId: ctx.moduleId,
            mediaTitle: ctx.mediaTitle,
            imageUrl: ctx.imageUrl.isEmpty ? nil : ctx.imageUrl,
            totalEpisodes: ctx.totalEpisodes,
            availableEpisodes: nil,
            detailHref: ctx.detailHref,
            isAiring: ctx.isAiring
        )
        Task {
            await ContinueWatchingManager.shared.pushRemoteProgress(ep: ctx.episodeNumber, context: context)
        }
        let last = isLastEpisodeNow
        let totalStr = ctx.totalEpisodes.map(String.init) ?? "nil"
        let availStr = ctx.availableEpisodes.map(String.init) ?? "nil"
        let aniIDStr = ctx.aniListID.map(String.init) ?? "nil"
        let malIDStr = ctx.malID.map(String.init) ?? "nil"
        Logger.shared.log("[Rating] trackAniListProgress: ep=\(ctx.episodeNumber) total=\(totalStr) avail=\(availStr) aniListID=\(aniIDStr) malID=\(malIDStr) isLastEpisodeNow=\(last) onFinished=\(onFinished != nil)", type: "Debug")
        if last { completionBox.context = currentContext }
    }

    // MARK: - Player Actions

    /// Periodic backstop: persists progress at most once every 10s of playback so a
    /// hard crash or swipe-away loses at most ~10s. Works for both local and cast,
    /// since `currentTime` mirrors the active source's position.
    private func saveProgressIfDue() {
        guard duration > 0, abs(currentTime - lastSavedSeconds) >= 10 else { return }
        lastSavedSeconds = currentTime
        saveProgress()
    }

    /// Push an immediate progress sync when playback genuinely flips between playing and
    /// paused, from any source — the in-player button, Control Center / lock screen, or an
    /// audio interruption. Deduplicated against `lastReportedPaused` so repeated .paused
    /// callbacks and buffering/seek status flaps don't spam the server. Relies on `isPlaying`
    /// already reflecting the new state (the caller sets it first), since `saveProgress()`
    /// derives Jellyfin's `IsPaused` from it.
    private func reportPlaybackStateChange(paused: Bool) {
        guard lastReportedPaused != paused else { return }
        lastReportedPaused = paused
        saveProgress()
    }

    private func saveProgress() {
        guard let context = currentContext, duration > 0 else { return }
        // A dead item reports position 0 while `duration` is still the stale real value, so a
        // save triggered on the way out of a failure (or by the swap that follows one) wrote
        // watchedSeconds: 0 over a genuinely watched episode — the "came back and ep 207 shows
        // no progress" report. Someone scrubbing to the very start is rare and loses nothing;
        // silently discarding an hour of progress is not recoverable from inside the app.
        if PlaybackRouting.shouldDiscardPositionWrite(position: currentTime, lastSaved: lastSavedSeconds) {
            Logger.shared.log(
                "[Player] Refusing to save position 0 over \(lastSavedSeconds)s — player clock collapsed",
                type: "Player")
            return
        }
        // Derive the id from the live stream URL so progress follows a "Next Up" swap to the new
        // episode; fall back to the launch context for the first episode.
        if let jellyfinItemId = JellyfinPlaybackCoordinator.itemId(forStreamURL: currentStream.url)
            ?? context.jellyfinItemId {
            // Jellyfin is the source of truth for resume — report up, never write to local CW.
            JellyfinService.shared.reportProgress(itemId: jellyfinItemId,
                                                  positionSeconds: currentTime, isPaused: !isPlaying)
            return
        }
        let urlString = currentStream.url.absoluteString
        let referenceOnly = !isLocalPlayback && context.episodeHref != nil && context.detailHref != nil && context.moduleId != nil
        let episodeNumber = context.episodeNumber
        let existingId = ContinueWatchingManager.shared.items
            .first { ($0.streamUrl == urlString || (context.episodeHref != nil && $0.episodeHref == context.episodeHref)) && $0.episodeNumber == episodeNumber }?.id
        // If user selected a specific track from allSubtitles, persist it so it reloads on resume
        let effectiveSubtitle: String?
        let effectiveSubtitleHeaders: [String: String]?
        if let track = selectedSubtitleTrack {
            effectiveSubtitle = track.url.absoluteString
            effectiveSubtitleHeaders = track.headers.isEmpty ? nil : track.headers
        } else {
            effectiveSubtitle = currentStream.subtitle
            effectiveSubtitleHeaders = currentStream.subtitleHeaders.isEmpty ? nil : currentStream.subtitleHeaders
        }
        var item = ContinueWatchingItem(
            id: existingId ?? UUID(),
            mediaTitle: context.mediaTitle,
            episodeNumber: context.episodeNumber,
            episodeTitle: context.episodeTitle,
            imageUrl: context.imageUrl,
            streamUrl: referenceOnly ? "" : currentStream.url.absoluteString,
            headers: referenceOnly ? nil : currentStream.headers.isEmpty ? nil : currentStream.headers,
            subtitle: referenceOnly ? nil : effectiveSubtitle,
            subtitleHeaders: referenceOnly ? nil : effectiveSubtitleHeaders,
            allSubtitles: referenceOnly ? nil : subtitleTracks,
            streamTitle: currentStream.title,
            allStreams: !referenceOnly && availableStreams.count > 1 ? availableStreams.map {
                StoredStream(title: $0.title, url: $0.url.absoluteString, headers: $0.headers,
                             subtitle: $0.subtitle, subtitleHeaders: $0.subtitleHeaders.isEmpty ? nil : $0.subtitleHeaders)
            } : nil,
            aniListID: context.aniListID,
            malID: context.malID,
            moduleId: context.moduleId,
            detailHref: context.detailHref,
            episodeHref: context.episodeHref,
            watchedSeconds: currentTime,
            totalSeconds: duration,
            totalEpisodes: context.totalEpisodes,
            availableEpisodes: context.availableEpisodes,
            isAiring: context.isAiring,
            lastWatchedAt: .now,
            thumbnailUrl: context.thumbnailUrl
        )
        item.audioLanguage = currentStream.audioLanguage
        item.subtitleLanguage = currentStream.subtitleLanguage
        item.isHardsub = currentStream.isHardsub
        if referenceOnly {
            item.sourceReferenceOnly = true
            item.sourceSeason = context.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) }
            item.sourceEpisode = context.episodeHref.flatMap { ModuleSeasonRouting.episodeNumber(for: $0) }
        }
        if context.isLocalPlayback {
            // Resume from our own persistent copy, not the transient picker URL.
            item.localImportName = LocalPlaybackCoordinator.shared.importName(for: currentStream.url)
            let subtitleURL = selectedSubtitleTrack?.url ?? currentStream.allSubtitles?.first?.url
            item.localSubtitleImportName = subtitleURL.flatMap { LocalPlaybackCoordinator.shared.importName(for: $0) }
        }
        ContinueWatchingManager.shared.save(item)
    }

    private func handleDismiss() {
        if let customDismiss { customDismiss() } else { dismiss() }
    }

    private func exitCastMode() {
        // Just end the session; the `castManager.isConnected` observer handles
        // stopping the proxy and resuming the local player at the TV's position,
        // so every disconnect path goes through the same code.
        castManager.disconnect()
    }

    /// - Parameter startTime: where the receiver should begin. Passed explicitly rather than
    ///   read inside the task: this suspends on the proxy starting, and a cast-position update
    ///   for the *previous* media can land during that await and move `currentTime` — which
    ///   would start a freshly-swapped episode at the old episode's timestamp.
    private func castCurrentMedia(startTime: Double? = nil) {
        let requestedStart = startTime ?? currentTime
        Task {
            // Keep app alive when screen locks while casting. AVPlayer is paused
            // during cast so the audio session needs explicit reactivation.
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif

            let subtitleURL = currentStream.subtitle.flatMap { URL(string: $0) }
            let castURL: URL
            if !currentStream.headers.isEmpty {
                #if os(iOS)
                await CastProxyServer.shared.startAndWait(headers: currentStream.headers, reason: "cast")
                castURL = CastProxyServer.shared.proxyURL(for: currentStream.url) ?? currentStream.url
                #else
                castURL = currentStream.url
                #endif
                Logger.shared.log("[Cast] proxy URL: \(Logger.redact(castURL))", type: "Stream")
            } else {
                castURL = currentStream.url
            }
            CastManager.shared.castMedia(
                url: castURL,
                title: currentContext?.mediaTitle ?? currentStream.title,
                posterUrl: currentContext?.imageUrl,
                subtitleURL: subtitleURL,
                startTime: requestedStart
            )
        }
    }

    /// Whether an AirPlay receiver currently owns the output route. Read from the audio
    /// session rather than `AVPlayer.isExternalPlaybackActive` deliberately: the swap below
    /// builds a new player, and a fresh instance reports `false` until it re-attaches — so
    /// keying off the player would immediately undo the swap and oscillate.
    #if os(iOS)
    static var isAirPlayRouteActive: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }
    #endif

    /// Re-routes playback when an AirPlay receiver takes over, or hands it back when it stops.
    ///
    /// THE BUG: AirPlay *video* doesn't send frames to the Apple TV — it hands over the
    /// asset's URL and the receiver fetches it itself. The `AVURLAssetHTTPHeaderFieldsKey`
    /// headers a scraped stream needs don't travel with that handoff, so the Apple TV's
    /// request came back 403 and the user got a black TV with no explanation. Routing those
    /// streams through `CastProxyServer` — already on the LAN, already injecting the headers
    /// for Chromecast — makes the receiver's own fetch authenticate.
    @MainActor
    private func handleExternalPlaybackChange(_ isActive: Bool) {
        #if os(iOS)
        // The rebuild below changes the route itself, which re-fires this notification.
        guard !isSwappingAirPlayRoute else { return }
        // While casting the local player is deliberately parked and the TV is fed by the
        // Chromecast path. Rebuilding it here would start a second, audible playback.
        guard !castManager.isConnected else { return }

        let needsProxy = AirPlayRouting.needsProxy(
            url: currentStream.url,
            headers: currentStream.headers,
            isAirPlayActive: isActive
        )
        guard AirPlayRouting.shouldRebuild(currentlyProxied: airPlayProxyURL != nil,
                                           needsProxy: needsProxy) else { return }

        isSwappingAirPlayRoute = true
        Task { @MainActor in
            defer { isSwappingAirPlayRoute = false }

            let resumeAt = currentTime
            if needsProxy {
                await CastProxyServer.shared.startAndWait(headers: currentStream.headers, reason: "airplay")
                guard let proxied = CastProxyServer.shared.proxyURL(for: currentStream.url) else {
                    // No usable LAN address (no Wi-Fi) — the receiver could not have reached
                    // us anyway. Leave the direct URL in place rather than break local playback.
                    CastProxyServer.shared.stop(reason: "airplay")
                    Logger.shared.log("[AirPlay] No LAN address; keeping direct URL", type: "Error")
                    return
                }
                Logger.shared.log("[AirPlay] Routing through proxy: \(Logger.redact(proxied))", type: "Stream")
                airPlayProxyURL = proxied
            } else {
                Logger.shared.log("[AirPlay] Ended; restoring direct URL", type: "Stream")
                airPlayProxyURL = nil
                CastProxyServer.shared.stop(reason: "airplay")
            }

            // Same clean-slate path the stall recovery uses: seed the resume position and
            // rebuild, so the swap lands back exactly where the user was.
            currentContext?.resumeFrom = resumeAt
            didSeekToResume = false
            player?.pause()
            setupPlayer()
        }
        #endif
    }

    private func togglePlayPause() {
        // Resolve the intent from the state the user was looking at, once. The old code
        // re-read the player inside the handler, which is only correct if the handler runs
        // exactly once — and duplicate Control Center registrations meant it didn't, so the
        // first call paused and the second immediately played again.
        let intent = PlaybackRouting.toggleIntent(isPlaying: isPlaying)
        switch PlaybackRouting.target(isCasting: castManager.isConnected, hasLocalPlayer: player != nil) {
        case .cast:
            switch intent {
            case .pause: castManager.pause()
            case .play:  castManager.play()
            }
            // Mirror it locally right away: the receiver's own status lands a beat later, and
            // until it does Control Center would keep advertising the state we just left.
            isPlaying = (intent == .play)
            if let p = player { updateNowPlaying(player: p) }
            setControlsVisible(true)
            scheduleHide()
            return
        case .none:
            return
        case .local:
            break
        }
        guard let player else { return }
        if intent == .pause {
            player.pause()
            isPlaying = false
        } else {
            #if os(iOS)
            // A deliberate tap on play is our cue to (re)claim audio focus: if another app took
            // the session while we sat paused (e.g. across a background), the session is inactive
            // and player.rate alone would wedge in .waitingToPlayAtSpecifiedRate — no audio, no
            // advance. Reactivating here is correct precisely because the user asked to play.
            try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            #endif
            player.rate = Float(playbackSpeed)
            isPlaying = true
        }
        // Report the new play/pause state *after* `isPlaying` flips, so the Jellyfin
        // progress report's `IsPaused` reflects the state we just entered — previously this
        // read the stale flag and always told the server "playing", so paused sessions kept
        // advancing. The dedup means the `rateObserver` callback this pause/resume triggers
        // won't double-report.
        reportPlaybackStateChange(paused: !isPlaying)
        // `player` is the non-optional shadow from the guard above.
        updateNowPlaying(player: player)
        setControlsVisible(true)
        scheduleHide()
    }

    private func requestUpcomingPreviewIfNeeded() {
        guard onWatchNext != nil, duration.isFinite, duration > 0,
              duration - currentTime <= 120,
              let context = currentContext else { return }
        let next = context.episodeNumber + 1
        guard previewEpisodeRequested != next else { return }
        let id = context.aniListID ?? context.malID
        guard let id else { return }
        previewEpisodeRequested = next
        let provider: ProviderType = context.aniListID == nil ? .mal : .anilist
        nextPreviewTask?.cancel()
        nextPreviewTask = Task { @MainActor in
            let info = await TVDBMappingService.shared.getEpisode(
                for: id, episodeNumber: next, provider: provider)
            guard !Task.isCancelled, currentContext?.episodeNumber == next - 1 else { return }
            upcomingEpisodeThumbnail = info?.thumbnail
            upcomingEpisodeTitle = info?.title
        }
    }

    private var showNextEpisodePrompt: Bool {
        let hasNext = onWatchNext != nil || onSequelNeeded != nil
        return hasNext && (showControls || PlayerChapterTiming.shouldOfferNext(
            at: currentTime, duration: duration, segments: skipSegments,
            hasNext: hasNext
        ))
    }

    private func episodeActionsBottomPadding(in geometry: GeometryProxy) -> CGFloat {
        guard skip85ButtonFrame != .zero else { return min(116, geometry.size.height * 0.62) }
        let buttonTop = skip85ButtonFrame.minY - geometry.frame(in: .global).minY
        return min(max(geometry.size.height - buttonTop + 10, 52), max(52, geometry.size.height * 0.62))
    }

    /// Request time markers after AVPlayer reports the real length of this cut.
    /// Cancel and reject stale replies when changing episode or stream URL.
    private func requestSkipMetadataIfNeeded() {
        guard !didRequestSkipSegments, skipLookupAttempts < 2,
              nextSkipLookupAt.map({ Date() >= $0 }) ?? true,
              let ctx = currentContext,
              ctx.aniListID != nil || ctx.malID != nil || SourceAnimeSkipIdentity.canResolve(ctx),
              let item = player?.currentItem, item.status == .readyToPlay else { return }

        // A hoster swap can leave the previous episode's duration in SwiftUI until
        // AVPlayer publishes the replacement item's duration. Using the stale value
        // rejects perfectly valid AniSkip runtime matches and hides both buttons.
        let actualDuration = item.duration.seconds
        guard actualDuration.isFinite, actualDuration > 60, actualDuration <= 14_400 else { return }

        didRequestSkipSegments = true
        skipLookupAttempts += 1
        let retryIncomplete = skipLookupAttempts > 1
        let ep = ctx.episodeNumber
        var aniListID = ctx.aniListID
        let initialMalID = ctx.malID ?? aniListID.flatMap {
            IDMappingService.shared.cachedMalId(forAnilistId: $0)
        }
        let streamURL = currentStream.url

        skipFetchTask = Task { @MainActor in
            // Recover a missing MAL mapping so AniSkip can deliver verified
            // opening/ending times. Older module contexts often carry only AniList ID.
            var malID = initialMalID
            var firstLookupEpisode = ep
            if aniListID == nil, malID == nil,
               let identity = await SourceAnimeSkipIdentity.shared.resolve(ctx) {
                aniListID = identity.aniListID
                malID = identity.malID
                // Source episodes are franchise-global; resolve the season before
                // querying AniSkip, whose episode numbers restart for each entry.
                let sourceGlobal = await SourceAnimeSkipIdentity.shared.globalEpisode(ctx)
                if let sourceGlobal, let mapped = await SeasonChainMapper.shared.resolve(
                    globalEpisode: sourceGlobal, anchorAniListID: aniListID, anchorMALID: malID) {
                    aniListID = mapped.aniListID ?? aniListID
                    malID = mapped.malID ?? aniListID.flatMap {
                        IDMappingService.shared.cachedMalId(forAnilistId: $0)
                    }
                    firstLookupEpisode = mapped.relativeEpisode
                } else if (ctx.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? 1) > 1 {
                    // Never apply the first season's intro to an unmapped sequel.
                    guard !Task.isCancelled, player?.currentItem === item,
                          currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }
                    didRequestSkipSegments = false
                    nextSkipLookupAt = Date().addingTimeInterval(18)
                    return
                }
            }
            if malID == nil, let aniListID {
                malID = await IDMappingService.shared.malId(forAnilistId: aniListID)
            }
            guard !Task.isCancelled, player?.currentItem === item,
                  currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }

            if let malID, malID > 0 {
                let fast = await SkipTimestampsService.shared.fetchFastSegments(
                    malID: malID, episode: firstLookupEpisode, playbackDuration: actualDuration,
                    refreshIncomplete: retryIncomplete)
                guard !Task.isCancelled, player?.currentItem === item,
                      currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }
                if let fast {
                    skipSegments = fast
                    if fast.intro != nil && fast.credits != nil { return }
                }
            }

            // Modules such as AniWorld may expose a whole franchise as episodes
            // 1...75, while AniSkip indexes each TV season as episodes 1...25.
            // Existing SeasonChainMapper already resolves that difference for
            // tracking, but skip metadata previously never used it. Only attempt
            // the slower season mapping after the instant raw lookup was
            // incomplete. Never change the actual playback/progress episode.
            var lookupEpisode = firstLookupEpisode
            if firstLookupEpisode == ep, ep > 1, let mapped = await SeasonChainMapper.shared.resolve(
                globalEpisode: ep, anchorAniListID: aniListID, anchorMALID: malID
            ) {
                guard !Task.isCancelled, player?.currentItem === item,
                      currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }
                let mappedMAL = mapped.malID ?? mapped.aniListID.flatMap {
                    IDMappingService.shared.cachedMalId(forAnilistId: $0)
                }
                let hasDifferentLookup = mapped.relativeEpisode != ep
                    || (mappedMAL != nil && mappedMAL != malID)
                if mapped.relativeEpisode > 0, hasDifferentLookup {
                    lookupEpisode = mapped.relativeEpisode
                    aniListID = mapped.aniListID ?? aniListID
                    malID = mappedMAL ?? malID
                    if let mappedMAL = mappedMAL, mappedMAL > 0 {
                        let seasonSegments = await SkipTimestampsService.shared.fetchFastSegments(
                            malID: mappedMAL, episode: lookupEpisode,
                            playbackDuration: actualDuration, refreshIncomplete: retryIncomplete
                        )
                        guard !Task.isCancelled, player?.currentItem === item,
                              currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }
                        if let seasonSegments {
                            skipSegments = seasonSegments
                            if seasonSegments.intro != nil && seasonSegments.credits != nil {
                                return
                            }
                        }
                    }
                    Logger.shared.log(
                        "[Skip] Season-aware lookup: episode \(ep) -> \(lookupEpisode), MAL \(malID.map(String.init) ?? "nil")",
                        type: "Player"
                    )
                }
            }

            // MAL-only saved progress (including legacy Continue Watching entries)
            // can fetch AniSkip directly. Resolve the reverse mapping only if we
            // still need fallback metadata; never make fast AniSkip await it.
            if aniListID == nil, let malID {
                aniListID = await IDMappingService.shared.anilistId(forMALId: malID)
            }
            guard !Task.isCancelled, player?.currentItem === item,
                  currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }

            // Fallback remains manually skippable unless independently verified;
            // no guessed automatic seeks or early auto-next transitions.
            if let aniListID {
                let result = await SkipTimestampsService.shared.fetchSegments(
                    aniListID: aniListID, episodeNumber: lookupEpisode, malID: malID,
                    playbackDuration: actualDuration, refreshIncomplete: retryIncomplete)
                guard !Task.isCancelled, player?.currentItem === item,
                      currentContext?.episodeNumber == ep, currentStream.url == streamURL else { return }
                if let result { skipSegments = result }
            }

            if PlayerChapterTiming.shouldRetryMissingChapters(skipSegments, attempts: skipLookupAttempts) {
                // One bounded refresh while the viewer watches. A temporary API
                // outage or incomplete ending result no longer lasts the whole episode.
                nextSkipLookupAt = Date().addingTimeInterval(18)
                didRequestSkipSegments = false
            }
        }
    }

    private func skipToSegmentEnd() {
        guard let type = activeSkipSegment,
              let seg = skipSegments?.segment(for: type) else { return }
        skippedSegments.insert(type)
        activeSkipSegment = nil
        // Match the automatic skip's keyframe tolerance: frame-exact HLS
        // seeks can wedge on CDNs even though the clip boundary is correct.
        let tolerance = CMTime(seconds: 0.3, preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: seg.endMs / 1000, preferredTimescale: 600),
                     toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    private func skip(by seconds: Double) {
        if castManager.isConnected {
            castManager.skip(by: seconds)
            scheduleHide()
            return
        }
        guard let player, duration > 0 else { return }
        let newTime = min(max(currentTime + seconds, 0), duration)
        currentTime = newTime
        isScrubbing = true
        player.seek(to: CMTime(seconds: newTime, preferredTimescale: 600))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            endSeekWindow()
        }
    }

    private func seekTo(_ time: Double) {
        if castManager.isConnected {
            castManager.seek(to: time)
            if isPlaying { scheduleHide() }
            return
        }
        isScrubbing = true
        currentTime = time
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            endSeekWindow()
        }
        if isPlaying { scheduleHide() }
    }

    /// Closes the post-seek scrubbing window, re-arming stall recovery if the seek left the
    /// player waiting on the network.
    ///
    /// `startStallWatchdog()` refuses to arm while `isScrubbing` is set, and a seek into an
    /// unbuffered region drives `timeControlStatus` to `.waitingToPlayAtSpecifiedRate` well
    /// within that window — so the arm request the rate observer makes is dropped on the floor.
    /// The player then *stays* in `.waiting`, which emits no further KVO, so nothing ever
    /// re-triggers recovery: playback hangs at the new position until the user seeks again by
    /// hand. Re-checking here is the only point where the window is known to be closing.
    private func endSeekWindow() {
        isScrubbing = false
        guard player?.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        Logger.shared.log("[StallRecovery] Seek left player waiting — arming watchdog", type: "Player")
        startStallWatchdog()
    }

    private func beginScrubbing() {
        player?.automaticallyWaitsToMinimizeStalling = false
    }

    private func endScrubbing() {
        isChasing = false
        // Restore whatever this source should be using — not unconditionally true, which
        // silently re-armed network buffering on a local file after the first scrub.
        player?.automaticallyWaitsToMinimizeStalling = !isLocalPlayback
    }

    private func seekSmoothly(to time: Double) {
        chaseTime = time
        guard !isChasing else { return }
        isChasing = true
        seekChase()
    }

    private func seekChase() {
        guard let player else { isChasing = false; return }
        let target = chaseTime
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [self] _ in
            if chaseTime != target {
                seekChase()
            } else {
                isChasing = false
            }
        }
    }

    /// Single entry point for toggling the controls overlay so appear/disappear always
    /// use the matching curve (fast-in / gentle-out) regardless of which gesture drove it.
    private func setControlsVisible(_ visible: Bool) {
        withAnimation(visible ? .playerControlsIn : .playerControlsOut) {
            showControls = visible
        }
    }

    private func toggleControls() {
        // A tap on the video means no menu is open (an open menu would swallow the tap), so
        // clear the pin here too — a self-heal in case the didBecomeKey close signal was missed.
        overlayActive = false
        setControlsVisible(!showControls)
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard isPlaying, !overlayActive else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, !overlayActive else { return }
            setControlsVisible(false)
        }
    }

    /// Suspends until the player has its first frame ready (`videoReady`) or a safety timeout
    /// elapses, so optional metadata work doesn't compete with actual video decoding.
    /// A deadline never marks a frame as displayed: callers must check `videoReady`
    /// after this returns. Failed URLs are handled by the retry overlay.
    @MainActor
    private func waitForVideoReady(timeout: TimeInterval = 12) async {
        guard !videoReady else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while !videoReady && Date() < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
        }
    }

    @MainActor
    private func armFirstFrameWatchdog(for item: AVPlayerItem) {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, !videoReady,
                  player?.currentItem === item else { return }
            Logger.shared.log("[Player] No rendered first frame: offering retry", type: "Error")
            isBuffering = false
            showStallRetry = true
        }
    }

    private func setupPlayer() {
        if let obs = timeObserver { player?.removeTimeObserver(obs); timeObserver = nil }
        rateObserver?.invalidate(); rateObserver = nil
        audioGroup = nil
        #if os(iOS)
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        videoReady = false
        // Take audio focus now that a player is actually opening. This is what
        // interrupts system music — deliberately deferred from app launch.
        try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
        #endif

        if !currentStream.url.isFileURL, HostBlocklist.shared.isBlocked(currentStream.url) {
            Logger.shared.log("[Player] Refusing blocked host: \(currentStream.url.host ?? "?")", type: "Error")
            // Leaving `player` nil here parks the user on the "Loading…" placeholder forever with
            // no explanation and no way out but the close button. Surface the failure instead.
            surfaceUnrecoverablePlayback()
            return
        }

        // While AirPlay is driving the TV, a header-authenticated stream is played from the
        // LAN proxy instead: the Apple TV fetches the URL itself and AVURLAsset's headers
        // don't travel with the handoff, so the direct URL 403s to a black screen there.
        let asset: AVURLAsset
        if let proxied = airPlayProxyURL {
            asset = AVURLAsset(url: proxied)
        } else if currentStream.url.isFileURL {
            asset = AVURLAsset(url: currentStream.url)
        } else if !currentStream.headers.isEmpty {
            let opts: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": currentStream.headers]
            asset = AVURLAsset(url: currentStream.url, options: opts)
        } else {
            asset = AVURLAsset(url: currentStream.url)
        }
        startupBitrateTask?.cancel()
        let item = AVPlayerItem(asset: asset)
        // Begin automatic HLS conservatively. Expensive renditions can delay
        // first frame significantly on mobile networks; once playback has been
        // stable the bitrate cap is removed for normal AVPlayer adaptation.
        if preferredQuality == "auto", !isLocalPlayback,
           currentStream.url.pathExtension.lowercased() == "m3u8" {
            item.preferredPeakBitRate = 2_000_000
        }
        item.preferredForwardBufferDuration = 0 // Automatic: let AVPlayer size the buffer adaptively (YouTube-style ABR). A fixed value fights stall-minimization and prolongs stalls on flaky CDNs.
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true // Continue buffering when paused
        
        observeItemStatus(item)

        Task {
            guard let group = try? await asset.loadMediaSelectionGroup(for: .audible) else { return }
            await MainActor.run {
                audioGroup = group
                applyRememberedAudio(to: item, group: group, subtitle: currentStream.subtitle != nil)
            }
        }
        let p = AVPlayer(playerItem: item)
        // Stall-minimisation is for streams: it holds playback until AVPlayer has built a
        // network-sized buffer. A downloaded episode is already on disk (or a hop away over
        // loopback), so applying it there is what produced "buffering even after download".
        p.automaticallyWaitsToMinimizeStalling = !isLocalPlayback
        p.volume = volume
        #if os(iOS)
        p.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        p.rate = Float(playbackSpeed)
        p.play() // Ensure player starts
        isPlaying = true
        player = p
        if item.preferredPeakBitRate == 2_000_000 {
            startupBitrateTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, player?.currentItem === item,
                      p.timeControlStatus == .playing, !isBuffering,
                      selectedQualityBandwidth == nil, preferredQuality == "auto",
                      !stallQualityReduced else { return }
                item.preferredPeakBitRate = 0
                Logger.shared.log("[ABR] Stable playback: restore automatic quality", type: "Player")
            }
        }
        bufferProgress = 0
        hlsQualities = []
        selectedQualityBandwidth = nil
        stallQualityReduced = false
        let qualityURL = currentStream.url
        let qualityHeaders = currentStream.headers
        Task {
            // The quality-menu manifest is optional metadata. Do not compete with the
            // actual video segments for bandwidth before the first displayed frame.
            await waitForVideoReady()
            guard !Task.isCancelled, videoReady else { return }
            let qualities = await HLSQualityParser.parse(url: qualityURL, headers: qualityHeaders)
            await MainActor.run {
                guard player?.currentItem === item, currentStream.url == qualityURL else { return }
                hlsQualities = qualities
                applyPreferredQuality()
            }
        }

        rateObserver = p.observe(\.timeControlStatus, options: [.new]) { player, _ in
            DispatchQueue.main.async {
                let status = player.timeControlStatus
                isPlaying = status != .paused
                isBuffering = status == .waitingToPlayAtSpecifiedRate
                #if os(iOS)
                // AVPlayer.timeControlStatus == .playing does not prove that
                // any picture is visible. The layer's first-frame event does.
                #endif
                switch status {
                case .waitingToPlayAtSpecifiedRate:
                    // A stall: AVPlayer is waiting on the network. It never escalates to
                    // .failed, so without a watchdog it can wait forever. Arm recovery.
                    // Not a user pause, so it doesn't touch the reported play/pause state.
                    startStallWatchdog()
                case .playing:
                    // Playback resumed — clear any in-flight watchdog and reset the budget
                    // so each independent stall gets a fresh escalation.
                    // A momentary 720p recovery must not reset the failure
                    // budget and immediately trigger another 480p->720p loop.
                    cancelStallWatchdog(resetAttempts: false)
                    // Sync the resume to the server for pauses that bypass togglePlayPause
                    // (Control Center, lock screen, interruption end). Skip while scrubbing
                    // (transient) and while casting (the local player is intentionally paused
                    // even as the TV plays — cast has its own progress sync).
                    if !isScrubbing && !castManager.isConnected { reportPlaybackStateChange(paused: false) }
                case .paused:
                    cancelStallWatchdog(resetAttempts: false)
                    // Same for pauses triggered outside the in-player button.
                    if !isScrubbing && !castManager.isConnected { reportPlaybackStateChange(paused: true) }
                @unknown default:
                    break
                }
            }
        }

        // Never hide the skeleton on a timer: an expired URL would produce
        // the reported black 0:00 screen. Offer explicit recovery instead.
        armFirstFrameWatchdog(for: item)


        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak p] time in
            guard !isScrubbing else { return }
            currentTime = time.seconds
            if let d = p?.currentItem?.duration, d.isNumeric { duration = d.seconds }
            if let item = p?.currentItem, rejectTruncatedEpisodeIfNeeded(item) { return }
            if duration > 0, let ranges = p?.currentItem?.loadedTimeRanges {
                let maxLoaded = ranges.compactMap { $0.timeRangeValue }
                    .map { $0.start.seconds + $0.duration.seconds }
                    .max() ?? 0
                bufferProgress = min(maxLoaded / duration, 1)
            }
            saveProgressIfDue()
            if videoReady, isPlaying, currentTime >= 2, audioGroup?.options.isEmpty == false {
                CatalogAvailabilityStore.shared.recordPlayback(context: currentContext)
            }
            if duration > 0 {
                let progress = currentTime / duration
                if progress >= watchedPercentage / 100.0 && !didTrackEpisode {
                    didTrackEpisode = true
                    trackAniListProgress()
                }
                if PlayerNextEpisodePrefetch.shouldStart(
                        progress: progress,
                        threshold: watchedPercentage / 100.0,
                        hasLoader: onWatchNext != nil,
                        alreadyStarted: didPrefetchNext,
                        remainingSeconds: duration - currentTime,
                        creditsStart: skipSegments?.autoNextCredits == true
                            ? skipSegments?.credits?.startMs.map { $0 / 1_000 } : nil,
                        currentTime: currentTime) {
                    didPrefetchNext = true
                    startPrefetchNext()
                }
            }
            if let resumeFrom = currentContext?.resumeFrom, !didSeekToResume, duration > 0 {
                didSeekToResume = true
                pendingResumeTarget = resumeFrom
                // Seed the last-saved marker with where we're resuming to. It otherwise stays
                // at 0 until ten seconds of playback have elapsed, and a stream that dies
                // inside that window would slip past the collapsed-clock guard in
                // `saveProgress()` and write 0 over the position we just resumed from.
                lastSavedSeconds = resumeFrom
                Logger.shared.log("[Player] Resuming from \(resumeFrom)s", type: "Debug")
                // Efficient (tolerant) seek: snaps to a nearby keyframe instead of forcing an
                // exact frame. A zero-tolerance seek to a deep position on an HLS stream has to
                // decode forward from the segment keyframe and frequently wedges in
                // .waitingToPlayAtSpecifiedRate — the "won't stop buffering on resume" symptom.
                p?.seek(to: CMTime(seconds: resumeFrom, preferredTimescale: 600)) { _ in
                    // A completed resume seek is not a rendered frame.
                    // AVPlayerLayer.isReadyForDisplay ends the loading UI.
                }
            }
            // Resume landed — stop steering nudges toward the (now reached) resume target.
            if let target = pendingResumeTarget, currentTime >= target - 3 {
                pendingResumeTarget = nil
            }
            requestSkipMetadataIfNeeded()
            requestUpcomingPreviewIfNeeded()
            if let segments = skipSegments {
                let newActive = PlayerChapterTiming.activeSegment(
                    at: currentTime, segments: segments)
                if let type = newActive,
                   autoSkipSegments && PlayerChapterTiming.shouldAutoSkip(type, segments: segments),
                   !skippedSegments.contains(type), let seg = segments.segment(for: type) {
                    skippedSegments.insert(type)
                    activeSkipSegment = nil
                    p?.seek(to: CMTime(seconds: seg.endMs / 1000, preferredTimescale: 600),
                            toleranceBefore: CMTime(seconds: 0.3, preferredTimescale: 600),
                            toleranceAfter: CMTime(seconds: 0.3, preferredTimescale: 600))
                } else {
                    // Let the user see Skip Intro again after rewinding,
                    // even when an automatic skip already happened once.
                    activeSkipSegment = newActive
                }
                // Advance as soon as the verified credits start. Auto Next means
                // post-credit scenes are intentionally skipped.
                if autoNextEpisode && onWatchNext != nil && isPlaying &&
                   !isLoadingNextEpisode && !didAdvanceAfterCredits &&
                   (lastCreditsAdvanceAttempt.map {
                       Date().timeIntervalSince($0) >= 12
                   } ?? true),
                   PlayerChapterTiming.shouldAdvanceAtCreditsStart(
                        at: currentTime, duration: duration, segments: segments) {
                    didAdvanceAfterCredits = true
                    lastCreditsAdvanceAttempt = Date()
                    let originalEpisode = currentContext?.episodeNumber
                    autoAdvanceTask = Task { @MainActor in
                        await loadAndAdvance()
                        if currentContext?.episodeNumber == originalEpisode {
                            // The provider returned no new stream: allow another
                            // attempt in 12 seconds instead of giving up forever.
                            didAdvanceAfterCredits = false
                        }
                    }
                }
            }
            if let p { updateNowPlaying(player: p) }
        }

        setupPlaybackEndObserver(for: item)

        skipFetchTask?.cancel()
        skipFetchTask = nil
        didRequestSkipSegments = false
        skipLookupAttempts = 0
        nextEpisodeUnavailable = false
        nextSkipLookupAt = nil
        didAdvanceAfterCredits = false
        lastCreditsAdvanceAttempt = nil
        nextPreviewTask?.cancel()
        nextPreviewTask = nil
        previewEpisodeRequested = nil
        upcomingEpisodeThumbnail = nil
        upcomingEpisodeTitle = nil
        skipSegments = nil
        activeSkipSegment = nil
        skippedSegments = []

        scheduleHide()
        #if os(iOS)
        setupRemoteCommands()
        #endif
    }

    private func loadTVDBTitle() {
        guard let ep = currentContext?.episodeNumber else { return }
        let aniListID = currentContext?.aniListID
        let malID = currentContext?.malID
        if let aniListID {
            tvdbEpisodeTitle = TVDBMappingService.shared.getCachedEpisode(for: aniListID, episodeNumber: ep)?.title
        }
        guard tvdbEpisodeTitle == nil else { return }
        guard aniListID != nil || malID != nil else { return }
        Task {
            if let aniListID {
                // Try Anira per-episode first for accurate title
                let aniraEp = await TVDBMappingService.shared.fetchAniraEpisode(id: aniListID, episodeNumber: ep)
                if let title = aniraEp?.title, !title.isEmpty {
                    await MainActor.run { tvdbEpisodeTitle = title }
                    return
                }
                // Fall back to TVDB / bulk episode list
                let eps = await TVDBMappingService.shared.getEpisodes(for: aniListID)
                await MainActor.run {
                    tvdbEpisodeTitle = eps.first(where: { $0.episode == ep })?.title
                }
            } else if let malID {
                let eps = await TVDBMappingService.shared.getEpisodes(for: malID, provider: .mal)
                await MainActor.run {
                    tvdbEpisodeTitle = eps.first(where: { $0.episode == ep })?.title
                }
            }
        }
    }

    private func loadSubtitles() {
        if currentStream.subtitleLanguage != nil, !currentStream.isHardsub {
            subtitleSettings.enabled = true
        }
        if let track = selectedSubtitleTrack {
            Task {
                do {
                    subtitleCues = try await VTTSubtitlesLoader.load(from: track.url.absoluteString, headers: track.headers)
                } catch {
                    Logger.shared.log("[Subtitles] Failed to load track '\(track.title)': \(error)", type: "Error")
                }
            }
            return
        }
        if let urlString = currentStream.subtitle, !urlString.isEmpty {
            // If this URL matches a known track, restore the selection so the menu
            // shows the correct active state and saveProgress preserves it on dismiss.
            if let matched = subtitleTracks?.first(where: { $0.url.absoluteString == urlString }) {
                selectedSubtitleTrack = matched
                return
            }
            Task {
                do {
                    subtitleCues = try await VTTSubtitlesLoader.load(from: urlString, headers: currentStream.subtitleHeaders)
                } catch {
                    Logger.shared.log("[Subtitles] Failed to load default: \(error)", type: "Error")
                }
            }
            return
        }
        // No subtitle field — auto-load first allSubtitles track and remember it so saveProgress picks it up
        if let first = subtitleTracks?.first {
            selectedSubtitleTrack = first
            Task {
                do {
                    subtitleCues = try await VTTSubtitlesLoader.load(from: first.url.absoluteString, headers: first.headers)
                } catch {
                    Logger.shared.log("[Subtitles] Failed to load first track: \(error)", type: "Error")
                }
            }
        }
    }

    #if os(iOS)
    /// Wires the lock screen / Control Center transport controls.
    ///
    /// The handlers deliberately call the same functions the on-screen buttons do rather than
    /// poking the `AVPlayer`. Driving the player directly (as this used to) skipped everything
    /// those functions are responsible for: routing the command to the Chromecast when one is
    /// connected, reactivating an audio session another app had taken, preserving the user's
    /// playback speed instead of resetting it to 1.0, and reporting the new state upstream.
    ///
    /// Registration itself is idempotent — see `RemoteCommandCoordinator`, which exists
    /// because this ran on every `setupPlayer()` and used to stack a fresh set of handlers
    /// each time, leaving the toggle to cancel itself out.
    private func setupRemoteCommands() {
        remoteCommands.register(
            skipInterval: Double(skipShort),
            play: { if !isPlaying { togglePlayPause() } },
            pause: { if isPlaying { togglePlayPause() } },
            toggle: { togglePlayPause() },
            seek: { position in seekTo(position) },
            skip: { delta in skip(by: delta) }
        )
    }
    #endif

    private func updateNowPlaying(player p: AVPlayer) {
        let mediaTitle = currentContext?.mediaTitle ?? currentStream.title
        let epNumber = currentContext?.sourceEpisodeNumber
        let epTitle = tvdbEpisodeTitle ?? currentContext?.episodeTitle
        let subtitleString: String
        if let n = epNumber {
            if let t = epTitle { subtitleString = "Episode \(n) - \(t)" }
            else { subtitleString = "Episode \(n)" }
        } else {
            subtitleString = epTitle ?? ""
        }

        let target = PlaybackRouting.target(isCasting: castManager.isConnected, hasLocalPlayer: true)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: mediaTitle,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: PlaybackRouting.nowPlayingElapsed(
                target: target,
                castPosition: castManager.currentPosition,
                localPosition: p.currentTime().seconds
            ),
            MPNowPlayingInfoPropertyPlaybackRate: PlaybackRouting.nowPlayingRate(
                target: target,
                isPlaying: isPlaying,
                playbackSpeed: playbackSpeed
            )
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if !subtitleString.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = subtitleString
            info[MPMediaItemPropertyArtist] = subtitleString
        }

        let artworkUrl = currentContext?.thumbnailUrl ?? currentContext?.imageUrl
        if let key = artworkUrl, let cached = artworkCache[key] {
            info[MPMediaItemPropertyArtwork] = cached
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        if let urlStr = artworkUrl, artworkCache[urlStr] == nil, let url = URL(string: urlStr) {
            Task { @MainActor in
                guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
                #if os(iOS) || os(tvOS)
                guard let image = UIImage(data: data) else { return }
                #else
                guard let image = NSImage(data: data) else { return }
                #endif
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                artworkCache[urlStr] = artwork
                if let p = player { updateNowPlaying(player: p) }
            }
        }
    }

    private func tearDownNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(iOS)
        remoteCommands.unregister()
        #endif
    }

    /// Watches `item.status` so a stream that dies is re-extracted instead of leaving the user on
    /// a spinner. Must be re-attached for every item the player takes on — `setupPlayer` for the
    /// launch item, `swapStream` for episode advances, quality switches and refetch recoveries.
    ///
    /// Plain KVO (`.initial` + `.new`) rather than `publisher(for:).values`: AsyncPublisher buffers
    /// a single element and drops whatever the consumer hasn't demanded yet, so the fast
    /// `.unknown` -> `.failed` transition an expired CDN URL produces (within a few hundred ms of
    /// the item being created) was routinely dropped before the `for await` loop got its first
    /// demand in. The player then never learned the stream had failed: no refetch, no error, just
    /// the loading overlay until the 10s fallback swapped it for a permanently black frame.
    /// `.initial` additionally covers an item that is already ready/failed when we attach.
    private func observeItemStatus(_ item: AVPlayerItem) {
        statusObserver?.invalidate()
        statusObserver = item.observe(\.status, options: [.initial, .new]) { observedItem, _ in
            let status = observedItem.status
            DispatchQueue.main.async {
                // Ignore an observer left over from an item the player has already swapped out.
                // `player` is still nil for the launch item's very first callback — accept that.
                guard player == nil || player?.currentItem === observedItem else { return }
                switch status {
                case .readyToPlay:
                    if rejectTruncatedEpisodeIfNeeded(observedItem) { return }
                    PlaybackPerformance.shared.playerReady()
                    Logger.shared.log("[Player] Item status: readyToPlay", type: "Debug")
                    // With a resume position the overlay stays up until the seek lands, so the
                    // user never sees a frame from the wrong position.
                    // Wait for the actual AVPlayerLayer frame callback.
                case .failed:
                    Logger.shared.log("[Player] Item failed: \(observedItem.error?.localizedDescription ?? "unknown error")", type: "Error")
                    guard canRecoverStream, !isRefetchingStream else {
                        // Nothing to re-extract — surface the failure instead of spinning forever.
                        surfaceUnrecoverablePlayback()
                        return
                    }
                    Task { @MainActor in await recoverPlayback() }
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
    }

    private func setupPlaybackEndObserver(for item: AVPlayerItem) {
        // Block-based observers must be unregistered by token. setupPlayer() runs again on every
        // quality switch, episode advance and recovery rebuild, so without this each session
        // stacked up another pair of permanently-registered closures (each retaining the old item).
        for token in itemNotificationObservers { NotificationCenter.default.removeObserver(token) }
        itemNotificationObservers.removeAll()

        itemNotificationObservers.append(
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { _ in
                // Only the item actually on screen may auto-advance; a stale item reaching its end
                // would otherwise skip the user forward an episode.
                guard player?.currentItem === item else { return }
                // AVPlayer also posts this when a stream *dies* mid-episode — a CDN connection
                // dropped while the app sat behind a phone call, or a seek into a region the
                // server no longer serves. Taken at face value that jumped the viewer to the
                // next episode from the middle of one, and the swap's `saveProgress()` then
                // recorded the abandoned episode at the dead item's clock (0), erasing a real
                // position. A genuine end has the playhead at the end; anything else is a
                // failure to recover from in place.
                guard reachedGenuineEnd else {
                    Logger.shared.log(
                        "[Player] didPlayToEndTime at \(currentTime)s of \(duration)s — treating as a dead stream, not an ending",
                        type: "Player")
                    Task { @MainActor in await recoverPlayback() }
                    return
                }
                // A credits-triggered transition may already be resolving
                // the next source. Don't run the same stateful loader twice.
                guard !didAdvanceAfterCredits && !isLoadingNextEpisode else { return }
                didAdvanceAfterCredits = true
                let outgoing = currentContext?.episodeNumber
                autoAdvanceTask = Task { @MainActor in
                    isPlaying = false
                    setControlsVisible(true)
                    if autoNextEpisode { await loadAndAdvance() }
                    if currentContext?.episodeNumber == outgoing {
                        didAdvanceAfterCredits = false
                    }
                }
            }
        )
        // A stream that dies *after* it was already playing — most often an expired CDN
        // URL after a long background — posts this instead of flipping the item's status
        // to .failed, so the .failed KVO path in setupPlayer never catches it. Re-extract
        // a fresh URL, preserving position. Guard to the live item so a stale observer
        // left over from a swapped-out item can't trigger a spurious refetch.
        itemNotificationObservers.append(
            NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { note in
                guard canRecoverStream, !isRefetchingStream, player?.currentItem === item else { return }
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Logger.shared.log("[StreamExpiry] failedToPlayToEndTime: \(err?.localizedDescription ?? "unknown") — refetching", type: "Player")
                Task { @MainActor in await recoverPlayback() }
            }
        )
    }

    /// Whether the item genuinely ran to its end, rather than AVPlayer reporting an end because
    /// the stream died. The tolerance absorbs the rounding HLS leaves on a final segment.
    @MainActor
    private var reachedGenuineEnd: Bool {
        PlaybackRouting.isGenuineEnd(position: currentTime, duration: duration)
    }

    @MainActor
    /// True when the current item is an offline copy — a downloaded `file://` (MP4) or the
    /// localhost HLS proxy URL — rather than a network stream.
    private var isLocalPlayback: Bool {
        let url = currentStream.url
        return url.isFileURL || url.host == "127.0.0.1" || url.host == "localhost"
    }

    /// Whether wedged/failed playback can be auto-recovered. Network streams re-extract a fresh
    /// URL via `onStreamExpired`; offline copies re-resolve the local file and restart the proxy.
    private var canRecoverStream: Bool {
        onStreamExpired != nil || isLocalPlayback ||
            availableStreams.contains(where: { $0.url != currentStream.url })
    }

    /// Re-resolves the currently-playing downloaded episode to a fresh, server-backed local
    /// stream. The localhost HLS proxy's loopback sockets die across a long background, so the
    /// proxy is restarted before AVPlayer gets a new item — otherwise the new connections die too.
    @MainActor
    private func resolveLocalStream() async -> StreamResult? {
        #if os(iOS)
        let url = currentStream.url
        if url.host == "127.0.0.1" || url.host == "localhost" {
            await HLSProxyServer.shared.restartAndWait(headers: ["User-Agent": URLSession.randomUserAgent])
        }
        if let ctx = currentContext,
           let download = DownloadManager.shared.completedDownload(
               mediaTitle: ctx.mediaTitle,
               episodeNumber: ctx.episodeNumber,
               aniListID: ctx.aniListID,
               moduleId: ctx.moduleId,
               streamTitle: ctx.streamTitle),
           let stream = await DownloadManager.shared.getStream(for: download) {
            return stream
        }
        #endif
        // Couldn't map back to a DownloadItem (sparse context). The file path is stable, so
        // replaying the same local URL against the restarted proxy still recovers playback.
        return currentStream
    }

    private func refetchStream() async {
        // Downloaded playback is served from a local file / the localhost HLS proxy, not a CDN.
        // Re-extracting an online stream (onStreamExpired) would swap the user's offline copy for
        // a network stream — and fail outright with no connection. Recover by re-resolving the
        // local copy and restarting the proxy instead.
        if isLocalPlayback {
            isRefetchingStream = true
            let stream = await resolveLocalStream()
            isRefetchingStream = false
            guard let stream else {
                Logger.shared.log("[StreamExpiry] Could not re-resolve local stream", type: "Error")
                surfaceUnrecoverablePlayback()
                return
            }
            swapStream(stream, episodeNumber: currentContext?.episodeNumber ?? 1, episodeHref: currentContext?.episodeHref)
            return
        }
        failedStreamURLs.insert(currentStream.url)
        // A multi-hoster module already returned verified mirrors. Switch to a
        // different known host immediately instead of making another slow
        // website/Cloudflare request and potentially resolving the dead host again.
        // recoverByRefetch() preserves the playback position and pause state.
        if let mirror = preferredRecoveryStream(from: availableStreams) {
            Logger.shared.log("[StreamRecovery] Switching to cached mirror: \(mirror.title)", type: "Player")
            swapStream(mirror, episodeNumber: currentContext?.episodeNumber ?? 1,
                       allStreams: availableStreams, episodeHref: currentContext?.episodeHref)
            return
        }
        guard let loader = onStreamExpired else {
            surfaceUnrecoverablePlayback()
            return
        }
        isRefetchingStream = true
        do {
            // Refetch the episode currently on screen, not the one the player launched with —
            // after an auto-advance currentContext points at the new episode.
            let streams = try await loader(currentContext?.episodeNumber ?? 1, currentContext?.episodeHref)
            isRefetchingStream = false
            // Nothing to swap in. This is now the main recovery path for a failed item, so
            // bailing quietly leaves the user on a black frame with no explanation and no way
            // to retry — surface the retry UI instead.
            guard !streams.isEmpty else {
                Logger.shared.log("[StreamExpiry] Refetch returned no streams", type: "Error")
                surfaceUnrecoverablePlayback()
                return
            }
            // After a dead CDN, don't immediately retry the same hoster if another
            // playable host was provided. Keep subtitle/audio mode when possible.
            guard let match = preferredRecoveryStream(from: streams) else {
                surfaceUnrecoverablePlayback()
                return
            }
            swapStream(match, episodeNumber: currentContext?.episodeNumber ?? 1,
                       allStreams: streams, episodeHref: currentContext?.episodeHref)
        } catch {
            Logger.shared.log("[StreamExpiry] Refetch failed: \(error.localizedDescription)", type: "Error")
            isRefetchingStream = false
            surfaceUnrecoverablePlayback()
        }
    }

    /// Select a different host first, then a fresh URL from the current host.
    /// Avoid switching subtitle mode while recovering German dubbed playback.
    private func preferredRecoveryStream(from candidates: [StreamResult]) -> StreamResult? {
        let remaining = candidates.filter {
            !failedStreamURLs.contains($0.url) && $0.url != currentStream.url
        }
        // Exhaustion is an error, not permission to oscillate between
        // two previously failed 720p/480p stream URLs.
        guard !remaining.isEmpty else { return nil }
        let unused = remaining
        let sameMode = unused.filter { ($0.subtitle != nil) == (currentStream.subtitle != nil) }
        let pool = sameMode.isEmpty ? unused : sameMode
        // Do not repeatedly oscillate between the same two dead URLs.
        return pool.first(where: { $0.url.host != currentStream.url.host })
            ?? pool.first(where: { $0.url != currentStream.url })
            ?? pool.first
    }

    /// Temporarily lower HLS bandwidth on the first persistent stall.
    /// This leaves saved/manual quality settings intact and skips casting/offline playback.
    @MainActor
    private func reduceQualityAfterStall() -> Bool {
        guard !isLocalPlayback, !castManager.isConnected, !stallQualityReduced,
              let item = player?.currentItem,
              currentStream.url.pathExtension.lowercased() == "m3u8" else { return false }
        let sorted = hlsQualities.sorted { $0.bandwidth < $1.bandwidth }
        let lower = sorted.filter { (HLSQualityParser.height(of: $0) ?? Int.max) <= 480 }
        if let preferred = lower.last ?? sorted.first {
            guard selectedQualityBandwidth == nil ||
                  selectedQualityBandwidth! > preferred.bandwidth else { return false }
            stallQualityReduced = true
            selectQuality(preferred.bandwidth)
            Logger.shared.log("[StallRecovery] Switching to \(preferred.label)", type: "Player")
        } else {
            // The master playlist was unavailable, but AVPlayer can still
            // adapt its own variants using a temporary maximum bitrate.
            guard item.preferredPeakBitRate == 0 ||
                  item.preferredPeakBitRate > 1_200_000 else { return false }
            stallQualityReduced = true
            item.preferredPeakBitRate = 1_200_000
            Logger.shared.log("[StallRecovery] Adaptive low-bandwidth cap", type: "Player")
        }
        return true
    }

    /// Ends the "we're still trying" state and offers a manual retry. Used wherever automatic
    /// recovery has run out of road, so playback never dead-ends on a silent black frame.
    @MainActor
    private func surfaceUnrecoverablePlayback() {
        // An error is not a decoded frame; keep the skeleton until a real frame arrives.
        videoReady = false
        isBuffering = false
        showStallRetry = true
    }

    /// A clearly truncated remote asset (e.g. five-second placeholder) is not
    /// a complete episode. Short locally imported user videos remain playable.
    @MainActor
    private func rejectTruncatedEpisodeIfNeeded(_ item: AVPlayerItem) -> Bool {
        guard player?.currentItem === item else { return false }
        guard PlaybackRouting.isClearlyTruncatedEpisode(
            duration: item.duration.seconds,
            hasEpisodeContext: currentContext?.episodeNumber != nil,
            isLocalPlayback: isLocalPlayback
        ) else { return false }
        let rejectedURL = currentStream.url
        guard !failedStreamURLs.contains(rejectedURL) else { return true }
        failedStreamURLs.insert(rejectedURL)
        videoReady = false
        PlaybackPerformance.shared.rejectedInvalidEpisode()
        Logger.shared.log(
            "[Player] Rejected implausibly short online episode (\(item.duration.seconds)s); attempting fresh source",
            type: "Error"
        )
        if canRecoverStream {
            Task { @MainActor in await recoverPlayback() }
        } else {
            surfaceUnrecoverablePlayback()
        }
        return true
    }

    // MARK: - Stall Recovery
    //
    // AVPlayer enters .waitingToPlayAtSpecifiedRate when the network wedges (a bad
    // segment, a dropped CDN connection). It never escalates to .failed, so the
    // .failed-only refetch path never fires and the spinner spins forever — the user
    // has to back out and restart. This watchdog detects the stall and escalates:
    //   1. nudge the pipeline (re-issues the wedged requests)
    //   2. refetch a fresh stream URL, preserving position
    //   3. surface a manual retry button

    private func startStallWatchdog() {
        // Ignore user-initiated transitions that legitimately produce a wait state.
        guard !isScrubbing, !isLoadingNextEpisode, !isRefetchingStream, !isRecoveringStall else { return }
        guard stallWatchdogTask == nil else { return } // already armed
        let stalledAt = currentTime
        stallWatchdogTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            stallWatchdogTask = nil
            // Playing or paused again → the stall cleared, nothing to recover.
            guard player?.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            // Still waiting, but the playhead moved since we armed. A waiting player isn't
            // advancing on its own, so a moved position means a SEEK into an unbuffered
            // region (skip past the buffer, or resume-to-saved-position). A seek produces no
            // fresh .playing→.waiting transition to re-trigger us, so re-arm at the new spot
            // instead of bailing — otherwise that stall buffers forever with no recovery.
            guard abs(currentTime - stalledAt) < 0.5 else { startStallWatchdog(); return }
            await attemptStallRecovery()
        }
    }

    private func cancelStallWatchdog(resetAttempts: Bool) {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        if resetAttempts {
            stallRecoveryAttempts = 0
            if showStallRetry { showStallRetry = false }
        }
    }

    @MainActor
    private func attemptStallRecovery() async {
        guard !isRecoveringStall else { return }
        stallRecoveryAttempts += 1
        let attempt = stallRecoveryAttempts
        Logger.shared.log("[StallRecovery] Stall detected at \(currentTime)s — attempt \(attempt)", type: "Player")

        if attempt == 1 {
            // 1. Brief network nudge, without switching URLs.
            nudgePlayer()
            startStallWatchdog()
        } else if attempt == 2 && reduceQualityAfterStall() {
            // 2. Adaptive HLS downshift; only escalate if the player remains stuck.
            nudgePlayer()
            startStallWatchdog()
        } else if attempt <= 4, canRecoverStream {
            // 3. Re-resolve and prefer a different hoster when the previous one is dead.
            await recoverPlayback()
        } else {
            // Step 3: give up auto-recovery; let the user retry manually.
            Logger.shared.log("[StallRecovery] Exhausted automatic recovery — showing retry UI", type: "Player")
            isBuffering = false
            showStallRetry = true
        }
    }

    private func nudgePlayer() {
        guard let player else { return }
        // While a resume seek is still buffering, `currentTime` reads ~0; nudging there would
        // discard the resume. Steer to the resume target until playback actually reaches it.
        let t = pendingResumeTarget ?? currentTime
        Logger.shared.log("[StallRecovery] Nudging player at \(t)s", type: "Player")
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                if isPlaying { player.playImmediately(atRate: Float(playbackSpeed)) }
            }
        }
    }

    @MainActor
    private func recoverByRefetch() async {
        guard !isRecoveringStall else { return }
        guard PlaybackRouting.canAttemptStreamRefetch(attempts: automaticRefetchAttempts) else {
            Logger.shared.log("[StreamRecovery] Automatic refetch budget exhausted", type: "Error")
            surfaceUnrecoverablePlayback()
            return
        }
        automaticRefetchAttempts += 1
        isRecoveringStall = true
        defer { isRecoveringStall = false }
        let resumeAt = currentTime
        failedStreamURLs.insert(currentStream.url)
        // swapStream unconditionally force-plays (rate up, isPlaying = true), so capture the
        // user's intent now — a recovery triggered while paused must stay paused, not start
        // playing on its own when the user returns to the app.
        let wasPlaying = isPlaying
        Logger.shared.log("[StallRecovery] Refetching stream, will resume at \(resumeAt)s", type: "Player")
        await refetchStream() // swaps in a fresh item, resets currentTime to 0
        // Wait for the fresh item to become ready, then restore position.
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
            if let item = player?.currentItem, item.status == .readyToPlay {
                await player?.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                if wasPlaying {
                    player?.playImmediately(atRate: Float(playbackSpeed))
                } else {
                    player?.pause()
                    isPlaying = false
                }
                currentTime = resumeAt
                Logger.shared.log("[StallRecovery] Resumed at \(resumeAt)s after refetch", type: "Player")
                return
            }
        }
        Logger.shared.log("[StallRecovery] Refetched item never became ready", type: "Error")
    }

    /// Central recovery dispatcher for every "playback wedged" trigger (foreground return, stall
    /// watchdog, failed-to-play-to-end, manual retry). Downloaded playback gets a full clean
    /// rebuild; network streams keep the cheaper in-place refetch (re-extract a fresh CDN URL via
    /// onStreamExpired).
    ///
    /// Why downloads rebuild instead of surgically swapping the item: across a long suspension
    /// *something* in the live pipeline always dies — the localhost proxy's sockets, the forward
    /// buffer, the AVPlayerLayer's render surface, or (when another app grabbed audio focus) our
    /// AVAudioSession — and a string of past fixes each only plugged one of those holes, so the
    /// next untested case (here: audio focus lost to other apps) wedged on a black frame again.
    /// The user's own workaround, closing and reopening the player, works every time because it
    /// rebuilds the whole pipeline via setupPlayer(). rebuildLocalPlayback() does exactly that in
    /// place, so recovery no longer has to guess which subsystem died.
    @MainActor
    private func recoverPlayback() async {
        if isLocalPlayback {
            await rebuildLocalPlayback()
        } else {
            await recoverByRefetch()
        }
    }

    /// Clean-slate recovery for downloaded playback returning from a long OS suspension:
    /// re-resolve a fresh local source (restarting the localhost HLS proxy), then run the
    /// canonical setupPlayer() path — a brand-new AVPlayer, a reactivated AVAudioSession, and a
    /// fresh AVPlayerItem that resume-seeks back to the saved position via the normal launch
    /// flow. Equivalent to the user closing and reopening the stream. The paused/playing intent
    /// on return is preserved (setupPlayer force-plays, so a paused player is re-paused once ready).
    @MainActor
    private func rebuildLocalPlayback() async {
        guard isLocalPlayback, !isRecoveringStall else { return }
        isRecoveringStall = true
        defer { isRecoveringStall = false }

        let resumeAt = currentTime
        let wasPlaying = isPlaying
        Logger.shared.log("[Recovery] Clean rebuild of local playback, resuming at \(resumeAt)s", type: "Player")

        // Fresh source: restart the localhost HLS proxy and re-resolve the offline copy.
        guard let fresh = await resolveLocalStream() else {
            Logger.shared.log("[Recovery] Could not re-resolve local source", type: "Error")
            return
        }
        currentStream = fresh

        // Seed the launch-time resume path so the rebuilt player seeks back to where we were.
        currentContext?.resumeFrom = resumeAt
        didSeekToResume = false

        // Stop the stale player before rebuilding (setupPlayer() detaches its observers and
        // replaces `player`, but the old instance should quiet down first). Preserve the stall
        // attempt counter: when the watchdog drives this rebuild, resetting it would let a truly
        // dead source rebuild forever instead of eventually surfacing the manual-retry UI.
        cancelStallWatchdog(resetAttempts: false)
        player?.pause()

        // Full clean setup: new AVPlayer, reactivated audio session, fresh item + observers.
        setupPlayer()

        // setupPlayer() unconditionally starts playback; honor a paused return.
        if !wasPlaying {
            await waitForVideoReady()
            player?.pause()
            isPlaying = false
        }
    }

    private func manualStallRetry() {
        Logger.shared.log("[StallRecovery] Manual retry tapped", type: "Player")
        showStallRetry = false
        stallRecoveryAttempts = 0
        automaticRefetchAttempts = 0
        failedStreamURLs.removeAll() // A user-initiated retry starts a new recovery cycle.
        Task { @MainActor in
            if canRecoverStream {
                await recoverPlayback()
            } else {
                // A failed AVPlayerItem cannot be repaired by seeking it again.
                // Explicit Retry rebuilds the same source as a new item, whose
                // first-frame timeout will surface the action again if it fails.
                setupPlayer()
            }
        }
    }

    /// Resolves the next episode's stream URL in the background (once per episode), caching the
    /// result for loadAndAdvance to consume. Silent: a failure leaves `prefetchedResult` nil and
    /// the live path retries at advance time. The loader is stateful, so this is the single call.
    private func startPrefetchNext() {
        guard let loader = onWatchNext, let epNum = currentContext?.episodeNumber else { return }
        Logger.shared.log("[PlayerView] Prefetching next episode after \(epNum)", type: "Debug")
        prefetchTask = Task { @MainActor in
            let result = try? await loader(epNum)
            if let result { Logger.shared.log("[PlayerView] Prefetched \(result.streams.count) streams for episode \(result.episodeNumber)", type: "Debug") }
            prefetchedResult = result
            return result
        }
    }

    private func loadAndAdvance(userInitiated: Bool = false) async {
        Logger.shared.log("[PlayerView] loadAndAdvance() called", type: "Debug")

        guard !isLoadingNextEpisode, let epNum = currentContext?.episodeNumber else { return }
        if userInitiated { nextEpisodeUnavailable = false }

        if onWatchNext != nil {
            // 1. Instant: the prefetch already resolved — swap with no spinner.
            if let result = prefetchedResult, !result.streams.isEmpty {
                Logger.shared.log("[PlayerView] Using prefetched next episode \(result.episodeNumber)", type: "Debug")
                await applyWatchNextResult(result)
                return
            }
            // 2. In-flight: a prefetch is running — await the SAME task. Never start a second
            //    loader call; the loader's season-aware cursor is stateful and one is already
            //    committed to this transition.
            if let task = prefetchTask {
                isLoadingNextEpisode = true
                let result = await task.value
                guard !Task.isCancelled else { isLoadingNextEpisode = false; return }
                if let result, !result.streams.isEmpty {
                    isLoadingNextEpisode = false
                    await applyWatchNextResult(result)
                    return
                }
                isLoadingNextEpisode = false
                // nil → prefetch failed; fall through to a fresh live call. Safe because the
                // loaders commit their cursor only on success.
            }
            // 3. Live: no prefetch was started (e.g. the user tapped Next well before the
            //    threshold), or the prefetch produced nil.
            if let loader = onWatchNext {
                Logger.shared.log("[PlayerView] Live next-episode load for episode \(epNum)", type: "Debug")
                isLoadingNextEpisode = true
                do {
                    let result = try await loader(epNum)
                    guard !Task.isCancelled else { isLoadingNextEpisode = false; return }
                    if let result, !result.streams.isEmpty {
                        isLoadingNextEpisode = false
                        await applyWatchNextResult(result)
                        return
                    }
                    isLoadingNextEpisode = false
                } catch {
                    Logger.shared.log("[PlayerView] Error in loadAndAdvance: \(error)", type: "Error")
                    isLoadingNextEpisode = false
                }
            }
        }

        #if os(iOS)
        // Offline / loader-unavailable fallback: play a downloaded next episode if one
        // exists. Best-effort by number (epNum + 1) — we couldn't resolve the real next
        // href, so on multi-season shows this may match another season's same-numbered copy.
        if let ctx = currentContext,
           let download = DownloadManager.shared.completedDownload(
               mediaTitle: ctx.mediaTitle,
               episodeNumber: epNum + 1,
               aniListID: ctx.aniListID,
               moduleId: ctx.moduleId,
               streamTitle: ctx.streamTitle),
           let localStream = await DownloadManager.shared.getStream(for: download) {
            guard !Task.isCancelled else { return }
            Logger.shared.log("[PlayerView] Falling back to downloaded next episode \(epNum + 1)", type: "Debug")
            swapStream(localStream, episodeNumber: epNum + 1, episodeHref: download.episodeHref)
            return
        }
        #endif

        if onSequelNeeded != nil { await loadSequel() }
        if userInitiated, !showSequelPicker, !Task.isCancelled { nextEpisodeUnavailable = true }
    }

    /// Applies a resolved next-episode result: prefer a downloaded copy of the exact episode
    /// (matched by its unique href so multi-season shows never play the wrong season's file),
    /// otherwise pick the best stream / show the in-player picker. Shared by the prefetch-consume
    /// and live paths of loadAndAdvance.
    @MainActor
    private func applyWatchNextResult(_ result: (streams: [StreamResult], episodeNumber: Int, episodeHref: String?)) async {
        Logger.shared.log("[PlayerView] Got \(result.streams.count) streams for episode \(result.episodeNumber)", type: "Debug")
        #if os(iOS)
        if let ctx = currentContext,
           let download = DownloadManager.shared.downloadItem(
                forEpisodeHref: result.episodeHref,
                aniListID: ctx.aniListID,
                moduleId: ctx.moduleId,
                mediaTitle: ctx.mediaTitle,
                episodeNumber: result.episodeNumber),
           download.state == .completed,
           let localStream = await DownloadManager.shared.getStream(for: download) {
            Logger.shared.log("[PlayerView] Next episode \(result.episodeNumber) is downloaded — playing local copy", type: "Debug")
            swapStream(localStream, episodeNumber: result.episodeNumber, allStreams: [localStream], episodeHref: result.episodeHref)
            return
        }
        #endif
        pickAndSwapNextStream(result)
    }

    /// Picks the stream that best matches the current selection (sub/dub + title) from a
    /// resolved next-episode result and swaps to it, or shows the in-player picker when the
    /// match is ambiguous.
    private func pickAndSwapNextStream(_ result: (streams: [StreamResult], episodeNumber: Int, episodeHref: String?)) {
        let isSub = currentStream.subtitle != nil

        // Prefer stream with same title as selected stream (e.g., "SUB" -> "SUB", "DUB" -> "DUB")
        let exactTitleMatch = result.streams.first { $0.title == currentContext?.streamTitle }
        if let exactMatch = exactTitleMatch {
            Logger.shared.log("[PlayerView] Found exact stream title match: \(exactMatch.title)", type: "Debug")
            swapStream(exactMatch, episodeNumber: result.episodeNumber, allStreams: result.streams, episodeHref: result.episodeHref)
            return
        }

        // Break down complex expression for compiler
        let matchingStreams = result.streams.filter { $0.title == currentStream.title && ($0.subtitle != nil) == isSub }
        let fallbackStreams = result.streams.filter { ($0.subtitle != nil) == isSub }
        let titleMatchingStreams = result.streams.filter { $0.title == currentStream.title }

        let match = matchingStreams.first
            ?? fallbackStreams.first
            ?? titleMatchingStreams.first

        if let match {
            Logger.shared.log("[PlayerView] Auto-selected stream: \(match.title)", type: "Debug")
            swapStream(match, episodeNumber: result.episodeNumber, allStreams: result.streams, episodeHref: result.episodeHref)
        }
        else if result.streams.count == 1 {
            Logger.shared.log("[PlayerView] Auto-selected single stream: \(result.streams[0].title)", type: "Debug")
            swapStream(result.streams[0], episodeNumber: result.episodeNumber, allStreams: result.streams, episodeHref: result.episodeHref)
        }
        else if let fallback = result.streams.first {
            // This is Auto Next, not a manual source-selection flow. Do not
            // interrupt a series binge with a popup on hoster title mismatch.
            Logger.shared.log("[PlayerView] Auto Next fallback to \(fallback.title)", type: "Player")
            swapStream(fallback, episodeNumber: result.episodeNumber,
                       allStreams: result.streams, episodeHref: result.episodeHref)
        }
    }

    private func loadSequel() async {
        guard let loader = onSequelNeeded else { return }
        isLoadingNextEpisode = true
        do {
            let result = try await loader()
            isLoadingNextEpisode = false
            pendingSequelMediaID = result.mediaID
            sequelResults = result.items
            showSequelPicker = true
        } catch {
            isLoadingNextEpisode = false
        }
    }

    private func advanceToSequel(_ item: SearchItem) {
        // Capture before the sheet's onDismiss clears it
        let capturedMediaID = pendingSequelMediaID
        if let id = capturedMediaID {
            onSequelAdvanced?(.aniListID(id))
        }
        onSequelAdvanced?(.searchItem(item))

        Task { @MainActor in
            isLoadingNextEpisode = true
            do {
                let runner = ModuleJSRunner()
                if let module = ModuleManager.shared.activeModule {
                    try await runner.load(module: module)
                }
                let episodes = try await runner.fetchEpisodes(url: item.href)
                guard let ep1 = episodes.first(where: { $0.number == 1 }) ?? episodes.first else {
                    isLoadingNextEpisode = false
                    return
                }
                let streams = try await runner.fetchStreams(episodeUrl: ep1.href).sorted { $0.title < $1.title }
                isLoadingNextEpisode = false
                guard !streams.isEmpty else { return }
                let match = streams.first(where: { $0.title == currentContext?.streamTitle }) ?? streams[0]
                let epNum = Int(ep1.number)
                swapStream(match, episodeNumber: epNum, allStreams: streams, episodeHref: ep1.href)
                // swapStream preserves old aniListID — override context with sequel's identity
                // so ContinueWatching saves episode 1 progress under the correct show
                if let id = capturedMediaID, let ctx = currentContext {
                    currentContext = PlayerContext(
                        mediaTitle: item.title,
                        episodeNumber: epNum,
                        episodeTitle: nil,
                        imageUrl: item.image,
                        aniListID: id,
                        malID: nil,
                        moduleId: ctx.moduleId,
                        totalEpisodes: nil,
                        availableEpisodes: nil,
                        isAiring: nil,
                        resumeFrom: nil,
                        detailHref: item.href,
                        episodeHref: ep1.href,
                        streamTitle: match.title,
                        workingDetailHref: item.href,
                        thumbnailUrl: nil
                    )
                }
            } catch {
                isLoadingNextEpisode = false
            }
        }
    }

    /// Applies the saved quality preference once the ladder for this stream is known.
    ///
    /// Only ever runs while the selection is still automatic, so a manual pick from the
    /// in-player menu stays put for the rest of the episode. This drives the local player's
    /// `preferredPeakBitRate`, which also governs AirPlay (the device is still the one
    /// decoding); a Chromecast picks its own rendition from the manifest and is unaffected.
    @MainActor
    private func applyPreferredQuality() {
        guard selectedQualityBandwidth == nil else { return }
        guard let pick = HLSQualityParser.select(from: hlsQualities, preference: preferredQuality) else { return }
        Logger.shared.log("[HLSQuality] Applying preferred quality \(preferredQuality) -> \(pick.label)", type: "Player")
        selectQuality(pick.bandwidth)
    }

    @MainActor
    private func selectQuality(_ bandwidth: Int?) {
        selectedQualityBandwidth = bandwidth
        player?.currentItem?.preferredPeakBitRate = bandwidth.map { Double($0) } ?? 0.0
    }

    private func switchQuality(_ next: StreamResult) {
        guard next.url != currentStream.url else { return }
        // A different file/hoster may be a different edit, so invalidate
        // timing marks until the new item's true duration is available.
        skipFetchTask?.cancel()
        skipFetchTask = nil
        skipSegments = nil
        activeSkipSegment = nil
        skippedSegments = []
        didRequestSkipSegments = false
        skipLookupAttempts = 0
        nextSkipLookupAt = nil
        didAdvanceAfterCredits = false
        let resumeAt = currentTime
        duration = 0  // Wait for the replacement item's runtime before requesting skip marks.
        // While casting, quality is the receiver's business: rebuilding the local item would
        // leave the TV on the old rendition and (before this) start the new one on the phone.
        // Re-issue the chosen stream to the receiver at the position it had reached.
        if castManager.isConnected {
            currentStream = next
            subtitleTracks = next.allSubtitles ?? subtitleTracks
            selectedQualityBandwidth = nil
            castCurrentMedia(startTime: resumeAt)
            scheduleHide()
            return
        }
        let asset: AVURLAsset
        if !next.headers.isEmpty { asset = AVURLAsset(url: next.url, options: ["AVURLAssetHTTPHeaderFieldsKey": next.headers]) }
        else { asset = AVURLAsset(url: next.url) }
        let newItem = AVPlayerItem(asset: asset)
        newItem.preferredForwardBufferDuration = 0
        newItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        setupPlaybackEndObserver(for: newItem)
        // Every replacement item needs its own failure detection — the observer set up at launch
        // watches the item it was given, so without this a dead URL after a quality switch was
        // never noticed at all.
        observeItemStatus(newItem)
        #if os(iOS)
        videoReady = false
        armFirstFrameWatchdog(for: newItem)
        #endif
        player?.replaceCurrentItem(with: newItem)
        subtitleTracks = next.allSubtitles ?? subtitleTracks
        currentStream = next
        player?.automaticallyWaitsToMinimizeStalling = !isLocalPlayback
        hlsQualities = []
        selectedQualityBandwidth = nil
        // A manual host/source change must never inherit the previous item’s HLS ladder.
        Task {
            await waitForVideoReady()
            guard !Task.isCancelled, videoReady else { return }
            let levels = await HLSQualityParser.parse(url: next.url, headers: next.headers)
            await MainActor.run {
                guard player?.currentItem === newItem, currentStream.url == next.url else { return }
                hlsQualities = levels
                applyPreferredQuality()
            }
        }
        if let ctx = currentContext {
            currentContext = PlayerContext(mediaTitle: ctx.mediaTitle, episodeNumber: ctx.episodeNumber, episodeTitle: ctx.episodeTitle, imageUrl: ctx.imageUrl, aniListID: ctx.aniListID, malID: ctx.malID, moduleId: ctx.moduleId, totalEpisodes: ctx.totalEpisodes, availableEpisodes: ctx.availableEpisodes, isAiring: ctx.isAiring, resumeFrom: ctx.resumeFrom, detailHref: ctx.detailHref, episodeHref: ctx.episodeHref, streamTitle: next.title, workingDetailHref: ctx.workingDetailHref, thumbnailUrl: ctx.thumbnailUrl)
        }
        subtitleCues = []
        selectedSubtitleTrack = nil
        loadSubtitles()
        Task {
            guard let group = try? await asset.loadMediaSelectionGroup(for: .audible) else { return }
            await MainActor.run {
                audioGroup = group
                applyRememberedAudio(to: newItem, group: group, subtitle: next.subtitle != nil)
            }
        }
        // Seek to same position after item is ready
        Task { @MainActor in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if let item = player?.currentItem, item.status == .readyToPlay {
                    await player?.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    player?.rate = Float(playbackSpeed)
                    isPlaying = true
                    break
                }
            }
        }
        if let p = player { updateNowPlaying(player: p) }
        scheduleHide()
    }

    private func swapStream(_ next: StreamResult, episodeNumber: Int, allStreams: [StreamResult] = [], episodeHref: String? = nil) {
        if currentContext?.episodeNumber != episodeNumber {
            failedStreamURLs.removeAll()
            automaticRefetchAttempts = 0
            stallRecoveryAttempts = 0
        }
        didTrackEpisode = false
        completionBox.context = nil
        // onWatchNext confirmed ep `episodeNumber` exists. If availableEpisodes is stale
        // (set lower), bump it so saveProgress() correctly sees ep N as non-last.
        let preSwapAvailableEpisodes = currentContext?.availableEpisodes
        if let ctx = currentContext, let avail = ctx.availableEpisodes, avail < episodeNumber {
            currentContext = PlayerContext(
                mediaTitle: ctx.mediaTitle, episodeNumber: ctx.episodeNumber,
                episodeTitle: ctx.episodeTitle, imageUrl: ctx.imageUrl,
                aniListID: ctx.aniListID, malID: ctx.malID, moduleId: ctx.moduleId,
                totalEpisodes: ctx.totalEpisodes, availableEpisodes: episodeNumber,
                isAiring: ctx.isAiring, resumeFrom: ctx.resumeFrom,
                detailHref: ctx.detailHref, episodeHref: ctx.episodeHref, streamTitle: ctx.streamTitle,
                workingDetailHref: ctx.workingDetailHref, thumbnailUrl: ctx.thumbnailUrl
            )
        }
        saveProgress()
        let asset: AVURLAsset
        if !next.headers.isEmpty { asset = AVURLAsset(url: next.url, options: ["AVURLAssetHTTPHeaderFieldsKey": next.headers]) }
        else { asset = AVURLAsset(url: next.url) }
        let newItem = AVPlayerItem(asset: asset)
        newItem.preferredForwardBufferDuration = 0
        newItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        setupPlaybackEndObserver(for: newItem)
        // Likewise for the episode being swapped in (auto-advance, next-episode pick, sequel,
        // refetch recovery): without this, a dead URL on episode 2 onwards produced a black
        // screen with no refetch and no error — the launch item's observer no longer applies.
        observeItemStatus(newItem)
        #if os(iOS)
        videoReady = false
        armFirstFrameWatchdog(for: newItem)
        #endif
        player?.replaceCurrentItem(with: newItem)
        // THE BUG: this used to start the local player unconditionally. During a cast the
        // local player is deliberately parked and silent, so an auto-advance played episode 2
        // out of the handset while the Chromecast still sat on the finished episode 1. The new
        // episode goes to whichever engine actually owns playback — see the cast hand-off at
        // the end of this function, once `currentStream` describes the new episode.
        let swapTarget = PlaybackRouting.target(isCasting: castManager.isConnected,
                                                hasLocalPlayer: player != nil)
        if swapTarget == .cast {
            player?.pause()
        } else {
            player?.rate = Float(playbackSpeed)
        }
        isPlaying = true
        currentTime = 0
        duration = 0
        bufferProgress = 0


        showNextEpisodePicker = false
        nextEpisodeStreams = []
        nextEpisodeNumber = 0
        nextEpisodeHref = nil
        // Reset prefetch so the newly-playing episode prefetches its own next.
        didPrefetchNext = false
        prefetchTask = nil
        prefetchedResult = nil
        didSeekToResume = true
        subtitleTracks = next.allSubtitles ?? subtitleTracks
        currentStream = next
        // The AVPlayer object is reused across a swap, so this carries over from the previous
        // episode unless re-derived: advancing from a stream into a downloaded episode would
        // otherwise keep network buffering armed on a file already sitting on disk.
        player?.automaticallyWaitsToMinimizeStalling = !isLocalPlayback
        if !allStreams.isEmpty { availableStreams = allStreams }
        stallQualityReduced = false
        if let ctx = currentContext {
            // Don't carry the bumped availableEpisodes into the new episode's context — it makes
            // the new episode look like the last available, causing saveProgress() to skip the
            // "Up Next N+1" placeholder if auto-next fails or is disabled. Use the pre-bump value
            // (or nil if it was bumped), so isLastEpisode relies on totalEpisodes instead.
            let nextAvailableEpisodes = preSwapAvailableEpisodes.flatMap { $0 < episodeNumber ? nil : $0 }
            currentContext = PlayerContext(mediaTitle: ctx.mediaTitle, episodeNumber: episodeNumber, episodeTitle: nil, imageUrl: ctx.imageUrl, aniListID: ctx.aniListID, malID: ctx.malID, moduleId: ctx.moduleId, totalEpisodes: ctx.totalEpisodes, availableEpisodes: nextAvailableEpisodes, isAiring: ctx.isAiring, resumeFrom: nil, detailHref: ctx.detailHref, episodeHref: episodeHref, streamTitle: ctx.streamTitle, workingDetailHref: ctx.workingDetailHref, thumbnailUrl: nil)
        }
        audioGroup = nil
        Task {
            guard let group = try? await asset.loadMediaSelectionGroup(for: .audible) else { return }
            await MainActor.run {
                audioGroup = group
                applyRememberedAudio(to: newItem, group: group, subtitle: next.subtitle != nil)
            }
        }
        hlsQualities = []
        selectedQualityBandwidth = nil
        let qualityURL = next.url
        let qualityHeaders = next.headers
        Task {
            await waitForVideoReady()
            guard !Task.isCancelled, videoReady else { return }
            let qualities = await HLSQualityParser.parse(url: qualityURL, headers: qualityHeaders)
            await MainActor.run {
                guard player?.currentItem === newItem, currentStream.url == qualityURL else { return }
                hlsQualities = qualities
                applyPreferredQuality()
            }
        }
        subtitleCues = []
        selectedSubtitleTrack = nil
        loadSubtitles()
        tvdbEpisodeTitle = nil
        loadTVDBTitle()
        skipFetchTask?.cancel()
        skipFetchTask = nil
        didRequestSkipSegments = false
        skipLookupAttempts = 0
        nextSkipLookupAt = nil
        didAdvanceAfterCredits = false
        lastCreditsAdvanceAttempt = nil
        nextPreviewTask?.cancel()
        nextPreviewTask = nil
        previewEpisodeRequested = nil
        upcomingEpisodeThumbnail = nil
        upcomingEpisodeTitle = nil
        skipSegments = nil
        activeSkipSegment = nil
        skippedSegments = []
        if swapTarget == .cast { castCurrentMedia(startTime: 0) }
        if let p = player { updateNowPlaying(player: p) }
        scheduleHide()
    }

    // MARK: - Native menu content
    // Each returns the rows for a bottom-bar pull-down menu (checkmark on the current value).
    // Rebuilt on every open by PlayerMenuButton's deferred element, so state stays fresh.

    private func qualityMenuItems() -> [PlayerMenuItem] {
        var items = [PlayerMenuItem(title: "Auto", isOn: selectedQualityBandwidth == nil) {
            preferredQuality = "auto"
            selectQuality(nil)
        }]
        items += hlsQualities.map { quality in
            PlayerMenuItem(title: quality.label, isOn: selectedQualityBandwidth == quality.bandwidth) {
                if let height = HLSQualityParser.height(of: quality) {
                    preferredQuality = String(height)
                }
                selectQuality(quality.bandwidth)
            }
        }
        return items
    }

    @MainActor
    private func applyRememberedAudio(
        to item: AVPlayerItem, group: AVMediaSelectionGroup, subtitle: Bool
    ) {
        if let code = PlaybackLanguagePolicy.code(currentStream.audioLanguage) {
            let options = AVMediaSelectionGroup.mediaSelectionOptions(from: group.options, with: Locale(identifier: code))
            if let option = options.first { item.select(option, in: group); return }
        }
        let language = preferredAudioLanguage
        if language != "auto" {
            let preferred = AVMediaSelectionGroup.mediaSelectionOptions(
                from: group.options, with: Locale(identifier: language))
            if let option = preferred.first {
                item.select(option, in: group)
                return
            }
        }
        if subtitle {
            let japanese = AVMediaSelectionGroup.mediaSelectionOptions(
                from: group.options, with: Locale(identifier: "ja"))
            if let option = japanese.first { item.select(option, in: group) }
        }
    }

    private func audioMenuItems() -> [PlayerMenuItem] {
        guard let group = audioGroup, let item = player?.currentItem else { return [] }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        return group.options.map { option in
            PlayerMenuItem(title: option.displayName, isOn: option == selected) {
                item.select(option, in: group)
                preferredAudioLanguage = option.locale?.identifier ?? "auto"
            }
        }
    }

    private func sourceMenuItems() -> [PlayerMenuItem] {
        availableStreams.map { stream in
            PlayerMenuItem(title: stream.title, isOn: stream.url == currentStream.url) { switchQuality(stream) }
        }
    }

    private var controlsEnabled: Bool {
        #if os(iOS)
        return videoReady || castManager.isConnected
        #else
        return true
        #endif
    }
}

// MARK: - Keyboard Shortcuts Helper

private extension View {
    @ViewBuilder
    func playerKeyboardShortcuts(
        togglePlayPause: @escaping () -> Void,
        skip: @escaping (Double) -> Void,
        scheduleHide: @escaping () -> Void,
        skipShort: Int,
        skipLong: Int
    ) -> some View {
        if #available(iOS 17, *) {
            self
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(.space) { togglePlayPause(); return .handled }
                .onKeyPress(KeyEquivalent("k")) { togglePlayPause(); return .handled }
                .onKeyPress(.leftArrow) { skip(-Double(skipShort)); scheduleHide(); return .handled }
                .onKeyPress(.rightArrow) { skip(Double(skipShort)); scheduleHide(); return .handled }
                .onKeyPress(KeyEquivalent("j")) { skip(-Double(skipLong)); scheduleHide(); return .handled }
                .onKeyPress(KeyEquivalent("l")) { skip(Double(skipLong)); scheduleHide(); return .handled }
        } else {
            self
        }
    }
}

// MARK: - Video Layer (macOS)

#if os(macOS)
import AppKit
import AVKit

struct MacVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player = player
    }
}

// MARK: - macOS Player Window Manager

@MainActor
final class MacPlayerWindowManager {
    static let shared = MacPlayerWindowManager()
    private var playerWindow: NSWindow?

    private init() {}

    func open(stream: StreamResult, streams: [StreamResult], context: PlayerContext, onWatchNext: WatchNextLoader?, onSequelNeeded: SequelLoader? = nil, onSequelAdvanced: ((SequelNavigation) -> Void)? = nil, onFinished: ((PlayerContext) -> Void)? = nil) {
        playerWindow?.close()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 640, height: 360)

        let playerView = PlayerView(
            stream: stream,
            streams: streams,
            customDismiss: { [weak window] in window?.close() },
            context: context,
            onWatchNext: onWatchNext,
            onSequelNeeded: onSequelNeeded,
            onSequelAdvanced: onSequelAdvanced,
            onFinished: onFinished
        )

        window.contentView = NSHostingView(rootView: playerView)
        window.center()
        window.makeKeyAndOrderFront(nil)
        playerWindow = window
    }
}
#endif

// MARK: - Video Layer (iOS)

#if os(iOS)
struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    var pipTrigger: Int = 0
    var refreshToken: Int = 0
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var onFirstFrame: (() -> Void)? = nil

    class Coordinator: NSObject, AVPictureInPictureControllerDelegate, @unchecked Sendable {
        var pipController: AVPictureInPictureController?
        var lastPipTrigger: Int = 0
        var lastRefreshToken: Int = 0
        var frameCallback: (() -> Void)?
        var displayReadyObservation: NSKeyValueObservation?
        private var foregroundObserver: NSObjectProtocol?

        override init() {
            super.init()
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.pipController?.stopPictureInPicture()
                }
            }
        }

        deinit {
            if let obs = foregroundObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView(player: player)
        context.coordinator.frameCallback = onFirstFrame
        context.coordinator.displayReadyObservation = view.playerLayer.observe(
            \.isReadyForDisplay, options: [.initial, .new]
        ) { [weak coordinator = context.coordinator] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { coordinator?.frameCallback?() }
        }
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let controller = AVPictureInPictureController(playerLayer: view.playerLayer)
            controller?.delegate = context.coordinator
            context.coordinator.pipController = controller
        }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        context.coordinator.frameCallback = onFirstFrame
        if refreshToken != context.coordinator.lastRefreshToken {
            // Rebind after the separate mini AVPlayerLayer releases this
            // playback session to avoid a black full-screen video surface.
            context.coordinator.lastRefreshToken = refreshToken
            uiView.player = nil
        }
        uiView.player = player
        uiView.playerLayer.videoGravity = videoGravity
        if pipTrigger > context.coordinator.lastPipTrigger {
            context.coordinator.lastPipTrigger = pipTrigger
            if context.coordinator.pipController?.isPictureInPictureActive == true {
                context.coordinator.pipController?.stopPictureInPicture()
            } else {
                context.coordinator.pipController?.startPictureInPicture()
            }
        }
    }
}

class PlayerLayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var player: AVPlayer? { get { playerLayer.player } set { playerLayer.player = newValue } }
    init(player: AVPlayer) {
        super.init(frame: .zero)
        self.player = player
        playerLayer.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif

// MARK: - Two-Finger Tap Overlay (UIKit tap, two touches required)

#if os(iOS)
/// Whether `touch` landed inside the same top-level hierarchy as `host`.
///
/// Both player overlays attach their recognizer to the *window* so the gesture keeps working
/// over the video surface no matter how SwiftUI hit-tests the layers above it. The cost is that
/// the recognizer also sees touches in anything presented *over* the player — the subtitle,
/// next-episode and sequel sheets — where a long press silently kicked playback to 2x and a
/// two-finger tap toggled play/pause behind the sheet. Scope every touch back to the player's
/// own hierarchy: a presented sheet lives in its own container beneath the window, so its
/// touches are not descendants of the player's top-level ancestor.
private func touchIsInsidePlayer(_ touch: UITouch, host: UIView?) -> Bool {
    guard let host, let touched = touch.view else { return true }
    var top: UIView = host
    while let parent = top.superview, !(parent is UIWindow) { top = parent }
    return touched.isDescendant(of: top)
}

private struct TwoFingerTapOverlay: UIViewRepresentable {
    var isLocked: Bool
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.isLocked = isLocked
        context.coordinator.onTap = onTap
        context.coordinator.hostView = uiView

        guard !context.coordinator.attached, let window = uiView.window else { return }
        let gr = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        gr.numberOfTouchesRequired = 2
        gr.numberOfTapsRequired = 1
        gr.cancelsTouchesInView = false
        gr.delegate = context.coordinator
        window.addGestureRecognizer(gr)
        context.coordinator.recognizer = gr
        context.coordinator.attached = true
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.recognizer?.view?.removeGestureRecognizer(coordinator.recognizer!)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isLocked: Bool = false
        var onTap: () -> Void
        var recognizer: UITapGestureRecognizer?
        var attached = false
        weak var hostView: UIView?

        init(onTap: @escaping () -> Void) { self.onTap = onTap }

        @objc func handle(_ gr: UITapGestureRecognizer) {
            guard !isLocked, gr.state == .ended else { return }
            onTap()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            return true
        }

        func gestureRecognizer(_ gr: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touchIsInsidePlayer(touch, host: hostView)
        }
    }
}

// MARK: - Speed Boost Overlay (UIKit long-press, single-touch only)

private final class SingleTouchLongPress: UILongPressGestureRecognizer {
    private var startLocation: CGPoint = .zero
    /// How far the finger may drift before the press is recognised, in points. Fixed at 10
    /// previously, which is a small target to hold on a handheld device — people holding to
    /// speed up kept drifting past it and never got the boost, or read the miss as the boost
    /// "dropping back to normal". Configurable from Settings → Player.
    var moveTolerance: CGFloat = 10

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard (event.allTouches?.count ?? 0) == 1 else {
            state = .failed
            return
        }
        startLocation = touches.first?.location(in: view) ?? .zero
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        // Only cancel on movement before the long-press has been recognized.
        // Once it fires (state .began/.changed), let the finger move freely so
        // the 2x speed boost stays active while dragging across the screen.
        if state == .possible, let location = touches.first?.location(in: view) {
            let dx = abs(location.x - startLocation.x)
            let dy = abs(location.y - startLocation.y)
            if dx > moveTolerance || dy > moveTolerance {
                state = .failed
                return
            }
        }
        super.touchesMoved(touches, with: event)
    }
}

private struct SpeedBoostOverlay: UIViewRepresentable {
    var isLocked: Bool
    var moveTolerance: CGFloat
    var onBegan: () -> Void
    var onEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onBegan: onBegan, onEnded: onEnded) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.isLocked = isLocked
        context.coordinator.onBegan = onBegan
        context.coordinator.onEnded = onEnded
        context.coordinator.hostView = uiView
        // Applies live: changing the setting mid-playback retunes the active recogniser.
        (context.coordinator.recognizer as? SingleTouchLongPress)?.moveTolerance = moveTolerance
        context.coordinator.recognizer?.allowableMovement = moveTolerance

        guard !context.coordinator.attached, let window = uiView.window else { return }
        let gr = SingleTouchLongPress(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        gr.moveTolerance = moveTolerance
        gr.allowableMovement = moveTolerance
        gr.minimumPressDuration = 0.7
        gr.cancelsTouchesInView = false
        gr.delaysTouchesEnded = false
        gr.delegate = context.coordinator
        window.addGestureRecognizer(gr)
        context.coordinator.recognizer = gr
        context.coordinator.attached = true
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.recognizer?.view?.removeGestureRecognizer(coordinator.recognizer!)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isLocked: Bool = false
        var onBegan: () -> Void
        var onEnded: () -> Void
        var recognizer: UILongPressGestureRecognizer?
        var attached = false
        weak var hostView: UIView?

        init(onBegan: @escaping () -> Void, onEnded: @escaping () -> Void) {
            self.onBegan = onBegan
            self.onEnded = onEnded
        }

        @objc func handle(_ gr: UILongPressGestureRecognizer) {
            guard !isLocked else { return }
            if gr.state == .began { onBegan() }
            else if gr.state == .ended || gr.state == .cancelled { onEnded() }
        }

        func gestureRecognizer(_ gr: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            return true
        }

        func gestureRecognizer(_ gr: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touchIsInsidePlayer(touch, host: hostView)
        }
    }
}
#endif

// MARK: - PlayerHostingController (iOS only)

#if os(iOS)
class PlayerHostingController<Content: View>: UIHostingController<Content> {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        if #available(iOS 16.4, *) { safeAreaRegions = [] }
        // Do not attach a second, full-screen vertical pan recognizer here.
        // It used to slide the hosting controller off-screen and close playback
        // on the same downward gesture that adjusts brightness/volume inside
        // PlayerDoubleTapSeek. The player's own gesture surface now owns all
        // vertical swipes; playback closes only through explicit UI controls.
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        PlayerPresenter.shared.orientationLock
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        // Only steer the presentation when Force Landscape is on. UIKit consults this whenever
        // the current orientation isn't in supportedInterfaceOrientations — so returning a
        // landscape side unconditionally forced a landscape player on a user who had the feature
        // off and simply happened to be holding the phone upside-down (the one portrait
        // orientation `.allButUpsideDown` excludes).
        guard UserDefaults.standard.bool(forKey: "forceLandscape") else {
            let current = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.interfaceOrientation
            return (current ?? .portrait) == .portraitUpsideDown ? .portrait : (current ?? .portrait)
        }
        let lastRaw = UserDefaults.standard.integer(forKey: "lastLandscapeOrientation")
        let last = UIInterfaceOrientation(rawValue: lastRaw)
        if let last = last, last.isLandscape { return last }
        return .landscapeRight
    }

    override var shouldAutorotate: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
}

#endif
