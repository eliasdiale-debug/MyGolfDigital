//
//  ContentView.swift
//  MyGolfWatch Watch App
//

import SwiftUI
import CoreLocation
import MapKit
import WatchKit

extension Notification.Name {
    static let golfWatchHoleDidChange = Notification.Name("golfWatchHoleDidChange")
    static let golfWatchScoreDidCommit = Notification.Name("golfWatchScoreDidCommit")
}

struct ContentView: View {
    private struct ScoreLock {
        let hole: Int
        let score: Int?
        let seq: Int
        let expiresAt: Date
    }

    @StateObject private var manager = GolfWatchManager.shared

    @State private var selectedTab: Int = 0
    @State private var localHoleOverride: Int? = nil
    @State private var lastOutgoingHole: Int = 0
    @State private var draftScore: Int? = nil
    @State private var draftPlayerId: Int? = nil
    @State private var commitWorkItem: DispatchWorkItem?
    @State private var autoAdvanceWorkItem: DispatchWorkItem?
    @State private var isMapInspecting: Bool = false
    @State private var scoreSeq: Int = 0
    @State private var pendingScoreLocks: [Int: ScoreLock] = [:]

    private let appGreen = Color(red: 0.09, green: 0.64, blue: 0.29)
    private let appDarkGreen = Color(red: 0.03, green: 0.14, blue: 0.07)
    private let appGold = Color(red: 0.96, green: 0.78, blue: 0.08)
    private let parWhite = Color.white
    private let backRed = Color(red: 0.93, green: 0.15, blue: 0.35)
    private let bogeyLightRed = Color(red: 0.96, green: 0.36, blue: 0.36)
    private let doubleDarkRed = Color(red: 0.68, green: 0.06, blue: 0.06)

    private var activeHole: Int {
        let h = localHoleOverride ?? manager.holeNumber
        return (1...18).contains(h) ? h : 1
    }

    var body: some View {
        Group {
            if manager.hasActiveRound {
                TabView(selection: $selectedTab) {
                    mapDistancesView
                        .tag(0)

                    scoringView
                        .tag(1)
                }
                .tabViewStyle(.page(indexDisplayMode: .automatic))
            } else {
                idleProfileView
            }
        }
        .onAppear {
            lastOutgoingHole = manager.holeNumber
            manager.startLocationUpdates()
            manager.requestLatestState()
            syncDraftToSelectedPlayer()
        }
        .onReceive(NotificationCenter.default.publisher(for: .golfWatchHoleDidChange)) { note in
            guard (note.userInfo?["source"] as? String) != "watch",
                  let incomingHole = note.userInfo?["hole"] as? Int,
                  (1...18).contains(incomingHole) else { return }
            autoAdvanceWorkItem?.cancel()
            autoAdvanceWorkItem = nil
            pendingScoreLocks = pendingScoreLocks.filter { $0.value.hole == incomingHole }
            localHoleOverride = incomingHole
            lastOutgoingHole = incomingHole
            syncDraftToSelectedPlayer()
        }
        .onChange(of: selectedTab) { _, _ in
            isMapInspecting = false
            performBackgroundSave(source: "tab_switch", playSuccessHaptic: false)
            WKInterfaceDevice.current().play(.directionUp)
        }
        .onChange(of: manager.holeNumber) { _, newHole in
            guard (1...18).contains(newHole) else { return }
            if let override = localHoleOverride, override != newHole {
                return
            }
            autoAdvanceWorkItem?.cancel()
            autoAdvanceWorkItem = nil
            pendingScoreLocks = pendingScoreLocks.filter { $0.value.hole == newHole }
            localHoleOverride = nil
            commitWorkItem?.cancel()
            commitWorkItem = nil
            syncDraftToSelectedPlayer()
            if newHole != lastOutgoingHole {
                lastOutgoingHole = newHole
                syncHoleWithPhone(newHole)
            }
        }
        .onChange(of: manager.selectedPlayer?.id) { _, _ in
            syncDraftToSelectedPlayer()
        }
        .onChange(of: manager.selectedPlayer?.score) { _, newScore in
            guard let activeId = manager.selectedPlayer?.id else { return }
            let cleaned = normalizedScore(newScore)
            if let lock = pendingScoreLocks[activeId], Date() < lock.expiresAt, lock.hole == activeHole {
                if cleaned != lock.score {
                    dispatchScoreCommit(playerId: activeId, score: lock.score, source: "lock_reassert", seq: lock.seq)
                }
                return
            }
            if commitWorkItem == nil {
                draftScore = manager.hasExplicitScore(hole: activeHole, playerId: activeId) ? cleaned : nil
            }
        }
    }

