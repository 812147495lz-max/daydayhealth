import CryptoKit
import Foundation
import SwiftUI

// MARK: - 统一业务增量同步（POST /api/v1/app-sync/exchange）
// 协议与安卓 AccountSync、后端 whalebrain/app_sync.py 一致（schema_version 1）：
//   request  {schema_version: 1, device_id, cursor, mutations[]}
//   mutation {mutation_id, kind, record_id, base_revision, deleted, payload}
//   response {schema_version: 1, outcomes[], changes[], next_cursor, has_more}
// payload 是记录 JSON 的 base64（Data 用 JSONEncoder 默认就是 base64 字符串）。
// 修订号按记录单调递增、服务端分配；base_revision 落后返回 conflict，客户端保留本地副本。
// 同步饮食明细、聊天会话及消息、长期记忆文本、日报、删除记录。普通设置不同步。
// 摘要（coach-summaries）在本机已无写入方，不同步；健康窗口由 HealthKit 归档另行处理。

struct AppSyncRecord: Codable {
  let kind: String
  let record_id: String
  let revision: Int
  let deleted: Bool
  let payload: Data?
  let device_id: String
  var key: String { kind + "|" + record_id }
}

struct AppSyncMutation: Codable {
  var mutation_id = UUID().uuidString
  let kind: String
  let record_id: String
  var base_revision: Int
  let deleted: Bool
  let payload: Data?
  var key: String { kind + "|" + record_id }
}

private struct AppSyncRequest: Encodable {
  let schema_version = 1
  let device_id: String
  let cursor: String?
  let mutations: [AppSyncMutation]
}

private struct AppSyncOutcome: Decodable {
  let mutation_id: String
  let status: String
  let record: AppSyncRecord
}

private struct AppSyncResponse: Decodable {
  let schema_version: Int
  let outcomes: [AppSyncOutcome]
  let changes: [AppSyncRecord]
  let next_cursor: String
  let has_more: Bool
}

private struct AppSyncVerifyRecord: Encodable {
  let record_id: String
  let revision: Int
  let deleted: Bool
  let hash: String
}

private struct AppSyncVerifyKind: Encodable {
  let complete: Bool
  let records: [AppSyncVerifyRecord]
}

private struct AppSyncVerifyRequest: Encodable {
  let device_id: String
  let kinds: [String: AppSyncVerifyKind]
}

private struct AppSyncVerifyEntry: Decodable {
  let kind: String
  let record_id: String
}

private struct AppSyncVerifyMismatch: Decodable {
  let kind: String
  let record_id: String
  let server_revision: Int
  let server_deleted: Bool?
}

private struct AppSyncVerifyResponse: Decodable {
  let server_missing: [AppSyncVerifyEntry]
  let client_missing: [AppSyncVerifyEntry]
  let content_mismatch: [AppSyncVerifyMismatch]
  let state_mismatch: [AppSyncVerifyMismatch]
}

private struct AppSyncConflict: Codable {
  let local: AppSyncMutation
  let remote: AppSyncRecord
  let date: Date
}

private struct AppSyncState: Codable {
  var cursor: String? = nil
  var records: [String: AppSyncRecord] = [:]
  var baseline: [String: Data] = [:]
  var pending: [AppSyncMutation] = []
  var conflicts: [AppSyncConflict] = []
}

