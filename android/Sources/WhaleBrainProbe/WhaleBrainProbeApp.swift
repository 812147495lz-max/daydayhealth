import Foundation
import OSLog
import SwiftUI

/// A logger for the WhaleBrainProbe module.
let logger: Logger = Logger(subsystem: "org.daydayhealth.app", category: "WhaleBrainProbe")

/// The shared top-level view for the app, loaded from the platform-specific App delegates below.
///
/// The default implementation merely loads the `ContentView` for the app and logs a message.
public struct WhaleBrainProbeRootView: View {
    @StateObject private var store = HealthStore()
    @StateObject private var backup = AppBackup()
    #if SKIP
    @StateObject private var healthArchive: AndroidHealthAuthorization = AndroidHealthAuthorization.shared
    #else
    @StateObject private var healthArchive = AppleHealthArchiveSync.shared
    #endif
    @StateObject private var digest: DailyDigest = DailyDigest.shared
    @Environment(\.scenePhase) private var scenePhase: ScenePhase

    public init() {}

    public var body: some View {
      Group {
        if let credentials = store.forcedPasswordCredentials {
          NavigationStack {
            FNOSPasswordSettings(store: store, credentials: credentials, required: true)
          }
        } else {
          ContentView(store: store)
            .id(backup.revision)
        }
      }
      .environmentObject(backup)
      .environmentObject(digest)
      .environmentObject(healthArchive)
      .task(id: scenePhase) {
        guard scenePhase == ScenePhase.active else { return }
        await healthArchive.requestInitialAuthorization()
      }
      .sheet(item: $digest.openedReport) { DailyDigestDetail(report: $0) }
      .task(id: scenePhase) {
        guard scenePhase == ScenePhase.active else { return }
        digest.loadLatest()
        while !Task.isCancelled {
          await digest.refresh(store: store)
          let delay = digest.foregroundRefreshDelay()
          do { try await Task.sleep(for: Duration.seconds(delay)) } catch { return }
        }
      }
      .task(id: scenePhase) {
        if scenePhase == ScenePhase.active { await backup.automaticBackup() }
      }
      #if !targetEnvironment(macCatalyst)
      // Android notification jobs are registered by AndroidNotificationHooks.
      #endif
    }
}

/// Global application delegate functions.
///
/// These functions can update a shared observable object to communicate app state changes to interested views.
public final class WhaleBrainProbeAppDelegate : Sendable {
    public static let shared = WhaleBrainProbeAppDelegate()

    private init() {
    }

    public func onInit() {
        UserDefaults.standard.removeObject(forKey: "wbFNOSLoginRetryAfter")
        #if SKIP
        AndroidNotificationHooks.install()
        #endif
    }

    public func onLaunch() {
        logger.debug("onLaunch")
    }

    public func onResume() {
        logger.debug("onResume")
    }

    public func onPause() {
        logger.debug("onPause")
    }

    public func onStop() {
        logger.debug("onStop")
    }

    public func onDestroy() {
        logger.debug("onDestroy")
    }

    public func onLowMemory() {
        logger.debug("onLowMemory")
    }
}
