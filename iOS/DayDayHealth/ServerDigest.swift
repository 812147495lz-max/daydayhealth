import CryptoKit
import Foundation
import SwiftUI
import UserNotifications

// MARK: - 后台日报（服务器生成）的数据模型
// 接口约定见后端《日报前端接入》：正文只从 content 读，不与本机 wbDailyDigestReports 混写。

struct ServerDigestSettings: Codable, Equatable {
  var provider: String
  var base_url: String
  var model: String
  var hour: Int
  var timezone: String
  var enabled: Bool
  var created_at: String? = nil
  var updated_at: String? = nil

  static let `default` = ServerDigestSettings(
    provider: "openai", base_url: "https://api.openai.com/v1", model: "gpt-4o-mini",
    hour: 6, timezone: "Asia/Shanghai", enabled: true)

  /// PUT 只发这 6 个字段；created_at/updated_at 是服务端回填的，不发。
  struct PutBody: Encodable {
    let provider: String
    let base_url: String
    let model: String
    let hour: Int
    let timezone: String
    let enabled: Bool
  }

  var putBody: PutBody {
    PutBody(provider: provider, base_url: base_url, model: model,
            hour: hour, timezone: timezone, enabled: enabled)
  }
}

struct ServerDigestProvider: Codable, Identifiable, Equatable {
  let id: String
  let name: String
  let base_url: String
  let model: String
  let default_model: String
  let models: [String]
  let notes: String
  let openai_compatible: Bool
}

struct ServerDigest: Codable, Identifiable, Equatable {
  let digest_date: String
  let status: String
  let content: String?
  let error: String?
  let attempts: Int
  let next_attempt_at: String?
  let provider: String?
  let model: String?
  let generated_at: String?
  let created_at: String?
  let updated_at: String?

  var id: String { digest_date }

  var statusText: String {
    switch status {
    case "pending": return "今日待生成"
    case "generating": return "生成中"
    case "ready": return "已生成"
    case "no_key": return "暂无日报"
    case "failed": return "生成失败"
    default: return status
    }
  }
}

struct BackgroundKeyState: Codable, Equatable {
  let has_key: Bool
  let fingerprint: String?
  let version: Int?
  let stored_at: String?
}

// MARK: - 后台日报 / 后台 Key 的接口
// 鉴权与备份、归档同一路：登录凭证 Bearer + Cloudflare Access（见 AppBackup 的 request）。
// 不要用 store.client() 的 X-API-Key，那路不通这些接口。

enum ServerDigestClient {
  private static func authorizedRequest(
    path: String, method: String, body: Data? = nil, timeout: TimeInterval = 90
  ) throws -> URLRequest {
    guard let credentials = KeychainStore.loadFNOS(), credentials.mustChangePassword != true else {
      throw APIClient.APIError.message("请先登录后端。")
    }
    var request = try credentials.client.makeRequest(path, method: method, body: body)
    request.timeoutInterval = timeout
    request.cachePolicy = .reloadIgnoringLocalCacheData
    credentials.authorize(&request)
    return request
  }

  private static func perform(_ request: URLRequest) async throws -> Data {
    let (data, response) = try await URLSession.shared.data(
      for: request, delegate: RejectHTTPRedirects())
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    switch status {
    case 200, 201, 204:
      return data
    case 400, 403, 422:
      // FastAPI 返回 {"detail": "..."}，把原因透出来。
      if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let detail = (json["detail"] as? String) ?? (json["error"] as? String),
         !detail.isEmpty {
        throw APIClient.APIError.message(detail)
      }
      throw APIClient.APIError.httpStatus(status)
    case 401:
      throw APIClient.APIError.message("登录已失效，请在设置里重新登录后端。")
    default:
      throw APIClient.APIError.httpStatus(status)
    }
  }