private struct AppSyncMeal: Codable {
  let id: UUID
  let date: Date
  let food: String
  let calories: Int?
  let occasion: MealOccasion?
  let items: [MealFoodEstimate]?
  let healthRecordID: UUID
  init(_ meal: MealEntry) {
    id = meal.id; date = meal.date; food = meal.food; calories = meal.calories
    occasion = meal.occasion; items = meal.items; healthRecordID = meal.currentHealthRecordID
  }
  func entry(previous: MealEntry?) -> MealEntry {
    var meal = MealEntry(id: id, date: date, food: food, calories: calories,
      occasion: occasion, items: items)
    meal.healthRecordID = healthRecordID
    if let previous, previous.currentHealthRecordID == healthRecordID {
      meal.healthReceipt = previous.healthReceipt
      meal.remoteUploaded = previous.remoteUploaded
      meal.retiredHealthRecords = previous.retiredHealthRecords
    } else {
      // 导入的记录只留在本机；不要把同一餐写进每台手机的健康库。
      meal.healthReceipt = []
      meal.remoteUploaded = true
      if let previous {
        var retired = previous.retiredHealthRecords ?? []
        if let receipt = previous.healthReceipt, !receipt.isEmpty {
          retired.append(RetiredMealHealthRecord(id: previous.currentHealthRecordID,
            externalIDs: receipt.map(\.external_id), removedFromRemote: true))
        }
        meal.retiredHealthRecords = retired.isEmpty ? nil : retired
      }
    }
    return meal
  }
}

private struct AppSyncMessage: Codable {
  let topicID: String
  let message: ConversationLine
}

/// 长期记忆只同步文本，不同步向量（向量可重建；瘦身备份也是这么处理的）。
private struct AppSyncMemory: Codable {
  let id: String
  let topicID: String
  let day: String
  let kind: String
  let text: String
  let sources: [String]
  let sensitive: Bool
  init(_ memory: HealthMemory) {
    id = memory.id; topicID = memory.topicID; day = memory.day; kind = memory.kind
    text = memory.text; sources = memory.sources; sensitive = memory.sensitive
  }
  /// 文本没变就保留本地已算好的向量（向量不上 NAS，同步覆盖时别清掉）；
  /// 文本变了或本地没有向量时留空，由后台重建补齐。
  func memory(previous: HealthMemory? = nil) -> HealthMemory {
    let reusable = previous.map {
      $0.id == id && $0.text == text && !$0.vector.isEmpty && !$0.embedding.isEmpty
    } ?? false
    return HealthMemory(id: id, topicID: topicID, day: day, kind: kind, text: text,
      sources: sources, sensitive: sensitive,
      vector: reusable ? (previous?.vector ?? []) : [],
      embedding: reusable ? (previous?.embedding ?? "") : "")
  }
}

/// 按记录持久化的 outbox；服务端修订号（不是设备时间）解决并发写冲突。
@MainActor
final class AppSync: ObservableObject {
  static let shared = AppSync()
  @Published private(set) var revision = 0
  @Published private(set) var status: String? = nil
  @Published private(set) var pendingCount = 0
  @Published private(set) var lastSyncDate: Date? = nil
  @Published private(set) var verifyMessage: String? = nil
  private var lastSyncFailed = false

  /// 有待传数据或上次同步失败时，前台定时和后台刷新都应再试。
  var hasPendingWork: Bool { pendingCount > 0 || lastSyncFailed }
  private var activeIdentity = ""
  private var state = AppSyncState()
  private var running = false
  private var needsMaterialization = true
  private let defaults = UserDefaults.standard
  private static let marker = "wbAppSyncActive.v1"

  var deviceID: String {
    let key = "wbAppSyncDevice.v1"
    if let saved = defaults.string(forKey: key) { return saved }
    let value = UUID().uuidString
    defaults.set(value, forKey: key)
    return value
  }

