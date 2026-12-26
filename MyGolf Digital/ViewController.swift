import UIKit
import WebKit
import SwiftData
import CoreLocation
import RevenueCat

// MARK: - External Link Handler
class ExternalLinkHandler: NSObject, WKScriptMessageHandler {
    weak var presenter: UIViewController?
    init(presenter: UIViewController) { self.presenter = presenter }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let urlString = message.body as? String, let url = URL(string: urlString) else { return }
        let allowedSchemes = ["http", "https", "mailto", "tel"]
        guard let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) else { return }
        DispatchQueue.main.async { UIApplication.shared.open(url, options: [:], completionHandler: nil) }
    }
}

// MARK: - Diagnostics Handler
class DiagnosticsHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let msg = message.body as? String else { return }
        Diagnostics.shared.log("[JS] \(msg)")
    }
}

// MARK: - Profile Sync Handler
class ProfileSyncHandler: NSObject, WKScriptMessageHandler {
    private static var lastProfileSig: String = ""
    private static var lastProfilePushAt: TimeInterval = 0

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        let now = Date().timeIntervalSince1970
        let sig = "\(dict["preferredName"] ?? dict["profileName"] ?? "")|\(dict["handicapIndex"] ?? dict["handicap"] ?? "")|\(dict["profileAvatarUrl"] ?? dict["avatarUrl"] ?? "")"
        if sig == Self.lastProfileSig && (now - Self.lastProfilePushAt) < 10.0 {
            return
        }
        Self.lastProfileSig = sig
        Self.lastProfilePushAt = now
        WatchPayloadMapper.syncProfileIfPresent(from: dict)
    }
}

