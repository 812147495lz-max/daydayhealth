import Foundation
#if !SKIP
import HealthKit
#endif

/// 194 entries are defined in HealthMetricCatalog.json; do not infer availability from the catalog.
struct HealthMetricDefinition: Codable, Identifiable, Hashable, Sendable {
  let identifier: String
  let source: String
  let label_zh: String
  let group: String
  let chart_template: String
  let display_unit: String
  let source_unit: String
  let category: String
  let privacy_class: String
  let aggregation_rule: String
  let quality_rule: String
  let visibility: String
  let min_ios_version: String?

  var id: String { identifier }
  var title: String { chart_template == "food_records" ? "饮食记录" : label_zh }
  var isSensitive: Bool { privacy_class == "sensitive_health" }
  var isSpecial: Bool { source == "probe_special" || identifier == "HKWorkout" || identifier.contains("CorrelationTypeIdentifierFood") }
  var isEvent: Bool { identifier.hasPrefix("HKCategoryTypeIdentifier") }

  #if !SKIP
  var sampleType: HKSampleType? {
    if identifier.hasPrefix("HKQuantityTypeIdentifier") {
      return HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: identifier))
    }
    if isEvent {
      return HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier(rawValue: identifier))
    }
    return nil
  }
  #endif

  /// The runtime HKUnit remains the original HealthKit-compatible unit; the display
  /// conversion is applied only after reading it (e.g. g→mg, m→km).
  var displayScale: Double {
    switch (source_unit, display_unit) {
    case ("m", "cm"): return 100
    case ("m", "km"): return 0.001
    case ("g", "mg"): return 1_000
    case ("g", "µg"), ("g", "μg"): return 1_000_000
    default: return 1
    }
  }

  #if !SKIP
  var quantityInfo: (unit: HKUnit, kind: String, cumulative: Bool)? {
    guard identifier.hasPrefix("HKQuantityTypeIdentifier") else { return nil }
    if let core = HealthMetricsSync.quantitySpec(identifier) {
      let cumulative = Set(["step_count", "active_energy", "resting_energy",
        "walking_running_distance", "exercise_time", "flights_climbed",
        "dietary_energy", "dietary_protein", "dietary_fat", "dietary_carbohydrates"])
        .contains(core.kind)
      return (core.unit, core.kind, cumulative)
    }
    guard let extra = AdditionalHealthMetric.byIdentifier[identifier], extra.mode != AdditionalHealthMetric.Mode.event else {
      return nil
    }
    return (extra.quantityUnit, extra.kind, extra.mode == AdditionalHealthMetric.Mode.total)
  }
  #endif
}

struct HealthMetricCatalog {
  private struct Resource: Decodable { let version: Int; let metrics: [HealthMetricDefinition] }

  static let all: [HealthMetricDefinition] = {
    #if SKIP
    let resourceBundle = Bundle.module
    #else
    let resourceBundle = Bundle.main
    #endif
    guard let url = resourceBundle.url(forResource: "HealthMetricCatalog", withExtension: "json"),
          let data = try? Data(contentsOf: url),
          let resource = try? JSONDecoder().decode(Resource.self, from: data),
          resource.version == 1, resource.metrics.count == 194 else {
      // Do not silently replace the catalog with an invented list.
      return []
    }
    return resource.metrics
  }()

  static let mainIdentifiers: [String] = [
    "HKQuantityTypeIdentifierBodyMass", "HKQuantityTypeIdentifierRestingHeartRate",
    "HKQuantityTypeIdentifierStepCount", "HKCategoryTypeIdentifierSleepAnalysis",
    "HKQuantityTypeIdentifierActiveEnergyBurned", "HKQuantityTypeIdentifierDietaryEnergyConsumed",
    "HKQuantityTypeIdentifierDietaryProtein", "HKQuantityTypeIdentifierHeartRate"
  ]

  static func preferred(_ metric: HealthMetricDefinition) -> Bool {
    mainIdentifiers.contains(metric.identifier)
  }
}

