//
//  GolfWatchManager.swift
//  MyGolfWatch Watch App
//

import Foundation
import CoreLocation
import WatchConnectivity
import Combine
import WatchKit

struct WatchPlayerScore: Identifiable, Equatable {
    let id: Int
    let name: String
    var score: Int?
    let isSelf: Bool
}

private struct CachedHoleMeta {
    let holeNumber: Int
    let par: Int
    let strokeIndex: Int
    let tee: CLLocationCoordinate2D?
    let front: CLLocationCoordinate2D?
    let center: CLLocationCoordinate2D?
    let back: CLLocationCoordinate2D?
    let frontMeters: Int?
    let centerMeters: Int?
    let backMeters: Int?
}

final class GolfWatchManager: NSObject, ObservableObject, CLLocationManagerDelegate, WCSessionDelegate {
    static let shared = GolfWatchManager()

    @Published var holeNumber: Int = 1 {
        didSet {
            guard oldValue != holeNumber else { return }
            applyHoleMeta(for: holeNumber)
            refreshDistancesForCurrentHole()
            syncPlayersScoresForCurrentHole()
        }
    }
    @Published var holePar: Int = 4
    @Published var strokeIndex: Int = 1
    @Published var courseName: String = ""
    @Published var frontMeters: Int? = nil
    @Published var centerMeters: Int? = nil
    @Published var backMeters: Int? = nil
    @Published var distanceSource: String = "none"

    @Published var teeCoordinate: CLLocationCoordinate2D? = nil
    @Published var frontCoordinate: CLLocationCoordinate2D? = nil
    @Published var centerCoordinate: CLLocationCoordinate2D? = nil
    @Published var backCoordinate: CLLocationCoordinate2D? = nil
    @Published var userLocationCoordinate: CLLocationCoordinate2D? = nil
    @Published var hazards: [HoleHazard] = []

    @Published var players: [WatchPlayerScore] = []
    @Published var selectedPlayerId: Int? = nil
    @Published var hasActiveRound: Bool = false
    @Published var profileName: String = ""
    @Published var profileAvatarUrl: String? = nil
    @Published var profileAvatarData: Data? = nil
    @Published var handicapIndex: Double? = nil

    @Published var voiceTranscript: String = ""
    @Published var voiceStatusMessage: String = ""

    private let locationManager = CLLocationManager()
    private let payloadQueue = DispatchQueue(label: "com.mygolf.watch.payload")
    private var holesByNumber: [Int: CachedHoleMeta] = [:]
    private var scoresByHole: [Int: [Int: Int?]] = [:]
    private var explicitScoredKeys: Set<String> = []
    private var lastRawPayload: [String: Any] = [:]

    private var localScoreEdits: [String: (score: Int?, timestamp: TimeInterval)] = [:]
    private var lastLocalHoleChangeAt: TimeInterval = 0
    private let localScoreGraceSeconds: TimeInterval = 30.0
    private let localHoleGraceSeconds: TimeInterval = 5.0

    private var lastAppliedTimestamp: Double = 0
    private var lastAppliedSeq: Int = 0
    private var pendingHoleWorkItem: DispatchWorkItem?
    private var lastSentScoreByKey: [String: Int] = [:]
    private var lastLoggedDistanceSummary: String = ""
    private var lastFetchedAvatarUrl: String = ""
    private var lastRequestAt: TimeInterval = 0

    private let maxMeters = 50000
    private let lastPayloadKey = "mgd_watch_last_payload_v3"
    private let lastScoresByHoleKey = "mgd_watch_scores_by_hole_v3"
    private let lastExplicitScoredKeysKey = "mgd_watch_explicit_scored_keys_v3"
    private let lastHoleKey = "mgd_watch_last_hole"
    private let lastAvatarUrlKey = "mgd_watch_last_avatar_url"
    private let lastProfileNameKey = "mgd_watch_last_profile_name"
    private let lastHandicapIndexKey = "mgd_watch_last_handicap_index"