// MARK: - Watch Payload Helpers
private enum WatchPayloadMapper {
    static func syncProfileIfPresent(from dict: [String: Any]) {
        let nameKeys = [
            "preferredName", "preferred_name",
            "displayName", "display_name",
            "nickname", "nick_name",
            "profileName", "userName", "user_name",
            "memberName", "member_name", "fullName", "full_name", "name"
        ]
        var preferredName: String?
        for k in nameKeys {
            if let s = dict[k] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { preferredName = t; break }
            }
        }
        if preferredName == nil, let nested = dict["profile"] as? [String: Any] {
            for k in nameKeys {
                if let s = nested[k] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { preferredName = t; break }
                }
            }
        }

        let urlKeys = [
            "profileAvatarUrl", "profile_avatar_url",
            "avatarUrl", "avatar_url", "avatar",
            "photoUrl", "photo_url", "photo",
            "profileImageUrl", "profile_image_url", "profile_image",
            "imageUrl", "image_url", "image",
            "picture", "pictureUrl", "picture_url"
        ]
        var avatarUrl: String?
        for k in urlKeys {
            if let s = dict[k] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { avatarUrl = t; break }
            }
        }
        if avatarUrl == nil, let nested = dict["profile"] as? [String: Any] {
            for k in urlKeys {
                if let s = nested[k] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { avatarUrl = t; break }
                }
            }
        }

        var avatarData: Data?
        for k in ["profileAvatarData", "avatarData", "photoData", "imageData"] {
            if let d = dict[k] as? Data, !d.isEmpty { avatarData = d; break }
            if let b64 = dict[k] as? String {
                let cleanB64 = b64.contains(",") ? String(b64.split(separator: ",").last ?? "") : b64
                if let d = Data(base64Encoded: cleanB64), !d.isEmpty { avatarData = d; break }
            }
        }

        var handicapIndex: Double?
        let hiKeys = ["handicapIndex", "handicap_index", "handicap", "hi", "officialHandicap"]
        for k in hiKeys {
            if let d = dict[k] as? Double, d.isFinite { handicapIndex = d; break }
            if let i = dict[k] as? Int { handicapIndex = Double(i); break }
            if let n = dict[k] as? NSNumber, n.doubleValue.isFinite { handicapIndex = n.doubleValue; break }
            if let s = dict[k] as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
                handicapIndex = d
                break
            }
        }
        if handicapIndex == nil, let nested = dict["profile"] as? [String: Any] {
            for k in hiKeys {
                if let d = nested[k] as? Double, d.isFinite { handicapIndex = d; break }
                if let i = nested[k] as? Int { handicapIndex = Double(i); break }
                if let n = nested[k] as? NSNumber, n.doubleValue.isFinite { handicapIndex = n.doubleValue; break }
                if let s = nested[k] as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
                    handicapIndex = d
                    break
                }
            }
        }

        if preferredName != nil || avatarUrl != nil || avatarData != nil || handicapIndex != nil {
            Diagnostics.shared.log("syncProfile name=\(preferredName ?? "nil") hi=\(handicapIndex.map { String(format: "%.1f", $0) } ?? "nil") url=\(avatarUrl ?? "nil") bytes=\(avatarData?.count ?? 0)")
            WatchRoundBridge.shared.syncProfile(
                preferredName: preferredName,
                avatarUrl: avatarUrl,
                avatarData: avatarData,
                handicapIndex: handicapIndex
            )
        }
    }

    /// Parses the WebView's `players` array into watch payloads.
    ///
    /// Contract with the WebView:
    ///   - `players[i].score` is either an Int (1...18) or `null`/absent for unscored.
    ///   - `players[i].isScored` (optional) is `true` for scored, `false` for unscored,
    ///     `nil` to infer from `score != nil`.
    ///
    /// Rules:
    ///   - `isScored` is read from the dict when present. When it says `false`, the
    ///     player is unscored even if a `score` value happened to be present.
    ///   - `score` is only trusted when `isScored != false` and the value is in 1...18.
    ///   - `fallbackScore` is ONLY applied to `fallbackMemberId` (the actor), and ONLY
    ///     when the WebView did NOT explicitly send `score: null` / `isScored: false`.
    ///     This prevents the actor's score from bleeding into other players and
    ///     prevents a stale `strokes` value from resurrecting after the user clears it.
    static func parsePlayers(
        from dict: [String: Any],
        fourballMemberIds: [Int],
        fallbackMemberId: Int? = nil,
        fallbackScore: Int? = nil
    ) -> [WatchRoundPlayerPayload] {
        if let rawPlayers = dict["players"] as? [[String: Any]], !rawPlayers.isEmpty {
            return Array(rawPlayers.prefix(4)).enumerated().map { idx, entry in
                let id = (entry["id"] as? Int)
                    ?? (entry["memberId"] as? Int)
                    ?? (entry["member_id"] as? Int)
                    ?? (idx < fourballMemberIds.count ? fourballMemberIds[idx] : idx + 1)
                let name = (entry["preferredName"] as? String)
                    ?? (entry["preferred_name"] as? String)
                    ?? (entry["displayName"] as? String)
                    ?? (entry["name"] as? String)
                    ?? (entry["playerName"] as? String)
                    ?? "Player \(idx + 1)"

                // Read explicit isScored flag from the WebView when provided.
                let rawIsScored: Bool? = {
                    if let b = entry["isScored"] as? Bool { return b }
                    if let b = entry["hasScore"] as? Bool { return b }
                    if let b = entry["scored"] as? Bool { return b }
                    return nil
                }()

                // Read explicit score from the WebView when provided.
                let explicitScore: Int? = {
                    if entry["score"] is NSNull { return nil }
                    if let v = entry["score"] as? Int { return v }
                    if let n = entry["score"] as? NSNumber { return n.intValue }
                    if entry["strokes"] is NSNull { return nil }
                    if let v = entry["strokes"] as? Int { return v }
                    if let n = entry["strokes"] as? NSNumber { return n.intValue }
                    return nil
                }()

                // Only fall back to the actor's `strokes` when the WebView didn't
                // explicitly mark this player unscored. Never apply fallback to
                // non-actor players.
                let effectiveScore: Int? = {
                    if rawIsScored == false { return nil }
                    if let s = explicitScore, (1...18).contains(s) { return s }
                    if rawIsScored == true {
                        // Scored flag was explicitly true but no score was supplied:
                        // fall back to actor's strokes only for the actor.
                        if let fb = fallbackScore, let fm = fallbackMemberId, id == fm, (1...18).contains(fb) {
                            return fb
                        }
                        return nil
                    }
                    // rawIsScored == nil: infer from score, with actor fallback.
                    if let fb = fallbackScore, let fm = fallbackMemberId, id == fm, (1...18).contains(fb) {
                        return fb
                    }
                    return nil
                }()

                // Honest isScored: true iff we have a valid score.
                let isScored: Bool = (effectiveScore != nil)
                let isSelf = (entry["isSelf"] as? Bool) ?? (fallbackMemberId != nil ? id == fallbackMemberId : idx == 0)
                return WatchRoundPlayerPayload(
                    id: id,
                    name: name,
                    score: effectiveScore,
                    isSelf: isSelf,
                    isScored: isScored
                )
            }
        }

        // No `players` array from the WebView: synthesize from fourball IDs.
        let ids: [Int] = fourballMemberIds.isEmpty
            ? (fallbackMemberId.map { [$0] } ?? [])
            : Array(fourballMemberIds.prefix(4))

        return ids.enumerated().map { idx, memberId in
            let isActor = (fallbackMemberId != nil && memberId == fallbackMemberId)
            let actorScore: Int? = {
                guard isActor, let fb = fallbackScore, (1...18).contains(fb) else { return nil }
                return fb
            }()
            let isSelf = fallbackMemberId != nil ? isActor : idx == 0
            return WatchRoundPlayerPayload(
                id: memberId,
                name: "Player \(idx + 1)",
                score: actorScore,
                isSelf: isSelf,
                isScored: actorScore != nil
            )
        }
    }

    /// Builds a per-hole scores map from the parsed players — ONLY including
    /// players with `isScored == true` and a valid score in 1...18.
    ///
    /// The caller must pass this to `pushActiveRound` as `scoresByHole:` so the
    /// iPhone-side cache is replaced authoritatively. Passing an empty map (not nil)
    /// signals "this hole has no scored players — clear the cache for it".
    static func buildScoresByHole(
        forHole holeNumber: Int,
        players: [WatchRoundPlayerPayload]
    ) -> [Int: [Int: Int]] {
        var map: [Int: Int] = [:]
        for p in players where p.isScored == true {
            if let s = p.score, (1...18).contains(s) {
                map[p.id] = s
            }
        }
        if map.isEmpty { return [:] }
        return [holeNumber: map]
    }

    static func parseHolesSnapshot(from holesJSON: String?) -> [[String: Any]] {
        guard let holesJSON,
              let data = holesJSON.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        if let array = raw as? [[String: Any]] {
            return array
        } else if let obj = raw as? [String: Any], let array = obj["holes"] as? [[String: Any]] {
            return array
        }
        return []
    }

    static func parsePairingId(from dict: [String: Any], myPairingsJSON: String?) -> Int? {
        if let direct = (dict["pairingId"] as? Int) ?? (dict["pairing_id"] as? Int), direct > 0 {
            return direct
        }
        guard let myPairingsJSON,
              let data = myPairingsJSON.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        if let array = raw as? [[String: Any]], let first = array.first {
            let pid = (first["pairingId"] as? Int) ?? (first["pairing_id"] as? Int) ?? (first["id"] as? Int)
            return (pid ?? 0) > 0 ? pid : nil
        }
        if let obj = raw as? [String: Any] {
            let pid = (obj["pairingId"] as? Int) ?? (obj["pairing_id"] as? Int) ?? (obj["id"] as? Int)
            return (pid ?? 0) > 0 ? pid : nil
        }
        return nil
    }

    static func parseHoleCoordinates(
        from dict: [String: Any],
        holesJSON: String?,
        holeNumber: Int
    ) -> (tee: CLLocationCoordinate2D?, front: CLLocationCoordinate2D?, center: CLLocationCoordinate2D?, back: CLLocationCoordinate2D?) {
        let directTee = coordinate(from: dict, keys: ["tee", "teeCoordinate", "teeGPS"])
        let directFront = coordinate(from: dict, keys: ["front", "frontCoordinate", "frontGPS"])
        let directCenter = coordinate(from: dict, keys: ["center", "centerCoordinate", "centerGPS"])
        let directBack = coordinate(from: dict, keys: ["back", "backCoordinate", "backGPS"])
        if directFront != nil || directCenter != nil || directBack != nil || directTee != nil {
            return (directTee, directFront, directCenter, directBack)
        }

        let holeEntries = parseHolesSnapshot(from: holesJSON)
        let match = holeEntries.first { entry in
            let num = (entry["hole_number"] as? Int) ?? (entry["holeNumber"] as? Int) ?? (entry["hole"] as? Int)
            return num == holeNumber
        } ?? holeEntries.first

        guard let match else { return (nil, nil, nil, nil) }

        return (
            coordinate(from: match, keys: ["tee", "tee_gps", "teeGPS", "teeCoordinate"]),
            coordinate(from: match, keys: ["front", "front_gps", "frontGPS", "frontCoordinate"]),
            coordinate(from: match, keys: ["center", "center_gps", "centerGPS", "centerCoordinate"]),
            coordinate(from: match, keys: ["back", "back_gps", "backGPS", "backCoordinate"])
        )
    }

    static func parseHoleMeta(from dict: [String: Any], holesJSON: String?, holeNumber: Int) -> (par: Int, strokeIndex: Int) {
        var par: Int = (dict["par"] as? Int) ?? (dict["holePar"] as? Int) ?? 4
        var si: Int = (dict["strokeIndex"] as? Int) ?? (dict["stroke_index"] as? Int) ?? (dict["si"] as? Int) ?? 1

        let holeEntries = parseHolesSnapshot(from: holesJSON)
        if let match = holeEntries.first(where: {
            let num = ($0["hole_number"] as? Int) ?? ($0["holeNumber"] as? Int) ?? ($0["hole"] as? Int)
            return num == holeNumber
        }) ?? holeEntries.first {
            if let p = (match["par"] as? Int) ?? (match["holePar"] as? Int), (3...6).contains(p) { par = p }
            if let s = (match["stroke_index"] as? Int) ?? (match["strokeIndex"] as? Int) ?? (match["si"] as? Int), (1...18).contains(s) { si = s }
        }
        return (par, si)
    }

    static func parseYards(from dict: [String: Any]) -> (front: Int?, center: Int?, back: Int?) {
        let front = validYards((dict["frontMeters"] as? Int) ?? (dict["front_meters"] as? Int) ?? (dict["frontYards"] as? Int) ?? (dict["front_yards"] as? Int) ?? (dict["front"] as? Int))
        let center = validYards((dict["centerMeters"] as? Int) ?? (dict["center_meters"] as? Int) ?? (dict["centerYards"] as? Int) ?? (dict["center_yards"] as? Int) ?? (dict["center"] as? Int))
        let back = validYards((dict["backMeters"] as? Int) ?? (dict["back_meters"] as? Int) ?? (dict["backYards"] as? Int) ?? (dict["back_yards"] as? Int) ?? (dict["back"] as? Int))
        return (front, center, back)
    }

    static func validYards(_ value: Int?) -> Int? {
        guard let value, value > 0, value < 50000 else { return nil }
        return value
    }

    private static func coordinate(from dict: [String: Any], keys: [String]) -> CLLocationCoordinate2D? {
        for key in keys {
            guard let sub = dict[key] as? [String: Any],
                  let lat = doubleValue(sub["lat"] ?? sub["latitude"]),
                  let lng = doubleValue(sub["lng"] ?? sub["lon"] ?? sub["longitude"]) else {
                continue
            }
            guard CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: lat, longitude: lng)),
                  (-90...90).contains(lat),
                  (-180...180).contains(lng),
                  !(lat == 0 && lng == 0) else {
                continue
            }
            return CLLocationCoordinate2D(latitude: lat, longitude: lng)
        }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
}

