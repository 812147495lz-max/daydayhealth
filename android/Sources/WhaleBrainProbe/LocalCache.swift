import Foundation
import CryptoKit

/// Server-isolated snapshots, preserving the last verified response when offline.
struct LocalCache {
  static func namespace(_ server: String) -> String {
    let digest = SHA256.hash(data: Data(server.utf8))
    return digest.map { String(format: "%02x", Int($0)) }.joined()
  }

  private static func path(server: String, resource: String) throws -> URL {
    #if SKIP
    let base = URL.applicationSupportDirectory
    #else
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    #endif
    let directory = base.appendingPathComponent("DayDayHealthCache", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("\(namespace(server))-\(resource).json")
  }

  // SKIP DECLARE: fun <T> save(value: T, server: String, resource: String)
  static func save<T: Codable>(_ value: T, server: String, resource: String) throws {
    let snapshot = CacheSnapshot(savedAt: Date(), data: value)
    #if SKIP
    /* SKIP REPLACE:
    val payload = if (value == null) NSNull() else JSONSerialization.jsonObject(
        with = JSONEncoder().encode(value), options = JSONSerialization.ReadingOptions.fragmentsAllowed)
    */
    let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value),
      options: JSONSerialization.ReadingOptions.fragmentsAllowed)
    let envelope: [String: Any] = [
      "savedAt": snapshot.savedAt.timeIntervalSince1970 - 978307200.0,
      "data": payload
    ]
    let data = try JSONSerialization.data(withJSONObject: envelope)
    #else
    let data = try JSONEncoder().encode(snapshot)
    #endif
    try data.write(to: path(server: server, resource: resource), options: Data.WritingOptions.atomic)
  }

  static func remove(server: String, resource: String) throws {
    try FileManager.default.removeItem(at: path(server: server, resource: resource))
  }

  // SKIP DECLARE: fun <T> load(server: String, resource: String, decode: (Data) -> T): CacheSnapshot<T>?
  static func load<T: Codable>(
    server: String, resource: String, decode: (Data) throws -> T
  ) -> CacheSnapshot<T>? {
    guard let url = try? path(server: server, resource: resource),
      let data = try? Data(contentsOf: url) else { return nil }
    #if SKIP
    guard let metadata = try? JSONDecoder().decode(CacheMetadata.self, from: data),
      let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let payload = fields["data"],
      let encoded = try? JSONSerialization.data(withJSONObject: payload,
        options: JSONSerialization.WritingOptions.fragmentsAllowed),
      let value = try? decode(encoded) else { return nil }
    return CacheSnapshot(savedAt: metadata.savedAt, data: value)
    #else
    return try? JSONDecoder().decode(CacheSnapshot<T>.self, from: data)
    #endif
  }

  #if !SKIP
  static func load<T: Codable>(
    server: String, resource: String, as type: T.Type
  ) -> CacheSnapshot<T>? {
    load(server: server, resource: resource, decode: { data in
      try JSONDecoder().decode(type, from: data)
    })
  }
  #endif
}

#if SKIP
private struct CacheMetadata: Decodable {
  let savedAt: Date
}

struct CacheSnapshot<T> {
  let savedAt: Date
  let data: T
}
#else
struct CacheSnapshot<T: Codable>: Codable {
  let savedAt: Date
  let data: T
}
#endif