    // MARK: - Idle Screen (No Active Game)
    private var idleProfileView: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 2)

            profileAvatarView
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(appGold, lineWidth: 2)
                )
                .shadow(color: .black.opacity(0.6), radius: 4)

            Text(manager.profileName.isEmpty ? "Welcome" : manager.profileName)
                .font(.system(size: 16, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            if let hi = manager.handicapIndex {
                Text(String(format: "HI %.1f", hi))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(appGold)
            }

            Text("Open a round on your phone to start scoring")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)

            Button {
                manager.requestLatestState()
                WKInterfaceDevice.current().play(.click)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                    Text("Refresh")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(appGreen))
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            Spacer(minLength: 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                colors: [appDarkGreen, Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
    }

    @ViewBuilder
    private var profileAvatarView: some View {
        if let data = manager.profileAvatarData,
           let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
        } else if let urlString = manager.profileAvatarUrl,
                  let url = URL(string: urlString) {
            AsyncImage(url: url) { image in
                image
                    .resizable()
                    .scaledToFill()
            } placeholder: {
                profilePlaceholderIcon
            }
        } else {
            profilePlaceholderIcon
        }
    }

    private var profilePlaceholderIcon: some View {
        ZStack {
            Circle().fill(appGreen.opacity(0.28))
            Image(systemName: "person.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(appGold)
        }
    }

    // MARK: - Page 1: Satellite Map & Distances
    private var mapDistancesView: some View {
        ZStack(alignment: .top) {
            HoleMapView(
                holeNumber: activeHole,
                tee: manager.teeCoordinate,
                front: manager.frontCoordinate,
                center: manager.centerCoordinate,
                back: manager.backCoordinate,
                userLocation: manager.userLocationCoordinate,
                hazards: manager.hazards,
                isInteractive: isMapInspecting,
                appGreen: appGreen,
                appGold: appGold,
                onUserPanZoom: {
                    if !isMapInspecting {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isMapInspecting = true
                        }
                    }
                }
            )
            .allowsHitTesting(isMapInspecting)
            .ignoresSafeArea()

            VStack(spacing: 4) {
                holeHeaderCluster()
                    .zIndex(100)

                HoleProgressBar(currentHole: activeHole, activeColor: appGold)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        distanceRow(dotColor: backRed, meters: manager.backMeters)
                        distanceRow(dotColor: appGold, meters: manager.centerMeters)
                        distanceRow(dotColor: parWhite, meters: manager.frontMeters)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 15)
                            .fill(Color.black.opacity(0.84))
                            .overlay(
                                RoundedRectangle(cornerRadius: 15)
                                    .stroke(Color.white.opacity(0.24), lineWidth: 1)
                            )
                    )
                    .allowsHitTesting(false)

                    Spacer(minLength: 0)

                    Button {
                        WKInterfaceDevice.current().play(.click)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isMapInspecting = true
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "map")
                                .font(.system(size: 10, weight: .bold))
                            Text("Map")
                                .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.black.opacity(0.86)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 2)
                .zIndex(80)

                Spacer(minLength: 2)

                HStack(spacing: 6) {
                    Image(systemName: "figure.golf")
                        .font(.system(size: 13, weight: .black))
                        .foregroundStyle(appGreen)

                    Text(manager.recommendedClub.meters > 0 ? "\(manager.recommendedClub.meters)m" : "--")
                        .font(.system(size: 15, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer(minLength: 2)

                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                        Text(manager.recommendedClub.name == "--" ? "Club" : manager.recommendedClub.name)
                            .font(.system(size: 12, weight: .black, design: .rounded))
                            .foregroundStyle(.black)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(appGold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.92))
                        .overlay(Capsule().stroke(appGreen, lineWidth: 1.5))
                )
                .allowsHitTesting(false)
                .padding(.horizontal, 2)
            }
            .padding(.horizontal, 4)
            .padding(.top, 0)
            .padding(.bottom, 4)
            .opacity(isMapInspecting ? 0.0 : 1.0)
            .allowsHitTesting(!isMapInspecting)

            if isMapInspecting {
                inspectingOverlay
                    .zIndex(200)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Page 2: Scoring
    private var scoringView: some View {
        ZStack(alignment: .top) {
            backgroundMapLayer(dimOpacity: isMapInspecting ? 0.0 : 0.68)

            VStack(spacing: 6) {
                holeHeaderCluster()
                    .zIndex(100)

                if manager.players.isEmpty {
                    Spacer()
                    Text("Waiting for players...")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                } else {
                    let fourPlayers = Array(manager.players.prefix(4))
                    let row1 = Array(fourPlayers.prefix(2))
                    let row2 = Array(fourPlayers.dropFirst(2).prefix(2))

                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            ForEach(row1) { player in
                                playerTileButton(
                                    id: player.id,
                                    name: player.name,
                                    score: player.score
                                )
                            }
                        }

                        if !row2.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(row2) { player in
                                    playerTileButton(
                                        id: player.id,
                                        name: player.name,
                                        score: player.score
                                    )
                                }
                            }
                        }
                    }

                    if let activePlayer = manager.selectedPlayer {
                        let currentValue = effectiveScore(for: activePlayer.id, fallback: activePlayer.score)
                        HStack(spacing: 0) {
                            Button {
                                stepDraftScore(by: -1, playerId: activePlayer.id)
                                WKInterfaceDevice.current().play(.click)
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Text(currentValue.map { "\($0)" } ?? "-")
                                .font(.system(size: 24, weight: .heavy, design: .rounded))
                                .foregroundStyle(scoreColor(for: currentValue, par: manager.holePar))
                                .frame(minWidth: 42)
                                .allowsHitTesting(false)

                            Button {
                                stepDraftScore(by: 1, playerId: activePlayer.id)
                                WKInterfaceDevice.current().play(.click)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 15)
                                .fill(Color.black.opacity(0.82))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 15)
                                        .stroke(appGreen.opacity(0.9), lineWidth: 1.5)
                                )
                        )
                        .zIndex(50)
                    }

                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 0)
            .padding(.bottom, 2)
            .opacity(isMapInspecting ? 0.0 : 1.0)
            .allowsHitTesting(!isMapInspecting)

            if isMapInspecting {
                inspectingOverlay
                    .zIndex(200)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var inspectingOverlay: some View {
        VStack {
            holeHeaderCluster()
                .padding(.horizontal, 4)
                .zIndex(210)

            Spacer()

            inspectingBottomBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    private var inspectingBottomBar: some View {
        let centerLabel = manager.centerMeters.map { "\($0)m to Center" } ?? "--m to Center"
        return VStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(appGold)
                    .frame(width: 7, height: 7)
                Text(centerLabel)
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.88))
                    .overlay(Capsule().stroke(appGold.opacity(0.85), lineWidth: 1.2))
            )
            .allowsHitTesting(false)

            Button {
                WKInterfaceDevice.current().play(.click)
                withAnimation(.easeInOut(duration: 0.2)) {
                    isMapInspecting = false
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text("Show Info")
                        .font(.system(size: 11.5, weight: .heavy, design: .rounded))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(appGold))
                .shadow(color: .black.opacity(0.65), radius: 4)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 10)
    }

    // MARK: - Shared Controls & Helpers
    private func holeHeaderCluster() -> some View {
        HStack(alignment: .center, spacing: 2) {
            holeStepButton(delta: -1, size: 34, iconSize: 13)

            Spacer(minLength: 2)

            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    Text("#\(activeHole)")
                        .font(.system(size: 17, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.9), radius: 2)

                    Button {
                        WKInterfaceDevice.current().play(.click)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedTab = selectedTab == 0 ? 1 : 0
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Circle().fill(selectedTab == 0 ? appGold : Color.white.opacity(0.75)).frame(width: 4, height: 4)
                            Circle().fill(selectedTab == 1 ? appGold : Color.white.opacity(0.75)).frame(width: 4, height: 4)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.65)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                parSubtitleRow
            }

            Spacer(minLength: 2)

            holeStepButton(delta: 1, size: 34, iconSize: 13)
        }
        .padding(.horizontal, 2)
    }

    private func normalizedScore(_ raw: Int?) -> Int? {
        guard let raw, (1...18).contains(raw) else { return nil }
        return raw
    }

    private func effectiveScore(for playerId: Int, fallback: Int?) -> Int? {
        if playerId == (draftPlayerId ?? manager.selectedPlayer?.id), commitWorkItem != nil {
            return normalizedScore(draftScore)
        }
        if let lock = pendingScoreLocks[playerId], Date() < lock.expiresAt, lock.hole == activeHole {
            return normalizedScore(lock.score)
        }
        guard manager.hasExplicitScore(hole: activeHole, playerId: playerId) else { return nil }
        return normalizedScore(fallback)
    }

    private func playerTileButton(id: Int, name: String, score: Int?) -> some View {
        let isSelected = id == manager.selectedPlayer?.id
        let shownScore = effectiveScore(for: id, fallback: score)
        return Button {
            performBackgroundSave(source: "player_switch", playSuccessHaptic: false)
            manager.selectedPlayerId = id
            syncDraftToSelectedPlayer()
            WKInterfaceDevice.current().play(.click)
        } label: {
            VStack(spacing: 0) {
                Text(shortName(name))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(shownScore.map { "\($0)" } ?? "-")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(scoreColor(for: shownScore, par: manager.holePar))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(isSelected ? appGreen.opacity(0.42) : Color.black.opacity(0.65))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(
                                isSelected ? appGreen : Color.white.opacity(0.16),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }

    private func holeStepButton(delta: Int, size: CGFloat, iconSize: CGFloat) -> some View {
        let current = activeHole
        let targetHole = min(max(current + delta, 1), 18)
        let disabled = targetHole == current
        return Button {
            guard !disabled else { return }
            navigateToHole(targetHole, delta: delta)
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: iconSize, weight: .heavy))
                .foregroundStyle(disabled ? .white.opacity(0.35) : .white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.black.opacity(0.9)))
                .overlay(Circle().stroke(appGold.opacity(0.85), lineWidth: 1.2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func navigateToHole(_ targetHole: Int, delta: Int) {
        autoAdvanceWorkItem?.cancel()
        autoAdvanceWorkItem = nil
        commitWorkItem?.cancel()
        commitWorkItem = nil

        pendingScoreLocks = pendingScoreLocks.filter { $0.value.hole == targetHole }
        localHoleOverride = targetHole
        lastOutgoingHole = targetHole

        manager.stepHole(by: delta)
        if manager.holeNumber != targetHole {
            let mgr = manager as AnyObject
            let selSet = NSSelectorFromString("setHole:")
            let selSelect = NSSelectorFromString("selectHole:")
            if mgr.responds(to: selSet) {
                _ = mgr.perform(selSet, with: NSNumber(value: targetHole))
            } else if mgr.responds(to: selSelect) {
                _ = mgr.perform(selSelect, with: NSNumber(value: targetHole))
            }
        }

        syncDraftToSelectedPlayer()
        syncHoleWithPhone(targetHole)
        WKInterfaceDevice.current().play(.click)
    }

    private func syncHoleWithPhone(_ hole: Int) {
        guard (1...18).contains(hole) else { return }
        NotificationCenter.default.post(
            name: .golfWatchHoleDidChange,
            object: nil,
            userInfo: ["hole": hole, "source": "watch"]
        )
    }

    private var parSubtitleRow: some View {
        HStack(spacing: 4) {
            (Text("Par ").foregroundStyle(.white) + Text("\(manager.holePar)").foregroundStyle(appGold))
                .font(.system(size: 12.5, weight: .bold, design: .rounded))
            Text("•")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.75))
            (Text("SI ").foregroundStyle(.white) + Text("\(manager.strokeIndex)").foregroundStyle(appGold))
                .font(.system(size: 12.5, weight: .bold, design: .rounded))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.black.opacity(0.5)))
        .allowsHitTesting(false)
    }

    private func distanceRow(dotColor: Color, meters: Int?) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(meters.map { "\($0)m" } ?? "--")
                .font(.system(size: 20, weight: .heavy, design: .rounded))
                .foregroundStyle(dotColor)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
    }

    private func backgroundMapLayer(dimOpacity: Double) -> some View {
        ZStack {
            HoleMapView(
                holeNumber: activeHole,
                tee: manager.teeCoordinate,
                front: manager.frontCoordinate,
                center: manager.centerCoordinate,
                back: manager.backCoordinate,
                userLocation: manager.userLocationCoordinate,
                hazards: manager.hazards,
                isInteractive: false,
                appGreen: appGreen,
                appGold: appGold
            )
            .allowsHitTesting(false)
            .ignoresSafeArea()

            Color.black.opacity(dimOpacity)
                .allowsHitTesting(false)
                .ignoresSafeArea()
        }
    }

    private func stepDraftScore(by delta: Int, playerId: Int) {
        autoAdvanceWorkItem?.cancel()
        autoAdvanceWorkItem = nil
        let base = normalizedScore(draftScore) ?? manager.holePar
        let next = min(max(base + delta, 1), 18)
        draftPlayerId = playerId
        draftScore = next
        recordScoreLock(playerId: playerId, score: next)
        manager.previewScore(for: playerId, score: next)
        scheduleDraftCommit(playerId: playerId, score: next)
    }

    private func syncDraftToSelectedPlayer() {
        guard let active = manager.selectedPlayer else {
            draftPlayerId = nil
            draftScore = nil
            return
        }
        draftPlayerId = active.id
        if let lock = pendingScoreLocks[active.id], Date() < lock.expiresAt, lock.hole == activeHole {
            draftScore = normalizedScore(lock.score)
        } else if manager.hasExplicitScore(hole: activeHole, playerId: active.id) {
            draftScore = normalizedScore(active.score)
        } else {
            draftScore = nil
        }
    }

    private func recordScoreLock(playerId: Int, score: Int?) {
        let cleaned = normalizedScore(score)
        scoreSeq += 1
        pendingScoreLocks[playerId] = ScoreLock(
            hole: activeHole,
            score: cleaned,
            seq: scoreSeq,
            expiresAt: Date().addingTimeInterval(8.0)
        )
    }

    private func dispatchScoreCommit(playerId: Int, score: Int?, source: String, seq: Int) {
        let cleaned = normalizedScore(score)
        manager.commitScore(for: playerId, score: cleaned, source: source)
        NotificationCenter.default.post(
            name: .golfWatchScoreDidCommit,
            object: nil,
            userInfo: [
                "playerId": playerId,
                "hole": activeHole,
                "score": cleaned as Any,
                "source": source,
                "seq": seq
            ]
        )
    }

    private func scheduleDraftCommit(playerId: Int, score: Int?) {
        let cleaned = normalizedScore(score)
        commitWorkItem?.cancel()
        let seq = pendingScoreLocks[playerId]?.seq ?? { scoreSeq += 1; return scoreSeq }()
        let work = DispatchWorkItem { [weak manager] in
            commitWorkItem = nil
            guard let manager else { return }
            manager.commitScore(for: playerId, score: cleaned, source: "stepper")
            NotificationCenter.default.post(
                name: .golfWatchScoreDidCommit,
                object: nil,
                userInfo: [
                    "playerId": playerId,
                    "hole": activeHole,
                    "score": cleaned as Any,
                    "source": "stepper",
                    "seq": seq
                ]
            )
            WKInterfaceDevice.current().play(.success)
            checkAutoAdvanceToNextHole()
        }
        commitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
    }

    private func checkAutoAdvanceToNextHole() {
        autoAdvanceWorkItem?.cancel()
        autoAdvanceWorkItem = nil

        guard activeHole < 18 else { return }
        let fourPlayers = Array(manager.players.prefix(4))
        guard !fourPlayers.isEmpty else { return }

        let allScored = fourPlayers.allSatisfy { player in
            effectiveScore(for: player.id, fallback: player.score) != nil
        }
        guard allScored else { return }

        let targetHole = activeHole + 1
        let work = DispatchWorkItem {
            autoAdvanceWorkItem = nil
            navigateToHole(targetHole, delta: 1)
        }
        autoAdvanceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func performBackgroundSave(source: String, playSuccessHaptic: Bool) {
        commitWorkItem?.cancel()
        commitWorkItem = nil
        guard let playerId = draftPlayerId ?? manager.selectedPlayer?.id else { return }
        guard let target = normalizedScore(draftScore) else { return }
        recordScoreLock(playerId: playerId, score: target)
        let seq = pendingScoreLocks[playerId]?.seq ?? scoreSeq
        dispatchScoreCommit(playerId: playerId, score: target, source: source, seq: seq)
        if playSuccessHaptic {
            WKInterfaceDevice.current().play(.success)
        }
    }

    private func scoreColor(for score: Int?, par: Int) -> Color {
        guard let score = normalizedScore(score) else { return .white.opacity(0.65) }
        let diff = score - par
        if diff <= -2 { return appGold }
        if diff == -1 { return appGreen }
        if diff == 0 { return parWhite }
        if diff == 1 { return bogeyLightRed }
        return doubleDarkRed
    }

    private func shortName(_ name: String) -> String {
        let parts = name.split(separator: " ")
        return parts.first.map(String.init) ?? name
    }
}

