import SwiftUI

/// Reusable colors, type scale and surfaces for the DayDayHealth iPhone app.
/// The app deliberately uses system type and SF Symbols, with no third-party UI kit.
enum HealthTheme {
  #if SKIP
  static let accent = Color(red: 0.035, green: 0.325, blue: 0.318)
  #else
  static let accent = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.541, green: 0.710, blue: 0.682, alpha: 1)
        : UIColor(red: 0.035, green: 0.325, blue: 0.318, alpha: 1)
    }
  )
  #endif
  #if SKIP
  static let onAccent = Color.white
  #else
  static let onAccent = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark ? .black : .white
    }
  )
  #endif
  #if SKIP
  static let background = Color(red: 0.969, green: 0.984, blue: 0.976)
  #else
  static let background = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.102, green: 0.141, blue: 0.133, alpha: 1)
        : UIColor(red: 0.969, green: 0.984, blue: 0.976, alpha: 1)
    }
  )
  #endif
  #if SKIP
  static let surface = Color.white
  #else
  static let surface = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.133, green: 0.180, blue: 0.169, alpha: 1)
        : .white
    }
  )
  #endif
  /// iOS 分组列表底色（systemGroupedBackground #F2F2F6）：记录一餐这类 Form 页
  /// 在 iPhone 上就是这个底色 + 白卡片；安卓侧 SkipUI 默认是灰蓝底，需显式指定。
  #if SKIP
  static let groupedBackground = Color(red: 0.949, green: 0.949, blue: 0.965)
  #else
  static let groupedBackground = Color(uiColor: .systemGroupedBackground)
  #endif
  #if SKIP
  static let subtle = Color(red: 0.847, green: 0.925, blue: 0.906)
  #else
  static let subtle = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.165, green: 0.227, blue: 0.212, alpha: 1)
        : UIColor(red: 0.847, green: 0.925, blue: 0.906, alpha: 1)
    }
  )
  #endif
  #if SKIP
  static let primaryText = Color(red: 0.071, green: 0.149, blue: 0.141)
  static let secondaryText = Color(red: 0.463, green: 0.545, blue: 0.529)
  #else
  static let primaryText = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.910, green: 0.941, blue: 0.929, alpha: 1)
        : UIColor(red: 0.071, green: 0.149, blue: 0.141, alpha: 1)
    }
  )
  static let secondaryText = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.616, green: 0.702, blue: 0.675, alpha: 1)
        : UIColor(red: 0.463, green: 0.545, blue: 0.529, alpha: 1)
    }
  )
  #endif
  #if SKIP
  static let caution = Color(red: 0.604, green: 0.373, blue: 0.180)
  #else
  static let caution = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.851, green: 0.627, blue: 0.467, alpha: 1)
        : UIColor(red: 0.604, green: 0.373, blue: 0.180, alpha: 1)
    }
  )
  #endif
  /// 案例 B（Mindful Emerald）图表色：深青锚点 + 粉彩家族。
  static let chartMauve = Color(red: 0.608, green: 0.561, blue: 0.749)
  static let chartSteel = Color(red: 0.498, green: 0.659, blue: 0.627)
  static let chartIndigo = Color(red: 0.106, green: 0.427, blue: 0.412)
  static let sleepAwake = Color(red: 0.851, green: 0.627, blue: 0.467)
  static let sleepCore = Color(red: 0.035, green: 0.325, blue: 0.318)
  static let sleepRem = Color(red: 0.498, green: 0.659, blue: 0.627)
  static let mutedBrown = Color(red: 0.604, green: 0.373, blue: 0.180)
  static let mutedTeal = Color(red: 0.463, green: 0.545, blue: 0.529)
  #if SKIP
  static let danger = Color(red: 0.561, green: 0.310, blue: 0.271)
  #else
  static let danger = Color(
    uiColor: UIColor { trait in
      trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.788, green: 0.541, blue: 0.478, alpha: 1)
        : UIColor(red: 0.561, green: 0.310, blue: 0.271, alpha: 1)
    }
  )
  #endif
  static let spacing: CGFloat = 16
  static let radius: CGFloat = 20
}

struct HealthCard<Content: View>: View {
  let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    content
      .frame(maxWidth: CGFloat.infinity, alignment: Alignment.leading)
      .padding(HealthTheme.spacing)
      .background(HealthTheme.surface, in: Rectangle())
  }
}

struct SectionTitle: View {
  let title: String
  let caption: String?
  let systemImage: String?

  init(_ title: String, caption: String? = nil, systemImage: String? = nil) {
    self.title = title
    self.caption = caption
    self.systemImage = systemImage
  }

  var body: some View {
    HStack(alignment: VerticalAlignment.firstTextBaseline) {
      if let systemImage {
        Image(systemName: systemImage)
          .font(Font.title3)
          .foregroundStyle(HealthTheme.accent)
      }
      Text(title).font(Font.title3.weight(Font.Weight.bold)).foregroundStyle(HealthTheme.primaryText)
      Spacer(minLength: 8)
      if let caption {
        Text(caption)
          .font(Font.footnote)
          .foregroundStyle(HealthTheme.secondaryText)
      }
    }
  }
}