  private func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(value)
  }

  private func stateURL(_ identity: String) -> URL {
    URL.applicationSupportDirectory.appendingPathComponent("AppSync-v1")
      .appendingPathComponent(LocalCache.namespace(identity) + ".json")
  }

  private func persist() throws {
    guard !activeIdentity.isEmpty else { return }
    let url = stateURL(activeIdentity)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encode(state).write(to: url, options: .atomic)
  }

  func activate() throws {
    let identity = ChatTopicStore.identity()
    guard identity != activeIdentity else { return }
    let loaded: AppSyncState
    if FileManager.default.fileExists(atPath: stateURL(identity).path) {
      loaded = try JSONDecoder().decode(AppSyncState.self, from: Data(contentsOf: stateURL(identity)))
    } else { loaded = AppSyncState() }
    activeIdentity = identity
    state = loaded
    defaults.set(identity, forKey: Self.marker)
    needsMaterialization = true
    revision += 1
  }

  private func capture() throws -> [String: Data] {
    var result: [String: Data] = [:]
    let meals = MealEntry.decode(defaults.data(forKey: MealEntry.storageKey) ?? Data())
    for meal in meals where meal.isDeleted != true {
      result["meal|" + meal.id.uuidString] = try encode(AppSyncMeal(meal))
    }
    let index = ChatTopicStore.load(for: activeIdentity)
    for topic in index.topics {
      result["topic|" + topic.id] = try encode(topic)
      for message in ConversationLine.localHistory(in: ChatTopicStore.cacheKey(for: topic, identity: activeIdentity)) {
        // 同步不带图片：照片只留在本机和完整备份里，和瘦身备份一个做法。
        var shared = message
        shared.photos = nil
        result["message|" + topic.id + ":" + message.id] = try encode(AppSyncMessage(topicID: topic.id, message: shared))
      }
    }
    for memory in HealthMemoryStore.load(identity: activeIdentity) {
      result["memory|" + memory.id] = try encode(AppSyncMemory(memory))
    }
    let digestKey = "wbDailyDigestReports." + LocalCache.namespace(activeIdentity)
    if let data = defaults.data(forKey: digestKey),
       let reports = try? JSONDecoder().decode([DailyDigestReport].self, from: data) {
      for report in reports {
        var shared = report; shared.notificationDate = nil; shared.awaitingDelivery = false
        result["digest|" + report.id] = try encode(shared)
      }
    }
    return result
  }

  private func checkpoint() throws {
    let current = try capture()
    for key in Set(current.keys).union(state.baseline.keys).sorted() where current[key] != state.baseline[key] {
      let parts = key.split(separator: "|", maxSplits: 1).map { String($0) }
      guard parts.count == 2 else { continue }
      let mutation = AppSyncMutation(kind: parts[0], record_id: parts[1],
        base_revision: state.records[key]?.revision ?? 0, deleted: current[key] == nil, payload: current[key])
      state.pending.removeAll { $0.key == key }
      state.pending.append(mutation)
    }
    state.baseline = current
    try persist()
  }

  private func effective() -> [String: AppSyncRecord] {
    var records = state.records
    for mutation in state.pending {
      records[mutation.key] = AppSyncRecord(kind: mutation.kind, record_id: mutation.record_id,
        revision: mutation.base_revision, deleted: mutation.deleted, payload: mutation.payload, device_id: deviceID)
    }
    return records
  }

  private func materialize() throws {
    let records = effective()
    let previousMeals = MealEntry.decode(defaults.data(forKey: MealEntry.storageKey) ?? Data())
    var meals: [MealEntry] = []
    var topics: [ChatTopicEntry] = []
    var messages: [String: [ConversationLine]] = [:]
    var memoriesByID: [String: HealthMemory] = [:]
    for m in HealthMemoryStore.load(identity: activeIdentity) { memoriesByID[m.id] = m }
    var reports: [DailyDigestReport] = []
    let digestKey = "wbDailyDigestReports." + LocalCache.namespace(activeIdentity)
    let priorReports = defaults.data(forKey: digestKey)
      .flatMap { try? JSONDecoder().decode([DailyDigestReport].self, from: $0) } ?? []
    for record in records.values {
      // 记忆单独处理：远端更新覆盖本地，远端删除也删本地（按修订号后写为准）。
      if record.kind == "memory" {
        if record.deleted {
          memoriesByID.removeValue(forKey: record.record_id)
        } else if let payload = record.payload {
          let incoming = try JSONDecoder().decode(AppSyncMemory.self, from: payload)
          memoriesByID[incoming.id] = incoming.memory(previous: memoriesByID[incoming.id])
        }
        continue
      }
      if record.kind == "meal" {
        let previous = previousMeals.first { $0.id.uuidString == record.record_id }
        if record.deleted {
          if var removed = previous {
            var retired = removed.retiredHealthRecords ?? []
            if let receipts = removed.healthReceipt, !receipts.isEmpty {
              retired.append(RetiredMealHealthRecord(id: removed.currentHealthRecordID,
                externalIDs: receipts.map(\.external_id), removedFromRemote: true))
            }
            if !retired.isEmpty {
              removed.isDeleted = true; removed.items = nil; removed.healthReceipt = nil
              removed.retiredHealthRecords = retired; meals.append(removed)
            }
          }
        } else if let payload = record.payload {
          meals.append(try JSONDecoder().decode(AppSyncMeal.self, from: payload).entry(previous: previous))
        }
      }
      guard !record.deleted, let payload = record.payload else { continue }
      if record.kind == "topic" { topics.append(try JSONDecoder().decode(ChatTopicEntry.self, from: payload)) }
      if record.kind == "message" {
        let shared = try JSONDecoder().decode(AppSyncMessage.self, from: payload)
        messages[shared.topicID, default: []].append(shared.message)
      }
      if record.kind == "digest" {
        var report = try JSONDecoder().decode(DailyDigestReport.self, from: payload)
        let previous = priorReports.first { $0.id == report.id }
        report.notificationDate = previous?.notificationDate
        report.awaitingDelivery = previous?.awaitingDelivery ?? false
        reports.append(report)
      }
    }
    // 没进同步管理的旧记录原样保留。
    let managedIDs = Set(records.values.filter { $0.kind == "meal" }.map(\.record_id))
    meals += previousMeals.filter { !managedIDs.contains($0.id.uuidString) }
    defaults.set(try encode(meals.sorted { $0.date < $1.date }), forKey: MealEntry.storageKey)
    let existingIndex = ChatTopicStore.load(for: activeIdentity)
    let managedTopics = Set(records.values.filter { $0.kind == "topic" }.map(\.record_id))
    topics += existingIndex.topics.filter { !managedTopics.contains($0.id) }
    if topics.isEmpty && records.values.contains(where: { $0.kind == "topic" }) {
      ChatTopicStore.save(ChatTopicIndex(selectedID: "", topics: []), for: activeIdentity)
    }
    if !topics.isEmpty {
      let previous = ChatTopicStore.load(for: activeIdentity)
      topics.sort { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
      let selected = topics.contains(where: { $0.id == previous.selectedID }) ? previous.selectedID : topics[0].id
      ChatTopicStore.save(ChatTopicIndex(selectedID: selected, topics: topics), for: activeIdentity)
      for topic in topics {
        let lines = (messages[topic.id] ?? []).sorted {
          let a = $0.date ?? Date.distantPast; let b = $1.date ?? Date.distantPast
          return a == b ? $0.id < $1.id : a < b
        }
        try LocalCache.save(lines, server: ChatTopicStore.cacheKey(for: topic, identity: activeIdentity), resource: ConversationLine.resource)
      }
    }
    if records.values.contains(where: { $0.kind == "memory" }) {
      let memories = memoriesByID.values.sorted { ($0.day, $0.id) < ($1.day, $1.id) }
      try LocalCache.save(memories, server: activeIdentity, resource: HealthMemoryStore.resource)
      // 新增/文本变更的记忆向量是空的，后台补齐，不阻塞同步。
      if memories.contains(where: { $0.vector.isEmpty || $0.embedding.isEmpty }) {
        let identity = activeIdentity
        Task.detached(priority: .utility) {
          HealthMemoryStore.rebuildMissingVectors(identity: identity)
        }
      }
    }
    if records.values.contains(where: { $0.kind == "digest" }) {
      defaults.set(try encode(reports.sorted { $0.date > $1.date }), forKey: digestKey)
      DailyDigest.shared.loadLatest()
    }
    state.baseline = try capture()
    try persist()
    revision += 1
  }

  private var pendingSyncWork: Task<Void, Never>?

  /// 本地数据改了就记一笔，3 秒后自动同步一次（防抖）；前台打开时本来就会同步一次。
  func noteLocalChange() {
    pendingSyncWork?.cancel()
    pendingSyncWork = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      guard !Task.isCancelled else { return }
      await self?.synchronize()
    }
  }

  /// 恢复备份后调用：丢掉旧基线和游标，下次同步从头重抓、重拉，避免旧数据覆盖新的。
  func resetForRestore() {
    state = AppSyncState()
    activeIdentity = ""
    needsMaterialization = true
    try? FileManager.default.removeItem(at: stateURL(ChatTopicStore.identity()))
    revision += 1
  }

  private enum VerifyOutcome {
    case skipped
    case clean
    case repaired
    case failed
  }

  /// 同步请求发送：body ≥4KB 且 gzip 能省 10% 以上时压缩（复用备份的 Level 3）。
  /// 后端还没支持解压时（400/415/422）自动用原始 JSON 重发一次，
  /// 前后端部署顺序不敏感；协议、游标、校验字段全部不变。
  private func sendSync(path: String, body: Data,
                        credentials: FNOSWorkoutCredentials) async throws -> (Data, HTTPURLResponse?) {
    let compressed: Data? = await Task.detached(priority: .utility) {
      guard body.count >= 4096, body.count <= 32 * 1024 * 1024,
            let gzip = AppBackup.gzip(body),
            gzip.count <= 8 * 1024 * 1024,
            gzip.count * 10 < body.count * 9 else { return nil }
      return gzip
    }.value
    func attempt(_ payload: Data, gzipped: Bool) async throws -> (Data, HTTPURLResponse?) {
      var request = try credentials.client.makeRequest(path, method: "POST", body: payload)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      if gzipped { request.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
      credentials.authorize(&request)
      let (data, response) = try await URLSession.shared.data(for: request, delegate: RejectHTTPRedirects())
      return (data, response as? HTTPURLResponse)
    }
    if let compressed {
      let (data, response) = try await attempt(compressed, gzipped: true)
      if let status = response?.statusCode, [400, 415, 422].contains(status) {
        return try await attempt(body, gzipped: false)
      }
      return (data, response)
    }
    return try await attempt(body, gzipped: false)
  }

  /// 已删除会话在备份文件里的名前缀（namespace(cacheKey)），给备份清单
  /// deleted_topic_ids 用：后端靠它区分主动删除和意外丢失。
  /// 标准 cacheKey 可由 topic id 推导；旧版 legacyCacheKey 的会话靠删除时
  /// ChatScreen 记录的精确前缀补齐，两边取并集。
  func deletedTopicSessionPrefixes() -> [String] {
    try? activate()
    var prefixes = Set(UserDefaults.standard.stringArray(forKey: "wbDeletedTopicSessions.v1") ?? [])
    for record in state.records.values where record.kind == "topic" && record.deleted {
      for identity in [activeIdentity, ChatTopicStore.deviceIdentity] where !identity.isEmpty {
        prefixes.insert(LocalCache.namespace("conversation|\(identity)|\(record.record_id)"))
      }
    }
    return prefixes.sorted()
  }

  /// 校验：把本机各 kind 的记录（id/修订号/删除状态/内容 hash）发给服务端比对，
  /// 漏的补传、缺的重拉、内容或状态不一致按修订号新的一方修复。
  /// 自动校验一小时最多跑一次；force 用于手动校验和修复后复检。
  /// 单请求最多 16000 条：整类打包 complete=true；超大类分片 complete=false
  /// （分片不查 client_missing，新记录靠交换游标拉取）。
  /// 有待传的记录不参加校验（还没上服务端），所在类降为分片避免误报缺失。
  private func verify(credentials: FNOSWorkoutCredentials, force: Bool) async -> VerifyOutcome {
    let lastKey = "wbAppSyncLastVerify.v1"
    let last = defaults.double(forKey: lastKey)
    guard force || last == 0 || Date().timeIntervalSince1970 - last > 3600 else { return .skipped }
    let pendingKeys = Set(state.pending.map(\.key))
    var byKind: [String: [AppSyncVerifyRecord]] = [:]
    var incompleteKinds: Set<String> = []
    for record in effective().values {
      if pendingKeys.contains(record.key) {
        incompleteKinds.insert(record.kind)
        continue
      }
      let hash = record.deleted ? "" : SHA256.hash(data: record.payload ?? Data())
        .map { String(format: "%02x", $0) }.joined()
      byKind[record.kind, default: []].append(AppSyncVerifyRecord(
        record_id: record.record_id, revision: record.revision,
        deleted: record.deleted, hash: hash))
    }
    guard !byKind.isEmpty else { return .skipped }
    // 打包请求：整类优先，超大类分片。
    var requests: [[String: AppSyncVerifyKind]] = []
    var current: [String: AppSyncVerifyKind] = [:]
    var currentCount = 0
    for (kind, records) in byKind {
      if records.count > 16000 {
        if !current.isEmpty { requests.append(current); current = [:]; currentCount = 0 }
        var offset = 0
        while offset < records.count {
          let shard = Array(records[offset..<min(offset + 16000, records.count)])
          requests.append([kind: AppSyncVerifyKind(complete: false, records: shard)])
          offset += shard.count
        }
        continue
      }
      if currentCount + records.count > 16000 {
        requests.append(current); current = [:]; currentCount = 0
      }
      current[kind] = AppSyncVerifyKind(complete: !incompleteKinds.contains(kind), records: records)
      currentCount += records.count
    }
    if !current.isEmpty { requests.append(current) }

    var queued = 0
    var pullNeeded = false
    var failed = false
    for kinds in requests {
      do {
        let request = AppSyncVerifyRequest(device_id: deviceID, kinds: kinds)
        let (data, response) = try await sendSync(
          path: "/api/v1/app-sync/verify", body: encode(request), credentials: credentials)
        let httpStatus = response?.statusCode ?? 0
        guard httpStatus == 200 else { failed = true; continue }
        let reply = try JSONDecoder().decode(AppSyncVerifyResponse.self, from: data)
        // 服务端没有的：本机重传（base_revision 0，服务端按新记录收）。
        for entry in reply.server_missing {
          let key = entry.kind + "|" + entry.record_id
          guard let record = effective()[key], !state.pending.contains(where: { $0.key == key }) else { continue }
          state.pending.append(AppSyncMutation(kind: entry.kind, record_id: entry.record_id,
            base_revision: 0, deleted: record.deleted, payload: record.payload))
          queued += 1
        }
        // 内容/状态不一致：服务端修订号更新就重拉覆盖本机；否则本机版本补传。
        for entry in reply.content_mismatch + reply.state_mismatch {
          let key = entry.kind + "|" + entry.record_id
          guard let record = effective()[key] else { continue }
          if entry.server_revision > record.revision {
            pullNeeded = true
          } else if !state.pending.contains(where: { $0.key == key }) {
            state.pending.append(AppSyncMutation(kind: entry.kind, record_id: entry.record_id,
              base_revision: entry.server_revision, deleted: record.deleted, payload: record.payload))
            queued += 1
          }
        }
        // 本机没有的：游标清零，下一轮交换从头重拉（accept 按修订号幂等）。
        if !reply.client_missing.isEmpty { pullNeeded = true }
      } catch {
        failed = true
      }
    }
    if pullNeeded { state.cursor = nil }
    if queued > 0 || pullNeeded { try? persist() }
    pendingCount = state.pending.count
    if queued > 0 || pullNeeded {
      verifyMessage = "完整性校验发现差异：补传 \(queued) 条\(pullNeeded ? "、需重拉" : "")\(failed ? "（部分校验请求失败）" : "")"
      return .repaired
    }
    if failed {
      verifyMessage = "完整性校验失败，稍后自动重试"
      return .failed
    }
    defaults.set(Date().timeIntervalSince1970, forKey: lastKey)
    verifyMessage = "完整性校验通过"
    return .clean
  }

  private enum ExchangeResult {
    case completed
    case incomplete
    case aborted
  }

  /// 一轮交换：把待传发出去、把远端变化拉回来，直到两边都没有为止（最多 32 轮）。
  private func exchange(credentials: FNOSWorkoutCredentials, identity: String) async throws -> ExchangeResult {
    try checkpoint()
    pendingCount = state.pending.count
    for _ in 0..<32 {
      try Task.checkCancellation()
      let mutations = Array(state.pending.prefix(16))
      let request = AppSyncRequest(device_id: deviceID, cursor: state.cursor, mutations: mutations)
      let (data, response) = try await sendSync(
        path: "/api/v1/app-sync/exchange", body: encode(request), credentials: credentials)
      let httpStatus = response?.statusCode ?? 0
      guard httpStatus == 200 else { throw APIClient.APIError.httpStatus(httpStatus) }
      let reply = try JSONDecoder().decode(AppSyncResponse.self, from: data)
      guard activeIdentity == identity, ChatTopicStore.identity() == identity,
        KeychainStore.loadFNOS()?.token == credentials.token else { return .aborted }
      guard reply.schema_version == 1 else { throw APIClient.APIError.message("账号同步协议版本不匹配。") }
      // 先把请求挂起期间产生的新改动记下来，再应用远端变化。
      try checkpoint()
      for outcome in reply.outcomes {
        if outcome.status == "conflict",
           let mutation = mutations.first(where: { $0.mutation_id == outcome.mutation_id }) {
          state.conflicts.append(AppSyncConflict(local: mutation, remote: outcome.record, date: Date()))
        }
        state.pending.removeAll { $0.mutation_id == outcome.mutation_id }
        accept(outcome.record)
        for i in state.pending.indices where state.pending[i].key == outcome.record.key {
          state.pending[i].base_revision = outcome.record.revision
        }
      }
      for record in reply.changes { accept(record) }
      state.cursor = reply.next_cursor
      // 先把远端变化落到本地，再持久化游标；中断后游标没推，下次会重拉同一批（幂等）。
      if !reply.outcomes.isEmpty || !reply.changes.isEmpty || needsMaterialization {
        try materialize()
        needsMaterialization = false
      } else {
        try persist()
      }
      pendingCount = state.pending.count
      if !reply.has_more && state.pending.isEmpty { return .completed }
    }
    return .incomplete
  }

  func synchronize() async {
    await synchronize(forceVerify: false)
  }

  /// 设置页手动入口：立即同步并强制校验，差异当场补传/重拉并复检。
  func manualSync() async {
    await synchronize(forceVerify: true)
  }

  private func synchronize(forceVerify: Bool) async {
    guard !running else { return }
    running = true
    defer {
      running = false
      pendingCount = state.pending.count
    }
    do {
      try activate()
      guard let credentials = KeychainStore.loadFNOS(), credentials.mustChangePassword != true,
        credentials.userID != nil else { return }
      let identity = activeIdentity
      var result = try await exchange(credentials: credentials, identity: identity)
      if result == .completed {
        // 校验发现差异就补传/重拉，再复检一次确认修好（最多两轮校验）。
        for round in 0..<2 {
          guard let creds = KeychainStore.loadFNOS() else { break }
          let outcome = await verify(credentials: creds, force: forceVerify || round > 0)
          guard case .repaired = outcome else { break }
          result = try await exchange(credentials: credentials, identity: identity)
          if result != .completed { break }
        }
      }
      pendingCount = state.pending.count
      if result == .aborted { return }
      if result == .completed && state.pending.isEmpty {
        lastSyncDate = Date()
        lastSyncFailed = false
        status = state.conflicts.isEmpty ? "账号数据已同步" : "账号数据已同步；并发修改副本已保留"
      } else {
        lastSyncFailed = true
        status = "账号同步未完成，仍有 \(state.pending.count) 条待传，稍后自动重试"
      }
    } catch {
      lastSyncFailed = true
      pendingCount = state.pending.count
      status = "账号同步待重试：\(error.localizedDescription)"
    }
  }

  private func accept(_ record: AppSyncRecord) {
    if (state.records[record.key]?.revision ?? 0) <= record.revision { state.records[record.key] = record }
  }
}
