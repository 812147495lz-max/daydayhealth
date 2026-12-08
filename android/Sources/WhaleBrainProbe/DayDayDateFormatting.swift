import Foundation

/// Format app task and meal dates without SwiftUI Text(value, format:).
/// Skip Lite's supported Text date-formatting overloads are more limited.
/// Use device time zone and the app's Chinese display convention.
func daydayDisplayDate(_ date: Date, showYear: Bool = true) -> String {
  let formatter = DateFormatter()
  formatter.locale = Locale(identifier: "zh_CN")
  formatter.dateFormat = showYear ? "yyyy年M月d日 HH:mm" : "M月d日 HH:mm"
  return formatter.string(from: date)
}


func daydayNumber(_ value: Double, fractionDigits: Int, minFractionDigits: Int = 0,
                  localeID: String? = nil) -> String {
  #if SKIP
  /* SKIP INSERT:
  val locale = localeID?.let { java.util.Locale.forLanguageTag(it.replace('_', '-')) }
  val formatter = if (locale == null) java.text.NumberFormat.getNumberInstance()
      else java.text.NumberFormat.getNumberInstance(locale)
  formatter.maximumFractionDigits = fractionDigits
  formatter.minimumFractionDigits = minFractionDigits
  return formatter.format(value)
  */
  #else
  let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(minFractionDigits...fractionDigits))
  guard let localeID else { return value.formatted(style) }
  return value.formatted(style.locale(Locale(identifier: localeID)))
  #endif
}

func daydayGrouped<Value, Key: Hashable>(_ values: [Value], by key: (Value) -> Key) -> [Key: [Value]] {
  #if SKIP
  var groups: [Key: [Value]] = [:]
  for value in values {
    groups[key(value), default: []].append(value)
  }
  return groups
  #else
  return Dictionary(grouping: values, by: key)
  #endif
}
