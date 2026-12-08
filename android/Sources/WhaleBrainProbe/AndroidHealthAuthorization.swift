#if SKIP
import Foundation
import SwiftUI

/// Health Connect authorization for the DayDayHealth settings and first launch.
///
/// The system permission sheet is only shown on cold start when the user has
/// not granted anything yet AND we have not asked recently. A denial is
/// remembered for 7 days (persisted `askedAtKey`); the user can always
/// re-authorize from Settings ("管理健康读取权限").
@MainActor
final class AndroidHealthAuthorization: ObservableObject {
  static let shared = AndroidHealthAuthorization()
  static let setupHealthKey = "wbAndroidHealthPermissionGranted"
  /// Epoch seconds of the last time the app actively prompted for permission.
  static let askedAtKey = "wbAndroidHealthAskedAt"
  /// Don't actively re-prompt within this interval after a denial (7 days).
  static let askAgainAfter: TimeInterval = 7.0 * 24.0 * 3600.0
  @Published private(set) var authorizing = false
  @Published private(set) var authorizationMessage: String?
  private var didAttemptInitialAuthorization = false

  func requestInitialAuthorization() async {
    guard !didAttemptInitialAuthorization else { return }
    didAttemptInitialAuthorization = true
    guard !UserDefaults.standard.bool(forKey: Self.setupHealthKey) else { return }
    // Already granted something (e.g. via the Health Connect app)? Don't prompt.
    if let granted = try? await AndroidHealthAccess.grantedPermissionCount(), granted > 0 {
      UserDefaults.standard.set(true, forKey: Self.setupHealthKey)
      return
    }
    // Asked recently and denied? Back off; re-ask only from an explicit entry point.
    let askedAt = UserDefaults.standard.double(forKey: Self.askedAtKey)
    if askedAt > 0 && Date().timeIntervalSince1970 - askedAt < Self.askAgainAfter { return }
    await refreshAuthorization()
  }

  func refreshAuthorization() async {
    guard !authorizing else { return }
    authorizing = true
    defer { authorizing = false }
    do {
      UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.askedAtKey)
      let count = try await AndroidHealthAccess.authorize()
      UserDefaults.standard.set(count > 0, forKey: Self.setupHealthKey)
      authorizationMessage = count > 0
        ? "已允许读取 Health Connect 健康数据。"
        : "未获得 Health Connect 读取权限。"
    } catch {
      authorizationMessage = "无法访问 Health Connect：\(error.localizedDescription)"
    }
  }
}
#endif
