import Foundation
#if SKIP
import Foundation

enum AndroidHealthAccess {
  struct Sample {
    let id: UUID
    let start: Double
    let end: Double
    let source: String
    let value: Double?
    let category: Int?
    let secondaryValue: Double?
    let name: String?
    let mealClientID: String?
  }

  static func authorize() async throws -> Int {
    // SKIP REPLACE: return@run AndroidHealthConnect.authorize(ProcessInfo.processInfo.androidContext)
    return 0
  }

  /// Number of our Health Connect permissions already granted, without showing any UI.
  static func grantedPermissionCount() async throws -> Int {
    // SKIP REPLACE: return@run AndroidHealthConnect.grantedPermissionCount(ProcessInfo.processInfo.androidContext)
    return 0
  }

  static func saveMeal(id: UUID, date: Date, name: String, kcal: Double, protein: Double,
                       fat: Double, carbohydrate: Double, prompt: Bool) async throws {
    /* SKIP INSERT:
    AndroidHealthConnect.saveMeal(ProcessInfo.processInfo.androidContext, id.kotlin(),
        date.timeIntervalSince1970, name, kcal, protein, fat, carbohydrate, prompt)
    */
  }

  static func removeMeal(_ id: UUID) async throws {
    // SKIP INSERT: AndroidHealthConnect.removeMeal(ProcessInfo.processInfo.androidContext, id.kotlin())
  }

  static func hasAnyRecords() async throws -> Bool {
    // SKIP REPLACE: return@run AndroidHealthConnect.hasAnyRecords(ProcessInfo.processInfo.androidContext)
    return false
  }

  static func canRead(_ identifier: String) async throws -> Bool {
    // SKIP REPLACE: return@run AndroidHealthConnect.canRead(ProcessInfo.processInfo.androidContext, identifier)
    return false
  }

  static func bounds(_ identifier: String) async throws -> [Sample] {
    /* SKIP REPLACE:
    return@run Array(AndroidHealthConnect.bounds(ProcessInfo.processInfo.androidContext, identifier).map {
        Sample(id = UUID(platformValue = it.id), start = it.start, end = it.end,
            source = it.source, value = it.value, category = it.category,
            secondaryValue = it.secondaryValue, name = it.name, mealClientID = it.mealClientID)
    })
    */
    return []
  }

  static func samples(_ identifier: String, range: ClosedRange<Date>, limit: Int = 0) async throws -> [Sample] {
    let start = range.lowerBound.timeIntervalSince1970
    let end = range.upperBound.timeIntervalSince1970
    /* SKIP REPLACE:
    return@run Array(AndroidHealthConnect.samples(ProcessInfo.processInfo.androidContext, identifier, start, end, limit).map {
        Sample(id = UUID(platformValue = it.id), start = it.start, end = it.end,
            source = it.source, value = it.value, category = it.category,
            secondaryValue = it.secondaryValue, name = it.name, mealClientID = it.mealClientID)
    })
    */
    return []
  }
}
#endif

#if SKIP
func decodeTrendDictionary(_ data: Data) throws -> [String: [TrendPoint]] {
  // SKIP INSERT: return JSONDecoder().decode(Dictionary::class, keyType = String::class, valueType = Array::class, nestedElementType = TrendPoint::class, from = data)
}
#else
func decodeTrendDictionary(_ data: Data) throws -> [String: [TrendPoint]] {
  try JSONDecoder().decode([String: [TrendPoint]].self, from: data)
}
#endif
