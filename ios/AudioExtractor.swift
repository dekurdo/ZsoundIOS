// Zsound iOS: maison yt-dlp-inspired audio extraction layer (Foundation-only for macOS parser-check parity).
// Resolves native bestaudio streams directly without transcoding, with bounded TTL cache & request coalescing.
import Foundation
import os

actor ZsoundAudioExtractor {
    static let shared = ZsoundAudioExtractor()

    static let producerUserAgent = "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"
    static let androidVRUserAgent = "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
    static let iosUserAgent = "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"

    struct ClientProfile: Sendable {
        let id: String
        let name: String
        let version: String
        let userAgent: String
        let deviceMake: String
        let deviceModel: String
        let osName: String
        let osVersion: String
        let androidSdkVersion: Int?
        let origin: String
        let host: String
        let sendsVisitorData: Bool

        func clientDictionary(visitorData: String?) -> [String: Any] {
            var dict: [String: Any] = [
                "clientName": name,
                "clientVersion": version,
                "deviceMake": deviceMake,
                "deviceModel": deviceModel,
                "osName": osName,
                "osVersion": osVersion,
                "hl": "fr",
                "gl": "FR",
            ]
            if let androidSdkVersion {
                dict["androidSdkVersion"] = androidSdkVersion
            }
            if sendsVisitorData, let visitorData, !visitorData.isEmpty {
                dict["visitorData"] = visitorData
            }
            return dict
        }
    }

    /// IOS_PRODUCER comes first: its addresses really play. The two others answer "OK", but their audio is often
    /// refused (403) once opened, so they are only used after [opens] has checked them.
    private static let clientProfiles: [ClientProfile] = [
        ClientProfile(
            id: "92",
            name: "IOS_PRODUCER",
            version: "0.147.945",
            userAgent: producerUserAgent,
            deviceMake: "Apple",
            deviceModel: "iPhone16,2",
            osName: "iPhone",
            osVersion: "18.3.2.22D82",
            androidSdkVersion: nil,
            origin: "https://www.youtube.com",
            host: "https://www.youtube.com",
            sendsVisitorData: false
        ),
        ClientProfile(
            id: "5",
            name: "IOS",
            version: "20.10.4",
            userAgent: iosUserAgent,
            deviceMake: "Apple",
            deviceModel: "iPhone16,2",
            osName: "iPhone",
            osVersion: "18.3.2.22D82",
            androidSdkVersion: nil,
            origin: "https://www.youtube.com",
            host: "https://www.youtube.com",
            sendsVisitorData: false
        ),
        ClientProfile(
            id: "28",
            name: "ANDROID_VR",
            version: "1.65.10",
            userAgent: androidVRUserAgent,
            deviceMake: "Oculus",
            deviceModel: "Quest 3",
            osName: "Android",
            osVersion: "12L",
            androidSdkVersion: 32,
            origin: "https://www.youtube.com",
            host: "https://www.youtube.com",
            sendsVisitorData: true
        ),
    ]

    static let refreshMarginSeconds: TimeInterval = 600

    private struct PersistedAudioFormat: Codable {
        let itag: Int
        let url: String
        let codec: String
        let kbps: Int
        let sampleRate: Int
        let contentLength: Int64
        let isHLS: Bool
        let userAgent: String
        let durationSeconds: Double?
        let bitDepth: Int?
    }

    private struct PersistedStream: Codable {
        let formats: [PersistedAudioFormat]
        let loudnessDb: Double?
        let expiresAt: TimeInterval
        let durationSeconds: Double?
    }

    private let maxCacheEntries = 200
    private var streamCache: [String: ResolvedStream] = [:]
    private var officialLookups: [String: Task<ResolvedStream?, Never>] = [:]
    private var inFlight: [String: Task<ResolvedStream, Error>] = [:]
    private var visitorData: String?
    private var verifyUntil = Date.distantPast
    private static let log = Logger(subsystem: "app.zsound", category: "Extractor")
    private var diskCacheLoaded = false
    private var saveDiskTask: Task<Void, Never>?
    private let diskCacheURL: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("ZsoundStreamURLCache.json")
    }()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 18
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func updateVisitorData(_ value: String?) {
        if let value, !value.isEmpty {
            visitorData = value
        }
    }

    func clearCache() {
        streamCache.removeAll(keepingCapacity: false)
        ZSOfficialAudio.clear()
        saveDiskTask?.cancel()
        try? FileManager.default.removeItem(at: diskCacheURL)
        diskCacheLoaded = true
    }

    /// A player could not open an address (403, 410): the others come from the same network or client, so all are
    /// dropped and every client is checked for real during the next half hour.
    func onRefused() {
        loadDiskCacheIfNeeded()
        verifyUntil = Date().addingTimeInterval(1800)
        streamCache.removeAll()
        scheduleSaveDiskCache()
    }

    func evict(videoId: String) {
        loadDiskCacheIfNeeded()
        streamCache.removeValue(forKey: videoId)
        streamCache.removeValue(forKey: ZSOfficialAudio.id(for: videoId))
        scheduleSaveDiskCache()
    }

    /// Audio of [track]: its official song when YouTube Music has one. [urgent] (the user is waiting) gives a slow
    /// lookup 0.8 s (2 s for a clip) after the track's own stream is ready, then plays that one; the answer is kept.
    func resolve(track: Track, bypassCache: Bool = false, urgent: Bool = false) async throws -> ResolvedStream {
        if let known = ZSOfficialAudio.ref(for: track.id) {
            if OfficialTrackResolver.isCacheEntryStale(ref: known, track: track) {
                ZSOfficialAudio.remove(for: track.id)
            } else {
                return try await resolve(videoId: known.id, bypassCache: bypassCache)
            }
        }
        // Unstructured on purpose: a clip's own stream must never hold back its official song.
        let own = Task { try await self.resolve(videoId: track.id, bypassCache: bypassCache) }
        let lookup = officialLookup(for: track, own: own)
        let official = urgent ? await Self.firstAnswer(lookup, own: own, grace: AudioVersionFilter.isExplicitClip(track) ? 2 : 0.8) : await lookup.value
        if let official { return official }
        return try await own.value
    }

    private func officialLookup(for track: Track, own: Task<ResolvedStream, Error>) -> Task<ResolvedStream?, Never> {
        if let running = officialLookups[track.id] { return running }
        let task = Task { () -> ResolvedStream? in
            let found = await self.findOfficial(for: track, own: own)
            self.officialLookups[track.id] = nil
            return found
        }
        officialLookups[track.id] = task
        return task
    }

    /// Official song's stream, or nil when the track's own audio is the right one (or nothing better exists).
    private func findOfficial(for track: Track, own: Task<ResolvedStream, Error>) async -> ResolvedStream? {
        var song = await YouTube.officialVersion(of: track)
        if song?.id == track.id {
            ZSOfficialAudio.remember(track.id, id: track.id, seconds: 0, track: song)
            return nil
        }
        if song == nil {
            // No pairing known and longer than the song itself: look for the official audio of the same length.
            let ownSeconds = (try? await own.value)?.durationSeconds
            if ZSTrackDuration.needsOfficialAudio(trackSeconds: track.seconds, streamDuration: ownSeconds) {
                song = await YouTube.findStudioVersion(for: track, matchingLength: true)
            }
        }
        guard let song, song.id != track.id, let stream = try? await resolve(videoId: song.id) else { return nil }
        let seconds = ZSTrackDuration.trueEnd(stream.durationSeconds, officialSeconds: song.seconds) ?? 0
        ZSOfficialAudio.remember(track.id, id: song.id, seconds: seconds, track: song)
        return stream
    }

    /// The lookup's answer, or nil once [grace] seconds have passed after the track's own stream became ready.
    private static func firstAnswer(
        _ lookup: Task<ResolvedStream?, Never>,
        own: Task<ResolvedStream, Error>,
        grace: Double
    ) async -> ResolvedStream? {
        let answers = AsyncStream<ResolvedStream?> { continuation in
            Task {
                continuation.yield(await lookup.value)
                continuation.finish()
            }
            Task {
                guard (try? await own.value) != nil else { return }
                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                continuation.yield(nil)
                continuation.finish()
            }
        }
        for await answer in answers { return answer }
        return nil
    }

    func resolve(videoId: String, bypassCache: Bool = false) async throws -> ResolvedStream {
        loadDiskCacheIfNeeded()
        if !bypassCache, let hit = streamCache[videoId], hit.expiresAt > Date() {
            if hit.expiresAt.timeIntervalSinceNow < Self.refreshMarginSeconds {
                Task { [weak self] in
                    _ = try? await self?.resolve(videoId: videoId, bypassCache: true)
                }
            }
            return hit
        }
        if !bypassCache, let running = inFlight[videoId] {
            return try await running.value
        }

        let currentVisitor = self.visitorData
        let sess = self.session
        let verifiesAll = Date() < verifyUntil
        let task = Task<ResolvedStream, Error> {
            try await Self.fetchBestNativeStream(videoId: videoId, visitorData: currentVisitor, session: sess, verifiesAll: verifiesAll)
        }
        inFlight[videoId] = task
        defer { inFlight.removeValue(forKey: videoId) }

        var resolved = try await task.value
        resolved.videoId = videoId
        insertStream(resolved, forKey: videoId)
        return resolved
    }

    private func insertStream(_ stream: ResolvedStream, forKey key: String) {
        if streamCache.count >= maxCacheEntries {
            let now = Date()
            streamCache = streamCache.filter { $0.value.expiresAt > now }
            if streamCache.count >= maxCacheEntries {
                let overflow = streamCache.count - maxCacheEntries + 24
                let keysToDrop = streamCache
                    .sorted { $0.value.expiresAt < $1.value.expiresAt }
                    .prefix(max(1, overflow))
                    .map(\.key)
                for k in keysToDrop {
                    streamCache.removeValue(forKey: k)
                }
            }
        }
        streamCache[key] = stream
        scheduleSaveDiskCache()
    }

    private func loadDiskCacheIfNeeded() {
        guard !diskCacheLoaded else { return }
        diskCacheLoaded = true
        guard let data = try? Data(contentsOf: diskCacheURL),
              let decoded = try? JSONDecoder().decode([String: PersistedStream].self, from: data)
        else { return }
        let now = Date().timeIntervalSince1970
        for (key, item) in decoded where item.expiresAt > now {
            let formats: [AudioFormat] = item.formats.compactMap { f in
                guard let url = URL(string: f.url) else { return nil }
                return AudioFormat(
                    itag: f.itag,
                    url: url,
                    codec: f.codec,
                    kbps: f.kbps,
                    sampleRate: f.sampleRate,
                    contentLength: f.contentLength,
                    isHLS: f.isHLS,
                    userAgent: f.userAgent,
                    durationSeconds: f.durationSeconds,
                    bitDepth: f.bitDepth
                )
            }
            if !formats.isEmpty {
                streamCache[key] = ResolvedStream(
                    formats: formats,
                    loudnessDb: item.loudnessDb,
                    expiresAt: Date(timeIntervalSince1970: item.expiresAt),
                    durationSeconds: item.durationSeconds
                )
                streamCache[key]?.videoId = key
            }
        }
    }

    private func scheduleSaveDiskCache() {
        saveDiskTask?.cancel()
        let now = Date().timeIntervalSince1970
        let snapshot = streamCache
            .filter { $0.value.expiresAt.timeIntervalSince1970 > now }
            .sorted { $0.value.expiresAt > $1.value.expiresAt }
            .prefix(160)
        var encodedMap: [String: PersistedStream] = [:]
        for (key, s) in snapshot {
            let pFormats = s.formats.map { f in
                PersistedAudioFormat(
                    itag: f.itag,
                    url: f.url.absoluteString,
                    codec: f.codec,
                    kbps: f.kbps,
                    sampleRate: f.sampleRate,
                    contentLength: f.contentLength,
                    isHLS: f.isHLS,
                    userAgent: f.userAgent,
                    durationSeconds: f.durationSeconds,
                    bitDepth: f.bitDepth
                )
            }
            encodedMap[key] = PersistedStream(
                formats: pFormats,
                loudnessDb: s.loudnessDb,
                expiresAt: s.expiresAt.timeIntervalSince1970,
                durationSeconds: s.durationSeconds
            )
        }
        let target = diskCacheURL
        saveDiskTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(encodedMap) {
                try? data.write(to: target, options: .atomic)
            }
        }
    }

    // MARK: - Multi-client yt-dlp-style extraction (no transcoding)

    private static func fetchBestNativeStream(
        videoId: String,
        visitorData: String?,
        session: URLSession,
        verifiesAll: Bool
    ) async throws -> ResolvedStream {
        var lastStatus: String?
        var lastReason: String?
        var networkError: URLError?

        for (i, profile) in clientProfiles.enumerated() {
            do {
                guard let json = try await postPlayer(
                    profile: profile,
                    videoId: videoId,
                    visitorData: visitorData,
                    session: session
                ) else { continue }
                let parsed = parseAudioStream(from: json, userAgent: profile.userAgent)
                guard let stream = parsed.stream else {
                    lastStatus = parsed.status
                    lastReason = parsed.reason
                    continue
                }
                if i > 0 || verifiesAll, await !opens(stream, client: profile.name, session: session) {
                    networkError = URLError(.badServerResponse)
                    continue
                }
                Self.log.notice("Source \(profile.name, privacy: .public), \(stream.formats.count) formats")
                // If only HLS manifest was returned, try expanding highest-bitrate audio variant
                if stream.formats.allSatisfy(\.isHLS), let hls = stream.formats.first {
                    let extra = await parseHLSAudioVariants(from: hls.url, userAgent: hls.userAgent, durationSeconds: stream.durationSeconds, session: session)
                    if !extra.isEmpty {
                        return ResolvedStream(
                            formats: extra,
                            loudnessDb: stream.loudnessDb,
                            expiresAt: stream.expiresAt,
                            durationSeconds: stream.durationSeconds
                        )
                    }
                }
                return stream
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                networkError = error as? URLError
                lastReason = error.localizedDescription
            }
        }

        // The player retries by itself after a URLError; the other errors are final.
        if let networkError { throw networkError }
        if lastStatus == "LOGIN_REQUIRED" {
            throw Failure("Limite temporaire anti-bot détectée sur cette connexion. Passe en 4G/5G ou réessaie dans un instant.")
        }
        throw Failure("Flux indisponible : \(lastReason ?? "source non accessible")")
    }

    /// Opens the audio like the player does: a request for two bytes is accepted even when playback is refused.
    private static func opens(_ stream: ResolvedStream, client: String, session: URLSession) async -> Bool {
        guard let format = stream.formats.first(where: { !$0.isHLS }) else { return true }
        var req = URLRequest(url: format.url)
        req.setValue(format.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await session.bytes(for: req) else { return true }
        bytes.task.cancel()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 { Self.log.error("Source \(client, privacy: .public) refused: HTTP \(code)") }
        return code < 400
    }

    private static func postPlayer(
        profile: ClientProfile,
        videoId: String,
        visitorData: String?,
        session: URLSession
    ) async throws -> [String: Any]? {
        guard let url = URL(string: "\(profile.host)/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(profile.origin, forHTTPHeaderField: "Origin")
        request.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(profile.id, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(profile.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        if profile.sendsVisitorData, let visitorData, !visitorData.isEmpty {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        let body: [String: Any] = [
            "context": ["client": profile.clientDictionary(visitorData: visitorData)],
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    nonisolated static func parseAudioStream(
        from json: [String: Any]?,
        userAgent: String
    ) -> (stream: ResolvedStream?, status: String?, reason: String?) {
        let playability = json?["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String
        let reason = (playability?["reason"] as? String) ?? status

        guard status == "OK" else {
            return (nil, status, reason)
        }

        let streaming = json?["streamingData"] as? [String: Any]
        let adaptive = (streaming?["adaptiveFormats"] as? [[String: Any]]) ?? []
        var formats: [AudioFormat] = adaptive.compactMap { raw in
            guard let addr = raw["url"] as? String,
                  let url = URL(string: addr),
                  let mime = raw["mimeType"] as? String
            else { return nil }
            let lowMime = mime.lowercased()
            let isFlac = lowMime.hasPrefix("audio/flac") || lowMime.hasPrefix("audio/x-flac") || lowMime.contains("codecs=\"flac")
            let isAlac = lowMime.contains("alac")
            let isMp4 = lowMime.hasPrefix("audio/mp4")
            let isOpusInMp4 = isMp4 && lowMime.contains("opus")
            guard isMp4 || isFlac || isAlac else { return nil }

            let itag = raw["itag"] as? Int ?? 0
            let bitrate = (raw["averageBitrate"] as? Int) ?? (raw["bitrate"] as? Int) ?? 0
            let kbps = Int((Double(bitrate) / 1000.0).rounded())
            let sampleRate = Int((raw["audioSampleRate"] as? String) ?? "")
                ?? (raw["audioSampleRate"] as? Int)
                ?? (isOpusInMp4 ? 48000 : 44100)
            let length = Int64((raw["contentLength"] as? String) ?? "") ?? Int64(raw["contentLength"] as? Int ?? 0)
            let durMs = Double((raw["approxDurationMs"] as? String) ?? "") ?? (raw["approxDurationMs"] as? Double)
            let durSecs: Double? = (durMs ?? 0) > 1000 ? (durMs! / 1000.0) : nil
            let codecLabel: String = isFlac ? "FLAC" : (isAlac ? "ALAC" : (isOpusInMp4 ? "Opus" : "AAC"))
            let depth: Int? = (isFlac || isAlac) ? (sampleRate > 48000 ? 24 : 16) : nil
            let fallbackKbps = itag == 139 ? 48 : (itag == 141 || itag == 774 ? 256 : 128)
            return AudioFormat(
                itag: itag,
                url: url,
                codec: codecLabel,
                kbps: kbps > 0 ? kbps : fallbackKbps,
                sampleRate: sampleRate,
                contentLength: length,
                isHLS: false,
                userAgent: userAgent,
                durationSeconds: durSecs,
                bitDepth: depth
            )
        }

        let videoDetails = json?["videoDetails"] as? [String: Any]
        let lengthSecsRaw = Double((videoDetails?["lengthSeconds"] as? String) ?? "")
            ?? (videoDetails?["lengthSeconds"] as? Double)
            ?? (videoDetails?["lengthSeconds"] as? Int).map(Double.init)
        let formatDur = formats.compactMap(\.durationSeconds).first(where: { $0 > 1 })
        let streamDuration: Double? = formatDur ?? ((lengthSecsRaw ?? 0) > 0 ? lengthSecsRaw : nil)

        if formats.isEmpty, let hls = streaming?["hlsManifestUrl"] as? String, let hlsURL = URL(string: hls) {
            formats.append(AudioFormat(
                itag: 0,
                url: hlsURL,
                codec: "AAC HLS",
                kbps: 128,
                sampleRate: 44100,
                contentLength: 0,
                isHLS: true,
                userAgent: userAgent,
                durationSeconds: streamDuration
            ))
        }

        guard !formats.isEmpty else {
            return (nil, status, "Aucun flux audio compatible (AAC / FLAC / ALAC)")
        }

        let audioConfig = (json?["playerConfig"] as? [String: Any])?["audioConfig"] as? [String: Any]
        let loudnessDb = audioConfig?["loudnessDb"] as? Double
        let exp = formats.compactMap { format -> Date? in
            guard let comp = URLComponents(url: format.url, resolvingAgainstBaseURL: false),
                  let raw = comp.queryItems?.first(where: { $0.name == "expire" })?.value,
                  let ts = TimeInterval(raw)
            else { return nil }
            return Date(timeIntervalSince1970: ts)
        }.min() ?? Date().addingTimeInterval(4 * 3600)

        return (ResolvedStream(
            formats: formats,
            loudnessDb: loudnessDb,
            expiresAt: exp.addingTimeInterval(-600),
            durationSeconds: streamDuration
        ), status, nil)
    }

    private static func parseHLSAudioVariants(
        from manifestURL: URL,
        userAgent: String,
        durationSeconds: Double?,
        session: URLSession
    ) async -> [AudioFormat] {
        var req = URLRequest(url: manifestURL)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)
        else { return [] }

        var out: [AudioFormat] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-MEDIA:") && line.contains("TYPE=AUDIO") else { continue }
            guard let uriRange = line.range(of: "URI=\"") else { continue }
            let rest = line[uriRange.upperBound...]
            guard let endQuote = rest.firstIndex(of: "\"") else { continue }
            let uriString = String(rest[..<endQuote])
            guard let audioURL = URL(string: uriString, relativeTo: manifestURL)?.absoluteURL else { continue }
            let isHigh = line.lowercased().contains("256") || line.contains("group_id=\"234\"") || line.contains("GROUP-ID=\"234\"")
            out.append(AudioFormat(
                itag: isHigh ? 234 : 233,
                url: audioURL,
                codec: "AAC HLS",
                kbps: isHigh ? 128 : 48,
                sampleRate: 44100,
                contentLength: 0,
                isHLS: true,
                userAgent: userAgent,
                durationSeconds: durationSeconds
            ))
        }
        return out
    }

    /// Selects the highest-quality native stream (`bestaudio`) without ever transcoding.
    nonisolated static func pickFormat(
        from resolved: ResolvedStream,
        quality: AudioQuality,
        isCellular: Bool,
        isConstrained: Bool
    ) -> (AudioFormat, AudioQuality)? {
        guard !resolved.formats.isEmpty else { return nil }
        let effective: AudioQuality
        switch quality {
        case .auto:
            if isConstrained { effective = .low }
            else if isCellular { effective = .normal }
            else { effective = .zs }
        default:
            effective = quality
        }

        let formats = resolved.formats
        switch effective {
        case .low:
            if let f = formats.first(where: { $0.itag == 139 }) { return (f, .low) }
            if let minF = formats.min(by: { $0.kbps < $1.kbps }) { return (minF, .low) }
        case .normal:
            if let f = formats.first(where: { $0.itag == 140 }) { return (f, .normal) }
            if let near = formats.min(by: { abs($0.kbps - 128) < abs($1.kbps - 128) }) { return (near, .normal) }
        case .zs, .auto:
            // Prefer native lossless (FLAC / ALAC) first, then highest native bitrate direct audio (no transcoding)
            if let lossless = formats
                .filter(\.isLossless)
                .max(by: { ($0.sampleRate, $0.bitDepth ?? 16, $0.kbps) < ($1.sampleRate, $1.bitDepth ?? 16, $1.kbps) }) {
                return (lossless, .zs)
            }
            let direct = formats.filter { !$0.isHLS }
            let pool = direct.isEmpty ? formats : direct
            if let hi = pool.filter({ $0.itag == 141 || $0.itag == 774 || $0.kbps >= 256 })
                .max(by: { ($0.kbps, $0.sampleRate) < ($1.kbps, $1.sampleRate) }) {
                return (hi, .zs)
            }
            if let maxF = pool.max(by: { ($0.kbps, $0.sampleRate) < ($1.kbps, $1.sampleRate) }) {
                return (maxF, .zs)
            }
        }
        return formats.first.map { ($0, effective) }
    }

    /// Picks a lighter direct audio format for weak-network fast fallback (> 850 ms initial stall).
    nonisolated static func pickFastFallbackFormat(from resolved: ResolvedStream, excluding itag: Int) -> AudioFormat? {
        let light = resolved.formats.filter { !$0.isHLS && $0.itag != itag && $0.kbps <= 140 }
        if let preferred = light.first(where: { $0.itag == 140 })
            ?? light.first(where: { $0.itag == 249 })
            ?? light.first(where: { $0.itag == 139 }) {
            return preferred
        }
        return light.min(by: { $0.kbps < $1.kbps })
    }
}
