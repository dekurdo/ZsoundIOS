// Zsound iOS: shared Foundation-only data models and formatting helpers.
import Foundation

enum CollectionKind: String, Codable, Hashable, Sendable {
    case album
    case playlist
    case artist
    case mood
    case local
    case liked
    case recent
    case mix
    case search
    case radio
    case shelf
    case downloads

    var labelFR: String {
        switch self {
        case .album: return "Album"
        case .playlist: return "Playlist"
        case .artist: return "Artiste"
        case .mood: return "Genre"
        case .local: return "Ta playlist"
        case .liked: return "Titres likés"
        case .recent: return "Récents"
        case .mix: return "ZS Mix"
        case .search: return "Recherche"
        case .radio: return "Radio"
        case .shelf: return "Sélection"
        case .downloads: return "Téléchargements"
        }
    }
}

struct TrackArtist: Identifiable, Codable, Hashable, Sendable {
    let name: String
    let browseId: String?

    var id: String {
        if let browseId, !browseId.isEmpty { return browseId }
        return "name:\(name.lowercased())"
    }
}

enum ArtistParser {
    private static let featClauseRegex = try? NSRegularExpression(
        pattern: "(?:\\(|\\[)?\\b(?:avec|with|featuring|feat\\.?|ft\\.?)\\s+([^\\)\\]]+)(?:\\)|\\])?",
        options: [.caseInsensitive]
    )