// MARK: - Offline Score Handler
class OfflineScoreHandler: NSObject, WKScriptMessageHandlerWithReply {
    private static var lastWatchOnlySig: String = ""
    private static var lastWatchOnlyAt: TimeInterval = 0

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let dict = message.body as? [String: Any] else {
            Diagnostics.shared.log("offlineScore FAIL invalid payload")
            replyHandler(nil, "Invalid payload")
            return
        }

        if (dict["clearRound"] as? Bool) == true || (dict["hasActiveRound"] as? Bool) == false {
            WatchRoundBridge.shared.clearActiveRound()
            replyHandler(["ok": true, "cleared": true], nil)
            return
        }

        // Guard BEFORE field validation so watch-only roundState syncs never fail or enqueue rows.
        if (dict["watchOnly"] as? Bool) == true {
            let holeNumber = (dict["holeNumber"] as? Int) ?? (dict["hole"] as? Int) ?? 1
            let adhocGameId = (dict["adhocGameId"] as? Int) ?? (dict["gameId"] as? Int) ?? -1
            let sig = "\(adhocGameId)|\(holeNumber)|\(dict["strokes"] ?? "")"
            let now = Date().timeIntervalSince1970
            if sig == Self.lastWatchOnlySig && (now - Self.lastWatchOnlyAt) < 2.0 {
                replyHandler(["ok": true, "watchOnly": true, "deduped": true], nil)
                return
            }
            Self.lastWatchOnlySig = sig
            Self.lastWatchOnlyAt = now

            Diagnostics.shared.log("offlineScore ENTRY")
            Task { @MainActor in
                let cachedGame = adhocGameId > 0 ? (try? OfflineScoreStore.shared.cachedGame(gameId: adhocGameId)) : nil
                let pairingId = WatchPayloadMapper.parsePairingId(from: dict, myPairingsJSON: cachedGame?.myPairingsJSON)
                let courseName = (dict["courseName"] as? String)
                    ?? cachedGame?.courseName
                    ?? UserDefaults.standard.string(forKey: "mgd_watch_last_course")
                    ?? ""

                let dictIds = (dict["fourballMemberIds"] as? [Int]) ?? []
                let fourballMemberIds = dictIds.isEmpty ? (cachedGame?.fourballMemberIds ?? []) : dictIds

                let storedMemberId = UserDefaults.standard.integer(forKey: "mgd_current_member_id")
                let actorMemberId: Int? = (dict["actorMemberId"] as? Int)
                    ?? (dict["memberId"] as? Int)
                    ?? (storedMemberId > 0 ? storedMemberId : nil)

                // `strokes` from the WebView is the authoritative actor score for this
                // watchOnly update. Pass it as fallbackScore ONLY for the actor.
                let actorStrokes: Int? = {
                    if let s = dict["strokes"] as? Int, (1...18).contains(s) { return s }
                    return nil
                }()

                let players = WatchPayloadMapper.parsePlayers(
                    from: dict,
                    fourballMemberIds: fourballMemberIds,
                    fallbackMemberId: actorMemberId,
                    fallbackScore: actorStrokes
                )
                let scoresByHole = WatchPayloadMapper.buildScoresByHole(
                    forHole: holeNumber,
                    players: players
                )

                let holesJSON = (dict["holesJSON"] as? String) ?? cachedGame?.holesJSON
                let holesSnapshot = WatchPayloadMapper.parseHolesSnapshot(from: holesJSON)
                let coords = WatchPayloadMapper.parseHoleCoordinates(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)
                let yards = WatchPayloadMapper.parseYards(from: dict)
                let meta = WatchPayloadMapper.parseHoleMeta(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)

                let score: Int? = actorStrokes
                    ?? players.first(where: { $0.isSelf })?.score
                    ?? players.first?.score

                let scoredPlayersSummary = players
                    .map { "id=\($0.id) score=\($0.score.map(String.init) ?? "nil") isScored=\($0.isScored == true ? "T" : "F")" }
                    .joined(separator: " | ")
                Diagnostics.shared.log("offlineScore WATCH_ONLY game=\(adhocGameId) pairing=\(pairingId ?? -1) hole=\(holeNumber) holes=\(holesSnapshot.count) players=\(players.count) [\(scoredPlayersSummary)] scoresByHole=\(scoresByHole)")

                WatchRoundBridge.shared.pushActiveRound(
                    courseName: courseName,
                    holeNumber: holeNumber,
                    holePar: meta.par,
                    strokeIndex: meta.strokeIndex,
                    score: score,
                    players: players,
                    scoresByHole: scoresByHole,
                    userLocation: LocationProvider.shared.currentLocation,
                    teeCoordinate: coords.tee,
                    frontCoordinate: coords.front,
                    centerCoordinate: coords.center,
                    backCoordinate: coords.back,
                    frontYardsOverride: yards.front,
                    centerYardsOverride: yards.center,
                    backYardsOverride: yards.back,
                    gameId: adhocGameId > 0 ? adhocGameId : nil,
                    pairingId: pairingId,
                    holesSnapshot: holesSnapshot
                )
                replyHandler(["ok": true, "watchOnly": true], nil)
            }
            return
        }