// MARK: - Hole Progress Bar
struct HoleProgressBar: View {
    let currentHole: Int
    var activeColor: Color = Color(red: 0.96, green: 0.78, blue: 0.08)
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(1...18, id: \.self) { hole in
                Circle()
                    .fill(color(for: hole))
                    .frame(width: hole == currentHole ? 5.5 : 4, height: hole == currentHole ? 5.5 : 4)
            }
        }
    }
    private func color(for hole: Int) -> Color {
        if hole == currentHole { return activeColor }
        else if hole < currentHole { return Color(red: 0.09, green: 0.64, blue: 0.29) }
        else { return Color.white.opacity(0.28) }
    }
}

// MARK: - Hole Hazard Model
struct HoleHazard: Identifiable {
    enum Kind { case water, bunker, trees }
    let id = UUID()
    let kind: Kind
    let coordinate: CLLocationCoordinate2D
    let radiusMeters: Double
}

// MARK: - Oriented Interactive Satellite Hole Map View (MapKit)
struct HoleMapView: View {
    let holeNumber: Int
    let tee: CLLocationCoordinate2D?
    let front: CLLocationCoordinate2D?
    let center: CLLocationCoordinate2D?
    let back: CLLocationCoordinate2D?
    let userLocation: CLLocationCoordinate2D?
    let hazards: [HoleHazard]
    var isInteractive: Bool = false
    var appGreen: Color = Color(red: 0.09, green: 0.64, blue: 0.29)
    var appGold: Color = Color(red: 0.96, green: 0.78, blue: 0.08)
    var onUserPanZoom: (() -> Void)? = nil

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var userDidPanMap: Bool = false
    @State private var hasCenteredOnce: Bool = false
    @State private var ignoreCameraEventsUntil: Date = .distantPast

