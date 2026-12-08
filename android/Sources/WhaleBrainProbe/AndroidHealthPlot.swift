#if SKIP
import Foundation
import SwiftUI

func androidSegmentPoints(_ points: [PlotPoint]) -> [AndroidPlotPoint] {
  points.map {
    AndroidPlotPoint(x: $0.point.epoch, y: $0.value, segment: $0.segment,
      low: $0.point.minimum, high: $0.point.maximum)
  }
}

func androidPlotPoints(_ points: [TrendPoint]) -> [AndroidPlotPoint] {
  points.map { AndroidPlotPoint(x: $0.epoch, y: $0.value, segment: 0) }
}

struct AndroidSleepData {
  let dayLabels: [String]
  let years: [AndroidSleepYear]
  let slices: [AndroidSleepSlice]
  let series: [AndroidPlotSeries]
}
#endif

#if SKIP
// Keep each original stack's alignment and spacing when large text changes axes.
struct AndroidStackLayout {
  let vertical: Bool
  let verticalSpacing: CGFloat?
  let horizontalSpacing: CGFloat?
  let horizontalAlignment: HorizontalAlignment
  let verticalAlignment: VerticalAlignment

  func callAsFunction(@ViewBuilder content: () -> any View) -> any View {
    if vertical {
      return VStack(alignment: horizontalAlignment, spacing: verticalSpacing) { content() }
    } else {
      return HStack(alignment: verticalAlignment, spacing: horizontalSpacing) { content() }
    }
  }
}
#endif