    static func splitArtistNames(_ raw: String) -> [String] {
        let trimmedInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return [] }
        let ciSeparators = [
            " featuring ", " feat. ", " feat ", " ft. ", " ft ",
            " avec ", " with ", " & ", " et ",
        ]
        var out: [String] = []
        var seen = Set<String>()
        for commaPart in trimmedInput.components(separatedBy: ",") {
            var seg = commaPart.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !seg.isEmpty else { continue }
            for sep in ciSeparators {
                seg = seg.replacingOccurrences(of: sep, with: ",", options: .caseInsensitive)
            }
            seg = seg.replacingOccurrences(of: " × ", with: ",")
            seg = seg.replacingOccurrences(of: " x ", with: ",")
            seg = seg.replacingOccurrences(of: " • ", with: ",")
            seg = seg.replacingOccurrences(of: " · ", with: ",")
            seg = seg.replacingOccurrences(of: " / ", with: ",")
            for piece in seg.components(separatedBy: ",") {
                let clean = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                if seen.insert(clean.lowercased()).inserted {
                    out.append(clean)
                }
            }
        }
        return out
    }

    static func extractFeaturedArtists(fromTitle title: String) -> [String] {
        guard let regex = featClauseRegex else { return [] }
        let nsRange = NSRange(title.startIndex..<title.endIndex, in: title)
        let matches = regex.matches(in: title, range: nsRange)
        var out: [String] = []
        var seen = Set<String>()
        for match in matches where match.numberOfRanges > 1 {
            guard let range = Range(match.range(at: 1), in: title) else { continue }
            let clause = String(title[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            for name in splitArtistNames(clause) {
                if seen.insert(name.lowercased()).inserted {
                    out.append(name)
                }
            }
        }
        return out
    }

    static func initials(for name: String) -> String {
        let parts = name.split { $0.isWhitespace || $0 == "." || $0 == "-" }.filter { !$0.isEmpty }
        if parts.isEmpty { return "?" }
        if parts.count == 1 { return String(parts[0].prefix(2)).uppercased() }
        let first = parts[0].prefix(1)
        let second = parts[1].prefix(1)
        return "\(first)\(second)".uppercased()
    }

    private static func normalizedKey(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func merge(_ lists: [[TrackArtist]]) -> [TrackArtist] {
        var result: [TrackArtist] = []
        var indexByKey: [String: Int] = [:]

        func insertOne(_ rawName: String, browseId: String?) {
            let cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else { return }
            let key = normalizedKey(cleanName)
            guard !key.isEmpty else { return }
            if let existingIdx = indexByKey[key] {
                if (result[existingIdx].browseId ?? "").isEmpty, let bid = browseId, !bid.isEmpty {
                    result[existingIdx] = TrackArtist(name: result[existingIdx].name, browseId: bid)
                }
            } else {
                indexByKey[key] = result.count
                result.append(TrackArtist(name: cleanName, browseId: browseId))
            }
        }

        for list in lists {
            for item in list {
                let cleanName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanName.isEmpty else { continue }
                let split = splitArtistNames(cleanName)
                if split.count > 1 {
                    for part in split {
                        insertOne(part, browseId: nil)
                    }
                } else {
                    insertOne(cleanName, browseId: item.browseId)
                }
            }
        }
        return result
    }

    static func canonicalName(_ name: String) -> String {
        let stripped = stripArtistSuffixes(name)
        let folded = stripped.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        let cleaned = folded.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(cleaned)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    static func compactName(_ name: String) -> String {
        canonicalName(name).replacingOccurrences(of: " ", with: "")
    }

    private static func stripArtistSuffixes(_ name: String) -> String {
        var out = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [" - topic", " topic", " official"]
        var changed = true
        while changed {
            changed = false
            let lower = out.lowercased()
            for suffix in suffixes where lower.hasSuffix(suffix) {
                let endIdx = out.index(out.endIndex, offsetBy: -suffix.count)
                out = String(out[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return out
    }

    static func namesMatch(_ a: String, _ b: String) -> Bool {
        let ca = canonicalName(a)
        let cb = canonicalName(b)
        guard !ca.isEmpty, !cb.isEmpty else { return false }
        if ca == cb { return true }
        let compA = compactName(a)
        let compB = compactName(b)
        return !compA.isEmpty && compA == compB
    }

    static func bestArtistMatch(named target: String, top: CollectionItem?, artists: [CollectionItem]) -> CollectionItem? {
        let targetCanonical = canonicalName(target)
        guard !targetCanonical.isEmpty else { return nil }

        var candidates: [CollectionItem] = []
        var seenIds = Set<String>()
        if let top, top.kind == .artist, seenIds.insert(top.id).inserted {
            candidates.append(top)
        }
        for col in artists where col.kind == .artist {
            if seenIds.insert(col.id).inserted {
                candidates.append(col)
            }
        }

        if let exact = candidates.first(where: { canonicalName($0.title) == targetCanonical }) {
            return exact
        }
        return candidates.first(where: { namesMatch($0.title, target) })
    }

    static func canonicalThumbKey(_ url: String) -> String {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if let qIdx = trimmed.firstIndex(of: "?") {
            trimmed = String(trimmed[..<qIdx])
        }
        if let range = trimmed.range(of: "=[ws]\\d+", options: .regularExpression) {
            trimmed = String(trimmed[..<range.lowerBound])
        }
        return trimmed
    }
}

struct Track: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artistId: String?
    let artists: [TrackArtist]?
    let album: String
    let albumId: String?
    let seconds: Int
    let thumbnail: String
    let isMusicVideo: Bool

    init(
        id: String,
        title: String,
        artist: String,
        artistId: String? = nil,
        artists: [TrackArtist]? = nil,
        album: String = "",
        albumId: String? = nil,
        seconds: Int = 0,
        thumbnail: String = "",
        isMusicVideo: Bool = false
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.artistId = artistId
        self.artists = artists
        self.album = album
        self.albumId = albumId
        self.seconds = seconds
        self.thumbnail = thumbnail
        self.isMusicVideo = isMusicVideo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = try c.decode(String.self, forKey: .artist)
        artistId = try c.decodeIfPresent(String.self, forKey: .artistId)
        artists = try c.decodeIfPresent([TrackArtist].self, forKey: .artists)
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        albumId = try c.decodeIfPresent(String.self, forKey: .albumId)
        seconds = try c.decodeIfPresent(Int.self, forKey: .seconds) ?? 0
        thumbnail = try c.decodeIfPresent(String.self, forKey: .thumbnail) ?? ""
        isMusicVideo = try c.decodeIfPresent(Bool.self, forKey: .isMusicVideo) ?? false
    }

    var resolvedArtists: [TrackArtist] {
        let primary: [TrackArtist] = {
            if let artists, !artists.isEmpty {
                return artists
            }
            let names = ArtistParser.splitArtistNames(artist)
            if names.isEmpty {
                let clean = artist.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return [] }
                return [TrackArtist(name: clean, browseId: artistId)]
            }
            return names.enumerated().map { idx, name in
                TrackArtist(name: name, browseId: idx == 0 ? artistId : nil)
            }
        }()
        let titleFeats = ArtistParser.extractFeaturedArtists(fromTitle: title).map {
            TrackArtist(name: $0, browseId: nil)
        }
        return ArtistParser.merge([primary, titleFeats])
    }

    /// Every credited artist, featurings included, as Spotify shows them.
    var artistLine: String {
        let names = resolvedArtists.map(\.name)
        return names.isEmpty ? artist : names.joined(separator: ", ")
    }

    /// Clean display title without `(avec ...)`, `(feat. ...)`, `(Official Audio/Video)`, `- Topic`, etc.
    /// Keeps raw `title` intact internally for audio resolution and featuring extraction.
    var displayTitle: String {
        AudioVersionFilter.cleanTrackTitle(title)
    }

    static func == (lhs: Track, rhs: Track) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.artistId == rhs.artistId
            && lhs.album == rhs.album
            && lhs.albumId == rhs.albumId
            && lhs.seconds == rhs.seconds
            && lhs.thumbnail == rhs.thumbnail
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(title)
        hasher.combine(artist)
        hasher.combine(artistId)
        hasher.combine(album)
        hasher.combine(albumId)
        hasher.combine(seconds)
        hasher.combine(thumbnail)
    }
}

enum AudioVersionFilter {
    private static let clipPatterns: [String] = [
        "clip officiel", "official music video", "official video", "vidéo officielle", "video officiel",
        "videoclip", "music video", "(clip)", "[clip]", "| clip", " - clip", "(mv)", "[mv]", " m/v",
        "lyric video", "lyrics video", "visualizer", "visualiser", "colors show", "live at", "en concert",
        "live session", "concert complet"
    ]

    private static let stripRegex = try? NSRegularExpression(
        pattern: "(?:\\(|\\[|\\||-)\\s*(?:clip(?:\\s+officiel)?|official\\s+(?:music\\s+)?video|official\\s+audio|audio\\s+officiel|vid[eé]o\\s+officielle?|videoclip|music\\s+video|m/?v|lyric(?:s)?(?:\\s+video)?|paroles|visualizer|visualiser)(?:\\s*(?:\\)|\\]))?",
        options: [.caseInsensitive]
    )

    private static let bracketTagRegex = try? NSRegularExpression(
        pattern: "\\s*[(\\[]\\s*(?:audio|clip\\s+vid[eé]o|vid[eé]o(?:\\s+clip)?|hd|hq|4k)\\s*[)\\]]",
        options: [.caseInsensitive]
    )

    private static let versionRegex = try? NSRegularExpression(
        pattern: "\\b(?:slowed|reverb|sped\\s?up|speed\\s?up|nightcore|8d|bass\\s?boosted|karaoke|live|concert|remix|acoustic|acoustique|instrumental|cover|mashup|lyrics?|paroles)\\b"
    )
    private static let alteredTags: Set<String> = [
        "slowed", "reverb", "spedup", "speedup", "nightcore", "8d", "bassboosted", "karaoke",
        "live", "concert", "remix", "instrumental", "cover", "mashup", "lyric", "lyrics", "paroles",
    ]

    /// Markers of another version of a song (slowed, live, remix...): two tracks are the same recording only with the same ones.
    static func versionTags(_ title: String) -> Set<String> {
        let low = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
        let matches = versionRegex?.matches(in: low, range: NSRange(low.startIndex..., in: low)) ?? []
        return Set(matches.compactMap { Range($0.range, in: low) }.map { range in String(low[range]).filter { !$0.isWhitespace } })
    }

    /// Slowed, sped up, nightcore, karaoke... that the search did not ask for.
    static func isUnwantedVersion(_ title: String, query: String) -> Bool {
        !versionTags(title).intersection(alteredTags).subtracting(versionTags(query)).isEmpty
    }

    static func isOfficialSquareThumb(_ url: String) -> Bool {
        let low = url.lowercased()
        return low.contains("lh3.googleusercontent.com")
            || low.contains("yt3.googleusercontent.com")
            || low.contains("yt3.ggpht.com")
    }

    static func isVideoThumb(_ url: String) -> Bool {
        url.lowercased().contains("i.ytimg.com")
    }

    static func queryWantsVideo(_ query: String?) -> Bool {
        guard let q = query?.lowercased(), !q.isEmpty else { return false }
        return q.contains("clip") || q.contains("video") || q.contains("vidéo") || q.contains("live") || q.contains("concert")
    }

    static func isClipTitle(_ title: String) -> Bool {
        let low = title.folding(options: .diacriticInsensitive, locale: .current).lowercased()
        let hasAudioTag = low.contains("official audio") || low.contains("audio officiel")
        for pat in clipPatterns {
            let normPat = pat.folding(options: .diacriticInsensitive, locale: .current)
            if low.contains(normPat) {
                return true
            }
        }
        if !hasAudioTag && (low.hasSuffix(" clip") || low.hasSuffix(" (video)") || low.hasSuffix(" [video]") || low.hasSuffix(" (visualizer)")) {
            return true
        }
        return false
    }

    static func cleanTitle(_ title: String) -> String {
        var out = title
        if let regex = stripRegex {
            let nsRange = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, range: nsRange, withTemplate: "")
        }
        if let regex = bracketTagRegex {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        return out
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-|")))
    }

    private static let bracketFeatRegex = try? NSRegularExpression(
        pattern: "\\s*[(\\[]\\s*(?:avec|with|featuring|feat\\.?|ft\\.?)\\s+[^)\\]]*[)\\]]",
        options: [.caseInsensitive]
    )

    private static let trailingFeatRegex = try? NSRegularExpression(
        pattern: "\\s+(?:featuring|feat\\.?|ft\\.?)\\s+.*$",
        options: [.caseInsensitive]
    )

    private static let topicSuffixRegex = try? NSRegularExpression(
        pattern: "\\s*[-–—]\\s*topic\\s*$",
        options: [.caseInsensitive]
    )

    private static let emptyBracketsRegex = try? NSRegularExpression(
        pattern: "\\s*(?:\\(\\s*\\)|\\[\\s*\\])"
    )

    private static let multiSpaceRegex = try? NSRegularExpression(
        pattern: "\\s{2,}"
    )

    /// Centralized display cleaner for all UI surfaces & Lock Screen.
    /// Removes featuring clauses (`(avec ...)`, `[avec ...]`, `(feat. ...)`, `(ft. ...)`, `(with ...)`, trailing `feat./ft.`),
    /// video/audio tags, and `- Topic` while leaving titles like `"Danse avec moi"` untouched.
    static func cleanTrackTitle(_ title: String) -> String {
        var out = cleanTitle(title)
        for rx in [bracketFeatRegex, trailingFeatRegex, topicSuffixRegex, emptyBracketsRegex] {
            if let rx {
                out = rx.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
            }
        }
        if let ms = multiSpaceRegex {
            out = ms.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: " ")
        }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—|•"))
        let cleaned = out.trimmingCharacters(in: trimSet)
        return cleaned.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    private static let featRegex = try? NSRegularExpression(
        pattern: "\\s*[(\\[]\\s*(?:feat|ft|featuring|avec|with)\\b[^)\\]]*[)\\]]|\\s+(?:feat|ft|featuring)\\b.*$",
        options: [.caseInsensitive]
    )

    private static func words(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// "Artiste - Titre (Clip officiel) (feat. X)" and "Titre" give the same key.
    private static func titleKey(_ title: String, artists: [String]) -> String {
        var clean = cleanTitle(title)
        if let regex = featRegex {
            clean = regex.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "")
        }
        let key = words(clean)
        if [" - ", " \u{2013} ", " \u{2014} ", " | "].contains(where: { title.contains($0) }),
           let artist = artists.map(words).first(where: { !$0.isEmpty && key.hasPrefix($0 + " ") }) {
            return String(key.dropFirst(artist.count + 1))
        }
        return key.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : key
    }

    static func normalizedBaseKey(title: String, artist: String) -> String {
        let firstArtist = ArtistParser.splitArtistNames(artist).first ?? artist
        return "\(titleKey(title, artists: [firstArtist]))|\(words(firstArtist))"
    }

    /// [candidate] is the studio version of [track]: same title, same version (live, remix...) and an artist in common.
    static func isStudioVersion(_ candidate: Track, of track: Track) -> Bool {
        guard candidate.id != track.id, !isExplicitClip(candidate),
              versionTags(candidate.title) == versionTags(track.title) else { return false }
        let artists = ArtistParser.splitArtistNames(track.artist)
        let candidateArtists = ArtistParser.splitArtistNames(candidate.artist)
        let shared = Set(artists.map(words)).intersection(candidateArtists.map(words)).subtracting([""])
        return !shared.isEmpty && titleKey(candidate.title, artists: candidateArtists) == titleKey(track.title, artists: artists)
    }

    private static func closeLengths(_ a: Int, _ b: Int) -> Bool { a == 0 || b == 0 || abs(a - b) <= 3 }

    /// Same id, or same title, first artist and length (3 s of tolerance).
    static func isSameSong(_ a: Track, _ b: Track) -> Bool {
        a.id == b.id || (closeLengths(a.seconds, b.seconds)
            && normalizedBaseKey(title: a.title, artist: a.artist) == normalizedBaseKey(title: b.title, artist: b.artist))
    }

    /// Tracks of [candidates] found neither in [existing] nor earlier in the list, in the same order.
    static func newSongs(_ candidates: [Track], existing: [Track] = []) -> [Track] {
        var ids = Set<String>()
        var lengths: [String: [Int]] = [:]
        func isNew(_ t: Track) -> Bool {
            let key = normalizedBaseKey(title: t.title, artist: t.artist)
            let known = lengths[key] ?? []
            let fresh = !ids.contains(t.id) && !known.contains { closeLengths($0, t.seconds) }
            ids.insert(t.id)
            lengths[key] = known + [t.seconds]
            return fresh
        }
        existing.forEach { _ = isNew($0) }
        return candidates.filter { isNew($0) }
    }

    static func isExplicitClip(_ track: Track) -> Bool {
        if track.isMusicVideo || isClipTitle(track.title) {
            return true
        }
        return isVideoThumb(track.thumbnail) && !isOfficialSquareThumb(track.thumbnail) && track.album.isEmpty
    }

    static func cleanedTrack(_ track: Track) -> Track {
        let cleaned = cleanTitle(track.title)
        guard !cleaned.isEmpty, cleaned != track.title else { return track }
        return Track(
            id: track.id,
            title: cleaned,
            artist: track.artist,
            artistId: track.artistId,
            artists: track.artists,
            album: track.album,
            albumId: track.albumId,
            seconds: track.seconds,
            thumbnail: track.thumbnail,
            isMusicVideo: track.isMusicVideo
        )
    }

    static func studioScore(track: Track, query: String? = nil) -> Int {
        var score = isExplicitClip(track) ? -220 : 140
        if !(track.albumId ?? "").isEmpty || !track.album.isEmpty {
            score += 40
        }
        if isOfficialSquareThumb(track.thumbnail) {
            score += 35
        } else if isVideoThumb(track.thumbnail) {
            score -= 40
        }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let qNorm = query.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let tNorm = cleanTitle(track.title).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            let aNorm = track.artist.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            if tNorm == qNorm {
                score += 60
            } else if tNorm.contains(qNorm) || qNorm.contains(tNorm) {
                score += 35
            }
            let tokens = qNorm.split(separator: " ").map(String.init).filter { $0.count >= 2 }
            for tok in tokens {
                if tNorm.contains(tok) { score += 12 }
                if aNorm.contains(tok) { score += 14 }
            }
        }
        return score
    }

    static func coreSearchQuery(_ query: String) -> String? {
        let stopWords: Set<String> = [
            "remix", "version", "avec", "feat", "feat.", "ft", "ft.", "featuring",
            "son", "audio", "officiel", "officielle", "official", "clip", "video",
            "vidéo", "le", "les", "du", "des", "et", "un", "une"
        ]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let kept = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty && !stopWords.contains($0.lowercased()) }
        let joined = kept.joined(separator: " ")
        guard kept.count >= 2, joined.caseInsensitiveCompare(trimmed) != .orderedSame else {
            return nil
        }
        return joined
    }

    /// Strict deduplication by `(cleanTitle, primaryArtist, duration ± 3s)` keeping only the official studio audio & HD square cover.
    static func deduplicateTracks(_ tracks: [Track], query: String? = nil, preserveOrder: Bool = false) -> [Track] {
        struct Entry {
            var track: Track
            var score: Int
            var order: Int
        }

        var seenIds = Set<String>()
        var bucketsByKey: [String: [Entry]] = [:]
        var orderedKeys: [String] = []

        for (idx, tr) in tracks.enumerated() {
            guard seenIds.insert(tr.id).inserted else { continue }
            let tags = versionTags(tr.title).sorted().joined(separator: ",")
            let baseKey = "\(normalizedBaseKey(title: tr.title, artist: tr.artist))|\(tags)"
            let score = studioScore(track: tr, query: query)
            let clean = cleanedTrack(tr)

            if var list = bucketsByKey[baseKey] {
                if let matchIdx = list.firstIndex(where: { existing in
                    existing.track.seconds == 0 || clean.seconds == 0 || abs(existing.track.seconds - clean.seconds) <= 12
                }) {
                    if score > list[matchIdx].score {
                        list[matchIdx] = Entry(track: clean, score: score, order: list[matchIdx].order)
                        bucketsByKey[baseKey] = list
                    }
                } else {
                    list.append(Entry(track: clean, score: score, order: idx))
                    bucketsByKey[baseKey] = list
                }
            } else {
                orderedKeys.append(baseKey)
                bucketsByKey[baseKey] = [Entry(track: clean, score: score, order: idx)]
            }
        }

        var entries: [Entry] = []
        for k in orderedKeys {
            if let list = bucketsByKey[k] {
                entries.append(contentsOf: list)
            }
        }

        if preserveOrder {
            entries.sort { $0.order < $1.order }
        } else {
            entries.sort { lhs, rhs in
                let lClip = isExplicitClip(lhs.track)
                let rClip = isExplicitClip(rhs.track)
                if lClip != rClip { return !lClip }
                if abs(lhs.score - rhs.score) >= 20 { return lhs.score > rhs.score }
                return lhs.order < rhs.order
            }
        }

        var deduped = entries.map(\.track)
        if let query {
            let wanted = deduped.filter { !isUnwantedVersion($0.title, query: query) }
            if !wanted.isEmpty { deduped = wanted }
        }
        if queryWantsVideo(query) {
            return deduped
        }
        let cleanStudio = deduped.filter { !isExplicitClip($0) }
        return cleanStudio.isEmpty ? deduped : cleanStudio
    }

    static func filterAndRankStudio(_ tracks: [Track], query: String? = nil) -> [Track] {
        deduplicateTracks(tracks, query: query, preserveOrder: false)
    }
}

struct CollectionItem: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let kind: CollectionKind
    let title: String
    let subtitle: String
    let thumbnail: String
    let params: String?
    let colorHex: String?

    init(
        id: String,
        kind: CollectionKind,
        title: String,
        subtitle: String = "",
        thumbnail: String = "",
        params: String? = nil,
        colorHex: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.thumbnail = thumbnail
        self.params = params
        self.colorHex = colorHex
    }

    var displaySubtitle: String {
        let cleaned = ZSEditorial.cleanSubtitle(subtitle)
        let label = kind.labelFR
        if cleaned.isEmpty { return label }
        let lowCleaned = cleaned.lowercased()
        let firstPart = lowCleaned.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? lowCleaned
        let hasTypePrefix = ["single", "ep", "album", "playlist", "compilation"].contains {
            firstPart == $0 || firstPart.hasPrefix($0 + " ")
        }
        if hasTypePrefix || cleaned.hasPrefix(label) { return cleaned }
        if kind == .artist { return label }
        return "\(label) · \(cleaned)"
    }

    var zsDisplayTitle: String { ZSEditorial.brandTitle(for: self) }
    var isEditorialZS: Bool { ZSEditorial.isEditorialPlaylist(self) }
    var zsAccentHex: String { ZSEditorial.accentHex(for: id) }
}

enum ZSEditorial {
    private static let titleMap: [(needle: String, replacement: String)] = [
        ("bonnes vibes", "ZS Good Vibes"),
        ("100% hits", "ZS Hits"),
        ("100 % hits", "ZS Hits"),
        ("brise d'automne", "ZS Automne"),
        ("brise d’automne", "ZS Automne"),
        ("détente", "ZS Chill"),
        ("detente", "ZS Chill"),
        ("hits du moment", "ZS Hits"),
        ("nouveautés", "ZS Nouveautés"),
        ("nouveautes", "ZS Nouveautés"),
        ("concentration", "ZS Focus"),
        ("focus", "ZS Focus"),
        ("soirée", "ZS Soirée"),
        ("soiree", "ZS Soirée"),
        ("énergie", "ZS Énergie"),
        ("energie", "ZS Énergie"),
        ("sport", "ZS Énergie"),
        ("nuit", "ZS Nuit"),
    ]

    private static let paletteHexes = ["2A5BF0", "1E40AF", "4F46E5", "3B5BFF", "1D6FD8", "5B4BFF"]

    static func isEditorialPlaylist(_ item: CollectionItem) -> Bool {
        guard item.kind == .playlist else { return false }
        let up = item.id.uppercased()
        if up.hasPrefix("RDCLAK") || up.hasPrefix("VLRDCLAK") || up.hasPrefix("RDAMPL") || up.hasPrefix("VLRDAMPL") || up.hasPrefix("PL") {
            return true
        }
        let lowSub = item.subtitle.lowercased()
        return item.subtitle.isEmpty || lowSub.contains("youtube") || lowSub.contains("playlist") || lowSub.contains("mix")
    }

    static func cleanSubtitle(_ subtitle: String) -> String {
        var out = subtitle
        let patterns = [
            "Auto-generated by YouTube",
            "YouTube Music",
            "YouTube",
        ]
        for p in patterns {
            if let range = out.range(of: p, options: .caseInsensitive) {
                out.replaceSubrange(range, with: "Sélection ZS")
            }
        }
        let parts = out
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var deduped: [String] = []
        for part in parts {
            if !deduped.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) {
                deduped.append(part)
            }
        }
        return deduped.joined(separator: " · ")
    }

    static func brandTitle(for item: CollectionItem) -> String {
        guard isEditorialPlaylist(item) else { return item.title }
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Sélection ZS" }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("zs ") || lower.hasPrefix("zs·") || lower.hasPrefix("zs ·") {
            return trimmed
        }
        for entry in titleMap {
            if lower.contains(entry.needle) {
                return entry.replacement
            }
        }
        return "ZS · \(trimmed)"
    }

    private static let shelfTitleMap: [(needle: String, replacement: String)] = [
        ("bonnes vibes", "ZS Good Vibes"),
        ("100% hits", "ZS Hits"),
        ("100 % hits", "ZS Hits"),
        ("hits du moment", "ZS Hits"),
        ("les hits", "ZS Hits"),
        ("brise d'automne", "ZS Automne"),
        ("brise d’automne", "ZS Automne"),
        ("détente", "ZS Chill"),
        ("chill", "ZS Chill"),
        ("nouveautés", "ZS Nouveautés"),
        ("nouveautes", "ZS Nouveautés"),
        ("nouvelles sorties", "ZS Nouveautés"),
        ("sélection rapide", "Sélection rapide ZS"),
        ("sélections rapides", "Sélection rapide ZS"),
        ("selection rapide", "Sélection rapide ZS"),
        ("recommandé pour vous", "Recommandé par ZS"),
        ("recommande pour vous", "Recommandé par ZS"),
        ("mix recommandés", "Recommandé par ZS"),
        ("découvertes", "Découvertes ZS"),
        ("à découvrir", "Découvertes ZS"),
        ("ambiances", "Ambiances ZS"),
        ("pour chaque moment", "Ambiances ZS"),
        ("classements", "Tendances ZS"),
        ("tendances", "Tendances ZS"),
    ]

    static func brandShelfTitle(_ title: String) -> String {
        var out = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["YouTube Music", "YouTube"] {
            if let range = out.range(of: p, options: .caseInsensitive) {
                out.replaceSubrange(range, with: "ZS")
            }
        }
        let lower = out.lowercased()
        if lower.hasPrefix("zs ") || lower.hasPrefix("ton mix zs") || lower.hasPrefix("écoutés récemment") || lower.hasPrefix("parce que tu") {
            return out
        }
        for entry in shelfTitleMap {
            if lower.contains(entry.needle) {
                return entry.replacement
            }
        }
        return out
    }

    static func accentHex(for id: String) -> String {
        let sum = id.utf8.reduce(0) { $0 &+ Int($1) }
        return paletteHexes[abs(sum) % paletteHexes.count]
    }
}

