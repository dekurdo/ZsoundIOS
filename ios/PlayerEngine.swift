// Zsound iOS: playback engine with AVPlayer, network-adaptive quality, lock-screen controls, prefetch, radio & sleep timer.
import AVFoundation
import Combine
import MediaPlayer
import Network
import os
import UIKit

private struct SavedSession: Codable {
    let queue: [Track]
    let index: Int
    let time: Double
    let source: PlaySource?

    init(queue: [Track], index: Int, time: Double, source: PlaySource?) {
        self.queue = queue
        self.index = index
        self.time = time
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queue = try c.decodeIfPresent([Track].self, forKey: .queue) ?? []
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        time = try c.decodeIfPresent(Double.self, forKey: .time) ?? 0
        source = try c.decodeIfPresent(PlaySource.self, forKey: .source)
    }
}

struct AudioOutputDevice: Equatable, Sendable {
    let name: String
    let symbolName: String
    let isExternal: Bool
    let isWiredHiRes: Bool

    static func detectCurrent() -> AudioOutputDevice {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let out = outputs.first else {
            return AudioOutputDevice(name: "Haut-parleur iPhone", symbolName: "iphone", isExternal: false, isWiredHiRes: false)
        }
        let rawName = out.portName.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = rawName.lowercased()
        switch out.portType {
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            let symbol: String
            if low.contains("airpods max") {
                symbol = "airpodsmax"
            } else if low.contains("airpods pro") {
                symbol = "airpodspro"
            } else if low.contains("airpods") {
                symbol = "airpods"
            } else if low.contains("beats") || low.contains("casque") || low.contains("headphone")
                        || low.contains("sony") || low.contains("bose") || low.contains("wh-") || low.contains("qc") {
                symbol = "headphones"
            } else {
                symbol = "hifispeaker.fill"
            }
            return AudioOutputDevice(name: rawName.isEmpty ? "Bluetooth" : rawName, symbolName: symbol, isExternal: true, isWiredHiRes: false)
        case .airPlay:
            return AudioOutputDevice(name: rawName.isEmpty ? "AirPlay" : rawName, symbolName: "airplayaudio", isExternal: true, isWiredHiRes: false)
        case .carAudio:
            return AudioOutputDevice(name: rawName.isEmpty ? "CarPlay" : rawName, symbolName: "car.fill", isExternal: true, isWiredHiRes: false)
        case .usbAudio:
            return AudioOutputDevice(name: rawName.isEmpty ? "DAC USB" : rawName, symbolName: "cable.connector", isExternal: true, isWiredHiRes: true)
        case .headphones, .headsetMic, .lineOut:
            return AudioOutputDevice(name: rawName.isEmpty ? "Casque filaire" : rawName, symbolName: "headphones", isExternal: true, isWiredHiRes: true)
        default:
            return AudioOutputDevice(name: "Haut-parleur iPhone", symbolName: "iphone", isExternal: false, isWiredHiRes: false)
        }
    }
}

@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

@MainActor
final class PlayerEngine: ObservableObject {
    let clock = PlaybackClock()

    @Published var queue: [Track] = [] {
        // Tracks added by hand always play before the rest of the playlist or radio.
        didSet { pinManualQueueFirst() }
    }
    @Published var index: Int = -1 {
        didSet { pruneManualQueue() }
    }
    /// Ids of upcoming tracks the user added by hand (Lire ensuite / Ajouter à la file).
    @Published private(set) var manualQueueIds: Set<String> = []
    @Published var current: Track?
    @Published var source: PlaySource?
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var isBuffering: Bool = false
    @Published var trackChangeDirection: Int = 1
    @Published var isBuildingMix: Bool = false

