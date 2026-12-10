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
  func memory() -> HealthMemory {
    HealthMemory(id: id, topicID: topicID, day: day, kind: kind, text: text,
      sources: sources, sensitive: sensitive, vector: [], embedding: "")
  }
}

/// 按记录持久化的 outbox；服务端修订号（不是设备时间）解决并发写冲突。
@MainActor
final class AppSync: ObservableObject {
  static let shared = AppSync()
  @Published private(set) var revision = 0
  @Published private(set) var status: String? = nil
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
        result["message|" + topic.id + ":" + message.id] = try encode(AppSyncMessage(topicID: topic.id, message: message))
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
    var memories: [HealthMemory] = HealthMemoryStore.load(identity: activeIdentity)
    var reports: [DailyDigestReport] = []
    let digestKey = "wbDailyDigestReports." + LocalCache.namespace(activeIdentity)
    let priorReports = defaults.data(forKey: digestKey)
      .flatMap { try? JSONDecoder().decode([DailyDigestReport].self, from: $0) } ?? []
    for record in records.values {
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
      if record.kind == "memory" {
        let memory = try JSONDecoder().decode(AppSyncMemory.self, from: payload).memory()
        // 本机已有的记忆不动（本地扫描负责维护），只补缺失的。
        if !memories.contains(where: { $0.id == memory.id }) { memories.append(memory) }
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
      try LocalCache.save(memories, server: activeIdentity, resource: HealthMemoryStore.resource)
    }
    if records.values.contains(where: { $0.kind == "digest" }) {
      defaults.set(try encode(reports.sorted { $0.date > $1.date }), forKey: digestKey)
      DailyDigest.shared.loadLatest()
    }
    state.baseline = try capture()
    try persist()
    revision += 1
  }

  func synchronize() async {
    guard !running else { return }
    running = true
    defer { running = false }
    do {
      try activate()
      guard let credentials = KeychainStore.loadFNOS(), credentials.mustChangePassword != true,
        credentials.userID != nil else { return }
      let identity = activeIdentity
      try checkpoint()
      for _ in 0..<32 {
        try Task.checkCancellation()
        let mutations = Array(state.pending.prefix(16))
        let request = AppSyncRequest(device_id: deviceID, cursor: state.cursor, mutations: mutations)
        var httpRequest = try credentials.client.makeRequest("/api/v1/app-sync/exchange", method: "POST", body: encode(request))
        credentials.authorize(&httpRequest)
        let (data, response) = try await URLSession.shared.data(for: httpRequest, delegate: RejectHTTPRedirects())
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard httpStatus == 200 else { throw APIClient.APIError.httpStatus(httpStatus) }
        let reply = try JSONDecoder().decode(AppSyncResponse.self, from: data)
        guard activeIdentity == identity, ChatTopicStore.identity() == identity,
          KeychainStore.loadFNOS()?.token == credentials.token else { return }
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
        // 一次持久化把游标、记录、确认和冲突副本一起提交。
        try persist()
        if !reply.outcomes.isEmpty || !reply.changes.isEmpty || needsMaterialization {
          try materialize()
          needsMaterialization = false
        }
        if !reply.has_more && state.pending.isEmpty { break }
      }
      status = state.conflicts.isEmpty ? "账号数据已同步" : "账号数据已同步；并发修改副本已保留"
    } catch {
      status = "账号同步待重试：\(error.localizedDescription)"
    }
  }

  private func accept(_ record: AppSyncRecord) {
    if (state.records[record.key]?.revision ?? 0) <= record.revision { state.records[record.key] = record }
  }
}
