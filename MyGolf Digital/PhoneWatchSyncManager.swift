//
//  PhoneWatchSyncManager.swift
//  MyGolf Digital
//

import Foundation
import WatchConnectivity
import CoreLocation
import UIKit

extension Notification.Name {
    static let myGolfWatchScoreUpdated = Notification.Name("myGolfWatchScoreUpdated")
}

struct WatchRoundPlayerPayload: Codable {
    let id: Int
    let name: String
    let score: Int?
    let isSelf: Bool
    let isScored: Bool?

    init(id: Int, name: String, score: Int?, isSelf: Bool, isScored: Bool? = nil) {
        self.id = id
        self.name = name
        self.score = score
        self.isSelf = isSelf
        self.isScored = isScored
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = ["id": id, "name": name, "isSelf": isSelf]
        let scored = isScored ?? (score != nil && (1...18).contains(score!))
        dict["isScored"] = scored
        if scored, let score, (1...18).contains(score) {
            dict["score"] = score
        }
        return dict
    }
}

struct WatchHazardPayload {
    let kind: String
    let coordinate: CLLocationCoordinate2D
    let radiusMeters: Double

    var dictionary: [String: Any] {
        [
            "kind": kind,
            "lat": coordinate.latitude,
            "lng": coordinate.longitude,
            "radiusMeters": radiusMeters
        ]
    }
}

final class PhoneWatchSyncManager: NSObject, WCSessionDelegate {
    static let shared = PhoneWatchSyncManager()

    var onWatchScoreUpdate: ((_ hole: Int, _ playerId: Int?, _ score: Int) -> Void)?
    var onWatchHoleChanged: ((_ hole: Int) -> Void)?

    private let syncQueue = DispatchQueue(label: "com.mygolf.phone.watchsync")
    private var pendingRoundPayload: [String: Any]?
    private var cachedHolesSnapshot: [[String: Any]] = []
    private var scoresByHoleCache: [String: [String: Int]] = [:]
    private var outgoingSeq: Int = 0
    private var lastFingerprint: String = ""
    private var lastContextSentAt: TimeInterval = 0
    private var lastMessageSentAt: TimeInterval = 0
    private var watchAppNotInstalledBackoffUntil: TimeInterval = 0
    private var lastLoggedWatchState: String = ""

    // Bumped to v3 to ignore any poisoned v2 cache from previous builds.
    private static let scoresCacheKey = "mgd_phone_watch_scores_by_hole_v3"
    private static let legacyScoresCacheKey = "mgd_phone_watch_scores_by_hole"
    private static let obsoleteScoresCacheKeyV2 = "mgd_phone_watch_scores_by_hole_v2"

    // Cached member profile for idle screen & active rounds
    private var cachedPreferredName: String = UserDefaults.standard.string(forKey: "mgd_watch_profile_name") ?? ""
    private var cachedAvatarUrl: String? = UserDefaults.standard.string(forKey: "mgd_watch_profile_avatar_url")
    private var cachedAvatarData: Data?
    private var cachedHandicapIndex: Double? = {
        guard UserDefaults.standard.object(forKey: "mgd_watch_handicap_index") != nil else { return nil }
        return UserDefaults.standard.double(forKey: "mgd_watch_handicap_index")
    }()

    private override init() {
        super.init()
        UserDefaults.standard.removeObject(forKey: Self.legacyScoresCacheKey)
        UserDefaults.standard.removeObject(forKey: Self.obsoleteScoresCacheKeyV2)
        if let savedScores = UserDefaults.standard.dictionary(forKey: Self.scoresCacheKey) as? [String: [String: Int]] {
            scoresByHoleCache = savedScores
        }
        if let fileURL = Self.avatarCacheURL, let data = try? Data(contentsOf: fileURL), !data.isEmpty {
            cachedAvatarData = data
        }
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
    }

