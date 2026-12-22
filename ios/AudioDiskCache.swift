// Zsound iOS: Foundation-only LRU disk audio cache + AVAssetResourceLoaderDelegate Range caching for zero-latency replays and offline-first playback.
import Foundation
#if canImport(AVFoundation)
import AVFoundation
import UniformTypeIdentifiers
#endif

struct CachedAudioEntry: Codable, Hashable, Sendable {
    let id: String
    let fileName: String
    let sizeBytes: Int64
    var lastAccessedAt: TimeInterval
    let codec: String
    let kbps: Int
    let sampleRate: Int
    let bitDepth: Int?
    let qualityRaw: String
    var loudnessDb: Double?

    init(
        id: String,
        fileName: String,
        sizeBytes: Int64,
        lastAccessedAt: TimeInterval,
        codec: String,
        kbps: Int,
        sampleRate: Int,
        bitDepth: Int?,
        qualityRaw: String,
        loudnessDb: Double? = nil
    ) {
        self.id = id
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.lastAccessedAt = lastAccessedAt
        self.codec = codec
        self.kbps = kbps
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.qualityRaw = qualityRaw
        self.loudnessDb = loudnessDb
    }
}

actor ZsoundAudioDiskCache {
    static let shared = ZsoundAudioDiskCache()
    static let maxCapKey = "zs.audioCacheMaxMB"
    static let allowedCapsMB: [Int] = [1024, 2048, 5120]
    static let defaultCapMB: Int = 2048

    private let baseDir: URL
    private let indexURL: URL
    private let maxConcurrentDownloads = 2
    private var entries: [String: CachedAudioEntry] = [:]
    private var loaded = false
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var saveTask: Task<Void, Never>?

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 90
        cfg.httpMaximumConnectionsPerHost = 3
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDir = baseDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDir = caches.appendingPathComponent("ZsoundAudioCache", isDirectory: true)
        }
        self.indexURL = self.baseDir.appendingPathComponent("index.json")
    }

    static func currentMaxSizeMB() -> Int {
        let raw = UserDefaults.standard.integer(forKey: maxCapKey)
        if allowedCapsMB.contains(raw) { return raw }
        if raw == 250 || raw == 500 { return 1024 }
        return defaultCapMB
    }

    func cacheDirectoryURL() -> URL {
        ensureLoaded()
        return baseDir
    }

    func storeCompletedFile(tempFileURL: URL, trackId: String, format: AudioFormat, quality: AudioQuality, loudnessDb: Double?) {
        guard !trackId.isEmpty else { return }
        ensureLoaded()
        let safeName = Self.sanitizedFileName(trackId: trackId, codec: format.codec)
        let destURL = baseDir.appendingPathComponent(safeName)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let attrs = try fm.attributesOfItem(atPath: tempFileURL.path)
            let size = (attrs[.size] as? Int64) ?? 0
            guard size > 4096 else {
                try? fm.removeItem(at: tempFileURL)
                return
            }
            try? fm.removeItem(at: destURL)
            try fm.moveItem(at: tempFileURL, to: destURL)
            let entry = CachedAudioEntry(
                id: trackId,
                fileName: safeName,
                sizeBytes: size,
                lastAccessedAt: Date().timeIntervalSince1970,
                codec: format.codec,
                kbps: format.kbps,
                sampleRate: format.sampleRate,
                bitDepth: format.bitDepth,
                qualityRaw: quality.rawValue,
                loudnessDb: loudnessDb
            )
            recordEntry(entry)
        } catch {
            try? fm.removeItem(at: tempFileURL)
        }
    }

    func maxSizeMB() -> Int {
        Self.currentMaxSizeMB()
    }

    func setMaxSizeMB(_ mb: Int) {
        let valid = Self.allowedCapsMB.contains(mb) ? mb : Self.defaultCapMB
        UserDefaults.standard.set(valid, forKey: Self.maxCapKey)
        ensureLoaded()
        evictIfNeeded()
        scheduleSave()
    }

    func totalUsageBytes() -> Int64 {
        ensureLoaded()
        return entries.values.reduce(0) { $0 + max(0, $1.sizeBytes) }
    }

    func cachedFile(for trackId: String) -> (url: URL, entry: CachedAudioEntry)? {
        ensureLoaded()
        guard var entry = entries[trackId] else { return nil }
        let fileURL = baseDir.appendingPathComponent(entry.fileName)
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path),
              let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? Int64,
              size > 4096
        else {
            entries.removeValue(forKey: trackId)
            scheduleSave()
            return nil
        }
        entry.lastAccessedAt = Date().timeIntervalSince1970
        entries[trackId] = entry
        scheduleSave()
        return (fileURL, entry)
    }

    func isCached(_ trackId: String) -> Bool {
        ensureLoaded()
        guard let entry = entries[trackId] else { return false }
        let fileURL = baseDir.appendingPathComponent(entry.fileName)
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    func cacheInBackground(trackId: String, format: AudioFormat, quality: AudioQuality, loudnessDb: Double?) {
        guard !trackId.isEmpty, !format.isHLS else { return }
        ensureLoaded()
        if let existing = entries[trackId] {
            let url = baseDir.appendingPathComponent(existing.fileName)
            if FileManager.default.fileExists(atPath: url.path) { return }
            entries.removeValue(forKey: trackId)
        }
        if inFlight[trackId] != nil { return }
        if inFlight.count >= maxConcurrentDownloads { return }

        let safeName = Self.sanitizedFileName(trackId: trackId, codec: format.codec)
        let destURL = baseDir.appendingPathComponent(safeName)
        let partURL = baseDir.appendingPathComponent("\(safeName).part")
        let ua = format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent
        let sess = self.session
        let formatURL = format.url
        let codec = format.codec
        let kbps = format.kbps
        let sampleRate = format.sampleRate
        let bitDepth = format.bitDepth
        let qRaw = quality.rawValue

        let task = Task<Void, Never> { [weak self] in
            defer {
                Task { await self?.finishInFlight(trackId: trackId) }
            }
            var req = URLRequest(url: formatURL)
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            // Without it YouTube slows the file down to its playback speed.
            req.setValue("bytes=0-", forHTTPHeaderField: "Range")
            guard !Task.isCancelled else { return }
            do {
                let (tempURL, resp) = try await sess.download(for: req)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 || code == 206 else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return
                }
                let fm = FileManager.default
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: partURL)
                try fm.moveItem(at: tempURL, to: partURL)
                let attrs = try fm.attributesOfItem(atPath: partURL.path)
                let size = (attrs[.size] as? Int64) ?? 0
                guard size > 4096 else {
                    try? fm.removeItem(at: partURL)
                    return
                }
                try? fm.removeItem(at: destURL)
                try fm.moveItem(at: partURL, to: destURL)
                let entry = CachedAudioEntry(
                    id: trackId,
                    fileName: safeName,
                    sizeBytes: size,
                    lastAccessedAt: Date().timeIntervalSince1970,
                    codec: codec,
                    kbps: kbps,
                    sampleRate: sampleRate,
                    bitDepth: bitDepth,
                    qualityRaw: qRaw,
                    loudnessDb: loudnessDb
                )
                await self?.recordEntry(entry)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
            }
        }
        inFlight[trackId] = task
    }

    /// Drops the downloads of tracks that left the queue or are no longer next.
    func cancelDownloads(except keep: Set<String>) {
        for (id, task) in inFlight where !keep.contains(id) {
            task.cancel()
            inFlight.removeValue(forKey: id)
        }
    }

    func clearAll() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        saveTask?.cancel()
        entries.removeAll()
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil) {
            for item in items { try? fm.removeItem(at: item) }
        }
        loaded = true
    }

    func trimForMemoryPressure() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    // Pure LRU eviction planner (unit-tested in ios/check/main.swift).
    static func evictLRU(entries: [CachedAudioEntry], maxBytes: Int64) -> (kept: [CachedAudioEntry], evicted: [CachedAudioEntry]) {
        guard maxBytes >= 0 else { return ([], entries) }
        let sorted = entries.sorted { $0.lastAccessedAt > $1.lastAccessedAt }
        var total: Int64 = 0
        var kept: [CachedAudioEntry] = []
        var evicted: [CachedAudioEntry] = []
        for entry in sorted {
            let sz = max(0, entry.sizeBytes)
            if total + sz <= maxBytes {
                total += sz
                kept.append(entry)
            } else {
                evicted.append(entry)
            }
        }
        return (kept, evicted)
    }

    private func finishInFlight(trackId: String) {
        inFlight.removeValue(forKey: trackId)
    }

    private func recordEntry(_ entry: CachedAudioEntry) {
        ensureLoaded()
        entries[entry.id] = entry
        evictIfNeeded()
        scheduleSave()
    }

    private func evictIfNeeded() {
        let capBytes = Int64(Self.currentMaxSizeMB()) * 1024 * 1024
        let result = Self.evictLRU(entries: Array(entries.values), maxBytes: capBytes)
        if result.evicted.isEmpty { return }
        let fm = FileManager.default
        for victim in result.evicted {
            entries.removeValue(forKey: victim.id)
            try? fm.removeItem(at: baseDir.appendingPathComponent(victim.fileName))
        }
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([CachedAudioEntry].self, from: data)
        else { return }
        var map: [String: CachedAudioEntry] = [:]
        for item in list {
            let url = baseDir.appendingPathComponent(item.fileName)
            if fm.fileExists(atPath: url.path) {
                map[item.id] = item
            }
        }
        entries = map
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = Array(entries.values)
        let target = indexURL
        let dir = baseDir
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: target, options: .atomic)
            }
        }
    }

    fileprivate static func sanitizedFileName(trackId: String, codec: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(trackId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(80))
        let low = codec.lowercased()
        let ext = (low.contains("opus") || low.contains("webm")) ? "webm" : "m4a"
        return "\(safe).\(ext)"
    }
}

