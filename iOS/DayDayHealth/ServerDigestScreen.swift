import SwiftUI

// MARK: - 后台日报页
// 服务端每天 06:00（可在设置里改）生成，写进 daily_digests；
// App 进页面或回到前台时拉 latest。没有服务器推送。
// 正文只从 content 读，不与本机 wbDailyDigestReports 混写。

/// 取到的日报放一份到本机（按账号隔离），离线也能看已取到的日报。
private struct ServerDigestCache: Codable {
  let digest: ServerDigest?
  let history: [ServerDigest]
}

@MainActor
final class ServerDigestViewModel: ObservableObject {
  @Published private(set) var digest: ServerDigest?
  @Published private(set) var settings: ServerDigestSettings?
  @Published private(set) var history: [ServerDigest] = []
  @Published private(set) var loading = false
  @Published private(set) var generating = false
  @Published var message: String?

  private static let cacheResource = "server-digests"

  private func readCache() {
    let cached = LocalCache.load(server: ChatTopicStore.identity(),
      resource: Self.cacheResource, as: ServerDigestCache.self)?.data
    if let cached {
      digest = cached.digest
      history = cached.history
    }
  }

  private func writeCache() {
    try? LocalCache.save(ServerDigestCache(digest: digest, history: history),
      server: ChatTopicStore.identity(), resource: Self.cacheResource)
  }

  func load() async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    // 先显示本机缓存（离线也能看），再去服务端刷新。
    readCache()
    do {
      async let latest = ServerDigestClient.fetchLatest()
      async let past = ServerDigestClient.fetchHistory(limit: 30)
      async let current = ServerDigestClient.fetchSettings()
      digest = try await latest
      history = try await past
      settings = try await current
      message = nil
      writeCache()
    } catch {
      message = error.localizedDescription
    }
  }

  func generate() async {
    guard !generating else { return }
    generating = true
    defer { generating = false }
    do {
      digest = try await ServerDigestClient.generate(force: true)
      history = try await ServerDigestClient.fetchHistory(limit: 30)
      message = nil
      writeCache()
    } catch let error as URLError where error.code == .timedOut {
      // 超时不代表没生成：服务端仍会继续，重新拉一次就能看到。
      message = "请求超时，服务端可能仍在生成，稍后刷新查看。"
      await load()
    } catch {
      message = error.localizedDescription
    }
  }
}

struct ServerDigestScreen: View {
  @ObservedObject var store: HealthStore
  @StateObject private var model = ServerDigestViewModel()
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    List {
      DigestSettingsSection(store: store)
      if let digest = model.digest {
        Section {
          LabeledContent("日期", value: digest.digest_date)
          LabeledContent("状态", value: digest.statusText)
        }
        if digest.status != "no_key" {
          Section {
            switch digest.status {
            case "ready":
              if let content = digest.content, !content.isEmpty {
                markdownText(content)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .textSelection(.enabled)
              }
            case "pending":
              Text(pendingText)
                .foregroundStyle(.secondary)
            case "generating":
              HStack {
                ProgressView()
                Text("生成中…").foregroundStyle(.secondary)
              }
            case "failed":
              Text(digest.content ?? "生成失败")
              if let error = digest.error, !error.isEmpty {
                Text(error).font(.footnote).foregroundStyle(.secondary)
              }
              Text("后台已自动重试 \(digest.attempts) 次。")
                .font(.footnote).foregroundStyle(.secondary)
              Button("手动重试") { Task { await model.generate() } }
                .disabled(model.generating)
            default:
              Text(digest.content ?? digest.statusText)
                .foregroundStyle(.secondary)
            }
            if model.generating { ProgressView("正在生成…") }
          }
        }
        if model.history.count > 1 {
          Section("历史") {
            ForEach(model.history.dropFirst()) { item in
              NavigationLink {
                ServerDigestDetail(digest: item)
              } label: {
                LabeledContent(item.digest_date, value: item.statusText)
              }
            }
          }
        }
      } else if model.loading {
        ProgressView("正在读取日报…")
      }
      if let message = model.message {
        Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
      }
    }
    .navigationTitle("后台日报")
    .navigationBarTitleDisplayMode(.inline)
    .refreshable { await model.load() }
    .task { await model.load() }
    .task(id: scenePhase) {
      if scenePhase == .active { await model.load() }
    }
  }

  private var pendingText: String {
    if let hour = model.settings?.hour {
      return "今日日报将在 \(String(format: "%02d:00", hour)) 生成。"
    }
    return "今日待生成。"
  }

  private func markdownText(_ content: String) -> Text {
    if let attributed = try? AttributedString(markdown: content) {
      return Text(attributed)
    }
    return Text(content)
  }
}

