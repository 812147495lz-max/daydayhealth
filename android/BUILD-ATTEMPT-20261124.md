# Build attempt 2026-11-24 (Lux) — STOPPED, no APK produced

Goal: rebuild Android 98 with the 6 client-test bug fixes (ChatScreen send guard,
topic icon, AIDataAuthorization Health Connect, SettingsScreen system-settings wording,
HealthDashboard sensitive toggle, Localizable.xcstrings Back/Clear/Delete zh-Hans).
All 6 fixes are present in Sources/ and were NOT touched by this attempt.

## Working build route (verified)
- Skip 1.9.20 extracted from .swift-compatibility-check/skip.zip to
  .swift-compatibility-check/skip-1.9.20/ (skip version prints 1.9.20).
- Gradle 9.0.0 + Android SDK API 36 from .swift-compatibility-check/android-toolchain;
  GRADLE_USER_HOME = toolchain/gradle-home (pre-warmed, 2.3G).
  JAVA_HOME = /Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home.
- Command: gradle -p Android :app:assembleDebug --stacktrace --console=plain
  (settings.gradle.kts runs skip plugin --prebuild, i.e. swift build
  --triple arm64-apple-ios --sdk iPhoneOS27.0.sdk, which transpiles via skipstone).
- Full log: gradle-assembleDebug-20261124.log (this dir). Build scripts:
  /tmp/dayday-build-20261124.sh, /tmp/dayday-build2-20261124.sh.
- skip checkup fails only on missing swiftly (not installed; build does not need it).

## Two environment gotchas (solved)
1. SwiftPM re-marks .build/checkouts/* hidden on every build; hidden checkouts make
   SkipUI type info empty, giving 'View' does not appear to be a bridged type
   (Form.swift). Fix: chflags -R nohidden .build/checkouts Sources Tests
   immediately before each build.
2. The delivery-team wrapper 原版移植/skip-build-tool.sh needs DAYDAY_* env vars,
   but they do NOT survive the gradle -> skip plugin --prebuild -> swift build ->
   skipstone chain (SKIP_COMMAND_OVERRIDE does reach the plugin).
   Fix: copy with paths baked in:
   .swift-compatibility-check/skip-build-wrapper-20261124.sh, used via
   SKIP_COMMAND_OVERRIDE. Also made its chflags non-fatal (|| true): inside the
   SwiftPM plugin sandbox, chflags on checkouts is denied (EPERM) and set -eu
   would kill the wrapper before skip runs.

## Build-blocking source fixes applied this attempt (backups in /tmp/*.bak)
1. HealthNotificationDelegate.swift — didReceive response:withCompletionHandler:
   changed to async didReceive response: (removes non-Sendable completionHandler
   passed across isolation domains). Same fix as the delivery team's runtimefix source.
2. HealthStore.swift:375 synchronizeTraining() — nonisolated(unsafe) let service
   (WorkoutSyncService holds a fetch closure capturing main-actor state, not
   Sendable; the local is created and awaited only here, sequentially).
3. AppleHealthArchiveSync.swift:251 — nonisolated(unsafe) let acknowledge = completion
   for the HKObserverQuery completion handler. Same fix as runtimefix source.

## Current blocker (STOPPED here)
- Sources/WhaleBrainProbe/WorkoutsScreen.swift:559:23: error: failed to produce
  diagnostic for expression; please submit a bug report — Swift 6.4 (Xcode 27)
  cannot type-check the meal-editor var body: some View and cannot say why.
- Ruled out: swapping in the runtimefix WorkoutsScreen.swift does NOT work — it
  references daydayNumber and MealEnergyMath.mealClockText, which do not exist
  in this tree (trees have diverged); current file restored byte-identical.
- Next options: bisect/restructure the meal-editor body (extract subviews) to satisfy
  the type checker, or try an older Swift toolchain (6.1/6.2 via swiftly) under which
  these diagnostics may not fire. The same error class appeared in the Nov 16 log at
  WhaleBrainProbeApp.swift:20, so more bodies may fail the same way after this one.
- Emulator still runs the original 98 APK (versionCode 98); nothing was reinstalled.

## 2026-11-25 — meal-editor split + Skip transpile pass (builds 1–27)

Route chosen by user: split the meal-editor body into subviews, rebuild with the
current toolchain (Swift 6.4 / Xcode 27, Skip 1.9.20). No old toolchain.

### WorkoutsScreen.swift split (builds 1–3, done)
- Round 1: body split into editorForm / baseForm / sheetsApplied etc. (900 lines,
  MD5 4c3b2a3c15922a847198d3c9bccfbd8a); error moved to line 622 (3rd sheet).
- Round 2: the 3 sheets split into standalone generic functions + standalone
  `some View` vars (915 lines, MD5 e2c0497f4fe7e3aabf0e2d4f74eb4626); error moved
  to line 628, localized to `hasDraft ? nil : reuseMeal` (nil literal mixed with
  a method reference in a ternary).
- Round 3: explicit typing (new `reuseMealHandler: ((MealEntry) -> Void)?`,
  closure annotated `(portion: MealFoodEstimate)`; 924 lines, MD5
  7778c27d8c0f5ac55b30b412451ec0d8). **WorkoutsScreen.swift now compiles.**
- Backup: /tmp/WorkoutsScreen.swift.bak.20261125. 6 bug fixes untouched.

### Skip transpile errors, file by file (builds 4–19)
- HealthMetricsSync.swift: `ProcessInfo.processInfo.isOperatingSystemAtLeast`
  wrapped in `#if !SKIP`; `[1,3,4,5].contains` -> `==` chain; 172 Mode shorthands
  in `static let all` made explicit; `.init(rawValue:)`, HKUnit, `.food`,
  `.sleepAnalysis`, `.sharingAuthorized` explicit; `HKUnit.MetricPrefix` is
  wrong — correct type is top-level `HKMetricPrefix`.
- APIClient.swift (build 7): `range(of:options:.regularExpression)` Han check ->
  file-level `containsHan()` (Unicode scalar ranges); `Receipt`/`Part`/`Payload`
  function-local types hoisted to nested types; `.whitespacesAndNewlines.union(
  .controlCharacters)` explicit; 2x `catch … where …` -> if inside catch +
  rethrow; `URL.user/password`, `URLComponents.user/password` (3x) -> file-level
  `hasUserInfo()`; `rangeOfPort` -> file-level `portTextIsValid()`.
- Builds 8–19 (shorthand -> explicit owner type): `Text(..., format:.dateTime…)`
  -> `Date.FormatStyle.dateTime…` (TasksScreen:83, TodayScreen:155,
  MealEnergyOverview:217); SettingsScreen `UNAuthorizationStatus` array +
  merged URLError catches; DailyDigest 21x (FloatingPointFormatStyle explicit,
  `Dictionary(grouping:by:)` x3 -> new file-level internal `groupBy` helper,
  KeyPath params -> closures, `.textSelection(.enabled)` x5 -> new View extension
  `selectableText()` with `#if SKIP` returning self); HealthSpecialCharts 44x
  (`.value(` -> `PlottableValue.value(`, `.color(` -> `GraphicsContext.Shading.
  color(`, `monospacedDigit` -> `dayDayTabularDigits` / new `tabularDigits()`,
  KeyPath params -> closures); MealEnergyOverview 32x (`.lazy` dropped,
  `.searchable(placement:.navigationBarDrawer…)` placement dropped — unavailable
  in SkipUI, `.hour/.minute` -> `Date.FormatStyle.Symbol.…`, `DailyData` moved
  out of generic `MealEnergyOverview<Records: View>` to file level,
  `budget:.init(…)` -> `MealEnergyMath.WeeklyIntakeBudget(…)`,
  `@Environment(\.dynamicTypeSize)` gained `: DynamicTypeSize`); MealNutrition-
  Catalog 9x (4 local types hoisted to file level, `forKey:.search` ->
  `CodingKeys.search`); WorkoutsScreen 9x; HealthDashboard 49x (build 18:
  `AxisValueLabel(anchor: UnitPoint.topLeading, collisionResolution:
  AxisValueLabelCollisionResolution.disabled)`, `.controlSize` dropped,
  `.contentShape(Rectangle())` dropped, `closestIndex(date: KeyPath)` -> closure,
  `.value(` -> `PlottableValue.value(` 31x, `width:.fixed` -> `MarkDimension.
  fixed`, `.interpolationMethod` -> `InterpolationMethod.linear`).
- `.lineLimit(2...4)` saga (builds 15–17): `2..<5` fails real SwiftUI (only
  `ClosedRange<Int>` overload exists); `lineLimitClosed` helper fails because
  SkipUI's `lineLimit(Range<Int>)` is `@available(*, unavailable)`; final:
  `.lineLimit(4, reservesSpace: false)` — min 1 is the default, so 1 line tall
  initially instead of 2 (known visual difference, only one forced by Skip).

### ChatScreen.swift (builds 19–26, done)
- 39 transpile errors: `<think>` stripping `range(of:options:.caseInsensitive)`
  x2 -> file-level `caseInsensitiveRange(of:in:from:)` helper (manual scan,
  ASCII needle); `PresentationIntent.Kind.…` x11 made explicit; `.overlay(
  alignment:.leading)` -> `Alignment.leading`; `Grid(alignment:.leading)` ->
  `Alignment.leading` (Grid takes Alignment, NOT HorizontalAlignment);
  `CLAuthorizationStatus.…` x3; `URLQueryItem` x4; `.contentShape(Rectangle())`
  dropped; `.accessibilityLabel("选择聊天照片")` + `.disabled(isSending)` moved
  INSIDE both `#if SKIP`/`#else` branches (after `#endif` the transpiler cannot
  determine the receiver type); `.lineLimit(1...4)` -> `.lineLimit(4,
  reservesSpace: false)`; `.safeAreaInset(edge:.bottom)` -> `.overlay(alignment:
  .bottom)` (unavailable in SkipUI; content is the legacy-import button);
  `DirectModelConfiguration.Message/.ToolDecision/.Completion/.ToolCall` x9
  (all `.init(role:/name:/completion:` sites); `.lazy` x2 dropped;
  `struct Query`/`struct Inputs` hoisted to file-level `FoodLookupQuery`/
  `BMIInputs`; `.whitespacesAndNewlines` explicit; `CharacterSet.alphanumerics`
  (unavailable) -> explicit `charactersIn:` string; `HealthBucket.day` x2;
  `hasExplicitPeriod` regex -> hand-written checks (relative words, 4-digit year
  scan, numeral-run + unit); `== .orderedSame` x2 -> `== ComparisonResult.
  orderedSame`.
- `Kind?` matching: plain qualified patterns cannot match `Kind?`, `.some(…)`
  is unresolvable by the transpiler, and `Optional.some(…)` cannot bind
  associated values (`[binding]`). Fix: unwrap first (`guard/if let kind = …`),
  then match the non-optional kind; blockView's default body extracted to
  `defaultBlockView(_:)` to avoid duplication.
- `String.index(_:offsetBy:limitedBy:)` does NOT exist in Skip 1.9.20 -> manual
  stepping in `hasExplicitPeriod` and `caseInsensitiveRange`.
- Swift 6 region isolation (build 24–25): `ChatEnvironment` is `@MainActor`;
  its `fetch` results cross into a concurrent `Task`. Fix: `Sendable` on
  `Weather`, `AirQuality`, `DailyWeather`, `HourlyAirQuality`, `DailyResponse`,
  `HourlyResponse`, `Sample`, and `Response<Value: Decodable & Sendable>`
  (generic struct needs the constraint on its parameter; all stored properties
  are Date/Double/arrays, already Sendable).
- Tuple labels (build 22): `quantitySpec` returns `(kind, unit, symbol)` while
  `quantityInfo` was `(unit, kind, cumulative)` — same labels at different
  positions in 3-tuples, which Kotlin cannot represent. Fix: `quantityInfo`
  relabelled to `(quantityUnit: HKUnit, metricKind: String, cumulative: Bool)`
  (HealthMetricCatalog.swift:48) and all accesses updated (`info.unit` x4 in
  HealthTrendRepository, `info.kind`/`info?.kind`/`$0.quantityInfo?.kind` in
  ChatScreen).
- LinePlot/PointPlot (build 26): their x/y/series take `PlottableProjection`
  (built from a KeyPath), NOT `PlottableValue`. Build 18's global `.value(` ->
  `PlottableValue.value(` had broken HealthDashboard.swift:1060–1061,1082; fixed
  to `PlottableProjection.value(…)`.
- Backups: /tmp/ChatScreen.swift.bak.20261125,
  /tmp/HealthMetricCatalog.swift.bak.20261125,
  /tmp/HealthTrendRepository.swift.bak.20261125.
- **After build 26, ChatScreen.swift is clean and the whole module transpiles.**

### Gradle (build 27)
- Generated skipstone pins AGP 9.2.0, which needs Gradle >= 9.4.1, but the build
  script used Gradle 9.0.0. Gradle 9.4.1 was already present in the toolchain
  (`…/.swift-compatibility-check/android-toolchain/gradle-9.4.1`, SHA-256
  verified against gradle-9.4.1-bin.zip.sha256); `/tmp/dayday-build-20261125.sh`
  PATH changed from `gradle-9.0.0/bin` to `gradle-9.4.1/bin`.
- Build 27: 2m48s, 120 tasks executed — Kotlin compilation actually ran.

### Current blocker (STOPPED here, 2026-11-25 ~17:40)
- **2,155 Kotlin compile errors** in the generated skipstone
  (`gradle-assembleDebug-20261125.log`), 21 files. Top files: ChatScreen.kt 446,
  HealthMetricsSync.kt 372, HealthDashboard.kt 222, HealthSpecialCharts.kt 220,
  MealEnergyOverview.kt 166, WorkoutsScreen.kt 157, DailyDigest.kt 126,
  SettingsScreen.kt 94, HealthStore.kt 60, MealNutritionCatalog.kt 57,
  HealthTrendRepository.kt 54, APIClient.kt 54, PackagedNutritionLabel.kt 48.
- Root-cause categories (distinct messages):
  * Missing Kotlin bindings for whole Apple frameworks in Skip 1.9.20:
    `HKUnit` (34x), `HKQuantityTypeIdentifier` (65x), `HKObjectType` (12x) and
    other HealthKit types — no `HKUnit` exists in any `.kt` under
    `.build/checkouts` or the skipstone; `import HealthKit` is unconditional in
    HealthMetricsSync.swift / HealthSpecialCharts.swift.
    `PlottableValue` (45x) / `PlottableProjection` — SkipUI 1.66.3's generated
    Kotlin (241 files) contains NO Charts implementation at all (no LineMark,
    BarMark, Plottable*); `import Charts` is unconditional in
    HealthDashboard.swift / HealthSpecialCharts.swift.
    `PresentationIntent` (16x) — only exists in SkipFoundation/SkipUI Swift
    sources, no Kotlin side.
  * Transpiler output bugs: `fun <T> Comparable<T>.compareTo` generated without
    `operator` (APIClient.kt 18x); lambda parameter named `object` (Kotlin
    keyword — renamed to `object_` in the body but not the declaration,
    APIClient.kt:168–169); optional-chained member access generated as
    `as HealthRecordQuery?.Companion` (invalid Kotlin, ChatScreen.kt:2086/2089/
    2094); `Tuple3` destructuring (ChatScreen.kt:2265); `error(...)` /
    `catch` in SettingsScreen.kt do/catch output.
  * Generic inference failures: `Cannot infer type for type parameter
    'E0'/'E1'/'E2'/'T'/'RE'/'Element'` (dozens, across ChatScreen,
    HealthMetricsSync, HealthStore, DailyDigest, HealthDashboard,
    MealNutritionCatalog); overload-resolution failures (`None of the following
    candidates is applicable`, dozens).
- Vendor precedent in-tree: hand-written Kotlin shims live in
  `Sources/WhaleBrainProbe/Skip/` (AndroidHealthConnect.kt,
  AndroidAccessibility.kt, AndroidCredentialStore.kt, AndroidFoodText.kt,
  AndroidBackupPlist.kt, AndroidOutboxStore.kt, AndroidPhotoImport.kt) and
  Swift calls them via `/* SKIP REPLACE: … */` comments; files are split with
  `#if SKIP` / `#if !SKIP`. The HealthKit/Charts surface has no such shims.
