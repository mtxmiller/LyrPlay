// File: LifeboatCache.swift
// Ride out network loss, phase 2: while online, keep downloaded copies of the
// current track and the next ~30 minutes of the queue, so playback can go on
// through a long dead spot. A song with a complete copy plays from the file
// when LMS asks for it (CopyPlaybackDecision); the others stream, and a copy
// takes over when the stream dies. Owned by SlimProtoCoordinator (main thread).
import Foundation
import os.log

final class LifeboatCache {
    /// One queue entry LMS gave us (`status - N tags:adlx`).
    struct Track: Equatable, Codable {
        let index: Int          // playlist index (play order)
        let id: String          // LMS track id
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let remote: Bool        // radio / streaming service / CUE: can't be downloaded
        var replayGainDB: Double? = nil
        var coverID: String? = nil  // LMS artwork id (status tag c), shared by an album's tracks
        var sourceType: String? = nil  // LMS content type of the file (status tag o): flc, mp3, ...
        // For LMS's album and smart ReplayGain modes offline (bd i1qs):
        var albumID: String? = nil           // status tag e
        var trackNumber: Int? = nil          // status tag t
        var albumReplayGainDB: Double? = nil  // status tag X
    }

    /// What LMS would send as a copy's gain (Slim/Player/ReplayGain.pm
    /// `fetchGainMode`), from the tags the plan keeps and the player's
    /// `replayGainMode` (0 off, 1 track, 2 album, 3 smart). Smart uses the
    /// album gain when the song before or after is the same album and the
    /// next track number, else the track gain. LMS also lowers a gain so the
    /// track's peak can't clip (`preventClipping`); the CLI doesn't give the
    /// peak, so the gain is capped at 0 dB (what LMS does for a peak of 1):
    /// offline is never louder than online and can't clip, quiet songs with a
    /// positive gain play a little quieter than they would online.
    enum ReplayGain {
        static func gainDB(mode: Int, track: Track, before: Track?, after: Track?) -> Double? {
            switch mode {
            case 1: return track.replayGainDB
            case 2: return track.albumReplayGainDB
            case 3:
                if let album = track.albumReplayGainDB,
                   neighbourMatches(track, before, offset: -1) || neighbourMatches(track, after, offset: 1) {
                    return album
                }
                return track.replayGainDB
            default: return nil
            }
        }

        private static func neighbourMatches(_ track: Track, _ other: Track?, offset: Int) -> Bool {
            guard let other = other, let album = track.albumID, let otherAlbum = other.albumID, album == otherAlbum,
                  let n = track.trackNumber, let m = other.trackNumber else { return false }
            return n + offset == m
        }

        /// Linear multiplier for the push stream (0 = none, as the strm field).
        static func linear(mode: Int, track: Track, before: Track?, after: Track?) -> Float {
            guard let db = gainDB(mode: mode, track: track, before: before, after: after) else { return 0 }
            return Float(pow(10, min(db, 0) / 20))
        }
    }

    /// Which file to fetch for a track. The copy must be the audio LMS
    /// streams for that track, at its sample rate, so playback can switch to
    /// it mid-song: LMS (with MobileTranscode's LyrPlay rules) transcodes only
    /// FLAC files to the stream format, and streams other files as they are.
    /// So a FLAC file gets the transcode the stream uses, any other file the
    /// original. Raw values are stable ids (saved in plan.json, file names).
    enum Variant: String {
        case original
        case opus
        case mp3
        case ogg

        /// The transcode a FLAC file is streamed as, from that stream's format
        /// (LMS has no AAC download rule: FLAC streamed as AAC gets originals).
        static func forStreamFormat(_ format: String) -> Variant {
            switch format.lowercased() {
            case let f where f.contains("opus"): return .opus
            case "mp3": return .mp3
            case "ogg": return .ogg
            default: return .original
            }
        }

        /// The first advertised format LMS has a FLAC rule for (stock LMS:
        /// mp3, pcm, flc; MobileTranscode adds ops, ogg): what a FLAC file is
        /// streamed as when prioritizeNative doesn't put FLAC first (see
        /// `seedVariant`). The first FLAC stream corrects the guess.
        static func forCapabilities(_ codes: String) -> Variant {
            for code in codes.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                switch code {
                case "ops": return .opus
                case "mp3": return .mp3
                case "ogg": return .ogg
                case "flc", "wav", "pcm", "aif": return .original
                default: continue  // no FLAC → AAC/ALAC rule (nor for unknown codes): LMS takes the next code
                }
            }
            return .original
        }

        /// Appended to `/music/<id>/download`. Downloads carry no player, so
        /// only "* *" rules match them. Opus and Ogg come from MobileTranscode
        /// 1.4+ as private types (lyo, lyv): a "* *" ops/ogg rule would also
        /// change what squeezelite players stream. MP3 uses LMS's own rule, at
        /// the stream rule's 320k and LAME quality 0 (the download default is 9).
        var urlSuffix: String {
            switch self {
            case .original: return ""
            case .opus: return ".lyo"
            case .mp3: return ".mp3?bitrate=320&quality=0"
            case .ogg: return ".lyv"
            }
        }

