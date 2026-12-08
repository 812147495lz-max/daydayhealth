import Foundation

struct ChatTopicEntry: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var title: String
  var createdAt: Date
  var updatedAt: Date
  var remoteConversationID: String?
  var legacyCacheKey: String?
  var archiveDay: String? = nil
  var remoteHistoryIDs: [String]? = nil
  var dailyDigestID: String? = nil
}

struct ChatTopicIndex: Codable {
  var selectedID: String
  var topics: [ChatTopicEntry]
}

@MainActor
enum ChatTopicStore {
  nonisolated static let deviceIdentity = "device-only"

  static func identity() -> String {
    guard let session = KeychainStore.loadFNOS() else { return deviceIdentity }
    let id = session.userID ?? session.username ?? "unknown"
    return "fnos|\(session.server)|\(id)"
  }

  nonisolated static func day(_ date: Date = .now) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
  }

  // 只碰 UserDefaults / JSON / 磁盘，和主线程没关系，标 nonisolated 让后台任务也能读索引
  // （读索引可能触发全量迁移：把全部话题历史读一遍按天重分组，之前在主线程跑也会卡住）。
  nonisolated static func key(for identity: String) -> String {
    "wbTopics.v2.\(LocalCache.namespace(identity))"
  }

  nonisolated static func cacheKey(for topic: ChatTopicEntry, identity: String) -> String {
    topic.legacyCacheKey ?? "conversation|\(identity)|\(topic.id)"
  }

  nonisolated static func load(for identity: String) -> ChatTopicIndex {
    guard let data = UserDefaults.standard.data(forKey: key(for: identity)),
      let saved = try? JSONDecoder().decode(ChatTopicIndex.self, from: data) else {
      if identity == deviceIdentity,
        let legacy = UserDefaults.standard.string(forKey: "wbLocalChatTopic"), !legacy.isEmpty {
        let messages = ConversationLine.localHistory(in: legacy)
        if let first = messages.first {
          let topic = ChatTopicEntry(id: "legacy-local", title: "", createdAt: first.date ?? .now,
            updatedAt: .now, remoteConversationID: nil, legacyCacheKey: legacy)
          if let migrated = try? migrate(ChatTopicIndex(selectedID: topic.id, topics: [topic]), identity: identity) {
            return migrated
          }
        }
      }
      return ChatTopicIndex(selectedID: "", topics: [])
    }
    guard saved.topics.contains(where: { $0.archiveDay == nil }) else { return saved }
    // Retain original caches until the entire migration has been saved successfully.
    do { return try migrate(saved, identity: identity) }
    catch { return saved }
  }

  nonisolated private static func migrate(_ saved: ChatTopicIndex, identity: String) throws -> ChatTopicIndex {
    var grouped: [String: [ConversationLine]] = [:]
    var remote: [String: Set<String>] = [:]
    for topic in saved.topics {
      let messages = ConversationLine.localHistory(in: cacheKey(for: topic, identity: identity))
      let date = topic.archiveDay ?? day(topic.createdAt)
      if let id = topic.remoteConversationID { remote[date, default: []].insert(id) }
      remote[date, default: []].formUnion(topic.remoteHistoryIDs ?? [])
      for line in messages {
        grouped[topic.archiveDay ?? day(line.date ?? topic.createdAt), default: []].append(line)
      }
      if !remote[date, default: []].isEmpty { grouped[date, default: []] += [] }
    }
    var topics: [ChatTopicEntry] = []
    for date in grouped.keys.sorted(by: >) {
      let topic = entry(day: date)
      var ids = Set<String>()
      let messages = grouped[date, default: []].sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        .filter { ids.insert($0.id).inserted }
      try LocalCache.save(messages, server: cacheKey(for: topic, identity: identity), resource: ConversationLine.resource)
      var archived = topic
      archived.dailyDigestID = messages.first(where: { $0.id.hasPrefix("wb-digest-") })?.id
      archived.remoteHistoryIDs = remote[date].map { Array($0).sorted() }
      topics.append(archived)
    }
    let index = ChatTopicIndex(selectedID: topics.first?.id ?? "", topics: topics)
    save(index, for: identity)
    return index
  }

  nonisolated private static func entry(day: String) -> ChatTopicEntry {
    ChatTopicEntry(id: "daily-" + day, title: day, createdAt: .now, updatedAt: .now,
      remoteConversationID: nil, legacyCacheKey: nil, archiveDay: day)
  }

  @discardableResult
  static func addDailyDigest(_ report: DailyDigestReport, identity: String) throws -> String {
    guard let content = report.openingMessage else { return "" }
    let window = DailyDigestWindow(now: .now)
    let reportDay = window.date(from: report.date) ?? window.yesterday
    let date = day(window.calendar.date(byAdding: .day, value: 1, to: reportDay) ?? window.today)
    var index = load(for: identity)
    var topic = index.topics.first(where: { $0.archiveDay == date }) ?? entry(day: date)
    topic.dailyDigestID = report.id
    let key = cacheKey(for: topic, identity: identity)
    var messages = ConversationLine.localHistory(in: key)
    messages.removeAll { $0.id == report.id }
    messages.insert(ConversationLine(id: report.id, role: "assistant", content: content,
      date: reportDay), at: 0)
    try LocalCache.save(messages, server: key, resource: ConversationLine.resource)
    if let offset = index.topics.firstIndex(where: { $0.id == topic.id }) { index.topics[offset] = topic }
    else { index.topics.append(topic) }
    index.topics.sort { ($0.archiveDay ?? "") > ($1.archiveDay ?? "") }
    if date == day() || index.selectedID.isEmpty { index.selectedID = topic.id }
    save(index, for: identity)
    return topic.id
  }

  nonisolated static func save(_ index: ChatTopicIndex, for identity: String) {
    guard let data = try? JSONEncoder().encode(index) else { return }
    UserDefaults.standard.set(data, forKey: key(for: identity))
  }
}