- Implication: getting an APK out of this tree with Skip 1.9.20 needs a new
  workstream — Kotlin shims (or `#if SKIP` gating / Health Connect wiring) for
  the HealthKit + Charts + PresentationIntent surface, plus workarounds for the
  transpiler output bugs, each verified with ~3-minute builds. It also raises
  the question of how the 98 APK was produced: the tree pins Skip 1.9.20, yet
  this Skip version has no Kotlin implementation of Charts/HealthKit, so the 98
  APK cannot have come from this tree through this Skip version unchanged.
- Emulator still runs the original 98 APK; nothing was reinstalled. No server
  changes; no personal data touched.

## Port build (2026-11-25 21:08-23:04): Android adaptation from buildfix tree -> main tree, BUILD SUCCESSFUL

User chose port (B). Hunk-based selective port (local `~/workspace/daydayhealth-handover/port-20261125/port.py`):
5 new Swift files (AccountSync, AndroidHealthMetricsSync, AndroidHealthPlot, DayDayContentUnavailableView,
DayDayDateFormatting), 4 new Kotlin bridges (AndroidChatLocation, AndroidHealthCanvas, AndroidMarkdownRenderer,
AndroidPlatformTypes), AndroidSymbols.xcassets, AndroidHealthConnect.kt whole-overwrite (buildfix version),
#if !SKIP guards + #if SKIP Android branches across ~30 files, merge-only on shared bridges/skip.yml.
Protected items verified present after every ship: 6 bug fixes, meal-editor split, 3 build fixes.
Backups: /tmp/*.bak.port20261125 (25 files), /tmp/*.broken-port20261125, /tmp/*.pre-swiftfix20261125,
/tmp/*.pre-senddecode20261125.

Builds (script /tmp/dayday-build-port-20261125.sh, log gradle-assembleDebug-port-20261125.log, failures -failedN.log):
- B1-2: port repair (ChatScreen double topicDrawer, MealEnergyOverview brace depth) + Swift fixes
  (APIClient containsHan/hasUserInfo, CoachSummary private, HealthTimelineEvent Codable, Foundation import).
- B3-5: mealClockText, DesignSystem `let line: any View`, HealthChartSelection.highlight, MealEnergyDailyData,
  NotificationSync typealias block.
- B6-8: decode-closure forms (fetch/decodeMealJSON), quantityInfo tuple fields, WeatherNumber, Array(prefix).
- B9: Swift fully passes. Kotlin 1,012 FRESH.
- B10-17: pattern catches, LocalCache.load decode closures, [Self]->concrete, untyped closure params,
  FloatingPointFormatStyle->NumberFormatter/daydayNumber, ContentUnavailableView->DayDayContentUnavailableView,
  generic Response->concrete structs, [Double?]->WeatherNumber, file-specific UN* typealiases, private->internal.
  Kotlin 1,012 -> 868 -> 853 -> 678 -> 612 -> 543 -> 425 -> 303 -> 298.
- B18-19: WorkoutsScreen (DatePicker range, ScaledMetric, map init, Int(exactly:), ForEach Array) +
  HealthDashboard (duration .0, visibleLabel displayDate, min/max .0, revision += 1, reduce(0.0),
  dayDayTabularDigits(Font.caption)). Kotlin 298 -> 226.
- B20-21: MealNutritionCatalog (min 3-arg, grams 1.0/100.0, Field.init/normalize closures, .lazy removed),
  APIClient (object->responseFields, String.init closure, decodingPath split, transport(), Int($0), 90.0/45.0).
  Kotlin 226 -> 192 -> 164.
- B22: client.send -> decode: form (22 call sites across 8 files) + HealthStore async-let annotations removed.
  Kotlin 164 -> 130.
- B23: HealthTrendRepository (reduce(0.0), Double($0), totals ?? 0.0, union tuple replace, currentInterval,
  totals[date] = (totals[date] ?? 0.0) + ...) + AndroidHealthAccess Sample fields
  (secondaryValue/name/mealClientID) + HealthSpecialCharts (reduce(0.0), leftInset 34.0/45.0). Kotlin 130 -> 90.
- B24: ChatScreen ([Self]->[CoachSummary]/[ConversationLine], async-let annotations removed,
  change == 0.0, map{contains($0)}, compactMap{definition($0)}). Kotlin 90 -> 38.
  (Also cleared AccountSync/ChatTopicStore companion-object errors.)
- B25: WorkoutsScreen Binding subscript -> explicit Binding(get:set:). Kotlin 38 -> 32.
- B26: AndroidAccessibility imports (SelectionContainer, ComposeView), NotificationSync typealias names +
  max(1.0, seconds), PackagedNutritionLabel (tag as EnergyUnit?, map{Self.render($0)}),
  ContentView async-let, SettingsScreen id: ModelProvider, TasksScreen DatePicker/Stepper,
  WorkoutSyncService decode->WorkoutSyncPage, DesignSystem opacity 1.0, ChatScreen opacity 1.0,
  HealthDashboard (reset/queryRange .0, &+= -> +=, task id ?? Data(), segments 5.0*86400.0,
  previous = last, HealthMetricCard explicit init). Kotlin 32 -> 0.
  **BUILD SUCCESSFUL in 1m 36s, 132 tasks, 2026-11-25 23:04.**

APK: .build/Android/app/outputs/apk/debug/app-debug.apk, 117,535,618 bytes,
SHA-256 d9b9d1c64ed916ade5bd42e9f96676c5625c42481d49390844de2e85fbcdfe80,
org.daydayhealth.app 1.0.2 (98), minSdk 28, targetSdk 36, debug-signed.
Desktop copy: /Users/assummarry/Desktop/健身/天天健康-1.0.2-98-移植版-20261125.apk.

Emulator verification (AVD dayday-36, 2026-11-25 23:05-23:21): install -r failed
(INSTALL_FAILED_UPDATE_INCOMPATIBLE, different debug key) -> uninstall + install OK.
Side effect: emulator login state wiped (re-login needed; server data unaffected).
Cold launch OK, no FATAL, 4 tabs render.
- Fix 1 OK: no-AI-model send shows "请先配置 AI 模型。".
- Fix 2 OK: topic icon bubble.left.and.text.bubble.right.
- Fix 3 OK: "健康指标（后台和 Health Connect）" + "可在系统设置中管理定位权限。".
- Fix 4 OK: tapping "显示敏感健康类别" label toggles it; 症状 group appears.
- Fix 5 PARTIAL: Back button still "Back" (xcstrings Back->返回 not picked up by SkipUI; needs
  custom back buttons). Clear/Delete not verified in this pass.
- NEW (pre-existing, also in buildfix/98): 7 metric symbols not in AndroidSymbols.xcassets render as
  black triangles in the directory (lungs, moon.stars, cross.case, calendar.badge.clock,
  heart.text.square, heart, figure.walk, scalemass); detail page header same. Needs a symbol-swap decision.

## Build 27 — Back button + missing icons (2026-11-26 07:36–08:05, user chose "修 Back 和缺失图标")

### Back (xcstrings Back→返回 ignored by SkipUI — confirmed in SkipUI 1.66.3 source)
- Audit: 9 push destinations (no nested NavigationLinks inside destinations; sheets are sheet roots, untouched):
  FNOSWorkoutSettings （配置后端）, ModelSettingsScreen (AI 模型）, RemoteAIDataConsentScreen (AI 数据授权）,
  MealGoalSettings （体重与热量目标）, AppBackupScreen （备份与恢复）, DebugHealthImportScreen (HealthKit 测试数据， DEBUG+simulator),
  FNOSPasswordSettings （修改密码）, WorkoutDetail （训练详情）, DailyDigestScreen (AI 健康日报， via .navigationDestination(isPresented:)).
- Fix: shared `DayDayBackButtonModifier` + `View.dayDayBackButton()` appended to DesignSystem.swift —
  `.navigationBarBackButtonHidden(true)` + leading toolbar Button("返回") calling dismiss(), applied at each
  destination's root view right after its `.navigationTitle(...)` line. FNOSPasswordSettings is ALSO a required-flow
  root (WhaleBrainProbeApp.swift:28, App.swift:34, `required: true`), so its fix is gated on `!required`
  (`.navigationBarBackButtonHidden(!required)` + conditional toolbar item).
- Script: ~/workspace/daydayhealth-handover/back-20261126/fix_back.py (11 edits, each anchor asserted exactly once).
  Backups: Mac /tmp/bak20261126/ (7 Swift files + xcassets copy). Local copies + diffs: ~/workspace/daydayhealth-handover/back-20261126/.

### Icons — approach (a) SUCCEEDED: add the symbols to AndroidSymbols.xcassets, no swap needed
- SkipUI's parseSymbolXML (Image.swift) reads `<g id="Symbols">` child groups by weight id (`Regular-M` etc.) and
  their `<path d>`; it IGNORES `<g>` transforms and computes the viewport from path bounds — so absolute scale
  doesn't matter but the y-flip must be baked into the path data.
- 9 SVGs downloaded from GitHub brendanballon/sfsymbols-svg (branch master, symbols/<name>.svg):
  lungs, moon.stars, cross.case, calendar.badge.clock, heart.text.square, heart, figure.walk, scalemass,
  exclamationmark.circle. Converted with ~/workspace/daydayhealth-handover/icons-20261126/convert_symbols.py
  (y-flip (x,y)->(x,H-y); files use only absolute M/L/Q/Z commands) into template format
  `<svg viewBox="0 0 W H"><g id="Symbols"><g id="Regular-M"><path d="..."/></g></g></svg>`.
  Conversion validated by rendering originals vs converted with Mac qlmanage — identical shape/orientation
  (lungs, figure.walk, heart checked visually). 9 new symbolsets copied into the Mac xcassets
  (now 38 symbolsets + Contents.json = 39 entries). No symbol-swap (approach b) was needed.
- Icon mapping (HealthDashboard.swift metricSymbol, by HealthDisplayKind.classify on chart_template,
  HealthSpecialCharts.swift:291): sleep→moon.stars, symptom→cross.case,
  event (event_calendar/category_timeline/reproductive_calendar)→calendar.badge.clock,
  bloodPressure (bp_pair)→heart.text.square, numeric + group 心脏→heart, 运动/行动能力→figure.walk,
  呼吸→lungs, 身体测量→scalemass. Chat error row uses StatusLine (DesignSystem.swift:132) with exclamationmark.circle
  (Skip's fallback for a missing symbol is Material Icons.Default.Warning, a triangle with '!').
  Same-class symbols NOT added (out of scope): exclamationmark.triangle, wifi.exclamationmark,
  calendar.badge.plus, exclamationmark.arrow.triangle.2.circlepath, info.circle.

### Build 27
- `BUILD SUCCESSFUL in 48s`, 132 tasks (11 executed, 121 up-to-date), first try, 2026-11-26 07:49.
  Script /tmp/dayday-build-20261126.sh, log gradle-assembleDebug-20261126.log.
- APK: .build/Android/app/outputs/apk/debug/app-debug.apk, 123,965,972 bytes,
  SHA-256 4e12917cbcc98b868dcb02caeec6d57d9d8032bc5922c8e33e71750100c5f6e5,
  org.daydayhealth.app 1.0.2 (98), debug-signed. All 9 new symbolsets confirmed inside APK assets (77 symbolset entries).
  Desktop copy: /Users/assummarry/Desktop/健身/天天健康-1.0.2-98-移植版-20261126.apk (1125 copy NOT overwritten).
  Note: APK ~6.4 MB larger than the 1125 build (117,535,618 bytes); cause not investigated (SVGs total only ~30 KB).

### Emulator verification (AVD dayday-36, 2026-11-26 07:51–08:05, build 27)
- `adb install -r` SUCCEEDED (same local debug key as the 1125 build — data preserved; firstInstallTime still
  2026-11-25 23:05:16, lastUpdateTime 2026-11-26 07:51:26). Emulator still NOT logged in.
  Health Connect permission dialog appeared on launch; tapped "不允许" (declined, as before).
- Back ✅: AI 数据授权 page shows "返回" top-left (dump text 返回 at [24,157][150,283]; screenshot confirms);
  tapping it pops back to Settings. 配置后端 page also shows "返回" (title "后端设置").
- Icons ✅ (all 9, directory mode 全部194项； every dump "missing icon" count = 0, v7–v35):
  lungs — 呼吸组 4 行 (v8, screenshot: proper lungs outlines); moon.stars — 睡眠阶段 (v16);
  scalemass — 身体测量 7 行 (v17); figure.walk — 运动 7 行 (v20) + 行动能力 8 行 (v35);
  cross.case — 症状 7+ 行 (v23/v25/v27/v28, screenshot: medical-bag icon); heart.text.square — 收缩压 (v28);
  calendar.badge.clock — 刷牙事件 (v28, screenshot: calendar + clock badge); heart — 心脏组 (v9/v10);
  exclamationmark.circle — chat error row (v31, screenshot: orange circle-! + "请先配置 AI 模型。").
  Catalog check: bp_pair = 收缩压/舒张压 (group 其他健康记录）, event_calendar = 洗手事件/刷牙事件 (same group),
  reproductive_calendar = 18 生殖健康 metrics (same calendar.badge.clock symbol, same code path).
- Regression ✅: send prompt "请先配置 AI 模型。" (v31); topic icon bubble.left.and.text.bubble.right (v32 drawer).
  Sensitive toggle still ON (teal), 症状/生殖 groups visible in floating index.
- Rig notes: after an index jump the list keeps settling — always take a FRESH dump right before tapping a group
  row (stale coords miss); tapping a metric row does NOT navigate when the tap lands between rows; keyboard
  pushes the chat input row up (send button moves to ~(975,1435)); uiautomator dumps can lag the real layout —
  screenshots are ground truth. The empty topic "新话题" (2026-11-25 15:29) is still in the drawer.
- Verification dumps/screenshots on VM: ~/workspace/daydayhealth-handover/v1.xml/png … v35.xml/png.
- Still unverified: Clear/Delete localization (no clear button in directory search; Delete never reached on a food row).

## 构建 28：莫兰迪配色（2026-11-26 10:00–10:03，成功）

**结果：构建 28 成功，莫兰迪配色已进 APK，模拟器三屏验证通过。**

- APK（构建 28，2026-11-26 10:01）：`BUILD SUCCESSFUL in 59s`，132 任务（6 执行，126 最新）。`.build/Android/app/outputs/apk/debug/app-debug.apk`，123,968,088 字节，SHA-256 `2613eceaa0ca1f51b6933d3f8fce9f981231d67f85b2cb6b2c4c5c2c91c1540f`，org.daydayhealth.app 1.0.2（98），debug 签名。桌面副本：`/Users/assummarry/Desktop/健身/天天健康-1.0.2-98-移植版-20261126-莫兰迪.apk`（今早的 20261126 那份未覆盖）。构建脚本 `/tmp/dayday-build-20261126-morandi.sh`，日志 `gradle-assembleDebug-20261126-morandi.log`。
- 配色脚本 `~/workspace/daydayhealth-handover/morandi-20261126/morandi.py`（18 处替换＋token 定义；备份 Mac `/tmp/*.bak.morandi20261126`；本地副本在 `~/workspace/daydayhealth-handover/morandi-20261126/`）。

### 色值对照（浅色 / 深色）
- accent（主色）：#0A6E7A / #75DBD1 → **#4A757A / #8FBDB7**
- background（背景）：#F5F9FA / #0E171F → **#F3F4F2 / #1C2121**
- surface（卡片）：#FFFFFF / #1C2930 → **#FCFCFA / #232828**
- subtle（浅灰底）：#E8F1F1 / #293B42 → **#E7E9E7 / #2A2F2F**
- caution（提醒色）：系统亮橙 → **#8A6238 / #C9A06E**
- danger（报错红）：系统亮红 → **#8F4F45 / #C98A7A**
- 新增 chart token（单值、无深浅分支）：chartMauve #8B7E99、chartSteel #6F8FA6、chartIndigo #6E6A8F、sleepAwake #C08A86、sleepCore #7FA8B8、sleepRem #7FAE9E、mutedBrown #8A6E5C、mutedTeal #5E8A8A。
- 偏离说明：caution 浅色任务书给的是 #A87B4F，实测在浅色底 #F3F4F2 上对比度约 3.39:1，低于 ≥4.5:1 的要求，改用加深的 #8A6238（约 4.9:1）。深色 caution 仍用 #C9A06E（约 6.77:1）。danger 浅 #8F4F45（约 5.65:1）、深 #C98A7A。
- 审计：全树写死颜色共 46 处，8 个文件（DesignSystem/HealthSpecialCharts/MealEnergyOverview/HealthDashboard/ChatScreen/WorkoutsScreen/PackagedNutritionLabel/TasksScreen），替换后残留亮色字面量检查为 0；全树再 grep `Color(.blue/.red/...)` 硬编码饱和色为 0。分类色数组 meals/weekdays 改为 token 数组；StatusLine 的 `Color.orange` 改为 HealthTheme.caution。

### 构建 28 的两个“失败”假象（都已查明，非致命）
1. 包装器回显 `BUILD_DONE status=1`：是脚本假象——`find` 的第二个路径 `Android/app/build/outputs/apk` 不存在，find 退出 1；gradle 本身 exit 0，`BUILD SUCCESSFUL in 59s`。APK 时间戳 10:01、123,968,088 字节为新。
2. 日志中间一段 Swift 编译失败（`swift build --triple arm64-apple-ios`，SettingsScreen.swift:446）：`.toolbar { }` 里裸 `Button(required ? "退出登录" : "取消")`——Swift 6.4 要求 toolbar 内容全是 ToolbarContent，裸 Button 不合规。**这是潜伏的 iOS 构建 bug**（修改密码页的 toolbar，很可能由构建 27 的 Back 修复引入的条件 toolbar 触发；构建 27 时该文件未被重新编译所以没爆出来；本次改 DesignSystem.swift 触发了依赖重编才浮现）。**对安卓 APK 无影响**：skipstone 从源码转译，不依赖 swiftc；生成 Kotlin 已验证含新色值（DesignSystem.kt:23 accent 0.290/0.459/0.478、chartMauve 等；chartMauve 在 HealthSpecialCharts.kt 出现 4 次、MealEnergyOverview.kt 2 次）；`:skipstone:WhaleBrainProbe:compileDebugKotlin` EXECUTED（非 up-to-date）。构建 27 的日志里同样有 `error: Build failed`（那次是 actool 报 AndroidSymbols.xcassets 的 SVG 缺 baseline guide，iOS 资产目录问题，同样不影响安卓出包）——即 prebuild 的 iOS swift build 失败是常态、非致命，gradle 照常出包。
- 待跟进（不在本次只改色值的范围）：把 SettingsScreen.swift:446 的裸 Button 包进 ToolbarItem，修掉潜伏的 iOS 构建错误；顺带确认 actool 的 SVG baseline guide 警告是否影响 iOS 打包。

### 模拟器验证（AVD dayday-36，2026-11-26 10:03–10:11）
- `adb install -r` 一次成功（同一本地 debug key，数据保留；firstInstallTime 仍 2026-11-25 23:05:16，lastUpdateTime 2026-11-26 10:03:40）。仍未登录；启动时 Health Connect 权限弹窗，点了“不允许”（与之前一致）。
- 管家页 ✅（m3）：提醒行“请先配置 AI 模型。”已是柔和陶土色＋同色圆圈感叹号（原亮橙）；发送键圆圈灰青；选中 tab 胶囊柔和灰蓝；背景暖灰白。回归：输 "123" 点发送弹出提示（发送提示正常）；话题抽屉图标 bubble.left.and.text.bubble.right，missing icon 计数 0。
- 训练与饮食页 ✅（m4/m5）：分段切换选中态柔和灰蓝；饮食页圆环轨道浅灰，图例点为柔和灰青＋钢蓝（原饱和蓝/橙）；日期文字柔和灰青。无数据态，无刺眼色。
- 健康趋势目录页 ✅（m7）：敏感开关开着，呈柔和灰青（原亮青）；“全部194项”选中胶囊柔和灰蓝；右侧浮动索引柔和灰青；missing icon 计数 0。目录分组（生命体征/心脏/呼吸/睡眠/身体测量/运动/训练/行动能力/营养…）齐全。
- 设置页 ✅（m9/m11）：背景暖灰白、卡片米白；AI 数据授权页左上“返回”（Back 回归正常）；文案“健康指标（后台和 Health Connect）”“可在系统设置中管理定位权限。”无变化；开关均为关闭态灰色。
- 残留亮色：无。应用内代码已无硬编码饱和色；设置页图标的蓝灰色是 Skip 渲染 SF Symbol 的默认 tint，非应用写死颜色。唯一带亮蓝的是系统 Health Connect 权限弹窗（“全部允许”浅蓝胶囊）——那是安卓系统 UI，不是应用颜色。
- 验证档：本地 `~/workspace/daydayhealth-handover/morandi-20261126/m1.xml/png … m11.xml/png`。
- 仍未验证：Clear/Delete 本地化（同前）。


## 构建 29：案例 B 深青粉彩配色（2026-11-26 10:23–10:27，成功）

**结果：构建 29 成功，案例 B（Mindful Emerald，深青 + 粉彩）配色已进 APK，模拟器四屏验证通过。**

- APK（构建 29，2026-11-26 10:26）：`BUILD SUCCESSFUL in 2m 14s`，132 任务（6 执行，126 最新）。`.build/Android/app/outputs/apk/debug/app-debug.apk`，123,968,184 字节，SHA-256 `ce5e63ee247f1c91184b052892773eb9b47681ea2dd49072309d790bcfa0d012`，org.daydayhealth.app 1.0.2（98），debug 签名。桌面副本：`/Users/assummarry/Desktop/健身/天天健康-1.0.2-98-移植版-20261126-深青粉彩.apk`（莫兰迪那份未覆盖，仍是 10:03、123,968,088 字节）。构建脚本 `/tmp/dayday-build-20261126-emerald.sh`，日志 `gradle-assembleDebug-20261126-emerald.log`。本次包装器回显 `BUILD_DONE status=0`（脚本改成 `ls` 单个 APK 路径，不再用双路径 `find`，构建 28 的 status=1 假象不再出现）。
- 配色脚本 `~/workspace/daydayhealth-handover/emerald-20261126/emerald.py`（19 处替换；备份 Mac `/tmp/*.bak.emerald20261126`；本地副本在 `~/workspace/daydayhealth-handover/emerald-20261126/`，同目录还有构建脚本、验证助手 `ev.py` 和截图 e2/e4–e11/e13）。只改色值与 token 映射，不动结构、布局、文案。

### 色值对照（莫兰迪 → 案例 B；浅色 / 深色）
- accent（主色）：#4A757A / #8FBDB7 → **#095351 / #8AB5AE**
- background（背景）：#F3F4F2 / #1C2121 → **#F7FBF9 / #1A2422**
- surface（卡片）：#FCFCFA / #232828 → **#FFFFFF / #222E2B**
- subtle（浅底）：#E7E9E7 / #2A2F2F → **#D8ECE7（鼠尾草徽章色）/ #2A3A36**
- primaryText（主文字）：系统 Color.primary → **#122624 / #E8F0ED**；secondaryText（次文字）：系统 Color.secondary → **#768B87 / #9DB3AC**
- caution（提醒色）：#8A6238 / #C9A06E → **#9A5F2E / #D9A077（蜜桃中调）**
- danger（报错红）：沿用莫兰迪柔和红 **#8F4F45 / #C98A7A**，未变
- 图表 token 全部按案例 B 家族重映射：chartMauve #8B7E99 → **#9B8FBF（薰衣草中调）**；chartSteel #6F8FA6 → **#7FA8A0（鼠尾草中调）**；chartIndigo #6E6A8F → **#1B6D69（品牌青）**；sleepAwake #C08A86 → **#D9A077（蜜桃中调）**；sleepCore #7FA8B8 → **#095351（深青锚点）**；sleepRem #7FAE9E → **#7FA8A0**；mutedBrown #8A6E5C → **#9A5F2E**；mutedTeal #5E8A8A → **#768B87（灰青）**。上一版灰青单色已清干净。
- 对比度（实测 WCAG）：白字 on #095351 8.87:1；#122624 on #F7FBF9 15.15:1；#1B6D69 on #F7FBF9 5.85:1；caution #9A5F2E on #F7FBF9 4.97:1（≥4.5）；danger #8F4F45 5.97:1。次文字 #768B87 on #F7FBF9 只有 3.46:1——这是案例 B 原定值，只用于次要/说明/大号文字（≥3:1），不用作小号正文。深色：黑字 on #8AB5AE 9.3:1；#E8F0ED on #1A2422 13.73:1；#9DB3AC 7.18:1；accent #8AB5AE on #1A2422 7.05:1。
- 文字 token 落点：SectionTitle 标题、StateMessage 标题、ChatScreen 两处 ChatMarkdown 的 foreground 默认值改走 HealthTheme.primaryText。其余 Color.primary/secondary 残留均为中性用途（图表网格线、行高亮透明度），照片删除钮的白字 + 黑底 0.8 是有意对比，未动。设置页行图标的蓝灰色仍是 Skip 渲染 SF Symbol 的默认 tint，非应用写死颜色（构建 28 同）。
- 审计：全树 `Color.(orange/red/blue/purple/indigo/pink/teal/green/yellow/mint/cyan)` 硬编码为 0；莫兰迪十进制值（0.290/0.953/0.988/0.906/0.545/0.435 等）全树为 0；生成 Kotlin 已验证含新色值（DesignSystem.kt: accent 0.035/0.325/0.318、background 0.969/0.984/0.976、chartMauve 0.608/0.561/0.749 等；chartMauve 在 HealthSpecialCharts.kt 多处引用）。

### 潜伏问题仍在（本次只改色值，未修）
- 日志第 330/346 行仍有 SettingsScreen.swift:446 的 swift build 错误（`.toolbar` 里裸 Button，`error: Build failed`），与构建 28 同一问题。**对安卓 APK 无影响**（skipstone 转译不依赖 swiftc；`:skipstone:WhaleBrainProbe:compileDebugKotlin` 正常执行），本次未顺手修。

### 模拟器验证（AVD dayday-36，2026-11-26 10:27–10:36）
- `adb install -r` 一次成功（同一本地 debug key，数据保留；firstInstallTime 仍 2026-11-25 23:05:16，lastUpdateTime 2026-11-26 10:27:01）。仍未登录；这次启动没有 Health Connect 权限弹窗（此前“不允许”的决定已持久化）。冷启动白屏约 10 秒才出界面（e1 是空白加载屏，不是故障）。
- 管家页 ✅（e2/e4）：背景暖薄荷白；标题深植物炭；顶部图标、聊天图标、发送键均为深青锚点；选中 tab 胶囊鼠尾草；“AI 健康日报”行深青。回归：输 “123” 点发送弹出“请先配置 AI 模型。”，陶土棕 #9A5F2E＋同色圆圈感叹号（原亮橙）；草稿 “123” 留在输入框。
- 训练与饮食页 ✅（e5/e6）：分段切换选中态鼠尾草底＋深青勾；日期 “2026年11月26日”深青；饮食圆环轨道浅鼠尾草；图例点为深青＋鼠尾草中调（原饱和蓝/橙已无）；“暂无饮食记录”无数据态。无亮色。
- 健康趋势目录页 ✅（e7/e8/e9）：分段 “有数据/全部194项”选中态鼠尾草；“近30天”深青；敏感开关开着，呈深青（原亮青/灰青）；右侧浮动索引深青，含“症状/生殖”；呼吸组展开，lungs 图标 4 行正常渲染，无黑三角；“暂无数据”灰青。
- 设置页 ✅（e10/e11）：背景暖薄荷白、卡片纯白；AI 数据授权页左上“返回”为深青，点按回到设置页（Back 回归正常）；文案“健康指标（后台和 Health Connect）”“可在系统设置中管理定位权限。”无变化；开关均为关闭态灰色。
- 话题抽屉 ✅（e13）：“新话题”行图标正常渲染，dump content-desc 为 `bubble.left.and.text.bubble.right`，无黑三角；“完成”为深青。
- 残留亮色：无。应用内代码已无硬编码饱和色；唯一非应用色是设置页图标的 Skip 默认 tint。
- 验证档：本地 `~/workspace/daydayhealth-handover/emerald-20261126/e2.png、e4.png–e11.png、e13.png`。
- 测试台经验（新增）：裸 `adb` 在 ssh 非交互 shell 里不在 PATH——前几次 `input text 123` 因 `command not found: adb` 静默失败，输入框一直是空的；必须先 `export PATH=/opt/homebrew/share/android-commandlinetools/platform-tools:$PATH` 再调 adb。验证助手 `ev.py` 自己会补 PATH，所以经它调的 tap/dump 不受影响。另：键盘弹起会推布局，点按前务必取新鲜 dump；截图才是 ground truth。
- 仍未验证：Clear/Delete 本地化（同前）。

## 构建 30：顶栏同色（2026-11-26 10:43–10:57）

### 原因
- 用户指着管家页顶部问为什么是白的：白的是安卓系统画的状态栏＋导航栏（Skip 渲染的 TopAppBar），ChatScreen 的 `.background(HealthTheme.background)` 只刷内容区；项目里没有自定义安卓主题文件，`Color.systemBarBackground`（= Material surface 3dp 抬升）默认白色。

### 办法（Swift 侧，成功）
- 查 SkipUI 1.66.3 源码（Navigation.swift）：顶栏是 Material3 TopAppBar，`toolbarBackground` 偏好会进 `topBarPreferences.background`；`.toolbarBackground(.visible)` 会让 `containerColor` 始终用自定义色，且顶栏衬底（覆盖状态栏区，高度 = topPadding）也用自定义色。
- 新增 `TopBarMatchingBackgroundModifier` + `View.topBarMatchingBackground()`（DesignSystem.swift，照 DayDayBackButtonModifier 的模式）：`.toolbarBackground(HealthTheme.background, for: .navigationBar)` + `.toolbarBackground(.visible, for: .navigationBar)`。颜色走 token，深色自动跟主题（SKIP 分支静态浅色，iOS 分支深 #1A2422）。
- 挂在全部 29 处 `.navigationTitle(...)` 链后（12 个文件），覆盖 4 个 tab 根页＋全部子页。备份 `/tmp/*.bak.topbar20261126`。生成 Kotlin 已验证含新修饰器（DesignSystem.kt:210–211）及 12 个文件的调用点。
- 未走 Compose 侧：Main.kt 仍是透明系统栏 + `ColorScheme.light`，没动；底部 tab 栏未动（仍白色）。

### 构建
- 构建 30，`BUILD SUCCESSFUL in 1m`，gradle exit 0。注意：包装器回显的 `BUILD_DONE status=0` 没有意义，脚本结构会把失败也报成 0，以日志里的 gradle exit 为准。
- 新 APK：桌面 `天天健康-1.0.2-98-移植版-20261126-顶栏同色.apk`，123,969,972 字节，SHA-256 `f0594bc71b226b40c53ee17144a20651a5ca0a470b71731a59ebb828b8724fb6`。
- 日志仍有 SettingsScreen.swift:449 的 swift build 错误（`.toolbar` 里裸 Button）——与构建 28/29 同一潜伏问题（原 446 行，本次插入 3 行后移到 449），安卓出包不受影响，本次未修。

### 模拟器验证（AVD dayday-36，2026-11-26 10:51–10:57）
- `adb install -r` 一次成功（数据保留；firstInstallTime 仍 2026-11-25 23:05:16，lastUpdateTime 2026-11-26 10:51:23）。仍未登录。
- 像素实测（与构建 29 的 e3 对照，旧版顶栏是近白 (250,248,255)，内容才是 (247,251,249)）：管家页 tb1、设置页 tb2、AI 数据授权子页 tb5、训练与饮食 tb8、健康趋势 tb9——状态栏＋顶栏＋大标题区全部 (247,251,249) = #F7FBF9，与内容区完全同色，无白条。卡片仍白色（surface），输入框仍白色。
- 回归 ✅：AI 数据授权页左上“返回”深青可点，点按回到设置页；话题抽屉打开正常，“新话题”行图标正常，missing icon 计数 0；输 “123” 点发送弹出陶土棕“请先配置 AI 模型。”。
- 副作用：无。底部 tab 栏仍是白色（不在本次范围）；冷启动仍约 10 秒白屏。
- 验证档：本地 `~/workspace/daydayhealth-handover/topbar-20261126/tb1.png、tb2.png、tb5.png–tb9.png`（tb3 为一次未点中的旧 dump 截图，tb4 为 dump 文件；有效截图为 tb1/tb2/tb5/tb6/tb7/tb8/tb9）。
- 测试台经验（新增）：uiautomator dump 会滞后于真实布局，点按行前务必取新鲜 dump；第一次点 AI 数据共享行未点中就是 dump 滞后所致。


## 构建 31：性能 P1 三处（2026-11-26 12:52–13:47）

### 原因
- 用户 12:52 选了“先修安卓 P1 三处”（性能清单 2026-11-26 11:23 的 P1-1/P1-2/P1-3）。只修这三处，不动配色、顶栏、Back、导航、文案；不碰服务端、不登录、不动 06 数据；安卓树 SettingsScreen.swift:449 的 iOS toolbar bug 不在范围（未修）。

### 办法
P1-1 健康趋势目录无缓存：
- HealthTrendRepository.swift：localBounds 改成双平台共享缓存——先查 boundCache/confirmedEmpty 再读数，读到后写回缓存，读不到记 confirmedEmpty；新增 invalidateEmptyBounds() 只清 confirmedEmpty（同步只能加数据，已确认有数据的缓存继续有效）。
- HealthDashboard.swift：目录扫描改 4 并发/批（TaskGroup，批次顺序执行，结果随到随写）；lastHealthSync 变化时先 invalidateEmptyBounds() 再重扫，不再全清。
- Skip/AndroidHealthConnect.kt：getGrantedPermissions() 加 60 秒 TTL 缓存（query()/canRead() 走缓存；authorize() 末尾失效）；saveMeal/removeMeal/authorize/requestPermissions 的直接调用不动。
- 只扫已展开的组：结构上已是 LazyVStack + expanded 判断，搜索 onChange 全展开的行为未改（有缓存＋并发后已便宜）。
P1-2 图表无界全量读＋主线程每渲染重算：
- 读数收口到默认 2000：HealthDashboard.swift:723/858 两处 trend 任务、HealthTrendRepository.swift read() 两分支、series() 事件聚合、events() 服务端窗口合并时本地读透传调用方 limit、HealthSpecialCharts.swift:932 通知与异常页（365 天区间）——共 7 处 limit: nil 全部去掉。留下的 limit: nil 只有 3 处非图表路径：DailyDigest.swift:702（日报）、ChatScreen.swift:1620（聊天上下文）、AccountSync.swift:443（同步上传），按设计不动。
- limit 下传到 Kotlin：AndroidHealthAccess.samples(_:range:limit: Int = 0) → AndroidHealthConnect.samples(..., limit: Int = 0)，limit > 0 时 newest-first 读、够数即停，调用方再排回升序；无 limit 的调用（mealNutritionSeries）不受影响。
- MetricChart.body 缓存：新增 PlotRequest（revision/points/range/width/metricID）＋ CachedPlot（raw/plotLines/gaps/markers/markerSize＋SKIP 侧 measurements/barPoints/gapPoints/markerPoints/targets；iOS 侧 rangeCounts）＋文件级 computePlot()；body 命中缓存直接用，未命中当场算（拖动时间轴时 range 每帧变，不会空图）；.task(id: request) 异步填缓存。highlight（选中态）不进缓存；trend 任务和 visible 属性不动。
- 转译器绕法（构建 31 两次失败后摸清）：(a) withTaskGroup 元素类型不能是可选元组 (String, Bool)?——转译成 Tuple2<String.Companion, Boolean.Companion>；可选 struct 也不行（"Type in a class literal cannot be nullable"）；最终用非可选 DirectoryAvailabilityResult struct＋空 identifier 哨兵（取消/失败返回哨兵，父级跳过，指标保持未知、下次重扫）。(b) MetricChart 里的 private static func computePlot 会被转译成文件级函数，不能暴露嵌套的 private struct CachedPlot（"private-in-file function exposes its private-in-class parameter type"）——PlotRequest/CachedPlot/computePlot 全移到文件级 private。另：visible 属性不是死代码（trend 任务里 `let copied = visible` 还在用），删后又恢复了。
P1-3 饮食页每 120 秒 6 路强制重读：
- MealEnergyOverview.swift：删 while/sleep(120) 循环，只保留初次 await refresh()；新增 .onChange(of: store.lastHealthSync)（数据变化刷新）和 refreshToken 机制（父级 MealLog 的 List 加 .refreshable，下拉时 dietRefreshToken += 1 → overview 重刷）；切周仍走原有 .task(id:) 的 week 分量。WorkoutsScreen.swift：MealLog 新增 @State dietRefreshToken，透传给 overview。
- 备份：/tmp/*.bak.p1fix20261126（7 文件）＋ /tmp/HealthDashboard.swift.bak.p1fixup20261126、.bak.p1fixup2-20261126。补丁脚本本地 ~/workspace/daydayhealth-handover/p1fix-20261126/p1fix.py、p1fix_followup.py、p1fix_followup2.py、p1fix_fixup.py、p1fix_fixup2.py。

### 构建
- 构建 31（第三次尝试成功）：第一次构建失败于转译器可选元组＋private 嵌套类型两个错误；修后第二次构建仍失败（可选 struct＋误删 visible）；第三次 BUILD SUCCESSFUL in 1m 18s，gradle exit 0。日志里仍有 SettingsScreen.swift:449 的 swift build 错误——与构建 28/29/30 同一潜伏问题，构建 30 的日志里也有且不影响出包（转译器容忍），本次未修。
- 新 APK：桌面 `天天健康-1.0.2-98-移植版-20261126-性能P1.apk`，123,995,684 字节，SHA-256 `aa8da52174c4f9848cd2e4f5ba3a20e01f80215e791b38c460c8f80c32400284`。顶栏同色那份未覆盖。

### 模拟器验证（AVD dayday-36，2026-11-26 13:24–13:47）
- `adb install -r` 一次成功（数据保留；firstInstallTime 仍 2026-11-25 23:05:16，lastUpdateTime 2026-11-26 13:24:55）。仍未登录。冷启动（force-stop 后重进）TotalTime 3048ms。
- 功能回归全部 ✅：发送提示（输 hello →“请先配置 AI 模型。”）；话题抽屉图标 bubble.left.and.text.bubble.right；目录打开、14 组计数加总 2+14+8+1+8+33+1+12+40+1+39+5+19+11=194 项；搜索 "heart" 命中、心脏组自动展开 9 项（"xin" 无结果是正确的——搜索只匹配标题/标识符/组名，不支持拼音）；敏感开关点文字可切换（关→症状/生殖组消失，开→恢复）；图表页（心率）打开为空数据态；饮食页打开；设置页打开；配置后端子页左上“返回”可点、点按回到设置页。全程 missing icon 计数 0，无崩溃/ANR。
- 性能复测（实测到的写实测，测不到的写明原因）：目录打开与图表打开均在首次轮询即渲染（分别 ≤2.7s/≤2.4s，含 uiautomator dump 本身约 2s 开销，无法更精确）；饮食页静置 150 秒（13:44:44–13:47:14，覆盖一次旧循环会触发的整点）：进程 CPU 仅 +1 tick（utime 1314→1315，stime 840→840），logcat 零行——无刷新活动；代码级确认：转译产物 MealEnergyOverview.kt 里已无 120 秒循环（仅剩一处 160ms sleep，与刷新无关），refreshToken/lastHealthSync 两个 onChange 均在；samples(limit:) 已下传到 Kotlin 桥接。缓存/扫描收益在模拟器上测不出量：模拟器无真实健康数据，bounds 读数均为空、极快，194 项扫描本身在空数据下就是毫秒级；目录/图表的量级收益需真机＋真实数据才能测。冷启动未动（P0，不在本次范围）。
- 验证档：本地 `~/workspace/daydayhealth-handover/p1fix-20261126/verify/p1-01.png–p1-24.xml`（p1-23 为一次退到桌面的 dump，属正常返回行为）。
- 测试台经验（新增）：uiautomator dump 到 /data/local/tmp 后要用 `adb pull` 拉到 Mac 再 scp，scp 不能直取模拟器 /data 路径；grep 配 `head` 会截断结果（visible 引用就是这么漏掉的，查引用别加 head）。

### 行为变化（用户需要知道的）
- 无可见行为变化：目录/图表/饮食页的外观、文案、交互与之前一致；唯一的变化是后台读写变少（目录二次打开直接读缓存、图表读数上限 2000、饮食页不再每 120 秒自刷）。手动下拉刷新饮食页仍可用；切周、Health Connect 同步后仍会自动刷新。



## 构建 32：后端设置页配色 + 键盘（2026-11-26 21:00–21:30）

- 用户在真机（小米 25019PNF3C，构建 31）上反馈：后端设置页配色难受（冷灰蓝底）；键盘弹出慢（约 1 秒多）且弹出过程内容区黑一下；搜狗键盘工具栏一堆图标；只要填三个栏（后端地址/账号/密码）。
- 根因：
  - 配色：`FNOSWorkoutSettings` 的 Form 没有 `.scrollContentBackground(.hidden)` + `.background(HealthTheme.background)`（设置页本身有），Form 默认分组底色在模拟器上量到 #EBEBF6、真机视频里 #E4EDF2；同文件另三个 Form（修改密码/AI 模型/AI 数据授权）同样缺失。
  - 键盘类型：账号栏是 `.keyboardType(.default)`（应为 `.emailAddress`）；后端地址已是 `.URL`、密码已是 SecureField；三栏均无 submitLabel/回车跳栏。
  - 键盘慢：实测是 IME 首次打开初始化开销（见验证数据），不是 App 在获焦时做重活。
  - 黑闪：模拟器 + Gboard 上修前修后 32 帧均为 0.0% 黑像素，未复现；最可能是搜狗输入法窗口初始化或录屏伪影，App 侧无法复现验证；Form 改不透明薄荷底后，内容区重组时透出的底色也是薄荷色而非系统默认色。
- 改动（`Sources/WhaleBrainProbe/SettingsScreen.swift`，备份 Mac `/tmp/SettingsScreen.swift.bak.backend20261126`）：
  - 4 个 Form 加 `.scrollContentBackground(.hidden)` + `.background(HealthTheme.background)`：后端设置 :276-277、修改密码 :463-464、AI 模型 :610-611、AI 数据授权 :715-716（修改密码页需登录态，模拟器未登录，只做了同款改动，未做 UI 验证）。
  - 账号栏 `.default` → `.emailAddress`（:251）；三栏加 `.submitLabel(.next/.done)` + `@FocusState` 回车跳栏：地址→端口→账号→密码（登录地址→登录端口→账号）；密码栏补 `.textInputAutocapitalization(.never)` + `.autocorrectionDisabled()`；地址栏本来就有 URL + never + autocorrectionDisabled，未动。
  - 构建波折：首次尝试 enum `Field` + `@FocusState var focusedField: Field = .none` 编译失败——Skip 1.9.20 的 FocusState `init()` 是 `false as! Value`（只支持 Bool），且没有 `init(wrappedValue:)`；Kotlin 侧报 `Null cannot be a value of a non-null type 'FNOSWorkoutSettings.Field'`。改回 6 个 Bool `@FocusState`（ChatScreen 的既有模式）+ helper 传 `Binding<Bool>`，第二次 `BUILD SUCCESSFUL in 44s`。脚本 `~/workspace/daydayhealth-handover/backend-20261126/backend_fix.py`、`backend_fixup.py`。
  - 未动：配色 token、顶栏、Back 按钮、导航、服务端配置、默认值与逻辑；Main.kt 未改（冷启动白屏已证实窗口背景是白色而非黑色，黑闪不是窗口背景透出，改窗口背景无依据）。
- APK（构建 32，2026-11-26 21:17）：`BUILD SUCCESSFUL in 44s`，gradle exit 0。`.build/Android/app/outputs/apk/debug/app-debug.apk`，124,026,408 字节，SHA-256 `18a2b208041bac62cc9802fa885ccbe1db3bf953ee45faf569fc1b8d3ea8af7e`，org.daydayhealth.app 1.0.2（98）。桌面副本：`/Users/assummarry/Desktop/健身/天天健康-1.0.2-98-移植版-20261126-后端设置.apk`（P1 那份未覆盖）。未传谷歌云盘（按任务要求，父代理来传）。
- 模拟器验证（AVD dayday-36，2026-11-26 21:18–21:30，`adb install -r` 一次成功，数据保留，仍未登录）：
  - 背景像素：后端设置页 (540,560)/(540,1470) = (247,251,249) #F7FBF9（修前 #EBEBF6）；AI 模型、AI 数据授权页同为 #F7FBF9。
  - 键盘类型（Gboard 截图核对）：地址栏 URL 键盘（/ 和 . 键，右下角 → Next）；账号栏邮箱键盘（@ 和 . 键，→ Next）；密码栏密码键盘（顶部数字行，✓ Done），输 "1" 显示 •（password=true）。
  - 焦点链：地址栏回车 → 端口栏获焦；账号栏回车 → 密码栏获焦；密码栏回车（Done）→ 键盘收起（随后一次 BACK 直接回到设置页，证实键盘已收）。
  - 键盘耗时（`dumpsys input_method` 的 `isVisibleBound=true` 轮询，0.1s 粒度；旧的 `mInputMethodWindowVisible` 字段在 API 36 上不存在、InputMethod 窗口常驻导致误报 0.07s）：冷启动（Gboard 强制停止后）1.10s，热启动 0.18s。修前基线（构建 31）逐帧截图只确认键盘在 0.04s 时未出、3.57s 时已出。结论：约 1 秒是 IME 首次初始化开销，App 侧约 0.2s；真机搜狗首次弹出的 1.15s 与冷启动数吻合，App 改不了搜狗冷启动本身。
  - 黑闪：修前 20 帧 + 修后 12 帧 burst 截图黑像素均为 0.0%，模拟器上未复现。
  - 回归全部 ✅：发送提示（hello →“请先配置 AI 模型。”，注：须先 force-stop Gboard 再 `input text`，否则拼音 subtype 会吞 ASCII）；话题抽屉图标正常（dump missing icon 0，截图可见气泡图标）；目录“全部194项”（可见组计数 2+14+8+1+8+33+1+12+40 与 194 一致，missing icon 0）；敏感开关点文字双向切换（关→症状/生殖健康消失，开→恢复）；BACK 键从后端设置回到设置页（工具栏“返回”按钮本身未动、未单独重测点按）。冷启动 TotalTime 1188–1614ms（P0 未动）。
  - 测试台经验（新增）：`dumpsys input_method` 的键盘可见信号在 API 36 上是 `isVisibleBound=true`（`mInputMethodWindowVisible` 字段已无；InputMethod 窗口常驻，单凭窗口名判断会误报）；`adb shell input text` 须在 force-stop Gboard 后立即执行，否则拼音 subtype 吞 ASCII；dump bounds 在导航后可能过期（健康趋势 tab 一次点到 (677,1664) 的过期坐标），点 tab 前须确认 bounds 落在底栏 y>2100。
- 行为变化（用户需要知道的）：后端设置等 4 个设置子页底色由冷灰蓝改成暖薄荷；三个栏的键盘变了（地址 URL 键盘、账号邮箱键盘、密码键盘），回车可跳下一个栏、密码栏回车收键盘；搜狗键盘顶上一排工具栏图标是搜狗自己的，App 关不掉（密码栏下搜狗工具栏通常不出现）；键盘首次弹出约 1 秒是输入法冷启动，App 侧已确认只有约 0.2 秒，修不掉。
- 未修/待真机验证：黑闪只在真机搜狗下出现过，模拟器无法复现，需用户在真机上确认是否还有；修改密码页底色未做 UI 验证（需登录态）；话题抽屉（底部 sheet）的底色仍是浅灰蓝，未动（不在本次范围）。


## 下一步候选（再更新，2026-11-26 21:30）
1. P1 缓存/扫描收益的真机验证：真机＋真实健康数据下测目录二次打开、图表打开耗时（模拟器测不出量）
2. 修潜伏的 iOS 构建错误：SettingsScreen.swift:472 的 `.toolbar` 里裸 Button 包进 ToolbarItem（构建 28/29/30/31/32 均浮现，安卓不受影响；iOS 打包前必须修；行号因后端设置改动从 449 移到 472）
3. 实机测试：桌面 `天天健康-1.0.2-98-移植版-20261126-后端设置.apk`（构建 32，最新）可侧载（debug 签名）；真机 Health Connect 读写、后台同步、通知、配好 AI 模型后的聊天，模拟器测不全；顺带确认后端设置页黑闪在真机搜狗下是否还有、修改密码页底色
4. 模拟器重新登录＋双向同步上传测试——需用户明确同意（登录要密码；上传会向服务端写数据）
5. iOS 同步分支完整构建诊断（仍未做）
6. Clear/Delete 本地化验证（Back 已修，Clear/Delete 仍无可测入口）
7. 交付方 5 个问题——移植成功后紧迫性下降，但 98 的原始构建方式仍未知
8. P0 冷启动：首次安装后约 10 秒白屏（dexopt 假说未证实），Baseline Profile / R8 瘦身未做


## 构建 34：Android 代码优化 R3–R8（2026-11-30）

- 用户 2026-11-29 19:58 定：release 包不用先干，先改代码。范围：诊断《卡顿根因-20261128.md》的 R3–R8。报告：本地 `~/workspace/daydayhealth-handover/codefix-20261130/代码优化-20261130.md`。
- 改动（备份 Mac `/tmp/*.bak.codefix20261130`）：
  - R3 图表 Canvas 缓存：`AndroidHealthCanvas.kt` 新增 `plotFingerprint()`（mark/size/点数/首末点/x·y 总和）+ `buildPlotDrawData()`（LINE/DASH/FIT 路径、BAND 分组路径、DOT/BAR/RULE/SELECTED 预计算成像素坐标），`remember(fingerprint, canvasSize, xScale, yScale, colors)`，onDraw 只发 draw 调用；`yScale` remember key 由 series 改指纹；Canvas 加 `.onSizeChanged` 存 `canvasSize`。`HealthDashboard.swift` 的 `PlotRequest`/`TrendRequest` 加轻量 `static ==`（revision + 点数 + 首末 epoch）；FIT 序列由 trend 任务一次转 `fitPoints`（`#if SKIP`），body 不再每遍新建数组。
  - R4 目录扫描批写：`HealthDashboard.swift:495-560` 的 `directoryRows` 扫描结果先收局部 `collected`，整组扫完一次写 `directoryAvailability`（逐项下标赋值）；行顺序未动。`VStack`→`LazyVStack` 回退（见下）。
  - R5 series() 缓存：`HealthTrendRepository.swift` 近期 TTL 120 秒→600 秒；48 条封顶全清→真 LRU（cap 192，`memoryOrder` + `memoryKeysByIdentifier` 索引，只逐最旧一条）。
  - R6 invalidate 索引：`invalidate(identifier:)` 用 `memoryKeysByIdentifier` 直接删对应文件，不再全量解码磁盘缓存。
  - R7 聊天输入框抽离：`ChatScreen.swift` 新增文件级 `ComposerRequest`（token + restoreOnly + text）与 `ChatComposer` 子 view，`draft` + `@FocusState` 下沉；`send(_ rawText:) -> Bool`，未发送返回 false 保留草稿；切话题发 clear 请求，发送取消/失败发 restore-only 请求；`attachments` 仍父级持有。另修一处 iOS 回归风险：`selectPoint`（`#if !SKIP`）同步设置 `selectedPoint`。
  - R8 图表小修：删 computed `selected`（每 body 一次 O(n) `first`），新增 `@State selectedPoint`，点选时算好存入，revision 变化时清零。`GeometryReader`→`onGeometryChange` 留第二阶段（未动）。
- 构建波折（四次尝试；日志 `gradle-assembleDebug-20261130-codefix-attempts1-3.log` + `gradle-assembleDebug-20261130-codefix.log`）：
  1. `Dictionary.merge` 转译器不支持（HealthDashboard.swift:565）→ 改逐项下标赋值。
  2. `onSizeChanged` import 包名错：`androidx.compose.ui.layout`，不是 `foundation.layout`（查 gradle 缓存 ui.aar 1.11.2 确认）。
  3. 第三次成功（58s，exit 0），但含 LazyVStack 回归（见下），作废：SHA `bb49522517052b84636bc90ed5ff0c4d6b0f2d8da5f284ff53fe4f37d0c15cb6`。
  4. 第四次成功（1m 13s，exit 0）：APK 124,214,948 字节，SHA `03fcfaa38705ab6d4bde5f413c88561968eccb652279187a8d9f1db7fe500a8e`，桌面 `天天健康-1.0.2-98-移植版-20261130-代码优化.apk`。
- 回归：R4 的 `directoryRows` 由 VStack 改 LazyVStack 后，目录组点开 chevron 变 ∨ 但 14 行不出现（两次复现）；A/B 装回构建 33 同操作 14 行全出。原因：嵌套 LazyVStack（组内）套外层 LazyVStack 再套 ScrollView，SkipUI 1.66.3 下展开后行不组合。已改回 VStack（批写保留），最终版验证通过。教训：LazyVStack 不可无脑替 VStack，尤其可滚动容器内的动态展开区。
- 模拟器验证（AVD dayday-36，最终版）：安装一次成功（数据保留，仍未登录）；冷启动 TotalTime 2534ms（安装后 dexopt 沉降期 2309–3600ms，沉降后复测 1673ms，与构建 32 的 1188–1614ms 相当，未回归）；组展开恢复（心率/低心率事件行出现），点心率行开指标详情 bottom sheet“低心率事件”空态（当前时间范围内未检测到可读取记录）；后端设置页底色 #F7FBF9，BACK 回设置页；AI 数据授权页正常；敏感开关关→开后症状 39/生殖健康 19 出现、其他由 9 变 11 项；聊天输 123 点发送→“请先配置 AI 模型。”且草稿保留；话题抽屉 missing icon 0；P0-3 退避：安装后首次启动无授权弹框（首轮 dump 确认；最终版 dump 漏采一次，但三轮交互中均无弹框，退避代码未动）。帧率整程 97% janky / p50 69–73ms（模拟器 swiftshader + 持续 dump 干扰，不可与稳态数直比）；PSS 单点 175–237MB。
- 已知未修：指标详情 bottom sheet 右上警告三角图标 dump 报 1 个 missing icon（`exclamationmark.triangle`，构建 27 已知未加，视觉上是正常三角 fallback）；系统 BACK 从健康趋势/目录页直接退出应用（旧已知）；图表页本身（MetricChart Canvas 有数据绘制）模拟器无数据未验，需真机。
- 未动：未登录、未碰服务端、未碰 06 数据、未安装/上传 release APK、未做 Baseline Profile。Release 产物核查见报告（位置 `.build/Android/app/outputs/apk/release/app-release.apk`，SHA 与 P0 记录一致）。


## 构建 35：安卓备份/恢复 UByte 格式化崩溃修复（2026-12-01）

- 用户 2026-12-01 08:58 在小米真机上报：备份与恢复页显示 `skip.lib.ErrorException: java.util.IllegalFormatConversionException: x != kotlin.UByte`，恢复不了备份数据；远端备份列表正常（最新 2026-12-01 07:43，6.74 MB）。报告：本地 `~/workspace/daydayhealth-handover/backup-fix-20261201/备份修复-20261201.md`。
- 根因：`AppBackup.swift:155` 的 `digest` 用 `String(format: "%02x", $0)` 把 SHA-256 摘要的 `UInt8` 直接传给格式化函数；Skip 1.9.20 转译后成 Kotlin `String.format("%02x", UByte)`，Java Formatter 不接受 `kotlin.UByte` 做 `%x` 转换。转译产物核对：构建 34 的 `AppBackup.kt:279` 确为 `String(format = "%02x", it)`（`it` 是 UByte），未手改生成代码。
- 影响：备份和恢复走同一个 `digest`，两条路都坏。恢复在下载后、写回前校验摘要时炸（干净失败，不半写）；备份在上传成功、服务端返回后本地校验时炸（备份其实已传上去，只是界面报错、`lastSuccess` 不更新，会重复上传）。异常被 `operation` 接住显示在 `message` 卡片里，所以恢复点的错显示在“立即完整备份”下方。
- 改动（改前备份 Mac `/tmp/*.bak.backupfix20261201`，每文件一行，`$0` → `Int($0)`，输出逐字节等价、摘要格式不变）：
  - `AppBackup.swift:155`（live bug）。
  - 预防同改（同 pattern，`#if !SKIP` 内、不转译、iOS 上行为不变）：`AppleHealthArchiveSync.swift:419`、`HealthMetricsSync.swift:718`。全树另 3 处 `%02x`（LocalCache、HealthTrendRepository、AndroidHealthMetricsSync）早已是 `Int($0)`；`HealthSpecialCharts:564` 的 `%02d` 参数是 Int，无碍。
- 构建波折（3 次尝试）：(1) PATH 漏了 skip bin 目录，`skip plugin --prebuild` 2 秒 exit 127；(2) 陈旧 Gradle daemon 导致 skip-foundation 转译报 `unable to determine the owning type for member 'withInternetDateTime'`（依赖代码未动，11-30 日志无此错）；(3) 改用构建 34 脚本原样（开头 `gradle --stop`）重跑，`BUILD SUCCESSFUL in 44s`，gradle exit 0。教训：以后构建一律先 `gradle --stop`，PATH 必须含 skip bin；`BUILD_DONE status` 不可靠（if 结构会掩盖失败），以日志 `gradle exit` 为准。
- APK（构建 35，2026-12-01 09:09）：124,214,972 字节，SHA-256 `e577319b44a513358f6157e4cc9ded4f6d733fcd3a61d3320ea283deb8f9bd6c`，桌面 `天天健康-1.0.2-98-移植版-20261201-备份修复.apk`。转译核对：构建 35 的 `AppBackup.kt:279` 已是 `String(format = "%02x", Int(it))`，生成 Kotlin 无剩余裸 UByte `%02x`。
- 模拟器验证（AVD dayday-36，09:11，`adb install -r` 一次成功，versionCode=98，数据保留；冷启动 TotalTime 1317ms）：备份页正常渲染；点“立即完整备份”后卡片显示“请先登录后端账号。”，dump + logcat 全文无 `IllegalFormatConversionException` / `UByte` / `ErrorException`（0 次）。**限定**：模拟器未登录，登录守卫在调 `digest` 之前返回，这次点按没真正执行到 `digest`；端到端证明需真机登录后实际跑一次备份和一次恢复。未登录、未碰服务端、未清数据、未碰 06 数据、未装真机、未传网盘。
- 未验证：真机登录态下的备份成功 + 恢复成功（等用户定；恢复前会先把本机数据另存一份远端备份）。


## 构建 36：备份诊断日志 + 显示修复（2026-12-01）

- 背景：构建 35 后真机备份上传校验偶发失败（10:02 失败、10:27 通过），logcat 里备份流程零日志，四个值拿不到；另有显示 bug（AppBackup.swift:287 用 localizedDescription，安卓上只显示类名）。报告：本地 ~/workspace/daydayhealth-handover/backup-fix-20261201/构建36-20261201.md。
- 改动（只改 Swift 侧，生成代码未手改；改前备份 Mac /tmp/AppBackup.swift.bak.build36-20261201；脚本本地 ~/workspace/daydayhealth-handover/backup-fix-20261201/fix_build36.py）：
  - AppBackup.swift:3 import OSLog；:170 lastHTTPStatus = 0；:173 static diagnostics = Logger(subsystem: "DayDayHealth", category: "AppBackup")（os.Logger 转译为 SkipLogger，error 级走 android.util.Log.e，tag 为 DayDayHealth.AppBackup，见 skip-foundation Logger.swift；树里已有先例：APIClient diagnostics、WhaleBrainProbeApp logger）。
  - :265-269 saveCurrent 守卫失败分支：先算 localDigest，失败时记一行诊断日志（status、info.id、digest、info.bytes、data.count 五个值，只含摘要与计数，不含备份内容），再抛“服务器备份校验失败。”。POST 状态码由 request() 里 :320 lastHTTPStatus = status 记录（request() 只在 200 时返回数据，守卫处读到的必定是本次 POST 的状态）。
  - :296-302 operation() catch 显示修复：先 as? APIClient.APIError，取 errorDescription ?? localizedDescription（SettingsScreen 登录流程已有同款写法）。
  - 不动：SettingsScreen.swift:428 default 分支同款 bug、本次不改；全树 localizedDescription 41 处（12 文件）只做审计记录；恢复路径的校验守卫本次不加日志。
- 构建波折（两次尝试；日志 gradle-assembleDebug-20261201-build36.log）：
  1. 第一次 BUILD SUCCESSFUL in 2m 14s（gradle exit 0，10:39:46），APK 124,216,132 字节 / SHA ac8f60ea…，但日志里 pre-build 的 swift build 报 Swift 6 错误：guard else 块里插值 lastHTTPStatus 须显式 self（AppBackup.swift:269）。转译器本身接受该写法（生成 Kotlin 已含日志调用），gradle 也继续成功，但原生 Swift 编译失败是瑕疵，作废重编。
  2. 改 \(lastHTTPStatus) 为 \(self.lastHTTPStatus) 后第二次 BUILD SUCCESSFUL in 1m 42s（gradle exit 0，10:43:27）：pre-build 的 SwiftCompile 错误消失；日志里仍有 "error: Build failed"——是 pre-build 对 AndroidSymbols.xcassets 的 actool SVG 报错（缺 Baseline-S baseline），构建 35 日志里同样有 78 处 + 同款 Build failed，是构建 27 加图标以来的旧噪音，与本次改动无关，gradle 容忍继续。
- APK（构建 36，2026-12-01 10:43）：124,216,128 字节，SHA-256 2ed26a0eb150271599a39d0fab3d2837b192f49e68beea5c532a4242a2bf9e67，桌面 天天健康-1.0.2-98-移植版-20261201-备份诊断.apk（SHA 已复核一致）。转译核对：AppBackup.kt:324 lastHTTPStatus、:411 diagnostics.error（${this.lastHTTPStatus} 等五值）、:451 errorDescription ?: localizedDescription、:478 lastHTTPStatus = status、:500 SkipLogger。
- 模拟器验证（AVD dayday-36，10:47-10:48，脚本本地 verify36.sh）：adb install -r 一次成功（versionCode=98，数据保留；装后在机上复核 SHA 2ed26a0e…）；备份页正常渲染；点“立即完整备份”后卡片显示“请先登录后端账号。”，dump + logcat 全文无 IllegalFormatConversionException / UByte / ErrorException / skip.lib（0 次），诊断 tag "Backup verification failed" 与 "DayDayHealth.AppBackup" 均为 0 次（符合预期——登录守卫在调 saveCurrent 之前返回，诊断分支未走到）。冷启动 TotalTime 4975/5273/4631ms 偏高，但 A/B 证明是环境：同一时段 Mac 负载 8.7–17，装回构建 35 同条件测得 8065/5708ms，构建 36 无回归。首轮验证曾因小米仍连着 USB 导致 adb 多设备报错空跑，改用 ANDROID_SERIAL=emulator-5554 重跑成功；空跑那次什么都没装到任何设备上。
- 限定：模拟器未登录，诊断日志的失败分支这次走不到（只能靠转译产物核对日志调用存在），显示修复的端到端也未验证（需登录后真实 API 错误触发）；两者都要真机重现失败时验证。未登录、未碰服务端、未清数据、未碰 06 数据、未装真机、未传网盘。
- 下一步：用户定夺后装真机，多跑几次备份重现失败；失败时 logcat 里 tag DayDayHealth.AppBackup（ERROR 级）即有五值，按 id/bytes 判定；定位后移除诊断日志。恢复 6.74 MB iPhone 备份仍暂缓。


## 构建 37：备份与恢复分开（2026-12-01）

- 背景：用户 11:06 反馈恢复还是不行、从后台拉不下数据，且要求备份和恢复用两个按钮、不要又备份又恢复。报告：本地 ~/workspace/daydayhealth-handover/backup-fix-20261201/备份恢复分开-20261201.md。
- 恢复现状（构建 36 状态，代码已读）：restore() 分 5 步——下载 → 下载校验（“备份校验失败。”）→ 解码并核对账号 → 先调 saveCurrent 传检查点（“服务器备份校验失败。”，10:02 在这步偶发失败）→ 写回本机；入口是点远程备份条目，确认框按钮“备份现有数据并恢复”。
- 真机复现未执行：派出的子代理因后台会话连不上 Mac SSH 而失败（留了 device-real6/run-restore-real6.sh + BLOCKED.md）；接手核查（11:15）发现手机根本不在 adb 列表里（只有 emulator-5554；adb 重启后仍无；Mac USB 列表无小米——物理上没连着）。卡点未定；用户反馈是目前唯一的恢复失败证据。
- 改动（只改 Swift 侧，AppBackup.swift；改前备份 Mac /tmp/AppBackup.swift.bak.build37-20261201；脚本本地 fix_build37.py）：(1) restore() 去掉检查点（删 saveCurrent 调用与 checkpoint 的 snapshots 插入；保留 assertCurrent + archive.restore + owner/lastSuccess/revision/message）；(2) 确认框按钮“备份现有数据并恢复”→“恢复”，文案改成提醒不会先保存现有数据、请先点“立即完整备份”；(3) 下载校验守卫加诊断日志（Restore verification failed (diagnostic)：backup.id / digest / backup.bytes / data.count；因复现被堵、卡点未定而加，定位后移除）。转译核对：AppBackup.kt:365 下载诊断日志、:414 上传诊断日志仍在、:576 按钮“恢复”、:583 新文案、restore 内无 saveCurrent。
- APK（构建 37，2026-12-01 11:11）：124,215,668 字节，SHA-256 199cbd65bc5d9940f4af2b953f6d66e24192bcfbfae78b2ae468ffdb23de0ec4，桌面 天天健康-1.0.2-98-移植版-20261201-备份恢复分开.apk（SHA 已复核一致）。BUILD SUCCESSFUL in 39s，gradle exit 0，一次成功，无波折；日志 gradle-assembleDebug-20261201-build37.log。
- 模拟器验证（AVD dayday-36，11:12-11:13，脚本本地 verify37.sh）：adb install -r 一次成功（versionCode=98，数据保留，机上复核 SHA 一致）；冷启动 TotalTime 1342ms；备份页正常渲染（截图已核对）；点备份后卡片“请先登录后端账号。”；dump + logcat（3,791 行）无 IllegalFormatConversionException / UByte / ErrorException（0 次）。“备份现有数据并恢复”在 dump 里不存在——模拟器未登录、无备份条目、确认框打不开，不证明什么；按钮与文案以转译产物核对为准。
- 限定：模拟器未登录，恢复端到端无法验证，分离后的恢复流程与下载诊断日志的触发都需真机登录态下实跑一次恢复才能验证。未装真机、未传网盘。后果：分开后恢复直接覆盖本机数据，不再有检查点兜底——恢复前想保本机数据，先点“立即完整备份”；分开只去掉了检查点这一步，若卡点在下载或下载校验，恢复仍会在那步失败，但下次失败时诊断日志记四个值、卡片显示中文原文，能直接判定。恢复 6.74 MB iPhone 备份仍暂缓。
- 下一步：小米重连 Mac 后装构建 37，登录态下恢复一次 57.51 kB 备份，抓 logcat（tag DayDayHealth.AppBackup）+ 卡片文字；定位后移除两处诊断日志。


## 构建 38：恢复认 AI 日报键 + 两处守卫诊断日志（2026-12-01）

- 背景：用户恢复 07:43 的 6.74 MB iPhone 备份时报“备份格式或所属账号不匹配。”；定论是格式问题——iPhone 归档 preferences 里有 wbDailyDigestReports.<hex> 键，安卓移植版在 capture() 和 restore() 两边都丢了 reportKeys。报告：本地 ~/workspace/daydayhealth-handover/backup-fix-20261201/构建38-20261201.md。
- 改动（只改 Swift 侧，AppBackup.swift；改前备份 Mac /tmp/AppBackup.swift.bak.build38-20261201；脚本本地 fix_build38.py）：(1) capture() 加 reportKeys（照主线原样：identities.map { "wbDailyDigestReports." + LocalCache.namespace($0) }），循环改成 commonKeys.union(topicKeys).union(reportKeys)——安卓备份今后收日报；(2) restore() 的 allowedKeys 加 reportKeys union（照主线原样）——iPhone 归档不再因子报键被拒收，写回时日报值也会写回本机；(3) 两处守卫加临时诊断日志（定位后移除）：外层 AppBackup.restore() 守卫记 version + 账号是否相等（只记布尔，不记账号值）；内层 AppBackupArchive.restore() 守卫记 version + 账号布尔 + 不在 allowedKeys 内的 preference 键 + 正则不匹配的文件键；走构建 36 的 diagnostics logger（tag DayDayHealth.AppBackup），内层在 AppBackupArchive 上另设同 subsystem/category 的静态 logger；guard else 块里插值实例属性用显式 self.（构建 36 的教训）。转译核对：AppBackup.kt:78 allowedKeys 含 reportKeys、:218 capture() reportKeys、:84 内层守卫日志、:386 外层守卫日志；构建 36/37 的诊断日志仍在。
- APK（构建 38，2026-12-01 15:31）：124,218,376 字节，SHA-256 dab8adaadb66a30c61214011ee41bc8b363e85e18d7f15f83ddcae08e8681d89，桌面 天天健康-1.0.2-98-移植版-20261201-恢复日报键.apk（SHA 已复核一致）。BUILD SUCCESSFUL in 2m 24s，gradle exit 0，一次成功，无波折；日志 gradle-assembleDebug-20261201-build38.log（41 处 error: 均为 actool SVG 旧噪音，无 AppBackup 相关错误）。
- 模拟器验证（AVD dayday-36，15:32-15:33，脚本本地 verify38.sh）：adb install -r 一次成功（versionCode=98，数据保留，机上复核 SHA 一致）；冷启动 TotalTime 3427ms；备份页正常渲染；点备份后卡片“请先登录后端账号。”；dump + logcat（4,002 行）无 IllegalFormatConversionException / UByte / ErrorException（0 次）；四处诊断 tag（Backup/Restore verification failed、Restore guard/outer guard failed、DayDayHealth.AppBackup）均为 0 次（符合预期——未登录，诊断分支未走到）。
- 限定：模拟器未登录，恢复端到端（尤其用 iPhone 归档恢复）与两处守卫日志的触发都未验证，需真机。未装真机、未传网盘。
- 下一步：小米重连 Mac 后装构建 38，登录态下先恢复 57.51 kB 的安卓备份（区分性测试），跑通后再恢复 6.74 MB 的 iPhone 备份；定位后移除四处诊断日志（构建 36 上传校验、构建 37 下载校验、构建 38 两处守卫；显示修复保留）。


## 构建 39：iOS vs 安卓界面对齐（2026-12-01）

- 背景：用户 15:47 发 7 张截图（iPhone：记录一餐、设置、管家首页；安卓：话题抽屉、管家首页、健康趋势通知与异常、设置），要求对比并改安卓界面。报告：本地 ~/workspace/daydayhealth-handover/ui-compare-20261201/界面对比-20261201.md；验证脚本本地 ui-compare-20261201/verify39.sh、verify39-phase2.sh。
- 对比结论（像素取样，9×9 patch 均值）：iPhone 设置页底 #F6F8F9、行纯白；安卓原先行 #F8F9FD、抽屉体 #E8EDF3、底部栏 #E8EDF3；首页输入框 iPhone 无边框、安卓有 #E2E3E3 灰色描边；记录一餐 iPhone 底 #F2F2F6 + 白卡。状态差异不修：每日通知开关关、08:00、空态（“今天想聊什么？”、“未检测到可读取异常记录”）。首页内容区薄荷底不是 bug（两边气泡之间都露底色，白色的是消息气泡）。底部栏形状（iPhone 悬浮白胶囊 vs 安卓扁平条）是 iOS 26 系统渲染，平台差异，只对齐颜色。
- 改动（只改 Swift 侧，生成代码未手改；改前 9 个文件备份 Mac /tmp/*.bak.ui20261201；本地编辑副本 ~/workspace/ui-compare-20261201/edit/，MD5 复核与 Mac 文件一致）：DesignSystem.swift 新增 groupedBackground（SKIP #F2F2F6 / 非 SKIP .systemGroupedBackground）与 TopBarWhiteBackgroundModifier；ChatScreen.swift 作曲框 + .textFieldStyle(.plain)（:601）、抽屉 List 隐滚动底 + 白底 + plain（:898-902）、抽屉行白底（:861）、抽屉顶栏改白（:902）、NavigationStack + .presentationBackground(surface)（:930）；ContentView.swift TabView + .toolbarBackground(surface, for: .tabBar)（:46）；SettingsScreen.swift 主 Form 8 个 Section 与 4 个子 Form（FNOSWorkoutSettings、FNOSPasswordSettings、ModelSettingsScreen、RemoteAIDataConsentScreen）共 24 处 listRowBackground 白底 + 3 处 plain；MealEnergyOverview.swift（MealGoalSettings）Form 隐滚动底 + 薄荷底 + plain、2 个 Section 白底；WorkoutsScreen.swift（MealEditorSheet）NavigationStack + .presentationBackground(groupedBackground)（:605）、baseForm 隐滚动底 + 分组底 + plain + 顶栏分组底（:643-646）、4 处行白底；HealthDashboard.swift 指标与通知两个 sheet 口各 + .presentationBackground(surface)（:443/:447）、HealthMetricDetail 白底 + 白顶栏、食物 List 行白底；HealthSpecialCharts.swift（HealthAlertsScreen）白底 + 白顶栏 + List 白底；AppBackup.swift 备份页 Form 隐滚动底 + 薄荷底、两个 Section 白底。改动根因：SkipUI 1.66.3 里 Color.background 在安卓映射为 Material colorScheme.surface（#F8F9FD），systemBarBackground 为 3dp 抬升色（#E8EDF3）；List 容器默认取后者，Form 行默认取前者；TextField 默认渲染 Material3 OutlinedTextField（带描边），.plain 才去掉。
- 构建波折（四次尝试；日志 gradle-assembleDebug-20261201-build39.log；教训已记入 GOTCHA）：
  1. 16:20 gradle 9.0.0、PATH 无 skip，3 秒 exit 1：settings.gradle.kts:13 `skip plugin --prebuild` 报 127（skip 命令找不到）。
  2. 16:21 gradle 9.0.0、skip 已上 PATH，36 秒 exit 1：AGP 要求 Gradle ≥9.4.1，当前 9.0.0。但这次 prebuild 已跑并重写了 SkipLib 的部分生成产物（Random.kt、ISO8601DateFormatter.kt 的 mtime 变成 16:21），留下前后不一致的增量状态。
  3. 16:24 gradle 9.4.1，75 秒 exit 1，两层错：(a) prebuild 的 swift build 在转译 SkipFoundation 时报 14 个错，全在 ISO8601DateFormatter.swift（“Skip is unable to determine the owning type for member 'withInternetDateTime' / '.withDay' …”，`formatOptions.contains(.withInternetDateTime)` 之类）；(b) Gradle :skipstone:SkipLib:compileDebugKotlin 失败：生成的 Dictionary.kt:245 `element.key`/`element.value` 在 Tuple2 上无此成员、Random.kt:10/:26 `rawValue` 缺 override。构建 38 的日志里 0 次此类错误、SkipLib 编译曾 UP-TO-DATE；定性为尝试 2 的半截重写造成的增量转译状态损坏，不是源码改动。
  4. 针对性清理：删 SkipLib 与 SkipFoundation 两模块的 skipstone 输出（.build/plugins/outputs/skip-lib 与 skip-foundation 下的 destination/skipstone，以及 app 聚合树里的 SkipLib/SkipFoundation 目录）。16:29 重编 27 秒又失败，换了错：SkipUI AttributedText.swift 'Font' does not appear to be a bridged type——swift build 在构建中途把 .build/checkouts/skip-ui 等重新标 hidden，SkipUI 转译读不到类型信息（构建 27 的旧坑：chflags 只在构建前做一次，增量转译用缓存时不触发，全量重转译时触发）。
  5. 16:31 第四次：先在 Mac 后台起 chflags 循环（每 2 秒 `chflags -R nohidden .build/checkouts Sources Tests`，pid 69394，构建完即杀），再跑 gradle 9.4.1。BUILD SUCCESSFUL in 4m 26s（gradle exit 0，16:35:42）。日志里仅 1 处 error:（actool SVG 旧噪音）。
- APK（构建 39，2026-12-01 16:35）：117,716,491 字节，SHA-256 c0b0fbaac0906c0c9c4321ac87bb92243fe8c7b6598dbd52700e5fd6a710213f，桌面 天天健康-1.0.2-98-移植版-20261201-界面对齐.apk（SHA 已复核一致）。转译核对：ChatScreen.kt:899/:1498 .textFieldStyle(plain)、:1558 presentationBackground(surface)；DesignSystem.kt:29 groupedBackground #F2F2F6；WorkoutsScreen.kt:1522 presentationBackground(groupedBackground)、:1619 background(groupedBackground)、:1621 toolbarBackground(groupedBackground, navigationBar)；ContentView.kt:112 toolbarBackground(surface, tabBar)。包体积说明：比构建 38 的 124,218,376 小约 6.5 MB，但解包核对内容一致——两个 APK 都是 4610 个文件、零独有条目，未压缩总量 141,127,997 vs 141,124,629（构建 39 反而大 3,368 字节，来自 classes3.dex 的改动），差的是 zip 压缩率，不是缺代码。
- 模拟器验证（AVD dayday-36，16:38-16:46，脚本本地 verify39.sh + verify39-phase2.sh）：adb install -r 一次成功（versionCode=98，数据保留，机上复核 SHA c0b0fbaa… 一致）；三份 logcat（共约 2.9 MB）无 IllegalFormatConversionException / UByte / ErrorException / FATAL（0 次）。像素取样（1080×2400 截图，9×9 patch）：首页内容 #F7FBF9、输入框内白、左缘 #FEFEFE（描边已无）、输入框顶缘白；话题抽屉通体 #FFFFFF（头、行、行下空白区）；设置页底 #F7FBF9、行 #FFFFFF；备份页行白；记录一餐头 #F2F2F6、卡 #FFFFFF、页底 #F2F2F6（与 iPhone 一致）；通知与异常 sheet 通体 #FFFFFF（空态“未检测到可读取异常记录”）；健康趋势页底 #F7FBF9、图表正常渲染。冷启动 TotalTime 7044ms（全新安装后首次启动，含 dexopt；构建 34 曾测 1705/2635ms，但那是多次安装后的热态，条件不同，本次改动不涉启动代码，不作回归定论）。
- 残留（未修进构建 39，见报告“构建 40 清单”）：(1) 底部栏不是纯白——未滚动页 #FAF8FF、能滚动页 #EBEBF6，仍随页面变。根因已查清（SkipUI TabView.swift:337-397）：toolbarBackground 给的颜色只在 showScrolledBackground 时当 containerColor，未滚动时容器是透明色（透出 Color.background）；且 NavigationBar 默认 tonalElevation 3dp 会把主色调叠到白色容器上（Material 默认主色偏紫，故呈淡紫）。修法：再加 .toolbarBackground(.visible, for: .tabBar) 强制始终用给定色，并用 EnvironmentValues._material3NavigationBar 把 tonalElevation 置 0（SkipUI 内部钩子，需验证 @Composable 闭包能否转译）。(2) 话题抽屉搜索框仍有 1px 灰色描边（#8A898F）且填充 #FAF8FF 而非白——Search.swift 里 TextField.colors 显式传了 outline，.plain 盖不掉；修法：搜索行加 listRowBackground 白底，并把 outline 改 clear（iOS 侧 TextField.colors 是 no-op，应无影响，需验证）。(3) 未在模拟器上打开验证：指标详情 sheet（HealthMetricDetail，改法与已验证的通知 sheet 同款）、设置页的 4 个子 Form 与体重目标页（只改了代码，未点进去）。(4) 餐食子 sheet（MealFoodSearch、MealHistoryPicker、PackagedNutritionEditor 及两个 picker）同款灰蓝底问题仍在，不在本次截图里，列为后续项。
- 限定：模拟器未登录、无真实数据，空态与有数据态的对照有限；未装真机、未传网盘、未动服务端、未清数据、未碰 06 数据。
- 下一步：用户定夺——(a) 是否按报告的构建 40 清单把底部栏与搜索框修成纯白；(b) 真机验证构建 39 的界面与构建 38 的恢复测试仍排队等小米重连（先恢复 57.51 kB 安卓备份，再恢复 6.74 MB iPhone 备份）。


## 构建 41：视频卡顿——切页改瞬时切换（2026-12-02）

- 背景：用户 14:14 发 10 秒真机录屏说“很卡”。报告：本地 ~/workspace/daydayhealth-handover/lag-video-20261202/视频卡顿-20261202.md；脚本本地 lag-video-20261202/fix_build41.py、build41.sh、verify41.sh、verify41b.sh。
- 逐帧复核（/tmp/lagvideo/f001-f099.png，10fps，360×800 灰度差分阈值 12%）：切页约 0.5s、1.4s、2.2s、2.8-3.1s、3.7s 各一次，每次约 0.2-0.3s 可见变化；点后 0.4-0.5s 先冻结（f002-f005 变化 ≤0.40%）再跳变；f006（0.5s，15.78%）是淡入淡出中间态（“健康趋势”标题残影 + “设置”标题 + 设置行半透明叠在趋势页上）；2.8s 两段式（f029 14.11% → f030 0.00% 整帧冻结 → f031 8.90% + f032 6.32%），训练与饮食页带真数据（今日上肢推拉 57分钟 11月25日等），旧管家页从中透出；进后端设置页 5.3-5.8s 多段变化，最大 f056（5.5s，11.82%）；键盘（搜狗）6.4s 开始动，8.8s 才完全静止，约 2.4s 分阶段长出（f072 7.1s 约 1.5 行 → f080 7.9s 3 行 → f088 8.7s 全键盘），上方 Form 随键盘逐步收缩。订正：开头 0.0-0.4s 不是残影静止，是切换前旧页本身干净；重叠残影在 f006。
- 根因（a）切页：SkipUI 1.66.3 TabView 用 navigation3 NavDisplay + defaultTransitionSpec（fade+scale）；切走的 tab 离开组合，切回整页重组；新页有 alpha 门（hasComposed ? 1.0 : 0.0）。冻结 = 首次组合成本；残影 = 淡入淡出中间态；两段式 = 数据重页分帧组合。
- 根因（b）键盘：后端设置 Form 聚焦时什么都不跑（无 onChange(of: focus)、无 task、无网络），ChatScreen 输入框在构建 34（R7）已抽成 ChatComposer；逐帧重组是框架侧（adjustResize 每帧 resize + TabView 每帧从 windowKeyboardInsets 重算 bottomPadding），改 manifest 是全应用级高风险，没动。2.4 秒主因在搜狗：模拟器 Gboard 对照约 0.5s 见键盘、约 1.0s 全开（冷启动 + 连拍开销；构建 32 暖启动曾测 0.18s），搜狗分阶段长出是输入法自己的冷启动 + 布局 + 动画；Form 只是跟着键盘收缩。键盘本次没改代码。
- 改动（只改 Swift 侧，ContentView.swift；改前备份 Mac /tmp/ContentView.swift.bak.lag20261202）：TabView 后加 `#if SKIP` 包裹的 `.tabViewTransitions { _ in NavDisplayTransitionOptions(NavDisplayTransitionOptions.TransitionPreset.none) }`——零时长淡入淡出（tween(0)），等于瞬时切换，与 iOS 一致；只影响 TabView 的 NavDisplay，NavigationStack push/pop 不受影响。修掉残影、过渡中途卡顿、双页同时渲染成本；修不掉首次组合本身的冻结。两个坑：tabViewTransitions 在 `#if SKIP` 块里（TabView.swift:1301-1310），调用必须包 `#if SKIP`；TransitionPreset.none 必须写全名（copy(transition:) 里写 .none 会被解析成 Optional.none，静默无效）。底部栏形状没动。转译核对：ContentView.kt:106 tabViewTransitions … TransitionPreset.none；Navigation.kt:1690 none → fadeIn(tween(0)) + fadeOut(tween(0))。
- APK（构建 41，2026-12-02 14:28）：124,304,620 字节，SHA-256 d3b423a2ad6dcb88e30a44992b6e2f5ff0cad68bfc872141c666564a9f2540b8，桌面 天天健康-1.0.2-98-移植版-20261201-卡顿修复.apk（SHA 已复核一致）。BUILD SUCCESSFUL in 1m 16s，gradle exit 0，一次成功；预检 swift build 无 Swift 类型错误（只有 actool SVG + CodeSign 旧噪音）。构建 40 的号没占。
- 模拟器验证（AVD dayday-36，14:30-14:40，verify41.sh + verify41b.sh）：安装 -r 成功（versionCode=98，机上复核 SHA 一致；第一次脚本 SHA 打印为空是引用写法问题，直接重查确认）；切页连拍 12 帧：第 1 帧旧管家页，第 2 帧起新趋势页完全不透明、无残影（构建 34 连拍第 2-4 帧还是过渡中间态），第 3-12 帧稳定，唯一中途变化是图表柱子第 2→3 帧出现（数据加载）；切页 gfxinfo（8 次切换）：332 帧，NEW janky 68.98% / OLD 94.28%，p50 46ms，p90 93ms，p99 350ms，26 次错过 vsync，107 次慢 UI——对照构建 34（314 帧，47%，p50 46ms，p90 69ms，p99 133ms）模拟器上帧率百分位没有改善（swiftshader 主导；瞬时切换把首次组合成本集中到单帧），定论需真机；键盘（Gboard）：点地址栏后约 0.5s 见键盘、约 1.0s 全开，14 帧连拍 1-2 帧无键盘、3 帧滑入中、5 帧全开，5 帧后 md5 来回跳是光标闪烁；第一次键盘尝试失败（TAP_FAIL——模拟器未登录，设置行是“配置后端”不是“后端已保存”），重跑 verify41b 成功；logcat 无 IllegalFormatConversionException / UByte / ErrorException / FATAL（0 次）。
- 限定：真机体感与帧率、搜狗 2.4s 是否仍在、切 Gboard 是否变快，都未验证；未装真机、未传网盘。
- 下一步：小米重连 Mac 后装构建 41，照视频同样操作重录一段（切页看残影/冻结、弹键盘搜狗计时 + 切 Gboard 对照）；构建 40（底部栏纯白 + 抽屉搜索框）仍等用户定夺。
- 教训：md5 连拍列表是字典序，解读前按数字帧号重排；预检 swift build 的失败先看是不是 Swift 类型错误（actool SVG + CodeSign 是旧噪音）；adb shell sha256sum 在脚本里打印为空时直接重查；模拟器未登录时设置行是“配置后端”，按 dump 实际文案点。


## 构建 42：键盘改 adjustPan（2026-12-03）

- 背景：用户 2026-12-02 14:56 纠正——键盘慢就是 app 的问题（同一搜狗在别的 app 秒开），之前“主要在搜狗”的结论作废。根因：manifest `windowSoftInputMode="adjustResize"`，键盘动画逐帧改窗口尺寸、整页每帧重排；源码里无 KeyboardInsets/bottomPadding 代码。修法：改成 adjustPan（键盘盖住内容、不改窗口尺寸）。报告：本地 ~/workspace/daydayhealth-handover/lag-video-20261202/视频卡顿-20261202.md（末尾“构建 42”一节）；脚本本地 lag-video-20261202/build42.sh。
- 改动（只改 manifest 一处；改前备份 Mac /tmp/AndroidManifest.xml.bak.kb20261202）：`Android/app/src/main/AndroidManifest.xml:40` `adjustResize` → `adjustPan`，其余不动。已确认该文件是工程源码（非生成产物；构建产物是 intermediates 里的 merged/packaged manifest，由它生成）。合入后复核：merged manifest 与 packaged manifest 均为 `windowSoftInputMode="adjustPan"`。
- APK（构建 42，2026-12-03 11:37）：114,222,427 字节，SHA-256 92db64eef5a97eee5939799b0209f3315023476d926386c356d7d56c47e0e05f，桌面 天天健康-1.0.2-98-移植版-20261203-键盘修复.apk（SHA 已复核一致）。BUILD SUCCESSFUL in 7m 23s，gradle exit 0（第 11 次尝试才成功，见下）。包比构建 41 小约 10MB（全量干净构建，dex/资源重新打包；内容一致，4610→待核对）。
- 构建环境连环故障（2026-12-03 08:40-11:37，磁盘读故障是主因，见下）：(1) `gradle --stop` 挂 12 分钟+（无 daemon 在跑）；daemon 注册表 `daemon/9.4.1` 69 个 stale 文件、daemon 在 `PersistentDaemonRegistry.remove` 崩溃——删注册表，改 `--no-daemon`。(2) Gradle 读 `lib/*.properties` 挂死（jstack 卡在 `Properties.load` → `GUtil.loadProperties` → `DefaultModuleRegistry`）：199 个里 189 个读不出（`cat` 155 字节文件 5:46 后报 `Operation canceled`；只有 com.apple.provenance 一个 xattr，非 iCloud；磁盘本地 APFS，17Gi 空闲）——从官网重下 gradle-9.4.1-bin.zip（SHA-256 2ab2958f… 已核对），删旧文件再拷 199 个新的（直接 cp 覆盖会按个挂死，必须先 rm 再 cp）。(3) 又卡在 `lib/plugins/*.properties`（123 个，第一次只拷了 lib/，漏了 plugins/ 和 lib/agents/ 的 1 个）——全删后按三目录重拷，323 个全齐。(4) 工程文件也读不出：`Package.swift`、`Package.resolved`、`Android/gradle.properties` 均挂——Package.swift 与 Package.resolved 用 Mac `/tmp/p0-20261129/` 的 P0 备份恢复（内容与 P0 报告一致：skip 1.9.20、skip-ui 1.66.3 等；Package.swift 再把 `from: "1.9.20"` 改成 `exact: "1.9.20"` 加注释，mv 原文件报 `Operation canceled` 故用 cp 覆盖，旧文件字节已丢、内容由备份+钉版本还原）；gradle.properties 移走（内容后从交付包 zip 里找回：`org.gradle.jvmargs=-Xmx4g` / `android.useAndroidX=true` / `kotlin.code.style=official`，78 字节，已原样写回）。(5) native `.dylib.lock` 读不出（Gradle 卡在 `NativeLibraryLocator.find`）+ caches 里 9/12 采样小文件读不出——删 `gradle-home/caches/`（3.2G）与 `native/`（依赖重下，192M→937M→1.3G）。(6) SwiftPM 卡在 checkouts 的 `git status`（skip-ui 的 GeometryReaderState.kt 等文件读挂）与 repositories 镜像的 HEAD 文件读挂——删 `.build/` 全部（只留 repositories），再删 repositories，SwiftPM 从 GitHub 全量重拉 6 个仓库重建 checkouts。(7) 干净构建暴露两个 latent 问题（增量构建一直掩盖）：actool 报 38 个 SVG 符号“missing a baseline guide for Baseline-S”（AndroidSymbols.xcassets 的第三方 SVG 被剥掉了 guide 元数据；构建 26-41 的日志里同样有这 38 条 error，但因 .build/ 里已有编译产物而被容忍）；`HealthDashboard.swift:1358/1363` 的 `.symbolSize(markerSize)` 在 Chart 视图作用域里找不到 `markerSize`（应在 `plotData.markerSize`，R3 缓存重构留下的 latent 编译错误；iOS 分支，Android 转译走 `#if SKIP` 不受影响）。swift build 因此失败，但 `skip plugin --prebuild` 仍 exit 0（转译不依赖 Swift 全量类型检查）。 workaround：把 AndroidSymbols.xcassets 临时移走跑一次手动 prebuild 生成 settings.gradle.kts + 58 个转译 Kotlin 文件，再移回；Gradle 随后走正常流程（prebuild 的 swift build 失败被容忍，同构建 41）。(8) SDK 元数据读挂：`platforms/android-36/package.xml` 与 `build-tools/36.0.0/package.xml` 读不出（AGP 报 `SAXParseException: Premature end of file`）——platforms 的用 Homebrew SDK 同名文件替换（同为 api-level 36 / revision 2）；build-tools 的删掉后用 sdkmanager 重装（exit 0，1641 字节新文件）。(9) `platforms/android-36/optional/optional.json` 读挂（AGP 卡在 `PlatformTarget.getLibsFromJson`）——用 Homebrew SDK 同名文件替换（同为 588 字节）。(10) 干净构建 daemon 默认 512M 堆 GC thrash 被杀（`DaemonStoppedException: GC thrashing`）——因 gradle.properties 被移走丢了 `-Xmx4g`；写回 78 字节原内容后 daemon 堆为 -Xmx4g，构建通过。
- 磁盘读故障定性（待用户处理，非构建问题）：多文件读挂起数分钟后报 `Operation canceled`（ECANCELED），open/metadata 正常，只有 data 读挂；受影响的是散布各处的小文件（Gradle .properties、.lock、Package.swift、gradle.properties、git HEAD、SDK package.xml/optional.json），大文件（jar、dylib、.swift 源码、SVG 全量）多半能读；新写入的文件都能读。`diskutil verifyVolume /`（live 模式 fsck_apfs）exit 0，卷结构正常（含 extent tree），SMART Verified，磁盘 97% 满（17.7Gi 空闲）。未定位到根因（非 APFS 结构损坏；疑似 SSD 坏块或存储驱动层问题）。本次修法全是“删 stale、换新件”：凡是重建/重下的都能读。建议用户：跑一次磁盘急救 / 重启 Mac 观察是否复发；06 数据与源码本身未动（只删了可再生的构建产物与缓存）。
- 模拟器验证（AVD dayday-36，2026-12-03 11:40-11:53，脚本本地 lag-video-20261202/verify42.sh、verify42b.sh、verify42c.sh、verify42d.sh，证据 verify42/、verify42b/、verify42c/、verify42d/、verify42e/）：安装 -r 成功（versionCode=98，机上复核 SHA 与构建产物一致）；键盘（Gboard）后端地址第 1 帧（~0.3s）无键盘、第 3 帧（~0.8s）全开，聊天输入第 2 帧（~0.5s）无键盘、第 4 帧（~1.0s）全开——与构建 41（~1.0s）相当，模拟器上没有测得更快，不能证明真机搜狗 2.4s 已修好，最终验证必须在真机搜狗上做；页面不重排（adjustPan 行为已确认，键盘盖住下半页，聚焦框始终在键盘上方）；逐页输入框全部通过——聊天输入、后端地址（输入 1 正常）、后端账号（Form 滚到可见）、后端密码（Form 滚到可见）、抽屉搜索框（输入 1 正常），键盘已打开时直接点被盖住的下行字段是点不到的（属 adjustPan 固有行为，先收键盘再点即可）；记录一餐未验证（模拟器未登录，无记录入口，需真机）；切页瞬时切换无退化（第 1 帧旧页、第 2 帧 tab 指示已切内容仍是旧页、第 3 帧新趋势页完全不透明无残影、第 5 帧数据加载完成）；logcat 检索 IllegalFormatConversionException / UByte / ErrorException / FATAL 为 0。限定：模拟器是 Gboard 不是搜狗。未装真机、未传网盘。
- 下一步：模拟器验证通过后报用户，等用户定真机安装与搜狗验证；构建 40（底部栏纯白 + 抽屉搜索框）仍等用户定夺；构建 38 恢复测试与构建 39 界面验证仍排队等小米重连。

## Build 43 — bordered buttons + settings icons (2026-12-03)
- BUILD SUCCESSFUL in 1m 6s, gradle exit 0 (12:56:34). APK 120,836,747 bytes,
  SHA-256 ea68ca7a361c95e12b6d76d15bf657b69add68fc8d4a793b23064db9b00513c3.
  Desktop: 天天健康-1.0.2-98-移植版-20261203-边框图标.apk.
- Changes: DayDayBorderedButtonModifier + dayDayBorderedButton() (DesignSystem);
  icons bell/clock/gear added to AndroidSymbols.xcassets (41 symbolsets, 83
  entries in APK); borders on 14 buttons + backend row; icons on 6 settings
  rows + picker segments + 2 section headers (see fix_ui43.py).
- Build saga: first attempt produced a STALE APK (pre-build swift build failed
  at actool on the SVGs missing-baseline-guide noise; gradle went UP-TO-DATE
  on stale Kotlin and "succeeded" — always verify APK SHA/mtime). Manual
  prebuild then exposed 2 latent Swift errors now fixed: HealthDashboard
  .symbolSize(markerSize) -> plotData.markerSize (:1358/:1363, iOS branch) and
  the if-let definite-assignment in MetricChart body -> flatMap ?? (:1238).
  ALSO FOUND: build 42s APK has ZERO AndroidSymbols (the xcassets-absent
  manual prebuild wrote the resource mirror without them and it was never
  regenerated) — build 42 shipped without icons; fixed in 43 by deleting the
  transpile sourcehash, full prebuild, and hand-copying AndroidSymbols into
  the generated assets mirror before gradle.

## Build 44 — settings row borders (2026-12-03)
- BUILD SUCCESSFUL in 1m 16s, gradle exit 0 (16:14:00). APK 120,838,035 bytes,
  SHA-256 c028f13103c67d0e107504ed1793a695d828db88d3ed2d5d596b9310bffedece.
  Desktop: 天天健康-1.0.2-98-移植版-20261203-设置行边框.apk.
- Changes: DayDayBorderedRowModifier + dayDayRowBorder() (DesignSystem.swift,
  listRowBackground form, RoundedRectangle radius 8, 1px case-B accent);
  .dayDayRowBorder() on 7 main-page sections in SettingsScreen.swift (6
  circled rows + notifications section); build-43 pill borders removed from
  the backend label and 3 main-page row buttons (sub-page buttons keep
  theirs). Daily-notifications toggle stays inside the border. See
  fix_ui44.py. NOTE: the 健康读取权限 section never transpiles (Skip drops
  the #if !targetEnvironment(macCatalyst) block), so that row is absent on
  Android entirely -- build 43s icon/border there was dead code.
- Build saga (3 gradle attempts): (1) build44: gradle died at startup,
  "Invalid or corrupt jarfile gradle-gradle-cli-main-9.4.1.jar" -- FALSE
  ALARM: the distribution is byte-identical to the fresh official zip
  (SHA 2ab2958f..., diff -rq 0; jar reads fine now, unzip -t OK). It was a
  transient disk-read failure at JVM start. (2) build44b: daemon worker
  wedged 15+ min in FileInputStream.readBytes inside
  SkipGradlePluginsKt.loadSkipEnv reading Skip.env (936 bytes) -- same
  disk-read-hang signature as build 43s 189 unreadable lib/*.properties;
  jstack + lsof proved the exact file; killed client 69174 + daemon 69187,
  Skip.env reads fine afterwards (copy saved in handover evidence/).
  (3) build44c: gradle exit 0 BUT the APK had ZERO AndroidSymbols --
  prebuild44s transpile rewrote the skipstone image AndroidSymbols.xcassets
  as 41 EMPTY directories (0 files; the .ui44-hold copy is the same husk);
  the prebuild "41 entries" check counted dir names, not files. Fixed in
  build44d: rm the empty shells, cp -R the real xcassets from Sources
  (83 files) into the image, deleted the stale merged-assets outputs, and
  re-ran gradle -- APK restored to 83 AndroidSymbols entries.
- Disk: 43 Gi free at 16:0x (not a capacity problem); read failures persist
  (Skip.env hang, gradle jar misread). Lesson: count FILES recursively
  (expect 83) when verifying the image, never directory entries; and
  verify APK AndroidSymbols count (expect 83) before calling any build done.
