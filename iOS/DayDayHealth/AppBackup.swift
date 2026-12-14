import zlib
import CryptoKit
import Foundation
import SwiftUI

struct AppBackupInfo: Decodable, Identifiable {
  let id: String
  let created_at: String
  let bytes: Int

  var date: Date? { ISO8601DateFormatter().date(from: created_at) }
}

private struct AppBackupArchive: Codable, Sendable {
  let version: Int
  let account: String
  let preferences: [String: Data]
  let files: [String: Data]
  let healthQueue: Data?
  let legacyHealthState: [String: Data]?
  /// 主动删除的会话文件名前缀；后端备份校验靠它区分主动删除与意外丢失。
  let deleted_topic_ids: [String]?

  private static let commonKeys: Set<String> = [
    MealEntry.storageKey, MealGoalSettings.weightKey, MealGoalSettings.lossKey, MealGoalSettings.currentWeightKey,
    MealEnergyMath.completionKey, PackagedNutritionLabel.storageKey, "wbFavoriteHealthMetrics",
    "wbMealTrendFavoritesAdded", "wbSensitiveChartsEnabled", "wbLocalChatTopic", "wbConversationID"
  ]

  private static var support: URL { URL.applicationSupportDirectory }

  /// 备份不存照片：把聊天记录里的照片去掉，只留文字（AI 记住吃了什么靠的是文字）。
  /// 解不开就原样返回，不让备份因为一个文件失败。
  private nonisolated static func stripPhotos(from data: Data) -> Data {
    guard let snapshot = try? JSONDecoder().decode(CacheSnapshot<[ConversationLine]>.self, from: data) else {
      return data
    }
    let stripped = snapshot.data.map { line -> ConversationLine in
      var copy = line
      copy.photos = nil
      return copy
    }
    let newSnapshot = CacheSnapshot(savedAt: snapshot.savedAt, data: stripped)
    return (try? JSONEncoder().encode(newSnapshot)) ?? data
  }

