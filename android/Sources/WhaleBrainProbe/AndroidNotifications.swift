#if SKIP
import Foundation

enum AndroidNotificationAuthorization: Int {
  case notDetermined = 0
  case denied = 1
  case authorized = 2
  case provisional = 3
  case ephemeral = 4
}

enum AndroidNotificationOption { case alert, sound, badge }
enum AndroidNotificationSound { case `default` }

struct AndroidNotificationSettings {
  let authorizationStatus: AndroidNotificationAuthorization
}

final class AndroidNotificationContent {
  var title = ""
  var body = ""
  var sound: AndroidNotificationSound?
  var categoryIdentifier = ""
  var userInfo: [String: Any] = [:]

  init() {}

  init(title: String, epoch: Int) {
    self.title = title
    self.userInfo = ["fire_epoch": epoch]
  }
}

struct AndroidNotificationTrigger {
  let timeInterval: TimeInterval
  let repeats: Bool
}

struct AndroidNotificationRequest {
  let identifier: String
  let content: AndroidNotificationContent
  let trigger: AndroidNotificationTrigger?
}

final class AndroidNotificationCenter {
  private static let shared = AndroidNotificationCenter()
  static func current() -> AndroidNotificationCenter { shared }

  func notificationSettings() async -> AndroidNotificationSettings {
    // SKIP REPLACE: val status = AndroidNotificationPlatform.status(ProcessInfo.processInfo.androidContext)
    let status = 0
    return AndroidNotificationSettings(authorizationStatus:
      AndroidNotificationAuthorization(rawValue: status) ?? AndroidNotificationAuthorization.denied)
  }

  func requestAuthorization(options: [AndroidNotificationOption]) async throws -> Bool {
    // SKIP REPLACE: return@run AndroidNotificationPlatform.requestPermission(ProcessInfo.processInfo.androidContext)
    return false
  }

  static func openSettings() {
    // SKIP REPLACE: AndroidNotificationPlatform.openSettings(ProcessInfo.processInfo.androidContext)
    return
  }

  func pendingNotificationRequests() async -> [AndroidNotificationRequest] {
    /* SKIP REPLACE:
    return@run Array(AndroidNotificationPlatform.pending(ProcessInfo.processInfo.androidContext).map {
        AndroidNotificationRequest(it.id, AndroidNotificationContent(it.title, it.epoch.toInt()), null)
    })
    */
    return []
  }

  func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
    // SKIP REPLACE: identifiers.collection.forEach { AndroidNotificationPlatform.cancel(ProcessInfo.processInfo.androidContext, it) }
    return
  }

  func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
    // SKIP REPLACE: identifiers.collection.forEach { AndroidNotificationPlatform.cancelDelivered(ProcessInfo.processInfo.androidContext, it) }
    return
  }

  func add(_ request: AndroidNotificationRequest) async throws {
    let info = request.content.userInfo
    let time = Date().timeIntervalSince1970 + (request.trigger?.timeInterval ?? 0.0)
    // SKIP REPLACE: val epoch = (info["fire_epoch"] as? Int)?.toLong() ?: kotlin.math.ceil(time).toLong()
    let epoch = info["fire_epoch"] as? Int ?? Int(time.rounded(.up))
    let taskID = info["task_id"] as? Int ?? 0
    let digestID = info["wb_daily_digest"] as? String
    let server = info["wb_server"] as? String ?? ""
    // SKIP REPLACE: AndroidNotificationPlatform.schedule(ProcessInfo.processInfo.androidContext, request.identifier, epoch, request.content.title, request.content.body, taskID, digestID, server)
    return
  }
}

enum AndroidNotificationHooks {
  static func configureDigestBackground(_ enabled: Bool) {
    // SKIP REPLACE: AndroidNotificationPlatform.configureDigestBackground(ProcessInfo.processInfo.androidContext, enabled)
    return
  }

  static func refreshDigest() async {
    let digest = DailyDigest.shared
    guard digest.enabled else { return }
    let store = HealthStore()
    store.restoreCache()
    await digest.refresh(store: store)
  }

  static func install() {
    /* SKIP REPLACE:
    AndroidNotificationPlatform.installHooks(
        context = ProcessInfo.processInfo.androidContext,
        digestEnabled = DailyDigest.shared.enabled,
        record = { server, task, action ->
            NotificationActionQueue.shared.record(taskID = task, action = action, sourceServer = server)
        },
        flush = {
            NotificationActionQueue.shared.flush()
            NotificationActionQueue.shared.hasPendingForCurrentServer()
        },
        open = { id -> DailyDigest.shared.open(id) },
        refresh = { AndroidNotificationHooks.refreshDigest() }
    )
    */
    configureDigestBackground(DailyDigest.shared.enabled)
  }
}
#endif