struct RecentSearchItem: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case track
        case collection
        case query
    }

    let id: String
    let kind: Kind
    let track: Track?
    let collection: CollectionItem?
    let query: String?
    var at: Date

    init(track: Track, at: Date = Date()) {
        self.id = "trk:\(track.id)"
        self.kind = .track
        self.track = track
        self.collection = nil
        self.query = nil
        self.at = at
    }

    init(collection: CollectionItem, at: Date = Date()) {
        self.id = "col:\(collection.id)"
        self.kind = .collection
        self.track = nil
        self.collection = collection
        self.query = nil
        self.at = at
    }

    init(query: String, at: Date = Date()) {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = "qry:\(clean.lowercased())"
        self.kind = .query
        self.track = nil
        self.collection = nil
        self.query = clean
        self.at = at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .query
        track = try c.decodeIfPresent(Track.self, forKey: .track)
        collection = try c.decodeIfPresent(CollectionItem.self, forKey: .collection)
        query = try c.decodeIfPresent(String.self, forKey: .query)
        at = try c.decodeIfPresent(Date.self, forKey: .at) ?? Date()
    }
}

struct Shelf: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let title: String
    let tracks: [Track]
    let collections: [CollectionItem]

    init(id: String? = nil, title: String, tracks: [Track] = [], collections: [CollectionItem] = []) {
        self.id = id ?? title
        self.title = title
        self.tracks = tracks
        self.collections = collections
    }
}