    private var modes: MapInteractionModes {
        isInteractive ? [.pan, .zoom] : []
    }

    var body: some View {
        let points = [tee, front, center, back, userLocation].compactMap { $0 }

        ZStack(alignment: .bottomTrailing) {
            if points.isEmpty {
                LinearGradient(
                    colors: [
                        Color(red: 0.04, green: 0.16, blue: 0.08),
                        Color(red: 0.08, green: 0.28, blue: 0.13)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                let routeCoords = computedRoute()

                Map(position: $cameraPosition, interactionModes: modes) {
                    if routeCoords.count >= 2 {
                        MapPolyline(coordinates: routeCoords)
                            .stroke(
                                Color.white.opacity(0.92),
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4])
                            )
                    }

                    ForEach(hazards) { hazard in
                        Annotation("", coordinate: hazard.coordinate) {
                            Circle()
                                .fill(hazardColor(for: hazard.kind).opacity(0.80))
                                .frame(width: 8, height: 8)
                        }
                    }

                    if let f = front {
                        Annotation("", coordinate: f) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 7, height: 7)
                                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                        }
                    }

                    if let c = center {
                        Annotation("", coordinate: c) {
                            Image(systemName: "flag.fill")
                                .font(.system(size: 11, weight: .black))
                                .foregroundStyle(Color(red: 0.93, green: 0.15, blue: 0.35))
                                .shadow(color: .black.opacity(0.9), radius: 2)
                        }
                    }

                    if let b = back {
                        Annotation("", coordinate: b) {
                            Circle()
                                .fill(Color(red: 0.93, green: 0.15, blue: 0.35))
                                .frame(width: 7, height: 7)
                                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                        }
                    }

                    if let golfer = userLocation ?? tee {
                        Annotation("", coordinate: golfer) {
                            GolferMarker(accentColor: appGold)
                        }
                    }
                }
                .mapStyle(.imagery(elevation: .realistic))
                .onMapCameraChange(frequency: .onEnd) { _ in
                    guard isInteractive, hasCenteredOnce, Date() >= ignoreCameraEventsUntil else { return }
                    userDidPanMap = true
                    onUserPanZoom?()
                }
            }

