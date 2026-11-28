// Notifications on the child's phone: a parent's message (with quick answers), task reminders, notes, and on
// Android the incoming call (full screen over the lock screen, ringing until answered).
// A button pressed on a notification goes to the agent through the port "kt_agent"; if the agent is not
// running in this process yet, it waits in pending_actions.json and the agent picks it up when it starts.
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';

const agentPort = 'kt_agent';
const uiPort = 'kt_ui';
const quick = {'ok': 'Dạ, con nghe rồi ạ', 'later': 'Con xin 5 phút nữa ạ'};

const _catMsg = 'kt_msg';
const _catRepeat = 'kt_repeat';
const callNoteId = 9001;
const lockNoteId = 9002;

/// Send to the agent (any isolate of this process). False if it is not running.
bool toAgent(Map<String, dynamic> m) {
  final p = IsolateNameServer.lookupPortByName(agentPort);
  p?.send(m);
  return p != null;
}

Future<File> pendingFile() async => File('${(await getApplicationSupportDirectory()).path}/pending_actions.json');

@pragma('vm:entry-point')
void onNotificationAction(NotificationResponse r) async {
  final m = {'cmd': 'notif', 'action': r.actionId ?? 'open', 'payload': r.payload ?? ''};
  if (toAgent(m)) return;
  final f = await pendingFile();
  List list = [];
  try {
    list = jsonDecode(await f.readAsString()) as List;
  } catch (_) {}
  list.add(m);
  await f.writeAsString(jsonEncode(list));
}

/// One per isolate: on iOS the screen and the agent share an isolate, and the screen's tap handler must win.
class Notes {
  factory Notes() => _one;
  Notes._();
  static final _one = Notes._();
  final _n = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  Future<void> init({DidReceiveNotificationResponseCallback? onTap}) async {
    if (_ready) return;
    _ready = true;
    await _n.initialize(
      settings: InitializationSettings(
        android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestSoundPermission: false,
          requestBadgePermission: false,
          notificationCategories: [
            DarwinNotificationCategory(
              _catMsg,
              actions: [
                DarwinNotificationAction.plain('ok', quick['ok']!),
                DarwinNotificationAction.plain('later', quick['later']!),
                DarwinNotificationAction.plain('open', 'Mở trả lời', options: {DarwinNotificationActionOption.foreground}),
              ],
            ),
            DarwinNotificationCategory(
              _catRepeat,
              actions: [
                DarwinNotificationAction.plain('stop', '⏸ Dừng phát'),
                DarwinNotificationAction.plain('ok', quick['ok']!),
              ],
            ),
          ],
        ),
      ),
      onDidReceiveNotificationResponse: onTap ?? onNotificationAction,
      onDidReceiveBackgroundNotificationResponse: onNotificationAction,
    );
  }

  Future<void> requestPermission() async {
    await _n.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
    await _n.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(
      alert: true,
      sound: true,
      badge: true,
    );
  }

  Future<void> requestFullScreen() async =>
      _n.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestFullScreenIntentPermission();

  /// A parent's message. Buttons answer at once; with `repeat` the first button stops the repeating.
  Future<void> message(int id, String title, String body, {bool repeat = false, bool silent = false}) async {
    await init();
    final acts = repeat
        ? const [
            AndroidNotificationAction('stop', '⏸ Dừng phát'),
            AndroidNotificationAction('ok', 'Dạ, con nghe rồi'),
            AndroidNotificationAction('open', 'Mở trả lời', showsUserInterface: true),
          ]
        : const [
            AndroidNotificationAction('ok', 'Dạ, con nghe rồi'),
            AndroidNotificationAction('later', 'Xin 5 phút'),
            AndroidNotificationAction('open', 'Mở trả lời', showsUserInterface: true),
          ];
    await _n.show(
      id: id % 100000,
      title: title,
      body: body,
      payload: '$id',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'msg',
          'Tin nhắn của bố mẹ',
          channelDescription: 'Tin bố mẹ gửi (đã được đọc to bằng giọng nói)',
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.message,
          playSound: false, // the agent plays the chime and reads it
          actions: acts,
          styleInformation: BigTextStyleInformation(body),
        ),
        iOS: DarwinNotificationDetails(
          categoryIdentifier: repeat ? _catRepeat : _catMsg,
          presentSound: !silent,
          interruptionLevel: InterruptionLevel.timeSensitive,
        ),
      ),
    );
  }

  Future<void> note(int id, String title, String body) async {
    await init();
    await _n.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'note',
          'Nhắc việc và thông báo',
          importance: Importance.high,
          priority: Priority.high,
          playSound: false,
        ),
        iOS: DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
      ),
    );
  }

  /// Android: incoming call over the lock screen, ringing (FLAG_INSISTENT) until cancelled.
  Future<void> ringing(String callId, String name) async {
    await init();
    await _n.show(
      id: callNoteId,
      title: '📞 $name đang gọi',
      body: 'Bấm để nghe máy',
      payload: 'call:$callId',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'call',
          'Cuộc gọi của bố mẹ',
          channelDescription: 'Đổ chuông khi bố hoặc mẹ gọi',
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.call,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: false,
          sound: const UriAndroidNotificationSound('content://settings/system/ringtone'),
          audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
          additionalFlags: Int32List.fromList([4]), // FLAG_INSISTENT: repeat the sound
          timeoutAfter: 60000,
          actions: const [
            AndroidNotificationAction('answer', '📞 Nghe', showsUserInterface: true),
            AndroidNotificationAction('decline', 'Từ chối'),
          ],
        ),
      ),
    );
  }

  Future<void> cancel(int id) async {
    await init();
    await _n.cancel(id: id);
  }

  /// The notification that launched the app (a tap while it was closed), if any.
  Future<NotificationResponse?> launchedBy() async {
    await init();
    final d = await _n.getNotificationAppLaunchDetails();
    return (d?.didNotificationLaunchApp ?? false) ? d!.notificationResponse : null;
  }
}

void logd(Object o) {
  if (kDebugMode) debugPrint('[kids-talk] $o');
}
