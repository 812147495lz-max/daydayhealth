import Foundation
import SwiftUI

struct AccountSyncRecord: Codable {
  let kind: String
  let record_id: String
  let revision: Int
  let deleted: Bool
  let payload: Data?
  let device_id: String
  var key: String { kind + "|" + record_id }
}
struct AccountSyncMutation: Codable {
  var mutation_id = UUID().uuidString
  let kind: String
  let record_id: String
  var base_revision: Int
  let deleted: Bool
  let payload: Data?
  var key: String { kind + "|" + record_id }
}
private struct AccountSyncRequest: Encodable {
  let schema_version = 1
  let device_id: String
  let cursor: String?
  let mutations: [AccountSyncMutation]
}
private struct AccountSyncOutcome: Decodable {
  let mutation_id: String
  let status: String
  let record: AccountSyncRecord
}
private struct AccountSyncResponse: Decodable {
  let schema_version: Int
  let outcomes: [AccountSyncOutcome]
  let changes: [AccountSyncRecord]
  let next_cursor: String
  let has_more: Bool
}
private struct AccountSyncConflict: Codable {
  let local: AccountSyncMutation
  let remote: AccountSyncRecord
  let date: Date
}
private struct AccountSyncState: Codable {
  var cursor: String? = nil
  var records: [String: AccountSyncRecord] = [:]
  var baseline: [String: Data] = [:]
  var pending: [AccountSyncMutation] = []
  var conflicts: [AccountSyncConflict] = []
  var localHealth: [String: Data] = [:]
}
struct AccountSharedMeal: Codable {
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
      // Imported records stay in the app; do not write the same meal to every phone's health store.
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
private struct AccountSharedMessage: Codable {
  let topicID: String
  let message: ConversationLine
}
private struct AccountSharedSummary: Codable {
  let topicID: String
  let summary: CoachSummary
}
private struct AccountSharedPreference: Codable {
  let key: String
  var number: Double? = nil
  var flag: Bool? = nil
  var strings: [String]? = nil
  var data: Data? = nil
}
struct AccountHealthWindow: Codable {
  let metric: String
  let device: String
  let day: Double
  let points: [TrendPoint]
  let events: [HealthTimelineEvent]
}

/// Durable per-record outbox. The server revision, not device time, resolves concurrent writes.
@MainActor
final class AccountSync: ObservableObject {
  static let shared = AccountSync()
  @Published private(set) var revision = 0
  @Published private(set) var status: String? = nil
  private var activeIdentity = ""
  private var state = AccountSyncState()
  private var running = false
  private var needsMaterialization = true
  private var lastHealthRead = Date.distantPast
  private let defaults = UserDefaults.standard
  private static let marker = "wbAccountSyncActive.v1"
  private static let numberKeys = [MealGoalSettings.weightKey, MealGoalSettings.lossKey, MealGoalSettings.currentWeightKey]
  private static let flagKeys = ["wbSensitiveChartsEnabled", "wbMealTrendFavoritesAdded"]
  private static let dataKeys = [MealEnergyMath.completionKey, PackagedNutritionLabel.storageKey]
  private static let arrayKeys = ["wbFavoriteHealthMetrics"]
  static var preferenceKeys: [String] { numberKeys + flagKeys + dataKeys + arrayKeys }

