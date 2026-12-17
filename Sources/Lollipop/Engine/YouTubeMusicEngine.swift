import AppKit
import Foundation
import Network
import Observation
import OSLog
@preconcurrency import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: YouTubeMusicEngine?

    init(target: YouTubeMusicEngine) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        let type = body[YouTubeMusicConstants.Bridge.keyType] as? String ?? ""
        let payload = body[YouTubeMusicConstants.Bridge.keyPayload] as? [String: Any] ?? [:]
        MainActor.assumeIsolated {
            target?.handleBridgeMessage(type: type, payload: payload)
        }
    }
}

/// Anchor-based playback clock driven purely by discrete media events (play/pause/seek/buffering).
/// Computes current playback time locally in Swift without JS polling.
struct PlaybackClockAnchor: Equatable, Sendable {
    var anchorTime: Double = 0
    var anchorDate: Date = .distantPast
    var duration: Double = 0
    var isRunning: Bool = false

    func currentTime(at now: Date) -> Double {
        guard isRunning else { return anchorTime }
        let elapsed = max(0, now.timeIntervalSince(anchorDate))
        let raw = anchorTime + elapsed
        return duration > 0 ? min(raw, duration) : raw
    }
}

@MainActor
@Observable
final class YouTubeMusicEngine: NSObject, WKNavigationDelegate, WKUIDelegate {
    private typealias Bridge = YouTubeMusicConstants.Bridge
    private typealias PayloadKey = YouTubeMusicConstants.Bridge.PayloadKey
    private typealias BrowseID = YouTubeMusicConstants.BrowseID

    // MARK: - Embedded WebView & Auth
    let webView: WKWebView
    private let nowPlaying = NowPlayingManager()
    private let logger = Logger(subsystem: "com.lollipop", category: "Engine")
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.lollipop.network.monitor")

    // MARK: - Playback & Session State
    var playerState = PlayerState()
    /// Event-driven playback clock anchor so scrubbers & synced lyrics advance locally
    /// while playing and do zero work when paused or buffering.
    var playbackClock = PlaybackClockAnchor()
    var isEngineLoaded = false
    var isEngineStarting = false
    var isOffline = false
    var showEmbeddedPlayerSheet = false
    var showSignInSheet = false
    var playlistEditorMode: PlaylistEditorMode? = nil
    private(set) var playlistMutationCounter = 0
    private(set) var lastMutatedPlaylistId: String? = nil

    var isSignedIn: Bool {
        playerState.isSignedIn
    }

    // MARK: - Content State
    var homeSections: [MusicSection] = []
    var homeChips: [BrowseChip] = []
    var selectedHomeChip: BrowseChip? = nil
    var homeContinuation: String? = nil
    var isLoadingMoreHome = false
    private var homeFetchGeneration: Int = 0

    var exploreSections: [MusicSection] = []
    var exploreContinuation: String? = nil
    var isLoadingMoreExplore = false

    var chartsSections: [MusicSection] = []
    var historySections: [MusicSection] = []
    var librarySections: [MusicSection] = []
    var searchSections: [MusicSection] = []
    var userPlaylists: [UserPlaylist] = []
    var likedVideoIds: Set<String> = []

    var queue: [MusicItem] = []
    var lyrics: LyricsData?

    var isLoadingHome = false
    var isLoadingExplore = false
    var isLoadingCharts = false
    var isLoadingHistory = false
    var isLoadingLibrary = false
    var isLoadingSearch = false
    var isLoadingDetail = false
    var errorMessage: String?

    private var lastFetchedVideoId: String = ""
    private var lastSignedInState: Bool = false
    private var likeMutationDates: [String: Date] = [:]
    private var hasStarted = false
    private var isShutDown = false

    // Unified async cache layer shared across Artists, Albums/Playlists, Songs, and Lyrics
    let cache = MusicCacheStore()

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let script = WKUserScript(
            source: BridgeScript.source,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(script)

        self.webView = WKWebView(frame: AppMetrics.hiddenWebViewFrame, configuration: config)
        super.init()

        self.webView.customUserAgent = AppConstants.safariUserAgent
        self.webView.navigationDelegate = self
        self.webView.uiDelegate = self
        self.webView.allowsBackForwardNavigationGestures = false

        let proxy = WeakScriptMessageHandler(target: self)
        config.userContentController.add(proxy, name: Bridge.handlerName)

        wireNowPlaying()
    }

    deinit {
        pathMonitor.cancel()
    }

