# 天天健康 1.0.2 安卓移植

基线为 [GitHub v1.0.2](https://github.com/812147495lz-max/daydayhealth/releases/tag/v1.0.2)，提交 `b2256b3f8387382fe3e34a4692decbe5e31a6862`，构建号 98，应用 ID `org.daydayhealth.app`。

移植工程由相邻目录的 `原版移植/stage.py` 从 `DayDayHealth/iOS/DayDayHealth` 生成。已比对发布提交中的 35 个 Swift 源文件，并验证图标、JSON 资源、训练同步、健康趋势图、聊天和备份页面的源文件。安卓入口接入之前实现的 Health Connect、Keystore 和通知适配。

安卓版暂时固定使用原版浅色配色。首页保留原字号、字重和圆角字体设计，等宽数字在 Android 上用 Compose 字体功能实现。训练同步仍读取自建后端，已适配日期解析和游标错误捕获。辅助功能采用 Android Compose 语义。

SkipUI 类型信息为空的原因是 SwiftPM 本地依赖缓存带有 macOS 隐藏标记。用 `原版移植/skip-build-tool.sh` 启动 Skip 后，五个依赖均生成类型信息，SkipUI 生成并成功加载约 2.6 MB 的类型文件。此构建脚本只处理指定缓存内的 Skip 依赖。

备份适配保留原版二进制 plist 结构、服务器接口、校验及恢复前备份流程。已在 JVM 上编译实际 Kotlin 适配和 SkipLib，通过测试夹具验证 Swift Foundation 与 Kotlin 双向读写，覆盖备份文件、队列及六种设置值。食物营养库用 ICU 做中文分词和繁简转换，保留原有排序规则。分词、规范化和本地化重量输入已通过 JVM 测试，完整搜索结果仍待安卓实机核对。

包装营养表、训练页和聊天的相册入口已接入 Android 系统照片选择器，营养表文件入口使用 Android 文档选择器，保留原标签、图标及六张上限。图片转 JPEG 的 Kotlin 适配已通过 Android API 36 和 AndroidX Activity 的单独编译，系统选择器和数值输入仍待真机验收。

重新生成的项目源文件一致，Swift 语法检查通过。Skip 已转译包装营养表，当前首个报错推进到 `APIClient.swift`，涉及 HTTPS 地址校验、函数内类型声明和错误捕获。构建日志在 `../.swift-compatibility-check/daydayhealth-102-photo-build.log`。

Android SDK API 36、Build Tools 36.0.0 和 Gradle 9.0.0 已安装到 `../.swift-compatibility-check/android-toolchain` 并校验。打包命令是 `gradle -p Android :app:assembleDebug`，需要将构建缓存中的 SDK 路径设为 `ANDROID_HOME`，并将 Skip 1.9.20 加到 `PATH`。队列返回类型及载荷已声明为 `Sendable`，原 `HealthMetricsSync.swift:721` 报错未再出现。为 `AppBackup.swift` 的原子写入、请求缓存策略和日期样式补齐类型后，单独构建确认 Skip 成功生成 `AppBackup.kt`。该次转译随后报出 `HealthTrendRepository.swift` 的兼容问题，日志在 `../.swift-compatibility-check/daydayhealth-102-backup-types-transpile.log`。Gradle 整包构建还报出 `HealthNotificationDelegate.swift` 的 Swift 6 回调并发错误，日志在 `../.swift-compatibility-check/daydayhealth-102-assemble-backup-types.log`。尚未生成可安装 APK。

训练增量暂沿用 OpenGym 数据，由自建后端的 `/api/v1/workouts/sync` 提供游标增量接口。

Health Connect 已接入首次授权和设置入口。v1.0.2 的 Apple HealthKit 归档与临床记录、医疗文件、眼镜处方、用药的授权属于 Apple 平台实现。安卓版的健康归档上传仍需适配，五品牌国行机型的数据来源仍需真机验证。

已补入 Health Connect 营养记录的热量、蛋白质、脂肪和碳水读取，继续与本机饮食的日汇总合并。健康趋势仓库已生成 Kotlin，随后报出任务页 `TasksScreen.swift:83` 的日期格式错误。日志在 `../.swift-compatibility-check/daydayhealth-102-nutrition-trends.log`。独立饮食明细以及血压等特殊健康查询仍待适配。整体工作量、接口盘点和验证顺序见《安卓移植清单与方案》。
