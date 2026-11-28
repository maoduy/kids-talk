import Flutter
import UIKit
import UserNotifications

/// iPhone side of "kidstalk/device". iOS gives an app no way to lock the phone or read which app is open
/// (that needs Screen Time / Family Controls, a separate Apple entitlement), so most calls answer "not here".
/// What it does: register for Apple push (the relay wakes the app with it) and report the battery.
public class KtDevicePlugin: NSObject, FlutterPlugin {
  private var pending: [FlutterResult] = []

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "kidstalk/device", binaryMessenger: registrar.messenger())
    let instance = KtDevicePlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addApplicationDelegate(instance)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "platform":
      result("ios")
    case "registerPush":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge, .timeSensitive]) { _, _ in
        DispatchQueue.main.async {
          self.pending.append(result)
          UIApplication.shared.registerForRemoteNotifications()
        }
      }
    case "battery":
      UIDevice.current.isBatteryMonitoringEnabled = true
      let s = UIDevice.current.batteryState
      result(["level": Int(max(0, UIDevice.current.batteryLevel) * 100), "charging": s == .charging || s == .full])
    case "screen":
      let active = UIApplication.shared.applicationState == .active
      result(["on": active, "locked": !UIApplication.shared.isProtectedDataAvailable])
    case "adminActive", "usageAccess", "lockNow":
      result(false)
    case "focus", "setVolume", "requestAdmin", "openUsageAccess":
      result(true)
    case "openAppSettings":
      if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
      result(true)
    case "usage":
      result(["access": false])
    case "volume":
      result(["music": 1.0])
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func finish(_ v: Any?) {
    let rs = pending
    pending = []
    rs.forEach { $0(v) }
  }

  public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    #if DEBUG
    let sandbox = true
    #else
    let sandbox = false
    #endif
    finish(["token": deviceToken.map { String(format: "%02x", $0) }.joined(), "sandbox": sandbox])
  }

  public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    finish(["error": error.localizedDescription])
  }
}
