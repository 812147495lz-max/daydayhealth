import CryptoKit
import Foundation
import OSLog
import SwiftUI

struct AppBackupInfo: Decodable, Identifiable {
  let id: String
  let created_at: String
  let bytes: Int

  var date: Date? { ISO8601DateFormatter().date(from: created_at) }
}

private struct AppBackupArchive: Codable {
  let version: Int
  let account: String
  let preferences: [String: Data]
  let files: [String: Data]
  let healthQueue: Data?
  let legacyHealthState: [String: Data]?

  @MainActor private static let commonKeys: Set<String> = [
    MealEntry.storageKey, MealGoalSettings.weightKey, MealGoalSettings.lossKey, MealGoalSettings.currentWeightKey,
    MealEnergyMath.completionKey, PackagedNutritionLabel.storageKey, "wbFavoriteHealthMetrics",
    "wbMealTrendFavoritesAdded", "wbSensitiveChartsEnabled", "wbLocalChatTopic", "wbConversationID"
  ]

  private static var support: URL { URL.applicationSupportDirectory }

  // Diagnostic logger (build 38): only used by the restore guard failure
  // branch below. Remove the log call once the cause is located.
  private static let diagnostics = Logger(subsystem: "DayDayHealth", category: "AppBackup")

  @MainActor static func capture(account: String, identity: String, healthQueue: Data?) throws -> Self {
    let identities = [identity, ChatTopicStore.deviceIdentity]
    let topicKeys = identities.map { ChatTopicStore.key(for: $0) }
    let reportKeys = identities.map { "wbDailyDigestReports." + LocalCache.namespace($0) }
    let defaults = UserDefaults.standard
    var preferences: [String: Data] = [:]
    for key in commonKeys.union(topicKeys).union(reportKeys) {
      if let value = defaults.object(forKey: key) {
        #if SKIP
        // SKIP INSERT: preferences[key] = AndroidBackupPlist.encodePreference(key, value)
        #else
        preferences[key] = try PropertyListSerialization.data(
          fromPropertyList: ["value": value], format: .binary, options: 0)
        #endif
      }
    }

    var cacheNames: Set<String> = [LocalCache.namespace(account) + "-workout-sync-v1.json"]
    var topicResources: [String] = []
    for (topicKey, identity) in zip(topicKeys, identities) {
      guard let data = defaults.data(forKey: topicKey) else { continue }
      let index = try JSONDecoder().decode(ChatTopicIndex.self, from: data)
      topicResources += index.topics.map { ChatTopicStore.cacheKey(for: $0, identity: identity) }
    }
    if let legacy = defaults.string(forKey: "wbLocalChatTopic"), !legacy.isEmpty {
      topicResources.append(legacy)
    }
    for topic in topicResources {
      for resource in ["coach-history", "coach-summaries"] {
        cacheNames.insert(LocalCache.namespace(topic) + "-" + resource + ".json")
      }
    }

    var files: [String: Data] = [:]
    for name in cacheNames {
      let path = "DayDayHealthCache/" + name
      let url = support.appendingPathComponent(path)
      if FileManager.default.fileExists(atPath: url.path) { files[path] = try Data(contentsOf: url) }
    }
    let charts = support.appendingPathComponent("DayDayHealthChartCache-v1")
    if FileManager.default.fileExists(atPath: charts.path) {
      for url in try FileManager.default.contentsOfDirectory(at: charts, includingPropertiesForKeys: nil)
        where url.pathExtension == "json" {
        files["DayDayHealthChartCache-v1/" + url.lastPathComponent] = try Data(contentsOf: url)
      }
    }
    var legacyHealthState: [String: Data] = [:]
    for (key, value) in defaults.dictionaryRepresentation()
      where key.hasPrefix("wbHealthAnchor-") || key.hasPrefix("wbMetricAnchor-") {
      if let data = value as? Data { legacyHealthState["Preferences/" + key] = data }
    }
    for name in ["DayDayHealthHealthOutbox", "DayDayHealthMetricOutbox"] {
      let directory = support.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: directory.path) {
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
          where url.pathExtension == "json" {
          legacyHealthState[name + "/" + url.lastPathComponent] = try Data(contentsOf: url)
        }
      }
    }
    return Self(version: 1, account: account, preferences: preferences, files: files,
      healthQueue: healthQueue, legacyHealthState: legacyHealthState)
  }

  @MainActor func restore(account expected: String, identity: String, source: Data) throws {
    let allowedKeys = Self.commonKeys.union([identity, ChatTopicStore.deviceIdentity].map {
      ChatTopicStore.key(for: $0)
    }).union([identity, ChatTopicStore.deviceIdentity].map {
      "wbDailyDigestReports." + LocalCache.namespace($0)
    })
    guard version == 1, account == expected, Set(preferences.keys).isSubset(of: allowedKeys),
      files.keys.allSatisfy({ backupMatches($0,
        #"^(DayDayHealthCache|DayDayHealthChartCache-v1)/[a-f0-9]{64}([-][a-z0-9-]+)?[.]json$"#) }) else {
      // DIAGNOSTIC ONLY (build 38): key names and booleans only, never
      // the backup content itself. Remove once the cause is located.
      let unexpectedPreferences = self.preferences.keys.filter { !allowedKeys.contains($0) }.joined(separator: ", ")
      let unmatchedFiles = self.files.keys.filter { !backupMatches($0,
        #"^(DayDayHealthCache|DayDayHealthChartCache-v1)/[a-f0-9]{64}([-][a-z0-9-]+)?[.]json$"#) }.joined(separator: ", ")
      Self.diagnostics.error("Restore guard failed (diagnostic): version \(self.version), account matches \(self.account == expected), unexpected preferences \(unexpectedPreferences), unmatched files \(unmatchedFiles)")
      throw APIClient.APIError.message("备份格式或所属账号不匹配。")
    }
    #if SKIP
    var values: [String: Any] = [:]
    for (key, data) in preferences {
      // SKIP INSERT: values[key] = AndroidBackupPlist.decodePreference(key, data)
    }
    #else
    let values = try preferences.mapValues { data -> Any in
      guard let wrapper = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
        let value = wrapper["value"] else {
        throw APIClient.APIError.message("备份中的设置无法读取。")
      }
      return value
    }
    #endif
    #if SKIP
    let writeOptions = Data.WritingOptions.atomic
    #else
    let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
    #endif
    let manager = FileManager.default
    // Keep the exact downloaded archive, including the device-bound upload queue.
    let recovery = Self.support.appendingPathComponent("AppBackupRecovery")
    try manager.createDirectory(at: recovery, withIntermediateDirectories: true)
    try source.write(to: recovery.appendingPathComponent("restored-\(Self.digest(source)).backup"),
      options: writeOptions)

    var previous: [String: Data] = [:]
    var written: [String] = []
    for path in files.keys {
      let url = Self.support.appendingPathComponent(path)
      if manager.fileExists(atPath: url.path) { previous[path] = try Data(contentsOf: url) }
    }
    do {
      for (path, content) in files {
        let url = Self.support.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, options: writeOptions)
        written.append(path)
      }
    } catch {
      for path in written {
        let url = Self.support.appendingPathComponent(path)
        if let data = previous[path] { try? data.write(to: url, options: Data.WritingOptions.atomic) }
        else { try? manager.removeItem(at: url) }
      }
      throw error
    }
    for key in allowedKeys {
      if let value = values[key] { UserDefaults.standard.set(value, forKey: key) }
      else { UserDefaults.standard.removeObject(forKey: key) }
    }
  }

  static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
  }
}

@MainActor final class AppBackup: ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var snapshots: [AppBackupInfo] = []
  @Published private(set) var message: String?
  @Published private(set) var revision = 0
  @AppStorage("wbAppBackupAccount") private var owner = ""
  @AppStorage("wbAppBackupLastSuccess") private var lastSuccess = 0.0
  private var displayedAccount: String?
  private let path = "/api/v1/app-backups"
  private let maxBytes = 64 * 1024 * 1024
  private var lastHTTPStatus = 0
  // Diagnostic logger (build 36): only used by the post-upload verification
  // failure branch in saveCurrent. Remove the log call once the cause is located.
  private static let diagnostics = Logger(subsystem: "DayDayHealth", category: "AppBackup")

  var isEnabled: Bool {
    !owner.isEmpty && owner == KeychainStore.loadFNOS()?.client.cacheAccount
  }

  func automaticBackup() async {
    guard isEnabled, Date().timeIntervalSince1970 - lastSuccess >= 6 * 3600 else { return }
    await upload(reload: false)
  }

  func refresh() async {
    await operation { credentials in
      snapshots = try await list(credentials)
    }
  }

  func upload(reload: Bool = true) async {
    await operation { credentials in
      let info = try await saveCurrent(credentials)
      owner = credentials.client.cacheAccount
      lastSuccess = Date().timeIntervalSince1970
      message = "备份成功"
      if reload {
        if !snapshots.contains(where: { $0.id == info.id }) { snapshots.insert(info, at: 0) }
      }
    }
  }

  func restore(_ backup: AppBackupInfo) async {
    await operation { credentials in
      let account = credentials.client.cacheAccount
      let identity = ChatTopicStore.identity()
      let data = try await request(path + "/" + backup.id, credentials: credentials)
      let downloadedDigest = AppBackupArchive.digest(data)
      guard data.count == backup.bytes, downloadedDigest == backup.id else {
        // DIAGNOSTIC ONLY (build 37): hashes and counts only, never the
        // backup content itself. Remove once the cause is located.
        Self.diagnostics.error("Restore verification failed (diagnostic): backup.id \(backup.id), digest \(downloadedDigest), backup.bytes \(backup.bytes), data.count \(data.count)")
        throw APIClient.APIError.message("备份校验失败。")
      }
      #if SKIP
      /* SKIP INSERT:
      val decoded = AndroidBackupPlist.decode(data)
      val archive = AppBackupArchive(version = decoded.version, account = decoded.account,
          preferences = decoded.preferences, files = decoded.files, healthQueue = decoded.healthQueue,
          legacyHealthState = decoded.legacyHealthState)
      */
      #else
      let archive = try PropertyListDecoder().decode(AppBackupArchive.self, from: data)
      #endif
      guard archive.version == 1, archive.account == account else {
        // DIAGNOSTIC ONLY (build 38): version and a boolean only, never
        // the account value itself. Remove once the cause is located.
        Self.diagnostics.error("Restore outer guard failed (diagnostic): version \(archive.version), account matches \(archive.account == account)")
        throw APIClient.APIError.message("备份格式或所属账号不匹配。")
      }
      // Build 37: restore pulls the backup down and writes it back directly.
      // It no longer uploads the current records as a checkpoint first:
      // backup and restore are separate actions now. To keep the current
      // records, tap "立即完整备份" before restoring.
      try assertCurrent(credentials)
      try archive.restore(account: account, identity: identity, source: data)
      owner = account
      lastSuccess = Date().timeIntervalSince1970
      revision += 1
      message = "恢复成功"
    }
  }

  private func list(_ credentials: FNOSWorkoutCredentials) async throws -> [AppBackupInfo] {
    let data = try await request(path, credentials: credentials)
    let entries = try JSONDecoder().decode([AppBackupInfo].self, from: data)
    guard entries.allSatisfy({
      $0.bytes > 0 && $0.bytes <= maxBytes
        && backupMatches($0.id, #"^[a-f0-9]{64}$"#)
    }) else {
      throw APIClient.APIError.message("服务器返回的备份清单无效。")
    }
    return entries
  }

  private func saveCurrent(_ credentials: FNOSWorkoutCredentials) async throws -> AppBackupInfo {
    let queue = try await HealthOutboxDB.shared.backupData()
    try assertCurrent(credentials)
    let archive = try AppBackupArchive.capture(account: credentials.client.cacheAccount,
      identity: ChatTopicStore.identity(), healthQueue: queue)
    #if SKIP
    /* SKIP INSERT:
    val data = AndroidBackupPlist.encode(archive.version, archive.account, archive.preferences,
        archive.files, archive.healthQueue, archive.legacyHealthState)
    */
    #else
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(archive)
    #endif
    guard data.count <= maxBytes else { throw APIClient.APIError.message("备份超过 64 MB，未上传。") }
    let response = try await request(path, credentials: credentials, payload: data)
    let info = try JSONDecoder().decode(AppBackupInfo.self, from: response)
    let localDigest = AppBackupArchive.digest(data)
    guard info.id == localDigest, info.bytes == data.count else {
      // DIAGNOSTIC ONLY (build 36): hashes and counts only, never the backup
      // content itself. Remove once the cause is located.
      Self.diagnostics.error("Backup verification failed (diagnostic): status \(self.lastHTTPStatus), info.id \(info.id), digest \(localDigest), info.bytes \(info.bytes), data.count \(data.count)")
      throw APIClient.APIError.message("服务器备份校验失败。")
    }
    return info
  }

  private func operation(_ work: (FNOSWorkoutCredentials) async throws -> Void) async {
    guard !busy else { return }
    guard let credentials = KeychainStore.loadFNOS(), credentials.mustChangePassword != true else {
      snapshots = []
      message = "请先登录后端账号。"
      return
    }
    let account = credentials.client.cacheAccount
    if displayedAccount != account {
      snapshots = []
      displayedAccount = account
    }
    guard owner.isEmpty || owner == account else {
      message = "此设备的数据已绑定另一备份账号。"
      return
    }
    busy = true
    message = nil
    defer { busy = false }
    do { try await work(credentials) }
    catch is CancellationError {}
    catch {
      if let apiError = error as? APIClient.APIError {
        message = apiError.errorDescription ?? error.localizedDescription
      } else {
        message = error.localizedDescription
      }
    }
  }

  private func assertCurrent(_ credentials: FNOSWorkoutCredentials) throws {
    try Task.checkCancellation()
    guard KeychainStore.loadFNOS()?.client.cacheAccount == credentials.client.cacheAccount,
      KeychainStore.loadFNOS()?.token == credentials.token else { throw CancellationError() }
  }

  private func request(_ path: String, credentials: FNOSWorkoutCredentials,
                       payload: Data? = nil) async throws -> Data {
    var request = try credentials.client.makeRequest(path, method: payload == nil ? "GET" : "POST", body: payload)
    request.cachePolicy = URLRequest.CachePolicy.reloadIgnoringLocalCacheData
    credentials.authorize(&request)
    if payload != nil { request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
    let (data, response) = try await URLSession.shared.data(for: request, delegate: RejectHTTPRedirects())
    try assertCurrent(credentials)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    lastHTTPStatus = status
    switch status {
    case 200: return data
    case 404: throw APIClient.APIError.message("后端尚未开通备份，或该备份已不可用。")
    case 413: throw APIClient.APIError.message("备份超过服务器允许的大小。")
    case 507: throw APIClient.APIError.message("远端备份空间已满。")
    default: throw APIClient.APIError.httpStatus(status)
    }
  }
}

struct AppBackupScreen: View {
  @EnvironmentObject private var backup: AppBackup
  @State private var selected: AppBackupInfo?

  var body: some View {
    Form {
      Section {
        Button("立即完整备份", systemImage: "arrow.up.circle") { Task { await backup.upload() } }
          .dayDayBorderedButton()
        if backup.busy { ProgressView() }
        if let message = backup.message { Text(message) }
      }
      .listRowBackground(HealthTheme.surface)
      Section("远端备份") {
        if backup.isEnabled { Text("自动备份已开启") }
        ForEach(backup.snapshots) { entry in
          Button {
            selected = entry
          } label: {
            LabeledContent(entry.date?.formatted(date: Date.FormatStyle.DateStyle.abbreviated, time: Date.FormatStyle.TimeStyle.shortened) ?? entry.created_at,
              value: backupFileSize(entry.bytes))
          }
        }
        if backup.snapshots.isEmpty && !backup.busy { Text("暂无可用备份") }
      }
      .listRowBackground(HealthTheme.surface)
    }
    // 界面对齐（构建 39）：行底色改白、页底色改画布色（同设置页）。
    .scrollContentBackground(.hidden)
    .background(HealthTheme.background)
    .navigationTitle("备份与恢复")
    .topBarMatchingBackground()
    .dayDayBackButton()
    .disabled(backup.busy)
    .task { await backup.refresh() }
    .refreshable { await backup.refresh() }
    .confirmationDialog("恢复这份备份？", isPresented: Binding(get: { selected != nil },
      set: { if !$0 { selected = nil } }), presenting: selected) { entry in
        Button("恢复") { Task { await backup.restore(entry) } }
      } message: { _ in
        Text("此操作会直接替换本机记录，不会先保存现有数据。如需保留现有数据，请先点“立即完整备份”。")
      }
  }
}

private func backupMatches(_ value: String, _ pattern: String) -> Bool {
  #if SKIP
  // SKIP INSERT: return kotlin.text.Regex(pattern).matches(value)
  #else
  return value.range(of: pattern, options: .regularExpression) != nil
  #endif
}

private func backupFileSize(_ bytes: Int) -> String {
  #if SKIP
  // SKIP INSERT: return android.text.format.Formatter.formatFileSize(ProcessInfo.processInfo.androidContext, bytes.toLong())
  #else
  return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  #endif
}