        Diagnostics.shared.log("offlineScore ENTRY")
        Task { @MainActor in
            do {
                guard let pairingId = dict["pairingId"] as? Int,
                      let adhocGameId = dict["adhocGameId"] as? Int,
                      let memberId = dict["memberId"] as? Int,
                      let actorMemberId = dict["actorMemberId"] as? Int,
                      let holeNumber = dict["holeNumber"] as? Int,
                      let fourballMemberIds = dict["fourballMemberIds"] as? [Int] else {
                    Diagnostics.shared.log("offlineScore FAIL missing fields")
                    replyHandler(nil, "Missing required fields")
                    return
                }
                let strokes = dict["strokes"] as? Int
                let isLady = dict["isLady"] as? Bool ?? false
                let guestId = dict["guestId"] as? Int

                SyncEngine.shared.rememberMemberId(actorMemberId)
                UserDefaults.standard.set(actorMemberId, forKey: "mgd_current_member_id")
                UserDefaults.standard.set(adhocGameId, forKey: "mgd_watch_last_game_id")
                if pairingId > 0 {
                    UserDefaults.standard.set(pairingId, forKey: "mgd_watch_last_pairing_id")
                }

                let row = OfflineScore(
                    pairingId: pairingId,
                    adhocGameId: adhocGameId,
                    memberId: memberId,
                    actorMemberId: actorMemberId,
                    fourballMemberIds: fourballMemberIds,
                    holeNumber: holeNumber,
                    strokes: strokes,
                    isLady: isLady,
                    guestId: guestId
                )
                try OfflineScoreStore.shared.enqueue(row)

                let cachedGame = try? OfflineScoreStore.shared.cachedGame(gameId: adhocGameId)
                let cachedCourseName = (dict["courseName"] as? String)
                    ?? cachedGame?.courseName
                    ?? UserDefaults.standard.string(forKey: "mgd_watch_last_course")
                    ?? ""

                let effectiveIds = fourballMemberIds.isEmpty
                    ? (cachedGame?.fourballMemberIds ?? [memberId])
                    : fourballMemberIds

                let players = WatchPayloadMapper.parsePlayers(
                    from: dict,
                    fourballMemberIds: effectiveIds,
                    fallbackMemberId: actorMemberId,
                    fallbackScore: strokes
                )
                let scoresByHole = WatchPayloadMapper.buildScoresByHole(
                    forHole: holeNumber,
                    players: players
                )

                let holesJSON = (dict["holesJSON"] as? String) ?? cachedGame?.holesJSON
                let holesSnapshot = WatchPayloadMapper.parseHolesSnapshot(from: holesJSON)
                let coords = WatchPayloadMapper.parseHoleCoordinates(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)
                let yards = WatchPayloadMapper.parseYards(from: dict)
                let meta = WatchPayloadMapper.parseHoleMeta(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)

                WatchRoundBridge.shared.pushActiveRound(
                    courseName: cachedCourseName,
                    holeNumber: holeNumber,
                    holePar: meta.par,
                    strokeIndex: meta.strokeIndex,
                    score: strokes,
                    players: players,
                    scoresByHole: scoresByHole,
                    userLocation: LocationProvider.shared.currentLocation,
                    teeCoordinate: coords.tee,
                    frontCoordinate: coords.front,
                    centerCoordinate: coords.center,
                    backCoordinate: coords.back,
                    frontYardsOverride: yards.front,
                    centerYardsOverride: yards.center,
                    backYardsOverride: yards.back,
                    gameId: adhocGameId,
                    pairingId: pairingId > 0 ? pairingId : nil,
                    holesSnapshot: holesSnapshot
                )
                Diagnostics.shared.log("offlineScore OK game=\(adhocGameId) pairing=\(pairingId) hole=\(holeNumber) member=\(memberId)")
                replyHandler(["ok": true], nil)
            } catch {
                Diagnostics.shared.log("offlineScore FAIL queue \(error)")
                replyHandler(nil, error.localizedDescription)
            }
        }
    }
}

