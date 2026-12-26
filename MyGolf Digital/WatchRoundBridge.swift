//
//  WatchRoundBridge.swift
//  MyGolf Digital
//

import Foundation
import CoreLocation
import UIKit

final class WatchRoundBridge {
    static let shared = WatchRoundBridge()

    private init() {}

    func syncProfile(
        preferredName: String?,
        avatarUrl: String? = nil,
        avatarImage: UIImage? = nil,
        avatarData: Data? = nil,
        handicapIndex: Double? = nil
    ) {
        PhoneWatchSyncManager.shared.updateProfile(
            preferredName: preferredName,
            avatarUrl: avatarUrl,
            avatarImage: avatarImage,
            avatarData: avatarData,
            handicapIndex: handicapIndex,
            pushImmediately: true
        )
    }

    func forceContextPush() {
        PhoneWatchSyncManager.shared.forceContextPush()
    }

    func clearActiveRound() {
        PhoneWatchSyncManager.shared.clearActiveRound()
    }

    func pushActiveRound(
        courseName: String,
        holeNumber: Int,
        holePar: Int = 4,
        strokeIndex: Int = 1,
        score: Int? = nil,
        players: [WatchRoundPlayerPayload] = [],
        scoresByHole: [Int: [Int: Int]]? = nil,
        userLocation: CLLocation? = nil,
        teeCoordinate: CLLocationCoordinate2D? = nil,
        frontCoordinate: CLLocationCoordinate2D? = nil,
        centerCoordinate: CLLocationCoordinate2D? = nil,
        backCoordinate: CLLocationCoordinate2D? = nil,
        frontYardsOverride: Int? = nil,
        centerYardsOverride: Int? = nil,
        backYardsOverride: Int? = nil,
        frontMeters: Int? = nil,
        centerMeters: Int? = nil,
        backMeters: Int? = nil,
        fairwayPath: [CLLocationCoordinate2D] = [],
        hazards: [WatchHazardPayload] = [],
        gameId: Int? = nil,
        pairingId: Int? = nil,
        holesSnapshot: [[String: Any]]? = nil
    ) {
        if let gameId, gameId > 0 {
            UserDefaults.standard.set(gameId, forKey: "mgd_watch_last_game_id")
        }
        if let pairingId, pairingId > 0 {
            UserDefaults.standard.set(pairingId, forKey: "mgd_watch_last_pairing_id")
        }

        let snapshotMeters = Self.extractMeters(from: holesSnapshot, holeNumber: holeNumber)
        let loc = userLocation ?? LocationProvider.shared.currentLocation

        let resolvedFrontMeters = snapshotMeters.front
            ?? frontMeters
            ?? frontYardsOverride
            ?? computedMeters(from: loc, to: frontCoordinate)
        let resolvedCenterMeters = snapshotMeters.center
            ?? centerMeters
            ?? centerYardsOverride
            ?? computedMeters(from: loc, to: centerCoordinate)
        let resolvedBackMeters = snapshotMeters.back
            ?? backMeters
            ?? backYardsOverride
            ?? computedMeters(from: loc, to: backCoordinate)

        let sanitizedScoresByHole = Self.sanitizeScoresByHole(scoresByHole)

        PhoneWatchSyncManager.shared.sendRoundState(
            courseName: courseName,
            holeNumber: holeNumber,
            holePar: holePar,
            strokeIndex: strokeIndex,
            score: score,
            frontMeters: resolvedFrontMeters,
            centerMeters: resolvedCenterMeters,
            backMeters: resolvedBackMeters,
            players: players,
            scoresByHole: sanitizedScoresByHole,
            teeCoordinate: teeCoordinate,
            frontCoordinate: frontCoordinate,
            centerCoordinate: centerCoordinate,
            backCoordinate: backCoordinate,
            fairwayPath: fairwayPath,
            hazards: hazards,
            gameId: gameId,
            pairingId: pairingId,
            holesSnapshot: holesSnapshot
        )
    }

    func pushRoundState(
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
        pushActiveRound(
            courseName: courseName,
            holeNumber: holeNumber,
            holePar: holePar,
            strokeIndex: strokeIndex,
            score: score,
            players: players,
            scoresByHole: scoresByHole,
            userLocation: LocationProvider.shared.currentLocation,
            teeCoordinate: teeCoordinate,
            frontCoordinate: frontCoordinate,
            centerCoordinate: centerCoordinate,
            backCoordinate: backCoordinate,
            frontMeters: frontMeters,
            centerMeters: centerMeters,
            backMeters: backMeters,
            fairwayPath: fairwayPath,
            hazards: hazards,
            gameId: gameId,
            pairingId: pairingId,
            holesSnapshot: holesSnapshot
        )
    }

    func bindScoreUpdates(
        _ handler: @escaping (_ hole: Int, _ playerId: Int?, _ score: Int) -> Void
    ) {
        PhoneWatchSyncManager.shared.onWatchScoreUpdate = handler
    }

    func bindHoleChanges(
        _ handler: @escaping (_ hole: Int) -> Void
    ) {
        PhoneWatchSyncManager.shared.onWatchHoleChanged = handler
    }

    func bindWatchCallbacks(
        onScoreUpdate: @escaping (_ hole: Int, _ playerId: Int?, _ score: Int) -> Void,
        onHoleChanged: @escaping (_ hole: Int) -> Void
    ) {
        PhoneWatchSyncManager.shared.onWatchScoreUpdate = onScoreUpdate
        PhoneWatchSyncManager.shared.onWatchHoleChanged = onHoleChanged
    }

    private static func sanitizeScoresByHole(_ raw: [Int: [Int: Int]]?) -> [Int: [Int: Int]]? {
        guard let raw, !raw.isEmpty else { return nil }
        var cleaned: [Int: [Int: Int]] = [:]
        for (hole, playerMap) in raw where (1...18).contains(hole) {
            var validPlayers: [Int: Int] = [:]
            for (playerId, strokes) in playerMap where playerId > 0 && (1...18).contains(strokes) {
                validPlayers[playerId] = strokes
            }
            if !validPlayers.isEmpty {
                cleaned[hole] = validPlayers
            }
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractMeters(
        from holesSnapshot: [[String: Any]]?,
        holeNumber: Int
    ) -> (front: Int?, center: Int?, back: Int?) {
        guard let holesSnapshot,
              let match = holesSnapshot.first(where: {
                  let num = ($0["hole_number"] as? Int) ?? ($0["holeNumber"] as? Int) ?? ($0["hole"] as? Int)
                  return num == holeNumber
              }) else {
            return (nil, nil, nil)
        }
        return (
            validMeters(intValue(match, keys: ["frontMeters", "front_meters", "front"])),
            validMeters(intValue(match, keys: ["centerMeters", "center_meters", "center"])),
            validMeters(intValue(match, keys: ["backMeters", "back_meters", "back"]))
        )
    }

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let v = dict[key] as? Int { return v }
            if let n = dict[key] as? NSNumber { return n.intValue }
            if let s = dict[key] as? String, let v = Int(s) { return v }
        }
        return nil
    }

    private static func validMeters(_ value: Int?) -> Int? {
        guard let value, value > 0, value < 50000 else { return nil }
        return value
    }

    private func computedMeters(from location: CLLocation?, to coordinate: CLLocationCoordinate2D?) -> Int? {
        guard let location, let coordinate else { return nil }
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let meters = Int(location.distance(from: target).rounded())
        guard meters > 0, meters < 50000 else { return nil }
        return meters
    }
}
