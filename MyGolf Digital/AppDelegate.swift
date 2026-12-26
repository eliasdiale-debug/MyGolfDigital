import UIKit
import UserNotifications
import RevenueCat

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        #if DEBUG
        Purchases.logLevel = .debug
        #endif
        Purchases.configure(withAPIKey: "appl_mtOpkjWaXmqePHDYBrYqKCmnbEl")

        UNUserNotificationCenter.current().delegate = self

        _ = PhoneWatchSyncManager.shared

        PhoneWatchSyncManager.shared.onWatchScoreUpdate = { hole, playerId, score in
            Diagnostics.shared.log(
                "Watch score update -> Hole \(hole), playerId=\(playerId.map(String.init) ?? "self"): \(score)"
            )

            Task { @MainActor in
                let lastGameId = UserDefaults.standard.integer(forKey: "mgd_watch_last_game_id")
                guard lastGameId > 0,
                      let game = try? OfflineScoreStore.shared.cachedGame(gameId: lastGameId) else {
                    Diagnostics.shared.log("Watch score skipped: no cached game for gameId=\(lastGameId)")
                    return
                }

                let actorMemberId = game.fourballMemberIds.first ?? 0
                let targetMemberId = (playerId ?? 0) > 0 ? (playerId ?? actorMemberId) : actorMemberId

                guard actorMemberId > 0,
                      targetMemberId > 0,
                      let pairingId = Self.firstPairingId(from: game.myPairingsJSON) else {
                    Diagnostics.shared.log("Watch score skipped: missing actorMemberId or pairingId for game=\(lastGameId)")
                    return
                }

                let row = OfflineScore(
                    pairingId: pairingId,
                    adhocGameId: game.gameId,
                    memberId: targetMemberId,
                    actorMemberId: actorMemberId,
                    fourballMemberIds: game.fourballMemberIds,
                    holeNumber: hole,
                    strokes: score,
                    isLady: false,
                    guestId: nil
                )

                do {
                    try OfflineScoreStore.shared.enqueue(row)
                    Diagnostics.shared.log(
                        "Watch score enqueued game=\(game.gameId) pairing=\(pairingId) hole=\(hole) memberId=\(targetMemberId) strokes=\(score)"
                    )
                } catch {
                    Diagnostics.shared.log("Watch score enqueue FAIL: \(error)")
                }
            }
        }

        // Cold start from a notification tap: iOS passes the notification
        // payload in launchOptions. Forward it to PushManager so the deep
        // link is loaded once the WebView is ready. PushManager buffers the
        // request if the WebView doesn't exist yet, and replays it inside
        // attach(to:).
        if let remoteNotification = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
            Diagnostics.shared.log("AppDelegate cold start from notification")
            PushManager.shared.handleNotificationTap(userInfo: remoteNotification)
        }

        return true
    }

    private static func firstPairingId(from myPairingsJSON: String) -> Int? {
        guard let data = myPairingsJSON.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = array.first else {
            return nil
        }
        if let id = first["pairingId"] as? Int { return id }
        if let id = first["pairing_id"] as? Int { return id }
        if let id = first["id"] as? Int { return id }
        return nil
    }

    // MARK: - URL handling (mygolfdigital:// scheme)

    /// Handles URLs delivered to the app, either by the system opening a
    /// mygolfdigital:// link or by our own code (PushManager) forwarding one.
    /// iOS calls this when the app is running or was cold-started by a URL.
    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        Diagnostics.shared.log("AppDelegate open url \(url)")
        PushManager.shared.handleDeepLink(url: url)
        return true
    }

    // MARK: - UISceneSession Lifecycle

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        // A scene may be connecting because the app was launched with a URL
        // (e.g. a mygolfdigital:// link from a notification on iOS 13+). If
        // so, forward it to PushManager — otherwise the URL is dropped.
        for connectionOption in options.urlContexts {
            Diagnostics.shared.log("AppDelegate scene connecting with url \(connectionOption.url)")
            PushManager.shared.handleDeepLink(url: connectionOption.url)
        }
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }

    func application(
        _ application: UIApplication,
        didDiscardSceneSessions sceneSessions: Set<UISceneSession>
    ) {
        // No-op.
    }

    // MARK: - Remote notification registration

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        PushManager.shared.didFailToRegister(error: error)
    }

    // MARK: - Silent push handling

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Diagnostics.shared.log("AppDelegate didReceiveRemoteNotification")
        completionHandler(.newData)
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension AppDelegate: UNUserNotificationCenterDelegate {

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        PushManager.shared.handleNotificationTap(userInfo: userInfo)
        completionHandler()
    }
}