// MARK: - Cache Game Handler
class CacheGameHandler: NSObject, WKScriptMessageHandler {
    private static var lastCacheSig: String = ""
    private static var lastCacheAt: TimeInterval = 0

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else {
            Diagnostics.shared.log("cacheGame FAIL invalid payload")
            return
        }

        let gameId = (dict["gameId"] as? Int) ?? -1
        let holeNumber = (dict["holeNumber"] as? Int) ?? (dict["hole"] as? Int) ?? 1
        let courseName = (dict["courseName"] as? String) ?? ""
        let fourballIds = (dict["fourballMemberIds"] as? [Int]) ?? []
        let sig = "\(gameId)|\(holeNumber)|\(courseName)|\(fourballIds)"
        let now = Date().timeIntervalSince1970
        if sig == Self.lastCacheSig && (now - Self.lastCacheAt) < 3.0 {
            return
        }
        Self.lastCacheSig = sig
        Self.lastCacheAt = now

        Diagnostics.shared.log("cacheGame ENTRY")
        Task { @MainActor in
            do {
                guard let gameId = dict["gameId"] as? Int,
                      let courseId = dict["courseId"] as? Int,
                      let courseName = dict["courseName"] as? String,
                      let gameDate = dict["gameDate"] as? String,
                      let teeOffTime = dict["teeOffTime"] as? String,
                      let holesJSON = dict["holesJSON"] as? String,
                      let myPairingsJSON = dict["myPairingsJSON"] as? String,
                      let fourballMemberIds = dict["fourballMemberIds"] as? [Int] else {
                    Diagnostics.shared.log("cacheGame FAIL missing fields")
                    return
                }
                let snapshot = CachedGame(
                    gameId: gameId,
                    courseId: courseId,
                    courseName: courseName,
                    gameDate: gameDate,
                    teeOffTime: teeOffTime,
                    holesJSON: holesJSON,
                    myPairingsJSON: myPairingsJSON,
                    fourballMemberIds: fourballMemberIds
                )
                try OfflineScoreStore.shared.cacheGame(snapshot)

                let pairingId = WatchPayloadMapper.parsePairingId(from: dict, myPairingsJSON: myPairingsJSON)
                UserDefaults.standard.set(gameId, forKey: "mgd_watch_last_game_id")
                if let pairingId {
                    UserDefaults.standard.set(pairingId, forKey: "mgd_watch_last_pairing_id")
                }
                UserDefaults.standard.set(courseName, forKey: "mgd_watch_course_\(gameId)")
                UserDefaults.standard.set(courseName, forKey: "mgd_watch_last_course")

                let storedMemberId = UserDefaults.standard.integer(forKey: "mgd_current_member_id")
                let actorMemberId: Int? = (dict["actorMemberId"] as? Int)
                    ?? (dict["memberId"] as? Int)
                    ?? (storedMemberId > 0 ? storedMemberId : nil)

                let players = WatchPayloadMapper.parsePlayers(
                    from: dict,
                    fourballMemberIds: fourballMemberIds,
                    fallbackMemberId: actorMemberId
                )
                let holeNumber = (dict["holeNumber"] as? Int) ?? (dict["hole"] as? Int) ?? 1
                let scoresByHole = WatchPayloadMapper.buildScoresByHole(
                    forHole: holeNumber,
                    players: players
                )
                let holesSnapshot = WatchPayloadMapper.parseHolesSnapshot(from: holesJSON)
                let coords = WatchPayloadMapper.parseHoleCoordinates(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)
                let yards = WatchPayloadMapper.parseYards(from: dict)
                let meta = WatchPayloadMapper.parseHoleMeta(from: dict, holesJSON: holesJSON, holeNumber: holeNumber)

                WatchRoundBridge.shared.pushActiveRound(
                    courseName: courseName,
                    holeNumber: holeNumber,
                    holePar: meta.par,
                    strokeIndex: meta.strokeIndex,
                    score: players.first(where: { $0.isSelf })?.score ?? players.first?.score,
                    players: players,
                    scoresByHole: scoresByHole,
                    userLocation: LocationProvider.shared.currentLocation,
                    teeCoordinate: coords.tee,
                    frontCoordinate: coords.front,
                    centerCoordinate: coords.center,
                    backCoordinate: coords.back,
                    frontYardsOverride: yards.front,
                    centerYardsOverride: yards.center,
                    backYardsOverride: yards.back,
                    gameId: gameId,
                    pairingId: pairingId,
                    holesSnapshot: holesSnapshot
                )

                Diagnostics.shared.log("cacheGame OK game=\(gameId) pairing=\(pairingId ?? -1) holes=\(holesSnapshot.count) fourballMembers=\(fourballMemberIds)")
            } catch {
                Diagnostics.shared.log("cacheGame FAILED \(error)")
            }
        }
    }
}