struct CollectionPage: Identifiable, Hashable, Sendable {
    let id: String
    let kind: CollectionKind
    let title: String
    let artist: String
    let artistId: String?
    let subtitle: String
    let thumbnail: String
    let tracks: [Track]

    var resolvedArtists: [TrackArtist] {
        let headerNames = ArtistParser.splitArtistNames(artist)
        let headerList = headerNames.enumerated().map { idx, name in
            TrackArtist(name: name, browseId: idx == 0 ? artistId : nil)
        }
        let titleFeats = ArtistParser.extractFeaturedArtists(fromTitle: title).map {
            TrackArtist(name: $0, browseId: nil)
        }
        let trackCredits = tracks.prefix(8).flatMap(\.resolvedArtists)
        let merged = ArtistParser.merge([headerList, titleFeats, trackCredits])
        return Array(merged.prefix(8))
    }
}

struct ArtistPage: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let thumbnail: String
    let radioVideoId: String?
    let radioPlaylistId: String?
    let topSongs: [Track]
    let shelves: [Shelf]
}

enum ArtistDiscographyCategory: String, CaseIterable, Identifiable, Sendable {
    case all = "Tout"
    case albums = "Albums"
    case singles = "Singles"
    case feats = "Feats"
    var id: String { rawValue }
}

enum ReleaseBadge: String, Codable, Hashable, Sendable {
    case today
    case new
    case none

    var label: String? {
        switch self {
        case .today: return "SORTI AUJOURD'HUI"
        case .new: return "NOUVEAU"
        case .none: return nil
        }
    }
}