  private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
      return try JSONDecoder().decode(type, from: data)
    } catch {
      throw APIClient.APIError.message("后端返回的数据无法解析，请稍后重试。")
    }
  }

  // MARK: 供应商预设（不要求登录也能取；这里沿用同一路请求）

  static func fetchProviders() async throws -> [ServerDigestProvider] {
    let request = try authorizedRequest(
      path: "/api/v1/digest-settings/providers", method: "GET")
    return try decode([ServerDigestProvider].self, from: try await perform(request))
  }

  // MARK: 日报设置

  static func fetchSettings() async throws -> ServerDigestSettings {
    let request = try authorizedRequest(path: "/api/v1/digest-settings", method: "GET")
    return try decode(ServerDigestSettings.self, from: try await perform(request))
  }

  static func saveSettings(_ settings: ServerDigestSettings) async throws -> ServerDigestSettings {
    let body = try JSONEncoder().encode(settings.putBody)
    let request = try authorizedRequest(
      path: "/api/v1/digest-settings", method: "PUT", body: body)
    return try decode(ServerDigestSettings.self, from: try await perform(request))
  }

  // MARK: 日报读取与生成

  static func fetchLatest() async throws -> ServerDigest {
    let request = try authorizedRequest(path: "/api/v1/daily-digests/latest", method: "GET")
    return try decode(ServerDigest.self, from: try await perform(request))
  }

  static func fetchHistory(limit: Int = 30) async throws -> [ServerDigest] {
    let request = try authorizedRequest(
      path: "/api/v1/daily-digests?limit=\(limit)", method: "GET")
    return try decode([ServerDigest].self, from: try await perform(request))
  }

  static func fetchDigest(date: String) async throws -> ServerDigest {
    let request = try authorizedRequest(
      path: "/api/v1/daily-digests/\(date)", method: "GET")
    return try decode(ServerDigest.self, from: try await perform(request))
  }

  /// 手动生成/重试。服务端调供应商最长约 120 秒，这里放宽到 180 秒。
  /// 超时也不代表没生成：服务端仍会继续，回来再拉 latest 就能看到。
  static func generate(force: Bool = true) async throws -> ServerDigest {
    let request = try authorizedRequest(
      path: "/api/v1/daily-digests/generate?force=\(force ? "true" : "false")",
      method: "POST", timeout: 180)
    return try decode(ServerDigest.self, from: try await perform(request))
  }

  // MARK: 后台 Key

  static func fetchKeyState() async throws -> BackgroundKeyState {
    let request = try authorizedRequest(path: "/api/v1/ai-keys/background", method: "GET")
    return try decode(BackgroundKeyState.self, from: try await perform(request))
  }

  static func uploadKey(key: String, version: Int, fingerprint: String) async throws -> BackgroundKeyState {
    let body = try JSONSerialization.data(withJSONObject: [
      "key": key, "version": version, "fingerprint": fingerprint,
    ] as [String: Any])
    let request = try authorizedRequest(
      path: "/api/v1/ai-keys/background", method: "PUT", body: body)
    return try decode(BackgroundKeyState.self, from: try await perform(request))
  }

  static func deleteKey() async throws {
    let request = try authorizedRequest(path: "/api/v1/ai-keys/background", method: "DELETE")
    _ = try await perform(request)
  }

  // MARK: 原子更新 Key + 服务商配置（取代分开传的 uploadKey + pushDirectModel）
  // 一次同时更新后台 Key 和服务商配置（provider/base_url/model），绑定同一版本，
  // 一起成功或一起失败，不会出现新 Key 配旧地址。旧版本是 no-op，返回当前状态。

  struct AtomicConfigStatus: Codable, Equatable {
    let has_key: Bool
    let fingerprint: String?
    let version: Int
    let stored_at: String?
    let provider: String
    let base_url: String
    let model: String
    let config_version: Int
  }

  struct AtomicConfigUpdate: Encodable {
    let key: String
    let version: Int
    let fingerprint: String
    let provider: String?
    let base_url: String?
    let model: String?
  }

  static func uploadKeyAndConfig(
    key: String, version: Int, fingerprint: String,
    provider: String?, baseURL: String?, model: String?
  ) async throws -> AtomicConfigStatus {
    let body = try JSONEncoder().encode(AtomicConfigUpdate(
      key: key, version: version, fingerprint: fingerprint,
      provider: provider, base_url: baseURL, model: model))
    let request = try authorizedRequest(
      path: "/api/v1/ai-keys/background/config", method: "PUT", body: body)
    return try decode(AtomicConfigStatus.self, from: try await perform(request))
  }
}