    func startIfNeeded() {
        guard !hasStarted, !isShutDown else { return }
        hasStarted = true
        DiagnosticLogger.shared.info("Engine", "Starting YouTubeMusicEngine")
        startNetworkMonitoring()
        loadYouTubeMusic()
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        DiagnosticLogger.shared.info("Engine", "Shutting down YouTubeMusicEngine")
        pathMonitor.cancel()
        evalVoid(Bridge.pause)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Bridge.handlerName)
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
    }

    private func startNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkStatusChange(isOnline: online)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func handleNetworkStatusChange(isOnline: Bool) {
        let wasOffline = isOffline
        isOffline = !isOnline
        if wasOffline != isOffline {
            DiagnosticLogger.shared.info("Network", "Connectivity changed: isOnline=\(isOnline)")
        }

        if isOnline {
            if !isEngineLoaded {
                if !isEngineStarting || wasOffline {
                    loadYouTubeMusic()
                }
            } else if wasOffline {
                errorMessage = nil
                if homeSections.isEmpty && !isLoadingHome {
                    Task { await refreshHome() }
                }
            }
        } else {
            if !isEngineLoaded {
                isEngineStarting = false
                errorMessage = L10n.engineOffline
            } else if homeSections.isEmpty {
                errorMessage = L10n.engineOffline
            }
        }
    }

    private func wireNowPlaying() {
        nowPlaying.onPlay = { [weak self] in self?.play() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        nowPlaying.onNext = { [weak self] in self?.nextTrack() }
        nowPlaying.onPrevious = { [weak self] in self?.previousTrack() }
        nowPlaying.onSeek = { [weak self] seconds in self?.seek(to: seconds) }
    }

    func loadYouTubeMusic() {
        guard !isShutDown, let url = URL(string: YouTubeMusicConstants.origin) else { return }
        if isOffline {
            isEngineStarting = false
            errorMessage = L10n.engineOffline
            DiagnosticLogger.shared.warning("Engine", "loadYouTubeMusic skipped: offline")
            return
        }
        isEngineLoaded = false
        isEngineStarting = true
        errorMessage = nil
        DiagnosticLogger.shared.info("Engine", "Loading \(url.absoluteString)")
        webView.stopLoading()
        webView.load(URLRequest(url: url))
    }

    func openSignIn() {
        showSignInSheet = true
    }

    func presentCreatePlaylist(initialVideoId: String? = nil) {
        playlistEditorMode = .create(initialVideoId: initialVideoId)
    }

    func presentEditPlaylist(playlistId: String, title: String, description: String) {
        playlistEditorMode = .edit(playlistId: playlistId, title: title, description: description)
    }

    func handleGoogleSignInCompleted() {
        showSignInSheet = false
        homeSections = []
        homeContinuation = nil
        homeChips = []
        selectedHomeChip = nil
        loadYouTubeMusic()
    }

    func signOut() async {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let existing = await store.allCookies()
        for cookie in existing {
            if AppConstants.authCookieDomains.contains(where: { cookie.domain.contains($0) }) {
                await store.deleteCookie(cookie)
            }
        }
        playerState.accountName = ""
        playerState.accountEmail = ""
        playerState.accountAvatarURL = ""
        userPlaylists = []
        likedVideoIds = []
        homeSections = []
        homeContinuation = nil
        homeChips = []
        selectedHomeChip = nil
        cache.clearAll()
        loadYouTubeMusic()
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let host = webView.url?.host, host.contains(YouTubeMusicConstants.host) {
            self.isEngineLoaded = true
            self.isEngineStarting = false
            self.errorMessage = nil
            DiagnosticLogger.shared.info("WebView", "didFinish navigation host=\(host)")
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleWebViewNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleWebViewNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isShutDown else { return }
        logger.warning("WebContent process terminated; reloading YouTube Music session.")
        DiagnosticLogger.shared.warning("WebView", "WebContent process terminated; reloading session")
        isEngineLoaded = false
        isEngineStarting = false
        if !isOffline {
            loadYouTubeMusic()
        }
    }

    private func handleWebViewNavigationError(_ error: Error) {
        let nsError = error as NSError
        // Ignore normal cancellations (e.g. redirects or manual reloads)
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        isEngineLoaded = false
        isEngineStarting = false
        errorMessage = friendlyErrorMessage(for: error)
        DiagnosticLogger.shared.error("WebView", "Navigation error: \(nsError.domain)(\(nsError.code)) \(error.localizedDescription)")
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Keep OAuth / popups inside the same webview
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    // MARK: - Bridge Message Handling

    func handleBridgeMessage(type: String, payload: [String: Any]) {
        switch type {
        case Bridge.eventPlayerState:
            updatePlayerState(from: payload)
        case Bridge.eventEngineReady:
            isEngineLoaded = true
            isEngineStarting = false
            errorMessage = nil
            let signedIn = payload[PayloadKey.isSignedIn] as? Bool ?? false
            lastSignedInState = signedIn
            DiagnosticLogger.shared.info("Bridge", "engineReady signedIn=\(signedIn)")
            Task {
                if homeSections.isEmpty {
                    await refreshHome()
                }
                if signedIn {
                    if playerState.accountName.isEmpty {
                        await refreshAccountProfile()
                    }
                    if userPlaylists.isEmpty {
                        await refreshUserPlaylists()
                    }
                    if likedVideoIds.isEmpty {
                        await refreshLikedVideoIds()
                    }
                }
            }
        case Bridge.eventDiagnostic:
            let level = (payload["level"] as? String ?? "info").lowercased()
            let event = payload["event"] as? String ?? "unknown"
            let detail = payload["detail"] as? String ?? ""
            let msg = detail.isEmpty ? event : "\(event): \(detail)"
            switch level {
            case "error":
                DiagnosticLogger.shared.error("BridgeJS", msg)
            case "warn", "warning":
                DiagnosticLogger.shared.warning("BridgeJS", msg)
            default:
                DiagnosticLogger.shared.info("BridgeJS", msg)
            }
        default:
            break
        }
    }

    private func updatePlayerState(from dict: [String: Any]) {
        var next = playerState
        next.videoId = dict[PayloadKey.videoId] as? String ?? ""
        next.title = dict[PayloadKey.title] as? String ?? ""
        next.artist = dict[PayloadKey.artist] as? String ?? ""
        next.album = dict[PayloadKey.album] as? String ?? ""
        next.artworkURL = dict[PayloadKey.artworkURL] as? String ?? ""
        next.isPlaying = dict[PayloadKey.isPlaying] as? Bool ?? false
        let isBuffering = dict[PayloadKey.isBuffering] as? Bool ?? false
        let incomingTime = dict[PayloadKey.currentTime] as? Double ?? 0
        next.duration = dict[PayloadKey.duration] as? Double ?? 0
        next.volume = dict[PayloadKey.volume] as? Double ?? 100
        next.isShuffled = dict[PayloadKey.isShuffled] as? Bool ?? false
        next.isSignedIn = dict[PayloadKey.isSignedIn] as? Bool ?? false
        next.isReady = dict[PayloadKey.isReady] as? Bool ?? false

        let domArtistId = dict[PayloadKey.artistBrowseId] as? String ?? ""
        let domAlbumId = dict[PayloadKey.albumBrowseId] as? String ?? ""
        if !domArtistId.isEmpty {
            next.artistBrowseId = domArtistId
        } else if next.videoId != playerState.videoId {
            next.artistBrowseId = ""
        }
        if !domAlbumId.isEmpty {
            next.albumBrowseId = domAlbumId
        } else if next.videoId != playerState.videoId {
            next.albumBrowseId = ""
        }

        if let rep = dict[PayloadKey.repeatMode] as? String, let mode = RepeatMode(rawValue: rep) {
            next.repeatMode = mode
        }
        let domLikeStatus = (dict[PayloadKey.likeStatus] as? String).flatMap(LikeStatus.init(rawValue:))
        let hasRecentLikeMutation: Bool = {
            guard !next.videoId.isEmpty, let mutatedAt = likeMutationDates[next.videoId] else {
                return false
            }
            return Date().timeIntervalSince(mutatedAt) < 5.0
        }()

        if next.videoId.isEmpty {
            next.likeStatus = .indifferent
        } else if hasRecentLikeMutation {
            next.likeStatus = likedVideoIds.contains(next.videoId) ? .like : .indifferent
        } else if domLikeStatus == .like {
            next.likeStatus = .like
        } else if likedVideoIds.contains(next.videoId) {
            next.likeStatus = .like
        } else if let domLikeStatus {
            next.likeStatus = domLikeStatus
        } else if next.videoId != playerState.videoId {
            next.likeStatus = .indifferent
        }

        let nextClock = PlaybackClockAnchor(
            anchorTime: incomingTime,
            anchorDate: Date(),
            duration: next.duration,
            isRunning: next.isPlaying && !isBuffering
        )
        if nextClock.isRunning != playbackClock.isRunning
            || nextClock.duration != playbackClock.duration
            || abs(nextClock.anchorTime - playbackClock.currentTime(at: nextClock.anchorDate)) >= 0.45
            || next.videoId != playerState.videoId {
            playbackClock = nextClock
        }

        let previousState = playerState
        if next != playerState {
            playerState = next
            nowPlaying.update(with: next)
        }

        if next.videoId != previousState.videoId && !next.videoId.isEmpty {
            DiagnosticLogger.shared.info(
                "Player",
                "Track changed videoId=\(next.videoId) title=\"\(next.title)\" playing=\(next.isPlaying) duration=\(Int(next.duration))s"
            )
        } else if next.isPlaying != previousState.isPlaying {
            DiagnosticLogger.shared.info(
                "Player",
                "Playback state changed playing=\(next.isPlaying) videoId=\(next.videoId) time=\(String(format: "%.1f", incomingTime))s"
            )
        }

        if !next.videoId.isEmpty && !hasRecentLikeMutation && domLikeStatus == .like {
            likedVideoIds.insert(next.videoId)
        }

        // Detect sign-in transition (only once ytcfg is ready so transient navigations don't clobber state)
        if next.isReady && next.isSignedIn != lastSignedInState {
            lastSignedInState = next.isSignedIn
            if next.isSignedIn {
                Task {
                    await refreshHome()
                    await refreshAccountProfile()
                    await refreshUserPlaylists()
                    await refreshLikedVideoIds()
                }
            } else {
                playerState.accountName = ""
                playerState.accountEmail = ""
                playerState.accountAvatarURL = ""
                userPlaylists = []
                likedVideoIds = []
            }
        }

        // Refresh Up Next & Lyrics when track changes
        if !next.videoId.isEmpty && next.videoId != lastFetchedVideoId {
            lastFetchedVideoId = next.videoId
            Task {
                await refreshQueueAndLyrics(videoId: next.videoId)
            }
        }
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        evalVoid(Bridge.togglePlay)
    }

    func play() {
        evalVoid(Bridge.play)
    }

    func pause() {
        evalVoid(Bridge.pause)
    }

    func nextTrack() {
        evalVoid(Bridge.next)
    }

    func previousTrack() {
        evalVoid(Bridge.previous)
    }

    func seek(to seconds: Double) {
        playbackClock = PlaybackClockAnchor(
            anchorTime: seconds,
            anchorDate: Date(),
            duration: playerState.duration,
            isRunning: playbackClock.isRunning
        )
        evalVoid(Bridge.seek(seconds))
    }

    func setVolume(_ volume: Double) {
        let clamped = min(max(volume, 0), 100)
        playerState.volume = clamped
        evalVoid(Bridge.setVolume(clamped))
    }

    func adjustVolume(by delta: Double) {
        setVolume(playerState.volume + delta)
    }

    func isLiked(videoId: String?) -> Bool {
        guard let videoId, !videoId.isEmpty else { return false }
        if likedVideoIds.contains(videoId) {
            return true
        }
        if videoId == playerState.videoId {
            return playerState.likeStatus == .like
        }
        return false
    }

    func toggleLike() {
        let vid = playerState.videoId
        guard !vid.isEmpty else {
            logger.debug("toggleLike ignored: no active videoId")
            return
        }
        Task {
            _ = await toggleLikeTrack(videoId: vid)
        }
    }

    func likeTrack(videoId: String) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.likeTrack(videoIdJSON: jsString(videoId))
            )
            if result.ok {
                likedVideoIds.insert(videoId)
                if videoId == playerState.videoId && playerState.likeStatus != .like {
                    playerState.likeStatus = .like
                    nowPlaying.update(with: playerState)
                }
                lastMutatedPlaylistId = BrowseID.likedMusicPlaylist
                playlistMutationCounter += 1
                logger.info("Liked track \(videoId, privacy: .public)")
            } else {
                logger.error("likeTrack returned ok=false for \(videoId, privacy: .public)")
            }
            return result.ok
        } catch {
            logger.error("likeTrack failed for \(videoId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func unlikeTrack(videoId: String) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.unlikeTrack(videoIdJSON: jsString(videoId))
            )
            if result.ok {
                likedVideoIds.remove(videoId)
                if videoId == playerState.videoId && playerState.likeStatus == .like {
                    playerState.likeStatus = .indifferent
                    nowPlaying.update(with: playerState)
                }
                lastMutatedPlaylistId = BrowseID.likedMusicPlaylist
                playlistMutationCounter += 1
                logger.info("Unliked track \(videoId, privacy: .public)")
            } else {
                logger.error("unlikeTrack returned ok=false for \(videoId, privacy: .public)")
            }
            return result.ok
        } catch {
            logger.error("unlikeTrack failed for \(videoId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @discardableResult
    func toggleLikeTrack(videoId: String) async -> Bool {
        guard !videoId.isEmpty else { return false }
        let wasLiked = isLiked(videoId: videoId)
        likeMutationDates[videoId] = Date()
        if wasLiked {
            likedVideoIds.remove(videoId)
            if videoId == playerState.videoId {
                playerState.likeStatus = .indifferent
                nowPlaying.update(with: playerState)
            }
            let ok = await unlikeTrack(videoId: videoId)
            if !ok {
                likedVideoIds.insert(videoId)
                if videoId == playerState.videoId {
                    playerState.likeStatus = .like
                    nowPlaying.update(with: playerState)
                }
            }
            return ok
        } else {
            likedVideoIds.insert(videoId)
            if videoId == playerState.videoId {
                playerState.likeStatus = .like
                nowPlaying.update(with: playerState)
            }
            let ok = await likeTrack(videoId: videoId)
            if !ok {
                likedVideoIds.remove(videoId)
                if videoId == playerState.videoId {
                    playerState.likeStatus = .indifferent
                    nowPlaying.update(with: playerState)
                }
            }
            return ok
        }
    }

    func refreshLikedVideoIds() async {
        do {
            let ids: [String] = try await callAsyncBridge(Bridge.fetchLikedVideoIds())
            if !ids.isEmpty || likedVideoIds.isEmpty {
                likedVideoIds = Set(ids)
                syncCurrentTrackLikeStatus()
                logger.info("Loaded \(ids.count) liked video IDs")
            }
        } catch {
            logger.error("refreshLikedVideoIds failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func syncCurrentTrackLikeStatus() {
        guard !playerState.videoId.isEmpty else { return }
        if likedVideoIds.contains(playerState.videoId) && playerState.likeStatus != .like {
            playerState.likeStatus = .like
            nowPlaying.update(with: playerState)
        }
    }

    private func syncLikedHints(from sections: [MusicSection]) {
        for section in sections {
            syncLikedHints(from: section.items)
        }
    }

    private func syncLikedHints(from items: [MusicItem]) {
        var added = false
        for item in items {
            guard let vid = item.videoId, !vid.isEmpty, let liked = item.isLiked else { continue }
            if liked {
                if likedVideoIds.insert(vid).inserted {
                    added = true
                }
            }
        }
        if added {
            syncCurrentTrackLikeStatus()
        }
    }

    func toggleShuffle() {
        evalVoid(Bridge.toggleShuffle)
    }

    func cycleRepeat() {
        evalVoid(Bridge.cycleRepeat)
    }

    func play(videoId: String, playlistId: String? = nil, params: String? = nil) {
        DiagnosticLogger.shared.info(
            "Player",
            "play requested videoId=\(videoId) playlistId=\(playlistId ?? "nil")"
        )
        let vidJSON = jsString(videoId)
        let plJSON = playlistId.map { jsString($0) } ?? "null"
        let paramsJSON = params.map { jsString($0) } ?? "null"
        if playlistId != nil {
            lastFetchedVideoId = ""
        }
        evalVoid(Bridge.playVideo(videoIdJSON: vidJSON, playlistIdJSON: plJSON, paramsJSON: paramsJSON))
        if !videoId.isEmpty, playlistId != nil, videoId == playerState.videoId {
            Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                await refreshQueueAndLyrics(videoId: videoId)
            }
        }
    }

    func play(item: MusicItem) {
        if let vid = item.videoId {
            play(videoId: vid, playlistId: item.playlistId)
        } else if let pl = item.playlistId {
            play(videoId: "", playlistId: pl)
        }
    }

    func startRadio(forVideoId videoId: String) {
        guard !videoId.isEmpty else { return }
        play(videoId: videoId, playlistId: YouTubeMusicConstants.Prefix.trackRadio + videoId)
    }

    // MARK: - Content Fetching

    private func ensureEngineReadyOrReload() -> Bool {
        if isOffline {
            errorMessage = L10n.engineOffline
            return false
        }
        if !isEngineLoaded {
            if !isEngineStarting {
                loadYouTubeMusic()
            }
            return false
        }
        return true
    }

    func refreshHome(forceRefresh: Bool = true) async {
        guard ensureEngineReadyOrReload() else { return }
        homeFetchGeneration += 1
        let gen = homeFetchGeneration
        isLoadingHome = true
        isLoadingMoreHome = false
        defer { if homeFetchGeneration == gen { isLoadingHome = false } }

        let activeChip = selectedHomeChip
        let targetBrowseId = activeChip?.browseId ?? BrowseID.home
        let targetParams = activeChip?.params
        let extraPages = activeChip == nil ? 2 : 1
        do {
            let page = try await cache.loadBrowsePage(
                browseId: targetBrowseId,
                params: targetParams,
                forceRefresh: forceRefresh
            ) {
                try await self.fetchBrowsePage(
                    browseId: targetBrowseId,
                    params: targetParams,
                    maxContinuationPages: extraPages
                )
            }
            guard homeFetchGeneration == gen else { return }
            homeSections = page.sections
            if (activeChip == nil || homeChips.isEmpty) && !page.chips.isEmpty {
                homeChips = page.chips
            }
            homeContinuation = page.continuation
            errorMessage = nil
        } catch {
            if homeFetchGeneration == gen {
                errorMessage = friendlyErrorMessage(for: error)
            }
        }
    }

    func selectHomeChip(_ chip: BrowseChip) async {
        let previousChip = selectedHomeChip
        let isDeselecting = previousChip?.id == chip.id
        let nextChip: BrowseChip? = isDeselecting ? nil : chip
        let browseId = isDeselecting ? (chip.deselectBrowseId ?? BrowseID.home) : chip.browseId
        let params = isDeselecting ? chip.deselectParams : chip.params
        let extraPages = nextChip == nil ? 2 : 1

        selectedHomeChip = nextChip
        homeFetchGeneration += 1
        let gen = homeFetchGeneration
        isLoadingMoreHome = false

        // Instant smooth update from unified cache if fresh
        if let cached = cache.browsePage(browseId: browseId, params: params) {
            homeSections = cached.sections
            if (nextChip == nil || homeChips.isEmpty) && !cached.chips.isEmpty {
                homeChips = cached.chips
            }
            homeContinuation = cached.continuation
            isLoadingHome = false
            errorMessage = nil
            return
        }

        guard ensureEngineReadyOrReload() else {
            selectedHomeChip = previousChip
            return
        }

        isLoadingHome = true
        defer { if homeFetchGeneration == gen { isLoadingHome = false } }
        do {
            let page = try await cache.loadBrowsePage(
                browseId: browseId,
                params: params,
                forceRefresh: false
            ) {
                try await self.fetchBrowsePage(
                    browseId: browseId,
                    params: params,
                    maxContinuationPages: extraPages
                )
            }
            guard homeFetchGeneration == gen else { return }
            homeSections = page.sections
            if (nextChip == nil || homeChips.isEmpty) && !page.chips.isEmpty {
                homeChips = page.chips
            }
            homeContinuation = page.continuation
            errorMessage = nil
        } catch {
            if homeFetchGeneration == gen {
                selectedHomeChip = previousChip
                errorMessage = friendlyErrorMessage(for: error)
            }
        }
    }

    func loadMoreHome() async {
        guard !isLoadingMoreHome, let token = homeContinuation, !token.isEmpty else { return }
        let gen = homeFetchGeneration
        isLoadingMoreHome = true
        defer { if homeFetchGeneration == gen { isLoadingMoreHome = false } }
        let targetBrowseId = selectedHomeChip?.browseId ?? BrowseID.home
        let targetParams = selectedHomeChip?.params
        do {
            let payload = try await fetchBrowseContinuation(
                continuation: token,
                sectionOffset: (homeSections.count + 1) * 10
            )
            guard homeFetchGeneration == gen else { return }
            if !payload.sections.isEmpty {
                homeSections.append(contentsOf: payload.sections)
                cache.index(sections: payload.sections)
                cache.storeBrowsePage(
                    BrowsePagePayload(
                        chips: selectedHomeChip == nil ? homeChips : [],
                        sections: homeSections,
                        continuation: payload.continuation
                    ),
                    browseId: targetBrowseId,
                    params: targetParams
                )
            }
            homeContinuation = payload.continuation
        } catch {
            if homeFetchGeneration == gen {
                homeContinuation = nil
            }
        }
    }

    func refreshExplore(forceRefresh: Bool = true) async {
        guard ensureEngineReadyOrReload() else { return }
        isLoadingExplore = true
        defer { isLoadingExplore = false }
        do {
            let page = try await cache.loadBrowsePage(
                browseId: BrowseID.explore,
                params: nil,
                forceRefresh: forceRefresh
            ) {
                try await self.fetchBrowsePage(
                    browseId: BrowseID.explore,
                    params: nil,
                    maxContinuationPages: 1
                )
            }
            exploreSections = page.sections
            exploreContinuation = page.continuation
            errorMessage = nil
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
        }
    }

    func loadMoreExplore() async {
        guard !isLoadingMoreExplore, let token = exploreContinuation, !token.isEmpty else { return }
        isLoadingMoreExplore = true
        defer { isLoadingMoreExplore = false }
        do {
            let payload = try await fetchBrowseContinuation(
                continuation: token,
                sectionOffset: (exploreSections.count + 1) * 10
            )
            if !payload.sections.isEmpty {
                exploreSections.append(contentsOf: payload.sections)
                cache.index(sections: payload.sections)
                cache.storeBrowsePage(
                    BrowsePagePayload(
                        chips: [],
                        sections: exploreSections,
                        continuation: payload.continuation
                    ),
                    browseId: BrowseID.explore,
                    params: nil
                )
            }
            exploreContinuation = payload.continuation
        } catch {
            exploreContinuation = nil
        }
    }

    func fetchBrowsePage(
        browseId: String,
        params: String? = nil,
        maxContinuationPages: Int = 1
    ) async throws -> BrowsePagePayload {
        let paramsJSON = params.map { jsString($0) } ?? "null"
        return try await callAsyncBridge(
            Bridge.fetchBrowsePage(
                browseIdJSON: jsString(browseId),
                paramsJSON: paramsJSON,
                maxContinuationPages: maxContinuationPages
            )
        )
    }

    func fetchBrowseContinuation(
        continuation: String,
        sectionOffset: Int = 1000
    ) async throws -> BrowseContinuationPayload {
        try await callAsyncBridge(
            Bridge.fetchBrowseContinuation(
                continuationJSON: jsString(continuation),
                sectionOffset: sectionOffset
            )
        )
    }

    func refreshCharts() async {
        await fetchBrowseSections(
            browseId: BrowseID.charts,
            setLoading: { isLoadingCharts = $0 },
            applySections: { chartsSections = $0 }
        )
    }

    func refreshHistory() async {
        await fetchBrowseSections(
            browseId: BrowseID.history,
            setLoading: { isLoadingHistory = $0 },
            applySections: { historySections = $0 }
        )
    }

    func loadLibrary(browseId: String) async {
        await fetchBrowseSections(
            browseId: browseId,
            setLoading: { isLoadingLibrary = $0 },
            applySections: { librarySections = $0 }
        )
    }

    private func fetchBrowseSections(
        browseId: String,
        setLoading: (Bool) -> Void,
        applySections: ([MusicSection]) -> Void
    ) async {
        guard ensureEngineReadyOrReload() else { return }
        setLoading(true)
        defer { setLoading(false) }
        do {
            let sections: [MusicSection] = try await callAsyncBridge(
                Bridge.fetchBrowse(browseIdJSON: jsString(browseId))
            )
            applySections(sections)
            cache.index(sections: sections)
            errorMessage = nil
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
        }
    }

    func refreshAccountProfile() async {
        struct ProfilePayload: Decodable {
            let name: String
            let email: String
            let avatarURL: String
        }
        do {
            let profile: ProfilePayload = try await callAsyncBridge(Bridge.fetchAccountProfile)
            playerState.accountName = profile.name
            playerState.accountEmail = profile.email
            playerState.accountAvatarURL = profile.avatarURL
        } catch {
            // Non-fatal
        }
    }

    func refreshUserPlaylists() async {
        do {
            userPlaylists = try await callAsyncBridge(Bridge.fetchUserPlaylists)
        } catch {
            // Non-fatal if signed out
        }
    }

    // MARK: - Playlist Editing (Create / Rename / Add / Remove / Delete)

    func createPlaylist(
        title: String,
        description: String = "",
        privacyStatus: String = YouTubeMusicConstants.defaultPrivacyStatus,
        initialVideoId: String? = nil
    ) async -> String? {
        struct CreatePayload: Decodable {
            let playlistId: String
            let browseId: String
        }
        let videoIdsJS = initialVideoId.map { "[\(jsString($0))]" } ?? "[]"
        do {
            let result: CreatePayload = try await callAsyncBridge(
                Bridge.createPlaylist(
                    titleJSON: jsString(title),
                    descriptionJSON: jsString(description),
                    privacyJSON: jsString(privacyStatus),
                    videoIdsJS: videoIdsJS
                )
            )
            guard !result.browseId.isEmpty else { return nil }
            await refreshUserPlaylists()
            return result.browseId
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
            return nil
        }
    }

    func editPlaylistMetadata(
        playlistId: String,
        title: String,
        description: String,
        privacyStatus: String? = nil
    ) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        let privacyJS = privacyStatus.map { jsString($0) } ?? "null"
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.editPlaylistMetadata(
                    playlistIdJSON: jsString(playlistId),
                    titleJSON: jsString(title),
                    descriptionJSON: jsString(description),
                    privacyJSON: privacyJS
                )
            )
            if result.ok {
                cache.invalidateCollection(playlistId)
                lastMutatedPlaylistId = playlistId
                playlistMutationCounter += 1
                await refreshUserPlaylists()
            }
            return result.ok
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
            return false
        }
    }

    func addTrackToPlaylist(playlistId: String, videoId: String) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.addTrackToPlaylist(
                    playlistIdJSON: jsString(playlistId),
                    videoIdJSON: jsString(videoId)
                )
            )
            if result.ok {
                cache.invalidateCollection(playlistId)
                lastMutatedPlaylistId = playlistId
                playlistMutationCounter += 1
            }
            return result.ok
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
            return false
        }
    }

    func removeTrackFromPlaylist(playlistId: String, videoId: String, setVideoId: String) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.removeTrackFromPlaylist(
                    playlistIdJSON: jsString(playlistId),
                    videoIdJSON: jsString(videoId),
                    setVideoIdJSON: jsString(setVideoId)
                )
            )
            if result.ok {
                cache.invalidateCollection(playlistId)
                lastMutatedPlaylistId = playlistId
                playlistMutationCounter += 1
            }
            return result.ok
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
            return false
        }
    }

    func deletePlaylist(playlistId: String) async -> Bool {
        struct OkPayload: Decodable { let ok: Bool }
        do {
            let result: OkPayload = try await callAsyncBridge(
                Bridge.deletePlaylist(playlistIdJSON: jsString(playlistId))
            )
            if result.ok {
                let normalized = MusicCacheStore.normalizeCollectionBrowseId(playlistId)
                cache.invalidateCollection(normalized)
                userPlaylists.removeAll { $0.id == normalized || $0.id == playlistId }
            }
            return result.ok
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
            return false
        }
    }

    func search(query: String, filter: SearchFilter) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchSections = []
            return
        }
        isLoadingSearch = true
        defer { isLoadingSearch = false }
        do {
            let paramsJS = filter.innertubeParams.map { jsString($0) } ?? "null"
            let sections: [MusicSection] = try await callAsyncBridge(
                Bridge.fetchSearch(queryJSON: jsString(trimmed), paramsJSON: paramsJS)
            )
            searchSections = sections
            cache.index(sections: sections)
            syncLikedHints(from: sections)
            errorMessage = nil
        } catch {
            errorMessage = friendlyErrorMessage(for: error)
        }
    }

    func fetchArtist(browseId: String, forceRefresh: Bool = false) async -> ArtistDetail? {
        isLoadingDetail = true
        defer { isLoadingDetail = false }
        return await cache.loadArtist(browseId: browseId, forceRefresh: forceRefresh) { [weak self] key in
            guard let self else { return nil }
            do {
                let detail: ArtistDetail = try await self.callAsyncBridge(
                    Bridge.fetchArtist(browseIdJSON: self.jsString(key))
                )
                self.errorMessage = nil
                return detail
            } catch {
                self.errorMessage = self.friendlyErrorMessage(for: error)
                return nil
            }
        }
    }

    func fetchCollection(browseId: String, forceRefresh: Bool = false) async -> CollectionDetail? {
        isLoadingDetail = true
        defer { isLoadingDetail = false }
        return await cache.loadCollection(browseId: browseId, forceRefresh: forceRefresh) { [weak self] key in
            guard let self else { return nil }
            do {
                let detail: CollectionDetail = try await self.callAsyncBridge(
                    Bridge.fetchCollection(browseIdJSON: self.jsString(key))
                )
                if key == BrowseID.likedMusicPlaylist {
                    for track in detail.tracks {
                        if let vid = track.videoId, !vid.isEmpty {
                            self.likedVideoIds.insert(vid)
                        }
                    }
                    self.syncCurrentTrackLikeStatus()
                } else {
                    self.syncLikedHints(from: detail.tracks)
                }
                self.errorMessage = nil
                return detail
            } catch {
                self.errorMessage = self.friendlyErrorMessage(for: error)
                return nil
            }
        }
    }

    func refreshQueueAndLyrics(videoId: String) async {
        struct TimedLinePayload: Decodable {
            let text: String
            let startTime: Double?
        }
        struct LyricsPayload: Decodable {
            let lines: [String]
            let timedLines: [TimedLinePayload]?
            let source: String
        }
        struct QueueLyricsResponse: Decodable {
            let queue: [MusicItem]
            let lyrics: LyricsPayload?
            let likeStatus: String?
        }

        // Clear stale lyrics immediately when switching songs, or restore from shared cache
        if let cachedLyrics = cache.cachedLyrics(for: videoId) {
            lyrics = cachedLyrics
        } else if lastFetchedVideoId == videoId {
            lyrics = nil
        }

        do {
            let response: QueueLyricsResponse = try await callAsyncBridge(
                Bridge.fetchQueueAndLyrics(videoIdJSON: jsString(videoId))
            )
            queue = response.queue
            cache.index(items: response.queue)

            if let ls = response.likeStatus,
               let status = LikeStatus(rawValue: ls),
               playerState.videoId == videoId {
                let isRecentlyMutated = likeMutationDates[videoId].map { Date().timeIntervalSince($0) < 5.0 } ?? false
                if !isRecentlyMutated {
                    if status == .like {
                        likedVideoIds.insert(videoId)
                        playerState.likeStatus = .like
                        nowPlaying.update(with: playerState)
                    } else if status == .dislike {
                        likedVideoIds.remove(videoId)
                        playerState.likeStatus = .dislike
                        nowPlaying.update(with: playerState)
                    }
                }
            }

            // Enrich active track's artistBrowseId & albumBrowseId from queue + shared track cache
            let active = response.queue.first(where: { $0.videoId == videoId }).map { cache.enrich($0) }
                ?? cache.track(for: videoId)
            if let active {
                if playerState.artistBrowseId.isEmpty, let aid = active.artistBrowseId {
                    playerState.artistBrowseId = aid
                }
                if playerState.albumBrowseId.isEmpty, let alid = active.albumBrowseId {
                    playerState.albumBrowseId = alid
                }
            }

            if let l = response.lyrics {
                if let timed = l.timedLines, timed.contains(where: { $0.startTime != nil }) {
                    let synced = LyricsData(
                        lines: timed.enumerated().map { idx, item in
                            LyricLine(id: idx, text: item.text, startTime: item.startTime)
                        },
                        source: l.source
                    )
                    lyrics = synced
                    cache.storeLyrics(synced, for: videoId)
                    return
                } else {
                    lyrics = LyricsData(
                        lines: l.lines.enumerated().map { idx, text in
                            LyricLine(id: idx, text: text, startTime: nil)
                        },
                        source: l.source
                    )
                }
            } else {
                lyrics = nil
            }
        } catch {
            // Keep existing queue if fetch fails
        }

        // Upgrade plain or missing lyrics to real-time synced LRC lyrics via LRCLIB
        if cache.cachedLyrics(for: videoId)?.isSynced == true { return }
        let title = playerState.title
        let artist = playerState.artist
        let duration = playerState.duration
        if !title.isEmpty,
           let synced = await SyncedLyricsProvider.fetchSyncedLyrics(
               title: title,
               artist: artist,
               duration: duration
           ),
           playerState.videoId == videoId {
            lyrics = synced
            cache.storeLyrics(synced, for: videoId)
        } else if let current = lyrics {
            cache.storeLyrics(current, for: videoId)
        }
    }

    // MARK: - JS Execution Helpers

    private func evalVoid(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    private func callAsyncBridge<T: Decodable>(_ functionBody: String) async throws -> T {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                let result = try await webView.callAsyncJavaScript(
                    functionBody,
                    arguments: [:],
                    in: nil,
                    contentWorld: .page
                )
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8) else {
                    throw NSError(
                        domain: Bridge.errorDomain,
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: L10n.engineUnexpectedResponse]
                    )
                }
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                lastError = error
                if attempt == 0 {
                    // Retry once after a brief pause in case a WebView navigation interrupted JS
                    try? await Task.sleep(for: .milliseconds(AppConstants.bridgeRetryDelayMilliseconds))
                }
            }
        }
        throw lastError ?? NSError(
            domain: Bridge.errorDomain,
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: L10n.engineRequestFailed]
        )
    }

    private func friendlyErrorMessage(for error: Error) -> String {
        if isOffline {
            return L10n.engineOffline
        }

        let nsError = error as NSError

        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorTimedOut,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorInternationalRoamingOff,
                 NSURLErrorDataNotAllowed:
                return L10n.engineLoadFailed
            default:
                break
            }
        }

        if nsError.domain == WKError.errorDomain,
           nsError.code == WKError.javaScriptExceptionOccurred.rawValue {
            let jsMessage = (nsError.userInfo["WKJavaScriptExceptionMessage"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = jsMessage.lowercased()

            if lowered.contains("load failed")
                || lowered.contains("failed to fetch")
                || lowered.contains("networkerror")
                || lowered.contains("offline")
                || lowered.contains("the internet connection appears to be offline") {
                return L10n.engineLoadFailed
            }

            if lowered.contains("__lollipop")
                || lowered.contains("still initializing")
                || lowered.contains("undefined is not an object") {
                return isEngineStarting ? L10n.engineConnecting : L10n.engineLoadFailed
            }

            if !jsMessage.isEmpty {
                return jsMessage
            }
            return L10n.engineLoadFailed
        }

        if !isEngineLoaded {
            return L10n.engineLoadFailed
        }

        return error.localizedDescription
    }

    private func jsString(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "\"\""
    }
}