    private static var avatarCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("mgd_phone_watch_avatar.jpg")
    }

    // MARK: - WatchConnectivity Property-List Sanitizer
    static func sanitize(_ value: Any) -> Any? {
        if value is NSNull { return nil }

        switch value {
        case let s as String:
            return s
        case let b as Bool:
            return b
        case let i as Int:
            return i
        case let i64 as Int64:
            return Int(i64)
        case let u as UInt:
            return Int(u)
        case let d as Double:
            return d.isFinite ? d : nil
        case let f as Float:
            return f.isFinite ? Double(f) : nil
        case let data as Data:
            return data
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            let dv = n.doubleValue
            return dv.isFinite ? n : nil
        case let dict as [String: Any]:
            var clean: [String: Any] = [:]
            clean.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let sv = sanitize(v) {
                    clean[k] = sv
                }
            }
            return clean
        case let arr as [Any]:
            return arr.compactMap { sanitize($0) }
        default:
            return nil
        }
    }

    static func sanitizeDict(_ dict: [String: Any]) -> [String: Any] {
        (sanitize(dict) as? [String: Any]) ?? [:]
    }

    // MARK: - Watch State & Backoff Helpers
    private func canAttemptWatchDelivery(session: WCSession, now: TimeInterval) -> Bool {
        guard session.activationState == .activated else { return false }
        guard session.isPaired else { return false }
        guard now >= watchAppNotInstalledBackoffUntil else { return false }
        return true
    }

    private func logWatchStateIfChanged(session: WCSession, context: String) {
        let state = "paired=\(session.isPaired) installed=\(session.isWatchAppInstalled) reachable=\(session.isReachable) activation=\(session.activationState.rawValue)"
        if state != lastLoggedWatchState {
            lastLoggedWatchState = state
            Diagnostics.shared.log("[WC-iPhone] \(context): \(state)")
        }
    }

    // MARK: - Member Profile Sync
    func updateProfile(
        preferredName: String?,
        avatarUrl: String? = nil,
        avatarImage: UIImage? = nil,
        avatarData: Data? = nil,
        handicapIndex: Double? = nil,
        pushImmediately: Bool = true
    ) {
        syncQueue.async {
            if let name = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                self.cachedPreferredName = name
                UserDefaults.standard.set(name, forKey: "mgd_watch_profile_name")
            }

            if let hi = handicapIndex, hi.isFinite {
                self.cachedHandicapIndex = hi
                UserDefaults.standard.set(hi, forKey: "mgd_watch_handicap_index")
            }

            if let url = avatarUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                self.cachedAvatarUrl = url
                UserDefaults.standard.set(url, forKey: "mgd_watch_profile_avatar_url")
            }

            if let image = avatarImage,
               let jpeg = Self.downsizedJPEG(from: image, maxDimension: 180, quality: 0.72),
               jpeg.count <= 90_000 {
                self.cachedAvatarData = jpeg
                if let fileURL = Self.avatarCacheURL { try? jpeg.write(to: fileURL, options: .atomic) }
            } else if let raw = avatarData, !raw.isEmpty {
                let finalData: Data
                if let img = UIImage(data: raw),
                   let jpeg = Self.downsizedJPEG(from: img, maxDimension: 180, quality: 0.72) {
                    finalData = jpeg
                } else {
                    finalData = raw
                }
                if finalData.count <= 90_000 {
                    self.cachedAvatarData = finalData
                    if let fileURL = Self.avatarCacheURL { try? finalData.write(to: fileURL, options: .atomic) }
                }
            }

            if pushImmediately {
                let session = WCSession.default
                guard WCSession.isSupported(), session.activationState == .activated else { return }
                let now = Date().timeIntervalSince1970
                var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
                self.attachProfileLocked(to: &payload)
                if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                    payload["scoresByHole"] = self.scoresByHoleCache
                }
                payload["timestamp"] = now
                let clean = Self.sanitizeDict(payload)
                self.pendingRoundPayload = clean
                self.deliverRoundPayloadLocked(clean, using: session, forceContext: true, now: now)
            }
        }
    }

    func forceContextPush() {
        syncQueue.async {
            guard WCSession.isSupported() else { return }
            let session = WCSession.default
            guard session.activationState == .activated else { return }
            let now = Date().timeIntervalSince1970
            var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
            if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                payload["scoresByHole"] = self.scoresByHoleCache
            }
            self.deliverRoundPayloadLocked(payload, using: session, forceContext: true, now: now)
        }
    }

    // MARK: - Clear / Cancel Active Round
    func clearActiveRound() {
        UserDefaults.standard.removeObject(forKey: "mgd_watch_last_game_id")
        UserDefaults.standard.removeObject(forKey: "mgd_watch_last_pairing_id")
        UserDefaults.standard.removeObject(forKey: Self.scoresCacheKey)
        UserDefaults.standard.removeObject(forKey: Self.legacyScoresCacheKey)
        UserDefaults.standard.removeObject(forKey: Self.obsoleteScoresCacheKeyV2)

        syncQueue.async {
            let now = Date().timeIntervalSince1970
            self.cachedHolesSnapshot = []
            self.scoresByHoleCache = [:]
            self.lastFingerprint = ""
            self.outgoingSeq += 1

            let inactive = self.makeInactivePayloadLocked(now: now)
            self.pendingRoundPayload = inactive

            guard WCSession.isSupported() else { return }
            let session = WCSession.default
            guard session.activationState == .activated else { return }
            self.deliverRoundPayloadLocked(inactive, using: session, forceContext: true, now: now)
        }
    }

    private func makeInactivePayloadLocked(now: TimeInterval) -> [String: Any] {
        var payload: [String: Any] = [
            "type": "roundState",
            "hasActiveRound": false,
            "activeRound": false,
            "players": [],
            "timestamp": now
        ]
        attachProfileLocked(to: &payload)
        return Self.sanitizeDict(payload)
    }

    private func attachProfileLocked(to payload: inout [String: Any]) {
        if !cachedPreferredName.isEmpty {
            payload["preferredName"] = cachedPreferredName
            payload["profileName"] = cachedPreferredName
        }
        if let hi = cachedHandicapIndex, hi.isFinite {
            payload["handicapIndex"] = hi
            payload["handicap_index"] = hi
        }
        if let url = cachedAvatarUrl, !url.isEmpty {
            payload["profileAvatarUrl"] = url
        }
        if let data = cachedAvatarData, !data.isEmpty, data.count <= 90_000 {
            payload["profileAvatarData"] = data
        }
    }

    private static func downsizedJPEG(from image: UIImage, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(maxDimension / max(size.width, size.height), 1.0)
        let targetSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: quality)
    }

    func sendRoundState(
        courseName: String,
        holeNumber: Int,
        holePar: Int = 4,
        strokeIndex: Int = 1,
        score: Int? = nil,
        frontMeters: Int?,
        centerMeters: Int?,
        backMeters: Int?,
        players: [WatchRoundPlayerPayload] = [],
        scoresByHole: [Int: [Int: Int]]? = nil,
        teeCoordinate: CLLocationCoordinate2D? = nil,
        frontCoordinate: CLLocationCoordinate2D? = nil,
        centerCoordinate: CLLocationCoordinate2D? = nil,
        backCoordinate: CLLocationCoordinate2D? = nil,
        fairwayPath: [CLLocationCoordinate2D] = [],
        hazards: [WatchHazardPayload] = [],
        gameId: Int? = nil,
        pairingId: Int? = nil,
        holesSnapshot: [[String: Any]]? = nil
    ) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default

        let f = validatedMeters(frontMeters)
        let c = validatedMeters(centerMeters)
        let b = validatedMeters(backMeters)

        if let gameId, gameId > 0 {
            UserDefaults.standard.set(gameId, forKey: "mgd_watch_last_game_id")
        }
        if let pairingId, pairingId > 0 {
            UserDefaults.standard.set(pairingId, forKey: "mgd_watch_last_pairing_id")
        }

        let playersSig = players
            .map { "\($0.id):\($0.score.map(String.init) ?? ""):\($0.isScored == true ? 1 : 0):\($0.isSelf ? 1 : 0)" }
            .joined(separator: ",")
        let scoresSig = (scoresByHole ?? [:])
            .sorted { $0.key < $1.key }
            .map { h, map in
                let entries = map.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
                return "\(h):[\(entries)]"
            }
            .joined(separator: ",")
        let coordsSig = [
            teeCoordinate.map { "\(round($0.latitude * 1e5)),\(round($0.longitude * 1e5))" } ?? "",
            frontCoordinate.map { "\(round($0.latitude * 1e5)),\(round($0.longitude * 1e5))" } ?? "",
            centerCoordinate.map { "\(round($0.latitude * 1e5)),\(round($0.longitude * 1e5))" } ?? "",
            backCoordinate.map { "\(round($0.latitude * 1e5)),\(round($0.longitude * 1e5))" } ?? ""
        ].joined(separator: "|")
        let fingerprint = "\(gameId ?? -1)|\(pairingId ?? -1)|\(courseName)|\(holeNumber)|\(holePar)|\(strokeIndex)|\(score ?? -1)|\(f ?? -1)|\(c ?? -1)|\(b ?? -1)|\(playersSig)|\(scoresSig)|\(coordsSig)"

        syncQueue.async {
            let now = Date().timeIntervalSince1970
            let isDuplicate = (fingerprint == self.lastFingerprint)
            let contextElapsed = now - self.lastContextSentAt
            let messageElapsed = now - self.lastMessageSentAt

            if isDuplicate && contextElapsed < 1.5 && messageElapsed < 2.5 {
                return
            }

            // -----------------------------------------------------------------
            // Authoritative per-hole cache replacement.
            // The caller is the source of truth: we REPLACE the per-hole cache
            // with whatever the caller passed. We never merge stale player keys
            // forward. If the caller omits a player, that player is removed.
            // -----------------------------------------------------------------
            if let scoresByHole {
                var rebuilt: [String: [String: Int]] = [:]
                for (hNum, playerMap) in scoresByHole where (1...18).contains(hNum) {
                    var validPlayers: [String: Int] = [:]
                    for (pid, val) in playerMap where pid > 0 && (1...18).contains(val) {
                        validPlayers[String(pid)] = val
                    }
                    if !validPlayers.isEmpty {
                        rebuilt[String(hNum)] = validPlayers
                    }
                }
                self.scoresByHoleCache = rebuilt
                UserDefaults.standard.set(self.scoresByHoleCache, forKey: Self.scoresCacheKey)
            }

            // Overlay the current hole from players[] — ONLY players marked
            // isScored == true with a valid score can add to the cache.
            if (1...18).contains(holeNumber) {
                let hKey = String(holeNumber)
                var currentHoleMap = self.scoresByHoleCache[hKey] ?? [:]
                for p in players where p.isScored == true {
                    if let pScore = p.score, (1...18).contains(pScore) {
                        currentHoleMap[String(p.id)] = pScore
                    }
                }
                if currentHoleMap.isEmpty {
                    self.scoresByHoleCache.removeValue(forKey: hKey)
                } else {
                    self.scoresByHoleCache[hKey] = currentHoleMap
                }
                UserDefaults.standard.set(self.scoresByHoleCache, forKey: Self.scoresCacheKey)
            }

            // Prune any empty hole entries.
            self.scoresByHoleCache = self.scoresByHoleCache.filter { _, playerMap in !playerMap.isEmpty }

            if let holesSnapshot, !holesSnapshot.isEmpty {
                let cleanIncoming = holesSnapshot.map { Self.sanitizeDict($0) }
                self.cachedHolesSnapshot = Self.mergeHolesSnapshot(existing: self.cachedHolesSnapshot, incoming: cleanIncoming)
            }

            self.outgoingSeq += 1
            let seq = self.outgoingSeq

            var payload: [String: Any] = [
                "type": "roundState",
                "hasActiveRound": true,
                "activeRound": true,
                "unit": "meters",
                "seq": seq,
                "courseName": courseName,
                "hole": holeNumber,
                "par": holePar,
                "strokeIndex": strokeIndex,
                "timestamp": now
            ]
            self.attachProfileLocked(to: &payload)

            if let score { payload["score"] = score }
            if let gameId { payload["gameId"] = gameId }
            if let pairingId { payload["pairingId"] = pairingId }
            if let f { payload["frontMeters"] = f; payload["front"] = f }
            if let c { payload["centerMeters"] = c; payload["center"] = c }
            if let b { payload["backMeters"] = b; payload["back"] = b }
            if !players.isEmpty { payload["players"] = players.map(\.dictionary) }
            if !self.scoresByHoleCache.isEmpty { payload["scoresByHole"] = self.scoresByHoleCache }

            if let tee = teeCoordinate, tee.latitude.isFinite, tee.longitude.isFinite {
                payload["teeCoordinate"] = ["lat": tee.latitude, "lng": tee.longitude]
            }
            if let front = frontCoordinate, front.latitude.isFinite, front.longitude.isFinite {
                payload["frontCoordinate"] = ["lat": front.latitude, "lng": front.longitude]
            }
            if let center = centerCoordinate, center.latitude.isFinite, center.longitude.isFinite {
                payload["centerCoordinate"] = ["lat": center.latitude, "lng": center.longitude]
            }
            if let back = backCoordinate, back.latitude.isFinite, back.longitude.isFinite {
                payload["backCoordinate"] = ["lat": back.latitude, "lng": back.longitude]
            }

            if !fairwayPath.isEmpty {
                payload["fairwayPath"] = fairwayPath
                    .filter { $0.latitude.isFinite && $0.longitude.isFinite }
                    .map { ["lat": $0.latitude, "lng": $0.longitude] }
            }
            if !hazards.isEmpty {
                payload["hazards"] = hazards
                    .filter { $0.coordinate.latitude.isFinite && $0.coordinate.longitude.isFinite }
                    .map(\.dictionary)
            }
            if !self.cachedHolesSnapshot.isEmpty {
                payload["holes"] = self.cachedHolesSnapshot.map { Self.sanitizeDict($0) }
            }

            // Diagnostic: show exactly what the watch will receive.
            let playersSummary = players.map { p -> String in
                let scoreStr = p.score.map(String.init) ?? "nil"
                let scoredStr = p.isScored.map { $0 ? "T" : "F" } ?? "nil"
                return "id=\(p.id) score=\(scoreStr) isScored=\(scoredStr)"
            }.joined(separator: " | ")
            let cacheSummary = self.scoresByHoleCache
                .sorted { $0.key < $1.key }
                .prefix(3)
                .map { "h\($0.key)=\($0.value.map { "\($0.key):\($0.value)" }.sorted().joined(separator: ","))" }
                .joined(separator: " ; ")
            Diagnostics.shared.log("[WC-iPhone] TX roundState hole=\(holeNumber) players=[\(playersSummary)] cache=[\(cacheSummary)]")

            let sanitizedPayload = Self.sanitizeDict(payload)
            self.pendingRoundPayload = sanitizedPayload
            self.lastFingerprint = fingerprint

            guard session.activationState == .activated else { return }
            self.deliverRoundPayloadLocked(sanitizedPayload, using: session, forceContext: !isDuplicate || contextElapsed >= 1.5, now: now)
        }
    }

    private static func mergeHolesSnapshot(existing: [[String: Any]], incoming: [[String: Any]]) -> [[String: Any]] {
        var map: [Int: [String: Any]] = [:]
        for item in existing {
            if let hole = (item["hole_number"] as? Int) ?? (item["holeNumber"] as? Int) ?? (item["hole"] as? Int) {
                map[hole] = sanitizeDict(item)
            }
        }
        for item in incoming {
            if let hole = (item["hole_number"] as? Int) ?? (item["holeNumber"] as? Int) ?? (item["hole"] as? Int) {
                let merged = (map[hole] ?? [:]).merging(item) { _, new in new }
                map[hole] = sanitizeDict(merged)
            }
        }
        return map.keys.sorted().compactMap { map[$0] }
    }

    private func validatedMeters(_ value: Int?) -> Int? {
        guard let value, value > 0, value < 50000 else { return nil }
        return value
    }

    private func deliverRoundPayloadLocked(
        _ payload: [String: Any],
        using session: WCSession,
        forceContext: Bool,
        now: TimeInterval
    ) {
        logWatchStateIfChanged(session: session, context: "deliver")
        guard canAttemptWatchDelivery(session: session, now: now) else { return }

        let safePayload = Self.sanitizeDict(payload)

        if forceContext || (now - lastContextSentAt) >= 2.0 {
            do {
                try session.updateApplicationContext(safePayload)
                lastContextSentAt = now
                watchAppNotInstalledBackoffUntil = 0
            } catch let error as WCError {
                if error.code == .watchAppNotInstalled {
                    watchAppNotInstalledBackoffUntil = now + 60.0
                    Diagnostics.shared.log("[WC-iPhone] updateApplicationContext skipped (watchAppNotInstalled); backing off 60s")
                } else {
                    Diagnostics.shared.log("[WC-iPhone] updateApplicationContext error: \(error.localizedDescription)")
                }
            } catch {
                Diagnostics.shared.log("[WC-iPhone] updateApplicationContext error: \(error.localizedDescription)")
            }
        }

        if session.isWatchAppInstalled && session.isReachable && (now - lastMessageSentAt) >= 0.75 {
            lastMessageSentAt = now
            session.sendMessage(safePayload, replyHandler: nil) { error in
                Diagnostics.shared.log("[WC-iPhone] sendMessage error: \(error.localizedDescription)")
            }
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error {
            Diagnostics.shared.log("[WC-iPhone] activation error: \(error.localizedDescription)")
        }
        syncQueue.async {
            self.logWatchStateIfChanged(session: session, context: "activated")
            if activationState == .activated {
                let now = Date().timeIntervalSince1970
                var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
                if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                    payload["scoresByHole"] = self.scoresByHoleCache
                }
                self.deliverRoundPayloadLocked(payload, using: session, forceContext: true, now: now)
            }
        }
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        syncQueue.async {
            self.watchAppNotInstalledBackoffUntil = 0
            self.logWatchStateIfChanged(session: session, context: "watchStateChanged")
            if session.activationState == .activated {
                let now = Date().timeIntervalSince1970
                var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
                if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                    payload["scoresByHole"] = self.scoresByHoleCache
                }
                self.deliverRoundPayloadLocked(payload, using: session, forceContext: true, now: now)
            }
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        syncQueue.async {
            self.logWatchStateIfChanged(session: session, context: "reachabilityChanged")
            if session.activationState == .activated, session.isReachable {
                let now = Date().timeIntervalSince1970
                var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
                if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                    payload["scoresByHole"] = self.scoresByHoleCache
                }
                self.deliverRoundPayloadLocked(payload, using: session, forceContext: false, now: now)
            }
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleIncoming(message)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        handleIncoming(message)
        let reply: [String: Any] = syncQueue.sync {
            let now = Date().timeIntervalSince1970
            var payload = pendingRoundPayload ?? makeInactivePayloadLocked(now: now)
            if !scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                payload["scoresByHole"] = self.scoresByHoleCache
            }
            return Self.sanitizeDict(payload)
        }
        replyHandler(reply)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        handleIncoming(userInfo)
    }

    private func handleIncoming(_ message: [String: Any]) {
        let type = message["type"] as? String

        if type == "requestRoundState" {
            Diagnostics.shared.log("[WC-iPhone] RX requestRoundState — pushing cached round state")
            syncQueue.async {
                guard WCSession.isSupported() else { return }
                let session = WCSession.default
                guard session.activationState == .activated else { return }
                let now = Date().timeIntervalSince1970
                var payload = self.pendingRoundPayload ?? self.makeInactivePayloadLocked(now: now)
                if !self.scoresByHoleCache.isEmpty && (payload["hasActiveRound"] as? Bool) == true {
                    payload["scoresByHole"] = self.scoresByHoleCache
                }
                self.deliverRoundPayloadLocked(payload, using: session, forceContext: true, now: now)
            }
            return
        }

        if type == "scoreUpdate",
           let hole = message["hole"] as? Int,
           let score = message["score"] as? Int,
           (1...18).contains(score) {
            let playerId = (message["playerId"] as? Int) ?? (message["memberId"] as? Int)
            let storedGameId = UserDefaults.standard.integer(forKey: "mgd_watch_last_game_id")
            let pendingGameId = syncQueue.sync { pendingRoundPayload?["gameId"] as? Int } ?? 0
            let targetGameId = storedGameId > 0 ? storedGameId : pendingGameId

            let storedPairingId = UserDefaults.standard.integer(forKey: "mgd_watch_last_pairing_id")
            let pendingPairingId = syncQueue.sync { pendingRoundPayload?["pairingId"] as? Int } ?? 0
            let effectivePairingId = storedPairingId > 0 ? storedPairingId : pendingPairingId

            let effectivePlayerId = playerId ?? UserDefaults.standard.integer(forKey: "mgd_current_member_id")
            syncQueue.async {
                let hKey = String(hole)
                var hMap = self.scoresByHoleCache[hKey] ?? [:]
                if effectivePlayerId > 0 {
                    hMap[String(effectivePlayerId)] = score
                }
                self.scoresByHoleCache[hKey] = hMap
                UserDefaults.standard.set(self.scoresByHoleCache, forKey: Self.scoresCacheKey)
                if var pending = self.pendingRoundPayload, (pending["hasActiveRound"] as? Bool) == true {
                    pending["scoresByHole"] = self.scoresByHoleCache
                    self.pendingRoundPayload = Self.sanitizeDict(pending)
                }
            }

            Diagnostics.shared.log("[WC-iPhone] RX scoreUpdate hole=\(hole) playerId=\(playerId ?? -1) score=\(score) gameId=\(storedGameId) memberId=\(UserDefaults.standard.integer(forKey: "mgd_current_member_id")) pendingGameId=\(pendingGameId) pairingId=\(effectivePairingId)")

            Task { @MainActor in
                self.enqueueWatchScoreIfPossible(hole: hole, memberId: playerId, strokes: score)
                await self.triggerSyncFlush(fallbackMemberId: playerId)
            }

            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .myGolfWatchScoreUpdated,
                    object: nil,
                    userInfo: [
                        "hole": hole,
                        "playerId": playerId as Any,
                        "score": score,
                        "gameId": targetGameId,
                        "pairingId": effectivePairingId
                    ]
                )
                self.onWatchScoreUpdate?(hole, playerId, score)
            }
            return
        }

        if type == "holeChanged", let hole = message["hole"] as? Int, (1...18).contains(hole) {
            Diagnostics.shared.log("[WC-iPhone] RX watch holeChanged hole=\(hole)")
            DispatchQueue.main.async {
                self.onWatchHoleChanged?(hole)
            }
        }
    }

    @MainActor
    private func triggerSyncFlush(fallbackMemberId: Int? = nil) async {
        let stored = UserDefaults.standard.integer(forKey: "mgd_current_member_id")
        let memberId = stored > 0 ? stored : (fallbackMemberId ?? 0)
        if memberId > 0 {
            SyncEngine.shared.rememberMemberId(memberId)
            await SyncEngine.shared.requestSync(currentMemberId: memberId)
        }
    }

    @MainActor
    private func enqueueWatchScoreIfPossible(hole: Int, memberId: Int?, strokes: Int) {
        let storedGameId = UserDefaults.standard.integer(forKey: "mgd_watch_last_game_id")
        let pendingGameId = syncQueue.sync { pendingRoundPayload?["gameId"] as? Int } ?? 0
        let targetGameId = storedGameId > 0 ? storedGameId : pendingGameId

        guard targetGameId > 0 else {
            Diagnostics.shared.log("[WC-iPhone] DROP: targetGameId=0. storedGameId=\(storedGameId) pendingGameId=\(pendingGameId)")
            return
        }

        let cachedGame = try? OfflineScoreStore.shared.cachedGame(gameId: targetGameId)
        let storedMemberId = UserDefaults.standard.integer(forKey: "mgd_current_member_id")
        let effectiveMemberId = memberId
            ?? (storedMemberId > 0 ? storedMemberId : cachedGame?.fourballMemberIds.first)
        guard let effectiveMemberId else {
            Diagnostics.shared.log("[WC-iPhone] DROP: effectiveMemberId=nil. storedMemberId=\(storedMemberId) cachedGameIds=\(cachedGame?.fourballMemberIds ?? [])")
            return
        }

        let storedPairingId = UserDefaults.standard.integer(forKey: "mgd_watch_last_pairing_id")
        let pendingPairingId = syncQueue.sync { pendingRoundPayload?["pairingId"] as? Int } ?? 0
        let effectivePairingId = storedPairingId > 0 ? storedPairingId : pendingPairingId

        let fourballIds = cachedGame?.fourballMemberIds ?? [effectiveMemberId]
        let row = OfflineScore(
            pairingId: effectivePairingId,
            adhocGameId: targetGameId,
            memberId: effectiveMemberId,
            actorMemberId: storedMemberId > 0 ? storedMemberId : effectiveMemberId,
            fourballMemberIds: fourballIds,
            holeNumber: hole,
            strokes: strokes,
            isLady: false,
            guestId: nil
        )
        do {
            try OfflineScoreStore.shared.enqueue(row)
            Diagnostics.shared.log("[WC-iPhone] enqueued watch score game=\(targetGameId) pairing=\(effectivePairingId) hole=\(hole) member=\(effectiveMemberId) strokes=\(strokes)")
        } catch {
            Diagnostics.shared.log("[WC-iPhone] enqueue error: \(error.localizedDescription)")
        }
    }
}