            if isInteractive && userDidPanMap {
                Button {
                    userDidPanMap = false
                    updateCamera(force: true)
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(appGold)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.black.opacity(0.85)))
                        .overlay(Circle().stroke(Color.white.opacity(0.32), lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .padding(.bottom, 50)
            }
        }
        .onAppear {
            updateCamera(force: true)
        }
        .onChange(of: holeNumber) { _, _ in
            userDidPanMap = false
            updateCamera(force: true)
        }
        .onChange(of: center?.latitude) { _, _ in
            updateCamera(force: false)
        }
    }

    private func computedRoute() -> [CLLocationCoordinate2D] {
        let spine = HoleRoutePlanner.inferSpine(tee: tee, front: front, center: center, back: back)
        return HoleRoutePlanner.planRoute(
            user: userLocation,
            tee: tee,
            spine: spine,
            center: center ?? front,
            hazards: hazards
        )
    }

    private func updateCamera(force: Bool) {
        if userDidPanMap && !force { return }
        let points = [tee, front, center, back, userLocation].compactMap { $0 }
        guard !points.isEmpty else { return }

        ignoreCameraEventsUntil = Date().addingTimeInterval(0.6)
        hasCenteredOnce = true

        let targetGreen = center ?? front ?? back
        let origin = tee ?? userLocation

        if let origin, let targetGreen {
            let distMeters = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
                .distance(from: CLLocation(latitude: targetGreen.latitude, longitude: targetGreen.longitude))

            let holeBearing = bearingDegrees(from: origin, to: targetGreen)
            let cameraHeading = wrapDegrees(holeBearing + 28.0)

            let midLat = (origin.latitude + targetGreen.latitude) * 0.5
            let midLng = (origin.longitude + targetGreen.longitude) * 0.5
            let midpoint = CLLocationCoordinate2D(latitude: midLat, longitude: midLng)

            let rightBearing = wrapDegrees(cameraHeading + 90.0)
            let backBearing = wrapDegrees(cameraHeading + 180.0)
            let shiftedLeft = offsetCoordinate(from: midpoint, distanceMeters: max(22, distMeters * 0.14), bearingDegrees: rightBearing)
            let shiftedCenter = offsetCoordinate(from: shiftedLeft, distanceMeters: max(14, distMeters * 0.06), bearingDegrees: backBearing)

            let cameraDistance = max(240.0, min(950.0, distMeters * 2.15))

            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: shiftedCenter,
                    distance: cameraDistance,
                    heading: cameraHeading,
                    pitch: 0
                )
            )
            return
        }

        if let only = points.first {
            cameraPosition = .camera(
                MapCamera(centerCoordinate: only, distance: 260, heading: 28, pitch: 0)
            )
        }
    }

    private func bearingDegrees(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let dLon = (to.longitude - from.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return wrapDegrees(atan2(y, x) * 180 / .pi)
    }

    private func offsetCoordinate(
        from coord: CLLocationCoordinate2D,
        distanceMeters: Double,
        bearingDegrees: Double
    ) -> CLLocationCoordinate2D {
        let radius = 6_378_137.0
        let brng = bearingDegrees * .pi / 180
        let lat1 = coord.latitude * .pi / 180
        let lon1 = coord.longitude * .pi / 180
        let dR = distanceMeters / radius

        let lat2 = asin(sin(lat1) * cos(dR) + cos(lat1) * sin(dR) * cos(brng))
        let lon2 = lon1 + atan2(sin(brng) * sin(dR) * cos(lat1), cos(dR) - sin(lat1) * sin(lat2))

        return CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi)
    }

    private func wrapDegrees(_ deg: Double) -> Double {
        let mod = deg.truncatingRemainder(dividingBy: 360.0)
        return mod < 0 ? mod + 360.0 : mod
    }

    private func hazardColor(for kind: HoleHazard.Kind) -> Color {
        switch kind {
        case .water: return Color(red: 0.18, green: 0.55, blue: 0.85)
        case .bunker: return Color(red: 0.95, green: 0.90, blue: 0.72)
        case .trees: return Color(red: 0.14, green: 0.38, blue: 0.14)
        }
    }
}

