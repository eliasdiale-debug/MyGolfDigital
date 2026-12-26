//
//  SceneDelegate.swift
//  MyGolf Digital
//
//  Created by Elias Diale on 2026/09/22.
//

import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    // MARK: - Scene lifecycle

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        // If using a storyboard, UIKit automatically initialises and attaches `window`
        // to the supplied UIWindowScene. Nothing else is required here.
        guard scene is UIWindowScene else { return }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        // Called when the scene is released by the system.
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        // Restart any tasks that were paused (or not yet started) while the scene was inactive.
        // If you ever need to refresh Watch state on foreground, this is a good place.
        // PhoneWatchSyncManager.shared.forceContextPush()  // uncomment if you add that method
    }

    func sceneWillResignActive(_ scene: UIScene) {
        // Called when the scene is about to move to an inactive state.
        // e.g. an incoming phone call, or the user swiping up to go to the app switcher.
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        // Undo any changes made when entering the background.
        // If your WCSession delegate needs a nudge on foreground, you can call:
        // _ = PhoneWatchSyncManager.shared
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Save any state that can be restored the next time the scene connects.
        // If your OfflineScoreStore or SyncEngine needs to flush on background, do it here.
    }

    // MARK: - URL handling

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        // Handle deep links, e.g. mygolf-digital:// or universal links.
        guard let url = URLContexts.first?.url else { return }
        // Forward into the WebView if needed:
        // if let webView = (window?.rootViewController as? ViewController)?.webView {
        //     webView.load(URLRequest(url: url))
        // }
        _ = url
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        // Handle universal links / Handoff.
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL else { return }
        // Forward into the WebView if needed:
        // if let webView = (window?.rootViewController as? ViewController)?.webView {
        //     webView.load(URLRequest(url: url))
        // }
        _ = url
    }
}