// MARK: - 后台 Key 可靠同步
// Key 必须到 NAS（NAS 用这个账号的 Key 生成日报/做向量）。
// 保存后立即尝试一次原子更新；失败就记一个待同步标记，下次打开 App（前台）时自动重试，
// 直到成功为止。只记一个标记，不记原始 Key——重试时从 Keychain 里的 DirectModelConfiguration
// 现取。界面不加额外的同步状态显示。

@MainActor
final class BackgroundKeyUploader: ObservableObject {
  static let shared = BackgroundKeyUploader()
  /// 本次打开 App 以来的上传结果，给设置页显示；没尝试过时为 nil（不猜测服务端状态）。
  @Published private(set) var uploadState: String? = nil
  /// 待上传标记按账号隔离（跟 Key 本身一样）；切账号不会把上一个账号的待上传带过来。
  private var pendingKey: String {
    "wbBackgroundKeyPending." + LocalCache.namespace(ChatTopicStore.identity())
  }
  private var inFlight = false
  private init() {}

  var hasPending: Bool {
    if UserDefaults.standard.bool(forKey: pendingKey) { return true }
    // 老版本迁移：单个标记没有账号后缀，算到当前账号名下，迁完删掉旧标记。
    if UserDefaults.standard.bool(forKey: "wbBackgroundKeyPending") {
      UserDefaults.standard.set(true, forKey: pendingKey)
      UserDefaults.standard.removeObject(forKey: "wbBackgroundKeyPending")
      return true
    }
    return false
  }

  /// 保存模型后调用：记下待同步并立即尝试一次。失败不抛错，留待下次前台重试。
  func sync() async {
    UserDefaults.standard.set(true, forKey: pendingKey)
    uploadState = "后台 Key 待上传"
    await attemptPending()
  }

  /// 前台时调用：有待同步就重试一次。
  func retryPendingIfNeeded() async {
    guard hasPending else { return }
    await attemptPending()
  }

  private func attemptPending() async {
    guard !inFlight, hasPending else { return }
    inFlight = true
    defer { inFlight = false }
    guard let stored = KeychainStore.loadDirectModel() else {
      UserDefaults.standard.removeObject(forKey: pendingKey)
      uploadState = nil
      return
    }
    let version = Int(Date().timeIntervalSince1970)
    let fingerprint = SHA256.hash(data: Data(stored.key.utf8))
      .map { String(format: "%02x", $0) }.joined()
    do {
      let presets = try? await ServerDigestClient.fetchProviders()
      let provider = presets.map {
        ServerDigestProviderSync.providerID(for: stored.baseURL, presets: $0)
      }
      _ = try await ServerDigestClient.uploadKeyAndConfig(
        key: stored.key, version: version, fingerprint: fingerprint,
        provider: provider, baseURL: DirectModelConfiguration.normalize(stored.baseURL),
        model: stored.model)
      UserDefaults.standard.removeObject(forKey: pendingKey)
      uploadState = "后台 Key 已同步"
    } catch {
      // 失败保留待同步，下次前台再试；状态显示出来，不再静默。
      uploadState = "后台 Key 上传失败，稍后自动重试"
    }
  }
}

// MARK: - 后台日报通知
// 原来本机“AI 健康日报通知”是每天到点生成本机日报再提醒；现在日报改由后台生成，
// 通知也改由后台日报触发：每天在生成时间（hour）发一条本地通知，点开进后台日报页。
// 本机那套不再单独发通知，避免一天两条。文案不写“已生成”，只提醒查看，
// 因为点开时服务端可能还在生成，页面上会显示实时状态。

