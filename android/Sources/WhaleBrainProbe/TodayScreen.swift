import SwiftUI

struct TodayScreen: View {
  @ObservedObject var store: HealthStore

  private var upcoming: [TaskItem] {
    store.tasks.filter { !$0.isTerminal }.prefix(3).map { $0 }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: HorizontalAlignment.leading, spacing: 22) {
        header
        if !store.configured {
          HealthCard {
            StateMessage(
              symbol: "network.slash", title: "连接后端",
              detail: "先到「设置」连接你的后台。"
            )
          }
        } else if store.isLoading && !store.isLoaded {
          ProgressView("正在读取真实记录…")
            .frame(maxWidth: CGFloat.infinity, minHeight: 180)
        } else {
          overview
          upcomingTasks
          dataNotice
        }
        if let error = store.errorMessage {
          StatusLine(message: error, isError: true)
            .accessibilityIdentifier("dashboardError")
        }
      }
      .padding(HealthTheme.spacing)
      .frame(maxWidth: 740)
      .frame(maxWidth: CGFloat.infinity)
    }
    .background(HealthTheme.background)
    .navigationTitle("今日概览")
    .topBarMatchingBackground()
    .refreshable { await store.refresh() }
    .toolbar {
      ToolbarItem(placement: ToolbarItemPlacement.topBarTrailing) {
        Button {
          Task { await store.refresh() }
        } label: {
          Image(systemName: "arrow.clockwise")
            .frame(width: 44, height: 44)
        }
        .accessibilityLabel("刷新概览")
        .disabled(store.isLoading)
      }
    }
  }

  private var header: some View {
    HStack(spacing: 14) {
      Image(systemName: "water.waves")
        .font(Font.system(size: 29, weight: Font.Weight.medium))
        .foregroundStyle(HealthTheme.accent)
        .frame(width: 58, height: 58)
        .background(HealthTheme.subtle, in: Rectangle())
        .accessibilityHidden(true)
      VStack(alignment: HorizontalAlignment.leading, spacing: 4) {
        Text("让训练有迹可循")
          .font(Font.title2.weight(Font.Weight.bold))
      }
      Spacer()
    }
  }

  private var overview: some View {
    VStack(alignment: HorizontalAlignment.leading, spacing: 12) {
      SectionTitle("本周进度")
      HealthCard {
        if let report = store.summary {
          HStack(alignment: VerticalAlignment.firstTextBaseline, spacing: 8) {
            Text("\(report.recorded_sessions)")
              .font(dayDayTabularDigits(Font.system(size: 44, weight: Font.Weight.bold, design: Font.Design.rounded)))
            Text("次训练记录")
              .font(Font.subheadline)
              .foregroundStyle(HealthTheme.secondaryText)
            Spacer()
            Image(systemName: "figure.run")
              .font(Font.title2)
              .foregroundStyle(HealthTheme.accent)
              .accessibilityHidden(true)
          }
          #if SKIP
          .androidCombineAccessibility()
          #else
          .accessibilityElement(children: AccessibilityChildBehavior.combine)
          #endif
          if let goal = report.goals.first {
            Divider().padding(Edge.Set.vertical, 6)
            HStack {
              Text(goal.title).font(Font.subheadline.weight(Font.Weight.medium))
              Spacer()
              Text(goal.observed.map { "已记录 \($0) / 目标 \(goal.target)" }
                ?? "待确认目标类型，暂不计算进度")
                .font(dayDayTabularDigits(Font.subheadline))
            }
            if let observed = goal.observed {
              ProgressView(
                value: Double(min(observed, goal.target)),
                total: Double(max(goal.target, 1))
              )
              .tint(HealthTheme.accent)
              .accessibilityLabel("目标记录进度")
            }
          } else {
            Text("尚无已确认的活跃目标，可在任务页新增目标。")
              .font(Font.subheadline)
              .foregroundStyle(HealthTheme.secondaryText)
          }
        } else {
          StateMessage(
            symbol: "chart.bar.xaxis", title: "周报尚不可用",
            detail: "暂时无法读取本周进度，请稍后刷新。"
          )
        }
      }
    }
  }

  private var upcomingTasks: some View {
    VStack(alignment: HorizontalAlignment.leading, spacing: 12) {
      SectionTitle("接下来", caption: "待执行的任务")
      HealthCard {
        if !store.tasksAvailable {
          StateMessage(
            symbol: "exclamationmark.arrow.triangle.2.circlepath",
            title: "任务暂不可用",
            detail: "无法确认是否存在待执行任务；请检查连接并刷新。"
          )
        } else if upcoming.isEmpty {
          StateMessage(
            symbol: "checkmark.circle", title: "没有待执行任务",
            detail: "可以在「任务」中添加下一次健身安排。"
          )
        } else {
          VStack(spacing: 0) {
            ForEach(upcoming) { task in
              HStack(alignment: VerticalAlignment.top, spacing: 12) {
                Image(systemName: "calendar")
                  .foregroundStyle(HealthTheme.accent)
                  .frame(width: 24)
                  .accessibilityHidden(true)
                VStack(alignment: HorizontalAlignment.leading, spacing: 4) {
                  Text(task.title).font(Font.subheadline.weight(Font.Weight.semibold))
                  #if SKIP
                  Text(Self.reminderDate(task.dueDate))
                    .font(Font.caption)
                    .foregroundStyle(HealthTheme.secondaryText)
                  #else
                  Text(daydayDisplayDate(task.dueDate, showYear: false))
                    .font(Font.caption)
                    .foregroundStyle(HealthTheme.secondaryText)
                  #endif
                }
                Spacer()
                Text(task.statusTitle)
                  .font(Font.caption)
                  .foregroundStyle(HealthTheme.secondaryText)
              }
              .padding(Edge.Set.vertical, 10)
              if task.id != upcoming.last?.id { Divider() }
            }
          }
        }
      }
    }
  }

  #if SKIP
  private static func reminderDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    // SKIP INSERT: formatter.dateFormat = android.text.format.DateFormat.getBestDateTimePattern(java.util.Locale.getDefault(), "Mdjm")
    return formatter.string(from: date)
  }
  #endif

  private var dataNotice: some View {
    VStack(alignment: HorizontalAlignment.leading, spacing: 8) {
      if let timestamp = store.lastUpdated {
        Label {
          Text("最近请求：\(timestamp.formatted(date: Date.FormatStyle.DateStyle.abbreviated, time: Date.FormatStyle.TimeStyle.shortened))")
        } icon: {
          Image(systemName: "arrow.clockwise.circle")
        }
        .font(Font.footnote)
        .foregroundStyle(HealthTheme.secondaryText)
      }
      StatusLine(
        message: "记录数只代表目前可见的来源。",
        isError: false
      )
    }
  }
}

func dayDayTabularDigits(_ font: Font) -> Font {
  #if SKIP
  // SKIP INSERT: return Font(fontImpl = { font.asComposeTextStyle().copy(fontFeatureSettings = "tnum") })
  #else
  return font.monospacedDigit()
  #endif
}

extension View {
  /// View.monospacedDigit() is not yet available in Skip 1.9.20; keep it on iOS only.
  func tabularDigits() -> some View {
    #if SKIP
    self
    #else
    monospacedDigit()
    #endif
  }
}