    private var avatarCacheFileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("mgd_profile_avatar.img")
    }

    private override init() {
        super.init()
        UserDefaults.standard.removeObject(forKey: "mgd_watch_last_payload")
        UserDefaults.standard.removeObject(forKey: "mgd_watch_scores_by_hole")
        UserDefaults.standard.removeObject(forKey: "mgd_watch_explicit_scored_keys")

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = 2

        let savedHole = UserDefaults.standard.integer(forKey: lastHoleKey)
        if (1...18).contains(savedHole) {
            holeNumber = savedHole
        }

        if let savedKeys = UserDefaults.standard.stringArray(forKey: lastExplicitScoredKeysKey) {
            explicitScoredKeys = Set(savedKeys)
        }
        if let savedScores = UserDefaults.standard.dictionary(forKey: lastScoresByHoleKey) as? [String: [String: Int]] {
            for (hStr, pMap) in savedScores {
                guard let hNum = Int(hStr), (1...18).contains(hNum) else { continue }
                var inner: [Int: Int?] = [:]
                for (pStr, val) in pMap {
                    guard let pid = Int(pStr), (1...18).contains(val) else { continue }
                    let key = "\(hNum)-\(pid)"
                    if explicitScoredKeys.contains(key) {
                        inner[pid] = val
                    }
                }
                if !inner.isEmpty {
                    scoresByHole[hNum] = inner
                }
            }
        }

        if let cachedName = UserDefaults.standard.string(forKey: lastProfileNameKey), !cachedName.isEmpty {
            profileName = cachedName
        }
        if UserDefaults.standard.object(forKey: lastHandicapIndexKey) != nil {
            handicapIndex = UserDefaults.standard.double(forKey: lastHandicapIndexKey)
        }
        if let cachedUrl = UserDefaults.standard.string(forKey: lastAvatarUrlKey), !cachedUrl.isEmpty {
            profileAvatarUrl = cachedUrl
        }
        if let fileURL = avatarCacheFileURL, let data = try? Data(contentsOf: fileURL), !data.isEmpty {
            profileAvatarData = data
        }

        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }

        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()

        if let saved = UserDefaults.standard.dictionary(forKey: lastPayloadKey), !saved.isEmpty {
            if let pName = Self.extractPreferredName(from: saved), !pName.isEmpty {
                profileName = pName
                UserDefaults.standard.set(pName, forKey: lastProfileNameKey)
            }
            if let hi = Self.extractHandicapIndex(from: saved) {
                handicapIndex = hi
                UserDefaults.standard.set(hi, forKey: lastHandicapIndexKey)
            }
            if let avatar = Self.extractAvatarUrl(from: saved), !avatar.isEmpty {
                profileAvatarUrl = avatar
                fetchAvatarIfNeeded(urlString: avatar)
            }
            var profileOnly: [String: Any] = [:]
            if !profileName.isEmpty { profileOnly["preferredName"] = profileName }
            if let hi = handicapIndex { profileOnly["handicapIndex"] = hi }
            if let avatar = profileAvatarUrl, !avatar.isEmpty { profileOnly["profileAvatarUrl"] = avatar }
            profileOnly["hasActiveRound"] = false
            lastRawPayload = profileOnly
            UserDefaults.standard.set(profileOnly, forKey: lastPayloadKey)
        }
        hasActiveRound = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleForeground),
            name: WKExtension.applicationDidBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleForeground() {
        requestLatestState()
        startLocationUpdates()
    }

    private func persistScoresCache() {
        var encoded: [String: [String: Int]] = [:]
        for (hNum, pMap) in scoresByHole {
            var inner: [String: Int] = [:]
            for (pid, val) in pMap {
                let key = "\(hNum)-\(pid)"
                if explicitScoredKeys.contains(key), let score = val, (1...18).contains(score) {
                    inner[String(pid)] = score
                }
            }
            if !inner.isEmpty {
                encoded[String(hNum)] = inner
            }
        }
        UserDefaults.standard.set(encoded, forKey: lastScoresByHoleKey)
        UserDefaults.standard.set(Array(explicitScoredKeys), forKey: lastExplicitScoredKeysKey)
    }

    func clearActiveRound() {
        hasActiveRound = false
        players = []
        selectedPlayerId = nil
        scoresByHole = [:]
        explicitScoredKeys.removeAll()
        localScoreEdits.removeAll()
        lastSentScoreByKey.removeAll()
        hazards = []
        holesByNumber = [:]
        teeCoordinate = nil
        frontCoordinate = nil
        centerCoordinate = nil
        backCoordinate = nil
        frontMeters = nil
        centerMeters = nil
        backMeters = nil
        distanceSource = "none"
        courseName = ""
        lastAppliedTimestamp = 0
        lastAppliedSeq = 0

        UserDefaults.standard.removeObject(forKey: lastScoresByHoleKey)
        UserDefaults.standard.removeObject(forKey: lastExplicitScoredKeysKey)

        var profileOnly: [String: Any] = [:]
        if !profileName.isEmpty { profileOnly["preferredName"] = profileName }
        if let hi = handicapIndex { profileOnly["handicapIndex"] = hi }
        if let avatar = profileAvatarUrl, !avatar.isEmpty { profileOnly["profileAvatarUrl"] = avatar }
        profileOnly["hasActiveRound"] = false
        lastRawPayload = profileOnly
        UserDefaults.standard.set(profileOnly, forKey: lastPayloadKey)
    }

    private func applyProfileInfo(from payload: [String: Any]) {
        if let pName = Self.extractPreferredName(from: payload), !pName.isEmpty {
            self.profileName = pName
            UserDefaults.standard.set(pName, forKey: lastProfileNameKey)
        }

        if let hi = Self.extractHandicapIndex(from: payload) {
            self.handicapIndex = hi
            UserDefaults.standard.set(hi, forKey: lastHandicapIndexKey)
        }

        if let avatarData = Self.extractAvatarData(from: payload), !avatarData.isEmpty {
            self.profileAvatarData = avatarData
            if let fileURL = avatarCacheFileURL {
                try? avatarData.write(to: fileURL, options: .atomic)
            }
        }

        if let avatarUrl = Self.extractAvatarUrl(from: payload), !avatarUrl.isEmpty {
            self.profileAvatarUrl = avatarUrl
            UserDefaults.standard.set(avatarUrl, forKey: lastAvatarUrlKey)
            fetchAvatarIfNeeded(urlString: avatarUrl)
        }
    }

    private func fetchAvatarIfNeeded(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if trimmed.hasPrefix("data:image"),
           let commaIdx = trimmed.firstIndex(of: ","),
           let data = Data(base64Encoded: String(trimmed[trimmed.index(after: commaIdx)...])) {
            DispatchQueue.main.async {
                self.profileAvatarData = data
                if let fileURL = self.avatarCacheFileURL {
                    try? data.write(to: fileURL, options: .atomic)
                }
            }
            return
        }

        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? trimmed
        guard let url = URL(string: encoded),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return }

        if trimmed == lastFetchedAvatarUrl && profileAvatarData != nil {
            return
        }
        lastFetchedAvatarUrl = trimmed

        URLSession.shared.dataTask(with: url) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                print("[WC-Watch] avatar fetch error: \(error.localizedDescription)")
                return
            }
            guard let data, !data.isEmpty else { return }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                print("[WC-Watch] avatar HTTP \(http.statusCode) for \(url.absoluteString)")
                return
            }
            if let fileURL = self.avatarCacheFileURL {
                try? data.write(to: fileURL, options: .atomic)
            }
            DispatchQueue.main.async {
                self.profileAvatarData = data
            }
        }.resume()
    }

    private static func extractPreferredName(from dict: [String: Any]) -> String? {
        let preferredKeys = [
            "preferredName", "preferred_name",
            "displayName", "display_name",
            "nickname", "nick_name", "shortName", "short_name"
        ]
        for key in preferredKeys {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        for nestedKey in ["profile", "user", "member", "selfPlayer", "currentUser"] {
            if let nested = dict[nestedKey] as? [String: Any],
               let s = extractPreferredName(from: nested) {
                return s
            }
        }
        if let rawPlayers = dict["players"] as? [[String: Any]],
           let selfDict = rawPlayers.first(where: { ($0["isSelf"] as? Bool) == true }),
           let s = extractPreferredName(from: selfDict) {
            return s
        }

        let fallbackKeys = [
            "profileName", "userName", "user_name",
            "memberName", "member_name", "fullName", "full_name", "name"
        ]
        for key in fallbackKeys {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        for nestedKey in ["profile", "user", "member", "selfPlayer", "currentUser"] {
            if let nested = dict[nestedKey] as? [String: Any],
               let s = extractFallbackName(from: nested) {
                return s
            }
        }
        return nil
    }

    private static func extractFallbackName(from dict: [String: Any]) -> String? {
        let keys = ["profileName", "userName", "user_name", "memberName", "member_name", "fullName", "full_name", "name"]
        for key in keys {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func extractAvatarUrl(from dict: [String: Any]) -> String? {
        let directKeys = [
            "profileAvatarUrl", "profile_avatar_url",
            "avatarUrl", "avatar_url", "avatar",
            "photoUrl", "photo_url", "photo",
            "profileImageUrl", "profile_image_url", "profile_image",
            "imageUrl", "image_url", "image",
            "picture", "pictureUrl", "picture_url"
        ]
        for key in directKeys {
            if let s = dict[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s
            }
        }
        for nestedKey in ["profile", "user", "member", "selfPlayer", "currentUser"] {
            if let nested = dict[nestedKey] as? [String: Any],
               let s = extractAvatarUrl(from: nested) {
                return s
            }
        }
        if let rawPlayers = dict["players"] as? [[String: Any]] {
            if let selfDict = rawPlayers.first(where: { ($0["isSelf"] as? Bool) == true }),
               let s = extractAvatarUrl(from: selfDict) {
                return s
            }
        }
        return nil
    }

    private static func extractAvatarData(from dict: [String: Any]) -> Data? {
        for key in ["profileAvatarData", "avatarData", "photoData", "imageData"] {
            if let d = dict[key] as? Data, !d.isEmpty { return d }
            if let b64 = dict[key] as? String, let d = Data(base64Encoded: b64), !d.isEmpty { return d }
        }
        for nestedKey in ["profile", "user", "member", "selfPlayer", "currentUser"] {
            if let nested = dict[nestedKey] as? [String: Any], let d = extractAvatarData(from: nested) {
                return d
            }
        }
        return nil
    }

    private static func extractHandicapIndex(from dict: [String: Any]) -> Double? {
        let keys = ["handicapIndex", "handicap_index", "handicap", "hi", "officialHandicap"]
        for key in keys {
            if let d = dict[key] as? Double, d.isFinite { return d }
            if let i = dict[key] as? Int { return Double(i) }
            if let n = dict[key] as? NSNumber, n.doubleValue.isFinite { return n.doubleValue }
            if let s = dict[key] as? String,
               let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
               d.isFinite {
                return d
            }
        }
        for nestedKey in ["profile", "user", "member", "selfPlayer", "currentUser"] {
            if let nested = dict[nestedKey] as? [String: Any],
               let d = extractHandicapIndex(from: nested) {
                return d
            }
        }
        if let rawPlayers = dict["players"] as? [[String: Any]],
           let selfDict = rawPlayers.first(where: { ($0["isSelf"] as? Bool) == true }),
           let d = extractHandicapIndex(from: selfDict) {
            return d
        }
        return nil
    }

    var selectedPlayer: WatchPlayerScore? {
        if let id = selectedPlayerId, let match = players.first(where: { $0.id == id }) {
            return match
        }
        return players.first(where: { $0.isSelf }) ?? players.first
    }

    var recommendedClub: (name: String, meters: Int) {
        let distance = centerMeters ?? frontMeters ?? backMeters ?? 0
        guard distance > 0 else { return ("--", 0) }
        switch distance {
        case 1...55: return ("Wedge", distance)
        case 56...85: return ("SW", distance)
        case 86...115: return ("PW", distance)
        case 116...142: return ("9 Iron", distance)
        case 143...160: return ("7 Iron", distance)
        case 161...178: return ("6 Iron", distance)
        case 179...200: return ("5 Iron", distance)
        case 201...228: return ("3 Hybrid", distance)
        case 229...260: return ("Driver", distance)
        default: return ("Driver", distance)
        }
    }

    func hasExplicitScore(hole: Int, playerId: Int) -> Bool {
        explicitScoredKeys.contains("\(hole)-\(playerId)")
    }

    func startLocationUpdates() {
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
    }

    func requestLatestState() {
        let now = Date().timeIntervalSince1970
        guard now - lastRequestAt > 3 else { return }
        lastRequestAt = now

        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        if !session.receivedApplicationContext.isEmpty {
            applyIncomingPayload(session.receivedApplicationContext)
        } else if !lastRawPayload.isEmpty {
            applyIncomingPayload(lastRawPayload)
        }

        if session.isReachable {
            session.sendMessage(["type": "requestRoundState"], replyHandler: { [weak self] reply in
                if !reply.isEmpty { self?.applyIncomingPayload(reply) }
            }, errorHandler: { _ in
                session.transferUserInfo(["type": "requestRoundState"])
            })
        } else if session.receivedApplicationContext.isEmpty {
            print("[WC-Watch] TX requestRoundState via transferUserInfo (no applicationContext yet)")
            session.transferUserInfo(["type": "requestRoundState"])
        }
    }

    func stepHole(by delta: Int) {
        let next = min(max(holeNumber + delta, 1), 18)
        guard next != holeNumber else { return }

        let now = Date().timeIntervalSince1970
        lastLocalHoleChangeAt = now
        UserDefaults.standard.set(next, forKey: lastHoleKey)
        holeNumber = next

        pendingHoleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let payload: [String: Any] = [
                "type": "holeChanged",
                "hole": next,
                "timestamp": Date().timeIntervalSince1970
            ]
            self.sendWatchPayload(payload, label: "holeChanged hole=\(next)") { [weak self] reply in
                guard let self else { return }
                let replyHole = Self.intValue(reply, keys: ["hole", "holeNumber", "hole_number"])
                if replyHole == nil || replyHole == self.holeNumber {
                    self.applyIncomingPayload(reply)
                }
            }
        }
        pendingHoleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func normalizedScore(_ raw: Int?) -> Int? {
        guard let raw, (1...18).contains(raw) else { return nil }
        return raw
    }

    private func syncPlayersScoresForCurrentHole() {
        guard !players.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let holeMap = scoresByHole[holeNumber] ?? [:]

        for idx in players.indices {
            let pid = players[idx].id
            let key = "\(holeNumber)-\(pid)"
            if let localEdit = localScoreEdits[key], (now - localEdit.timestamp) < localScoreGraceSeconds {
                let cleaned = normalizedScore(localEdit.score)
                players[idx].score = cleaned
                if cleaned != nil { explicitScoredKeys.insert(key) }
            } else if explicitScoredKeys.contains(key),
                      let stored = holeMap[pid] ?? nil,
                      let cleaned = normalizedScore(stored) {
                players[idx].score = cleaned
            } else {
                players[idx].score = nil
            }
        }
    }

    func previewScore(for playerId: Int, score: Int?) {
        guard let index = players.firstIndex(where: { $0.id == playerId }) else { return }
        let cleaned = normalizedScore(score)
        let key = "\(holeNumber)-\(playerId)"
        players[index].score = cleaned
        scoresByHole[holeNumber, default: [:]][playerId] = cleaned
        if cleaned != nil {
            explicitScoredKeys.insert(key)
        } else {
            explicitScoredKeys.remove(key)
        }
        localScoreEdits[key] = (cleaned, Date().timeIntervalSince1970)
        persistScoresCache()
    }

    func commitScore(for playerId: Int, score: Int?, source: String = "manual") {
        guard let index = players.firstIndex(where: { $0.id == playerId }) else { return }
        let cleaned = normalizedScore(score)
        players[index].score = cleaned

        let hole = holeNumber
        let key = "\(hole)-\(playerId)"
        scoresByHole[hole, default: [:]][playerId] = cleaned
        if cleaned != nil {
            explicitScoredKeys.insert(key)
        } else {
            explicitScoredKeys.remove(key)
        }
        let now = Date().timeIntervalSince1970
        localScoreEdits[key] = (cleaned, now)
        persistScoresCache()

        guard let finalScore = cleaned else {
            lastSentScoreByKey.removeValue(forKey: key)
            voiceStatusMessage = "\(players[index].name): -"
            return
        }

        if lastSentScoreByKey[key] == finalScore {
            voiceStatusMessage = "\(players[index].name): \(finalScore)"
            return
        }

        sendScoreUpdate(hole: hole, playerId: playerId, score: finalScore, playerName: players[index].name, source: source)
        voiceStatusMessage = "\(players[index].name): \(finalScore) (\(source))"
    }

    func sendScoreUpdate(hole: Int, playerId: Int, score: Int, playerName: String? = nil, source: String = "manual") {
        let clampedScore = min(max(score, 1), 18)
        let key = "\(hole)-\(playerId)"
        let now = Date().timeIntervalSince1970

        scoresByHole[hole, default: [:]][playerId] = clampedScore
        explicitScoredKeys.insert(key)
        if let index = players.firstIndex(where: { $0.id == playerId }), hole == holeNumber {
            players[index].score = clampedScore
        }
        localScoreEdits[key] = (clampedScore, now)
        lastSentScoreByKey[key] = clampedScore
        persistScoresCache()

        let payload: [String: Any] = [
            "type": "scoreUpdate",
            "hole": hole,
            "playerId": playerId,
            "memberId": playerId,
            "score": clampedScore,
            "isScored": true,
            "playerName": playerName ?? "",
            "timestamp": now
        ]

        sendWatchPayload(payload, label: "scoreUpdate src=\(source) hole=\(hole) playerId=\(playerId) score=\(clampedScore)")
    }

    private static func sanitizeDict(_ dict: [String: Any]) -> [String: Any] {
        func clean(_ value: Any) -> Any? {
            if value is NSNull { return NSNull() }
            switch value {
            case let s as String: return s
            case let b as Bool: return b
            case let i as Int: return i
            case let i64 as Int64: return Int(i64)
            case let u as UInt: return Int(u)
            case let d as Double: return d.isFinite ? d : nil
            case let f as Float: return f.isFinite ? Double(f) : nil
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
                return n.doubleValue.isFinite ? n : nil
            case let m as [String: Any]:
                var out: [String: Any] = [:]
                out.reserveCapacity(m.count)
                for (k, v) in m {
                    if let cv = clean(v) { out[k] = cv }
                }
                return out
            case let a as [Any]:
                return a.compactMap { clean($0) }
            default:
                return nil
            }
        }
        return (clean(dict) as? [String: Any]) ?? [:]
    }

    private func sendWatchPayload(
        _ rawPayload: [String: Any],
        label: String,
        onReply: (([String: Any]) -> Void)? = nil
    ) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        let payload = Self.sanitizeDict(rawPayload)
        print("[WC-Watch] TX \(label) reachable=\(session.isReachable)")

        if session.isReachable {
            session.sendMessage(payload, replyHandler: { reply in
                if !reply.isEmpty { onReply?(reply) }
            }, errorHandler: { error in
                print("[WC-Watch] TX \(label) sendMessage error: \(error.localizedDescription) -> fallback transferUserInfo")
                session.transferUserInfo(payload)
            })
        } else {
            session.transferUserInfo(payload)
        }
    }

    func handleVoiceTranscript(_ text: String) {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else {
            voiceStatusMessage = "Didn't catch that"
            return
        }

        voiceTranscript = text

        var targetPlayer = selectedPlayer
        if let match = players.first(where: {
            lower.contains($0.name.lowercased()) || lower.contains(shortName($0.name).lowercased())
        }) {
            targetPlayer = match
            selectedPlayerId = match.id
        }

        guard let player = targetPlayer else {
            voiceStatusMessage = "No player selected"
            return
        }

        if let score = parseGolfScore(from: lower, par: holePar) {
            commitScore(for: player.id, score: score, source: "voice")
        } else {
            voiceStatusMessage = "Say a score (e.g. 5 or bogey)"
        }
    }

    private func parseGolfScore(from text: String, par: Int) -> Int? {
        let words: [String: Int] = [
            "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
            "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
            "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
            "fifteen": 15, "sixteen": 16
        ]

        if text.contains("hole in one") || text.contains("ace") { return 1 }
        if text.contains("condor") { return par - 3 }
        if text.contains("albatross") || text.contains("double eagle") { return par - 3 }
        if text.contains("eagle") { return par - 2 }
        if text.contains("birdie") { return par - 1 }
        if text.contains("double bogey") || text.contains("double-bogey") { return par + 2 }
        if text.contains("triple bogey") || text.contains("triple-bogey") { return par + 3 }
        if text.contains("bogey") { return par + 1 }
        if text.contains("par") && !text.contains("par 5") && !text.contains("par 4") && !text.contains("par 3") { return par }

        let digits = text.compactMap { $0.isNumber ? $0 : nil }
        if !digits.isEmpty {
            let numberString = String(digits.prefix(2))
            if let n = Int(numberString), (1...18).contains(n) { return n }
        }

        for (word, value) in words {
            if text.contains(word), (1...18).contains(value) {
                return value
            }
        }

        return nil
    }

    private func shortName(_ name: String) -> String {
        let parts = name.split(separator: " ")
        return parts.first.map(String.init) ?? name
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        userLocationCoordinate = latest.coordinate
        refreshDistancesForCurrentHole(location: latest)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("[WC-Watch] location error: \(error.localizedDescription)")
    }

    private func applyHolesSnapshot(_ rawHoles: [[String: Any]]) {
        for h in rawHoles {
            guard let num = Self.intValue(h, keys: ["hole_number", "holeNumber", "hole"]),
                  (1...18).contains(num) else { continue }
            let existing = self.holesByNumber[num]
            let par = Self.intValue(h, keys: ["par", "holePar"]) ?? existing?.par ?? 4
            let si = Self.intValue(h, keys: ["stroke_index", "strokeIndex", "si"]) ?? existing?.strokeIndex ?? 1
            let tee = Self.parseCoord(h, keys: ["tee", "tee_gps", "teeGPS", "teeCoordinate"]) ?? existing?.tee
            let front = Self.parseCoord(h, keys: ["front", "front_gps", "frontGPS", "frontCoordinate"]) ?? existing?.front
            let center = Self.parseCoord(h, keys: ["center", "center_gps", "centerGPS", "centerCoordinate"]) ?? existing?.center
            let back = Self.parseCoord(h, keys: ["back", "back_gps", "backGPS", "backCoordinate"]) ?? existing?.back

            let fm = Self.validMeters(Self.intValue(h, keys: ["frontMeters", "front_meters", "front"])) ?? existing?.frontMeters
            let cm = Self.validMeters(Self.intValue(h, keys: ["centerMeters", "center_meters", "center"])) ?? existing?.centerMeters
            let bm = Self.validMeters(Self.intValue(h, keys: ["backMeters", "back_meters", "back"]))

            self.holesByNumber[num] = CachedHoleMeta(
                holeNumber: num, par: par, strokeIndex: si,
                tee: tee, front: front, center: center, back: back,
                frontMeters: fm, centerMeters: cm, backMeters: bm
            )
        }
    }

    private func applyHoleMeta(for hole: Int) {
        guard let meta = holesByNumber[hole] else {
            teeCoordinate = nil
            frontCoordinate = nil
            centerCoordinate = nil
            backCoordinate = nil
            frontMeters = nil
            centerMeters = nil
            backMeters = nil
            distanceSource = "none"
            return
        }
        holePar = meta.par
        strokeIndex = meta.strokeIndex
        teeCoordinate = meta.tee
        frontCoordinate = meta.front
        centerCoordinate = meta.center
        backCoordinate = meta.back
        frontMeters = meta.frontMeters
        centerMeters = meta.centerMeters
        backMeters = meta.backMeters
        distanceSource = (meta.frontMeters != nil || meta.centerMeters != nil || meta.backMeters != nil)
            ? "phone-hole-cache"
            : "none"
    }

    private func refreshDistancesForCurrentHole(location: CLLocation? = nil) {
        let meta = holesByNumber[holeNumber]

        if let m = meta, (m.frontMeters != nil || m.centerMeters != nil || m.backMeters != nil) {
            frontMeters = m.frontMeters
            centerMeters = m.centerMeters
            backMeters = m.backMeters
            distanceSource = "phone-hole-cache"
            logDistanceIfChanged()
            return
        }

        let currentLoc: CLLocation? = location ?? locationManager.location ?? userLocationCoordinate.map {
            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
        }
        guard let currentLoc else {
            distanceSource = "none"
            logDistanceIfChanged()
            return
        }

        let fCoord = meta?.front ?? frontCoordinate
        let cCoord = meta?.center ?? centerCoordinate
        let bCoord = meta?.back ?? backCoordinate
        guard fCoord != nil || cCoord != nil || bCoord != nil else {
            distanceSource = "none"
            logDistanceIfChanged()
            return
        }

        frontMeters = meters(from: currentLoc, to: fCoord)
        centerMeters = meters(from: currentLoc, to: cCoord)
        backMeters = meters(from: currentLoc, to: bCoord)
        distanceSource = "watch-gps"
        logDistanceIfChanged()
    }

    private func logDistanceIfChanged() {
        let summary = "src=\(distanceSource) h=\(holeNumber) F=\(frontMeters ?? -1) C=\(centerMeters ?? -1) B=\(backMeters ?? -1)"
        guard summary != lastLoggedDistanceSummary else { return }
        lastLoggedDistanceSummary = summary
        print("[WC-Watch] \(summary)")
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated {
            requestLatestState()
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable {
            requestLatestState()
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        applyIncomingPayload(message)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        applyIncomingPayload(applicationContext)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        applyIncomingPayload(userInfo)
    }

    private static func isExplicitlyInactive(_ payload: [String: Any]) -> Bool {
        if let flag = (payload["hasActiveRound"] as? Bool) ?? (payload["activeRound"] as? Bool), !flag {
            return true
        }
        let type = ((payload["type"] as? String) ?? "").lowercased()
        if ["roundcancelled", "roundcanceled", "roundended", "clearround", "noactiveround"].contains(type) {
            return true
        }
        let status = ((payload["roundStatus"] as? String) ?? (payload["status"] as? String) ?? "").lowercased()
        if ["cancelled", "canceled", "ended", "completed", "inactive", "none"].contains(status) {
            return true
        }
        if let rawPlayers = payload["players"] as? [[String: Any]], rawPlayers.isEmpty,
           payload["roundId"] == nil && payload["activeRoundId"] == nil {
            return true
        }
        return false
    }

    private func applyIncomingPayload(_ payload: [String: Any]) {
        guard !payload.isEmpty else { return }

        payloadQueue.sync {
            if Self.isExplicitlyInactive(payload) {
                lastAppliedTimestamp = 0
                lastAppliedSeq = 0
                var profileOnly: [String: Any] = [:]
                if let pName = Self.extractPreferredName(from: payload) ?? (lastRawPayload["preferredName"] as? String),
                   !pName.isEmpty {
                    profileOnly["preferredName"] = pName
                }
                if let hi = Self.extractHandicapIndex(from: payload) ?? (lastRawPayload["handicapIndex"] as? Double) {
                    profileOnly["handicapIndex"] = hi
                }
                if let avatar = Self.extractAvatarUrl(from: payload) ?? (lastRawPayload["profileAvatarUrl"] as? String),
                   !avatar.isEmpty {
                    profileOnly["profileAvatarUrl"] = avatar
                }
                profileOnly["hasActiveRound"] = false
                lastRawPayload = profileOnly
                UserDefaults.standard.set(profileOnly, forKey: lastPayloadKey)

                DispatchQueue.main.async {
                    self.applyProfileInfo(from: payload)
                    self.clearActiveRound()
                }
                return
            }

            let incomingTimestamp = (payload["timestamp"] as? Double) ?? 0
            let incomingSeq = (payload["seq"] as? Int) ?? 0
            let incomingType = (payload["type"] as? String) ?? ""

            if incomingType == "roundState" {
                let isNewerTimestamp = incomingTimestamp > (lastAppliedTimestamp + 0.5)
                let isOlderSeqSameSession = incomingSeq > 0
                    && lastAppliedSeq > 0
                    && incomingSeq < lastAppliedSeq
                    && !isNewerTimestamp
                if isOlderSeqSameSession { return }

                if isNewerTimestamp || incomingSeq > lastAppliedSeq || incomingSeq == 1 {
                    lastAppliedSeq = incomingSeq
                }
                if incomingTimestamp > lastAppliedTimestamp {
                    lastAppliedTimestamp = incomingTimestamp
                }
            }

            var mergedPayload = lastRawPayload
            for (k, v) in payload {
                if k == "holes",
                   let existingHoles = lastRawPayload["holes"] as? [[String: Any]],
                   let incomingHoles = v as? [[String: Any]] {
                    var map: [Int: [String: Any]] = [:]
                    for h in existingHoles {
                        if let n = Self.intValue(h, keys: ["hole_number", "holeNumber", "hole"]) {
                            map[n] = h
                        }
                    }
                    for h in incomingHoles {
                        if let n = Self.intValue(h, keys: ["hole_number", "holeNumber", "hole"]) {
                            map[n] = (map[n] ?? [:]).merging(h) { _, new in new }
                        }
                    }
                    mergedPayload["holes"] = map.keys.sorted().compactMap { map[$0] }
                } else if k == "scoresByHole",
                          let incomingScores = v as? [String: [String: Any]] {
                    // Authoritative per-hole replacement. Do NOT merge stale player keys
                    // from lastRawPayload into the incoming hole map.
                    var mergedScores = (lastRawPayload["scoresByHole"] as? [String: [String: Any]]) ?? [:]
                    for (hKey, pMap) in incomingScores {
                        mergedScores[hKey] = pMap
                    }
                    mergedPayload["scoresByHole"] = mergedScores
                } else {
                    mergedPayload[k] = v
                }
            }

            let cleanMerged = Self.sanitizeDict(mergedPayload)
            lastRawPayload = cleanMerged
            UserDefaults.standard.set(cleanMerged, forKey: lastPayloadKey)

            DispatchQueue.main.async {
                self.applyPayloadToUI(payload, merged: cleanMerged)
            }
        }
    }

    private func applyPayloadToUI(_ payload: [String: Any], merged: [String: Any]) {
        let now = Date().timeIntervalSince1970
        let payloadTs = (payload["timestamp"] as? Double) ?? now

        self.applyProfileInfo(from: payload)

        if Self.isExplicitlyInactive(payload) {
            self.clearActiveRound()
            return
        }

        if let activeFlag = (payload["hasActiveRound"] as? Bool) ?? (payload["activeRound"] as? Bool) {
            self.hasActiveRound = activeFlag
            if !activeFlag {
                self.clearActiveRound()
                return
            }
        }

        if let rawHoles = merged["holes"] as? [[String: Any]] {
            self.applyHolesSnapshot(rawHoles)
        }

        let inLocalHoleGrace = (now - self.lastLocalHoleChangeAt) < self.localHoleGraceSeconds
        let incomingHole = Self.intValue(payload, keys: ["hole", "holeNumber", "hole_number"])

        if let hole = incomingHole, (1...18).contains(hole) {
            if !inLocalHoleGrace || hole == self.holeNumber {
                self.holeNumber = hole
                UserDefaults.standard.set(hole, forKey: lastHoleKey)
            }
        }

        let effectiveHole = self.holeNumber

        if let par = Self.intValue(payload, keys: ["par", "holePar"]), (3...6).contains(par) {
            self.holePar = par
        }
        if let si = Self.intValue(payload, keys: ["strokeIndex", "stroke_index", "si"]), (1...18).contains(si) {
            self.strokeIndex = si
        }
        if let name = payload["courseName"] as? String, !name.isEmpty {
            self.courseName = name
        }

        let teeCoord = Self.parseCoord(payload, keys: ["teeCoordinate", "tee", "teeGPS"])
        let frontCoord = Self.parseCoord(payload, keys: ["frontCoordinate", "front", "frontGPS"])
        let centerCoord = Self.parseCoord(payload, keys: ["centerCoordinate", "center", "centerGPS"])
        let backCoord = Self.parseCoord(payload, keys: ["backCoordinate", "back", "backGPS"])

        let fm = Self.validMeters(Self.intValue(payload, keys: ["frontMeters", "front_meters", "front"]))
        let cm = Self.validMeters(Self.intValue(payload, keys: ["centerMeters", "center_meters", "center"]))
        let bm = Self.validMeters(Self.intValue(payload, keys: ["backMeters", "back_meters", "back"]))

        let existing = self.holesByNumber[effectiveHole]
        if teeCoord != nil || frontCoord != nil || centerCoord != nil || backCoord != nil || fm != nil || cm != nil || bm != nil {
            self.holesByNumber[effectiveHole] = CachedHoleMeta(
                holeNumber: effectiveHole,
                par: self.holePar,
                strokeIndex: self.strokeIndex,
                tee: teeCoord ?? existing?.tee,
                front: frontCoord ?? existing?.front,
                center: centerCoord ?? existing?.center,
                back: backCoord ?? existing?.back,
                frontMeters: fm ?? existing?.frontMeters,
                centerMeters: cm ?? existing?.centerMeters,
                backMeters: bm ?? existing?.backMeters
            )
        }

        self.applyHoleMeta(for: effectiveHole)
        self.refreshDistancesForCurrentHole()

        if let rawHazards = payload["hazards"] as? [[String: Any]] {
            self.hazards = rawHazards.compactMap { h in
                guard let c = Self.coordFromDict(h) else { return nil }
                let kindStr = (h["kind"] as? String) ?? (h["type"] as? String) ?? "water"
                let kind: HoleHazard.Kind
                switch kindStr.lowercased() {
                case "bunker", "sand": kind = .bunker
                case "trees", "tree", "forest": kind = .trees
                default: kind = .water
                }
                let radius = (h["radiusMeters"] as? Double) ?? (h["radius"] as? Double) ?? 40
                return HoleHazard(kind: kind, coordinate: c, radiusMeters: radius)
            }
        }

        var scoresDirty = false
        if let rawScoresByHole = payload["scoresByHole"] as? [String: [String: Any]] {
            for (hKey, playerMap) in rawScoresByHole {
                guard let hNum = Int(hKey), (1...18).contains(hNum) else { continue }
                for (pKey, val) in playerMap {
                    guard let pid = Int(pKey) else { continue }
                    let key = "\(hNum)-\(pid)"
                    if let localEdit = self.localScoreEdits[key], (now - localEdit.timestamp) < self.localScoreGraceSeconds {
                        continue
                    }

                    if val is NSNull {
                        self.scoresByHole[hNum, default: [:]][pid] = nil
                        self.explicitScoredKeys.remove(key)
                        scoresDirty = true
                        continue
                    }

                    if let parsedScore = normalizedScore(val as? Int ?? (val as? NSNumber)?.intValue) {
                        self.scoresByHole[hNum, default: [:]][pid] = parsedScore
                        // NOTE: Do NOT insert into explicitScoredKeys here.
                        // Explicit scoring is driven solely by players[].isScored.
                        scoresDirty = true
                    } else {
                        self.scoresByHole[hNum, default: [:]][pid] = nil
                        self.explicitScoredKeys.remove(key)
                        scoresDirty = true
                    }
                }
            }
        }

        if let rawPlayers = payload["players"] as? [[String: Any]], !rawPlayers.isEmpty {
            let parsed: [WatchPlayerScore] = Array(rawPlayers.prefix(4)).enumerated().map { idx, dict in
                let id = Self.intValue(dict, keys: ["id", "memberId", "member_id"]) ?? idx
                let name = Self.extractPreferredName(from: dict) ?? (dict["name"] as? String) ?? "Player \(idx + 1)"
                let rawScore = Self.intValue(dict, keys: ["score", "strokes"])
                let normalizedIncoming = self.normalizedScore(rawScore)
                let key = "\(effectiveHole)-\(id)"

                let explicitFlag = (dict["isScored"] as? Bool)
                    ?? (dict["hasScore"] as? Bool)
                    ?? (dict["scored"] as? Bool)

                let incomingScore: Int?
                if explicitFlag == false {
                    incomingScore = nil
                    self.explicitScoredKeys.remove(key)
                    self.scoresByHole[effectiveHole, default: [:]][id] = nil
                    scoresDirty = true
                } else if explicitFlag == true, let normalizedIncoming {
                    incomingScore = normalizedIncoming
                    self.explicitScoredKeys.insert(key)
                    self.scoresByHole[effectiveHole, default: [:]][id] = normalizedIncoming
                    scoresDirty = true
                } else {
                    // explicitFlag == nil OR explicitFlag == true with nil score:
                    // treat as unscored. Never inherit a stale cached value.
                    incomingScore = nil
                    self.explicitScoredKeys.remove(key)
                    self.scoresByHole[effectiveHole, default: [:]][id] = nil
                    scoresDirty = true
                }

                var resolvedScore: Int? = incomingScore
                if let localEdit = self.localScoreEdits[key] {
                    if (now - localEdit.timestamp) < self.localScoreGraceSeconds {
                        resolvedScore = self.normalizedScore(localEdit.score)
                    } else if payloadTs > localEdit.timestamp {
                        self.localScoreEdits.removeValue(forKey: key)
                    }
                }
                let isSelf = (dict["isSelf"] as? Bool) ?? false
                return WatchPlayerScore(id: id, name: name, score: resolvedScore, isSelf: isSelf)
            }
            self.players = parsed
            self.hasActiveRound = true
            if self.profileName.isEmpty, let selfPlayer = parsed.first(where: { $0.isSelf }) {
                self.profileName = selfPlayer.name
                UserDefaults.standard.set(selfPlayer.name, forKey: lastProfileNameKey)
            }
            if self.selectedPlayerId == nil || !parsed.contains(where: { $0.id == self.selectedPlayerId }) {
                self.selectedPlayerId = parsed.first(where: { $0.isSelf })?.id ?? parsed[0].id
            }
        } else {
            self.syncPlayersScoresForCurrentHole()
        }

        if scoresDirty {
            self.persistScoresCache()
        }
    }

    private func meters(from current: CLLocation, to target: CLLocationCoordinate2D?) -> Int? {
        guard let target else { return nil }
        let targetLocation = CLLocation(latitude: target.latitude, longitude: target.longitude)
        let m = Int(current.distance(from: targetLocation).rounded())
        guard m > 0, m < maxMeters else { return nil }
        return m
    }

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let v = dict[key] as? Int { return v }
            if let n = dict[key] as? NSNumber { return n.intValue }
            if let s = dict[key] as? String, let v = Int(s) { return v }
        }
        return nil
    }

    private static func parseCoord(_ payload: [String: Any], keys: [String]) -> CLLocationCoordinate2D? {
        for key in keys {
            if let d = payload[key] as? [String: Any], let c = coordFromDict(d) {
                return c
            }
        }
        return nil
    }

    private static func coordFromDict(_ d: [String: Any]) -> CLLocationCoordinate2D? {
        let lat = (d["lat"] as? Double) ?? (d["latitude"] as? Double) ?? (d["lat"] as? NSNumber)?.doubleValue
        let lng = (d["lng"] as? Double) ?? (d["lon"] as? Double) ?? (d["longitude"] as? Double) ?? (d["lng"] as? NSNumber)?.doubleValue
        if let lat, let lng, (-90...90).contains(lat), (-180...180).contains(lng), !(lat == 0 && lng == 0) {
            return CLLocationCoordinate2D(latitude: lat, longitude: lng)
        }
        return nil
    }

    private static func validMeters(_ value: Int?) -> Int? {
        guard let value, value > 0, value < 50000 else { return nil }
        return value
    }
}
