// Parent mode in the background (Android foreground service): WebSocket (or long-poll), and when something
// from a child changes, fetch it and show a notification (decrypted here, so it shows the real text), or
// ring when a child calls. The screen gets a "wake" on the port "kt_ui" to refresh at once.
// iPhone: no background service; the relay sends Apple push (alert / VoIP) and the screen polls while open.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:kt_device/kt_device.dart';
import 'package:path_provider/path_provider.dart';

import '../config.dart';
import '../notify.dart';
import '../waiter.dart';
import 'api.dart';

class ParentWatch {
  ParentWatch(this.cfg) : api = ParentApi(cfg);
  final Config cfg;
  final ParentApi api;
  final notes = Notes();
  bool _stopped = false;
  late File _file;
  Map<String, dynamic> st = {};
  final _rang = <String>{};

  Future<void> start() async {
    _file = File('${(await getApplicationSupportDirectory()).path}/parent_watch.json');
    try {
      st = jsonDecode(await _file.readAsString()) as Map<String, dynamic>;
    } catch (_) {}
    await notes.init();
    unawaited(_loop());
  }

  void stop() {
    _stopped = true;
    _w?.stop();
  }

  // WebSocket, or long-poll where it does not work (see Waiter); a change fetches the news.
  Waiter? _w;
  Future<void> _loop() async {
    await _check();
    var checking = false, again = false;
    _w = Waiter(api.relay, '/api', waitS: 25, log: (m) => logd('parent $m'), onVer: (_) async {
      if (checking) {
        again = true;
        return;
      }
      checking = true;
      do {
        again = false;
        try {
          await _check();
        } catch (e) {
          logd('parent check failed: $e');
        }
      } while (again && !_stopped);
      checking = false;
    });
    await _w!.run();
  }

  Future<void> _check() async {
    IsolateNameServer.lookupPortByName(uiPort)?.send({'evt': 'wake'});
    final last = (st['last'] ?? 0) as int;
    final s = await api.state(since: last);
    final msgs = s['messages'] as List;
    final names = {for (final d in s['devices'] as List? ?? []) d['id']: d['name']};
    final front = Platform.isAndroid && await FlutterForegroundTask.isAppOnForeground;
    if (last > 0 && !front) {
      for (final m in msgs.length > 5 ? msgs.sublist(msgs.length - 5) : msgs) {
        if (parentLabel.containsKey(m['sender'])) continue;
        final name = names[m['device']] ?? 'Con';
        final img = m['file'] != null && m['file_kind'] == 'img';
        final title = m['sender'] == 'he'
            ? 'Máy của $name'
            : m['audio'] != null
            ? '$name trả lời 🎤'
            : m['file'] != null
            ? '$name gửi ${img ? 'ảnh 📷' : 'tệp 📎'}'
            : '$name nhắn';
        final empty = (m['body'] as String? ?? '').isEmpty;
        final body = m['audio'] != null && empty
            ? 'Tin nhắn thoại, mở để nghe'
            : m['file'] != null && empty
            ? (img ? 'Mở để xem ảnh' : '${m['file_name'] ?? 'Tệp'}, mở để xem')
            : m['body'] as String;
        await notes.note(1000 + (m['id'] as int) % 50000, title, body);
      }
    }
    if (msgs.isNotEmpty) st['last'] = msgs.last['id'];
    await _file.writeAsString(jsonEncode(st));
    // A child calling: ring (full screen over the lock screen) and open the call screen.
    for (final c in s['calls'] as List? ?? []) {
      if (c['dir'] == 'up' && c['state'] == 'ringing' && _rang.add(c['id'])) {
        final name = names[c['device']] ?? 'Con';
        await notes.ringing(c['id'], name);
        FlutterForegroundTask.wakeUpScreen();
        FlutterForegroundTask.launchApp('/');
        IsolateNameServer.lookupPortByName(uiPort)?.send({'evt': 'call', 'call': c});
      }
    }
    final ringing = (s['calls'] as List? ?? []).any((c) => c['dir'] == 'up' && c['state'] == 'ringing');
    if (!ringing) await notes.cancel(callNoteId);
  }
}

/// iPhone (parent mode): Apple push tokens to the relay, so a child's message or call reaches a closed app.
Future<void> registerParentPush(Config cfg) async {
  try {
    final r = await KtDevice.registerPush();
    final voip = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
    final body = <String, dynamic>{'sandbox': r?['sandbox'] == true};
    if (r?['token'] != null) body['alert'] = r!['token'];
    if (voip is String && voip.isNotEmpty) body['voip'] = voip;
    await ParentApi(cfg).relay.post('/api/push/apns', body);
  } catch (e) {
    logd('parent push register failed: $e');
  }
}