// MARK: - Request Sync Handler
class RequestSyncHandler: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?
    init(webView: WKWebView) { self.webView = webView }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let currentMemberId = dict["currentMemberId"] as? Int else {
            Diagnostics.shared.log("requestSync FAIL invalid payload")
            return
        }
        UserDefaults.standard.set(currentMemberId, forKey: "mgd_current_member_id")
        SyncEngine.shared.rememberMemberId(currentMemberId)
        Task { await SyncEngine.shared.requestSync(currentMemberId: currentMemberId) }
    }
}

// MARK: - Request Push Permission Handler
class RequestPushPermissionHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let memberId = dict["memberId"] as? Int else { return }
        PushManager.shared.requestPermission(memberId: memberId)
    }
}

// MARK: - RevenueCat Billing Handler
final class RevenueCatHandler: NSObject, WKScriptMessageHandlerWithReply {
    private let entitlementId = "mygolf_digital_premium"

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else {
            replyHandler(["ok": false, "error": "Invalid billing payload"], nil)
            return
        }
        Task { @MainActor in
            do {
                if let appUserId = dict["appUserId"] as? String, !appUserId.isEmpty {
                    _ = try await Purchases.shared.logIn(appUserId)
                }
                switch action {
                case "status":
                    let info = try await Purchases.shared.customerInfo()
                    replyHandler(["ok": true, "isPremium": info.entitlements[self.entitlementId]?.isActive == true], nil)
                case "restore":
                    let info = try await Purchases.shared.restorePurchases()
                    replyHandler(["ok": true, "isPremium": info.entitlements[self.entitlementId]?.isActive == true], nil)
                case "purchase":
                    let offerings = try await Purchases.shared.offerings()
                    guard let pkg = offerings.current?.availablePackages.first else {
                        replyHandler(["ok": false, "error": "No packages available"], nil)
                        return
                    }
                    let result = try await Purchases.shared.purchase(package: pkg)
                    replyHandler([
                        "ok": !result.userCancelled,
                        "cancelled": result.userCancelled,
                        "isPremium": result.customerInfo.entitlements[self.entitlementId]?.isActive == true
                    ], nil)
                default:
                    replyHandler(["ok": false, "error": "Unsupported action"], nil)
                }
            } catch {
                replyHandler(["ok": false, "error": error.localizedDescription], nil)
            }
        }
    }
}

