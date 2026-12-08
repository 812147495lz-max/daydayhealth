#if SKIP
import Foundation
import CryptoKit

// File-level declaration avoids relying on Skip's nested Codable/type inference.
private struct AndroidMetricSpec {
  let identifier: String
  let kind: String
  let unit: String
}

/// Android implementation of the original HealthMetricsSync public contract.
/// Health Connect reads are delegated to AndroidHealthAccess, not to HealthKit.
/// Only the record kinds exposed by the current AndroidHealthConnect adapter are used.
actor HealthMetricsSync {
  static let shared = HealthMetricsSync()
  static let mealSyncIDPrefix = "daydayhealth-meal-"

  private static let supportedMetrics: [AndroidMetricSpec] = [
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierHeartRate", kind: "heart_rate", unit: "bpm"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierRestingHeartRate", kind: "resting_heart_rate", unit: "bpm"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierOxygenSaturation", kind: "oxygen_saturation", unit: "%"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierBodyMass", kind: "body_mass", unit: "kg"),
    AndroidMetricSpec(identifier: "HKCategoryTypeIdentifierSleepAnalysis", kind: "sleep_minutes", unit: "min"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierDietaryEnergyConsumed", kind: "dietary_energy", unit: "kcal"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierDietaryProtein", kind: "dietary_protein", unit: "g"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierDietaryFatTotal", kind: "dietary_fat", unit: "g"),
    AndroidMetricSpec(identifier: "HKQuantityTypeIdentifierDietaryCarbohydrates", kind: "dietary_carbohydrates", unit: "g")
  ]

  private static func spec(_ identifier: String) -> AndroidMetricSpec? {
    supportedMetrics.first { $0.identifier == identifier }
  }

  func authorize() async throws {
    let granted = try await AndroidHealthAccess.authorize()
    guard granted > 0 else {
      throw APIClient.APIError.message("尚未授权 Health Connect 健康数据读取。")
    }
  }

  /// This first Android adapter has bounded reads and durable uploads, but does NOT
  /// provide Health Connect delete/change tokens. Do not claim full archive parity.
  func synchronize(client: APIClient) async throws -> Int {
    let instanceID = try await LegacyServerIdentity.shared.instanceID(client: client)
    let namespace = LocalCache.namespace(client.server + instanceID)
    // Drain previously persisted batches before reading again after a network failure.
    try await flush(client: client, namespace: namespace)

    let checkpointKey = "wbAndroidHealthMetricsCheckpoint-\(namespace)"
    let lastSuccess = UserDefaults.standard.double(forKey: checkpointKey)
    let end = Date()
    // A bounded first import avoids an unbounded Health Connect history scan;
    // revisit the last 24h to pick up delayed or corrected records.
    let beginning = lastSuccess > 0
      ? max(end.addingTimeInterval(Double(-30 * 86400)), Date(timeIntervalSince1970: lastSuccess - 86400))
      : end.addingTimeInterval(Double(-30 * 86400))
    var changes: [HealthMetricChange] = []
    for spec in Self.supportedMetrics {
      try Task.checkCancellation()
      guard try await AndroidHealthAccess.canRead(spec.identifier) else { continue }
      let records = try await AndroidHealthAccess.samples(spec.identifier, range: beginning...end)
      for record in records where record.mealClientID == nil {
        let value: Double
        if spec.kind == "sleep_minutes" {
          guard let stage = record.category, [1, 3, 4, 5].contains(where: { $0 == stage }),
                record.end > record.start else { continue }
          value = (record.end - record.start) / 60
        } else {
          guard let numeric = record.value, numeric.isFinite else { continue }
          value = numeric
        }
        let sample = HealthMetricUpload(
          external_id: record.id.uuidString,
          kind: spec.kind,
          observed_at: Date(timeIntervalSince1970: record.start),
          value: value,
          unit: spec.unit
        )
        changes.append(HealthMetricChange(sample: sample, deletedID: nil))
      }
    }

    // Queue before uploading. Failed uploads retain the existing SQLite outbox.
    // Stable external IDs make a repeated window an upsert rather than a new record.
    let count = changes.count
    for start in stride(from: 0, to: changes.count, by: 100) {
      let endIndex = min(start + 100, changes.count)
      try await HealthOutboxDB.shared.enqueue(Array(changes[start..<endIndex]),
        namespace: namespace, kind: "android-metrics")
    }
    try await flush(client: client, namespace: namespace)
    // Advance only after the data has been durably delivered.
    UserDefaults.standard.set(end.timeIntervalSince1970, forKey: checkpointKey)
    return count
  }

  private func flush(client: APIClient, namespace: String) async throws {
    while true {
      let pending = try await HealthOutboxDB.shared.peek(HealthMetricChange.self,
        namespace: namespace, kind: "android-metrics", limit: 100)
      guard !pending.isEmpty else { return }
      _ = try await upload(pending.map(\.value), client: client)
      try await HealthOutboxDB.shared.acknowledge(pending.map(\.id))
    }
  }

  func localTrends(bucket: String, calendar: Calendar, refresh: Bool = false) async throws
    -> [String: [TrendPoint]] {
    let span: TimeInterval
    let aggregation: HealthBucket
    switch bucket {
    case "hour": span = 3.0 * 86400.0; aggregation = HealthBucket.hour
    case "month": span = 2.0 * 365.0 * 86400.0; aggregation = HealthBucket.month
    default: span = 45.0 * 86400.0; aggregation = HealthBucket.day
    }
    let end = Date()
    let beginning = end.addingTimeInterval(-span)
    let range: ClosedRange<Date> = beginning...end
    var result: [String: [TrendPoint]] = [:]
    for definition in HealthMetricCatalog.all where
      HealthMetricCatalog.mainIdentifiers.contains(where: { $0 == definition.identifier }) {
      guard let spec = Self.spec(definition.identifier) else { continue }
      if let points = try? await HealthTrendRepository.shared.series(for: definition,
        range: range, bucket: aggregation, calendar: calendar, refresh: refresh) {
        result[spec.kind] = points
      }
    }
    return result
  }

  func saveMeal(_ meal: MealEntry, requestPermission: Bool) async throws -> [HealthMetricUpload] {
    guard let items = meal.items, !items.isEmpty, items.allSatisfy({ $0.isValid }) else {
      throw APIClient.APIError.message("此设备无法写入这笔饮食记录。")
    }
    try await AndroidHealthAccess.saveMeal(id: meal.currentHealthRecordID, date: meal.date, name: meal.food,
      kcal: items.reduce(0.0) { $0 + $1.kcal }, protein: items.reduce(0.0) { $0 + $1.protein },
      fat: items.reduce(0.0) { $0 + $1.fat }, carbohydrate: items.reduce(0.0) { $0 + $1.carbs },
      prompt: requestPermission)
    await invalidateMealTrends()
    // Remote uploads use the meal's stable external IDs, not Android record IDs.
    return []
  }

  func mealExternalIDs(_ id: UUID) async throws -> [String] { [] }

  func removeMeal(_ id: UUID) async throws {
    try await AndroidHealthAccess.removeMeal(id)
    await invalidateMealTrends()
  }

  private func invalidateMealTrends() async {
    for identifier in MealTrendData.identifiers {
      await HealthTrendRepository.shared.invalidate(identifier: identifier)
    }
  }

  static func remoteMealIDs(_ id: UUID) -> [String] {
    MealTrendData.nutritionIDs.map { mealSyncIDPrefix + id.uuidString + "-" + $0 }
  }

  static func remoteMealSamples(_ meal: MealEntry) -> [HealthMetricUpload] {
    guard meal.isDeleted != true else { return [] }
    let ids = remoteMealIDs(meal.currentHealthRecordID)
    return MealTrendData.nutritionIDs.enumerated().compactMap { index, identifier in
      guard let spec = Self.spec(identifier),
        let value = MealTrendData.value(for: meal, identifier: identifier),
        value.isFinite, value >= 0 else { return nil }
      return HealthMetricUpload(external_id: ids[index], kind: spec.kind,
        observed_at: meal.date, value: value, unit: spec.unit)
    }
  }

  func uploadMeal(_ samples: [HealthMetricUpload], deleting ids: [String],
                  client: APIClient) async throws {
    let limit = 500
    var remaining = Array(ids)
    while remaining.count > limit {
      let changes = remaining.prefix(limit).map { HealthMetricChange(sample: nil, deletedID: $0) }
      _ = try await upload(changes, client: client, stableBatchID: true)
      remaining = Array(remaining.dropFirst(limit))
    }
    let changes = samples.map { HealthMetricChange(sample: $0, deletedID: nil) }
      + remaining.map { HealthMetricChange(sample: nil, deletedID: $0) }
    if !changes.isEmpty {
      _ = try await upload(changes, client: client, stableBatchID: true)
    }
  }

  private func upload(_ changes: [HealthMetricChange], client: APIClient,
                      stableBatchID: Bool = false) async throws -> HealthBatchReceipt {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = JSONEncoder.DateEncodingStrategy.iso8601
    let deleted = changes.compactMap(\.deletedID)
    let deletedSet = Set(deleted)
    let samples = changes.compactMap(\.sample).filter { !deletedSet.contains($0.external_id) }
    encoder.outputFormatting = JSONEncoder.OutputFormatting.sortedKeys
    let source = "android_health"
    let content = try encoder.encode(HealthBatchRequest(
      batch_id: "", source: source, samples: samples, deleted_ids: deleted))
    let batchID = SHA256.hash(data: content).map { String(format: "%02x", Int($0)) }.joined()
    let request = HealthBatchRequest(batch_id: batchID, source: source,
      samples: samples, deleted_ids: deleted)
    return try await client.send("/v1/health/sync/batch", method: "POST",
      body: encoder.encode(request), redirectDelegate: RejectHTTPRedirects(),
  decode: { data in try JSONDecoder().decode(HealthBatchReceipt.self, from: data) })
  }
}
#endif