struct ReleaseRadarItem: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let collection: CollectionItem
    let artistName: String
    let artistId: String
    let releaseYear: Int?
    let releaseDate: Date?
    let releaseType: String
    let badge: ReleaseBadge
    let sortScore: Int
    let isStandaloneTrack: Bool

    var announcementLine: String {
        if isStandaloneTrack {
            return "\(artistName) a sorti un son"
        }
        switch releaseType.lowercased() {
        case "son", "titre", "track":
            return "\(artistName) a sorti un son"
        case "single":
            return "\(artistName) a sorti un single"
        case "ep":
            return "\(artistName) a sorti un EP"
        case "album":
            return "\(artistName) a sorti un album"
        default:
            return "\(artistName) a sorti un single"
        }
    }

    init(
        id: String,
        collection: CollectionItem,
        artistName: String,
        artistId: String,
        releaseYear: Int?,
        releaseDate: Date? = nil,
        releaseType: String? = nil,
        badge: ReleaseBadge,
        sortScore: Int,
        isStandaloneTrack: Bool = false
    ) {
        self.id = id
        self.collection = collection
        self.artistName = artistName
        self.artistId = artistId
        self.releaseYear = releaseYear
        self.releaseDate = releaseDate
        self.releaseType = isStandaloneTrack ? "Son" : (releaseType ?? DiscographyHelper.releaseTypeLabel(for: collection))
        self.badge = badge
        self.sortScore = sortScore
        self.isStandaloneTrack = isStandaloneTrack
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        collection = try c.decode(CollectionItem.self, forKey: .collection)
        artistName = try c.decode(String.self, forKey: .artistName)
        artistId = try c.decode(String.self, forKey: .artistId)
        releaseYear = try c.decodeIfPresent(Int.self, forKey: .releaseYear)
        releaseDate = try c.decodeIfPresent(Date.self, forKey: .releaseDate)
        let rawType = try c.decodeIfPresent(String.self, forKey: .releaseType)
        isStandaloneTrack = try c.decodeIfPresent(Bool.self, forKey: .isStandaloneTrack) ?? false
        releaseType = isStandaloneTrack ? "Son" : (rawType?.isEmpty == false ? rawType! : DiscographyHelper.releaseTypeLabel(for: collection))
        badge = try c.decodeIfPresent(ReleaseBadge.self, forKey: .badge) ?? .none
        sortScore = try c.decodeIfPresent(Int.self, forKey: .sortScore) ?? 0
    }
}

struct ArtistDiscography: Sendable {
    let latestRelease: CollectionItem?
    let latestBadge: ReleaseBadge
    let albumsAndEPs: [CollectionItem]
    let singles: [CollectionItem]
    let appearsOnCollections: [CollectionItem]
    let featTracks: [Track]
    let otherShelves: [Shelf]
}

enum DiscographyHelper {
    private static let yearRegex = try? NSRegularExpression(pattern: "\\b(19[5-9]\\d|20[0-3]\\d)\\b")
    private static let isoDateRegex = try? NSRegularExpression(pattern: "\\b(20[1-3]\\d)-(0[1-9]|1[0-2])-(0[1-9]|[12]\\d|3[01])\\b")
    private static let daysAgoRegex = try? NSRegularExpression(pattern: "il\\s+y\\s+a\\s+(\\d{1,2})\\s*(?:j|jour|jours)\\b", options: [.caseInsensitive])
    private static let shortFRDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "d MMM yyyy"
        return f
    }()

    static func extractYear(from text: String) -> Int? {
        guard let regex = yearRegex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        guard let last = matches.last, let swiftRange = Range(last.range, in: text) else { return nil }
        return Int(text[swiftRange])
    }

    static func parseExplicitDate(from text: String, now: Date = Date()) -> Date? {
        let cal = Calendar.current
        if let regex = isoDateRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let m = regex.firstMatch(in: text, range: range), let r = Range(m.range, in: text) {
                let iso = String(text[r])
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy-MM-dd"
                if let d = f.date(from: iso) { return d }
            }
        }
        let low = text.lowercased()
        if low.contains("aujourd'hui") || low.contains("today") {
            return cal.startOfDay(for: now)
        }
        if low.contains("hier") || low.contains("yesterday") {
            return cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))
        }
        if let regex = daysAgoRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let m = regex.firstMatch(in: text, range: range), m.numberOfRanges > 1,
               let r = Range(m.range(at: 1), in: text), let days = Int(text[r]) {
                return cal.date(byAdding: .day, value: -days, to: cal.startOfDay(for: now))
            }
        }
        return nil
    }

    private static let singleWordRegex = try? NSRegularExpression(pattern: #"\bsingles?\b"#, options: [.caseInsensitive])
    private static let epWordRegex = try? NSRegularExpression(pattern: #"\bep\b"#, options: [.caseInsensitive])
    private static let albumWordRegex = try? NSRegularExpression(pattern: #"\balbums?\b"#, options: [.caseInsensitive])

    private static func matchesWord(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    static func releaseTypeLabel(for item: CollectionItem, trackCount: Int? = nil, fromSinglesShelf: Bool = false) -> String {
        if item.kind == .playlist { return "Playlist" }
        let sub = item.subtitle
        if matchesWord(singleWordRegex, in: sub) { return "Single" }
        if matchesWord(epWordRegex, in: sub) { return "EP" }
        if matchesWord(albumWordRegex, in: sub) { return "Album" }
        if let trackCount, trackCount > 0 {
            if trackCount <= 2 { return "Single" }
            if trackCount <= 6 { return "EP" }
            return "Album"
        }
        if matchesWord(singleWordRegex, in: item.title) { return "Single" }
        if matchesWord(epWordRegex, in: item.title) { return "EP" }
        if matchesWord(albumWordRegex, in: item.title) { return "Album" }
        if fromSinglesShelf { return "Single" }
        return item.kind == .album ? "Album" : item.kind.labelFR
    }

    static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    /// Returns the `YYYY-MM-DD` local key for the most recent Friday `<= date` (used for Friday Release Radar invalidation).
    static func fridayWeekKey(for date: Date, calendar: Calendar = .current) -> String {
        let start = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: start) // 1 = Sun ... 6 = Fri ... 7 = Sat
        let daysSinceFriday = (weekday + 1) % 7
        let friday = calendar.date(byAdding: .day, value: -daysSinceFriday, to: start) ?? start
        return localDayKey(for: friday, calendar: calendar)
    }

    static func isReleasedToday(date: Date?, subtitle: String, now: Date = Date()) -> Bool {
        if let date {
            return localDayKey(for: date) == localDayKey(for: now)
        }
        if let parsed = parseExplicitDate(from: subtitle, now: now) {
            return localDayKey(for: parsed) == localDayKey(for: now)
        }
        return false
    }

    static func relativeDateLabel(from date: Date?, year: Int?, now: Date = Date()) -> String {
        let cal = Calendar.current
        if let date {
            if localDayKey(for: date, calendar: cal) == localDayKey(for: now, calendar: cal) {
                return "Sorti aujourd'hui"
            }
            let startDate = cal.startOfDay(for: date)
            let startNow = cal.startOfDay(for: now)
            let days = cal.dateComponents([.day], from: startDate, to: startNow).day ?? 0
            if days == 1 { return "Sorti hier" }
            if days >= 2 && days <= 6 {
                if cal.component(.weekday, from: date) == 6 {
                    return "Sorti vendredi"
                }
                return "Sorti il y a \(days) jours"
            }
            return shortFRDateFormatter.string(from: date)
        }
        if let year {
            return "\(year)"
        }
        return ""
    }

    static func isWithinFreshnessWindow(date: Date?, year: Int?, maxDays: Int = 30, now: Date = Date()) -> Bool {
        let cal = Calendar.current
        if let date {
            let startDate = cal.startOfDay(for: date)
            let startNow = cal.startOfDay(for: now)
            let days = cal.dateComponents([.day], from: startDate, to: startNow).day ?? 9999
            return days >= -2 && days <= maxDays
        }
        let curYear = cal.component(.year, from: now)
        let curMonth = cal.component(.month, from: now)
        guard let year else { return false }
        if year >= curYear { return true }
        if curMonth == 1 && year == curYear - 1 { return true }
        return false
    }

    static func isRecentDrop(subtitle: String, year: Int?, isTopItem: Bool, now: Date = Date()) -> ReleaseBadge {
        if let explicit = parseExplicitDate(from: subtitle, now: now) {
            if localDayKey(for: explicit) == localDayKey(for: now) {
                return .today
            }
            let cal = Calendar.current
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: explicit), to: cal.startOfDay(for: now)).day ?? 99
            if days >= 1 && days <= 6 {
                return .new
            }
        }
        return .none
    }

    static func isFeatTrack(_ track: Track) -> Bool {
        if track.resolvedArtists.count > 1 { return true }
        let lowTitle = track.title.lowercased()
        return lowTitle.contains("feat.") || lowTitle.contains("ft.") || lowTitle.contains("featuring")
            || lowTitle.contains(" x ") || lowTitle.contains(" × ")
    }

    static func categorize(artist: ArtistPage, extraTracks: [Track] = [], now: Date = Date()) -> ArtistDiscography {
        var albums: [CollectionItem] = []
        var singles: [CollectionItem] = []
        var appearsOn: [CollectionItem] = []
        var others: [Shelf] = []

        for shelf in artist.shelves {
            let t = shelf.title.lowercased()
            if !shelf.collections.isEmpty {
                if t.contains("single") || t.contains("ep") && !t.contains("album") {
                    singles.append(contentsOf: shelf.collections)
                } else if t.contains("album") {
                    albums.append(contentsOf: shelf.collections)
                } else if t.contains("appara") || t.contains("appears") || t.contains("feat") || t.contains("compil") || t.contains("présent") {
                    appearsOn.append(contentsOf: shelf.collections)
                } else {
                    others.append(shelf)
                }
            } else if !shelf.tracks.isEmpty {
                others.append(shelf)
            }
        }

        // Deduplicate by id while preserving API recency order
        func dedupe(_ list: [CollectionItem]) -> [CollectionItem] {
            var seen = Set<String>()
            return list.filter { seen.insert($0.id).inserted }
        }
        albums = dedupe(albums)
        singles = dedupe(singles)
        appearsOn = dedupe(appearsOn)

        // Determine Latest Release (highest year across top single / top album, preferring top single on tie)
        let topSingle = singles.first
        let topAlbum = albums.first
        let singleYear = topSingle.flatMap { extractYear(from: "\($0.title) \($0.subtitle)") } ?? 0
        let albumYear = topAlbum.flatMap { extractYear(from: "\($0.title) \($0.subtitle)") } ?? 0
        let latest: CollectionItem? = {
            if let s = topSingle, let a = topAlbum {
                return singleYear >= albumYear ? s : a
            }
            return topSingle ?? topAlbum
        }()
        let latestYear = latest.flatMap { extractYear(from: "\($0.title) \($0.subtitle)") }
        let badge = latest.map { isRecentDrop(subtitle: $0.subtitle, year: latestYear, isTopItem: true, now: now) } ?? .none

        // Featured tracks from topSongs + shelves + library tracks referencing this artist
        let normName = artist.name.folding(options: .diacriticInsensitive, locale: .current).lowercased().trimmingCharacters(in: .whitespaces)
        var trackSeen = Set<String>()
        var feats: [Track] = []
        let candidateTracks = artist.topSongs + others.flatMap(\.tracks) + extraTracks
        for tr in candidateTracks {
            guard trackSeen.insert(tr.id).inserted else { continue }
            let artistsList = tr.resolvedArtists
            let matchesArtist = artist.id.isEmpty ? false : (tr.artistId == artist.id || artistsList.contains(where: { $0.browseId == artist.id }))
            let nameMatch = !normName.isEmpty && artistsList.contains(where: {
                $0.name.folding(options: .diacriticInsensitive, locale: .current).lowercased().contains(normName)
            })
            if isFeatTrack(tr) && (matchesArtist || nameMatch) {
                feats.append(tr)
            }
        }

        return ArtistDiscography(
            latestRelease: latest,
            latestBadge: badge,
            albumsAndEPs: albums,
            singles: singles,
            appearsOnCollections: appearsOn,
            featTracks: feats,
            otherShelves: others
        )
    }

    static func byYear(_ items: [CollectionItem]) -> [(yearLabel: String, items: [CollectionItem])] {
        var groups: [Int: [CollectionItem]] = [:]
        var unknown: [CollectionItem] = []
        for item in items {
            if let y = extractYear(from: "\(item.title) \(item.subtitle)") {
                groups[y, default: []].append(item)
            } else {
                unknown.append(item)
            }
        }
        var result = groups.keys.sorted(by: >).map { year in
            (yearLabel: "\(year)", items: groups[year] ?? [])
        }
        if !unknown.isEmpty {
            result.append((yearLabel: "Autres sorties", items: unknown))
        }
        return result
    }
}