@MainActor
final class ServerDigestNavigator: ObservableObject {
  static let shared = ServerDigestNavigator()
  @Published var showDigest = false
  private init() {}
}

enum ServerDigestNotifier {
  static let requestID = "wb-server-digest-daily"
  static let hourKey = "wbServerDigestHour"
  static let enabledKey = "wbServerDigestEnabled"

  /// 把生成时间/开关记一份到本机，供前台同步通知时用（不用每次都调后端）。
  static func cache(hour: Int, enabled: Bool) {
    UserDefaults.standard.set(hour, forKey: hourKey)
    UserDefaults.standard.set(enabled, forKey: enabledKey)
  }

  /// 按生成时间和开关安排/取消每天通知。幂等：重复调只会替换同一条。
  /// 通知默认就发，不再让用户选开不开。
  static func sync(hour: Int, enabled: Bool) {
    cache(hour: hour, enabled: enabled)
    let center = UNUserNotificationCenter.current()
    guard enabled else {
      center.removePendingNotificationRequests(withIdentifiers: [requestID])
      return
    }
    let content = UNMutableNotificationContent()
    content.title = "天天健康日报"
    content.body = "今日健康日报，点击查看。"
    content.sound = .default
    content.userInfo = ["wb_server_digest": "today"]
    var date = DateComponents()
    date.hour = hour
    date.minute = 0
    let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: true)
    let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)
    Task { try? await center.add(request) }
  }

  /// 用本机缓存的生成时间/开关同步一次（前台时调用，不调后端）。
  static func syncFromCache() {
    let hour = UserDefaults.standard.object(forKey: hourKey) == nil
      ? ServerDigestSettings.default.hour
      : UserDefaults.standard.integer(forKey: hourKey)
    let enabled = UserDefaults.standard.object(forKey: enabledKey) == nil
      ? true : UserDefaults.standard.bool(forKey: enabledKey)
    sync(hour: hour, enabled: enabled)
  }

  static func cancel() {
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [requestID])
  }
}

// MARK: - 日报用的 API 跟前台走
// 日报不再单独选供应商：用的就是前台 AI 模型那套（地址 + 模型）。
// 保存日报设置、改前台模型时，都把前台的地址/模型推给后端日报设置，
// 后端按这个生成。地址对不上任何预设时按 custom 走，地址和模型照原样发。

enum ServerDigestProviderSync {
  /// 按前台地址在后端预设里找对应的供应商 ID；对不上就用 custom。
  /// 前台存的地址不带 /v1，后端预设带 /v1，比较时先把 /v1 去掉。
  static func providerID(for baseURL: String, presets: [ServerDigestProvider]) -> String {
    let stripped = stripVersion(DirectModelConfiguration.normalize(baseURL))
    for preset in presets {
      if stripVersion(DirectModelConfiguration.normalize(preset.base_url)) == stripped {
        return preset.id
      }
    }
    return "custom"
  }

  private static func stripVersion(_ base: String) -> String {
    let trimmed = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return trimmed.hasSuffix("/v1") ? String(trimmed.dropLast(3)) : trimmed
  }

  /// 前台 AI 模型改了之后，把新地址/模型推给后端日报设置。
  /// 时间/时区/开关不动。失败就忽略，下次打开后台日报页保存时再同步。
  static func pushDirectModel(_ config: DirectModelConfiguration) async {
    do {
      let current = try await ServerDigestClient.fetchSettings()
      let presets = try await ServerDigestClient.fetchProviders()
      let updated = ServerDigestSettings(
        provider: providerID(for: config.baseURL, presets: presets),
        base_url: DirectModelConfiguration.normalize(config.baseURL),
        model: config.model,
        hour: current.hour, timezone: current.timezone, enabled: current.enabled)
      _ = try await ServerDigestClient.saveSettings(updated)
      ServerDigestNotifier.sync(hour: updated.hour, enabled: updated.enabled)
    } catch {
      // 忽略：下次打开后台日报页保存时再同步。
    }
  }
}