  @MainActor static func capture(account: String, identity: String, healthQueue: Data?) throws -> Self {
    let identities = [identity, ChatTopicStore.deviceIdentity]
    let topicKeys = identities.map { ChatTopicStore.key(for: $0) }
    let reportKeys = identities.map { "wbDailyDigestReports." + LocalCache.namespace($0) }
    let defaults = UserDefaults.standard
    var preferences: [String: Data] = [:]
    for key in commonKeys.union(topicKeys).union(reportKeys) {
      if let value = defaults.object(forKey: key) {
        preferences[key] = try PropertyListSerialization.data(
          fromPropertyList: ["value": value], format: .binary, options: 0)
      }
    }

    var cacheNames: Set<String> = [LocalCache.namespace(account) + "-workout-sync-v1.json"]
    for identity in identities {
      cacheNames.insert(LocalCache.namespace(identity) + "-" + HealthMemoryStore.resource + ".json")
    }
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
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      let raw = try Data(contentsOf: url)
      files[path] = raw
    }
    // 图表缓存只存本地，不上传（恢复后可重新算）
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
      healthQueue: healthQueue, legacyHealthState: legacyHealthState,
      deleted_topic_ids: AppSync.shared.deletedTopicSessionPrefixes())
  }

  /// Only the upload copy is trimmed. Original local caches stay untouched.
  /// Keep unknown JSON fields and the required vector key for v1 compatibility.
  nonisolated func preparedForUpload() throws -> Self {
    var trimmed = files
    for (path, raw) in files {
      try Task.checkCancellation()
      if path.hasSuffix("-coach-history.json") {
        trimmed[path] = Self.stripPhotos(from: raw)
      } else if path.hasSuffix("-health-memory.json") {
        guard var envelope = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              var memories = envelope["data"] as? [[String: Any]] else {
          throw APIClient.APIError.message("记忆备份格式无法识别，未上传。")
        }
        for index in memories.indices {
          guard memories[index]["vector"] is [Any] else {
            throw APIClient.APIError.message("记忆向量格式无法识别，未上传。")
          }
          memories[index]["vector"] = [Double]()
        }
        envelope["data"] = memories
        trimmed[path] = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
      }
    }
    return Self(version: version, account: account, preferences: preferences,
      files: trimmed, healthQueue: healthQueue, legacyHealthState: legacyHealthState,
      deleted_topic_ids: deleted_topic_ids)
  }

  /// 恢复是跨文件 + Preferences 的一次提交：先把旧状态落盘到暂存区，
  /// 写完新文件和新设置才算提交；中途出错或进程退出，下次启动按暂存区回滚。
  private struct RestoreManifest: Codable {
    let files: [String]
    let keys: [String]
  }

  private static func restoreStaging(_ digest: String) -> URL {
    Self.support.appendingPathComponent("AppBackupRecovery/restore-\(digest)")
  }

  /// 把旧文件和旧设置写进暂存区，再立 in-progress 标记；标记立好后才动正式数据。
  private func stageRollback(manifest: RestoreManifest, digest: String) throws -> URL {
    let manager = FileManager.default
    let staging = Self.restoreStaging(digest)
    try manager.createDirectory(at: staging.appendingPathComponent("files"), withIntermediateDirectories: true)
    for path in manifest.files {
      let url = Self.support.appendingPathComponent(path)
      guard manager.fileExists(atPath: url.path) else { continue }
      let target = staging.appendingPathComponent("files").appendingPathComponent(path)
      try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(contentsOf: url).write(to: target, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
    var previousPrefs: [String: Data] = [:]
    for key in manifest.keys {
      guard let value = UserDefaults.standard.object(forKey: key) else { continue }
      previousPrefs[key] = try PropertyListSerialization.data(
        fromPropertyList: ["value": value], format: .binary, options: 0)
    }
    try PropertyListSerialization.data(fromPropertyList: previousPrefs, format: .binary, options: 0)
      .write(to: staging.appendingPathComponent("preferences.plist"), options: [.atomic, .completeFileProtectionUnlessOpen])
    try JSONEncoder().encode(manifest)
      .write(to: staging.appendingPathComponent("manifest.json"), options: [.atomic, .completeFileProtectionUnlessOpen])
    // 标记最后写：只有标记在，才说明快照完整、恢复进行中。
    try Data().write(to: staging.appendingPathComponent("in-progress"), options: [.atomic])
    return staging
  }

  /// 按暂存区把文件和设置恢复到恢复前，并删掉暂存区。
  private static func rollback(staging: URL) {
    let manager = FileManager.default
    guard let manifestData = try? Data(contentsOf: staging.appendingPathComponent("manifest.json")),
          let manifest = try? JSONDecoder().decode(RestoreManifest.self, from: manifestData) else {
      try? manager.removeItem(at: staging)
      return
    }
    for path in manifest.files {
      let url = Self.support.appendingPathComponent(path)
      let saved = staging.appendingPathComponent("files").appendingPathComponent(path)
      if manager.fileExists(atPath: saved.path) {
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: saved) { try? data.write(to: url, options: .atomic) }
      } else {
        try? manager.removeItem(at: url)
      }
    }
    if let data = try? Data(contentsOf: staging.appendingPathComponent("preferences.plist")),
       let previous = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Data] {
      for key in manifest.keys {
        if let encoded = previous[key],
           let wrapper = try? PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any],
           let value = wrapper["value"] {
          UserDefaults.standard.set(value, forKey: key)
        } else {
          UserDefaults.standard.removeObject(forKey: key)
        }
      }
    }
    try? manager.removeItem(at: staging)
  }

  /// 启动时调用：上次恢复中途退出留下的暂存区，按快照回滚。
  static func recoverInterruptedRestores() {
    let manager = FileManager.default
    let recovery = Self.support.appendingPathComponent("AppBackupRecovery")
    guard let entries = try? manager.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil) else { return }
    for dir in entries where dir.lastPathComponent.hasPrefix("restore-")
      && manager.fileExists(atPath: dir.appendingPathComponent("in-progress").path) {
      rollback(staging: dir)
    }
  }

  @MainActor func restore(account expected: String, identity: String, source: Data) throws {
    let allowedKeys = Self.commonKeys.union([identity, ChatTopicStore.deviceIdentity].map {
      ChatTopicStore.key(for: $0)
    }).union([identity, ChatTopicStore.deviceIdentity].map {
      "wbDailyDigestReports." + LocalCache.namespace($0)
    })
    guard version == 1, account == expected, Set(preferences.keys).isSubset(of: allowedKeys),
      files.keys.allSatisfy({ $0.range(
        of: #"^(DayDayHealthCache|DayDayHealthChartCache-v1)/[a-f0-9]{64}([-][a-z0-9-]+)?[.]json$"#,
        options: .regularExpression) != nil }) else {
      throw APIClient.APIError.message("备份格式或所属账号不匹配。")
    }
    let values = try preferences.mapValues { data -> Any in
      guard let wrapper = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
        let value = wrapper["value"] else {
        throw APIClient.APIError.message("备份中的设置无法读取。")
      }
      return value
    }
    let manager = FileManager.default
    // Keep the exact downloaded archive, including the device-bound upload queue.
    let recovery = Self.support.appendingPathComponent("AppBackupRecovery")
    try manager.createDirectory(at: recovery, withIntermediateDirectories: true)
    try source.write(to: recovery.appendingPathComponent("restored-\(Self.digest(source)).backup"),
      options: [.atomic, .completeFileProtectionUnlessOpen])

    let manifest = RestoreManifest(files: Array(files.keys), keys: Array(allowedKeys))
    let staging = try stageRollback(manifest: manifest, digest: Self.digest(source))
    do {
      for (path, content) in files {
        let url = Self.support.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
      }
      for key in allowedKeys {
        if let value = values[key] { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
      }
    } catch {
      Self.rollback(staging: staging)
      throw error
    }
    // 提交：删掉暂存区和 in-progress 标记。
    try? manager.removeItem(at: staging)
  }

  nonisolated static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

private struct ChunkedUploadInit: Encodable {
  let bytes: Int
  let sha256: String
}

private struct ChunkedUploadInitResponse: Decodable {
  let upload_id: String
}

private struct ChunkedUploadChunkResponse: Decodable {
  let index: Int
  let received: Int
}

@MainActor final class AppBackup: ObservableObject {
  init() {
    // 上次恢复中途退出：按暂存区回滚，避免文件和设置停留在混合状态。
    AppBackupArchive.recoverInterruptedRestores()
  }

  @Published private(set) var busy = false
  @Published private(set) var snapshots: [AppBackupInfo] = []
  @Published private(set) var message: String?
  @Published private(set) var revision = 0
  @Published private(set) var exportURL: URL?
  @AppStorage("wbAppBackupAccount") private var owner = ""
  @AppStorage("wbAppBackupLastSuccess") private var lastSuccess = 0.0
  private var displayedAccount: String?
  private let path = "/api/v1/app-backups"
  private let maxBytes = 64 * 1024 * 1024
  private let chunkSize = 1024 * 1024  // 分片上传：每片 1MB，绕开 Cloudflare 100 秒上限

  var isEnabled: Bool {
    !owner.isEmpty && owner == KeychainStore.loadFNOS()?.client.cacheAccount
  }

  func automaticBackup() async {
    // 整包每周传一次（日常走增量同步）；6 小时整包已废止。
    guard isEnabled, Date().timeIntervalSince1970 - lastSuccess >= 7 * 24 * 3600 else { return }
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
      guard data.count == backup.bytes, AppBackupArchive.digest(data) == backup.id else {
        throw APIClient.APIError.message("备份校验失败。")
      }
      let archive = try PropertyListDecoder().decode(AppBackupArchive.self, from: data)
      guard archive.version == 1, archive.account == account else {
        throw APIClient.APIError.message("备份格式或所属账号不匹配。")
      }
      try assertCurrent(credentials)
      try archive.restore(account: account, identity: identity, source: data)
      // 本地数据被备份整体替换：同步基线和游标一起重建，避免旧数据覆盖新的。
      AppSync.shared.resetForRestore()
      owner = account
      lastSuccess = Date().timeIntervalSince1970
      revision += 1
      message = "恢复成功"
    }
  }

  /// 导出最新一份备份到临时文件（原样下载，不改动），供分享保存。
  /// 导出的就是服务端存的那份 plist（解压后的）；2.6MB 只是压缩传输时的大小。
  func exportLatest() async {
    await operation { credentials in
      exportURL = nil
      let entries = try await list(credentials)
      guard let latest = entries.first else {
        throw APIClient.APIError.message("暂无可用备份。")
      }
      let data = try await request(path + "/" + latest.id, credentials: credentials)
      guard data.count == latest.bytes, AppBackupArchive.digest(data) == latest.id else {
        throw APIClient.APIError.message("备份校验失败。")
      }
      let name = "DayDayHealth-backup-\(latest.id.prefix(8)).plist"
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
      try data.write(to: url, options: .atomic)
      exportURL = url
      message = "已导出最新备份，可分享保存。"
    }
  }

  private func list(_ credentials: FNOSWorkoutCredentials) async throws -> [AppBackupInfo] {
    let data = try await request(path, credentials: credentials)
    let entries = try JSONDecoder().decode([AppBackupInfo].self, from: data)
    guard entries.allSatisfy({
      $0.bytes > 0 && $0.bytes <= maxBytes
        && $0.id.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil
    }) else {
      throw APIClient.APIError.message("服务器返回的备份清单无效。")
    }
    return entries
  }

  /// 把 data 压成 gzip（RFC 1952）。直接用 zlib 的 deflateInit2（wBits = MAX_WBITS + 16 = 31，
  /// zlib 自己生成 gzip 头尾和 CRC32/ISIZE），不再手拼头尾。失败返回 nil（调用方直接传原数据）。
  /// 做法取自 GzipSwift（MIT，github.com/1024jp/GzipSwift）：deflateInit2_ + Z_FINISH 循环，
  /// 输出按 16KB 块增长。
  nonisolated static func gzip(_ data: Data) -> Data? {
    guard !data.isEmpty else { return nil }
    guard data.count <= Int(uInt.max) else { return nil }
    var stream = z_stream()
    var status = deflateInit2_(&stream, 3, Z_DEFLATED,
      MAX_WBITS + 16, MAX_MEM_LEVEL, Z_DEFAULT_STRATEGY,
      ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard status == Z_OK else { return nil }
    defer { deflateEnd(&stream) }
    let chunkSize = 1 << 14
    var out = Data(capacity: chunkSize)
    repeat {
      if Int(stream.total_out) >= out.count {
        out.count += chunkSize
      }
      let inputCount = data.count
      let outputCount = out.count
      data.withUnsafeBytes { (inputPointer: UnsafeRawBufferPointer) in
        let inputBase = inputPointer.bindMemory(to: Bytef.self).baseAddress
        stream.next_in = inputBase.map { UnsafeMutablePointer(mutating: $0).advanced(by: Int(stream.total_in)) }
        stream.avail_in = uInt(inputCount) - uInt(stream.total_in)
        out.withUnsafeMutableBytes { (outputPointer: UnsafeMutableRawBufferPointer) in
          let outputBase = outputPointer.bindMemory(to: Bytef.self).baseAddress!
          let outputStartPosition = Int(stream.total_out)
          stream.next_out = outputBase.advanced(by: outputStartPosition)
          stream.avail_out = uInt(clamping: outputCount - outputStartPosition)
          status = deflate(&stream, Z_FINISH)
          stream.next_out = nil
        }
        stream.next_in = nil
      }
    } while stream.avail_out == 0 && status != Z_STREAM_END
    guard status == Z_STREAM_END else { return nil }
    out.count = Int(stream.total_out)
    return out
  }

  /// 并行传片用的单片上传（nonisolated，可在任务组里并发调用）。
  /// 不调 assertCurrent（saveCurrent 开头和 complete 时已校验账号）。
  private nonisolated static func putChunk(
    basePath: String, uploadID: String, index: Int, chunk: Data,
    credentials: FNOSWorkoutCredentials
  ) async throws {
    let urlPath = "\(basePath)/uploads/\(uploadID)/chunks/\(index)"
    var req = try credentials.client.makeRequest(urlPath, method: "PUT", body: chunk)
    req.timeoutInterval = 300
    req.cachePolicy = .reloadIgnoringLocalCacheData
    credentials.authorize(&req)
    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    let (data, response) = try await URLSession.shared.data(for: req, delegate: RejectHTTPRedirects())
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    switch status {
    case 200:
      let receipt = try JSONDecoder().decode(ChunkedUploadChunkResponse.self, from: data)
      guard receipt.index == index, receipt.received == chunk.count else {
        throw APIClient.APIError.message("备份分片 \(index) 上传校验失败。")
      }
    case 400:
      if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let detail = (json["detail"] as? String) ?? (json["error"] as? String),
        !detail.isEmpty {
        throw APIClient.APIError.message(detail)
      }
      throw APIClient.APIError.httpStatus(status)
    case 404:
      throw APIClient.APIError.message("后端尚未开通备份，或该备份已不可用。")
    case 413:
      throw APIClient.APIError.message("备份超过服务器允许的大小。")
    case 507:
      throw APIClient.APIError.message("远端备份空间已满。")
    default:
      throw APIClient.APIError.httpStatus(status)
    }
  }

  private func saveCurrent(_ credentials: FNOSWorkoutCredentials) async throws -> AppBackupInfo {
    let queue = try await HealthOutboxDB.shared.backupData()
    try assertCurrent(credentials)
    let archive = try AppBackupArchive.capture(account: credentials.client.cacheAccount,
      identity: ChatTopicStore.identity(), healthQueue: queue)
    // Capture remains on MainActor to avoid introducing a new cache-writing race.
    // CPU-heavy trimming, serialization, hashing and gzip use an immutable copy.
    let limit = maxBytes
    let preparation = Task.detached(priority: .utility) {
      let prepared = try archive.preparedForUpload()
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      let data = try encoder.encode(prepared)
      guard data.count <= limit else {
        throw APIClient.APIError.message("备份超过 64 MB，未上传。")
      }
      try Task.checkCancellation()
      let digest = AppBackupArchive.digest(data)
      let compressed = Self.gzip(data)
      let body = compressed.flatMap { $0.count < data.count ? $0 : nil } ?? data
      return (data: data, digest: digest, uploadData: body)
    }
    let prepared = try await withTaskCancellationHandler {
      try await preparation.value
    } onCancel: {
      preparation.cancel()
    }
    try Task.checkCancellation()
    try assertCurrent(credentials)
    let data = prepared.data
    let digest = prepared.digest
    let uploadData = prepared.uploadData
    // 小包直传：一片就能装下时一次 POST 整包（后端 POST /api/v1/app-backups），
    // 省掉初始化、分片、完成三次请求；照样用 SHA256 校验（返回的 id 就是解压后 plist 的 SHA256）。
    if uploadData.count <= chunkSize {
      let response = try await request(path, credentials: credentials, method: "POST", payload: uploadData)
      let info = try JSONDecoder().decode(AppBackupInfo.self, from: response)
      guard info.id == digest, info.bytes == data.count else {
        throw APIClient.APIError.message("服务器备份校验失败。")
      }
      return info
    }
    // Preserve the deployed chunk protocol: SHA256 of decoded plist, bytes on wire.
    // 分片上传：1MB 一片，绕开 Cloudflare 100 秒上限
    let initBody = try JSONEncoder().encode(ChunkedUploadInit(bytes: uploadData.count, sha256: digest))
    let initData = try await request(path + "/uploads", credentials: credentials,
      method: "POST", payload: initBody, contentType: "application/json")
    let uploadID = try JSONDecoder().decode(ChunkedUploadInitResponse.self, from: initData).upload_id
    let chunkCount = (uploadData.count + chunkSize - 1) / chunkSize
    // 并行传片：最多 4 片同时传
    let basePath = path
    let size = chunkSize
    let parallelLimit = 4
    try await withThrowingTaskGroup(of: Void.self) { group in
      var next = 0
      var inFlight = 0
      while next < chunkCount || inFlight > 0 {
        while inFlight < parallelLimit && next < chunkCount {
          let index = next
          next += 1
          inFlight += 1
          group.addTask {
            let start = index * size
            let end = min(start + size, uploadData.count)
            let chunk = uploadData.subdata(in: start..<end)
            try await Self.putChunk(
              basePath: basePath, uploadID: uploadID, index: index, chunk: chunk,
              credentials: credentials)
          }
        }
        if inFlight > 0 {
          try await group.next()
          inFlight -= 1
        }
      }
    }
    let completeBody = try JSONEncoder().encode([String: String]())
    let response = try await request("\(path)/uploads/\(uploadID)/complete",
      credentials: credentials, method: "POST", payload: completeBody,
      contentType: "application/json")
    let info = try JSONDecoder().decode(AppBackupInfo.self, from: response)
    guard info.id == digest, info.bytes == data.count else {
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
    catch { message = error.localizedDescription }
  }

  private func assertCurrent(_ credentials: FNOSWorkoutCredentials) throws {
    try Task.checkCancellation()
    guard KeychainStore.loadFNOS()?.client.cacheAccount == credentials.client.cacheAccount,
      KeychainStore.loadFNOS()?.token == credentials.token else { throw CancellationError() }
  }

  private func request(_ path: String, credentials: FNOSWorkoutCredentials,
                       method: String? = nil, payload: Data? = nil,
                       contentType: String? = nil) async throws -> Data {
    let httpMethod = method ?? (payload == nil ? "GET" : "POST")
    var request = try credentials.client.makeRequest(path, method: httpMethod, body: payload)
    request.timeoutInterval = 300  // 备份上传/下载放宽到 300 秒（系统默认 60 秒不够用）
    request.cachePolicy = .reloadIgnoringLocalCacheData
    credentials.authorize(&request)
    if let contentType {
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    } else if payload != nil {
      request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request, delegate: RejectHTTPRedirects())
    try assertCurrent(credentials)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    switch status {
    case 200: return data
    case 400:
      // 把后端返回的 400 原因透出来（FastAPI 返回 {"detail": "..."}），否则只会显示通用提示
      if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let detail = (json["detail"] as? String) ?? (json["error"] as? String),
        !detail.isEmpty {
        throw APIClient.APIError.message(detail)
      }
      throw APIClient.APIError.httpStatus(status)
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
        Button("导出最新备份", systemImage: "square.and.arrow.up") { Task { await backup.exportLatest() } }
        if let url = backup.exportURL {
          ShareLink(item: url) { Label("分享备份文件", systemImage: "square.and.arrow.up") }
        }
        if backup.busy { ProgressView() }
        if let message = backup.message { Text(message) }
      }
      Section("远端备份") {
        if backup.isEnabled { Text("自动备份已开启") }
        ForEach(backup.snapshots) { entry in
          Button {
            selected = entry
          } label: {
            LabeledContent(entry.date?.formatted(date: .abbreviated, time: .shortened) ?? entry.created_at,
              value: ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file))
          }
        }
        if backup.snapshots.isEmpty && !backup.busy { Text("暂无可用备份") }
      }
    }
    .navigationTitle("备份与恢复")
    .disabled(backup.busy)
    .task { await backup.refresh() }
    .refreshable { await backup.refresh() }
    .confirmationDialog("恢复这份备份？", isPresented: Binding(get: { selected != nil },
      set: { if !$0 { selected = nil } }), presenting: selected) { entry in
        Button("恢复这份备份", role: .destructive) { Task { await backup.restore(entry) } }
      } message: { _ in
        Text("此操作会替换本机记录。恢复前请先用“立即完整备份”保存当前数据。")
      }
  }
}