struct MoodItem: Identifiable, Codable, Hashable, Sendable {
    var id: String { params.isEmpty ? title : params }
    let title: String
    let params: String
    let colorHex: String
}

struct MoodGroup: Identifiable, Hashable, Sendable {
    var id: String { title }
    let title: String
    let items: [MoodItem]
}

struct SearchResults: Codable, Hashable, Sendable {
    let top: CollectionItem?
    let songs: [Track]
    let artists: [CollectionItem]
    let albums: [CollectionItem]
    let playlists: [CollectionItem]
}

struct LyricLine: Identifiable, Codable, Hashable, Sendable {
    let id: Int
    let time: Double
    let text: String
}

struct LyricsResult: Codable, Hashable, Sendable {
    let synced: [LyricLine]?
    let plain: String?
}

enum AudioQuality: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto
    case low
    case normal
    case zs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Automatique"
        case .low: return "Économie"
        case .normal: return "Normale"
        case .zs: return "ZS Quality"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .low: return "Éco"
        case .normal: return "Normale"
        case .zs: return "ZS Quality"
        }
    }

    var spec: String {
        switch self {
        case .auto: return "~22–70 Mo/h · S'adapte au réseau (Wi-Fi / 4G-5G)"
        case .low: return "~22 Mo/h · AAC ~48 kbps (données réduites)"
        case .normal: return "~58 Mo/h · AAC 128 kbps (équilibré)"
        case .zs: return "~60–350 Mo/h · Meilleur flux natif (bestaudio, sans ré-encodage)"
        }
    }
}

struct AudioFormat: Hashable, Sendable {
    let itag: Int
    let url: URL
    let codec: String
    let kbps: Int
    let sampleRate: Int
    let contentLength: Int64
    let isHLS: Bool
    let userAgent: String
    let durationSeconds: Double?
    let bitDepth: Int?

    var isLossless: Bool {
        let u = codec.uppercased()
        return u.contains("FLAC") || u.contains("ALAC")
    }

    init(
        itag: Int,
        url: URL,
        codec: String,
        kbps: Int,
        sampleRate: Int,
        contentLength: Int64,
        isHLS: Bool,
        userAgent: String = "",
        durationSeconds: Double? = nil,
        bitDepth: Int? = nil
    ) {
        self.itag = itag
        self.url = url
        self.codec = codec
        self.kbps = kbps
        self.sampleRate = sampleRate
        self.contentLength = contentLength
        self.isHLS = isHLS
        self.userAgent = userAgent
        self.durationSeconds = durationSeconds
        self.bitDepth = bitDepth
    }
}

struct ResolvedStream: Hashable, Sendable {
    let formats: [AudioFormat]
    let loudnessDb: Double?
    let expiresAt: Date
    let durationSeconds: Double?
    /// Video id these bytes come from: a clip and its official song never share a cache file.
    var videoId = ""

    init(
        formats: [AudioFormat],
        loudnessDb: Double?,
        expiresAt: Date,
        durationSeconds: Double? = nil
    ) {
        self.formats = formats
        self.loudnessDb = loudnessDb
        self.expiresAt = expiresAt
        self.durationSeconds = durationSeconds
    }
}

struct StreamMeta: Hashable, Sendable {
    let requestedQuality: AudioQuality
    let effectiveQuality: AudioQuality
    let codec: String
    let kbps: Int
    let sampleRate: Int
    let itag: Int
    let loudnessDb: Double?
    let networkLabel: String
    let bitDepth: Int?