// MARK: - 后台日报设置（放在后台日报页里）
// 生成时间/时区/开关/通知在这里改。供应商不单独选，用的就是前台 AI 模型那套，
// 保存时把前台的地址和模型一起推给后端；前台没配过模型时，沿用后端现有的。

struct DigestSettingsSection: View {
  @ObservedObject var store: HealthStore
  @State private var providers: [ServerDigestProvider] = []
  @State private var hour = ServerDigestSettings.default.hour
  @State private var enabled = true
  @State private var loaded = false
  @State private var busy = false
  @State private var message: String?
  @State private var fallback: ServerDigestSettings?

  var body: some View {
    Section("设置") {
      Picker("生成时间", selection: $hour) {
        ForEach(0..<24, id: \.self) { value in
          Text(String(format: "%02d:00", value)).tag(value)
        }
      }
      Toggle("启用后台日报", isOn: $enabled)
      if busy { ProgressView("正在保存…") }
      if let message = message { Text(message).font(.footnote) }
    }
    .task { await load() }
    .onChange(of: hour) { _, _ in Task { await saveIfChanged() } }
    .onChange(of: enabled) { _, _ in Task { await saveIfChanged() } }
  }

  private func load() async {
    do {
      async let fetchedProviders = ServerDigestClient.fetchProviders()
      async let fetchedSettings = ServerDigestClient.fetchSettings()
      providers = try await fetchedProviders
      let current = try await fetchedSettings
      fallback = current
      hour = current.hour
      enabled = current.enabled
      loaded = true
      message = nil
      ServerDigestNotifier.sync(hour: current.hour, enabled: current.enabled)
    } catch {
      message = error.localizedDescription
    }
  }

  /// 改了就自动存，不用点保存。只在和上次存好的不一样时才发请求，
  /// 刚打开页面那次加载不触发。
  private func saveIfChanged() async {
    guard loaded, !busy else { return }
    guard fallback == nil || fallback?.hour != hour || fallback?.enabled != enabled else { return }
    await save()
  }

  private func save() async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      let provider: String
      let baseURL: String
      let modelID: String
      if let direct = store.directModel {
        provider = ServerDigestProviderSync.providerID(for: direct.baseURL, presets: providers)
        baseURL = DirectModelConfiguration.normalize(direct.baseURL)
        modelID = direct.model
      } else if let current = fallback {
        provider = current.provider
        baseURL = current.base_url
        modelID = current.model
      } else {
        let current = try await ServerDigestClient.fetchSettings()
        provider = current.provider
        baseURL = current.base_url
        modelID = current.model
      }
      // 时区不再单独选，直接用手机的时区。
      let timezone = TimeZone.current.identifier
      let updated = ServerDigestSettings(
        provider: provider, base_url: baseURL, model: modelID,
        hour: hour, timezone: timezone, enabled: enabled)
      _ = try await ServerDigestClient.saveSettings(updated)
      fallback = updated
      message = "已保存"
      ServerDigestNotifier.sync(hour: hour, enabled: enabled)
    } catch {
      message = error.localizedDescription
    }
  }
}

private struct ServerDigestDetail: View {
  let digest: ServerDigest

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Text(digest.digest_date).font(.headline)
        Text(digest.statusText).font(.subheadline).foregroundStyle(.secondary)
        if let content = digest.content, !content.isEmpty {
          if let attributed = try? AttributedString(markdown: content) {
            Text(attributed)
              .frame(maxWidth: .infinity, alignment: .leading)
              .textSelection(.enabled)
          } else {
            Text(content)
              .frame(maxWidth: .infinity, alignment: .leading)
              .textSelection(.enabled)
          }
        } else if let error = digest.error, !error.isEmpty {
          Text(error).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: 740, alignment: .leading)
      .frame(maxWidth: .infinity)
      .padding()
    }
    .navigationTitle("后台日报")
    .navigationBarTitleDisplayMode(.inline)
  }
}