#if SKIP
// Original server kind/unit descriptors, independent of the HealthKit SDK.
// Catalog presence does not imply that Android grants or provides this metric.
struct AndroidMetricMetadata {
  let kind: String
  let symbol: String
  let cumulative: Bool
  static let byIdentifier: [String: AndroidMetricMetadata] = [
    "HKQuantityTypeIdentifierHeartRate": AndroidMetricMetadata(kind: "heart_rate", symbol: "bpm", cumulative: false),
    "HKQuantityTypeIdentifierRestingHeartRate": AndroidMetricMetadata(kind: "resting_heart_rate", symbol: "bpm", cumulative: false),
    "HKQuantityTypeIdentifierHeartRateVariabilitySDNN": AndroidMetricMetadata(kind: "hrv", symbol: "ms", cumulative: false),
    "HKQuantityTypeIdentifierStepCount": AndroidMetricMetadata(kind: "step_count", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierBodyMass": AndroidMetricMetadata(kind: "body_mass", symbol: "kg", cumulative: false),
    "HKQuantityTypeIdentifierBodyFatPercentage": AndroidMetricMetadata(kind: "body_fat_percentage", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierActiveEnergyBurned": AndroidMetricMetadata(kind: "active_energy", symbol: "kcal", cumulative: true),
    "HKQuantityTypeIdentifierBasalEnergyBurned": AndroidMetricMetadata(kind: "resting_energy", symbol: "kcal", cumulative: true),
    "HKQuantityTypeIdentifierDistanceWalkingRunning": AndroidMetricMetadata(kind: "walking_running_distance", symbol: "km", cumulative: true),
    "HKQuantityTypeIdentifierLeanBodyMass": AndroidMetricMetadata(kind: "lean_body_mass", symbol: "kg", cumulative: false),
    "HKQuantityTypeIdentifierBodyMassIndex": AndroidMetricMetadata(kind: "body_mass_index", symbol: "kg/m²", cumulative: false),
    "HKQuantityTypeIdentifierAppleExerciseTime": AndroidMetricMetadata(kind: "exercise_time", symbol: "min", cumulative: true),
    "HKQuantityTypeIdentifierFlightsClimbed": AndroidMetricMetadata(kind: "flights_climbed", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierRespiratoryRate": AndroidMetricMetadata(kind: "respiratory_rate", symbol: "bpm", cumulative: false),
    "HKQuantityTypeIdentifierOxygenSaturation": AndroidMetricMetadata(kind: "oxygen_saturation", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierDietaryEnergyConsumed": AndroidMetricMetadata(kind: "dietary_energy", symbol: "kcal", cumulative: true),
    "HKQuantityTypeIdentifierDietaryProtein": AndroidMetricMetadata(kind: "dietary_protein", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFatTotal": AndroidMetricMetadata(kind: "dietary_fat", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryCarbohydrates": AndroidMetricMetadata(kind: "dietary_carbohydrates", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierAppleSleepingWristTemperature": AndroidMetricMetadata(kind: "hk_average_AppleSleepingWristTemperature", symbol: "degC", cumulative: false),
    "HKQuantityTypeIdentifierElectrodermalActivity": AndroidMetricMetadata(kind: "hk_average_ElectrodermalActivity", symbol: "S", cumulative: false),
    "HKQuantityTypeIdentifierHeight": AndroidMetricMetadata(kind: "hk_average_Height", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierWaistCircumference": AndroidMetricMetadata(kind: "hk_average_WaistCircumference", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierAppleMoveTime": AndroidMetricMetadata(kind: "hk_total_AppleMoveTime", symbol: "min", cumulative: true),
    "HKQuantityTypeIdentifierAppleStandTime": AndroidMetricMetadata(kind: "hk_total_AppleStandTime", symbol: "min", cumulative: true),
    "HKQuantityTypeIdentifierCrossCountrySkiingSpeed": AndroidMetricMetadata(kind: "hk_average_CrossCountrySkiingSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierCyclingCadence": AndroidMetricMetadata(kind: "hk_average_CyclingCadence", symbol: "count/min", cumulative: false),
    "HKQuantityTypeIdentifierCyclingFunctionalThresholdPower": AndroidMetricMetadata(kind: "hk_average_CyclingFunctionalThresholdPower", symbol: "W", cumulative: false),
    "HKQuantityTypeIdentifierCyclingPower": AndroidMetricMetadata(kind: "hk_average_CyclingPower", symbol: "W", cumulative: false),
    "HKQuantityTypeIdentifierCyclingSpeed": AndroidMetricMetadata(kind: "hk_average_CyclingSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierDistanceCrossCountrySkiing": AndroidMetricMetadata(kind: "hk_total_DistanceCrossCountrySkiing", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceCycling": AndroidMetricMetadata(kind: "hk_total_DistanceCycling", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceDownhillSnowSports": AndroidMetricMetadata(kind: "hk_total_DistanceDownhillSnowSports", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistancePaddleSports": AndroidMetricMetadata(kind: "hk_total_DistancePaddleSports", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceRowing": AndroidMetricMetadata(kind: "hk_total_DistanceRowing", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceSkatingSports": AndroidMetricMetadata(kind: "hk_total_DistanceSkatingSports", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceSwimming": AndroidMetricMetadata(kind: "hk_total_DistanceSwimming", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierDistanceWheelchair": AndroidMetricMetadata(kind: "hk_total_DistanceWheelchair", symbol: "m", cumulative: true),
    "HKQuantityTypeIdentifierEstimatedWorkoutEffortScore": AndroidMetricMetadata(kind: "hk_average_EstimatedWorkoutEffortScore", symbol: "appleEffortScore", cumulative: false),
    "HKQuantityTypeIdentifierNikeFuel": AndroidMetricMetadata(kind: "hk_total_NikeFuel", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierPaddleSportsSpeed": AndroidMetricMetadata(kind: "hk_average_PaddleSportsSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierPhysicalEffort": AndroidMetricMetadata(kind: "hk_average_PhysicalEffort", symbol: "kcal/(kg*hr)", cumulative: false),
    "HKQuantityTypeIdentifierPushCount": AndroidMetricMetadata(kind: "hk_total_PushCount", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierRowingSpeed": AndroidMetricMetadata(kind: "hk_average_RowingSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierRunningPower": AndroidMetricMetadata(kind: "hk_average_RunningPower", symbol: "W", cumulative: false),
    "HKQuantityTypeIdentifierRunningSpeed": AndroidMetricMetadata(kind: "hk_average_RunningSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierSwimmingStrokeCount": AndroidMetricMetadata(kind: "hk_total_SwimmingStrokeCount", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierUnderwaterDepth": AndroidMetricMetadata(kind: "hk_average_UnderwaterDepth", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierWorkoutEffortScore": AndroidMetricMetadata(kind: "hk_average_WorkoutEffortScore", symbol: "appleEffortScore", cumulative: false),
    "HKQuantityTypeIdentifierEnvironmentalAudioExposure": AndroidMetricMetadata(kind: "hk_average_EnvironmentalAudioExposure", symbol: "dBASPL", cumulative: false),
    "HKQuantityTypeIdentifierEnvironmentalSoundReduction": AndroidMetricMetadata(kind: "hk_average_EnvironmentalSoundReduction", symbol: "dBASPL", cumulative: false),
    "HKQuantityTypeIdentifierHeadphoneAudioExposure": AndroidMetricMetadata(kind: "hk_average_HeadphoneAudioExposure", symbol: "dBASPL", cumulative: false),
    "HKQuantityTypeIdentifierAtrialFibrillationBurden": AndroidMetricMetadata(kind: "hk_average_AtrialFibrillationBurden", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierHeartRateRecoveryOneMinute": AndroidMetricMetadata(kind: "hk_average_HeartRateRecoveryOneMinute", symbol: "count/min", cumulative: false),
    "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD": AndroidMetricMetadata(kind: "hk_average_HeartRateVariabilityRMSSD", symbol: "ms", cumulative: false),
    "HKQuantityTypeIdentifierPeripheralPerfusionIndex": AndroidMetricMetadata(kind: "hk_average_PeripheralPerfusionIndex", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierVO2Max": AndroidMetricMetadata(kind: "hk_average_VO2Max", symbol: "ml/(kg*min)", cumulative: false),
    "HKQuantityTypeIdentifierWalkingHeartRateAverage": AndroidMetricMetadata(kind: "hk_average_WalkingHeartRateAverage", symbol: "count/min", cumulative: false),
    "HKQuantityTypeIdentifierAppleWalkingSteadiness": AndroidMetricMetadata(kind: "hk_average_AppleWalkingSteadiness", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierRunningGroundContactTime": AndroidMetricMetadata(kind: "hk_average_RunningGroundContactTime", symbol: "ms", cumulative: false),
    "HKQuantityTypeIdentifierRunningStrideLength": AndroidMetricMetadata(kind: "hk_average_RunningStrideLength", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierRunningVerticalOscillation": AndroidMetricMetadata(kind: "hk_average_RunningVerticalOscillation", symbol: "cm", cumulative: false),
    "HKQuantityTypeIdentifierSixMinuteWalkTestDistance": AndroidMetricMetadata(kind: "hk_average_SixMinuteWalkTestDistance", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierStairAscentSpeed": AndroidMetricMetadata(kind: "hk_average_StairAscentSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierStairDescentSpeed": AndroidMetricMetadata(kind: "hk_average_StairDescentSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierWalkingAsymmetryPercentage": AndroidMetricMetadata(kind: "hk_average_WalkingAsymmetryPercentage", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierWalkingDoubleSupportPercentage": AndroidMetricMetadata(kind: "hk_average_WalkingDoubleSupportPercentage", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierWalkingSpeed": AndroidMetricMetadata(kind: "hk_average_WalkingSpeed", symbol: "m/s", cumulative: false),
    "HKQuantityTypeIdentifierWalkingStepLength": AndroidMetricMetadata(kind: "hk_average_WalkingStepLength", symbol: "m", cumulative: false),
    "HKQuantityTypeIdentifierDietaryBiotin": AndroidMetricMetadata(kind: "hk_total_DietaryBiotin", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryCaffeine": AndroidMetricMetadata(kind: "hk_total_DietaryCaffeine", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryCalcium": AndroidMetricMetadata(kind: "hk_total_DietaryCalcium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryChloride": AndroidMetricMetadata(kind: "hk_total_DietaryChloride", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryCholesterol": AndroidMetricMetadata(kind: "hk_total_DietaryCholesterol", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryChromium": AndroidMetricMetadata(kind: "hk_total_DietaryChromium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryCopper": AndroidMetricMetadata(kind: "hk_total_DietaryCopper", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFatMonounsaturated": AndroidMetricMetadata(kind: "hk_total_DietaryFatMonounsaturated", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFatPolyunsaturated": AndroidMetricMetadata(kind: "hk_total_DietaryFatPolyunsaturated", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFatSaturated": AndroidMetricMetadata(kind: "hk_total_DietaryFatSaturated", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFiber": AndroidMetricMetadata(kind: "hk_total_DietaryFiber", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryFolate": AndroidMetricMetadata(kind: "hk_total_DietaryFolate", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryIodine": AndroidMetricMetadata(kind: "hk_total_DietaryIodine", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryIron": AndroidMetricMetadata(kind: "hk_total_DietaryIron", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryMagnesium": AndroidMetricMetadata(kind: "hk_total_DietaryMagnesium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryManganese": AndroidMetricMetadata(kind: "hk_total_DietaryManganese", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryMolybdenum": AndroidMetricMetadata(kind: "hk_total_DietaryMolybdenum", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryNiacin": AndroidMetricMetadata(kind: "hk_total_DietaryNiacin", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryPantothenicAcid": AndroidMetricMetadata(kind: "hk_total_DietaryPantothenicAcid", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryPhosphorus": AndroidMetricMetadata(kind: "hk_total_DietaryPhosphorus", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryPotassium": AndroidMetricMetadata(kind: "hk_total_DietaryPotassium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryRiboflavin": AndroidMetricMetadata(kind: "hk_total_DietaryRiboflavin", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietarySelenium": AndroidMetricMetadata(kind: "hk_total_DietarySelenium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietarySodium": AndroidMetricMetadata(kind: "hk_total_DietarySodium", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietarySugar": AndroidMetricMetadata(kind: "hk_total_DietarySugar", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryThiamin": AndroidMetricMetadata(kind: "hk_total_DietaryThiamin", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminA": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminA", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminB12": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminB12", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminB6": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminB6", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminC": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminC", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminD": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminD", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminE": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminE", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryVitaminK": AndroidMetricMetadata(kind: "hk_total_DietaryVitaminK", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierDietaryWater": AndroidMetricMetadata(kind: "hk_total_DietaryWater", symbol: "mL", cumulative: true),
    "HKQuantityTypeIdentifierDietaryZinc": AndroidMetricMetadata(kind: "hk_total_DietaryZinc", symbol: "g", cumulative: true),
    "HKQuantityTypeIdentifierBloodAlcoholContent": AndroidMetricMetadata(kind: "hk_average_BloodAlcoholContent", symbol: "%", cumulative: false),
    "HKQuantityTypeIdentifierBloodPressureDiastolic": AndroidMetricMetadata(kind: "hk_average_BloodPressureDiastolic", symbol: "mmHg", cumulative: false),
    "HKQuantityTypeIdentifierBloodPressureSystolic": AndroidMetricMetadata(kind: "hk_average_BloodPressureSystolic", symbol: "mmHg", cumulative: false),
    "HKQuantityTypeIdentifierInsulinDelivery": AndroidMetricMetadata(kind: "hk_total_InsulinDelivery", symbol: "IU", cumulative: true),
    "HKQuantityTypeIdentifierNumberOfAlcoholicBeverages": AndroidMetricMetadata(kind: "hk_total_NumberOfAlcoholicBeverages", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierNumberOfTimesFallen": AndroidMetricMetadata(kind: "hk_total_NumberOfTimesFallen", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierTimeInDaylight": AndroidMetricMetadata(kind: "hk_total_TimeInDaylight", symbol: "min", cumulative: true),
    "HKQuantityTypeIdentifierUVExposure": AndroidMetricMetadata(kind: "hk_average_UVExposure", symbol: "count", cumulative: false),
    "HKQuantityTypeIdentifierWaterTemperature": AndroidMetricMetadata(kind: "hk_average_WaterTemperature", symbol: "degC", cumulative: false),
    "HKQuantityTypeIdentifierBasalBodyTemperature": AndroidMetricMetadata(kind: "hk_average_BasalBodyTemperature", symbol: "degC", cumulative: false),
    "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances": AndroidMetricMetadata(kind: "hk_average_AppleSleepingBreathingDisturbances", symbol: "count", cumulative: false),
    "HKQuantityTypeIdentifierForcedExpiratoryVolume1": AndroidMetricMetadata(kind: "hk_average_ForcedExpiratoryVolume1", symbol: "L", cumulative: false),
    "HKQuantityTypeIdentifierForcedVitalCapacity": AndroidMetricMetadata(kind: "hk_average_ForcedVitalCapacity", symbol: "L", cumulative: false),
    "HKQuantityTypeIdentifierInhalerUsage": AndroidMetricMetadata(kind: "hk_total_InhalerUsage", symbol: "count", cumulative: true),
    "HKQuantityTypeIdentifierPeakExpiratoryFlowRate": AndroidMetricMetadata(kind: "hk_average_PeakExpiratoryFlowRate", symbol: "L/min", cumulative: false),
    "HKQuantityTypeIdentifierBloodGlucose": AndroidMetricMetadata(kind: "hk_average_BloodGlucose", symbol: "mg/dL", cumulative: false),
    "HKQuantityTypeIdentifierBodyTemperature": AndroidMetricMetadata(kind: "hk_average_BodyTemperature", symbol: "degC", cumulative: false),
    "HKCategoryTypeIdentifierAppleStandHour": AndroidMetricMetadata(kind: "hk_event_AppleStandHour", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent": AndroidMetricMetadata(kind: "hk_event_EnvironmentalAudioExposureEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHeadphoneAudioExposureEvent": AndroidMetricMetadata(kind: "hk_event_HeadphoneAudioExposureEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHighHeartRateEvent": AndroidMetricMetadata(kind: "hk_event_HighHeartRateEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHypertensionEvent": AndroidMetricMetadata(kind: "hk_event_HypertensionEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierIrregularHeartRhythmEvent": AndroidMetricMetadata(kind: "hk_event_IrregularHeartRhythmEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLowCardioFitnessEvent": AndroidMetricMetadata(kind: "hk_event_LowCardioFitnessEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLowHeartRateEvent": AndroidMetricMetadata(kind: "hk_event_LowHeartRateEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierMindfulSession": AndroidMetricMetadata(kind: "hk_event_MindfulSession", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierAppleWalkingSteadinessEvent": AndroidMetricMetadata(kind: "hk_event_AppleWalkingSteadinessEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHandwashingEvent": AndroidMetricMetadata(kind: "hk_event_HandwashingEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierToothbrushingEvent": AndroidMetricMetadata(kind: "hk_event_ToothbrushingEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBleedingAfterMenopause": AndroidMetricMetadata(kind: "hk_event_BleedingAfterMenopause", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBleedingAfterPregnancy": AndroidMetricMetadata(kind: "hk_event_BleedingAfterPregnancy", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBleedingDuringPregnancy": AndroidMetricMetadata(kind: "hk_event_BleedingDuringPregnancy", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierCervicalMucusQuality": AndroidMetricMetadata(kind: "hk_event_CervicalMucusQuality", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierContraceptive": AndroidMetricMetadata(kind: "hk_event_Contraceptive", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierInfrequentMenstrualCycles": AndroidMetricMetadata(kind: "hk_event_InfrequentMenstrualCycles", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierIntermenstrualBleeding": AndroidMetricMetadata(kind: "hk_event_IntermenstrualBleeding", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierIrregularMenstrualCycles": AndroidMetricMetadata(kind: "hk_event_IrregularMenstrualCycles", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLactation": AndroidMetricMetadata(kind: "hk_event_Lactation", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierMenopausalState": AndroidMetricMetadata(kind: "hk_event_MenopausalState", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierMenstrualFlow": AndroidMetricMetadata(kind: "hk_event_MenstrualFlow", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierOvulationTestResult": AndroidMetricMetadata(kind: "hk_event_OvulationTestResult", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierPersistentIntermenstrualBleeding": AndroidMetricMetadata(kind: "hk_event_PersistentIntermenstrualBleeding", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierPregnancy": AndroidMetricMetadata(kind: "hk_event_Pregnancy", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierPregnancyTestResult": AndroidMetricMetadata(kind: "hk_event_PregnancyTestResult", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierProgesteroneTestResult": AndroidMetricMetadata(kind: "hk_event_ProgesteroneTestResult", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierProlongedMenstrualPeriods": AndroidMetricMetadata(kind: "hk_event_ProlongedMenstrualPeriods", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSexualActivity": AndroidMetricMetadata(kind: "hk_event_SexualActivity", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSleepApneaEvent": AndroidMetricMetadata(kind: "hk_event_SleepApneaEvent", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierAbdominalCramps": AndroidMetricMetadata(kind: "hk_event_AbdominalCramps", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierAcne": AndroidMetricMetadata(kind: "hk_event_Acne", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierAppetiteChanges": AndroidMetricMetadata(kind: "hk_event_AppetiteChanges", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBladderIncontinence": AndroidMetricMetadata(kind: "hk_event_BladderIncontinence", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBloating": AndroidMetricMetadata(kind: "hk_event_Bloating", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierBreastPain": AndroidMetricMetadata(kind: "hk_event_BreastPain", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierChestTightnessOrPain": AndroidMetricMetadata(kind: "hk_event_ChestTightnessOrPain", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierChills": AndroidMetricMetadata(kind: "hk_event_Chills", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierConstipation": AndroidMetricMetadata(kind: "hk_event_Constipation", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierCoughing": AndroidMetricMetadata(kind: "hk_event_Coughing", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierDiarrhea": AndroidMetricMetadata(kind: "hk_event_Diarrhea", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierDizziness": AndroidMetricMetadata(kind: "hk_event_Dizziness", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierDrySkin": AndroidMetricMetadata(kind: "hk_event_DrySkin", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierFainting": AndroidMetricMetadata(kind: "hk_event_Fainting", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierFatigue": AndroidMetricMetadata(kind: "hk_event_Fatigue", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierFever": AndroidMetricMetadata(kind: "hk_event_Fever", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierGeneralizedBodyAche": AndroidMetricMetadata(kind: "hk_event_GeneralizedBodyAche", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHairLoss": AndroidMetricMetadata(kind: "hk_event_HairLoss", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHeadache": AndroidMetricMetadata(kind: "hk_event_Headache", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHeartburn": AndroidMetricMetadata(kind: "hk_event_Heartburn", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierHotFlashes": AndroidMetricMetadata(kind: "hk_event_HotFlashes", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLossOfSmell": AndroidMetricMetadata(kind: "hk_event_LossOfSmell", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLossOfTaste": AndroidMetricMetadata(kind: "hk_event_LossOfTaste", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierLowerBackPain": AndroidMetricMetadata(kind: "hk_event_LowerBackPain", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierMemoryLapse": AndroidMetricMetadata(kind: "hk_event_MemoryLapse", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierMoodChanges": AndroidMetricMetadata(kind: "hk_event_MoodChanges", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierNausea": AndroidMetricMetadata(kind: "hk_event_Nausea", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierNightSweats": AndroidMetricMetadata(kind: "hk_event_NightSweats", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierPelvicPain": AndroidMetricMetadata(kind: "hk_event_PelvicPain", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierRapidPoundingOrFlutteringHeartbeat": AndroidMetricMetadata(kind: "hk_event_RapidPoundingOrFlutteringHeartbeat", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierRunnyNose": AndroidMetricMetadata(kind: "hk_event_RunnyNose", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierShortnessOfBreath": AndroidMetricMetadata(kind: "hk_event_ShortnessOfBreath", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSinusCongestion": AndroidMetricMetadata(kind: "hk_event_SinusCongestion", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSkippedHeartbeat": AndroidMetricMetadata(kind: "hk_event_SkippedHeartbeat", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSleepChanges": AndroidMetricMetadata(kind: "hk_event_SleepChanges", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierSoreThroat": AndroidMetricMetadata(kind: "hk_event_SoreThroat", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierVaginalDryness": AndroidMetricMetadata(kind: "hk_event_VaginalDryness", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierVomiting": AndroidMetricMetadata(kind: "hk_event_Vomiting", symbol: "category", cumulative: true),
    "HKCategoryTypeIdentifierWheezing": AndroidMetricMetadata(kind: "hk_event_Wheezing", symbol: "category", cumulative: true),
  ]
  static func quantitySpec(_ identifier: String) -> AndroidMetricMetadata? {
    guard identifier.hasPrefix("HKQuantityTypeIdentifier") else { return nil }
    return byIdentifier[identifier]
  }
}
extension HealthMetricDefinition {
  var quantityInfo: AndroidMetricMetadata? { AndroidMetricMetadata.quantitySpec(identifier) }
}
#endif

/// Match the existing provider's convention without changing server units.
func daydayLocalDisplayPoints(_ points: [TrendPoint], for metric: HealthMetricDefinition) -> [TrendPoint] {
  #if SKIP
  // AndroidHealthConnect emits Percentage.value (0...100).
  return points
  #else
  // Preserve the original HealthKit fraction-to-percent conversion.
  return metric.source_unit == "%" && metric.display_unit == "%"
    ? points.map { TrendPoint(epoch: $0.epoch, value: $0.value * 100) } : points
  #endif
}