    init(
        requestedQuality: AudioQuality,
        effectiveQuality: AudioQuality,
        codec: String,
        kbps: Int,
        sampleRate: Int,
        itag: Int,
        loudnessDb: Double?,
        networkLabel: String,
        bitDepth: Int? = nil
    ) {
        self.requestedQuality = requestedQuality
        self.effectiveQuality = effectiveQuality
        self.codec = codec
        self.kbps = kbps
        self.sampleRate = sampleRate
        self.itag = itag
        self.loudnessDb = loudnessDb
        self.networkLabel = networkLabel
        self.bitDepth = bitDepth
    }

    var isLossless: Bool {
        let u = codec.uppercased()
        return u.contains("FLAC") || u.contains("ALAC")
    }

    var honestBadgeText: String {
        let rateKhz = sampleRate > 0
            ? String(format: "%.1f", Double(sampleRate) / 1000.0).replacingOccurrences(of: ".0", with: "")
            : nil
        if isLossless {
            let depth = bitDepth ?? (sampleRate > 48000 ? 24 : 16)
            if let rateKhz {
                return "\(codec) · \(depth)-bit / \(rateKhz) kHz"
            }
            return "\(codec) · \(depth)-bit"
        }
        let kb = kbps > 0 ? " \(kbps) kbps" : ""
        let rate = rateKhz.map { " · \($0) kHz" } ?? ""
        return "\(codec)\(kb)\(rate)"
    }

    var summaryLine: String {
        let autoTag = requestedQuality == .auto ? " (Auto)" : ""
        return "\(effectiveQuality.title)\(autoTag) · \(honestBadgeText)"
    }
}

struct PlaySource: Codable, Hashable, Sendable {
    let title: String
    let kind: CollectionKind
    let id: String?

    init(title: String, kind: CollectionKind = .shelf, id: String? = nil) {
        self.title = title
        self.kind = kind
        self.id = id
    }
}

struct LocalPlaylist: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var title: String
    var tracks: [Track]
    let createdAt: Date
}

struct ZSMix: Identifiable, Hashable, Sendable {
    let id: String
    let index: Int
    let title: String
    let subtitle: String
    let thumbnail: String
    let seed: Track
    let tracks: [Track]
    let accentHex: String
}

enum RepeatMode: String, Codable, Sendable {
    case off
    case all
    case one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    var toastFR: String {
        switch self {
        case .off: return "Répétition désactivée"
        case .all: return "Répéter la file"
        case .one: return "Répéter ce titre"
        }
    }
}

enum AppTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case zsound
    case oled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zsound: return "Zsound Bleu"
        case .oled: return "Noir pur OLED"
        }
    }

    var subtitle: String {
        switch self {
        case .zsound: return "Bleu nuit"
        case .oled: return "Noir total #000000"
        }
    }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { self.errorDescription = message }
}

// MARK: - Formatting helpers

/// The listener's nickname: kept on this device, shown in the greeting and in the profile menu.
enum ZSPseudo {
    static let maxLength = 24

    static func clean(_ raw: String) -> String {
        let words = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(words.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }

    static func initial(_ pseudo: String) -> String? {
        pseudo.first { $0.isLetter || $0.isNumber }?.uppercased()
    }

    static func greeting(hour: Int, pseudo: String) -> String {
        let hello = hour < 5 ? "Bonne nuit" : hour < 12 ? "Bonjour" : hour < 18 ? "Bon après-midi" : "Bonsoir"
        return pseudo.isEmpty ? hello : "\(hello), \(pseudo)"
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%d:%02d", m, s)
}

func formatTotalDuration(_ tracks: [Track]) -> String {
    let totalSeconds = tracks.reduce(0) { $0 + max(0, $1.seconds) }
    let m = Int((Double(totalSeconds) / 60.0).rounded())
    if m >= 60 {
        return "\(m / 60) h \(m % 60) min"
    }
    return "\(m) min"
}

func pluralFR(_ count: Int, _ word: String) -> String {
    "\(count) \(word)\(count > 1 ? "s" : "")"
}

struct OfflineTrackEntry: Identifiable, Codable, Hashable, Sendable {
    var id: String { track.id }
    let track: Track
    let audioFileName: String
    let coverFileName: String?
    let lyricsFileName: String?
    let codec: String
    let kbps: Int
    let sampleRate: Int
    let qualityRaw: String
    let audioBytes: Int64
    let coverBytes: Int64
    let lyricsBytes: Int64
    let downloadedAt: Date
    let bitDepth: Int?

    var totalBytes: Int64 {
        max(0, audioBytes) + max(0, coverBytes) + max(0, lyricsBytes)
    }

    init(
        track: Track,
        audioFileName: String,
        coverFileName: String? = nil,
        lyricsFileName: String? = nil,
        codec: String = "AAC",
        kbps: Int = 128,
        sampleRate: Int = 44100,
        qualityRaw: String = AudioQuality.zs.rawValue,
        audioBytes: Int64 = 0,
        coverBytes: Int64 = 0,
        lyricsBytes: Int64 = 0,
        downloadedAt: Date = Date(),
        bitDepth: Int? = nil
    ) {
        self.track = track
        self.audioFileName = audioFileName
        self.coverFileName = coverFileName
        self.lyricsFileName = lyricsFileName
        self.codec = codec
        self.kbps = kbps
        self.sampleRate = sampleRate
        self.qualityRaw = qualityRaw
        self.audioBytes = audioBytes
        self.coverBytes = coverBytes
        self.lyricsBytes = lyricsBytes
        self.downloadedAt = downloadedAt
        self.bitDepth = bitDepth
    }
}

struct OfflineLibraryIndex: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var entries: [OfflineTrackEntry] = []

    init(schemaVersion: Int = 1, entries: [OfflineTrackEntry] = []) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        entries = try c.decodeIfPresent([OfflineTrackEntry].self, forKey: .entries) ?? []
    }
}

func formatStorageBytes(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 Mo" }
    let gb = 1_073_741_824.0
    let mb = 1_048_576.0
    let d = Double(bytes)
    if d >= gb {
        return String(format: "%.2f Go", d / gb).replacingOccurrences(of: ".", with: ",")
    }
    return String(format: "%.1f Mo", max(0.1, d / mb)).replacingOccurrences(of: ".", with: ",")
}

func sizedThumb(_ url: String, px: Int) -> String {
    guard !url.isEmpty else { return "" }
    if let range = url.range(of: #"=w\d+-h\d+"#, options: .regularExpression) {
        return url.replacingCharacters(in: range, with: "=w\(px)-h\(px)")
    }
    return url
}

extension Array {
    /// Same result as SwiftUI's move(fromOffsets:toOffset:), usable without SwiftUI (queue drag & drop).
    func movingElements(fromOffsets source: IndexSet, toOffset destination: Int) -> [Element] {
        let moved = source.filter { indices.contains($0) }.map { self[$0] }
        var rest = enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let target = destination - source.filter { $0 < destination }.count
        rest.insert(contentsOf: moved, at: Swift.min(Swift.max(0, target), rest.count))
        return rest
    }
}

/// Rules of the queue, kept apart from the player so they can be tested.
enum ZSQueue {
    /// One row of the queue sheet. The id follows the track when rows move (a track can appear twice).
    struct Row: Identifiable {
        let id: String
        let offset: Int
        let track: Track
    }

    static func rows(_ tracks: [Track]) -> [Row] {
        var seen: [String: Int] = [:]
        return tracks.enumerated().map { offset, track in
            seen[track.id, default: 0] += 1
            return Row(id: "\(track.id)#\(seen[track.id] ?? 1)", offset: offset, track: track)
        }
    }

    /// Upcoming tracks once [track] is added by hand: first, or after the other hand-added ones. A song already
    /// waiting is moved, never doubled.
    static func enqueued(_ track: Track, manual: [Track], next: [Track], first: Bool) -> (manual: [Track], next: [Track]) {
        var m = manual.filter { !AudioVersionFilter.isSameSong($0, track) }
        m.insert(track, at: first ? 0 : m.count)
        return (m, next.filter { !AudioVersionFilter.isSameSong($0, track) })
    }