    var currentTime: Double {
        get { clock.currentTime }
        set { clock.currentTime = newValue }
    }
    var duration: Double {
        get { clock.duration }
        set { clock.duration = newValue }
    }
    @Published var shuffle: Bool {
        didSet { UserDefaults.standard.set(shuffle, forKey: "zs.shuffle") }
    }
    @Published var repeatMode: RepeatMode {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "zs.repeat") }
    }
    @Published var streamMeta: StreamMeta?
    @Published var toastMessage: String?
    @Published var sleepTimerEnd: Date?
    @Published var sleepAtEndOfTrack: Bool = false
    @Published var sleepRemainingText: String?

    @Published private(set) var isCellular: Bool = false
    @Published private(set) var isConstrained: Bool = false
    @Published private(set) var isOnline: Bool = true
    @Published private(set) var isCurrentTrackCached: Bool = false
    @Published private(set) var networkLabel: String = "Wi-Fi"
    @Published private(set) var outputDevice: AudioOutputDevice = AudioOutputDevice.detectCurrent()

    let dsp = LiveAudioDSP()

    private let library: LibraryStore
    private let offline: OfflineStore
    private var activePlayer = AVPlayer()
    private var standbyPlayer = AVPlayer()
    private var previousPlayer = AVPlayer()
    private let monitor = NWPathMonitor()
    private var originalOrder: [Track]?
    private var streamCache: [String: ResolvedStream] = [:]
    private var inflightResolves: [String: Task<ResolvedStream, Error>] = [:]
    private var prewarmedIds = Set<String>()
    private var prefetchedId: String?
    private var radioSeededId: String?
    private var radioLoading = false
    private var radioTask: Task<Void, Never>?
    private var statusWatch: AnyCancellable?
    private var standbyStatusWatch: AnyCancellable?
    private var previousStatusWatch: AnyCancellable?
    private var timeObserver: Any?
    private var toastTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var standbyLoadTask: Task<Void, Never>?
    private var previousLoadTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var mixBuildTask: Task<[Track], Never>?
    private var sleepTimer: Timer?
    private var crossfadeTimer: Timer?
    private var crossfadeStart: Date?
    private var crossfadeDuration: Double = 0
    private var outgoingStartVolume: Float = 1.0
    private var isCrossfading = false
    private var activeLoudnessDb: Double?
    private var outgoingLoudnessDb: Double?
    private var activeResourceLoader: ZSAudioResourceLoaderDelegate?
    private var wasPlayingBeforeInterruption = false
    private var retryAttempt = 0
    private let maxRetries = 8 // silent retries on a weak network before the player stops and says so
    private var retryTask: Task<Void, Never>?
    private var downgradedForWeakNetwork = false
    private var activeAuthoritativeDuration: Double?
    private var standbyTrack: Track?
    private var standbyIndex: Int?
    private var standbyStreamMeta: StreamMeta?
    private var standbyLoudnessDb: Double?
    private var standbyAuthoritativeDuration: Double?
    private var previousTrack: Track?
    private var previousIndex: Int?
    private var previousStreamMeta: StreamMeta?
    private var previousLoudnessDb: Double?
    private var previousAuthoritativeDuration: Double?
    private var lastSecondCounted: Int = -1
    private var listenedTrack: Track?
    private var listenedSeconds: Int = 0
    private var resumeAtOnFirstPlay: Double = 0
    private var currentArtworkImage: UIImage?
    private var loadedTrackId: String?
    private var rateLimitedUntil: Date?
    private var session = SessionContext()
    private var prefetchTasks: [Task<Void, Never>] = []
    /// True while the standby deck is scheduled to start on the exact end of the current track.
    private var gaplessArmed = false
    /// Time To First Audio of the current start: when it was asked, what plays, and the position it starts from.
    private var ttfa: (asked: Date, kind: String, from: Double)?
    private static let ttfaLog = Logger(subsystem: "app.zsound", category: "TTFA")
    private static let errorLog = Logger(subsystem: "app.zsound", category: "Player")

    init(library: LibraryStore, offline: OfflineStore) {
        self.library = library
        self.offline = offline
        self.shuffle = UserDefaults.standard.bool(forKey: "zs.shuffle")
        let repRaw = UserDefaults.standard.string(forKey: "zs.repeat") ?? RepeatMode.off.rawValue
        self.repeatMode = RepeatMode(rawValue: repRaw) ?? .off

        configureAudioSession()
        configureRemoteCommands()
        configureObservers()
        startNetworkMonitor()
        restoreSession()
        activePlayer.automaticallyWaitsToMinimizeStalling = false
        standbyPlayer.automaticallyWaitsToMinimizeStalling = false
        previousPlayer.automaticallyWaitsToMinimizeStalling = false
        syncDSP()
        refreshAudioOutputRoute()
    }

    private var effectiveCrossfadeSeconds: Double {
        library.crossfadeSeconds
    }

    func onCrossfadeSettingChanged() {
        if library.crossfadeSeconds > 0, isPlaying, repeatMode != .one {
            if let nextIdx = nextCrossfadeIndex(), standbyIndex != nextIdx {
                prepareStandbyDeck(for: nextIdx)
            }
        } else if library.crossfadeSeconds <= 0, isCrossfading {
            finishCrossfade()
        }
    }

    deinit {
        if let obs = timeObserver {
            activePlayer.removeTimeObserver(obs)
        }
        crossfadeTimer?.invalidate()
        fallbackTask?.cancel()
        previousLoadTask?.cancel()
        monitor.cancel()
    }

    func syncDSP() {
        dsp.update(
            eqEnabled: library.eqEnabled,
            bandsDb: library.eqBands,
            bassBoostDb: library.bassBoostDb,
            monoAudio: library.monoAudio
        )
        dsp.updateZSQualityEnhancement(library.zsQualityEnhancement)
        dsp.updateZSProfile(library.zsQualityProfile)
        dsp.updateNormalization(library.normalizeVolume)
    }

    func applyPlaybackSpeed() {
        if isPlaying {
            activePlayer.rate = Float(library.playbackSpeed)
        }
        updateLockScreen()
    }

    // MARK: - Setup

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        let route = AudioOutputDevice.detectCurrent()
        outputDevice = route
        try? session.setPreferredSampleRate(route.isWiredHiRes ? 96000 : 48000)
        try? session.setPreferredIOBufferDuration(0.005)
    }

    func refreshAudioOutputRoute() {
        let route = AudioOutputDevice.detectCurrent()
        if route != outputDevice {
            outputDevice = route
        }
        try? AVAudioSession.sharedInstance().setPreferredSampleRate(route.isWiredHiRes ? 96000 : 48000)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.seekBackwardCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false

        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.setPlaying(true) }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.setPlaying(false) }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            let pos = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            Task { @MainActor in self?.seek(to: pos) }
            return .success
        }
    }

    private func configureObservers() {
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self, item === self.activePlayer.currentItem else { return }
                self.handleTrackEnded()
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            Task { @MainActor in
                self?.refreshAudioOutputRoute()
                if reasonRaw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    self?.setPlaying(false)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self,
                      item === self.activePlayer.currentItem,
                      self.isPlaying,
                      let cur = self.current else { return }
                self.isBuffering = true
                self.scheduleSilentExponentialRetry(for: cur, resumeAt: max(0, self.currentTime))
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.configureAudioSession()
                self?.refreshAudioOutputRoute()
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if typeRaw == AVAudioSession.InterruptionType.began.rawValue {
                Task { @MainActor in
                    guard let self else { return }
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.setPlaying(false)
                }
            } else if typeRaw == AVAudioSession.InterruptionType.ended.rawValue {
                let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
                Task { @MainActor in
                    guard let self else { return }
                    if shouldResume && self.wasPlayingBeforeInterruption {
                        self.setPlaying(true)
                    }
                    self.wasPlayingBeforeInterruption = false
                }
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = activePlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tickTime(time.seconds) }
        }

        for note in [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ] {
            NotificationCenter.default.addObserver(forName: note, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.saveSession() }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            ImageLoader.memoryCache.removeAllObjects()
            DominantColorCache.clear()
            Task { @MainActor in
                self?.clearPreviousDeck()
                self?.prewarmedIds.removeAll()
                self?.streamCache.removeAll()
            }
            Task { await ZsoundAudioDiskCache.shared.trimForMemoryPressure() }
        }
    }

    private func startNetworkMonitor() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let wasOffline = !self.isOnline
                let nowOnline = (path.status == .satisfied)
                self.isOnline = nowOnline
                self.isCellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
                self.isConstrained = path.isConstrained || path.isExpensive
                if !nowOnline {
                    self.networkLabel = "Hors ligne"
                } else if path.usesInterfaceType(.wifi) {
                    self.networkLabel = "Wi-Fi"
                } else if path.usesInterfaceType(.cellular) {
                    self.networkLabel = "Cellulaire"
                } else {
                    self.networkLabel = "Réseau"
                }

                // Auto-recovery on reconnect and automatic return to ZS Quality when network stabilizes
                if nowOnline && (wasOffline || (self.downgradedForWeakNetwork && !self.isConstrained)) {
                    if let cur = self.current {
                        if wasOffline && self.isPlaying && (self.isBuffering || self.activePlayer.currentItem?.status == .failed) {
                            self.retryAttempt = 0
                            self.scheduleSilentExponentialRetry(for: cur, resumeAt: max(0, self.currentTime))
                        } else if self.downgradedForWeakNetwork && !self.isCurrentTrackCached && !self.isConstrained && !self.isCellular {
                            self.downgradedForWeakNetwork = false
                            self.loadTask?.cancel()
                            let resume = max(0, self.currentTime)
                            self.loadTask = Task { [weak self] in
                                await self?.loadAndPlay(track: cur, resumeAt: resume, isRetry: true)
                            }
                        }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.zsound.net"))
    }

    /// A track starts on a small buffer; once it plays, a deep reserve carries it through tunnels and dead zones.
    private func deepenBuffer() {
        let wanted = (isCellular || isConstrained) ? 90.0 : 45.0
        guard let item = activePlayer.currentItem, item.preferredForwardBufferDuration < wanted else { return }
        item.preferredForwardBufferDuration = wanted
    }

    private func scheduleSilentExponentialRetry(for track: Track, resumeAt: Double) {
        // Offline: keep the attempts for later, the path monitor resumes playback on reconnect.
        guard isOnline else {
            isBuffering = true
            return
        }
        guard retryAttempt < maxRetries else {
            isLoading = false
            isBuffering = false
            isPlaying = false
            showToast("Connexion instable · Réessaie dans un instant")
            updateLockScreen()
            return
        }
        // Expired or refused address (403, 410): a new one is fetched at once. Otherwise 1, 2, 4 then every 8 s (about 45 s in all).
        let refused = activePlayer.currentItem?.status == .failed
        if refused { logFailure("lecture", activePlayer.currentItem) }
        let delaySeconds = refused && retryAttempt == 0 ? 0 : min(8, pow(2.0, Double(retryAttempt)))
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.current?.id == track.id else { return }
            if self.loadedTrackId == track.id,
               let item = self.activePlayer.currentItem,
               item.status == .readyToPlay, item.isPlaybackLikelyToKeepUp {
                self.retryAttempt = 0
                self.isBuffering = false
                if self.isPlaying { self.activePlayer.playImmediately(atRate: Float(self.library.playbackSpeed)) }
                return
            }
            if refused {
                self.streamCache.removeAll()
                await ZsoundAudioExtractor.shared.onRefused()
            } else {
                self.streamCache.removeValue(forKey: track.id)
                await ZsoundAudioExtractor.shared.evict(videoId: track.id)
            }
            await self.loadAndPlay(track: track, resumeAt: max(resumeAt, self.currentTime), isRetry: true)
        }
    }

    private func logFailure(_ place: String, _ item: AVPlayerItem?) {
        let code = item?.errorLog()?.events.last?.errorStatusCode ?? 0
        let reason = item?.error?.localizedDescription ?? "-"
        Self.errorLog.error("Erreur \(place, privacy: .public) : \(reason, privacy: .public), code \(code)")
    }

    // MARK: - Playback API

    func playList(_ tracks: [Track], startAt: Int = 0, source: PlaySource? = nil, shuffle overrideShuffle: Bool? = nil) {
        guard !tracks.isEmpty else { return }
        Haptics.light()
        cancelCrossfade()
        cancelRadioTopUp()
        mixBuildTask?.cancel()
        mixBuildTask = nil
        isBuildingMix = false
        self.source = source
        if let overrideShuffle { self.shuffle = overrideShuffle }
        let safeIndex = tracks.indices.contains(startAt) ? startAt : 0

        if shuffle {
            originalOrder = tracks
            let chosen = tracks[safeIndex]
            let rest = tracks.enumerated().filter { $0.offset != safeIndex }.map { $0.element }.shuffled()
            queue = [chosen] + rest
            playAt(0)
            if library.smartShuffle {
                applySmartShuffle(seed: chosen)
            }
        } else {
            originalOrder = nil
            queue = tracks
            playAt(safeIndex)
        }
    }

    /// Plays `seed` immediately, then builds a full 30-track ZS Algorithm mix around it in the background.
    func playMix(from seed: Track, title: String? = nil) {
        Haptics.light()
        cancelCrossfade()
        cancelRadioTopUp()
        mixBuildTask?.cancel()
        self.source = PlaySource(title: title ?? "Mix \(seed.title)", kind: .radio, id: seed.id)
        self.shuffle = false
        self.originalOrder = nil
        if library.offlineMode {
            isBuildingMix = false
            let localOthers = offline.tracks.filter { $0.id != seed.id && !library.isDisliked($0.id) }
            let ranked = ZSAlgorithm.rerankRemainingQueue(localOthers, profile: library.listenerProfile(session: session))
            self.queue = [seed] + ranked.prefix(29)
            playAt(0)
            return
        }
        isBuildingMix = true
        self.queue = [seed]
        playAt(0)
        mixBuildTask = Task { [weak self] in
            guard let self else { return [] }
            defer { self.isBuildingMix = false }
            let profile = library.listenerProfile(session: session)
            let mix = await YouTube.buildMix(
                seed: seed,
                profile: profile,
                recommendationState: library.recommendationState,
                liked: library.likes,
                recent: library.recents,
                mode: library.algoMode,
                limit: 30
            )
            guard !Task.isCancelled, current?.id == seed.id, !mix.isEmpty else { return [] }
            let added = AudioVersionFilter.newSongs(mix, existing: queue)
            if !added.isEmpty {
                queue.append(contentsOf: added)
                triggerProactivePreload()
            }
            return added
        }
    }

    func playAt(_ i: Int, autoplay: Bool = true, resumeAt: Double = 0, direction: Int = 1) {
        guard queue.indices.contains(i) else { return }
        cancelCrossfade()
        clearPreviousDeck()
        loadTask?.cancel()
        loadTask = nil
        retryTask?.cancel()
        retryAttempt = 0
        fallbackTask?.cancel()
        fallbackTask = nil
        commitListen()
        trackChangeDirection = direction
        index = i
        let track = officialized(queue[i])
        if queue[i] != track { queue[i] = track }
        current = track
        listenedTrack = track
        listenedSeconds = 0
        currentTime = resumeAt
        duration = knownSeconds(track)
        activeAuthoritativeDuration = duration > 0 ? duration : nil
        ttfa = autoplay ? (asked: Date(), kind: "flux", from: resumeAt) : nil
        lastSecondCounted = -1
        resumeAtOnFirstPlay = 0
        currentArtworkImage = nil
        activeLoudnessDb = nil
        session.playedIds.insert(track.id)
        let pa = ZSAlgorithm.primaryArtist(track)
        if !pa.isEmpty {
            session.seedArtists = ([pa] + session.seedArtists.filter { $0 != pa }).prefix(4).map { $0 }
        }

        activePlayer.pause()
        activePlayer.replaceCurrentItem(with: nil)
        loadedTrackId = nil
        // 0 ms optimistic visual feedback so Play/Pause and controls never flash during resolution
        isPlaying = autoplay
        isLoading = autoplay
        isBuffering = autoplay
        streamMeta = nil
        updateLockScreen()

        if !autoplay {
            saveSession()
            return
        }

        library.recordTrackPlay(track)
        saveSession()
        if !isBuildingMix {
            topUpRadioIfNeeded()
        }

        loadTask = Task { [weak self] in
            await self?.loadAndPlay(track: track, resumeAt: resumeAt, isRetry: false)
        }
    }

    private func preloadAssetKeys(_ asset: AVURLAsset) async {
        _ = try? await asset.load(.isPlayable, .duration, .tracks)
    }

    private func loadAndPlay(track: Track, resumeAt: Double, isRetry: Bool = false) async {
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "ZsoundResolve")
        defer { UIApplication.shared.endBackgroundTask(bgTask) }

        do {
            // 1. Offline-first: play verified local file immediately (0 data, instant start)
            if let localURL = offline.localAudioURL(for: track.id),
               let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
               (attrs[.size] as? Int64 ?? 0) > 1024 {
                ttfa?.kind = "cache"
                let entry = offline.entry(for: track.id)
                let quality = entry.flatMap { AudioQuality(rawValue: $0.qualityRaw) } ?? library.downloadQuality
                await playLocalFile(
                    track: track,
                    localURL: localURL,
                    resumeAt: resumeAt,
                    quality: quality,
                    codec: entry?.codec ?? "AAC",
                    kbps: entry?.kbps ?? 256,
                    sampleRate: entry?.sampleRate ?? 44100,
                    bitDepth: entry?.bitDepth,
                    loudnessDb: nil,
                    networkLabel: "Hors-ligne"
                )
                return
            }

            // 2. Local LRU audio disk cache: 0 ms instant replay with zero network
            if let diskHit = await ZsoundAudioDiskCache.shared.cachedFile(for: ZSOfficialAudio.id(for: track.id)) {
                ttfa?.kind = "cache"
                if ZSOfficialAudio.ref(for: track.id) == nil, !library.offlineMode {
                    // Plays at once; learns the official song in the background for the next time.
                    Task(priority: .utility) { [weak self] in _ = try? await self?.resolveCached(for: track) }
                }
                let entry = diskHit.entry
                let quality = AudioQuality(rawValue: entry.qualityRaw) ?? .zs
                await playLocalFile(
                    track: track,
                    localURL: diskHit.url,
                    resumeAt: resumeAt,
                    quality: quality,
                    codec: entry.codec,
                    kbps: entry.kbps,
                    sampleRate: entry.sampleRate,
                    bitDepth: entry.bitDepth,
                    loudnessDb: entry.loudnessDb,
                    networkLabel: "Cache local"
                )
                return
            }

            if library.offlineMode {
                isLoading = false
                isBuffering = false
                isPlaying = false
                showToast("Mode hors-ligne actif · Titre non téléchargé")
                updateLockScreen()
                return
            }

            let resolved = try await resolveCached(for: track, urgent: true)
            guard !Task.isCancelled, current?.id == track.id else { return }
            if AudioVersionFilter.isExplicitClip(track) || resolved.videoId != track.id { ttfa?.kind = "clip" }

            let requested: AudioQuality = (isCellular && library.dataSaver)
                ? .low
                : (isCellular ? library.cellularQuality : library.wifiQuality)
            guard let (format, effective) = YouTube.pickFormat(
                from: resolved,
                quality: requested,
                isCellular: isCellular,
                isConstrained: isConstrained
            ) else {
                throw Failure("Aucun flux audio disponible")
            }

            try AVAudioSession.sharedInstance().setActive(true)
            refreshAudioOutputRoute()
            guard !Task.isCancelled, current?.id == track.id else { return }
            let ua = format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent
            let asset: AVURLAsset
            activeResourceLoader?.cancelAll()
            activeResourceLoader = nil
            if !format.isHLS,
               !(isCellular && library.dataSaver),
               retryAttempt < 3, // last attempts bypass the caching loader
               let proxyURL = ZSAudioResourceLoaderDelegate.proxyURL(for: format.url) {
                let loader = ZSAudioResourceLoaderDelegate(
                    trackId: resolved.videoId,
                    format: format,
                    quality: effective,
                    loudnessDb: resolved.loudnessDb,
                    onCachedComplete: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.current?.id == track.id else { return }
                            self.isCurrentTrackCached = true
                        }
                    }
                )
                let proxiedAsset = AVURLAsset(url: proxyURL)
                proxiedAsset.resourceLoader.setDelegate(loader, queue: loader.queue)
                activeResourceLoader = loader
                asset = proxiedAsset
            } else {
                asset = AVURLAsset(url: format.url, options: [AVURLAssetHTTPUserAgentKey: ua])
            }
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 10.0 // widened once playing, see deepenBuffer
            item.audioTimePitchAlgorithm = .timeDomain
            activeLoudnessDb = resolved.loudnessDb
            isCurrentTrackCached = false
            downgradedForWeakNetwork = false
            if !isRetry { retryAttempt = 0 }
            syncDSP()
            if !format.isHLS {
                Task { [weak self] in
                    await self?.dsp.attach(to: item, asset: asset, loudnessDb: resolved.loudnessDb)
                }
            }

            let streamDur = trueLength(format.durationSeconds ?? resolved.durationSeconds, audioId: resolved.videoId, track: track)
            let initialAuthDur = resolveDuration(for: track, streamDuration: streamDur, assetDuration: nil)
            activeAuthoritativeDuration = initialAuthDur > 0 ? initialAuthDur : nil
            if initialAuthDur > 0 {
                duration = initialAuthDur
            }

            attachActiveStatusWatch(
                to: item,
                asset: asset,
                track: track,
                resumeAt: resumeAt,
                streamDur: streamDur,
                isHLS: format.isHLS,
                isRetry: isRetry
            )

            loadedTrackId = track.id
            rateLimitedUntil = nil
            activePlayer.replaceCurrentItem(with: item)
            streamMeta = StreamMeta(
                requestedQuality: requested,
                effectiveQuality: effective,
                codec: format.codec,
                kbps: format.kbps,
                sampleRate: format.sampleRate,
                itag: format.itag,
                loudnessDb: resolved.loudnessDb,
                networkLabel: networkLabel,
                bitDepth: format.bitDepth
            )
            applyLoudnessNormalization(resolved.loudnessDb)
            setPlaying(true)
            fetchLockScreenArtwork(for: current ?? track)

            // Weak-network fast fallback (> 850 ms stall on high-bitrate uncached stream)
            fallbackTask?.cancel()
            if format.kbps > 150,
               let fallbackFmt = ZsoundAudioExtractor.pickFastFallbackFormat(from: resolved, excluding: format.itag) {
                fallbackTask = Task { [weak self, weak item] in
                    try? await Task.sleep(nanoseconds: 850_000_000)
                    guard !Task.isCancelled, let self, let item else { return }
                    guard self.current?.id == track.id,
                          self.activePlayer.currentItem === item,
                          item.status != .readyToPlay,
                          self.activePlayer.timeControlStatus != .playing,
                          self.isPlaying
                    else { return }
                    self.downgradedForWeakNetwork = true
                    self.switchToFallbackFormat(
                        track: track,
                        resolved: resolved,
                        format: fallbackFmt,
                        requested: requested,
                        resumeAt: max(resumeAt, self.currentTime),
                        preferredDiskFormat: format
                    )
                }
            }
        } catch {
            guard !Task.isCancelled, current?.id == track.id else { return }
            if !isOnline || error is URLError {
                scheduleSilentExponentialRetry(for: track, resumeAt: resumeAt)
                return
            }
            isLoading = false
            isBuffering = false
            isPlaying = false
            let msg = error.localizedDescription
            if msg.localizedCaseInsensitiveContains("anti-bot") || msg.localizedCaseInsensitiveContains("Connectez-vous") {
                rateLimitedUntil = Date().addingTimeInterval(30)
            }
            showToast(msg)
            updateLockScreen()
        }
    }

    private func playLocalFile(
        track: Track,
        localURL: URL,
        resumeAt: Double,
        quality: AudioQuality,
        codec: String,
        kbps: Int,
        sampleRate: Int,
        bitDepth: Int?,
        loudnessDb: Double?,
        networkLabel: String
    ) async {
        try? AVAudioSession.sharedInstance().setActive(true)
        refreshAudioOutputRoute()
        guard !Task.isCancelled, current?.id == track.id else { return }

        let asset = AVURLAsset(url: localURL)
        await preloadAssetKeys(asset)
        guard !Task.isCancelled, current?.id == track.id else { return }

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10.0
        item.audioTimePitchAlgorithm = .timeDomain
        syncDSP()
        Task { [weak self] in
            await self?.dsp.attach(to: item, asset: asset, loudnessDb: loudnessDb)
        }

        let initialDur = resolveDuration(for: track, streamDuration: nil, assetDuration: nil)
        activeAuthoritativeDuration = initialDur > 0 ? initialDur : nil
        if initialDur > 0 {
            duration = initialDur
        }

        attachActiveStatusWatch(
            to: item,
            asset: asset,
            track: track,
            resumeAt: resumeAt,
            streamDur: nil,
            isHLS: false,
            isRetry: true
        )

        activeLoudnessDb = loudnessDb
        isCurrentTrackCached = true
        downgradedForWeakNetwork = false
        retryAttempt = 0
        retryTask?.cancel()
        activeResourceLoader?.cancelAll()
        activeResourceLoader = nil
        syncDSP()
        applyLoudnessNormalization(loudnessDb)
        loadedTrackId = track.id
        rateLimitedUntil = nil
        activePlayer.replaceCurrentItem(with: item)
        streamMeta = StreamMeta(
            requestedQuality: quality,
            effectiveQuality: quality,
            codec: codec,
            kbps: kbps,
            sampleRate: sampleRate,
            itag: 0,
            loudnessDb: loudnessDb,
            networkLabel: networkLabel,
            bitDepth: bitDepth
        )
        setPlaying(true)
        fetchLockScreenArtwork(for: track)
    }

    private func switchToFallbackFormat(
        track: Track,
        resolved: ResolvedStream,
        format: AudioFormat,
        requested: AudioQuality,
        resumeAt: Double,
        preferredDiskFormat: AudioFormat
    ) {
        activeResourceLoader?.cancelAll()
        activeResourceLoader = nil
        let ua = format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent
        let asset = AVURLAsset(url: format.url, options: [AVURLAssetHTTPUserAgentKey: ua])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10.0
        item.audioTimePitchAlgorithm = .timeDomain
        syncDSP()
        Task { [weak self] in
            await self?.dsp.attach(to: item, asset: asset, loudnessDb: resolved.loudnessDb)
        }
        let streamDur = trueLength(format.durationSeconds ?? resolved.durationSeconds, audioId: resolved.videoId, track: track)
        attachActiveStatusWatch(
            to: item,
            asset: asset,
            track: track,
            resumeAt: resumeAt,
            streamDur: streamDur,
            isHLS: false,
            isRetry: false
        )
        activePlayer.replaceCurrentItem(with: item)
        streamMeta = StreamMeta(
            requestedQuality: requested,
            effectiveQuality: .normal,
            codec: format.codec,
            kbps: format.kbps,
            sampleRate: format.sampleRate,
            itag: format.itag,
            loudnessDb: resolved.loudnessDb,
            networkLabel: "\(networkLabel) · Rapide",
            bitDepth: format.bitDepth
        )
        activePlayer.playImmediately(atRate: Float(library.playbackSpeed))
        if !(isCellular && library.dataSaver) && !preferredDiskFormat.isHLS {
            Task { [weak self] in
                // Let the lighter stream start before the full-quality download competes for bandwidth.
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard self?.current?.id == track.id else { return }
                await ZsoundAudioDiskCache.shared.cacheInBackground(trackId: resolved.videoId, format: preferredDiskFormat, quality: .zs, loudnessDb: resolved.loudnessDb)
            }
        }
    }

    private func attachActiveStatusWatch(
        to item: AVPlayerItem,
        asset: AVURLAsset,
        track: Track,
        resumeAt: Double,
        streamDur: Double?,
        isHLS: Bool,
        isRetry: Bool
    ) {
        statusWatch = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard let self, self.current?.id == track.id else { return }
                if status == .readyToPlay {
                    self.fallbackTask?.cancel()
                    self.fallbackTask = nil
                    self.isLoading = false
                    self.isBuffering = false
                    if !isHLS, let item, item.audioMix == nil {
                        self.syncDSP()
                        Task { [weak self] in
                            await self?.dsp.attach(to: item, asset: asset, loudnessDb: self?.activeLoudnessDb)
                        }
                    }
                    if resumeAt > 1 {
                        self.seek(to: resumeAt)
                    }
                    self.updateLockScreen()
                    self.triggerProactivePreload()
                    Task { [weak self, weak item] in
                        guard let self, let item else { return }
                        let rawTime = try? await item.asset.load(.duration)
                        let assetSecs = rawTime.map(CMTimeGetSeconds)
                        guard self.current?.id == track.id, self.activePlayer.currentItem === item else { return }
                        let finalDur = self.resolveDuration(
                            for: track,
                            streamDuration: streamDur,
                            assetDuration: assetSecs
                        )
                        if finalDur > 0 {
                            self.activeAuthoritativeDuration = finalDur
                            self.duration = finalDur
                            if let ad = assetSecs, ad.isFinite, ad > finalDur + 4.0 {
                                // A stream length is exact; a catalog length is rounded to the second below.
                                let margin = finalDur == finalDur.rounded() ? 0.5 : 0
                                item.forwardPlaybackEndTime = CMTime(seconds: finalDur + margin, preferredTimescale: 1000)
                            }
                            self.updateLockScreen()
                        }
                    }
                } else if status == .failed {
                    self.fallbackTask?.cancel()
                    self.fallbackTask = nil
                    if self.retryAttempt < self.maxRetries {
                        self.scheduleSilentExponentialRetry(for: track, resumeAt: max(resumeAt, self.currentTime))
                        return
                    }
                    self.isLoading = false
                    self.isBuffering = false
                    self.isPlaying = false
                    let msg = item?.error?.localizedDescription ?? "Flux audio illisible"
                    self.showToast(msg)
                    self.updateLockScreen()
                }
            }
    }

    private func targetGain(for loudnessDb: Double?) -> Float {
        if library.normalizeVolume, let db = loudnessDb, db > 0 {
            return Float(min(1.0, max(0.25, pow(10.0, -db / 20.0))))
        }
        return 1.0
    }

    func applyLoudnessNormalization(_ loudnessDb: Double? = nil) {
        let db = loudnessDb ?? streamMeta?.loudnessDb ?? activeLoudnessDb
        if !isCrossfading {
            activePlayer.volume = targetGain(for: db)
        }
    }

    func togglePlayPause() {
        guard let cur = current else { return }
        Haptics.light()
        if activePlayer.currentItem == nil || loadedTrackId != cur.id {
            let at = resumeAtOnFirstPlay
            resumeAtOnFirstPlay = 0
            playAt(index, autoplay: true, resumeAt: at)
            return
        }
        if activePlayer.currentItem?.status == .failed {
            playAt(index, autoplay: true, resumeAt: currentTime)
            return
        }
        setPlaying(!isPlaying)
        if isPlaying && currentArtworkImage == nil {
            fetchLockScreenArtwork(for: cur)
        }
    }

    func setPlaying(_ on: Bool) {
        isPlaying = on
        if !on { isBuffering = false }
        if on {
            try? AVAudioSession.sharedInstance().setActive(true)
            activePlayer.play()
            activePlayer.rate = Float(library.playbackSpeed)
        } else {
            if isCrossfading || gaplessArmed { cancelCrossfade() } // otherwise the next track stays preloaded
            activePlayer.pause()
        }
        if !on { commitListen() }
        updateLockScreen()
        saveSession()
    }

    func next(manual: Bool = true) {
        if manual { Haptics.medium() }
        if isCrossfading {
            finishCrossfade()
        }
        if manual, let cur = current, (isPlaying || listenedSeconds > 0), currentTime < 30.0 {
            library.recordSkip(track: cur)
            let artist = ZSAlgorithm.primaryArtist(cur)
            if !artist.isEmpty {
                session.penalizedArtists.insert(artist)
                session.boostedArtists.remove(artist)
            }
            if source?.kind == .radio || source?.kind == .mix {
                rerankUpcomingQueue()
            }
        }
        let targetIdx: Int? = if queue.indices.contains(index + 1) {
            index + 1
        } else if repeatMode == .all, !queue.isEmpty {
            0
        } else {
            nil
        }
        if let targetIdx {
            trackChangeDirection = 1
            if standbyIndex == targetIdx,
               standbyTrack?.id == queue[targetIdx].id,
               standbyPlayer.currentItem?.status == .readyToPlay {
                promoteStandbyInstant()
                return
            }
            playAt(targetIdx, direction: 1)
        } else if library.autoplay, repeatMode == .off, let cur = current {
            Task { await loadRadioAndContinue(from: cur) }
        } else {
            setPlaying(false)
            seek(to: 0)
        }
    }

    func previous() {
        Haptics.medium()
        if currentTime > 3 || index <= 0 {
            seek(to: 0)
        } else {
            let targetIdx = index - 1
            if previousIndex == targetIdx,
               previousTrack?.id == queue[targetIdx].id,
               previousPlayer.currentItem?.status == .readyToPlay {
                promotePreviousInstant()
                return
            }
            playAt(targetIdx, direction: -1)
        }
    }

    func seek(to seconds: Double) {
        if isCrossfading || gaplessArmed { cancelCrossfade() } // otherwise the next track stays preloaded
        let clamped = max(0, min(seconds, max(duration, seconds)))
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 1000)
        activePlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.updateLockScreen() }
        }
    }

    func toggleShuffle() {
        Haptics.selection()
        shuffle.toggle()
        guard let cur = current else { return }
        if shuffle {
            originalOrder = queue
            let split = upcomingSplit // tracks added by hand keep their order
            queue = Array(queue.prefix(index + 1)) + split.manual + split.next.shuffled()
            if library.smartShuffle {
                applySmartShuffle(seed: cur)
            }
        } else if let original = originalOrder, queue.indices.contains(index) {
            let restored = ZSQueue.unshuffled(queue, index: index, manual: upcomingSplit.manual, original: original)
            let manualIds = manualQueueIds
            manualQueueIds = [] // the queue and its index change together
            queue = restored.queue
            index = restored.index
            manualQueueIds = manualIds
            originalOrder = nil
        }
        triggerProactivePreload()
        showToast(shuffle ? (library.smartShuffle ? "Smart Shuffle activé" : "Lecture aléatoire activée") : "Lecture aléatoire désactivée")
    }

    func cycleRepeat() {
        Haptics.selection()
        repeatMode = repeatMode.next
        showToast(repeatMode.toastFR)
    }

    func playNext(_ track: Track) { enqueue(track, first: true, toast: "Sera lu ensuite") }

    func addToQueue(_ track: Track) { enqueue(track, first: false, toast: "Ajouté à la file d'attente") }

    /// Only adds: what plays (or is paused) never changes. With nothing loaded, the track waits in the player, paused.
    private func enqueue(_ added: Track, first: Bool, toast: String) {
        Haptics.light()
        let track = officialized(added)
        guard current != nil, queue.indices.contains(index) else {
            source = PlaySource(title: track.title, kind: .shelf)
            originalOrder = nil
            queue = [track]
            playAt(0, autoplay: false)
            showToast(toast)
            return
        }
        let nextId = queue.indices.contains(index + 1) ? queue[index + 1].id : nil
        let split = upcomingSplit
        let upcoming = ZSQueue.enqueued(track, manual: split.manual, next: split.next, first: first)
        manualQueueIds.insert(track.id)
        queue = Array(queue.prefix(index + 1)) + upcoming.manual + upcoming.next
        if queue[index + 1].id != nextId {
            if !isCrossfading { cancelCrossfade() }
            triggerProactivePreload()
        }
        showToast(toast)
    }

    /// Upcoming tracks split into the ones added by hand (played first) and the rest of the context.
    var upcomingSplit: (manual: [Track], next: [Track]) {
        guard queue.indices.contains(index + 1) else { return ([], []) }
        var manual: [Track] = []
        var next: [Track] = []
        var seen = Set<String>()
        for t in queue[(index + 1)...] {
            if manualQueueIds.contains(t.id), seen.insert(t.id).inserted {
                manual.append(t)
            } else {
                next.append(t)
            }
        }
        return (manual, next)
    }

    private func pinManualQueueFirst() {
        guard !manualQueueIds.isEmpty, queue.indices.contains(index + 1) else { return }
        let split = upcomingSplit
        let rebuilt = Array(queue.prefix(index + 1)) + split.manual + split.next
        if rebuilt.map(\.id) != queue.map(\.id) { queue = rebuilt }
    }

    private func pruneManualQueue() {
        guard !manualQueueIds.isEmpty else { return }
        let upcoming = queue.indices.contains(index + 1) ? Set(queue[(index + 1)...].map(\.id)) : []
        let kept = manualQueueIds.intersection(upcoming)
        if kept != manualQueueIds { manualQueueIds = kept }
    }

    /// Drag & drop inside one section of the queue sheet (manual or "À suivre").
    func moveUpcoming(manual: Bool, from source: IndexSet, to destination: Int) {
        var split = upcomingSplit
        if manual {
            split.manual = split.manual.movingElements(fromOffsets: source, toOffset: destination)
        } else {
            split.next = split.next.movingElements(fromOffsets: source, toOffset: destination)
        }
        cancelCrossfade()
        queue = Array(queue.prefix(index + 1)) + split.manual + split.next
        triggerProactivePreload()
        Haptics.selection()
    }

    /// Removes one row of the queue sheet, by its position in its section.
    func removeUpcoming(manual: Bool, at offset: Int) {
        let split = upcomingSplit
        let qIndex = index + 1 + (manual ? offset : split.manual.count + offset)
        guard queue.indices.contains(qIndex) else { return }
        if manual { manualQueueIds.remove(queue[qIndex].id) }
        removeFromQueue(at: qIndex)
    }

    func removeFromQueue(at idx: Int) {
        guard queue.indices.contains(idx), idx != index else { return }
        if standbyIndex == idx { cancelCrossfade() }
        // Removing a track from the queue counts as a skip for the recommendations.
        let removed = queue.remove(at: idx)
        library.recordSkip(track: removed)
        originalOrder?.removeAll { $0.id == removed.id } // does not come back when shuffle is turned off
        if idx < index { index -= 1 }
        triggerProactivePreload()
    }

    func clearUpcomingQueue() {
        cancelCrossfade()
        guard index + 1 < queue.count else { return }
        mixBuildTask?.cancel()
        cancelRadioTopUp()
        radioSeededId = current?.id // stays empty until this track ends
        originalOrder = nil
        manualQueueIds = []
        queue = Array(queue.prefix(index + 1))
        showToast("File d'attente vidée")
    }

    func startRadio(for track: Track, playlistId: String? = nil, title: String? = nil) async {
        if library.offlineMode {
            let pool = offline.tracks.filter { $0.id != track.id && !library.isDisliked($0.id) }
            if pool.isEmpty {
                showToast("Radio indisponible en mode hors-ligne")
                return
            }
            let list = ([track] + pool).prefix(30)
            playList(
                Array(list),
                startAt: 0,
                source: PlaySource(title: "Hors-ligne · \(track.displayTitle)", kind: .downloads, id: track.id),
                shuffle: false
            )
            return
        }
        showToast("Préparation de la radio…")
        do {
            let tracks = try await YouTube.radio(videoId: track.id, playlistId: playlistId)
            let finalList = AudioVersionFilter.newSongs(playlistId != nil ? tracks : ([track] + tracks))
            guard !finalList.isEmpty else {
                showToast("Radio indisponible")
                return
            }
            playList(
                finalList,
                startAt: 0,
                source: PlaySource(title: title ?? "Radio · \(track.displayTitle)", kind: .radio, id: track.id),
                shuffle: false
            )
        } catch {
            showToast("Radio indisponible")
        }
    }

    // MARK: - Sleep Timer

    func setSleepTimer(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepAtEndOfTrack = false
        guard let minutes, minutes > 0 else {
            sleepTimerEnd = nil
            sleepRemainingText = nil
            showToast("Minuteur désactivé")
            return
        }
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEnd = end
        updateSleepText()
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSleepTimer() }
        }
        showToast("Arrêt dans \(minutes) min")
    }

    func setSleepAtEndOfTrack(_ on: Bool) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEnd = nil
        sleepRemainingText = nil
        sleepAtEndOfTrack = on
        showToast(on ? "Arrêt à la fin du titre" : "Minuteur désactivé")
    }

    private func updateSleepText() {
        guard let end = sleepTimerEnd else {
            sleepRemainingText = nil
            return
        }
        let left = Int(ceil(end.timeIntervalSinceNow / 60.0))
        if left <= 0 {
            sleepRemainingText = nil
        } else {
            sleepRemainingText = "\(left) min"
        }
    }

    private func checkSleepTimer() {
        guard let end = sleepTimerEnd else { return }
        if Date() >= end {
            sleepTimer?.invalidate()
            sleepTimer = nil
            sleepTimerEnd = nil
            sleepRemainingText = nil
            setPlaying(false)
            showToast("Minuteur de veille atteint")
        } else {
            updateSleepText()
        }
    }

    // MARK: - Cache & Toast

    func clearStreamCache() {
        streamCache.removeAll()
        prewarmedIds.removeAll()
        Task {
            await ZsoundAudioExtractor.shared.clearCache()
            await ZsoundAudioDiskCache.shared.clearAll()
        }
    }

    func prewarm(tracks: [Track], limit: Int = 3) {
        guard !library.offlineMode, !(isCellular && library.dataSaver) else { return }
        var picks: [Track] = []
        for t in tracks where picks.count < limit {
            if !prewarmedIds.contains(t.id) && streamCache[t.id] == nil {
                prewarmedIds.insert(t.id)
                picks.append(t)
            }
        }
        if prewarmedIds.count > 140 {
            prewarmedIds.removeAll(keepingCapacity: true)
        }
        guard !picks.isEmpty else { return }
        Task(priority: .utility) { [weak self] in
            for t in picks {
                guard let self, !Task.isCancelled else { break }
                if self.offline.localAudioURL(for: t.id) != nil { continue }
                if ZSOfficialAudio.ref(for: t.id) != nil, await ZsoundAudioDiskCache.shared.isCached(ZSOfficialAudio.id(for: t.id)) { continue }
                _ = try? await self.resolveCached(for: t)
                let thumb = sizedThumb(t.thumbnail, px: 544)
                if !thumb.isEmpty {
                    _ = await ImageLoader.shared.load(thumb)
                }
            }
        }
    }

    func prewarmTouchDown(_ track: Track) {
        guard !library.offlineMode, !(isCellular && library.dataSaver) else { return }
        if offline.localAudioURL(for: track.id) != nil { return }
        if prewarmedIds.contains(track.id) && streamCache[track.id] != nil { return }
        prewarmedIds.insert(track.id)
        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            if await ZsoundAudioDiskCache.shared.isCached(ZSOfficialAudio.id(for: track.id)) { return }
            _ = try? await self.resolveCached(for: track)
            let thumb = sizedThumb(track.thumbnail, px: 720)
            if !thumb.isEmpty {
                _ = await ImageLoader.shared.load(thumb)
            }
        }
    }

    func showToast(_ msg: String) {
        toastTask?.cancel()
        toastMessage = msg
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if !Task.isCancelled {
                toastMessage = nil
            }
        }
    }

    // MARK: - Internal Playback Mechanics

    private func handleTrackEnded() {
        if isCrossfading {
            finishCrossfade()
        }
        if sleepAtEndOfTrack {
            sleepAtEndOfTrack = false
            setPlaying(false)
            seek(to: 0)
            showToast("Lecture arrêtée en fin de titre")
            return
        }
        if repeatMode == .one {
            commitListen()
            listenedTrack = current
            listenedSeconds = 0
            seek(to: 0)
            setPlaying(true)
            return
        }
        next(manual: false)
    }

    private func commitListen() {
        if let t = listenedTrack, listenedSeconds >= 1 {
            library.recordListen(track: t, seconds: listenedSeconds)
            if listenedSeconds >= 45 || (t.seconds > 0 && Double(listenedSeconds) >= Double(t.seconds) * 0.60) {
                let artist = ZSAlgorithm.primaryArtist(t)
                if !artist.isEmpty {
                    session.boostedArtists.insert(artist)
                    session.penalizedArtists.remove(artist)
                }
            }
        }
        listenedTrack = current
        listenedSeconds = 0
    }

    func notifyLiked(_ track: Track) {
        let artist = ZSAlgorithm.primaryArtist(track)
        if !artist.isEmpty {
            session.boostedArtists.insert(artist)
            session.penalizedArtists.remove(artist)
        }
    }

    func dislikeAndSkip(_ track: Track) {
        let hidden = library.toggleDislike(track)
        if hidden {
            let artist = ZSAlgorithm.primaryArtist(track)
            if !artist.isEmpty {
                session.penalizedArtists.insert(artist)
                session.boostedArtists.remove(artist)
            }
            if index + 1 < queue.count {
                let tail = queue.dropFirst(index + 1).filter { $0.id != track.id }
                queue = Array(queue.prefix(index + 1)) + tail
                rerankUpcomingQueue()
            }
            showToast("Ne sera plus recommandé")
            if current?.id == track.id {
                next(manual: false)
            }
        } else {
            let artist = ZSAlgorithm.primaryArtist(track)
            session.penalizedArtists.remove(artist)
            showToast("Titre réautorisé")
        }
    }

    private func rerankUpcomingQueue() {
        guard index + 1 < queue.count else { return }
        let upcoming = Array(queue.dropFirst(index + 1))
        let reranked = ZSAlgorithm.rerankRemainingQueue(upcoming, profile: library.listenerProfile(session: session))
        queue = Array(queue.prefix(index + 1)) + reranked
    }

    private func nextCrossfadeIndex() -> Int? {
        if queue.indices.contains(index + 1) { return index + 1 }
        if repeatMode == .all, !queue.isEmpty, index != 0 { return 0 }
        return nil
    }

    private func resolveDuration(for track: Track, streamDuration: Double?, assetDuration: Double?) -> Double {
        ZSTrackDuration.resolve(
            trackSeconds: track.seconds,
            streamDuration: streamDuration,
            assetDuration: assetDuration,
            officialSeconds: ZSOfficialAudio.replacedSeconds(for: track.id)
        )
    }

    /// Length shown before the audio is loaded: the official song's when it is known, else the catalog's.
    private func knownSeconds(_ track: Track) -> Double {
        resolveDuration(for: track, streamDuration: nil, assetDuration: nil)
    }

    /// Stream length cut at the official one when the stream carries a blank tail. A clip playing itself has no
    /// official length to compare with, so it is left whole.
    private func trueLength(_ stream: Double?, audioId: String, track: Track) -> Double? {
        var official = 0
        if let ref = ZSOfficialAudio.ref(for: track.id), ref.id == audioId { official = ref.track?.seconds ?? 0 }
        if official == 0, audioId == track.id, !AudioVersionFilter.isExplicitClip(track) { official = track.seconds }
        return ZSTrackDuration.trueEnd(stream, officialSeconds: official)
    }

    // MARK: - Official title, artists and artwork

    /// A downloaded track keeps its saved metadata: its cover is the one stored for offline use.
    private func officialized(_ track: Track) -> Track {
        offline.localAudioURL(for: track.id) == nil ? ZSOfficialAudio.display(track) : track
    }

    /// Shows the official metadata as soon as it is known, in the queue, the preloaded deck and the player.
    private func applyOfficialMetadata(for id: String) {
        for i in queue.indices where queue[i].id == id {
            let shown = officialized(queue[i])
            if shown != queue[i] { queue[i] = shown }
        }
        if let next = standbyTrack, next.id == id { standbyTrack = officialized(next) }
        guard let cur = current, cur.id == id else { return }
        let shown = officialized(cur)
        guard shown != cur else { return }
        current = shown
        updateLockScreen()
        fetchLockScreenArtwork(for: shown)
    }

    private weak var silenceEndedItem: AVPlayerItem?

    /// Real end of the song reached before the end of the file: moves on, with the timers settled on 0:00.
    private func endOnTrailingSilenceIfNeeded(at seconds: Double) {
        guard duration > 30, let item = activePlayer.currentItem else { return }
        if seconds < duration * 0.5 { silenceEndedItem = nil }
        guard isPlaying, !isCrossfading, !gaplessArmed, silenceEndedItem !== item, let track = current,
              ZSTrackDuration.endsOnSilence(
                  position: seconds, duration: duration, trackSeconds: Int(knownSeconds(track)), silence: dsp.trailingSilence(for: item)
              ) else { return }
        silenceEndedItem = item
        duration = currentTime
        handleTrackEnded()
    }

    private func tickTime(_ seconds: Double) {
        guard seconds.isFinite && seconds >= 0 else { return }
        if let itemDur = activePlayer.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 0 {
            if let auth = activeAuthoritativeDuration, auth > 0 {
                if abs(itemDur - auth) <= 2.5 {
                    duration = itemDur
                } else {
                    duration = auth
                }
            } else {
                duration = itemDur
            }
        }
        // The bar and the timers never go past the real end.
        currentTime = duration > 0 ? min(seconds, duration) : seconds
        logFirstAudio(at: seconds)
        armGaplessStartIfNeeded()
        endOnTrailingSilenceIfNeeded(at: seconds)
        if isPlaying {
            let whole = Int(seconds)
            if whole != lastSecondCounted {
                // A queue change or a failure empties the preloaded deck: put the right next track back in it.
                if whole % 5 == 0, !isLoading, !isCrossfading, library.preloadNext, !(isCellular && library.dataSaver),
                   !standbyMatchesNext, let next = nextCrossfadeIndex() {
                    prepareStandbyDeck(for: next)
                }
                lastSecondCounted = whole
                listenedSeconds += 1
                library.addListeningSeconds(1)
                if whole % 5 == 0 { deepenBuffer() }
                if whole % 15 == 0 { retryAttempt = 0 } // playback is healthy again
            }
        }
        let crossfade = effectiveCrossfadeSeconds
        if crossfade > 0, isPlaying, repeatMode != .one, !sleepAtEndOfTrack, duration > crossfade + 3.0 {
            let remaining = max(0, duration - seconds)
            if let nextIdx = nextCrossfadeIndex() {
                if !isCrossfading && remaining <= crossfade + 15.0 && standbyIndex != nextIdx {
                    prepareStandbyDeck(for: nextIdx)
                }
                if !isCrossfading && remaining <= crossfade && remaining > 0.25 && standbyIndex == nextIdx && standbyPlayer.currentItem?.status == .readyToPlay {
                    beginCrossfade(remaining: remaining)
                }
            } else if library.autoplay, repeatMode == .off, !isBuildingMix, remaining <= crossfade + 15.0 {
                topUpRadioIfNeeded()
            }
        }
        if library.preloadNext, !(isCellular && library.dataSaver), !library.offlineMode, duration > 10, seconds >= duration * ((isCellular || isConstrained || downgradedForWeakNetwork) ? 0.10 : 0.25) {
            if rateLimitedUntil == nil || Date() >= rateLimitedUntil! {
                prefetchNextTrack()
            }
        }
    }

    // MARK: - Gapless start & Time To First Audio

    private var standbyMatchesNext: Bool {
        guard let next = nextCrossfadeIndex() else { return standbyIndex == nil }
        return standbyIndex == next && standbyTrack?.id == queue[next].id
    }

    /// In the last second, schedules the prerolled standby deck on the audio clock so that its first sample follows
    /// the last sample of the current track. [handleTrackEnded] then only switches the interface.
    private func armGaplessStartIfNeeded() {
        guard !gaplessArmed, isPlaying, !isCrossfading, effectiveCrossfadeSeconds <= 0,
              repeatMode != .one, !sleepAtEndOfTrack, standbyIndex != nil, standbyMatchesNext,
              standbyPlayer.currentItem?.status == .readyToPlay,
              let item = activePlayer.currentItem, activePlayer.rate > 0 else { return }
        var end = item.duration
        if item.forwardPlaybackEndTime.isNumeric { end = CMTimeMinimum(end, item.forwardPlaybackEndTime) }
        guard end.isNumeric else { return }
        let left = (end - item.currentTime()).seconds / Double(activePlayer.rate)
        // Everything up to the end must be buffered: a stall would make both tracks overlap.
        guard left > 0.05, left <= 1.0,
              let buffered = item.loadedTimeRanges.last?.timeRangeValue.end, buffered.seconds >= end.seconds - 0.1 else { return }
        gaplessArmed = true
        standbyPlayer.volume = targetGain(for: standbyLoudnessDb)
        let start = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: left, preferredTimescale: 1_000_000_000)
        standbyPlayer.setRate(Float(library.playbackSpeed), time: .zero, atHostTime: start)
    }

    /// Time to first audio, readable in Console.app with the category "TTFA".
    private func logFirstAudio(at seconds: Double) {
        guard let start = ttfa, isPlaying, seconds > start.from else { return }
        ttfa = nil
        let played = (seconds - start.from) / max(0.5, library.playbackSpeed)
        let ms = Int((Date().timeIntervalSince(start.asked) - played) * 1000)
        Self.ttfaLog.notice("TTFA \(ms) ms (\(start.kind, privacy: .public))")
    }

    // MARK: - Dual-Deck Equal-Power Crossfade

    private func cancelCrossfade() {
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        crossfadeStart = nil
        crossfadeDuration = 0
        standbyLoadTask?.cancel()
        standbyLoadTask = nil
        standbyStatusWatch = nil
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil)
        standbyTrack = nil
        standbyIndex = nil
        standbyStreamMeta = nil
        standbyLoudnessDb = nil
        standbyAuthoritativeDuration = nil
        outgoingLoudnessDb = nil
        isCrossfading = false
        gaplessArmed = false
        activePlayer.volume = targetGain(for: activeLoudnessDb)
    }

    private func triggerProactivePreload() {
        guard !isCrossfading else { return }
        if !queue.indices.contains(index + 1) {
            topUpRadioIfNeeded()
        }
        if let nextIdx = nextCrossfadeIndex(),
           library.preloadNext,
           !(isCellular && library.dataSaver),
           !standbyMatchesNext {
            prepareStandbyDeck(for: nextIdx)
        }
        if index > 0, queue.indices.contains(index - 1), previousIndex != (index - 1) || previousTrack?.id != queue[index - 1].id {
            preparePreviousDeck(for: index - 1)
        }
        if index > 0, queue.indices.contains(index - 1) {
            let prevThumb = sizedThumb(queue[index - 1].thumbnail, px: 720)
            if !prevThumb.isEmpty {
                Task { _ = await ImageLoader.shared.load(prevThumb) }
            }
        }
        prefetchUpcoming(count: 3)
    }

    private func clearPreviousDeck() {
        previousLoadTask?.cancel()
        previousLoadTask = nil
        previousStatusWatch = nil
        previousPlayer.pause()
        previousPlayer.replaceCurrentItem(with: nil)
        previousTrack = nil
        previousIndex = nil
        previousStreamMeta = nil
        previousLoudnessDb = nil
        previousAuthoritativeDuration = nil
    }

    private func preparePreviousDeck(for prevIdx: Int) {
        guard queue.indices.contains(prevIdx) else { return }
        previousLoadTask?.cancel()
        previousStatusWatch = nil
        previousPlayer.replaceCurrentItem(with: nil)
        previousIndex = prevIdx
        let prevTrack = queue[prevIdx]
        previousTrack = prevTrack

        previousLoadTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let localURL = self.offline.localAudioURL(for: prevTrack.id),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
                   (attrs[.size] as? Int64 ?? 0) > 1024 {
                    let entry = self.offline.entry(for: prevTrack.id)
                    let q = entry.flatMap { AudioQuality(rawValue: $0.qualityRaw) } ?? self.library.downloadQuality
                    await self.loadURLIntoPrevious(
                        url: localURL,
                        ua: "",
                        track: prevTrack,
                        prevIdx: prevIdx,
                        streamDur: nil,
                        loudnessDb: nil,
                        meta: StreamMeta(requestedQuality: q, effectiveQuality: q, codec: entry?.codec ?? "AAC", kbps: entry?.kbps ?? 256, sampleRate: entry?.sampleRate ?? 44100, itag: 0, loudnessDb: nil, networkLabel: "Hors-ligne", bitDepth: entry?.bitDepth),
                        isLocal: true
                    )
                    return
                }
                if let diskHit = await ZsoundAudioDiskCache.shared.cachedFile(for: ZSOfficialAudio.id(for: prevTrack.id)) {
                    let entry = diskHit.entry
                    let q = AudioQuality(rawValue: entry.qualityRaw) ?? .zs
                    await self.loadURLIntoPrevious(
                        url: diskHit.url,
                        ua: "",
                        track: prevTrack,
                        prevIdx: prevIdx,
                        streamDur: nil,
                        loudnessDb: entry.loudnessDb,
                        meta: StreamMeta(requestedQuality: q, effectiveQuality: q, codec: entry.codec, kbps: entry.kbps, sampleRate: entry.sampleRate, itag: 0, loudnessDb: entry.loudnessDb, networkLabel: "Cache local", bitDepth: entry.bitDepth),
                        isLocal: true
                    )
                    return
                }
                guard !self.library.offlineMode, !(self.isCellular && self.library.dataSaver) else {
                    self.clearPreviousDeck()
                    return
                }
                let resolved = try await self.resolveCached(for: prevTrack)
                guard !Task.isCancelled, self.previousIndex == prevIdx, self.previousTrack?.id == prevTrack.id else { return }
                let req: AudioQuality = self.isCellular ? self.library.cellularQuality : self.library.wifiQuality
                guard let (format, eff) = YouTube.pickFormat(from: resolved, quality: req, isCellular: self.isCellular, isConstrained: self.isConstrained) else { return }
                let ua = format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent
                await self.loadURLIntoPrevious(
                    url: format.url,
                    ua: ua,
                    track: prevTrack,
                    prevIdx: prevIdx,
                    streamDur: format.durationSeconds ?? resolved.durationSeconds,
                    loudnessDb: resolved.loudnessDb,
                    meta: StreamMeta(requestedQuality: req, effectiveQuality: eff, codec: format.codec, kbps: format.kbps, sampleRate: format.sampleRate, itag: format.itag, loudnessDb: resolved.loudnessDb, networkLabel: self.networkLabel, bitDepth: format.bitDepth),
                    isLocal: false
                )
            } catch {
                if self.previousIndex == prevIdx {
                    self.clearPreviousDeck()
                }
            }
        }
    }

    private func loadURLIntoPrevious(
        url: URL,
        ua: String,
        track: Track,
        prevIdx: Int,
        streamDur: Double?,
        loudnessDb: Double?,
        meta: StreamMeta,
        isLocal: Bool
    ) async {
        let asset = ua.isEmpty ? AVURLAsset(url: url) : AVURLAsset(url: url, options: [AVURLAssetHTTPUserAgentKey: ua])
        await preloadAssetKeys(asset)
        guard !Task.isCancelled, previousIndex == prevIdx, previousTrack?.id == track.id else { return }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8.0
        item.audioTimePitchAlgorithm = .timeDomain
        if isLocal || meta.codec != "AAC HLS" {
            Task { [weak self] in
                await self?.dsp.attach(to: item, asset: asset, loudnessDb: loudnessDb)
            }
        }
        let dur = resolveDuration(for: track, streamDuration: streamDur, assetDuration: nil)
        previousAuthoritativeDuration = dur > 0 ? dur : nil
        previousLoudnessDb = loudnessDb
        previousStreamMeta = meta
        previousStatusWatch = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, self.previousIndex == prevIdx, self.previousTrack?.id == track.id else { return }
                if status == .readyToPlay {
                    self.previousPlayer.preroll(atRate: Float(self.library.playbackSpeed)) { _ in }
                } else if status == .failed {
                    self.clearPreviousDeck()
                }
            }
        previousPlayer.volume = 0
        previousPlayer.replaceCurrentItem(with: item)
    }

    private func promotePreviousInstant() {
        guard let prevIdx = previousIndex, let prevTrack = previousTrack, queue.indices.contains(prevIdx) else { return }
        cancelCrossfade()
        fallbackTask?.cancel()
        fallbackTask = nil
        commitListen()
        if let obs = timeObserver {
            activePlayer.removeTimeObserver(obs)
            timeObserver = nil
        }
        activePlayer.pause()
        activePlayer.replaceCurrentItem(with: nil)
        previousStatusWatch = nil
        previousLoadTask?.cancel()
        previousLoadTask = nil

        swap(&activePlayer, &previousPlayer)
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = activePlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tickTime(time.seconds) }
        }

        activeLoudnessDb = previousLoudnessDb
        activeAuthoritativeDuration = previousAuthoritativeDuration
        activePlayer.volume = targetGain(for: activeLoudnessDb)
        activePlayer.playImmediately(atRate: Float(library.playbackSpeed))

        index = prevIdx
        current = prevTrack
        trackChangeDirection = -1
        listenedTrack = prevTrack
        listenedSeconds = 0
        loadedTrackId = prevTrack.id
        streamMeta = previousStreamMeta
        isCurrentTrackCached = previousStreamMeta?.itag == 0
        if let curItem = activePlayer.currentItem, let asset = curItem.asset as? AVURLAsset {
            attachActiveStatusWatch(to: curItem, asset: asset, track: prevTrack, resumeAt: 0, streamDur: previousStreamMeta?.itag == 0 ? nil : previousAuthoritativeDuration, isHLS: false, isRetry: true)
        }
        syncDSP()
        currentTime = 0
        duration = previousAuthoritativeDuration ?? knownSeconds(prevTrack)
        lastSecondCounted = 0
        isLoading = false
        isBuffering = false
        isPlaying = true
        currentArtworkImage = nil

        previousTrack = nil
        previousIndex = nil
        previousStreamMeta = nil
        previousLoudnessDb = nil
        previousAuthoritativeDuration = nil

        library.recordTrackPlay(prevTrack)
        saveSession()
        updateLockScreen()
        fetchLockScreenArtwork(for: prevTrack)
        triggerProactivePreload()
    }

    private func prepareStandbyDeck(for nextIdx: Int) {
        guard queue.indices.contains(nextIdx) else { return }
        standbyLoadTask?.cancel()
        standbyStatusWatch = nil
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil) // never leave another track ready behind the new index
        gaplessArmed = false
        standbyIndex = nextIdx
        let nextTrack = queue[nextIdx]
        standbyTrack = nextTrack

        standbyLoadTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let localURL = self.offline.localAudioURL(for: nextTrack.id),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
                   (attrs[.size] as? Int64 ?? 0) > 1024 {
                    let entry = self.offline.entry(for: nextTrack.id)
                    let asset = AVURLAsset(url: localURL)
                    let item = AVPlayerItem(asset: asset)
                    item.preferredForwardBufferDuration = 8.0
                    item.audioTimePitchAlgorithm = .timeDomain
                    self.syncDSP()
                    Task { [weak self] in
                        await self?.dsp.attach(to: item, asset: asset, loudnessDb: nil)
                    }
                    let nextAuthDur = self.resolveDuration(for: nextTrack, streamDuration: nil, assetDuration: nil)
                    self.standbyAuthoritativeDuration = nextAuthDur > 0 ? nextAuthDur : nil
                    self.standbyLoudnessDb = nil
                    let q = entry.flatMap { AudioQuality(rawValue: $0.qualityRaw) } ?? self.library.downloadQuality
                    self.standbyStreamMeta = StreamMeta(
                        requestedQuality: q,
                        effectiveQuality: q,
                        codec: entry?.codec ?? "AAC",
                        kbps: entry?.kbps ?? 256,
                        sampleRate: entry?.sampleRate ?? 44100,
                        itag: 0,
                        loudnessDb: nil,
                        networkLabel: "Hors-ligne",
                        bitDepth: entry?.bitDepth
                    )
                    self.standbyStatusWatch = item.publisher(for: \.status)
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] status in
                            guard let self, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                            if status == .readyToPlay {
                                self.standbyPlayer.preroll(atRate: Float(self.library.playbackSpeed)) { _ in }
                                let rem = self.duration - self.currentTime
                                let cf = self.effectiveCrossfadeSeconds
                                if cf > 0, self.isPlaying, self.repeatMode != .one, !self.sleepAtEndOfTrack,
                                   !self.isCrossfading, rem <= cf, rem > 0.25 {
                                    self.beginCrossfade(remaining: rem)
                                }
                            } else if status == .failed {
                                self.standbyIndex = nil
                                self.standbyTrack = nil
                                self.standbyStatusWatch = nil
                            }
                        }
                    self.standbyPlayer.volume = 0
                    self.standbyPlayer.replaceCurrentItem(with: item)
                    return
                }

                if ZSOfficialAudio.ref(for: nextTrack.id) == nil, self.isOnline, !self.library.offlineMode {
                    // There is time: know the official song before trusting a cached file, which can hold the clip.
                    _ = try? await self.resolveCached(for: nextTrack)
                    guard !Task.isCancelled, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                }
                if let diskHit = await ZsoundAudioDiskCache.shared.cachedFile(for: ZSOfficialAudio.id(for: nextTrack.id)) {
                    let entry = diskHit.entry
                    let asset = AVURLAsset(url: diskHit.url)
                    await self.preloadAssetKeys(asset)
                    guard !Task.isCancelled, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                    let item = AVPlayerItem(asset: asset)
                    item.preferredForwardBufferDuration = 10.0
                    item.audioTimePitchAlgorithm = .timeDomain
                    self.syncDSP()
                    Task { [weak self] in
                        await self?.dsp.attach(to: item, asset: asset, loudnessDb: entry.loudnessDb)
                    }
                    let nextAuthDur = self.resolveDuration(for: nextTrack, streamDuration: nil, assetDuration: nil)
                    self.standbyAuthoritativeDuration = nextAuthDur > 0 ? nextAuthDur : nil
                    self.standbyLoudnessDb = entry.loudnessDb
                    let q = AudioQuality(rawValue: entry.qualityRaw) ?? .zs
                    self.standbyStreamMeta = StreamMeta(
                        requestedQuality: q,
                        effectiveQuality: q,
                        codec: entry.codec,
                        kbps: entry.kbps,
                        sampleRate: entry.sampleRate,
                        itag: 0,
                        loudnessDb: entry.loudnessDb,
                        networkLabel: "Cache local",
                        bitDepth: entry.bitDepth
                    )
                    self.standbyStatusWatch = item.publisher(for: \.status)
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] status in
                            guard let self, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                            if status == .readyToPlay {
                                self.standbyPlayer.preroll(atRate: Float(self.library.playbackSpeed)) { _ in }
                                let rem = self.duration - self.currentTime
                                let cf = self.effectiveCrossfadeSeconds
                                if cf > 0, self.isPlaying, self.repeatMode != .one, !self.sleepAtEndOfTrack,
                                   !self.isCrossfading, rem <= cf, rem > 0.25 {
                                    self.beginCrossfade(remaining: rem)
                                }
                            } else if status == .failed {
                                self.standbyIndex = nil
                                self.standbyTrack = nil
                                self.standbyStatusWatch = nil
                            }
                        }
                    self.standbyPlayer.volume = 0
                    self.standbyPlayer.replaceCurrentItem(with: item)
                    return
                }

                guard !self.library.offlineMode else {
                    self.standbyIndex = nil
                    self.standbyTrack = nil
                    return
                }

                let resolved = try await self.resolveCached(for: nextTrack)
                guard !Task.isCancelled, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                let requested: AudioQuality = (self.isCellular && self.library.dataSaver)
                    ? .low
                    : (self.isCellular ? self.library.cellularQuality : self.library.wifiQuality)
                guard let (format, effective) = YouTube.pickFormat(
                    from: resolved,
                    quality: requested,
                    isCellular: self.isCellular,
                    isConstrained: self.isConstrained
                ) else { return }

                let ua = format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent
                let asset = AVURLAsset(url: format.url, options: [AVURLAssetHTTPUserAgentKey: ua])
                await self.preloadAssetKeys(asset)
                guard !Task.isCancelled, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 10.0
                item.audioTimePitchAlgorithm = .timeDomain
                self.syncDSP()
                if !format.isHLS {
                    Task { [weak self] in
                        await self?.dsp.attach(to: item, asset: asset, loudnessDb: resolved.loudnessDb)
                    }
                    if !self.isCellular && !self.library.dataSaver {
                        Task {
                            await ZsoundAudioDiskCache.shared.cacheInBackground(trackId: resolved.videoId, format: format, quality: effective, loudnessDb: resolved.loudnessDb)
                        }
                    }
                }
                let nextStreamDur = self.trueLength(
                    format.durationSeconds ?? resolved.durationSeconds, audioId: resolved.videoId, track: nextTrack
                )
                let nextAuthDur = self.resolveDuration(for: nextTrack, streamDuration: nextStreamDur, assetDuration: nil)
                self.standbyAuthoritativeDuration = nextAuthDur > 0 ? nextAuthDur : nil
                self.standbyLoudnessDb = resolved.loudnessDb
                self.standbyStreamMeta = StreamMeta(
                    requestedQuality: requested,
                    effectiveQuality: effective,
                    codec: format.codec,
                    kbps: format.kbps,
                    sampleRate: format.sampleRate,
                    itag: format.itag,
                    loudnessDb: resolved.loudnessDb,
                    networkLabel: self.networkLabel,
                    bitDepth: format.bitDepth
                )
                self.standbyStatusWatch = item.publisher(for: \.status)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] status in
                        guard let self, self.standbyIndex == nextIdx, self.standbyTrack?.id == nextTrack.id else { return }
                        if status == .readyToPlay {
                            self.standbyPlayer.preroll(atRate: Float(self.library.playbackSpeed)) { _ in }
                            let rem = self.duration - self.currentTime
                            let cf = self.effectiveCrossfadeSeconds
                            if cf > 0, self.isPlaying, self.repeatMode != .one, !self.sleepAtEndOfTrack,
                               !self.isCrossfading, rem <= cf, rem > 0.25 {
                                self.beginCrossfade(remaining: rem)
                            }
                        } else if status == .failed {
                            self.logFailure("préchargement", self.standbyPlayer.currentItem)
                            if self.isOnline {
                                self.streamCache.removeAll()
                                Task { await ZsoundAudioExtractor.shared.onRefused() }
                            }
                            self.standbyIndex = nil
                            self.standbyTrack = nil
                            self.standbyStatusWatch = nil
                        }
                    }
                self.standbyPlayer.volume = 0
                self.standbyPlayer.replaceCurrentItem(with: item)
            } catch {
                if self.standbyIndex == nextIdx {
                    self.standbyIndex = nil
                    self.standbyTrack = nil
                    self.standbyStatusWatch = nil
                }
            }
        }
    }

    private func beginCrossfade(remaining: Double) {
        guard !isCrossfading, let nextIdx = standbyIndex, let nextTrack = standbyTrack, queue.indices.contains(nextIdx) else {
            if isCrossfading == false && standbyIndex != nil { cancelCrossfade() }
            return
        }

        // Immediately switch UI & clock to the incoming track (Spotify-style crossfade UX)
        commitListen()
        if let obs = timeObserver {
            activePlayer.removeTimeObserver(obs)
            timeObserver = nil
        }

        isCrossfading = true
        crossfadeDuration = min(library.crossfadeSeconds, max(0.5, remaining))
        crossfadeStart = Date()
        outgoingStartVolume = max(0.05, activePlayer.volume)

        standbyStatusWatch = nil
        standbyLoadTask?.cancel()
        standbyLoadTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil

        standbyPlayer.volume = 0
        standbyPlayer.playImmediately(atRate: Float(library.playbackSpeed))
        swap(&activePlayer, &standbyPlayer)

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = activePlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tickTime(time.seconds) }
        }

        outgoingLoudnessDb = activeLoudnessDb
        activeLoudnessDb = standbyLoudnessDb
        activeAuthoritativeDuration = standbyAuthoritativeDuration

        index = nextIdx
        current = nextTrack
        trackChangeDirection = 1
        listenedTrack = nextTrack
        listenedSeconds = 0
        loadedTrackId = nextTrack.id
        streamMeta = standbyStreamMeta
        isCurrentTrackCached = standbyStreamMeta?.itag == 0 // local files carry itag 0
        if let curItem = activePlayer.currentItem, let asset = curItem.asset as? AVURLAsset {
            attachActiveStatusWatch(to: curItem, asset: asset, track: nextTrack, resumeAt: 0, streamDur: standbyStreamMeta?.itag == 0 ? nil : standbyAuthoritativeDuration, isHLS: false, isRetry: true)
        }
        syncDSP()
        currentTime = max(0, activePlayer.currentTime().seconds.isFinite ? activePlayer.currentTime().seconds : 0)
        duration = standbyAuthoritativeDuration ?? knownSeconds(nextTrack)
        lastSecondCounted = Int(currentTime)
        isLoading = false
        isBuffering = false
        isPlaying = true
        currentArtworkImage = nil
        session.playedIds.insert(nextTrack.id)
        let pa = ZSAlgorithm.primaryArtist(nextTrack)
        if !pa.isEmpty {
            session.seedArtists = ([pa] + session.seedArtists.filter { $0 != pa }).prefix(4).map { $0 }
        }

        standbyTrack = nil
        standbyIndex = nil
        standbyStreamMeta = nil
        standbyLoudnessDb = nil
        standbyAuthoritativeDuration = nil

        library.recordTrackPlay(nextTrack)
        saveSession()
        updateLockScreen()
        fetchLockScreenArtwork(for: nextTrack)
        if !isBuildingMix {
            topUpRadioIfNeeded()
        }

        crossfadeTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.stepCrossfade() }
        }
        RunLoop.main.add(timer, forMode: .common)
        crossfadeTimer = timer
    }

    private func stepCrossfade() {
        guard isCrossfading, let start = crossfadeStart else { return }
        let dur = max(0.5, crossfadeDuration > 0 ? crossfadeDuration : library.crossfadeSeconds)
        let t = min(1.0, Date().timeIntervalSince(start) / dur)
        let (outG, inG) = ZSEqualizerDSP.equalPowerCrossfade(progress: t)
        // activePlayer = incoming track (fade-in), standbyPlayer = outgoing track (fade-out)
        standbyPlayer.volume = outG * outgoingStartVolume
        activePlayer.volume = inG * targetGain(for: activeLoudnessDb)
        if t >= 1.0 {
            finishCrossfade()
        }
    }

    private func finishCrossfade() {
        crossfadeTimer?.invalidate()
        crossfadeTimer = nil
        crossfadeStart = nil
        crossfadeDuration = 0
        isCrossfading = false
        outgoingLoudnessDb = nil
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil)
        activePlayer.volume = targetGain(for: activeLoudnessDb)
        triggerProactivePreload()
    }

    private func promoteStandbyInstant() {
        guard let nextIdx = standbyIndex, let nextTrack = standbyTrack, queue.indices.contains(nextIdx) else { return }
        commitListen()
        if let obs = timeObserver {
            activePlayer.removeTimeObserver(obs)
            timeObserver = nil
        }
        activePlayer.pause()
        activePlayer.replaceCurrentItem(with: nil)
        standbyStatusWatch = nil
        standbyLoadTask?.cancel()
        standbyLoadTask = nil

        swap(&activePlayer, &standbyPlayer)

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = activePlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tickTime(time.seconds) }
        }

        activeLoudnessDb = standbyLoudnessDb
        activeAuthoritativeDuration = standbyAuthoritativeDuration
        activePlayer.volume = targetGain(for: activeLoudnessDb)
        // Gapless: this deck already started by itself on the last sample of the previous track.
        let alreadyPlaying = gaplessArmed && activePlayer.currentTime().seconds > 0
        gaplessArmed = false
        ttfa = nil
        if !alreadyPlaying {
            ttfa = (asked: Date(), kind: "préchargé", from: 0)
            activePlayer.pause()
            activePlayer.playImmediately(atRate: Float(library.playbackSpeed))
        }

        index = nextIdx
        current = nextTrack
        trackChangeDirection = 1
        listenedTrack = nextTrack
        listenedSeconds = 0
        loadedTrackId = nextTrack.id
        streamMeta = standbyStreamMeta
        isCurrentTrackCached = standbyStreamMeta?.itag == 0 // local files carry itag 0
        if let curItem = activePlayer.currentItem, let asset = curItem.asset as? AVURLAsset {
            attachActiveStatusWatch(to: curItem, asset: asset, track: nextTrack, resumeAt: 0, streamDur: standbyStreamMeta?.itag == 0 ? nil : standbyAuthoritativeDuration, isHLS: false, isRetry: true)
        }
        syncDSP()
        currentTime = 0
        duration = standbyAuthoritativeDuration ?? knownSeconds(nextTrack)
        lastSecondCounted = 0
        isLoading = false
        isBuffering = false
        isPlaying = true
        currentArtworkImage = nil
        session.playedIds.insert(nextTrack.id)
        let pa = ZSAlgorithm.primaryArtist(nextTrack)
        if !pa.isEmpty {
            session.seedArtists = ([pa] + session.seedArtists.filter { $0 != pa }).prefix(4).map { $0 }
        }

        standbyTrack = nil
        standbyIndex = nil
        standbyStreamMeta = nil
        standbyLoudnessDb = nil
        standbyAuthoritativeDuration = nil

        library.recordTrackPlay(nextTrack)
        saveSession()
        updateLockScreen()
        fetchLockScreenArtwork(for: nextTrack)
        triggerProactivePreload()
    }

    /// [urgent]: the user is waiting for this track (tap), so a slow official-song lookup does not hold it back.
    private func resolveCached(for track: Track, urgent: Bool = false) async throws -> ResolvedStream {
        // Nothing is trusted here before the official song is known, so a clip kept in memory cannot hide it.
        if ZSOfficialAudio.ref(for: track.id) != nil, let hit = streamCache[track.id], hit.expiresAt > Date(),
           hit.videoId == ZSOfficialAudio.id(for: track.id) {
            return hit
        }
        let stream = try await ZsoundAudioExtractor.shared.resolve(track: track, urgent: urgent)
        if streamCache.count > 180 { streamCache.removeAll(keepingCapacity: true) }
        streamCache[track.id] = stream
        applyOfficialMetadata(for: track.id)
        return stream
    }

    private func resolveCached(videoId: String) async throws -> ResolvedStream {
        if let hit = streamCache[videoId], hit.expiresAt > Date() {
            return hit
        }
        let res = try await ZsoundAudioExtractor.shared.resolve(videoId: videoId)
        if streamCache.count > 180 { streamCache.removeAll(keepingCapacity: true) }
        streamCache[videoId] = res
        return res
    }

    private func prefetchUpcoming(count: Int) {
        // Lookups started for an older queue or track are obsolete.
        prefetchTasks.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        guard count > 0, !library.offlineMode else { return }
        let near = queue.indices.filter { $0 >= index - 1 && $0 <= index + count }.map { ZSOfficialAudio.id(for: queue[$0].id) }
        Task { await ZsoundAudioDiskCache.shared.cancelDownloads(except: Set(near)) }
        for offset in 1...count {
            let idx = index + offset
            guard queue.indices.contains(idx) else { break }
            let upcoming = queue[idx]
            prefetchTasks.append(Task(priority: .utility) {
                guard !Task.isCancelled else { return }
                _ = try? await resolveCached(for: upcoming)
                guard !Task.isCancelled else { return }
                let thumb = sizedThumb(officialized(upcoming).thumbnail, px: 720)
                if !thumb.isEmpty {
                    _ = await ImageLoader.shared.load(thumb)
                }
            })
        }
    }

    private func prefetchNextTrack() {
        guard let cur = current, prefetchedId != cur.id else { return }
        prefetchedId = cur.id
        if !queue.indices.contains(index + 1) {
            topUpRadioIfNeeded()
            return
        }
        prefetchUpcoming(count: 3)
        // Silently cache next 1-2 tracks to LRU disk cache in background
        for offset in 1...2 {
            let idx = index + offset
            guard queue.indices.contains(idx) else { break }
            let upcoming = queue[idx]
            Task { [weak self] in
                guard let self, self.offline.localAudioURL(for: upcoming.id) == nil else { return }
                if let resolved = try? await self.resolveCached(for: upcoming),
                   await !ZsoundAudioDiskCache.shared.isCached(resolved.videoId),
                   let (fmt, eff) = YouTube.pickFormat(
                       from: resolved,
                       quality: self.isCellular ? self.library.cellularQuality : self.library.wifiQuality,
                       isCellular: self.isCellular,
                       isConstrained: self.isConstrained
                   ),
                   !fmt.isHLS {
                    await ZsoundAudioDiskCache.shared.cacheInBackground(trackId: resolved.videoId, format: fmt, quality: eff, loudnessDb: resolved.loudnessDb)
                }
            }
        }
    }

    private func applySmartShuffle(seed: Track) {
        guard !upcomingSplit.next.isEmpty else { return }
        let seedId = seed.id
        Task {
            let recs = await YouTube.buildMix(
                seed: seed,
                profile: library.listenerProfile(session: session),
                recommendationState: library.recommendationState,
                liked: library.likes,
                recent: library.recents,
                mode: library.algoMode,
                limit: 12
            )
            guard shuffle, current?.id == seedId else { return }
            // Read now: the queue may have been edited while the suggestions were loading.
            let split = upcomingSplit
            let fresh = AudioVersionFilter.newSongs(recs, existing: queue)
            guard !fresh.isEmpty, !split.next.isEmpty else { return }
            queue = Array(queue.prefix(index + 1)) + split.manual + ZSAlgorithm.interleave(split.next, with: fresh, every: 4)
            triggerProactivePreload()
        }
    }

    private func cancelRadioTopUp() {
        radioTask?.cancel()
        radioTask = nil
        radioLoading = false
    }

    private func topUpRadioIfNeeded() {
        guard !isBuildingMix, !library.offlineMode else { return }
        guard let cur = current, library.autoplay, repeatMode == .off else { return }
        guard queue.count - index <= 2 else { return }
        guard !radioLoading, radioSeededId != cur.id else { return }
        radioLoading = true
        radioSeededId = cur.id
        let profile = library.listenerProfile(session: session)
        let liked = library.likes
        let recent = library.recents
        let recState = library.recommendationState
        let mode = library.algoMode
        radioTask = Task {
            let list = await YouTube.buildMix(seed: cur, profile: profile, recommendationState: recState, liked: liked, recent: recent, mode: mode, limit: 25)
            guard !Task.isCancelled else { return } // another list was started or the queue was cleared
            radioLoading = false
            let added = AudioVersionFilter.newSongs(list, existing: queue)
            if !added.isEmpty {
                queue.append(contentsOf: added)
                triggerProactivePreload()
            }
        }
    }

    private func loadRadioAndContinue(from track: Track) async {
        if library.offlineMode {
            setPlaying(false)
            return
        }
        _ = await mixBuildTask?.value
        await radioTask?.value
        guard current?.id == track.id else { return }
        if queue.indices.contains(index + 1) {
            playAt(index + 1)
            return
        }
        let list = await YouTube.buildMix(
            seed: track,
            profile: library.listenerProfile(session: session),
            recommendationState: library.recommendationState,
            liked: library.likes,
            recent: library.recents,
            mode: library.algoMode,
            limit: 25
        )
        guard current?.id == track.id else { return }
        let added = AudioVersionFilter.newSongs(list, existing: queue)
        if !added.isEmpty {
            let startIdx = queue.count
            queue.append(contentsOf: added)
            playAt(startIdx)
            return
        }
        setPlaying(false)
    }

    // MARK: - Lock Screen & Session

    private func fetchLockScreenArtwork(for track: Track) {
        if let localCover = offline.localCoverURL(for: track.id),
           let data = try? Data(contentsOf: localCover),
           let img = UIImage(data: data) {
            currentArtworkImage = img
            updateLockScreen()
            return
        }
        guard !library.offlineMode else { return }
        let thumb = sizedThumb(track.thumbnail, px: 544)
        guard !thumb.isEmpty else { return }
        Task {
            if let img = await ImageLoader.shared.load(thumb), current?.id == track.id {
                currentArtworkImage = img
                updateLockScreen()
            }
        }
    }

    private func updateLockScreen() {
        guard let track = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.displayTitle,
            MPMediaItemPropertyArtist: track.artistLine,
            MPMediaItemPropertyPlaybackDuration: duration > 0 ? duration : Double(track.seconds),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? library.playbackSpeed : 0.0,
        ]
        if !track.album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = track.album
        } else if let src = source?.title {
            info[MPMediaItemPropertyAlbumTitle] = src
        }
        if let img = currentArtworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func saveSession() {
        guard !queue.isEmpty, queue.indices.contains(index) else { return }
        let payload = SavedSession(
            queue: Array(queue.prefix(150)),
            index: min(index, 149),
            time: currentTime,
            source: source
        )
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(payload) {
                UserDefaults.standard.set(data, forKey: "zs.session")
            }
        }
    }

    private func restoreSession() {
        guard let data = UserDefaults.standard.data(forKey: "zs.session"),
              let saved = try? JSONDecoder().decode(SavedSession.self, from: data),
              saved.queue.indices.contains(saved.index)
        else { return }
        queue = saved.queue.map { officialized($0) }
        index = saved.index
        source = saved.source
        current = queue[saved.index]
        currentTime = saved.time
        duration = knownSeconds(queue[saved.index])
        resumeAtOnFirstPlay = saved.time
        updateLockScreen()
        var toWarm: [Track] = [saved.queue[saved.index]]
        if saved.queue.indices.contains(saved.index + 1) {
            toWarm.append(saved.queue[saved.index + 1])
        }
        prewarm(tracks: toWarm, limit: 2)
    }
}
