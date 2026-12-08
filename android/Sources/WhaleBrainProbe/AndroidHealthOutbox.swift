#if SKIP
import Foundation

/// Android storage for the existing health outbox contract.
actor HealthOutboxDB {
  static let shared = HealthOutboxDB()
  // SKIP REPLACE: private val storage = AndroidOutboxStore(ProcessInfo.processInfo.androidContext)
  private let storage = 0

  private init() {}

  struct Queued<T> {
    let id: Int64
    let value: T
  }

  func enqueue<T: Encodable>(_ values: [T], namespace: String, kind: String,
                            anchorKey: String? = nil, anchorData: Data? = nil) throws {
    let encoder = JSONEncoder()
    let payloads = try values.map { value in try encoder.encode(value) }
    // SKIP REPLACE: storage.enqueue(namespace, kind, payloads.collection.map { it.kotlin() }, anchorKey, anchorData?.kotlin())
    return
  }

  func backupData() throws -> Data {
    // SKIP REPLACE: return@run Data(platformValue = storage.backupData())
    return Data()
  }

  func anchorData(for key: String) throws -> Data? {
    // SKIP REPLACE: return@run storage.anchorData(key)?.let { Data(platformValue = it) }
    return nil
  }

  func peek<T: Decodable>(_ type: T.Type, namespace: String, kind: String,
                          limit: Int) throws -> [Queued<T>] {
    let decoder = JSONDecoder()
    // SKIP REPLACE: return@run skip.lib.Array(storage.peek(namespace, kind, limit).map { row -> Queued(id = row.id, value = decoder.decoder(from = Data(platformValue = row.payload)).singleValueContainer().decode(type)) })
    return []
  }

  func acknowledge(_ ids: [Int64]) throws {
    // SKIP REPLACE: storage.acknowledge(ids.collection.toList())
    return
  }

  func migrateLegacy<T: Codable>(_ type: T.Type, directory: String,
                                 namespace: String, kind: String) throws {
    let key = "\(directory)::\(namespace)::\(kind)"
    // SKIP INSERT: if (storage.hasMigration(key)) return@run
    let file = URL.applicationSupportDirectory.appendingPathComponent(directory, isDirectory: true)
      .appendingPathComponent("\(namespace).json")
    let oldValues: [T]
    if FileManager.default.fileExists(atPath: file.path) {
      /* SKIP REPLACE:
      val container = JSONDecoder().decoder(from = Data(contentsOf = file)).unkeyedContainer()
      val decoded = mutableListOf<T>()
      while (!container.isAtEnd) decoded.add(container.decode(type))
      oldValues = skip.lib.Array(decoded)
      */
      oldValues = try JSONDecoder().decode([T].self, from: Data(contentsOf: file))
    } else { oldValues = [] }
    let encoder = JSONEncoder()
    let payloads = try oldValues.map { value in try encoder.encode(value) }
    // SKIP REPLACE: storage.migrate(key, namespace, kind, payloads.collection.map { it.kotlin() })
    return
  }
}
#endif