    /// Queue and index when shuffle is turned off: [original] order again, tracks added since then are kept.
    static func unshuffled(_ queue: [Track], index: Int, manual: [Track], original: [Track]) -> (queue: [Track], index: Int) {
        let at = original.firstIndex { $0.id == queue[index].id }
        let head = at.map { Array(original.prefix($0 + 1)) } ?? Array(queue.prefix(index + 1))
        let placed = Set((head + manual).map(\.id))
        let known = Set(original.map(\.id))
        let tail = original.dropFirst(at.map { $0 + 1 } ?? 0).filter { !placed.contains($0.id) }
            + queue.dropFirst(index + 1).filter { !known.contains($0.id) && !placed.contains($0.id) }
        return (head + manual + tail, head.count - 1)
    }
}

enum ZSTrackDuration {
    /// Playback length of a track: the real length of the audio that plays, never shortened.
    /// A local file has no stream length: its own length decides between the official song and the catalog.
    static func resolve(trackSeconds: Int, streamDuration: Double?, assetDuration: Double?, officialSeconds: Double = 0) -> Double {
        func valid(_ d: Double?) -> Double { d.map { $0.isFinite && $0 > 0 ? $0 : 0 } ?? 0 }
        let stream = valid(streamDuration)
        let asset = valid(assetDuration)
        let known = (stream > 0 ? [stream] : [valid(officialSeconds), Double(trackSeconds)]).filter { $0 > 0 }
        if asset > 0 {
            // A local file shorter than every known length: the file is right.
            if stream == 0, known.allSatisfy({ $0 > asset }) { return asset }
            if known.contains(where: { abs(asset - $0) <= 3 }) { return asset }
            // AVFoundation can report twice the real length of a YouTube M4A.
            if let half = known.first(where: { abs(asset - 2 * $0) <= 6 }) { return half }
        }
        return known.first ?? asset
    }

    /// Where the audio really ends: a stream longer than its official catalog length carries a blank tail.
    /// 0 for [officialSeconds] means no official length is known, so nothing is cut.
    static func trueEnd(_ stream: Double?, officialSeconds: Int) -> Double? {
        needsOfficialAudio(trackSeconds: officialSeconds, streamDuration: stream) ? Double(officialSeconds) : stream
    }

    /// True when the silence heard at [position] is the end of the song: from 85 % on, 1.2 s close to the expected
    /// end, 2.5 s before that so a dramatic pause is never cut.
    static func endsOnSilence(position: Double, duration: Double, trackSeconds: Int, silence: Double) -> Bool {
        guard duration > 30 else { return false }
        let expected = trackSeconds > 30 ? min(duration, Double(trackSeconds)) : duration
        guard position >= expected * 0.85 else { return false }
        return silence >= (position >= expected - 15 ? 1.2 : 2.5)
    }

    /// A stream notably longer than the song's catalog length is not the official audio (a clip or an upload
    /// with extra minutes): the official version is looked up instead, so the song plays at its real length.
    static func needsOfficialAudio(trackSeconds: Int, streamDuration: Double?) -> Bool {
        guard trackSeconds > 30, let s = streamDuration, s.isFinite else { return false }
        return s > Double(trackSeconds) + officialLengthTolerance
    }

    /// Seconds of difference still considered the same recording.
    static let officialLengthTolerance: Double = 6.0
}

enum OfficialTrackResolver {
    static let maxDurationDeltaSeconds: Double = 6.0
    static let staleDurationDeltaSeconds: Double = 8.0

    static func isSuspiciousCandidate(_ track: Track, query: String? = nil) -> Bool {
        if AudioVersionFilter.isExplicitClip(track) { return true }
        if AudioVersionFilter.isVideoThumb(track.thumbnail) && !AudioVersionFilter.isOfficialSquareThumb(track.thumbnail) {
            return true
        }
        if let query, AudioVersionFilter.isUnwantedVersion(track.title, query: query) {
            return true
        }
        if query == nil, AudioVersionFilter.isUnwantedVersion(track.title, query: "") {
            return true
        }
        return false
    }

    static func matchesOfficialDuration(candidateSeconds: Int, officialSeconds: Int) -> Bool {
        guard candidateSeconds > 0, officialSeconds > 0 else { return true }
        return abs(Double(candidateSeconds - officialSeconds)) <= maxDurationDeltaSeconds
    }

    static func isCacheEntryStale(ref: ZSOfficialAudio.Ref, track: Track) -> Bool {
        guard let song = ref.track else { return false }
        if AudioVersionFilter.isExplicitClip(song) { return true }
        if AudioVersionFilter.isVideoThumb(song.thumbnail) && !AudioVersionFilter.isOfficialSquareThumb(song.thumbnail) {
            return true
        }
        if ref.seconds > 30 && song.seconds > 30 && abs(ref.seconds - Double(song.seconds)) > staleDurationDeltaSeconds {
            return true
        }
        return false
    }
}

/// Official song ("Titre") that plays for each track, kept on the device: a known clip needs no lookup at all.
enum ZSOfficialAudio {
    struct Ref: Codable, Equatable {
        let id: String
        let seconds: Double
        /// Official title, artists, album, length and square artwork.
        var track: Track? = nil
    }

    private static let key = "zs.officialAudio.v2"
    private static let limit = 1500
    private static let lock = NSLock()
    private static var refs: [String: Ref] = {
        UserDefaults.standard.removeObject(forKey: "zs.officialAudio") // looser matching: some entries were another song
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Ref].self, from: data)) ?? [:]
    }()

    static func ref(for trackId: String) -> Ref? {
        lock.lock()
        defer { lock.unlock() }
        return refs[trackId]
    }

    /// Id of the audio that really plays for this track.
    static func id(for trackId: String) -> String { ref(for: trackId)?.id ?? trackId }

    /// Exact length of the official song when it replaces the track's own audio, else 0.
    static func replacedSeconds(for trackId: String) -> Double {
        guard let r = ref(for: trackId), r.id != trackId else { return 0 }
        return r.seconds
    }

    /// [track] with its official title, artists, length and square artwork. The id stays the same (likes, playlists,
    /// queue). [keepsLength]: a file already downloaded keeps its own length.
    static func display(_ track: Track, keepsLength: Bool = false) -> Track {
        guard let r = ref(for: track.id), let song = r.track, song.title != "Inconnu", song.artist != "Inconnu" else { return track }
        let hasSquareArt = AudioVersionFilter.isOfficialSquareThumb(track.thumbnail)
        if r.id == track.id, track.seconds > 0, hasSquareArt { return track }
        return Track(
            id: track.id,
            title: song.title,
            artist: song.artist,
            artistId: song.artistId ?? track.artistId,
            artists: song.artists,
            album: song.album.isEmpty ? track.album : song.album,
            albumId: song.albumId ?? track.albumId,
            seconds: (keepsLength && track.seconds > 0) || song.seconds <= 0 ? track.seconds : song.seconds,
            thumbnail: AudioVersionFilter.isOfficialSquareThumb(song.thumbnail) ? song.thumbnail : track.thumbnail,
            isMusicVideo: r.id != track.id
        )
    }

    static func remember(_ trackId: String, id: String, seconds: Double, track: Track? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let value = Ref(id: id, seconds: seconds, track: track)
        guard refs[trackId] != value else { return }
        // shortcut: drops everything at the cap, switch to LRU if lookups after a purge become noticeable
        if refs.count >= limit { refs.removeAll() }
        refs[trackId] = value
        UserDefaults.standard.set(try? JSONEncoder().encode(refs), forKey: key)
    }

    static func remove(for trackId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard refs.removeValue(forKey: trackId) != nil else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(refs), forKey: key)
    }

    @discardableResult
    static func purgeStale(tracks: [Track]) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        var stale = Set<String>()
        for track in tracks {
            if let ref = refs[track.id], OfficialTrackResolver.isCacheEntryStale(ref: ref, track: track) {
                stale.insert(track.id)
                refs.removeValue(forKey: track.id)
            }
        }
        if !stale.isEmpty {
            UserDefaults.standard.set(try? JSONEncoder().encode(refs), forKey: key)
        }
        return stale
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        refs.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }
}