struct GolferMarker: View {
    var accentColor: Color = Color(red: 0.96, green: 0.78, blue: 0.08)
    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.65)).frame(width: 18, height: 18)
            Image(systemName: "location.north.fill")
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(accentColor)
        }
    }
}

// MARK: - Intuitive Route Planner
enum HoleRoutePlanner {
    static func inferSpine(
        tee: CLLocationCoordinate2D?,
        front: CLLocationCoordinate2D?,
        center: CLLocationCoordinate2D?,
        back: CLLocationCoordinate2D?
    ) -> [CLLocationCoordinate2D] {
        guard let tee, let target = center ?? front ?? back else {
            return [tee, center, front, back].compactMap { $0 }
        }
        var mid = midpoint(tee, target)
        if let f = front, let b = back {
            let greenDir = direction(from: f, to: b)
            let heading = direction(from: tee, to: target)
            let perp = perpendicular(heading)
            let bend = dot(perp, greenDir) >= 0 ? 1.0 : -1.0
            let dist = distanceMeters(tee, target)
            mid = offset(mid, meters: min(30, dist * 0.08), direction: scale(perp, bend))
        }
        return [tee, mid, target]
    }

    static func planRoute(
        user: CLLocationCoordinate2D?,
        tee: CLLocationCoordinate2D?,
        spine: [CLLocationCoordinate2D],
        center: CLLocationCoordinate2D?,
        hazards: [HoleHazard]
    ) -> [CLLocationCoordinate2D] {
        guard let target = center else { return [] }
        let start = user ?? tee
        guard let start else { return [] }

        var route: [CLLocationCoordinate2D] = []
        let useSpine = spine.count >= 2
        let nearestIdx = useSpine ? nearestSpineIndex(to: start, spine: spine) : 0

        route.append(start)
        if useSpine {
            route.append(spine[nearestIdx])
            for i in (nearestIdx + 1)..<spine.count { route.append(spine[i]) }
        }
        route.append(target)

        let dense = subdivide(route, steps: 5)
        var result = dense.map { pushAway(from: $0, hazards: hazards) }
        if !result.isEmpty {
            result[0] = start
            result[result.count - 1] = target
        }
        return result
    }