struct StateMessage: View {
  let symbol: String
  let title: String
  let detail: String

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: symbol)
        .font(Font.system(size: 30, weight: Font.Weight.medium))
        .foregroundStyle(HealthTheme.accent)
        .accessibilityHidden(true)
      Text(title).font(Font.headline).foregroundStyle(HealthTheme.primaryText)
      Text(detail)
        .font(Font.subheadline)
        .foregroundStyle(HealthTheme.secondaryText)
        .multilineTextAlignment(TextAlignment.center)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: CGFloat.infinity)
    .padding(Edge.Set.vertical, 24)
    .padding(Edge.Set.horizontal, 8)
  }
}

struct StatusLine: View {
  let message: String
  let isError: Bool

  var body: some View {
    let line: any View = Label(message, systemImage: isError ? "exclamationmark.circle" : "info.circle")
      .font(Font.footnote)
      .foregroundStyle(isError ? HealthTheme.caution : HealthTheme.secondaryText)
      .fixedSize(horizontal: false, vertical: true)
      #if SKIP
      .androidCombineAccessibility()
      #else
      .accessibilityElement(children: AccessibilityChildBehavior.combine)
      #endif
    #if SKIP
    line
    #else
    AnyView(line)
    #endif
  }
}

struct PrimaryActionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(Font.subheadline.weight(Font.Weight.semibold))
      .frame(maxWidth: CGFloat.infinity, minHeight: 48)
      .foregroundStyle(HealthTheme.onAccent)
      .background(HealthTheme.accent, in: Rectangle())
      .opacity(configuration.isPressed ? 0.80 : 1.0)
  }
}

struct QuietActionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(Font.subheadline.weight(Font.Weight.semibold))
      .frame(minHeight: 44)
      .foregroundStyle(HealthTheme.accent)
      .padding(Edge.Set.horizontal, 12)
      .background(HealthTheme.subtle, in: Rectangle())
      .opacity(configuration.isPressed ? 0.75 : 1.0)
  }
}

/// 子页返回键：Skip 不取 xcstrings 的 Back 翻译，系统返回键会显示英文 "Back"，
/// 所以各 NavigationLink 子页统一隐藏系统返回键，改用中文“返回”按钮。
struct DayDayBackButtonModifier: ViewModifier {
  @Environment(\.dismiss) private var dismiss

  func body(content: Content) -> some View {
    content
      .navigationBarBackButtonHidden(true)
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Button("返回") { dismiss() }
        }
      }
  }
}

extension View {
  /// 在 NavigationStack 子页使用中文“返回”按钮（见 DayDayBackButtonModifier）。
  func dayDayBackButton() -> some View {
    modifier(DayDayBackButtonModifier())
  }
}

/// 顶栏 + 状态栏底色与画布同色：Skip 默认顶栏用系统栏底色（白色），
/// 这里用 toolbarBackground 指定画布色并强制始终显示（大标题未滚动时也生效）。
/// 颜色走 HealthTheme.background token，深色模式自动跟主题走。
struct TopBarMatchingBackgroundModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      .toolbarBackground(HealthTheme.background, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
  }
}

extension View {
  /// 顶栏与状态栏背景改成画布色（见 TopBarMatchingBackgroundModifier）。
  func topBarMatchingBackground() -> some View {
    modifier(TopBarMatchingBackgroundModifier())
  }
}

/// 顶栏 + 状态栏底色改成白色：用于 sheet 内页（话题抽屉、通知与异常、指标详情），
/// iPhone 的 sheet 顶栏是白色/跟随内容底色；画布色顶栏只用于全屏页。
struct TopBarWhiteBackgroundModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      .toolbarBackground(HealthTheme.surface, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
  }
}

extension View {
  /// 顶栏与状态栏背景改成白色（见 TopBarWhiteBackgroundModifier）。
  func topBarWhiteBackground() -> some View {
    modifier(TopBarWhiteBackgroundModifier())
  }
}

/// 描边按钮（构建 43）：设置页里的操作按钮原来只有蓝色文字、没有按钮形态，
/// 可用/不可用也只靠文字颜色区分；统一样式给一圈 1pt 细描边（accent 色，
/// 浅色/深色都可见），destructive 用 danger 色。只描边、不填底色，保持克制。
struct DayDayBorderedButtonModifier: ViewModifier {
  var tone: Color = HealthTheme.accent

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .stroke(tone, lineWidth: 1)
      )
  }
}

extension View {
  /// 操作按钮加一圈细描边（见 DayDayBorderedButtonModifier）。
  func dayDayBorderedButton(tone: Color = HealthTheme.accent) -> some View {
    modifier(DayDayBorderedButtonModifier(tone: tone))
  }
}

/// 行边框（构建 44）：主设置页每一行外面一圈细描边（用户 2026-12-03 澄清：
/// 要的是整行外面一圈，像手画圈那样；构建 43 只给行内小按钮描了边）。
/// 用 listRowBackground 的 View 形式：背景视图按行尺寸铺满（SkipUI RenderItem
/// 里 TargetViewLayout 把背景按行容器尺寸排布），描边正好落在白卡边缘；
/// 圆角 8 与 SkipUI 默认行圆角（_listSectionCornerRadius）一致。
/// 只用于主设置页的 Section；子页的 Form 不动。
struct DayDayBorderedRowModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      .listRowBackground(
        RoundedRectangle(cornerRadius: 8)
          .fill(HealthTheme.surface)
          .overlay(
            RoundedRectangle(cornerRadius: 8)
              .stroke(HealthTheme.accent, lineWidth: 1)
          )
      )
  }
}

extension View {
  /// 设置行外面一圈细描边（见 DayDayBorderedRowModifier）。
  func dayDayRowBorder() -> some View {
    modifier(DayDayBorderedRowModifier())
  }
}
