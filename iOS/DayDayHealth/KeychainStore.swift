import Foundation
import Security

enum KeychainStore {
  private static let service = "DayDayHealth"
  private static let account = "api_key"

  static func save(_ token: String) throws {
    try saveData(Data(token.utf8), account: account)
  }

  /// 模型凭证按业务账号隔离：同一个 Keychain 项不再全账号共用。
  /// 账号用 ChatTopicStore.identity() 的同一算法（fnos|server|userID，未登录为 device-only），
  /// 再经 LocalCache.namespace 哈希成 Keychain account 后缀。
  /// 老版本只有一个 "direct_model" 项：首次读取时迁到当前账号名下并删掉旧项，
  /// 此后切换账号不会再读到上一个账号的 Key。
  private static func directModelIdentity() -> String {
    guard let session = loadFNOS() else { return ChatTopicStore.deviceIdentity }
    let id = session.userID ?? session.username ?? "unknown"
    return "fnos|\(session.server)|\(id)"
  }

  private static func directModelAccount() -> String {
    "direct_model|" + LocalCache.namespace(directModelIdentity())
  }

  private static func deleteAccount(_ account: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw NSError(domain: "Keychain", code: Int(status))
    }
  }

  static func saveDirectModel(_ configuration: DirectModelConfiguration) throws {
    try saveData(JSONEncoder().encode(configuration), account: directModelAccount())
    // 删掉旧的共用项，避免切账号后被别的账号读到。
    try? deleteAccount("direct_model")
  }

  static func loadDirectModel() -> DirectModelConfiguration? {
    if let data = loadData(account: directModelAccount()),
       let config = try? JSONDecoder().decode(DirectModelConfiguration.self, from: data) {
      return config
    }
    // 老版本迁移：只有当前账号名下没有时才迁一次，迁完删旧项。
    guard let data = loadData(account: "direct_model"),
          let config = try? JSONDecoder().decode(DirectModelConfiguration.self, from: data) else { return nil }
    try? saveData(data, account: directModelAccount())
    try? deleteAccount("direct_model")
    return config
  }

  static func clearDirectModel() throws {
    try deleteAccount(directModelAccount())
    try deleteAccount("direct_model")
  }

  struct MealNASConnection: Codable {
    let address: String
    let key: String
  }

  static func loadMealNAS() -> MealNASConnection? {
    guard let data = loadData(account: "meal_nas") else { return nil }
    return try? JSONDecoder().decode(MealNASConnection.self, from: data)
  }

  static func saveFNOS(_ credentials: FNOSWorkoutCredentials) throws {
    try saveData(JSONEncoder().encode(credentials), account: "fnos_workouts")
  }

  static func loadFNOS() -> FNOSWorkoutCredentials? {
    guard let data = loadData(account: "fnos_workouts") else { return nil }
    return try? JSONDecoder().decode(FNOSWorkoutCredentials.self, from: data)
  }

  /// The installed bundle suffix identifies the keychain service used by older releases.
  /// New installations use the current service exclusively.
  private static var readableServices: [String] {
    guard let suffix = Bundle.main.bundleIdentifier?.split(separator: ".").last.map(String.init),
      suffix != service else { return [service] }
    return [service, suffix]
  }

  static func clearFNOS() throws {
    for name in readableServices {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: name,
        kSecAttrAccount as String: "fnos_workouts"
      ]
      let status = SecItemDelete(query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw NSError(domain: "Keychain", code: Int(status))
      }
    }
  }

  private static func saveData(_ data: Data, account: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account
    ]
    let updates = [kSecValueData as String: data]
    let existing = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
    if existing == errSecSuccess { return }
    guard existing == errSecItemNotFound else {
      throw NSError(domain: "Keychain", code: Int(existing))
    }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else {
      throw NSError(domain: "Keychain", code: Int(status))
    }
  }

  static func load() -> String? {
    loadData(account: account).flatMap { String(data: $0, encoding: .utf8) }
  }

  private static func loadData(account: String) -> Data? {
    for name in readableServices {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: name,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
      ]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { continue }
      guard status == errSecSuccess, let data = result as? Data else { return nil }
      if name != service {
        // Retain the original item so an interrupted migration can be retried safely.
        try? saveData(data, account: account)
      }
      return data
    }
    return nil
  }
}