// MARK: - Main View Controller
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, UIGestureRecognizerDelegate {

    var webView: WKWebView!
    var refreshControl: UIRefreshControl!
    var externalLinkHandler: ExternalLinkHandler?
    var diagnosticsHandler: DiagnosticsHandler?
    var profileSyncHandler: ProfileSyncHandler?
    var offlineScoreHandler: OfflineScoreHandler?
    var cacheGameHandler: CacheGameHandler?
    var requestSyncHandler: RequestSyncHandler?
    var requestPushPermissionHandler: RequestPushPermissionHandler?
    var revenueCatHandler: RevenueCatHandler?
    var loadingIndicator: UIActivityIndicatorView!

    override func viewDidLoad() {
        super.viewDidLoad()

        _ = Diagnostics.shared
        Diagnostics.shared.log("viewDidLoad START")
        _ = LocationProvider.shared
        _ = SyncEngine.shared
        _ = WatchRoundBridge.shared

        // Watch -> iPhone score updates
        WatchRoundBridge.shared.bindScoreUpdates { [weak self] hole, playerId, score in
            let pid = playerId ?? 0
            let js = """
            (function() {
              window.dispatchEvent(new CustomEvent('myGolfWatchScoreUpdated', {
                detail: { hole: \(hole), playerId: \(pid), score: \(score) }
              }));
            })();
            """
            DispatchQueue.main.async {
                self?.webView?.evaluateJavaScript(js)
            }
        }

        // Watch -> iPhone hole changes
        WatchRoundBridge.shared.bindHoleChanges { [weak self] hole in
            let js = """
            (function() {
              window.dispatchEvent(new CustomEvent('myGolfWatchHoleChanged', { detail: { hole: \(hole) } }));
            })();
            """
            DispatchQueue.main.async {
                self?.webView?.evaluateJavaScript(js)
            }
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        externalLinkHandler = ExternalLinkHandler(presenter: self)
        config.userContentController.add(externalLinkHandler!, name: "openExternal")

        diagnosticsHandler = DiagnosticsHandler()
        config.userContentController.add(diagnosticsHandler!, name: "diagnostics")

        profileSyncHandler = ProfileSyncHandler()
        config.userContentController.add(profileSyncHandler!, name: "syncProfile")

        offlineScoreHandler = OfflineScoreHandler()
        config.userContentController.addScriptMessageHandler(offlineScoreHandler!, contentWorld: .page, name: "offlineScore")

        cacheGameHandler = CacheGameHandler()
        config.userContentController.add(cacheGameHandler!, name: "cacheGame")

        revenueCatHandler = RevenueCatHandler()
        config.userContentController.addScriptMessageHandler(revenueCatHandler!, contentWorld: .page, name: "revenueCatBilling")

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self

        SyncEngine.shared.webView = webView
        PushManager.shared.attach(to: webView)

        requestSyncHandler = RequestSyncHandler(webView: webView)
        config.userContentController.add(requestSyncHandler!, name: "requestSync")

        requestPushPermissionHandler = RequestPushPermissionHandler()
        config.userContentController.add(requestPushPermissionHandler!, name: "requestPushPermission")

        let nativeOfflineJS = """
        (function() {
          if (!window.webkit || !window.webkit.messageHandlers) return;
          var handlers = window.webkit.messageHandlers;

          window.nativeOffline = {
            available: true,
            syncProfile: function(payload) {
              try { handlers.syncProfile.postMessage(payload || {}); } catch (e) {}
            },
            clearActiveRound: function() {
              try { handlers.offlineScore.postMessage({ clearRound: true, hasActiveRound: false }); } catch (e) {}
            },
            cacheGame: function(payload) {
              try { handlers.cacheGame.postMessage(payload); } catch (e) {}
            },
            saveScore: function(payload) {
              try {
                var res = handlers.offlineScore.postMessage(payload);
                if (res && typeof res.then === 'function') {
                  return res.catch(function(err) { return { ok: false, reason: String(err) }; });
                }
                return Promise.resolve(res || { ok: true });
              } catch (err) {
                return Promise.resolve({ ok: false, reason: String(err) });
              }
            },
            updateWatchScore: function(payload) {
              try { handlers.offlineScore.postMessage(payload); } catch (e) {}
            },
            requestSync: function(currentMemberId) {
              try { handlers.requestSync.postMessage({ currentMemberId: currentMemberId }); } catch (e) {}
            },
            diagnostics: {
              log: function(msg) {
                try { handlers.diagnostics.postMessage(String(msg)); } catch (e) {}
              }
            }
          };
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source: nativeOfflineJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        SyncEngine.shared.emitProgress = { [weak self] current, total in
            let js = "window.dispatchEvent(new CustomEvent('nativeSyncProgress', { detail: { current: \(current), total: \(total) } }))"
            DispatchQueue.main.async { self?.webView?.evaluateJavaScript(js) }
        }
        SyncEngine.shared.emitComplete = { [weak self] synced, failed, orphaned, names in
            let namesJSON = (try? JSONSerialization.data(withJSONObject: names)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let js = "window.dispatchEvent(new CustomEvent('nativeSyncComplete', { detail: { synced: \(synced), failed: \(failed), orphaned: \(orphaned), orphanedNames: \(namesJSON) } }))"
            DispatchQueue.main.async { self?.webView?.evaluateJavaScript(js) }
        }

        webView.scrollView.bounces = true
        webView.scrollView.alwaysBounceVertical = true

        refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.addSubview(refreshControl)

        view.addSubview(webView)

        loadingIndicator = UIActivityIndicatorView(style: .large)
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.hidesWhenStopped = true
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        loadingIndicator.startAnimating()

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow(_:)), name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)

        if let url = URL(string: "https://www.mygolf-digital.co.za/login") {
            Diagnostics.shared.log("loading URL \(url.absoluteString)")
            webView.load(URLRequest(url: url))
        }

        Diagnostics.shared.log("viewDidLoad END")
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        webView.frame = view.bounds
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc func handleRefresh(_ sender: UIRefreshControl) {
        webView.evaluateJavaScript("window.location.reload();") { [weak self] _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.refreshControl.endRefreshing() }
        }
    }

    @objc func keyboardWillShow(_ notification: Notification) {
        guard let keyboardFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let keyboardHeight = keyboardFrame.height
        webView.scrollView.contentInset.bottom = keyboardHeight
        webView.scrollView.verticalScrollIndicatorInsets.bottom = keyboardHeight
    }

    @objc func keyboardWillHide() {
        webView.scrollView.contentInset.bottom = 0
        webView.scrollView.verticalScrollIndicatorInsets.bottom = 0
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadingIndicator.stopAnimating()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadingIndicator.stopAnimating()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { textField in textField.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(alert.textFields?.first?.text) })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        completionHandler(docs.appendingPathComponent(suggestedFilename))
    }

    func downloadDidFinish(_ download: WKDownload) {
        let alert = UIAlertController(title: "Download Complete", message: "The file has been saved to your Files app.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - Location Provider
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    static let shared = LocationProvider()
    private let manager = CLLocationManager()
    var currentLocation: CLLocation?

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        currentLocation = locations.last
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Diagnostics.shared.log("LocationProvider error: \(error.localizedDescription)")
    }
}