    private static func nearestSpineIndex(to p: CLLocationCoordinate2D, spine: [CLLocationCoordinate2D]) -> Int {
        var best = 0
        var bestD = Double.greatestFiniteMagnitude
        for (i, c) in spine.enumerated() {
            let d = distanceMeters(p, c)
            if d < bestD { bestD = d; best = i }
        }
        return best
    }

    private static func subdivide(_ coords: [CLLocationCoordinate2D], steps: Int) -> [CLLocationCoordinate2D] {
        guard coords.count >= 2 else { return coords }
        var out: [CLLocationCoordinate2D] = []
        for i in 0..<(coords.count - 1) {
            let a = coords[i], b = coords[i + 1]
            for s in 0..<steps {
                let t = Double(s) / Double(steps)
                out.append(CLLocationCoordinate2D(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t
                ))
            }
        }
        if let last = coords.last { out.append(last) }
        return out
    }

    private static func pushAway(from point: CLLocationCoordinate2D, hazards: [HoleHazard]) -> CLLocationCoordinate2D {
        var lat = point.latitude, lng = point.longitude
        for h in hazards {
            let d = distanceMeters(point, h.coordinate)
            let safe = h.radiusMeters + 25
            if d < safe, d > 0.01 {
                let dLat = (point.latitude - h.coordinate.latitude) / (d / 111_000.0)
                let dLng = (point.longitude - h.coordinate.longitude) / (d / (111_000.0 * cos(point.latitude * .pi / 180)))
                let push = (safe - d) / 111_000.0
                lat += dLat * push
                lng += dLng * push
            }
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func midpoint(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
    }

    private static func direction(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> (Double, Double) {
        let dx = (b.longitude - a.longitude) * cos(a.latitude * .pi / 180)
        let dy = b.latitude - a.latitude
        let len = max(hypot(dx, dy), 1e-9)
        return (dx / len, dy / len)
    }

    private static func perpendicular(_ v: (Double, Double)) -> (Double, Double) { (-v.1, v.0) }
    private static func dot(_ a: (Double, Double), _ b: (Double, Double)) -> Double { a.0 * b.0 + a.1 * b.1 }
    private static func scale(_ v: (Double, Double), _ s: Double) -> (Double, Double) { (v.0 * s, v.1 * s) }

    private static func offset(_ p: CLLocationCoordinate2D, meters: Double, direction: (Double, Double)) -> CLLocationCoordinate2D {
        let dLat = direction.1 * meters / 111_000.0
        let dLng = direction.0 * meters / (111_000.0 * cos(p.latitude * .pi / 180))
        return CLLocationCoordinate2D(latitude: p.latitude + dLat, longitude: p.longitude + dLng)
    }

    private static func distanceMeters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let la = CLLocation(latitude: a.latitude, longitude: a.longitude)
        let lb = CLLocation(latitude: b.latitude, longitude: b.longitude)
        return la.distance(from: lb)
    }
}

#Preview {
    ContentView()
}