        var name: String {
            switch self {
            case .original: return "original"
            case .opus: return "Opus"
            case .mp3: return "MP3"
            case .ogg: return "Ogg"
            }
        }
    }

    /// How far ahead to keep copies by default, in seconds of music from the
    /// playhead (the setting chooses 15, 30, 60 or 120 minutes).
    static let lookahead: TimeInterval = 30 * 60
    static let maxTracks = 40
    /// Room for 120 min of hi-res FLAC originals (tester 2026-11-01: 600 MB
    /// filled at a quarter of the queue). The folder is purgeable Caches.
    static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// Never squeeze the phone: no download below this much free space.
    static let minFreeBytes: Int64 = 1024 * 1024 * 1024

    // MARK: - Whose copies (bd 92bz.3, part 3 of 4)
    //
    // Two LMS servers number their tracks independently, so a copy belongs
    // to the LMS it was downloaded from: its `server_uuid` (ServerIdentity).
    // Everything the cache holds is per LMS, in `<root>/<uuid>/`: the
    // copies, the covers and `plan.json`. Downloads are staged in
    // `<root>/staging/`. `<root>/addresses.json` says which LMS was last
    // verified at each address ("host:webport"), and whether another LMS
    // has answered there since.
    //
    // The cache exposes ONE server's folder at a time (`server`), decided
    // from what the coordinator says about the connection (`Connection`),
    // which the cache asks for before every use:
    //
    //  1. The LMS on the current connection is verified (it answered
    //     `serverstatus` on this connection and lists our player as
    //     connected): its folder. Only now does `token` exist, and only with
    //     a token are plans applied, copies and covers downloaded and other
    //     servers' folders deleted.
    //  2. Not verified (no connection, an outage, a probe still out, a 401):
    //     the LMS last verified at the address the coordinator names (this
    //     launch's session, or with none yet the server in Settings), from
    //     addresses.json. Its copies may be played; nothing is fetched,
    //     planned or deleted.
    //  3. No address, no record for it, or another uuid has answered at it
    //     since (`noteObserved`, even from a reply that does not list our
    //     player): nothing is exposed. Only a verification at that address
    //     makes it usable again.
    //
    // A folder is deleted only for a reason that is certain: its LMS is in
    // addresses.json and is not the LMS of any server in Settings (and not
    // the one in use), or room is needed for the server in use. A folder
    // addresses.json does not know (the file was lost or unreadable) stays.
    //
    // Copies saved by builds before per-server folders lay directly in the
    // root, named by track id only. Nothing proves which LMS they came from
    // (those builds could rewrite the plan's server name over another
    // server's files), so they are deleted, not moved into a server's folder.
    //
    // Whoever holds a plan reply, a download or a cover passes or checks the
    // `Token` it started with: another LMS, another connection or a
    // `removeAll()` since then, and it publishes nothing.

    /// What the coordinator knows about the server now.
    struct Connection: Equatable {
        struct Verified: Equatable {
            let identity: ServerIdentity
            /// Counts SlimProto connects and disconnects (the coordinator's).
            let connectionEpoch: Int
        }
        /// Host and web port of the server the copies are for; nil: none
        /// (no server set, or the session, the socket and Settings name
        /// different servers). See `resolve`.
        var endpoint: ServerEndpoint?
        /// The LMS verified on the current connection to `endpoint`.
        var verified: Verified?
        /// The primary and, if enabled, the backup server in Settings: the
        /// folders of the LMS recorded for these are kept.
        var configured: Set<ServerEndpoint> = []

        /// The rule for `endpoint`, from what the coordinator has:
        /// - `settings`: the active server in Settings (nil: none set);
        /// - `session`: the server the last ESTABLISHED socket of this
        ///   launch was opened to (taken from the socket, not from Settings
        ///   at the time), or the server whose saved music the user started
        ///   with no connection; nil before either;
        /// - `verified`: the identity verified on the current connection,
        ///   which only exists while that socket's server is still the one
        ///   in Settings.
        /// Verified: that server. Otherwise the session's server while
        /// Settings still name it (an outage, a reconnect whose probe is
        /// out); with no session yet, the server in Settings (a launch with
        /// no network). A session on one server and Settings naming another
        /// (an edit, a failover, a socket that connected after Settings
        /// moved on): none, so nothing is exposed.
        static func resolve(settings: ServerIdentityProbe.Target?, session: ServerIdentityProbe.Target?,
                            verified: Verified?, configured: Set<ServerEndpoint>) -> Connection {
            var connection = Connection()
            guard let settings = settings else { return connection }
            connection.configured = configured
            if let verified = verified {
                connection.endpoint = settings.endpoint
                connection.verified = verified
            } else if session == nil || session == settings {
                connection.endpoint = settings.endpoint
            }
            return connection
        }
    }

    /// The server, connection and `removeAll()` count an operation started
    /// under. Only a verified connection has one.
    struct Token: Equatable {
        let server: ServerIdentity
        let connectionEpoch: Int
        let generation: Int
    }

    /// How the cache reaches the server (replaced in tests).
    struct Transport {
        /// A file download; the completion runs on any thread and the file
        /// at its URL is gone when it returns.
        var download: (URLRequest, @escaping (URL?, URLResponse?, Error?) -> Void) -> LifeboatDownloadTask
        /// A small request (a cover); started at once.
        var data: (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> Void
        /// The URL of a path on the active server in Settings.
        var url: (String) -> URL?

        static let lms = Transport(
            download: { request, completion in URLSession.lms.downloadTask(with: request, completionHandler: completion) },
            data: { request, completion in URLSession.lms.dataTask(with: request, completionHandler: completion).resume() },
            url: { URL(string: SettingsManager.shared.buildURLString(path: $0)) })
    }

    private let logger = OSLog(subsystem: "com.lmsstream", category: "Lifeboat")
    private let settings = SettingsManager.shared
    private let root: URL
    private let defaults: UserDefaults
    private let maxBytes: Int64
    private let transport: Transport
    private let connection: () -> Connection
    /// The exposed server changed (to the one given; nil: none): a copy of
    /// the server before must not go on playing. Called on main from inside
    /// the call that noticed, before it answers: the handler may look at
    /// its own state, and must not use the cache until that call has returned.
    var onServerChange: ((ServerIdentity?) -> Void)?

    /// What `connection()` said when the exposed server was last decided.
    private var attached: Connection?
    /// The LMS whose folder is exposed (see the rules above).
    private var exposed: ServerIdentity?
    /// addresses.json: the LMS last verified at each address ("host:webport").
    private struct AddressRecord: Equatable {
        var server: ServerIdentity
        /// Another uuid has answered at this address since: not usable
        /// without a connection until an LMS is verified here again.
        var conflict = false
    }
    private var book: [String: AddressRecord] = [:]
    /// The book in memory is not on disk yet (a write failed): tried again
    /// at the next use.
    private var bookUnsaved = false
    /// `removeAll()` left the current connection's address in memory only
    /// (nothing is on disk after it): written with the next plan that saves
    /// something, so those copies play at a launch with no network.
    private var bookWaitsForPlan = false
    /// Counts `removeAll()` (bd 92bz.11). Main thread.
    private var generation = 0

    private var planTracks: [Track] = []
    /// What FLAC files are streamed as, learned from the stream of a FLAC
    /// track (the setting and the server's prioritizeNative decide it).
    /// Kept per server in UserDefaults so clearing the copies (feature off, a
    /// relaunch with no plan) doesn't forget it; before anything is learned,
    /// the plan guesses as LMS would (tester 2026-11-01: a queue added while
    /// stopped downloaded originals, then Opus again at play; bd xfk7).
    private var flacVariant: Variant = .original
    private var queue: [Track] = []
    private var active: LifeboatDownloadTask?
    /// The download in flight: a completion is acted on only if it is still
    /// this one (a replacement may be for the same track id).
    private var activeSerial: Int?
    private var activeFileName: String?
    private var downloadSerial = 0
    /// Downloads wait while the stream needs the link (SlimProtoCoordinator
    /// decides once a second, bd xrvg): the task in flight is suspended, not
    /// cancelled, and no new one starts.
    private var held = false
    /// What this launch found out about a server's downloads.
    private struct LaunchRecord {
        /// Variants the server answered 400 for (no download rule): those
        /// tracks get originals. Per launch, so installing the rule takes effect.
        var unavailable: Set<String> = []
        /// "id|variant" downloads that failed or came back too short: not again this launch.
        var failed: Set<String> = []
        /// "id|variant" transcodes that ended before the song does, with
        /// their length in seconds: fetched a second time (`isCutShort`).
        var short: [String: Double] = [:]
        /// File names of copies that could not be played in place of their
        /// stream (format): not tried again.
        var unusable: Set<String> = []
    }
    private var launchRecords: [ServerIdentity: LaunchRecord] = [:]
    /// Checked before each download (the network may have become metered).
    private var mayDownload: () -> Bool = { true }
    private var allowExpensive = true
    private var planStreamFormat = ""
    private var planReplayGainApplied = false
    private var planReplayGainMode = 0
    private var planCurrentIndex: Int?
    /// Covers being fetched, by request number: a completion removes its
    /// own entry only, and all are forgotten with the token they started
    /// under (the next plan asks again).
    private var artworkInFlight: [Int: (token: Token, cover: String)] = [:]
    private var artworkSerial = 0

    /// The plan, saved next to the files so a relaunch (no server) still knows them.
    /// Older plans (one `variant` for all tracks) still decode: unknown keys are ignored.
    private struct SavedPlan: Codable {
        var tracks: [Track]
        var streamFormat: String
        var replayGainApplied: Bool
        var flacVariant: String? = nil
        var replayGainMode: Int? = nil
        var currentIndex: Int? = nil
    }
    private struct SavedAddresses: Codable {
        struct Entry: Codable {
            var server: String
            var conflict: Bool
        }
        var addresses: [String: Entry]
    }
    private static let planFileName = "plan.json"
    private static let addressesFileName = "addresses.json"
    private static let stagingFolderName = "staging"

    static var defaultRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Lifeboat", isDirectory: true)
    }

    /// `root`, `defaults`, `transport` and `connection` are the test seams.
    /// Nothing is exposed until the first use asks `connection`.
    init(root: URL = LifeboatCache.defaultRoot, defaults: UserDefaults = .standard,
         maxBytes: Int64 = LifeboatCache.maxBytes, transport: Transport = .lms,
         connection: @escaping () -> Connection) {
        self.root = root
        self.defaults = defaults
        self.maxBytes = maxBytes
        self.transport = transport
        self.connection = connection
        let files = FileManager.default
        // A download staged when the app last ended belongs to nothing now.
        try? files.removeItem(at: stagingDirectory)
        try? files.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        removeLegacyCopies()
        loadBook()
    }

    /// Files directly in the root are copies, covers and the plan of a build
    /// before per-server folders: deleted (see "Whose copies"). What FLAC
    /// streamed as was learned under "host:port" names then: forgotten too.
    private func removeLegacyCopies() {
        let files = FileManager.default
        let names = ((try? files.contentsOfDirectory(atPath: root.path)) ?? []).filter { name in
            var isDirectory: ObjCBool = false
            return name != Self.addressesFileName
                && files.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
        if !names.isEmpty {
            os_log(.default, log: logger, "🛟 %d files saved by an earlier version deleted - nothing says which server they came from", names.count)
            for name in names { try? files.removeItem(at: root.appendingPathComponent(name)) }
        }
        let learned = learnedFlacVariants()
        let kept = learned.filter { ServerIdentity(uuid: $0.key) != nil }
        if kept.count != learned.count { defaults.set(kept, forKey: Self.learnedFlacVariantsKey) }
    }

    // MARK: - addresses.json

    private var bookURL: URL { root.appendingPathComponent(Self.addressesFileName) }

    /// No file: no LMS is known at any address. A file that cannot be read
    /// or understood: the same, and it is said so; no folder is deleted for
    /// what it might have said (see `noteVerified`).
    private func loadBook() {
        guard FileManager.default.fileExists(atPath: bookURL.path) else { return }
        guard let data = try? Data(contentsOf: bookURL),
              let saved = try? JSONDecoder().decode(SavedAddresses.self, from: data) else {
            os_log(.error, log: logger, "🛟 addresses.json cannot be read - no saved copies play without a verified server, and none are deleted for it")
            return
        }
        for (key, entry) in saved.addresses {
            guard let server = ServerIdentity(uuid: entry.server), ServerEndpoint(key: key) != nil else { continue }
            book[key] = AddressRecord(server: server, conflict: entry.conflict)
        }
    }

    /// Writes the book. A failed write is tried again at the next use; until
    /// then the old file must not say more than the book does (an address
    /// it still calls usable), so it is removed.
    private func saveBook() {
        let saved = SavedAddresses(addresses: book.mapValues { .init(server: $0.server.uuid, conflict: $0.conflict) })
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: bookURL, options: .atomic)
            bookUnsaved = false
        } catch {
            bookUnsaved = true
            let removed = (try? FileManager.default.removeItem(at: bookURL)) != nil
                || !FileManager.default.fileExists(atPath: bookURL.path)
            os_log(.error, log: logger, "🛟 addresses.json not written (%{public}s) - old file %{public}s; trying again",
                   error.localizedDescription, removed ? "removed" : "STILL THERE")
        }
    }

    private var stagingDirectory: URL { root.appendingPathComponent(Self.stagingFolderName, isDirectory: true) }

    /// A server's folder: its uuid, which ServerIdentity guarantees is
    /// 36 characters of hex digits and dashes.
    private func folder(of identity: ServerIdentity) -> URL {
        root.appendingPathComponent(identity.uuid, isDirectory: true)
    }

    private var directory: URL? { exposed.map(folder(of:)) }

    /// The servers that have a folder.
    private func serverFolders() -> [ServerIdentity] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).compactMap { name in
            guard let identity = ServerIdentity(uuid: name), identity.uuid == name else { return nil }
            return identity
        }
    }

    // MARK: - The exposed server

    /// The LMS whose copies and plan are exposed now; nil: none.
    var server: ServerIdentity? {
        refresh()
        return exposed
    }

    /// Non-nil while `server` is verified on the current connection: take it
    /// when an operation starts and hand it back with the result.
    var token: Token? {
        refresh()
        return currentToken
    }

    private var currentToken: Token? {
        guard let verified = attached?.verified, verified.identity == exposed else { return nil }
        return Token(server: verified.identity, connectionEpoch: verified.connectionEpoch, generation: generation)
    }

    /// The LMS last verified at an address, if no other has answered there since.
    private func recordedServer(for endpoint: ServerEndpoint) -> ServerIdentity? {
        guard let record = book[endpoint.key], !record.conflict else { return nil }
        return record.server
    }

    /// The web port at `endpoint` answered as `identity` on the current
    /// connection, verified or not (every usable reply of the probe, also
    /// one that does not list our player). If another LMS is recorded for
    /// the address, the address is not that LMS's any more as far as anyone
    /// can tell: its copies stop being exposed for it now, on later
    /// connections and after a relaunch, until an LMS is verified there.
    /// Neither server's folder is deleted.
    func noteObserved(_ identity: ServerIdentity, at endpoint: ServerEndpoint) {
        guard let record = book[endpoint.key], record.server != identity else { return }
        if !record.conflict {
            os_log(.default, log: logger, "🛟 %{public}s answers as server %{public}s, not %{public}s whose copies were saved for it - they are not used there until a server is verified",
                   endpoint.logDescription, identity.logDescription, record.server.logDescription)
            book[endpoint.key]?.conflict = true
            saveBook()
        }
        attached = nil  // decide again
        refresh()
    }

    /// Asks the coordinator where we are and applies the rules above.
    private func refresh() {
        if bookUnsaved { saveBook() }
        let now = connection()
        guard now != attached else { return }
        let before = exposed
        let tokenBefore = currentToken
        attached = now
        if let verified = now.verified, let endpoint = now.endpoint {
            noteVerified(verified.identity, at: endpoint, connection: now)
            expose(verified.identity)
        } else if let endpoint = now.endpoint, let recorded = recordedServer(for: endpoint) {
            expose(recorded)
        } else {
            expose(nil)
        }
        if currentToken != tokenBefore {
            // Another connection or no verified one: what was being fetched
            // is not published (the next plan queues it again).
            stopDownloads()
            artworkInFlight = [:]
        }
        guard exposed != before else { return }
        os_log(.default, log: logger, "🛟 Saved copies: now %{public}s (was %{public}s)%{public}s",
               exposed?.logDescription ?? "none", before?.logDescription ?? "none",
               exposed == nil ? "" : currentToken == nil ? " - not verified on this connection: play only" : " - verified")
        onServerChange?(exposed)
    }

    private func expose(_ identity: ServerIdentity?) {
        guard identity != exposed else { return }
        stopDownloads()
        exposed = identity
        planTracks = []
        planCurrentIndex = nil
        planStreamFormat = ""
        planReplayGainApplied = false
        planReplayGainMode = 0
        // The saved plan's variant names this launch's files until the first
        // plan resolves it (learned for the server, or guessed).
        flacVariant = loadPlan().flatMap(Variant.init(rawValue:)) ?? .original
    }

    /// `identity` was verified at `endpoint` on the current connection: the
    /// address is recorded as this LMS's (and no other's, and usable again
    /// if another uuid had answered there), and the folders of the servers
    /// the book knows that are neither this one nor the LMS of a server in
    /// Settings are deleted. A folder of an LMS the book does not know
    /// (addresses.json was lost or unreadable) is not: it may be the other
    /// server's in Settings.
    private func noteVerified(_ identity: ServerIdentity, at endpoint: ServerEndpoint, connection: Connection) {
        let before = book[endpoint.key]
        var known = Set(book.values.map { $0.server })
        if let before = before, before.server != identity {
            os_log(.default, log: logger, "🛟 %{public}s is not server %{public}s any more", endpoint.logDescription, before.server.logDescription)
        }
        let record = AddressRecord(server: identity)
        if before != record {
            book[endpoint.key] = record
            saveBook()
        }

        var keep: Set<ServerIdentity> = [identity]
        for configured in connection.configured {
            if let recorded = book[configured.key] { keep.insert(recorded.server) }  // also one in conflict: not certain
        }
        known.subtract(keep)
        guard !known.isEmpty else { return }
        for other in known {
            if FileManager.default.fileExists(atPath: folder(of: other).path) {
                os_log(.default, log: logger, "🛟 Deleting the saved copies of server %{public}s - connected to %{public}s, and no server in Settings is that one",
                       other.logDescription, identity.logDescription)
            }
            removeServer(other)
        }
        saveBook()
    }

    /// Deletes a server's folder and what is known about it (the caller saves the book).
    private func removeServer(_ identity: ServerIdentity) {
        try? FileManager.default.removeItem(at: folder(of: identity))
        book = book.filter { $0.value.server != identity }
        launchRecords[identity] = nil
    }

    private func readPlan(of identity: ServerIdentity) -> SavedPlan? {
        (try? Data(contentsOf: folder(of: identity).appendingPathComponent(Self.planFileName)))
            .flatMap { try? JSONDecoder().decode(SavedPlan.self, from: $0) }
    }

    // MARK: - What FLAC streams as

    /// What FLAC streamed as, per server (uuid → variant raw value).
    /// Not promoted from plan.json: a build 3 plan made while stopped holds
    /// the unlearned default.
    private static let learnedFlacVariantsKey = "LifeboatFlacVariants"
    private func learnedFlacVariants() -> [String: String] {
        defaults.dictionary(forKey: Self.learnedFlacVariantsKey) as? [String: String] ?? [:]
    }

    /// A FLAC stream from the exposed server has said what FLAC becomes, and
    /// the Audio Format setting hasn't changed since.
    var flacVariantLearned: Bool {
        refresh()
        return exposed.map { learnedFlacVariants()[$0.uuid] != nil } ?? false
    }

    /// Before a plan: the value learned from the exposed server or, given
    /// the server's prioritizeNative, a guess as LMS would make it. Nothing
    /// to go on → unchanged.
    func resolveFlacVariant(prioritizeNative: Bool?) {
        refresh()
        guard let server = exposed else { return }
        let resolved: Variant
        let why: String
        if let learned = learnedFlacVariants()[server.uuid].flatMap(Variant.init(rawValue:)) {
            resolved = learned
            why = "learned"
        } else if let prioritizeNative = prioritizeNative {
            resolved = Self.seedVariant(capabilities: seedCapabilities, prioritizeNative: prioritizeNative)
            why = "guessed, prioritizeNative \(prioritizeNative ? "on" : "off")"
        } else {
            return
        }
        guard resolved != flacVariant else { return }
        os_log(.info, log: logger, "🛟 FLAC copies as %{public}s (%{public}s)", resolved.name, why)
        flacVariant = resolved
    }

    private var seedCapabilities: String {
        settings.audioFormat == .custom ? settings.customFormatCodes : settings.audioFormat.capabilities
    }

    /// LMS's own choice (TranscodingHelper.pm): with prioritizeNative (the
    /// default) a player that advertises FLAC gets FLAC as it is; otherwise
    /// the first advertised format with a rule. The 400 fallback covers a
    /// missing rule; the first FLAC stream corrects a wrong guess.
    static func seedVariant(capabilities: String, prioritizeNative: Bool) -> Variant {
        let codes = capabilities.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if prioritizeNative && codes.contains("flc") { return .original }
        return Variant.forCapabilities(capabilities)
    }

    /// Settings › Audio Format changed: what FLAC streams as may have too, on
    /// every server. The next plan guesses again until a FLAC streams.
    func audioFormatSettingChanged() {
        defaults.removeObject(forKey: Self.learnedFlacVariantsKey)
    }

    // MARK: - Planning

    /// The tracks to keep: from the current one, until `lookahead` seconds
    /// of music are covered (the current track counts from `elapsed`).
    static func select(_ upcoming: [Track], elapsed: Double, lookahead: TimeInterval = lookahead,
                       maxTracks: Int = maxTracks) -> [Track] {
        var covered: Double = 0
        var picked: [Track] = []
        for (i, track) in upcoming.enumerated() where picked.count < maxTracks {
            if covered >= lookahead { break }
            covered += i == 0 ? max(0, track.duration - elapsed) : track.duration
            if !track.remote { picked.append(track) }
        }
        return picked
    }

    /// New queue from LMS, asked under `token`. Starts downloading what's
    /// missing and deletes copies that left the window. Returns false, and
    /// changes nothing, when `token` is not the current one: the reply is
    /// for another server or connection, or the copies were removed since.
    /// `streamSourceType`: the file type of the track the current stream
    /// belongs to (the next track's while it decodes ahead).
    @discardableResult
    func update(upcoming: [Track], elapsed: Double, streamFormat: String, streamSourceType: String? = nil,
                replayGainApplied: Bool = false, replayGainMode: Int = 0, token: Token,
                lookahead: TimeInterval = lookahead,
                mayDownload: @escaping () -> Bool = { true }, allowExpensive: Bool = true) -> Bool {
        refresh()
        guard token == currentToken, let directory = directory else {
            os_log(.default, log: logger, "🛟 Plan for server %{public}s (connection %d) not applied - now %{public}s",
                   token.server.logDescription, token.connectionEpoch,
                   currentToken.map { "\($0.server.logDescription) (connection \($0.connectionEpoch))" } ?? "no verified server")
            return false
        }
        self.mayDownload = mayDownload
        self.allowExpensive = allowExpensive
        let wanted = Self.select(upcoming, elapsed: elapsed, lookahead: lookahead)
        if streamSourceType == "flc", !streamFormat.isEmpty {
            // The stream playing now is a FLAC file's: that's what FLAC files become.
            // A change only replaces the FLAC tracks' copies (by file name, below).
            let learned = Variant.forStreamFormat(streamFormat)
            if learned != flacVariant {
                os_log(.info, log: logger, "🛟 FLAC files stream as %{public}s: their copies follow", learned.name)
                flacVariant = learned
            }
            var learnedAll = learnedFlacVariants()
            learnedAll[token.server.uuid] = learned.rawValue
            defaults.set(learnedAll, forKey: Self.learnedFlacVariantsKey)
        }
        planTracks = wanted
        planCurrentIndex = upcoming.first?.index
        planStreamFormat = streamFormat
        planReplayGainApplied = replayGainApplied
        planReplayGainMode = replayGainMode
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savePlan()
        if bookWaitsForPlan {
            bookWaitsForPlan = false
            saveBook()
        }
        let keep = Set(wanted.map { fileName(for: $0) } + wanted.compactMap { $0.coverID.map(artFileName) })
            .union([Self.planFileName])
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where !keep.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        if let name = activeFileName, !wanted.contains(where: { fileName(for: $0) == name }) {
            // The file in flight is not wanted any more (the song left the
            // plan, or its copy is now another variant).
            stopActiveDownload()
        }
        let failed = launchRecords[token.server]?.failed ?? []
        queue = wanted.filter { !hasFile($0) && fileName(for: $0) != activeFileName  // not again while it downloads
            && !failed.contains("\($0.id)|\(variant(for: $0).rawValue)") }
        if mayDownload() {
            // Copies saved before their cover was (or by an older build).
            for track in wanted where hasFile(track) { downloadArtwork(for: track) }
        }
        os_log(.info, log: logger, "🛟 Plan: %d tracks (%.0f min), %d to download (%{public}s)",
               wanted.count, wanted.reduce(0) { $0 + $1.duration } / 60, queue.count, flacVariant.name)
        downloadNext()
        return true
    }

    /// The exposed server's plan.
    var plan: [Track] {
        refresh()
        return planTracks
    }

    /// Format of the stream the copies were made for, and whether LMS applied
    /// ReplayGain to it: what a cold launch without a server needs to play them.
    var streamFormat: String {
        refresh()
        return planStreamFormat
    }

    var replayGainApplied: Bool {
        refresh()
        return planReplayGainApplied
    }

    /// The player's `replayGainMode` when the plan was made (bd i1qs).
    var replayGainMode: Int {
        refresh()
        return planReplayGainMode
    }

    /// LMS's current track (playlist index) when the plan was made: the first
    /// `upcoming` track. Not `plan.first`: the plan skips tracks that can't be
    /// downloaded (radio, streaming services, CUE). Saved with the plan, so a
    /// phone that lost its recovery index still knows where it was.
    var currentIndex: Int? {
        refresh()
        return planCurrentIndex
    }

    func track(at index: Int) -> Track? {
        refresh()
        return planTracks.first { $0.index == index }
    }

    /// The downloaded copy of the track at playlist `index`, if complete.
    func fileURL(forIndex index: Int) -> URL? {
        guard let track = track(at: index), hasFile(track), let directory = directory else { return nil }
        return directory.appendingPathComponent(fileName(for: track))
    }

    /// Some song of the plan has a complete copy.
    var hasSavedCopies: Bool { plan.contains { hasFile($0) } }

    /// How much of the plan is on the phone, for the settings screen (bd tcr5).
    struct DownloadSummary: Equatable {
        let savedSeconds: Double
        let plannedSeconds: Double
        let savedCount: Int
        let plannedCount: Int
        /// Downloads still to do, the one in flight included.
        let pendingCount: Int
        let storageFull: Bool
    }

    var downloadSummary: DownloadSummary {
        let plan = self.plan
        let saved = plan.filter { hasFile($0) }
        return DownloadSummary(
            savedSeconds: saved.reduce(0) { $0 + $1.duration },
            plannedSeconds: plan.reduce(0) { $0 + $1.duration },
            savedCount: saved.count, plannedCount: plan.count,
            pendingCount: queue.count + (activeSerial == nil ? 0 : 1),
            storageFull: !queue.isEmpty && activeSerial == nil && !storageHasRoom())
    }

    /// The complete copy of the track at playlist `index`, with the strm
    /// formats it is the same audio as (nil = no complete copy).
    func savedCopy(forIndex index: Int) -> CopyPlaybackDecision.SavedCopy? {
        guard let track = track(at: index), hasFile(track) else { return nil }
        return CopyPlaybackDecision.SavedCopy(id: track.id, formats: Self.strmFormats(
            variant: variant(for: track), sourceType: track.sourceType))
    }

    /// The strm format names (SlimProtoCommandHandler.formatName) a copy plays
    /// as: a transcode as its codec, an original as its file type (LMS
    /// streams non-FLAC files as they are). Unknown types match nothing.
    static func strmFormats(variant: Variant, sourceType: String?) -> Set<String> {
        switch variant {
        case .opus: return ["Opus"]
        case .mp3: return ["MP3"]
        case .ogg: return ["OGG"]
        case .original:
            switch sourceType {
            case "flc": return ["FLAC"]
            case "mp3": return ["MP3"]
            case "ogg": return ["OGG"]
            case "ops": return ["Opus"]
            case "aac", "mp4": return ["AAC"]
            case "wav": return ["WAV", "PCM"]
            default: return []
            }
        }
    }

    /// The copy of the track at `index` is a lossy transcode: a match against
    /// the stream can't be exact.
    func copyIsTranscode(forIndex index: Int) -> Bool {
        track(at: index).map { variant(for: $0) != .original } ?? false
    }

    /// The copy of the track at `index` could not be played in place of its
    /// stream and never will (its format): remembered for this launch with
    /// its server, by file (track id and variant).
    func markCopyUnusable(forIndex index: Int) {
        guard let track = track(at: index), let server = exposed else { return }
        launchRecords[server, default: LaunchRecord()].unusable.insert(fileName(for: track))
    }

    func copyIsUnusable(forIndex index: Int) -> Bool {
        guard let track = track(at: index), let server = exposed else { return false }
        return launchRecords[server]?.unusable.contains(fileName(for: track)) ?? false
    }

    /// The file to fetch for `track`: see `Variant`.
    private func variant(for track: Track) -> Variant {
        guard track.sourceType == "flc", flacVariant != .original,
              !(exposed.flatMap { launchRecords[$0] }?.unavailable.contains(flacVariant.rawValue) ?? false) else { return .original }
        return flacVariant
    }

    /// The saved cover of the track at playlist `index`, if downloaded.
    func artworkURL(forIndex index: Int) -> URL? {
        guard let cover = track(at: index)?.coverID, let directory = directory else { return nil }
        let url = directory.appendingPathComponent(artFileName(cover))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Space everything saved takes (every server's folder and the staged
    /// downloads), for the settings screen and the storage cap.
    static func storageUsed(in root: URL = defaultRoot) -> Int64 {
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var sum: Int64 = 0
        for case let url as URL in files {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { sum += Int64(values?.fileSize ?? 0) }
        }
        return sum
    }

    /// Delete all downloaded copies (the setting was turned off).
    static func clearStorage() {
        let dir = defaultRoot
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Everything goes: every server's folder, the staged downloads,
    /// addresses.json, anything else in the cache folder, what this launch
    /// learned about failed downloads. A plan reply, download or cover that
    /// was under way publishes nothing afterwards (bd 92bz.11): its token is
    /// void. A server verified on the current connection stays known at its
    /// address in memory, and is written again with the next plan applied.
    func removeAll() {
        refresh()
        generation += 1
        planTracks = []
        planCurrentIndex = nil
        stopDownloads()
        launchRecords = [:]
        artworkInFlight = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try? FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        book = [:]
        bookUnsaved = false
        bookWaitsForPlan = false
        if let verified = attached?.verified, let endpoint = attached?.endpoint {
            book[endpoint.key] = AddressRecord(server: verified.identity)
            bookWaitsForPlan = true
        }
    }

    // MARK: - Downloads (one at a time)

    private func fileName(for track: Track) -> String { fileName(for: track.id, variant: variant(for: track)) }
    private func fileName(for id: String, variant: Variant) -> String {
        variant == .original ? "\(id).audio" : "\(id).\(variant.rawValue).audio"
    }
    private func artFileName(_ coverID: String) -> String { "\(coverID).art" }

    /// The answer came from the server that was asked. A redirect to another
    /// origin would put some other server's bytes in this one's folder
    /// (the probe's rule: ServerIdentityProbe.sameOrigin).
    private static func answeredByServerAsked(_ url: URL, _ response: URLResponse?) -> Bool {
        response == nil || ServerIdentityProbe.sameOrigin(asked: url, answered: response?.url)
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        // What is saved is what this server sent now, not what the HTTP
        // cache kept for the same URL (another LMS can have had the address).
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.allowsExpensiveNetworkAccess = allowExpensive
        request.setValue(settings.customUserAgent, forHTTPHeaderField: "User-Agent")
        if let auth = settings.generateAuthHeader() {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The cover for the offline player (one per album; small next to the audio).
    private func downloadArtwork(for track: Track) {
        guard let cover = track.coverID, !cover.isEmpty, let token = currentToken, let directory = directory else { return }
        let dest = directory.appendingPathComponent(artFileName(cover))
        guard !FileManager.default.fileExists(atPath: dest.path),
              !artworkInFlight.values.contains(where: { $0.token == token && $0.cover == cover }),
              let url = transport.url("/music/\(cover)/cover_600x600.jpg") else { return }
        artworkSerial += 1
        let serial = artworkSerial
        artworkInFlight[serial] = (token, cover)
        transport.data(request(url)) { [weak self] data, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200 && Self.answeredByServerAsked(url, response)
            // Written on main, where the exposed server changes and
            // removeAll() runs: after either, not at all.
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.refresh()
                self.artworkInFlight[serial] = nil  // its own entry; a newer request for the same cover keeps its
                if let data = data, !data.isEmpty, ok, self.currentToken == token {
                    try? data.write(to: dest, options: .atomic)
                }
            }
        }
    }

    private func savePlan() {
        guard let server = exposed else { return }
        let saved = SavedPlan(tracks: planTracks, streamFormat: planStreamFormat,
                              replayGainApplied: planReplayGainApplied,
                              flacVariant: flacVariant.rawValue, replayGainMode: planReplayGainMode,
                              currentIndex: planCurrentIndex)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: folder(of: server).appendingPathComponent(Self.planFileName), options: .atomic)
    }

    /// Loads the exposed server's plan; returns the FLAC variant it was saved with, if any.
    private func loadPlan() -> String? {
        guard let server = exposed, let saved = readPlan(of: server) else { return nil }
        planTracks = saved.tracks
        planStreamFormat = saved.streamFormat
        planReplayGainApplied = saved.replayGainApplied
        planReplayGainMode = saved.replayGainMode ?? (saved.replayGainApplied ? 1 : 0)  // plans from before bd i1qs
        planCurrentIndex = saved.currentIndex
        os_log(.info, log: logger, "🛟 Loaded saved plan: %d tracks", planTracks.count)
        return saved.flacVariant
    }

    private func hasFile(_ track: Track) -> Bool {
        guard let directory = directory else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(fileName(for: track)).path)
    }

    /// Smaller than any real copy of `duration` seconds (16 kbit/s): an empty
    /// or cut-off answer (a pass-through rule that outputs nothing, a
    /// transcoder that died) mustn't count as a copy.
    static func isImplausiblySmall(bytes: Int64, duration: Double) -> Bool {
        bytes < max(16_000, Int64(duration * 2_000))
    }

    /// The transcode ends before the song does: LMS ends the answer as if all
    /// were well when the transcoder dies. Only transcodes: an original comes
    /// with its size, so a cut one fails as a request.
    ///
    /// Complete transcodes are at most 0.05 s off (MP3 padding), so 2 s leaves
    /// room without missing a cut anyone would notice. LMS's duration itself
    /// can be wrong (a FLAC without a length in its header: an estimate), so a
    /// short one is only a suspect: it is fetched once more, and kept if it
    /// ends at the same place again.
    static func isCutShort(seconds: Double, duration: Double) -> Bool {
        seconds < duration - 2
    }

    /// Length of the audio in a file; nil if BASS can't tell. PRESCAN: the
    /// MP3 transcodes are VBR without a header, a guess from the size is up
    /// to a quarter off.
    static func secondsOfAudio(atPath path: String) -> Double? {
        // BASS looks for the last complete Ogg page in the last 64 KB only. LMS's
        // Opus pages are about 34 KB, so a file cut near the end of one has none
        // there: then up to where the cut page starts.
        seconds(ofFirst: 0, atPath: path) ?? startOfLastOggPage(atPath: path).flatMap { seconds(ofFirst: $0, atPath: path) }
    }

    /// `bytes` 0: the whole file.
    private static func seconds(ofFirst bytes: UInt64, atPath path: String) -> Double? {
        let stream = BASS_StreamCreateFile(DWORD(BASS_FILE_NAME), path, 0, QWORD(bytes), DWORD(BASS_STREAM_DECODE | BASS_STREAM_PRESCAN))
        guard stream != 0 else { return nil }
        defer { BASS_StreamFree(stream) }
        let length = BASS_ChannelGetLength(stream, DWORD(BASS_POS_BYTE))
        guard length != QWORD.max else { return nil }
        let seconds = BASS_ChannelBytes2Seconds(stream, length)
        return seconds >= 0 ? seconds : nil
    }

    private static func startOfLastOggPage(atPath path: String) -> UInt64? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        let start = size - min(size, 65_307)  // the largest an Ogg page can be
        guard (try? file.seek(toOffset: start)) != nil, let tail = try? file.readToEnd(),
              let page = tail.range(of: Data("OggS".utf8), options: .backwards) else { return nil }
        let offset = start + UInt64(page.lowerBound - tail.startIndex)
        return offset > 0 ? offset : nil
    }

    /// What the phone would free for important data (purgeable space counts).
    private func freeSpace() -> Int64 {
        #if os(tvOS)
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values.flatMap { $0.volumeAvailableCapacity.map(Int64.init) } ?? Int64.max
        #else
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? Int64.max
        #endif
    }

    /// Under the cap for all servers' copies together, and leaving the phone its headroom.
    private func storageHasRoom() -> Bool {
        Self.storageUsed(in: root) < maxBytes && freeSpace() > Self.minFreeBytes
    }

    /// Downloads wait: see `holdDownloads`.
    var downloadsHeld: Bool { held }

    /// Suspend or resume the downloads (a suspended URLSession task moves no
    /// bytes and has no timeout; it goes on from where it was).
    func holdDownloads(_ hold: Bool) {
        guard hold != held else { return }
        held = hold
        if hold {
            active?.suspend()
        } else {
            active?.resume()
            downloadNext()
        }
    }

    private func stopActiveDownload() {
        active?.cancel()
        active = nil
        activeSerial = nil
        activeFileName = nil
    }

    private func stopDownloads() {
        stopActiveDownload()
        queue = []
    }

    private func downloadNext() {
        refresh()
        guard active == nil, !queue.isEmpty, !held, let token = currentToken, let directory = directory else { return }
        guard mayDownload() else {
            os_log(.info, log: logger, "🛟 Not downloading now (metered network)")
            return
        }
        if !storageHasRoom() {
            // The server in use comes first: another server's copies (a
            // backup in Settings that is a different LMS) make room for its
            // own, but only if that does make room.
            let others = serverFolders().filter { $0 != token.server }
            let theirs = others.reduce(Int64(0)) { $0 + Self.storageUsed(in: folder(of: $1)) }
            let free = freeSpace()
            if theirs > 0, Self.storageUsed(in: root) - theirs < maxBytes,
               free > Self.minFreeBytes || free + theirs > Self.minFreeBytes {
                for other in others {
                    os_log(.default, log: logger, "🛟 No room - deleting the saved copies of server %{public}s for this server's", other.logDescription)
                    removeServer(other)
                }
                saveBook()
            }
        }
        guard storageHasRoom() else {
            os_log(.info, log: logger, "🛟 No room (%lld MB of copies, %lld MB free) - not downloading more",
                   Self.storageUsed(in: root) / 1_048_576, freeSpace() / 1_048_576)
            return
        }
        let track = queue.removeFirst()
        let usedVariant = variant(for: track)
        let name = fileName(for: track.id, variant: usedVariant)
        guard let url = transport.url("/music/\(track.id)/download\(usedVariant.urlSuffix)") else { return }
        let started = Date()
        downloadSerial += 1
        let serial = downloadSerial
        let staging = stagingDirectory
        activeSerial = serial
        activeFileName = name
        let task = transport.download(request(url)) { [weak self] location, response, error in
            // Move the file before returning: the temporary one is deleted afterwards.
            var staged: URL?
            var tooSmall: Int64?
            var cutShort: Double?
            var status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !Self.answeredByServerAsked(url, response) {
                status = -2  // another server's answer (a redirect): never kept
            }
            if let location = location, error == nil, status == 200 || status == 206 {
                let size = ((try? FileManager.default.attributesOfItem(atPath: location.path))?[.size] as? NSNumber)?.int64Value ?? 0
                if Self.isImplausiblySmall(bytes: size, duration: track.duration) {
                    tooSmall = size
                } else {
                    // Out of URLSession's temporary file, but not into the
                    // server's folder yet: that happens on main, where the
                    // exposed server changes and removeAll() runs. (The
                    // staging folder is not made here: after a removeAll()
                    // it may be gone, and then nothing is kept.)
                    let part = staging.appendingPathComponent("\(UUID().uuidString).part")
                    do {
                        try FileManager.default.moveItem(at: location, to: part)
                        staged = part
                        if usedVariant != .original, let seconds = Self.secondsOfAudio(atPath: part.path),
                           Self.isCutShort(seconds: seconds, duration: track.duration) {
                            cutShort = seconds
                        }
                    } catch {
                        status = -1
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    if let staged = staged { try? FileManager.default.removeItem(at: staged) }
                    return
                }
                self.refresh()
                // Still the download in flight, for the server and the
                // connection it was started on, and no removeAll() since.
                guard self.activeSerial == serial, self.currentToken == token else {
                    if let staged = staged { try? FileManager.default.removeItem(at: staged) }
                    return
                }
                self.active = nil
                self.activeSerial = nil
                self.activeFileName = nil
                if let size = tooSmall {
                    os_log(.error, log: self.logger, "🛟 Download of track %{public}s too short (%lld bytes for %.0fs) - not kept",
                           track.id, size, track.duration)
                    self.launchRecords[token.server, default: LaunchRecord()].failed.insert("\(track.id)|\(usedVariant.rawValue)")
                    self.downloadNext()
                    return
                }
                if let seconds = cutShort, let part = staged {
                    let key = "\(track.id)|\(usedVariant.rawValue)"
                    let before = self.launchRecords[token.server]?.short[key]
                    if let before = before, abs(before - seconds) < 0.1 {
                        os_log(.info, log: self.logger, "🛟 Track %{public}s ends at %.1fs again (LMS says %.1fs) - kept",
                               track.id, seconds, track.duration)
                    } else {
                        os_log(.error, log: self.logger, "🛟 Download of track %{public}s ends at %.1fs of %.1fs - not kept",
                               track.id, seconds, track.duration)
                        try? FileManager.default.removeItem(at: part)
                        if before == nil {
                            self.launchRecords[token.server, default: LaunchRecord()].short[key] = seconds
                            self.queue.append(track)
                        } else {
                            self.launchRecords[token.server, default: LaunchRecord()].failed.insert(key)
                        }
                        self.downloadNext()
                        return
                    }
                }
                var stored: URL?
                if let staged = staged {
                    let dest = directory.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: dest)
                    do {
                        try FileManager.default.moveItem(at: staged, to: dest)
                        stored = dest
                    } catch {
                        try? FileManager.default.removeItem(at: staged)
                        status = -1
                    }
                }
                if let stored = stored {
                    let size = ((try? FileManager.default.attributesOfItem(atPath: stored.path))?[.size] as? NSNumber)?.int64Value ?? 0
                    os_log(.info, log: self.logger, "🛟 Downloaded track %{public}s (index %d, %.0fs) %.1f MB in %.1fs",
                           track.id, track.index, track.duration, Double(size) / 1_048_576, Date().timeIntervalSince(started))
                    self.downloadArtwork(for: track)
                } else if usedVariant != .original && status == 400 {
                    // FLAC files only ask for a transcode, so this is the server's rule missing.
                    os_log(.info, log: self.logger, "🛟 Server has no %{public}s download rule - using original files",
                           usedVariant.name)
                    self.launchRecords[token.server, default: LaunchRecord()].unavailable.insert(usedVariant.rawValue)
                    self.queue.insert(track, at: 0)
                } else {
                    os_log(.error, log: self.logger, "🛟 Download of track %{public}s failed (HTTP %d, %{public}s)",
                           track.id, status, status == -2 ? "answered by another server than the one asked" : error?.localizedDescription ?? "-")
                    if status >= 400 || status == -2 {
                        self.launchRecords[token.server, default: LaunchRecord()].failed.insert("\(track.id)|\(usedVariant.rawValue)")
                    }
                }
                self.downloadNext()
            }
        }
        active = task
        task.resume()
    }
}

/// A download in flight, as the cache drives it (URLSessionDownloadTask, or a test's).
protocol LifeboatDownloadTask: AnyObject {
    func resume()
    func suspend()
    func cancel()
}

extension URLSessionTask: LifeboatDownloadTask {}
