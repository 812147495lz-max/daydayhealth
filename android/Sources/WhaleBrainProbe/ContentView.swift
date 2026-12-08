import SwiftUI
#if !SKIP
import Charts
#endif

/// The application shell only owns navigation and shared UI state.
struct ContentView: View {
  @ObservedObject var store: HealthStore
  @EnvironmentObject private var digest: DailyDigest
  @Environment(\.scenePhase) private var scenePhase: ScenePhase

  @State private var selectedTab = 0
  @ObservedObject private var accountSync = AccountSync.shared

  var body: some View {
    TabView(selection: $selectedTab) {
      NavigationStack {
        ChatScreen(store: store)
      }
      .tabItem { Label("管家", systemImage: "bubble.left.and.bubble.right") }
      .tag(0)

      NavigationStack {
        WorkoutsScreen(store: store, reauthenticate: { selectedTab = 3 })
      }
      .tabItem { Label("训练与饮食", systemImage: "list.bullet.rectangle") }
      .tag(1)

      NavigationStack {
        HealthTrendsScreen(store: store)
      }
      .tabItem { Label("健康趋势", systemImage: "chart.xyaxis.line") }
      .tag(2)

      NavigationStack {
        SettingsScreen(store: store)
      }
      .tabItem { Label("设置", systemImage: "gearshape") }
      .tag(3)
    }
    #if SKIP
    // 卡顿修复（构建 41）：切 tab 去掉 SkipUI 默认的淡入淡出过渡（fade+scale）。
    // 真机录屏（2026-12-02）显示切页时新旧两页重叠残影、过渡中途卡住：过渡期间
    // 两页同屏渲染，且新页首次组合与动画抢主线程。iOS 侧切 tab 本来就没有过渡。
    // .none = 零时长淡入淡出，只影响 TabView；NavigationStack 的推入/弹出过渡不受影响。
    .tabViewTransitions { _ in NavDisplayTransitionOptions(NavDisplayTransitionOptions.TransitionPreset.none) }
    #endif
    .onChange(of: digest.topicRequest, initial: true) { previous, request in
      if request != nil || previous != nil { selectedTab = 0 }
    }
    // 界面对齐（构建 39）：iPhone 标签栏是白色悬浮胶囊；安卓侧 SkipUI 默认用
    // 系统栏底色（灰蓝 #E8EDF3），且随页面不同深浅不一，显式指定白色。
    .toolbarBackground(HealthTheme.surface, for: .tabBar)
    .tint(HealthTheme.accent)
    .task {
      store.restoreCache()
      async let legacy = store.refresh()
      await legacy
    }
    .task(id: scenePhase) {
      guard scenePhase == ScenePhase.active else { return }
      while !Task.isCancelled {
        await store.synchronizeTraining()
        do { try await Task.sleep(for: Duration.seconds(60)) }
        catch { return }
      }
    }
    .task(id: scenePhase) {
      guard scenePhase == ScenePhase.active else { return }
      await store.uploadPendingMeals()
    }
    .task(id: scenePhase) {
      guard scenePhase == ScenePhase.active else { return }
      while !Task.isCancelled {
        await store.resumeSynchronization()
        do { try await Task.sleep(for: Duration.seconds(3600)) }
        catch { return }
      }
    }
  }
}

struct TrendPoint: Codable, Identifiable, Sendable, Equatable {
  let epoch: Double
  let value: Double
  var sampleCount: Int? = nil
  var minimum: Double? = nil
  var maximum: Double? = nil
  var sampleID: UUID? = nil

  var id: Double { epoch }
  var chartID: String { sampleID?.uuidString ?? String(epoch) }
  var date: Date { Date(timeIntervalSince1970: epoch) }
}
