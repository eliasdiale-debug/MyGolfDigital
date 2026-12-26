//
//  WatchModels.swift
//  MyGolf Digital
//
//  Created by Elias Diale on 2026/12/22.
//

import Foundation
import CoreLocation

struct HoleGPSPoint: Codable, Identifiable {
    let id: UUID
    let holeNumber: Int
    let frontCoordinate: CLLocationCoordinate2D?
    let centerCoordinate: CLLocationCoordinate2D?
    let backCoordinate: CLLocationCoordinate2D?

    enum CodingKeys: String, CodingKey {
        case id
        case holeNumber
        case frontLat, frontLng
        case centerLat, centerLng
        case backLat, backLng
    }

    init(
        id: UUID = UUID(),
        holeNumber: Int,
        frontCoordinate: CLLocationCoordinate2D? = nil,
        centerCoordinate: CLLocationCoordinate2D? = nil,
        backCoordinate: CLLocationCoordinate2D? = nil
    ) {
        self.id = id
        self.holeNumber = holeNumber
        self.frontCoordinate = frontCoordinate
        self.centerCoordinate = centerCoordinate
        self.backCoordinate = backCoordinate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        holeNumber = try container.decode(Int.self, forKey: .holeNumber)

        if let lat = try container.decodeIfPresent(Double.self, forKey: .frontLat),
           let lng = try container.decodeIfPresent(Double.self, forKey: .frontLng) {
            frontCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        } else {
            frontCoordinate = nil
        }

        if let lat = try container.decodeIfPresent(Double.self, forKey: .centerLat),
           let lng = try container.decodeIfPresent(Double.self, forKey: .centerLng) {
            centerCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        } else {
            centerCoordinate = nil
        }

        if let lat = try container.decodeIfPresent(Double.self, forKey: .backLat),
           let lng = try container.decodeIfPresent(Double.self, forKey: .backLng) {
            backCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        } else {
            backCoordinate = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(holeNumber, forKey: .holeNumber)
        try container.encodeIfPresent(frontCoordinate?.latitude, forKey: .frontLat)
        try container.encodeIfPresent(frontCoordinate?.longitude, forKey: .frontLng)
        try container.encodeIfPresent(centerCoordinate?.latitude, forKey: .centerLat)
        try container.encodeIfPresent(centerCoordinate?.longitude, forKey: .centerLng)
        try container.encodeIfPresent(backCoordinate?.latitude, forKey: .backLat)
        try container.encodeIfPresent(backCoordinate?.longitude, forKey: .backLng)
    }
}

struct WatchRoundState: Codable {
    var courseName: String
    var holeNumber: Int
    var currentScore: Int
    var frontYards: Int?
    var centerYards: Int?
    var backYards: Int?
}
