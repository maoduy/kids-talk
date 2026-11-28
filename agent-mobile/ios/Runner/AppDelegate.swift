import CallKit
import Flutter
import PushKit
import UIKit
import flutter_callkit_incoming

/// iPhone: the relay wakes the app with a VoIP push when Bố or Mẹ calls (worker/src/index.ts pushPhone).
/// Apple requires every VoIP push to show a CallKit call at once, even with the app closed, so it is done here
/// in Swift; the Flutter side (lib/main.dart) answers the WebRTC call when the child taps Nghe.
@main
@objc class AppDelegate: FlutterAppDelegate, PKPushRegistryDelegate {
  private var voip: PKPushRegistry?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Plugins are registered here (no UIScene): a VoIP push can launch the app in the background, and the
    // CallKit plugin must exist before the push is handled.
    GeneratedPluginRegistrant.register(with: self)
    let r = PKPushRegistry(queue: DispatchQueue.main)
    r.delegate = self
    r.desiredPushTypes = [.voIP]
    voip = r
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
    let token = credentials.token.map { String(format: "%02x", $0) }.joined()
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(token)
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP("")
  }

  /// Payload from the relay: {id, caller: "bo"|"me", name: "Bố"|"Mẹ", auto: 0|1}.
  func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                    for type: PKPushType, completion: @escaping () -> Void) {
    guard type == .voIP else { return completion() }
    let p = payload.dictionaryPayload
    let callId = p["id"] as? String ?? UUID().uuidString
    let name = p["name"] as? String ?? "Bố mẹ"
    let data = flutter_callkit_incoming.Data(id: AppDelegate.callUuid(callId), nameCaller: name, handle: name, type: 0)
    data.appName = "Gọi điện - Nhắn tin con"
    data.duration = 58000
    data.extra = ["call": callId, "auto": p["auto"] as? Int ?? 0] as NSDictionary
    data.handleType = "generic"
    data.supportsVideo = false
    data.audioSessionMode = "voiceChat"
    data.maximumCallGroups = 1
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.showCallkitIncoming(data, fromPushKit: true) {
      completion()
    }
  }

  /// Same as callUuid() in lib/agent.dart: the relay id's UTF-8 bytes, zero-padded to 16, as a UUID.
  static func callUuid(_ id: String) -> String {
    var b = Array(id.utf8.prefix(16))
    while b.count < 16 { b.append(0) }
    let h = b.map { String(format: "%02x", $0) }.joined()
    func s(_ a: Int, _ z: Int) -> Substring { h[h.index(h.startIndex, offsetBy: a)..<h.index(h.startIndex, offsetBy: z)] }
    return "\(s(0, 8))-\(s(8, 12))-\(s(12, 16))-\(s(16, 20))-\(s(20, 32))".uppercased()
  }
}
