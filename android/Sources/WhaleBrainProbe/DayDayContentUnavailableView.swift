import SwiftUI

/// The system empty-state view stays native on iOS. SkipUI currently lacks it;
/// Android preserves the same SF-symbol identifier, message and detail text.
struct DayDayContentUnavailableView: View {
  let title: String
  let systemImage: String
  let description: Text?

  init(_ title: String, systemImage: String, description: Text? = nil) {
    self.title = title
    self.systemImage = systemImage
    self.description = description
  }

  @ViewBuilder var body: some View {
    #if SKIP
    let rendered: any View = VStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(Font.system(size: 38, weight: Font.Weight.regular))
        .foregroundStyle(HealthTheme.secondaryText)
        .accessibilityHidden(true)
      Text(title)
        .font(Font.headline)
        .multilineTextAlignment(TextAlignment.center)
      if let description {
        description
          .font(Font.subheadline)
          .foregroundStyle(HealthTheme.secondaryText)
          .multilineTextAlignment(TextAlignment.center)
      }
    }
    .frame(maxWidth: CGFloat.infinity, minHeight: 180)
    .padding(Edge.Set.horizontal, 20)
    .padding(Edge.Set.vertical, 24)
    .androidCombineAccessibility()
    rendered
    #else
    if let description {
      ContentUnavailableView(title, systemImage: systemImage, description: description)
    } else {
      ContentUnavailableView(title, systemImage: systemImage)
    }
    #endif
  }
}