#if canImport(AVFoundation)
/// Streams a remote audio file to AVPlayer while writing the same bytes to a sparse staging file (single pass).
/// Every byte range already received is served from disk, seeks open a new HTTP Range, and the finished file joins the LRU cache.
final class ZSAudioResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let customScheme = "zs-cache"
    private static let chunkSize = 256 * 1024
    private static let catchUpWindow = 512 * 1024
    private static let maxNetworkRetries = 5

    /// Serial queue owning all mutable state: AVFoundation callbacks and URLSession callbacks both run on it.
    let queue = DispatchQueue(label: "app.zsound.resourceloader", qos: .userInitiated)

    private let trackId: String
    private let format: AudioFormat
    private let quality: AudioQuality
    private let loudnessDb: Double?
    private let onCachedComplete: (@Sendable () -> Void)?
    private let stagingURL = FileManager.default.temporaryDirectory.appendingPathComponent("zs_rl_\(UUID().uuidString).tmp")
    private var file: FileHandle?
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var downloads: [Int: (task: URLSessionDataTask, position: Int)] = [:]
    private var have = IndexSet()
    private var total = 0
    private var contentType = UTType.mpeg4Audio.identifier
    private var networkFailures = 0
    private var closed = false
    private var committed = false
    private var session: URLSession?

    init(
        trackId: String,
        format: AudioFormat,
        quality: AudioQuality,
        loudnessDb: Double? = nil,
        onCachedComplete: (@Sendable () -> Void)? = nil
    ) {
        self.trackId = trackId
        self.format = format
        self.quality = quality
        self.loudnessDb = loudnessDb
        self.onCachedComplete = onCachedComplete
        super.init()
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.urlCache = nil
        let ops = OperationQueue()
        ops.maxConcurrentOperationCount = 1
        ops.underlyingQueue = queue
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: ops)
    }

    static func proxyURL(for remote: URL) -> URL? {
        guard var comps = URLComponents(url: remote, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = customScheme
        return comps.url
    }

    /// First byte missing from `have` at or after `offset`, or nil when everything up to `total` is present.
    static func firstMissingByte(in have: IndexSet, from offset: Int, total: Int) -> Int? {
        guard offset < total else { return nil }
        guard let run = have.rangeView(of: offset..<total).first, run.lowerBound == offset else { return offset }
        return run.upperBound < total ? run.upperBound : nil
    }

    func cancelAll() {
        queue.async { [self] in
            closed = true
            downloads.removeAll()
            pending.removeAll()
            session?.invalidateAndCancel()
            session = nil
            try? file?.close()
            file = nil
            if !committed { try? FileManager.default.removeItem(at: stagingURL) }
        }
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !closed else { return false }
        pending.append(loadingRequest)
        pump()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        // Downloads keep running so the whole track reaches the cache even when AVPlayer pauses its own buffering.
        pending.removeAll { $0 === loadingRequest }
    }

    /// Serves every pending request from bytes on disk, then makes sure a download is running for what is missing.
    private func pump() {
        guard !closed else { return }
        if total > 0 {
            let batch = pending
            pending = []
            pending = batch.filter { !serve($0) } + pending
        }
        for request in pending {
            let offset = Int(request.dataRequest?.currentOffset ?? 0)
            let covered = downloads.values.contains { $0.position <= offset && offset - $0.position <= Self.catchUpWindow }
            if !covered { startDownload(at: offset) }
        }
    }

    /// Returns true when the request is finished.
    private func serve(_ request: AVAssetResourceLoadingRequest) -> Bool {
        if request.isCancelled || request.isFinished { return true }
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(total)
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let end = data.requestsAllDataToEndOfResource
            ? total
            : min(total, Int(data.requestedOffset) + data.requestedLength)
        var offset = Int(data.currentOffset)
        let available = Self.firstMissingByte(in: have, from: offset, total: end) ?? end
        while offset < available {
            do {
                try file?.seek(toOffset: UInt64(offset))
                guard let chunk = try file?.read(upToCount: min(Self.chunkSize, available - offset)), !chunk.isEmpty else {
                    throw URLError(.cannotOpenFile)
                }
                data.respond(with: chunk)
                offset += chunk.count
            } catch {
                request.finishLoading(with: error)
                return true
            }
        }
        guard offset >= end else { return false }
        request.finishLoading()
        return true
    }

    private func startDownload(at offset: Int) {
        guard !closed, let session else { return }
        var req = URLRequest(url: format.url)
        req.setValue(format.userAgent.isEmpty ? ZsoundAudioExtractor.producerUserAgent : format.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: req)
        downloads[task.taskIdentifier] = (task, offset)
        task.resume()
    }

    private func fail(_ error: Error) {
        let failed = pending
        pending.removeAll()
        failed.forEach { $0.finishLoading(with: error) }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let id = dataTask.taskIdentifier
        guard !closed, let http = response as? HTTPURLResponse, let start = downloads[id]?.position else {
            completionHandler(.cancel)
            return
        }
        var length = 0
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = range.lastIndex(of: "/") {
            length = Int(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)) ?? 0
        } else if http.statusCode == 200 {
            // The server ignored Range and sends the file from its first byte.
            downloads[id]?.position = 0
            length = Int(http.expectedContentLength)
        }
        guard length > start else {
            downloads[id] = nil
            completionHandler(.cancel)
            fail(URLError(.badServerResponse))
            return
        }
        if total == 0 {
            total = length
            if let mime = http.mimeType, let type = UTType(mimeType: mime) { contentType = type.identifier }
            FileManager.default.createFile(atPath: stagingURL.path, contents: nil)
            file = try? FileHandle(forUpdating: stagingURL)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        guard !closed, let position = downloads[id]?.position else { return }
        do {
            guard let file else { throw URLError(.cannotWriteToFile) }
            try file.seek(toOffset: UInt64(position))
            try file.write(contentsOf: data)
        } catch {
            downloads[id] = nil
            dataTask.cancel()
            fail(error)
            return
        }
        let next = position + data.count
        have.insert(integersIn: position..<next)
        downloads[id]?.position = next
        networkFailures = 0
        pump()
        commitIfComplete()
        // Another download already fetched what follows: stop here, the completion handler fills the next gap.
        if next < total, have.contains(next) { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !closed, downloads.removeValue(forKey: task.taskIdentifier) != nil else { return }
        if let error, (error as? URLError)?.code != .cancelled {
            networkFailures += 1
            guard networkFailures <= Self.maxNetworkRetries else {
                fail(error)
                return
            }
            // Silent resume from the last received byte: 1, 2, 4, 8, 8 s.
            queue.asyncAfter(deadline: .now() + min(8, pow(2, Double(networkFailures - 1)))) { [weak self] in
                self?.resumeDownloads()
            }
            return
        }
        resumeDownloads()
    }

    private func resumeDownloads() {
        pump()
        guard !closed, total > 0, downloads.isEmpty,
              let gap = Self.firstMissingByte(in: have, from: 0, total: total) else { return }
        startDownload(at: gap)
    }

    private func commitIfComplete() {
        guard !committed, total > 0, Self.firstMissingByte(in: have, from: 0, total: total) == nil else { return }
        committed = true
        session?.finishTasksAndInvalidate()
        session = nil
        let (url, tid, fmt, q, db, done) = (stagingURL, trackId, format, quality, loudnessDb, onCachedComplete)
        // The open file handle stays valid after the move, so AVPlayer can keep reading from it.
        Task {
            await ZsoundAudioDiskCache.shared.storeCompletedFile(tempFileURL: url, trackId: tid, format: fmt, quality: q, loudnessDb: db)
            done?()
        }
    }
}
#endif