  var deviceID: String {
    let key = "wbAccountSyncDevice.v1"
    if let saved = defaults.string(forKey: key) { return saved }
    let value = UUID().uuidString
    defaults.set(value, forKey: key)
    return value
  }
  // SKIP DECLARE: fun <T : Any> encode(value: T): Data
  private func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(value)
  }
  private func stateURL(_ identity: String) -> URL {
    URL.applicationSupportDirectory.appendingPathComponent("AccountSync-v1")
      .appendingPathComponent(LocalCache.namespace(identity) + ".json")
  }
  private func persist() throws {
    guard !activeIdentity.isEmpty else { return }
    let url = stateURL(activeIdentity)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encode(state).write(to: url, options: .atomic)
  }
  private func stashKey(_ identity: String) -> String { "wbAccountLocal.v1." + LocalCache.namespace(identity) }
  private func saveLocal(_ identity: String) throws {
    var preferences: [String: AccountSharedPreference] = [:]
    for key in Self.preferenceKeys { preferences[key] = preference(key) }
    let local = AccountLocalState(meals: defaults.data(forKey: MealEntry.storageKey), preferences: preferences)
    defaults.set(try encode(local), forKey: stashKey(identity))
  }
  private struct AccountLocalState: Codable {
    let meals: Data?
    let preferences: [String: AccountSharedPreference]
  }
  func activate() throws {
    let identity = ChatTopicStore.identity()
    guard identity != activeIdentity else { return }
    let loaded: AccountSyncState
    if FileManager.default.fileExists(atPath: stateURL(identity).path) {
      loaded = try JSONDecoder().decode(AccountSyncState.self, from: Data(contentsOf: stateURL(identity)))
    } else { loaded = AccountSyncState() }
    // Recover the last owner across process restarts before exposing another account's local meals.
    let previous = activeIdentity.isEmpty ? defaults.string(forKey: Self.marker) : activeIdentity
    if let previous, previous != identity { try saveLocal(previous) }
    let firstOwnerKey = "wbAccountSyncFirstOwner.v1"
    let firstLogin = identity != ChatTopicStore.deviceIdentity && defaults.string(forKey: firstOwnerKey) == nil
    if firstLogin {
      // Claim pre-upgrade/device-only local data once; later accounts remain isolated.
      try saveLocal(identity)
      defaults.set(identity, forKey: firstOwnerKey)
      let anonymous = ChatTopicStore.load(for: ChatTopicStore.deviceIdentity)
      if defaults.data(forKey: ChatTopicStore.key(for: identity)) == nil {
        ChatTopicStore.save(anonymous, for: identity)
        for topic in anonymous.topics {
          let history = ConversationLine.localHistory(in: ChatTopicStore.cacheKey(for: topic, identity: ChatTopicStore.deviceIdentity))
          try LocalCache.save(history, server: ChatTopicStore.cacheKey(for: topic, identity: identity), resource: ConversationLine.resource)
        }
      }
    }
    if previous != identity {
      if previous == nil { try saveLocal(ChatTopicStore.deviceIdentity) }
      let local = defaults.data(forKey: stashKey(identity)).flatMap {
        try? JSONDecoder().decode(AccountLocalState.self, from: $0)
      }
      // Preserve pre-upgrade anonymous meals only on this device; never bind them to a login automatically.
      defaults.set(local?.meals ?? Data(), forKey: MealEntry.storageKey)
      for key in Self.preferenceKeys {
        defaults.removeObject(forKey: key)
        if let pref = local?.preferences[key] { apply(pref) }
      }
    }
    activeIdentity = identity
    state = loaded
    defaults.set(identity, forKey: Self.marker)
    lastHealthRead = Date.distantPast
    needsMaterialization = true
    revision += 1
  }
  private func preference(_ key: String) -> AccountSharedPreference? {
    guard defaults.object(forKey: key) != nil else { return nil }
    var pref = AccountSharedPreference(key: key)
    if Self.numberKeys.contains(key) { pref.number = defaults.double(forKey: key) }
    else if Self.flagKeys.contains(key) { pref.flag = defaults.bool(forKey: key) }
    else if Self.dataKeys.contains(key) { pref.data = defaults.data(forKey: key) }
    else {
      #if SKIP
      // SKIP INSERT: pref.strings = AndroidBackupPlist.loadFavorites()?.sorted()
      #else
      pref.strings = defaults.stringArray(forKey: key)?.sorted()
      #endif
    }
    return pref
  }
  private func apply(_ pref: AccountSharedPreference) {
    guard Self.preferenceKeys.contains(pref.key) else { return }
    if let number = pref.number { defaults.set(number, forKey: pref.key) }
    if let flag = pref.flag { defaults.set(flag, forKey: pref.key) }
    if let strings = pref.strings {
      #if SKIP
      // SKIP INSERT: AndroidBackupPlist.storeFavorites(strings)
      #else
      defaults.set(strings, forKey: pref.key)
      #endif
    }
    if let data = pref.data { defaults.set(data, forKey: pref.key) }
  }
  private func capture() throws -> [String: Data] {
    var result: [String: Data] = state.localHealth
    let meals = MealEntry.decode(defaults.data(forKey: MealEntry.storageKey) ?? Data())
    for meal in meals where meal.isDeleted != true {
      result["meal|" + meal.id.uuidString] = try encode(AccountSharedMeal(meal))
    }
    let index = ChatTopicStore.load(for: activeIdentity)
    for topic in index.topics {
      result["topic|" + topic.id] = try encode(topic)
      for summary in CoachSummary.local(in: ChatTopicStore.cacheKey(for: topic, identity: activeIdentity)) {
        result["summary|" + topic.id + ":" + summary.id] = try encode(AccountSharedSummary(topicID: topic.id, summary: summary))
      }
      for message in ConversationLine.localHistory(in: ChatTopicStore.cacheKey(for: topic, identity: activeIdentity)) {
        result["message|" + topic.id + ":" + message.id] = try encode(AccountSharedMessage(topicID: topic.id, message: message))
      }
    }
    let digestKey = "wbDailyDigestReports." + LocalCache.namespace(activeIdentity)
    if let data = defaults.data(forKey: digestKey), let reports = try? JSONDecoder().decode([DailyDigestReport].self, from: data) {
      for report in reports {
        var shared = report; shared.notificationDate = nil; shared.awaitingDelivery = false
        result["digest|" + report.id] = try encode(shared)
      }
    }
    for key in Self.preferenceKeys {
      if let pref = preference(key) { result["preference|" + key] = try encode(pref) }
    }
    return result
  }
  private func checkpoint() throws {
    let current = try capture()
    for key in Set(current.keys).union(state.baseline.keys).sorted() where current[key] != state.baseline[key] {
      let parts = key.split(separator: "|", maxSplits: 1).map { String($0) }
      guard parts.count == 2 else { continue }
      let mutation = AccountSyncMutation(kind: parts[0], record_id: parts[1],
        base_revision: state.records[key]?.revision ?? 0, deleted: current[key] == nil, payload: current[key])
      state.pending.removeAll { $0.key == key }
      state.pending.append(mutation)
    }
    state.baseline = current
    try saveLocal(activeIdentity)
    try persist()
  }
  private func effective() -> [String: AccountSyncRecord] {
    var records = state.records
    for mutation in state.pending {
      records[mutation.key] = AccountSyncRecord(kind: mutation.kind, record_id: mutation.record_id,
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
    var summaries: [String: [CoachSummary]] = [:]
    var reports: [DailyDigestReport] = []
    let digestKey = "wbDailyDigestReports." + LocalCache.namespace(activeIdentity)
    let priorReports = defaults.data(forKey: digestKey).flatMap { try? JSONDecoder().decode([DailyDigestReport].self, from: $0) } ?? []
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
          meals.append(try JSONDecoder().decode(AccountSharedMeal.self, from: payload).entry(previous: previous))
        }
      }
      guard !record.deleted, let payload = record.payload else { continue }
      if record.kind == "topic" { topics.append(try JSONDecoder().decode(ChatTopicEntry.self, from: payload)) }
      if record.kind == "message" {
        let shared = try JSONDecoder().decode(AccountSharedMessage.self, from: payload)
        messages[shared.topicID, default: []].append(shared.message)
      }
      if record.kind == "summary" {
        let shared = try JSONDecoder().decode(AccountSharedSummary.self, from: payload)
        summaries[shared.topicID, default: []].append(shared.summary)
      }
      if record.kind == "digest" {
        var report = try JSONDecoder().decode(DailyDigestReport.self, from: payload)
        let previous = priorReports.first { $0.id == report.id }
        report.notificationDate = previous?.notificationDate
        report.awaitingDelivery = previous?.awaitingDelivery ?? false
        reports.append(report)
      }
      if record.kind == "preference" { apply(try JSONDecoder().decode(AccountSharedPreference.self, from: payload)) }
    }
    for record in records.values where record.kind == "preference" && record.deleted {
      if Self.preferenceKeys.contains(record.record_id) { defaults.removeObject(forKey: record.record_id) }
    }
    // Preserve records not yet uploaded as well as pending native cleanup tombstones.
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
        try LocalCache.save(summaries[topic.id] ?? [], server: ChatTopicStore.cacheKey(for: topic, identity: activeIdentity), resource: "coach-summaries")
      }
    }
    if records.values.contains(where: { $0.kind == "digest" }) {
      defaults.set(try encode(reports.sorted { $0.date > $1.date }), forKey: digestKey)
      DailyDigest.shared.loadLatest()
    }
    state.baseline = try capture()
    try saveLocal(activeIdentity)
    try persist()
    revision += 1
  }
  func synchronize(healthEnabled: Bool) async {
    guard !running else { return }
    running = true
    defer { running = false }
    do {
      try activate()
      guard let credentials = KeychainStore.loadFNOS(), credentials.mustChangePassword != true,
        credentials.userID != nil else { return }
      let identity = activeIdentity
      try checkpoint()
      if healthEnabled && Date().timeIntervalSince(lastHealthRead) > 300 {
        try await captureHealth(identity: identity)
        guard activeIdentity == identity, ChatTopicStore.identity() == identity else { return }
        try checkpoint()
      }
      for _ in 0..<32 {
        try Task.checkCancellation()
        let mutations = Array(state.pending.prefix(16))
        let request = AccountSyncRequest(device_id: deviceID, cursor: state.cursor, mutations: mutations)
        var httpRequest = try credentials.client.makeRequest("/api/v1/app-sync/exchange", method: "POST", body: encode(request))
        credentials.authorize(&httpRequest)
        let (data, response) = try await URLSession.shared.data(for: httpRequest, delegate: RejectHTTPRedirects())
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard httpStatus == 200 else { throw APIClient.APIError.httpStatus(httpStatus) }
        let reply = try JSONDecoder().decode(AccountSyncResponse.self, from: data)
        guard activeIdentity == identity, ChatTopicStore.identity() == identity,
          KeychainStore.loadFNOS()?.token == credentials.token else { return }
        guard reply.schema_version == 1 else { throw APIClient.APIError.message("账号同步协议版本不匹配。") }
        // Capture edits made while the network request was suspended before applying remote changes.
        try checkpoint()
        for outcome in reply.outcomes {
          if outcome.status == "conflict", let mutation = mutations.first(where: { $0.mutation_id == outcome.mutation_id }) {
            state.conflicts.append(AccountSyncConflict(local: mutation, remote: outcome.record, date: Date()))
          }
          state.pending.removeAll { $0.mutation_id == outcome.mutation_id }
          accept(outcome.record)
          for i in state.pending.indices where state.pending[i].key == outcome.record.key {
            state.pending[i].base_revision = outcome.record.revision
          }
        }
        for record in reply.changes { accept(record) }
        state.cursor = reply.next_cursor
        // One durable state file commits cursor, records, acknowledgements and conflict copies together.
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
  private func accept(_ record: AccountSyncRecord) {
    if (state.records[record.key]?.revision ?? 0) <= record.revision { state.records[record.key] = record }
  }
  private func captureHealth(identity: String) async throws {
    let end = Date()
    let start = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970 / 86400.0) * 86400.0 - 30.0 * 86400.0)
    let range = start...end
    for metric in HealthMetricCatalog.all where !metric.isSpecial {
      try Task.checkCancellation()
      guard ChatTopicStore.identity() == identity else { return }
      #if SKIP
      guard (try? await AndroidHealthAccess.canRead(metric.identifier)) == true else { continue }
      #endif
      var points: [TrendPoint]
      let events: [HealthTimelineEvent]
      do {
        if metric.isEvent {
          points = []; events = try await HealthTrendRepository.shared.events(for: metric, range: range, limit: nil, localOnly: true)
        } else {
          events = []; points = try await HealthTrendRepository.shared.series(for: metric, range: range,
            bucket: HealthBucket.day, calendar: Calendar.current, refresh: true, preserveSamples: true, localOnly: true)
        }
      } catch { continue }
      #if !SKIP
      // The wire convention is percent 0...100; native HealthKit charts still use fractions.
      if metric.source_unit == "%" && metric.display_unit == "%" {
        points = points.map { accountSyncScaledPoint($0, scale: 100.0) }
      }
      #endif
      guard ChatTopicStore.identity() == identity else { return }
      var days = Set(points.map { floor($0.epoch / 86400.0) * 86400.0 })
      days.formUnion(events.map { floor($0.start.timeIntervalSince1970 / 86400.0) * 86400.0 })
      // Replacing a successfully read window propagates record corrections and deletions.
      let prefix = "health_window|" + metric.identifier + ":" + deviceID + ":"
      for key in Array(state.localHealth.keys) where key.hasPrefix(prefix) {
        if let payload = state.localHealth[key], let window = try? JSONDecoder().decode(AccountHealthWindow.self, from: payload),
          window.day >= start.timeIntervalSince1970 { state.localHealth.removeValue(forKey: key) }
      }
      for day in days.sorted() {
        let window = AccountHealthWindow(metric: metric.identifier, device: deviceID, day: day,
          points: points.filter { $0.epoch >= day && $0.epoch < day + 86400.0 },
          events: events.filter { $0.start.timeIntervalSince1970 >= day && $0.start.timeIntervalSince1970 < day + 86400.0 })
        let data = try encode(window)
        guard data.count < 2_800_000 else { throw APIClient.APIError.message("单日健康记录超过同步分片上限，原记录已保留。") }
        state.localHealth[prefix + String(Int(day))] = data
      }
    }
    lastHealthRead = end
  }
  func healthWindows(_ identifier: String) -> [AccountHealthWindow] {
    guard ChatTopicStore.identity() == activeIdentity, activeIdentity != ChatTopicStore.deviceIdentity else { return [] }
    return effective().values.filter { $0.kind == "health_window" && !$0.deleted }.compactMap { record in
      guard let data = record.payload, let window = try? JSONDecoder().decode(AccountHealthWindow.self, from: data),
        window.metric == identifier else { return nil }
      #if !SKIP
      if let metric = HealthMetricCatalog.all.first(where: { $0.identifier == identifier }),
        metric.source_unit == "%", metric.display_unit == "%" {
        return AccountHealthWindow(metric: window.metric, device: window.device, day: window.day,
          points: window.points.map { accountSyncScaledPoint($0, scale: 0.01) }, events: window.events)
      }
      #endif
      return window
    }
  }
}

func accountSyncScaledPoint(_ point: TrendPoint, scale: Double) -> TrendPoint {
  TrendPoint(epoch: point.epoch, value: point.value * scale, sampleCount: point.sampleCount,
    minimum: point.minimum.map { $0 * scale }, maximum: point.maximum.map { $0 * scale }, sampleID: point.sampleID)
}
