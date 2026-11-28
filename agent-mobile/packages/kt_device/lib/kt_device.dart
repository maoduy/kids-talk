/// Phone features the agent needs, through the "kidstalk/device" channel (Kotlin / Swift in this package).
/// Registered in every Flutter engine, so the Android background service can use it too.
library;

import 'package:flutter/services.dart';

class KtDevice {
  static const _ch = MethodChannel('kidstalk/device');

  static Future<T?> _call<T>(String m, [Map<String, dynamic>? a]) async {
    try {
      return await _ch.invokeMethod<T>(m, a);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Android: device admin with "force lock" is on.
  static Future<bool> adminActive() async => await _call<bool>('adminActive') ?? false;
  static Future<void> requestAdmin() => _call('requestAdmin');
  static Future<bool> lockNow() async => await _call<bool>('lockNow') ?? false;

  /// Android: "Usage access" (screen time, app in front).
  static Future<bool> usageAccess() async => await _call<bool>('usageAccess') ?? false;
  static Future<void> openUsageAccess() => _call('openUsageAccess');
  static Future<void> openAppSettings() => _call('openAppSettings');

  /// {access, front: {pkg, app}?, today: [{app, sec}], total, recent: [{at, app, title}]}
  static Future<Map<String, dynamic>> usage() async =>
      Map<String, dynamic>.from(await _call<Map>('usage') ?? const {'access': false});

  /// {on: screen interactive, locked: keyguard showing}
  static Future<Map<String, dynamic>> screen() async =>
      Map<String, dynamic>.from(await _call<Map>('screen') ?? const {'on': true, 'locked': false});

  static Future<Map<String, dynamic>> battery() async => Map<String, dynamic>.from(await _call<Map>('battery') ?? const {});

  /// Media volume 0..1 (Android).
  static Future<double?> volume() async => ((await _call<Map>('volume'))?['music'] as num?)?.toDouble();
  static Future<void> setVolume(double v) => _call('setVolume', {'v': v});

  /// Android: take transient audio focus (other apps pause) / give it back.
  static Future<void> focus(bool on) => _call('focus', {'on': on});

  /// iOS: ask for notifications and register for Apple push. {token, sandbox} or {error}; null on Android.
  static Future<Map<String, dynamic>?> registerPush() async {
    final r = await _call<Map>('registerPush');
    return r == null ? null : Map<String, dynamic>.from(r);
  }
}
