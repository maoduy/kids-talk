// The agent on the child's phone: the same job as agent/kids_talk_agent.py on the computers.
// - long-poll /agent/wait + /agent/sync: messages, tasks, lock, calls, commands, status
// - a parent's message: notification with quick answers, chime + read aloud (or the voice clip);
//   "repeat" plays it every 10 s for up to 1 h until the child stops it or answers
// - task reminders at the due time; hard lock (Android: device admin lockNow) until the parents unlock
//   or `until` passes, also offline; screen time from Android's usage stats
// Android: runs in the foreground service (task isolate), so it works with the app closed.
// iOS: runs with the app; the relay wakes the app with Apple push (alert for messages, VoIP for calls).
// The screen talks to it through the isolate port "kt_agent" and gets its state on "kt_ui".
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:kt_device/kt_device.dart';
import 'package:path_provider/path_provider.dart';

import 'config.dart';
import 'e2e.dart';
import 'files.dart';
import 'notify.dart';
import 'relay.dart';
import 'sched.dart';
import 'sound.dart';
import 'waiter.dart';

const parentName = {'bo': 'Bố', 'me': 'Mẹ'};
const unsealed = '🔓 Tin không mã hoá hoặc không đọc được: đã bỏ qua';
const syncEvery = Duration(seconds: 1800); // safety sync: changes arrive at once; a parent looking asks for a fresh status (relay: sreq)
const waitS = 25;
const repeatGap = Duration(seconds: 10);
const repeatMax = Duration(hours: 1);

int nowMs() => DateTime.now().millisecondsSinceEpoch;
String cid() => b64u(List.generate(9, (_) => Random.secure().nextInt(256)));

class _Say {
  _Say(this.kind, this.text, {this.id, this.audio, this.file, this.fileName, this.repeat = false, this.sender = 'bo'});
  final String kind; // msg | quiet | remind
  final String text;
  final int? id;
  final String? audio;
  final String? file; // img | file: a photo or a file from a parent
  final String? fileName;
  final bool repeat;
  final String sender;
}

class Agent {
  Agent(this.cfg) : relay = Relay(cfg), e2e = E2E(cfg.key);

  final Config cfg;
  final Relay relay;
  final E2E e2e;
  final sound = Sound();
  final notes = Notes();

  late File _stateFile;
  late String _dir;
  Map<String, dynamic> st = {};
  final _inbox = ReceivePort();
  final _say = <_Say>[];
  Completer<void>? _sayWake;
  Completer<void>? _syncWake;
  bool _stopped = false;
  Map<String, dynamic>? call; // the relay's open call for this phone
  Map<String, dynamic>? repeat; // the message being repeated: id, body, n, name
  Completer<String>? _repeatStop;
  final _rang = <String>{};
  final _doneCmds = <int>{};

  // ------------------------------------------------------------------ start
  Future<void> start() async {
    _dir = (await getApplicationSupportDirectory()).path;
    await Directory('$_dir/voice').create(recursive: true);
    _stateFile = File('$_dir/state.json');
    try {
      st = jsonDecode(await _stateFile.readAsString()) as Map<String, dynamic>;
    } catch (_) {
      st = {};
    }
    st.putIfAbsent('outbox', () => []);
    st.putIfAbsent('voice_out', () => []);
    st.putIfAbsent('file_out', () => []);
    st.putIfAbsent('messages', () => []);
    st.putIfAbsent('tasks', () => []);
    st.putIfAbsent('reminded', () => []);
    await notes.init();
    IsolateNameServer.removePortNameMapping(agentPort);
    IsolateNameServer.registerPortWithName(_inbox.sendPort, agentPort);
    _inbox.listen((m) => _onCmd(Map<String, dynamic>.from(m as Map)));
    await _pendingActions();
    if (Platform.isIOS) unawaited(_registerPush());
    unawaited(_syncer());
    unawaited(_waiter());
    unawaited(_announcer());
    log('agent started');
  }

  Future<void> stop() async {
    _stopped = true;
    _w?.stop();
    _wakeSync();
    _inbox.close();
    IsolateNameServer.removePortNameMapping(agentPort);
  }

  void log(Object o) => logd(o);

  Future<void> _save() async {
    final tmp = File('${_stateFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(st), flush: true);
    await tmp.rename(_stateFile.path);
  }

  // ------------------------------------------------------------------ outbox
  void enqueue(Map<String, dynamic> op) {
    (st['outbox'] as List).add({'cid': cid(), 'at': nowMs(), ...op});
    _save();
    _wakeSync();
    pushUi();
  }

  void addKidMessage(String text) {
    text = text.trim();
    if (text.isEmpty) return;
    enqueue({'op': 'msg', 'text': text.substring(0, min(1000, text.length))});
    stopRepeat('answered');
  }

  void markRead(int upto) {
    for (final m in st['messages'] as List) {
      if (m['id'] != null && m['id'] <= upto && parentName.containsKey(m['sender'])) m['read_at'] ??= nowMs();
    }
    enqueue({'op': 'read', 'upto': upto});
  }

  Future<Map<String, dynamic>> _seal(Map op) async {
    final o = Map<String, dynamic>.from(op);
    if (o['op'] == 'msg' && o['text'] != null) o['text'] = await e2e.encText(o['text']);
    if (o['op'] == 'task_add' && o['title'] != null) o['title'] = await e2e.encText(o['title']);
    return o;
  }

  // ------------------------------------------------------------------ commands from the screen / notifications
  Future<void> _onCmd(Map<String, dynamic> m) async {
    try {
      switch (m['cmd']) {
        case 'hello':
          pushUi();
        case 'send':
          addKidMessage(m['text'] ?? '');
        case 'voice':
          (st['voice_out'] as List).add({'cid': cid(), 'path': m['path'], 'ms': m['ms'], 'at': nowMs()});
          stopRepeat('answered');
          await _save();
          _wakeSync();
          pushUi();
        case 'file':
          // A photo or file the screen copied into the app's folder: uploaded by the sync, like voice answers.
          (st['file_out'] as List).add({
            'cid': cid(),
            'path': m['path'],
            'name': m['name'],
            'kind': m['kind'],
            'size': m['size'],
            'at': nowMs(),
          });
          stopRepeat('answered');
          await _save();
          _wakeSync();
          pushUi();
        case 'file_drop':
          final list = st['file_out'] as List;
          for (final f in list.where((f) => f['cid'] == m['cid']).toList()) {
            list.remove(f);
            await File(f['path']).delete().catchError((_) => File(f['path']));
          }
          await _save();
          pushUi();
        case 'task_add':
          enqueue({'op': 'task_add', 'id': cid(), 'title': m['title'], 'due_at': m['due_at']});
        case 'task_done':
          enqueue({'op': 'task_done', 'id': m['id'], 'done': m['done'] == true});
        case 'task_del':
          enqueue({'op': 'task_del', 'id': m['id']});
        case 'read':
          markRead(m['upto'] as int);
        case 'stop_repeat':
          stopRepeat('stopped');
        case 'sync':
          _wakeSync();
        case 'push':
          if (Platform.isIOS) await _registerPush();
        case 'call_gone':
          await notes.cancel(callNoteId);
        case 'notif':
          await _onNotif(m['action'] as String, m['payload'] as String? ?? '');
      }
    } catch (e, s) {
      log('cmd ${m['cmd']} failed: $e\n$s');
    }
  }

  Future<void> _onNotif(String action, String payload) async {
    if (payload.startsWith('call:')) {
      final id = payload.substring(5);
      await notes.cancel(callNoteId);
      if (action == 'decline') {
        await relay.post('/agent/call/$id/end', {}).catchError((_) => <String, dynamic>{});
      }
      // 'answer' / tap: the app opens (showsUserInterface) and the call screen answers.
      return;
    }
    final id = int.tryParse(payload);
    if (repeat != null && repeat!['id'] == id) stopRepeat(action == 'stop' ? 'stopped' : 'answered');
    if (id != null) markRead(id);
    if (quick.containsKey(action)) addKidMessage(quick[action]!);
  }

  Future<void> _pendingActions() async {
    final f = await pendingFile();
    if (!await f.exists()) return;
    try {
      for (final m in jsonDecode(await f.readAsString()) as List) {
        await _onCmd(Map<String, dynamic>.from(m));
      }
    } catch (_) {}
    await f.delete();
  }

  // ------------------------------------------------------------------ state for the screen
  Map<String, dynamic> uiState() {
    final msgs = [...(st['messages'] as List).map((m) => Map<String, dynamic>.from(m))];
    final tasks = {for (final t in st['tasks'] as List) t['id']: Map<String, dynamic>.from(t)};
    for (final op in st['outbox'] as List) {
      if (op['op'] == 'msg') {
        msgs.add({'id': null, 'sender': op['sender'] ?? 'con', 'body': op['text'], 'created_at': op['at'], 'pending': true});
      } else if (op['op'] == 'task_add') {
        tasks[op['id']] = {'id': op['id'], 'title': op['title'], 'due_at': op['due_at'], 'created_by': 'con', 'pending': true};
      } else if (op['op'] == 'task_done' && tasks[op['id']] != null) {
        tasks[op['id']]!['done_at'] = op['done'] == true ? op['at'] : null;
      } else if (op['op'] == 'task_del') {
        tasks.remove(op['id']);
      }
    }
    for (final v in st['voice_out'] as List) {
      msgs.add({
        'id': null,
        'sender': 'con',
        'body': '',
        'local_audio': v['path'],
        'audio_ms': v['ms'],
        'created_at': v['at'],
        'pending': true,
      });
    }
    for (final f in st['file_out'] as List) {
      msgs.add({
        'id': null,
        'sender': 'con',
        'body': '',
        'local_file': f['path'],
        'cid': f['cid'],
        'file_name': f['name'],
        'file_kind': f['kind'],
        'file_size': f['size'],
        'file_error': f['error'],
        'created_at': f['at'],
        'pending': true,
      });
    }
    final tl = tasks.values.toList()
      ..sort((a, b) {
        final d = (a['done_at'] != null ? 1 : 0) - (b['done_at'] != null ? 1 : 0);
        if (d != 0) return d;
        return ((a['due_at'] ?? 9e15) as num).compareTo((b['due_at'] ?? 9e15) as num);
      });
    final T = lockTarget();
    return {
      'name': cfg.name,
      'messages': msgs,
      'tasks': tl,
      'repeat': repeat,
      'online': nowMs() - ((st['last_ok'] ?? 0) as int) < 90000,
      'lock': {'on': T.want && call == null, 'until': T.until, 'msg': T.msg, 'by': T.by, 'why': T.why},
      'call': call,
      'now': nowMs(),
    };
  }

  void pushUi() => IsolateNameServer.lookupPortByName(uiPort)?.send({'evt': 'state', 'state': uiState()});

  // ------------------------------------------------------------------ sync
  void _wakeSync() {
    if (_syncWake != null && !_syncWake!.isCompleted) _syncWake!.complete();
  }

  Future<void> _syncer() async {
    var backoff = 4;
    var woke = true;
    while (!_stopped) {
      _syncWake = Completer();
      var pause = syncEvery;
      try {
        await syncOnce(force: woke);
        backoff = 4;
        final due = _nextDueIn();   // the reminder is said by the sync after it is due
        if (due != null && due < pause) pause = due < const Duration(seconds: 5) ? const Duration(seconds: 5) : due;
      } catch (e) {
        log('sync failed: $e');
        backoff = min(backoff * 2, 60);
        pause = Duration(seconds: backoff);
      }
      final until = DateTime.now().add(pause);
      // While locked, check the lock often here on the phone (the child may have unlocked the screen); the relay
      // is not asked: a parent's change wakes the sync at once.
      while (!_stopped && lockTarget().want && !_syncWake!.isCompleted && DateTime.now().isBefore(until)) {
        await Future.any([_syncWake!.future, Future.delayed(const Duration(seconds: 3))]);
        if (!_syncWake!.isCompleted) await reconcileLock();
      }
      final left = until.difference(DateTime.now());
      if (!_syncWake!.isCompleted && left > Duration.zero) await Future.any([_syncWake!.future, Future.delayed(left)]);
      woke = _syncWake!.isCompleted;
    }
  }

  Duration? _nextDueIn() {
    final now = nowMs();
    int? best;
    for (final t in st['tasks'] as List? ?? []) {
      final due = t['due_at'] as int?;
      if (due != null && t['done_at'] == null && due > now && (best == null || due < best)) best = due;
    }
    return best == null ? null : Duration(milliseconds: best - now + 2000);
  }

  // Wakes the sync when something for this phone changes: WebSocket, or long-poll where it does not work.
  Waiter? _w;
  Future<void> _waiter() async {
    _w = Waiter(relay, '/agent', onVer: (_) => _wakeSync(), waitS: waitS, log: log);
    await _w!.run();
  }


  // The status goes up only when it changed or when the relay woke us (a parent looking asks for a fresh one):
  // a phone lying still then writes nothing on the relay between syncs.
  String? _lastStatus;
  Future<Map<String, dynamic>> _status() async {
    final screen = await KtDevice.screen();
    final usage = await KtDevice.usage();
    final bat = await KtDevice.battery();
    final T = lockTarget();
    final front = usage['front'] as Map?;
    final s = <String, dynamic>{
      'session': screen['on'] == true && screen['locked'] != true ? 'active' : 'locked',
      'idle_s': 0,
      'focus': {'app': front?['app'] ?? (Platform.isIOS ? 'Gọi điện - Nhắn tin con' : '?'), 'title': ''},
      'ext': true,
      'phone': {
        'platform': Platform.isIOS ? 'iPhone' : 'Android',
        'battery': bat['level'],
        'charging': bat['charging'],
        'usage': usage['access'] == true,
        'admin': await KtDevice.adminActive(),
        if (Platform.isAndroid) 'owner': await KtDevice.owner(),
      },
      // Device Owner: the apps the child can open, with today's time, so the parents can set rules for each.
      if (Platform.isAndroid && await KtDevice.owner())
        'apps': [
          for (final a in await KtDevice.apps())
            {...a, 'sec': (usage['pkgs'] as Map?)?[a['pkg']] ?? 0},
        ],
      if (usage['access'] == true)
        'today': [
          for (final a in usage['today'] as List) {'app': a['app'], 'sec': a['sec'], 'titles': []},
        ],
      if (usage['access'] == true) 'screen_s': usage['total'],
      if (usage['access'] == true) 'recent': usage['recent'],
      'agent': agentVersion,
      'lock': {'on': st['lock_applied'] == true, 'until': T.want ? T.until : null, 'why': T.why, 'pass': call != null},
    };
    return s;
  }

  Future<Map<String, dynamic>> _sealStatus(Map<String, dynamic> s) async {
    if (!e2e.on) return s;
    final plain = {'agent': s['agent'], 'lock': s['lock']};
    s.remove('agent');
    s.remove('lock');
    return {...plain, 'e': await e2e.encText(jsonEncode(s))};
  }

  Future<void> syncOnce({bool force = true}) async {
    await _uploadVoices();
    await _uploadFiles();
    final outbox = (st['outbox'] as List).take(100).toList();
    final ops = [for (final o in outbox) await _seal(o)];
    final since = (st['msg_since'] ?? 0) as int;
    final status = await _status();
    final plain = jsonEncode(status);
    final send = force || plain != _lastStatus;
    final res = await relay.post('/agent/sync', {
      'outbox': ops,
      if (send) 'status': await _sealStatus(status),
      'msg_since': since,
    });
    if (send) _lastStatus = plain;
    st['last_ok'] = nowMs();
    final applied = Set<String>.from(res['applied'] as List? ?? []);
    (st['outbox'] as List).removeWhere((o) => applied.contains(o['cid']));

    // lock
    if (res['lock'] != null) {
      final L = Map<String, dynamic>.from(res['lock']);
      if (L['msg'] != null && L['msg'] != '') L['msg'] = await e2e.openText(L['msg']) ?? '';
      st['lock_want'] = L;
    }
    if (res['sched'] is Map) st['sched'] = res['sched'];
    if (res.containsKey('policy')) await _takePolicy(res['policy']);
    await reconcileLock();
    await applyApps(force: true);

    // messages
    final known = {for (final m in st['messages'] as List) m['id']: m};
    var msgSince = since;
    final fresh = <Map<String, dynamic>>[];
    for (final raw in res['messages'] as List? ?? []) {
      final m = Map<String, dynamic>.from(raw);
      final parent = parentName.containsKey(m['sender']);
      final body = await e2e.openText(m['body'] ?? '', fromParent: parent);
      final fname = m['file'] == null ? '' : await e2e.openText(m['file_name'] ?? '', fromParent: parent);
      if (body == null || fname == null) {
        m.addAll({'body': unsealed, 'speak': 0, 'repeat_play': 0, 'audio': null, 'file': null});
      } else {
        m['body'] = body;
        if (m['file'] != null) m['file_name'] = fname.isEmpty ? 'tep' : fname;
      }
      final old = known[m['id']];
      if (old != null && old['read_at'] != null) m['read_at'] = old['read_at'];
      known[m['id']] = m;
      msgSince = max(msgSince, m['id'] as int);
      if (parent && m['delivered_at'] == null) fresh.add(m);
    }
    final all = known.values.toList()..sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
    st['messages'] = all.length > 200 ? all.sublist(all.length - 200) : all;
    if (fresh.isNotEmpty) {
      for (final m in fresh.length > 3 ? fresh.sublist(fresh.length - 3) : fresh) {
        _queueSay(
          _Say(
            m['speak'] == 1 ? 'msg' : 'quiet',
            m['body'] ?? '',
            id: m['id'],
            audio: m['audio'],
            file: m['file'] == null ? null : (m['file_kind'] == 'img' ? 'img' : 'file'),
            fileName: m['file_name'],
            repeat: m['repeat_play'] == 1,
            sender: m['sender'],
          ),
        );
      }
      enqueue({'op': 'delivered', 'upto': fresh.last['id']});
    }
    st['msg_since'] = msgSince;

    // tasks + reminders
    final tasks = <Map<String, dynamic>>[];
    for (final raw in res['tasks'] as List? ?? []) {
      final t = Map<String, dynamic>.from(raw);
      final title = await e2e.openText(t['title'] ?? '', fromParent: t['created_by'] != 'con');
      t['title'] = title ?? '🔓 (việc không mã hoá)';
      tasks.add(t);
    }
    st['tasks'] = tasks;
    final now = nowMs();
    final reminded = List<String>.from(st['reminded']);
    for (final t in tasks) {
      final due = t['due_at'] as int?;
      if (due != null && t['done_at'] == null && now - 6 * 3600000 < due && due <= now) {
        final k = '${t['id']}:$due';
        if (!reminded.contains(k)) {
          reminded.add(k);
          _queueSay(_Say('remind', t['title'], sender: t['created_by'] ?? 'bo'));
        }
      }
    }
    st['reminded'] = reminded.length > 200 ? reminded.sublist(reminded.length - 200) : reminded;

    // call
    await _onCall(res['call'] == null ? null : Map<String, dynamic>.from(res['call']));

    // commands: a phone cannot be screenshotted remotely
    for (final c in res['commands'] as List? ?? []) {
      final id = c['id'] as int;
      if (c['kind'] == 'shot' && _doneCmds.add(id)) {
        unawaited(
          relay
              .put(
                '/agent/shot/$id',
                Uint8List(0),
                'image/jpeg',
                extra: {'x-error': Uri.encodeComponent('Điện thoại không cho chụp màn hình từ xa')},
              )
              .catchError((_) => <String, dynamic>{}),
        );
      }
    }
    await _save();
    pushUi();
  }

  Future<void> _uploadVoices() async {
    final list = st['voice_out'] as List;
    for (final v in [...list.take(3)]) {
      final f = File(v['path']);
      if (!await f.exists()) {
        list.remove(v);
        continue;
      }
      try {
        final q = 'cid=${v['cid']}&ms=${v['ms']}&at=${v['at']}';
        await relay.put('/agent/voice?$q', await e2e.encBlob(await f.readAsBytes()), 'audio/wav');
      } on RelayError catch (e) {
        log('voice upload ${e.status}');
        if (e.status >= 400 && e.status < 500 && ![401, 408, 429].contains(e.status)) list.remove(v);
        continue;
      }
      list.remove(v);
      await f.delete().catchError((_) => f);
    }
    await _save();
  }

  // Photos and files the child sends: 3 per sync. A refusal (too big, no key…) stays in the chat with the
  // reason until the child removes it; a network error is retried next sync.
  Future<void> _uploadFiles() async {
    final list = st['file_out'] as List;
    for (final v in [...list.where((f) => f['error'] == null).take(3)]) {
      final f = File(v['path']);
      if (!await f.exists()) {
        list.remove(v);
        continue;
      }
      try {
        final q = 'cid=${v['cid']}&kind=${v['kind']}&size=${v['size']}&at=${v['at']}';
        await relay.put(
          '/agent/file?$q',
          await e2e.encBlob(await f.readAsBytes()),
          'application/octet-stream',
          extra: {'x-name': Uri.encodeComponent(await e2e.encText(v['name'] ?? 'tep'))},
        );
      } on RelayError catch (e) {
        log('file upload ${e.status}');
        if (e.status >= 400 && e.status < 500 && ![401, 408, 429].contains(e.status)) v['error'] = e.message;
        continue;
      } catch (e) {
        log('file upload failed: $e');
        break;
      }
      list.remove(v);
      // Keep the child's own copy where the chat looks for "c-<cid>": no download of what he just sent.
      try {
        final dst = File('$_dir/files/c-${v['cid']}/${safeName(v['name'])}');
        await dst.parent.create(recursive: true);
        await f.rename(dst.path);
      } catch (_) {
        await f.delete().catchError((_) => f);
      }
    }
    await _save();
  }

  Future<String?> voiceFile(String key) => fetchVoice(relay, e2e, _dir, key);

  // ------------------------------------------------------------------ announcements
  void _queueSay(_Say s) {
    _say.add(s);
    if (repeat != null && s.kind == 'msg') stopRepeat('new');
    if (_sayWake != null && !_sayWake!.isCompleted) _sayWake!.complete();
  }

  Future<void> _announcer() async {
    while (!_stopped) {
      if (_say.isEmpty) {
        _sayWake = Completer();
        await _sayWake!.future;
        continue;
      }
      final s = _say.removeAt(0);
      final name = parentName[s.sender] ?? 'Bố';
      try {
        final screen = await KtDevice.screen();
        final away = screen['on'] != true;
        if (s.kind == 'remind') {
          await notes.note(Random().nextInt(9000), 'Đến giờ rồi con', s.text);
          if (Platform.isAndroid) FlutterForegroundTask.wakeUpScreen();
          await sound.announce(text: 'Đến giờ rồi con ơi: ${s.text}', times: 2);
          continue;
        }
        final what = s.file == 'img'
            ? '📷 $name gửi ảnh'
            : s.file != null
            ? '📎 $name gửi tệp: ${s.fileName ?? ''}'
            : '🎤 $name gửi tin nhắn thoại';
        final shown = s.text.isNotEmpty ? s.text : what;
        await notes.message(s.id ?? 0, '$name nhắn${s.repeat ? ' 🔁' : ''}', shown, repeat: s.repeat, silent: s.kind == 'quiet');
        if (s.kind == 'quiet') continue;
        if (Platform.isAndroid) FlutterForegroundTask.wakeUpScreen();
        final clip = s.audio != null ? await voiceFile(s.audio!) : null;
        final said = s.file == 'img'
            ? '$name gửi ảnh, con mở ứng dụng để xem'
            : s.file != null
            ? '$name gửi tệp, con mở ứng dụng để xem'
            : '$name gửi tin nhắn thoại, con mở ứng dụng để nghe';
        final text = clip == null ? '$name nhắn: ${s.text.isNotEmpty ? s.text : said}' : null;
        if (s.repeat) {
          await _repeatLoop(s, name, clip, text);
        } else {
          await sound.announce(text: text, clip: clip, times: away ? 2 : 1);
        }
      } catch (e, st) {
        log('announce failed: $e\n$st');
      }
    }
  }

  Future<void> _repeatLoop(_Say s, String name, String? clip, String? text) async {
    final end = DateTime.now().add(repeatMax);
    _repeatStop = Completer();
    final what = s.file == 'img' ? '📷 ảnh' : s.file != null ? '📎 tệp' : '🎤 tin nhắn thoại';
    repeat = {'id': s.id, 'body': s.text.isNotEmpty ? s.text : what, 'n': 0, 'name': name};
    pushUi();
    var reason = 'timeout';
    while (true) {
      await sound.announce(text: text, clip: clip);
      repeat!['n'] = (repeat!['n'] as int) + 1;
      pushUi();
      if (DateTime.now().isAfter(end)) break;
      final r = await Future.any([_repeatStop!.future, Future.delayed(repeatGap, () => '')]);
      if (r.isNotEmpty) {
        reason = r;
        break;
      }
    }
    final n = repeat!['n'];
    repeat = null;
    _repeatStop = null;
    pushUi();
    final note = {
      'stopped': 'Con đã bấm dừng phát lặp lại (nghe $n lần)',
      'answered': 'Con đã trả lời, dừng phát lặp lại (nghe $n lần)',
      'new': 'Dừng phát lặp lại vì có tin mới (đã phát $n lần)',
      'timeout': 'Đã phát lặp lại 1 giờ ($n lần), con chưa dừng',
    }[reason]!;
    enqueue({'op': 'msg', 'text': note, 'sender': 'he'});
  }

  void stopRepeat(String why) {
    if (_repeatStop != null && !_repeatStop!.isCompleted) {
      _repeatStop!.complete(why);
      sound.stop();
    }
  }

  // ------------------------------------------------------------------ hard lock
  static bool lockWanted(Object? l) {
    if (l is! Map || l['on'] != true) return false;
    final until = l['until'] as int?;
    return until == null || nowMs() < until;
  }

  /// What the lock should be now: a parent's lock first, else the allowed hours.
  ({bool want, int? until, String? why, String? by, String msg}) lockTarget() {
    final L = st['lock_want'];
    if (lockWanted(L)) {
      return (
        want: true,
        until: (L as Map)['until'] as int?,
        why: 'manual',
        by: L['by'] as String?,
        msg: L['msg'] as String? ?? '',
      );
    }
    final S = st['sched'];
    final (locked, at) = schedState(S);
    if (locked) return (want: true, until: at, why: 'sched', by: (S as Map)['by'] as String?, msg: '');
    return (want: false, until: null, why: null, by: null, msg: '');
  }

  /// Make the phone match the wanted lock (from the last state seen, so `until` unlocks it offline too).
  /// Android: lockNow() whenever the screen is on and unlocked, plus the app's lock screen over everything.
  bool _locking = false;
  Future<void> reconcileLock() async {
    if (_locking) return; // the 2 s tick and a sync may overlap
    _locking = true;
    try {
      await _reconcileLock();
    } finally {
      _locking = false;
    }
  }

  Future<void> _reconcileLock() async {
    final T = lockTarget();
    final want = T.want;
    // A parent's call (ringing or talking): the lock steps aside so the child can answer; back after the call.
    final inCall = call != null;
    final admin = await KtDevice.adminActive();
    final applied = want && admin;
    if (applied != (st['lock_applied'] == true)) {
      st['lock_applied'] = applied;
      log('lock ${applied ? 'on' : 'off'} ${T.why ?? ''}');
      if (applied) {
        final t = T.until == null ? '' : ' đến ${_hhmm(T.until!)}';
        final by = parentName[T.by] ?? 'Bố mẹ';
        await notes.note(
          lockNoteId,
          T.why == 'sched' ? '🔒 Hết giờ dùng điện thoại$t' : '🔒 $by đã khóa điện thoại$t',
          T.msg.isNotEmpty ? T.msg : 'Con nghỉ ngơi nhé',
        );
        enqueue({
          'op': 'msg',
          'sender': 'he',
          'text': T.why == 'sched' ? '🔒 Hết giờ dùng điện thoại, máy khóa$t' : '🔒 Điện thoại của con đã khóa$t',
        });
      } else {
        await notes.cancel(lockNoteId);
        enqueue({'op': 'msg', 'sender': 'he', 'text': '🔓 Điện thoại đã mở'});
      }
      pushUi();
    }
    if (want && !admin && st['lock_noadmin'] != true) {
      st['lock_noadmin'] = true;
      enqueue({
        'op': 'msg',
        'sender': 'he',
        'text': Platform.isIOS
            ? '🔒 iPhone không cho ứng dụng khóa máy: chỉ hiện màn hình khóa trong ứng dụng'
            : '🔒 Điện thoại chưa cho phép khóa (mở ứng dụng → Cài đặt → Cho phép khóa máy)',
      });
    } else if (!want) {
      st.remove('lock_noadmin');
    }
    if (applied && !inCall) {
      final s = await KtDevice.screen();
      if (s['on'] == true && s['locked'] != true) {
        if (Platform.isAndroid) FlutterForegroundTask.launchApp('/lock');
        await KtDevice.lockNow();
      }
    }
  }

  // ------------------------------------------------------------------ apps (Android Device Owner)
  // The parents' rules: {apps: {pkg: {block: true} | {min: N a day}}, no_install, no_debug, release}, sealed with
  // the family key. Applied here by the phone's own usage data, so also offline; usage starts again at midnight,
  // which unpauses the apps that reached their daily time.
  Future<void> _takePolicy(Object? raw) async {
    if (raw is! Map || raw['p'] is! String) {
      st['policy'] = <String, dynamic>{};
      return;
    }
    final text = await e2e.openText(raw['p'] as String);
    if (text == null) return log('policy: not sealed with the family key, ignored');
    try {
      st['policy'] = {...jsonDecode(text) as Map<String, dynamic>, 'at': raw['at']};
    } catch (_) {
      log('policy: bad json');
    }
  }

  int _appsAt = 0;
  Future<void> applyApps({bool force = false}) async {
    if (!Platform.isAndroid || (!force && nowMs() - _appsAt < 30000)) return;
    _appsAt = nowMs();
    if (!await KtDevice.owner()) return;
    final P = Map<String, dynamic>.from(st['policy'] as Map? ?? {});
    final had = Set<String>.from(st['paused'] as List? ?? []);
    if (P['release'] == true) {
      // Once per "Thôi quản lý" (its time): the phone may be set up as Device Owner again later.
      if (st['released'] == P['at']) return;
      if (await KtDevice.release(had.toList())) {
        st['released'] = P['at'];
        log('device owner released');
        st['paused'] = [];
        st.remove('hardened');
        enqueue({'op': 'msg', 'sender': 'he', 'text': '🔓 Điện thoại đã thôi chế độ quản lý của bố mẹ'});
      }
      return;
    }
    final hk = '${P['no_install'] == true}|${P['no_debug'] == true}';
    if (st['hardened'] != hk && await KtDevice.harden(noInstall: P['no_install'] == true, noDebug: P['no_debug'] == true)) {
      st['hardened'] = hk;
      log('hardened $hk');
    }
    final used = Map<String, dynamic>.from((await KtDevice.usage())['pkgs'] as Map? ?? {});
    final want = <String>{}, over = <String>{};
    final rules = Map<String, dynamic>.from(P['apps'] as Map? ?? {});
    rules.forEach((pkg, r) {
      if (r is! Map) return;
      if (r['block'] == true) {
        want.add(pkg);
      } else if (r['min'] is num && ((used[pkg] as num?) ?? 0) >= (r['min'] as num) * 60) {
        want.add(pkg);
        over.add(pkg);
      }
    });
    final on = want.difference(had).toList(), off = had.difference(want).toList();
    if (on.isEmpty && off.isEmpty) return;
    final failed = on.isEmpty ? <String>[] : await KtDevice.suspend(on, true);
    if (off.isNotEmpty) await KtDevice.suspend(off, false);
    st['paused'] = want.difference(failed.toSet()).toList();
    log('apps paused +$on -$off failed $failed');
    final names = {for (final a in await KtDevice.apps()) a['pkg']: a['app']};
    for (final pkg in on.where((p) => over.contains(p) && !failed.contains(p))) {
      enqueue({'op': 'msg', 'sender': 'he', 'text': '⏰ Hết giờ dùng ${names[pkg] ?? pkg} hôm nay'});
    }
    await _save();
    _lastStatus = null; // the parents see the change at the next sync
  }

  static String _hhmm(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  // ------------------------------------------------------------------ calls
  /// The relay's open call (or null), on every sync. A parent calling: Android rings with a full-screen
  /// notification and opens the call screen; iOS shows CallKit (also how a VoIP push shows it when closed).
  Future<void> _onCall(Map<String, dynamic>? c) async {
    final was = call;
    call = c;
    if (c != null && c['dir'] == 'down' && c['state'] == 'ringing' && _rang.add(c['id'])) {
      final name = parentName[c['caller']] ?? 'Bố';
      log('call ringing ${c['id']} auto=${c['auto']}');
      if (Platform.isAndroid) {
        if (c['auto'] == 1) {
          await notes.note(callNoteId, '📞 $name gọi', 'Máy tự nghe máy');
          await sound.announce(text: '$name gọi, máy tự nghe máy.');
        } else {
          await notes.ringing(c['id'], name);
        }
        FlutterForegroundTask.wakeUpScreen();
        FlutterForegroundTask.launchApp(c['auto'] == 1 ? '/call?auto=1' : '/call');
        IsolateNameServer.lookupPortByName(uiPort)?.send({'evt': 'call', 'call': c});
      } else {
        await showCallKit(c);
      }
    }
    if (was != null && (c == null || c['id'] != was['id'] || c['state'] != 'ringing')) {
      await notes.cancel(callNoteId);
    }
  }

  // ------------------------------------------------------------------ iOS: Apple push tokens
  Future<void> _registerPush() async {
    try {
      final r = await KtDevice.registerPush();
      final voip = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
      final body = <String, dynamic>{'sandbox': r?['sandbox'] == true};
      if (r?['token'] != null) body['alert'] = r!['token'];
      if (voip is String && voip.isNotEmpty) body['voip'] = voip;
      final res = await relay.post('/agent/push', body);
      log('push registered: $res');
    } catch (e) {
      log('push register failed: $e');
    }
  }
}

/// iOS incoming call (CallKit). The uuid is derived from the relay's call id so both paths (VoIP push in
/// AppDelegate.swift and a sync while open) show the same call once.
Future<void> showCallKit(Map<String, dynamic> c) async {
  final name = parentName[c['caller']] ?? 'Bố';
  await FlutterCallkitIncoming.showCallkitIncoming(
    CallKitParams(
      id: callUuid(c['id']),
      nameCaller: name,
      appName: 'Gọi điện - Nhắn tin con',
      handle: name,
      type: 0,
      duration: 58000,
      extra: {'call': c['id'], 'auto': c['auto']},
      ios: const IOSParams(handleType: 'generic', supportsVideo: false, audioSessionMode: 'voiceChat', maximumCallGroups: 1),
    ),
  );
}

/// Same mapping as AppDelegate.swift: the relay id's bytes into a UUID-shaped string.
String callUuid(String id) {
  final b = utf8.encode(id).toList();
  while (b.length < 16) {
    b.add(0);
  }
  final h = b.take(16).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20, 32)}'
      .toUpperCase();
}

/// A photo or file from the relay, decrypted and cached (see cachedFile). A parent's file that is not encrypted
/// while a family key is set is refused.
Future<String?> fetchFile(Relay relay, E2E e2e, String dir, String key, String? name) async {
  try {
    return await cachedFile(
      dir,
      key,
      name,
      () async => e2e.decBlob(await relay.bytes('/agent/file/$key'), fromParent: !key.startsWith('c-')),
    );
  } catch (e) {
    logd('file get failed $key: $e');
    return null;
  }
}

/// A voice clip from the relay as a local WAV file (decrypted; refused if a parent's clip is not encrypted
/// while a family key is set), cached in the app's voice folder. Used by the agent and the chat screen.
Future<String?> fetchVoice(Relay relay, E2E e2e, String dir, String key) async {
  if (!RegExp(r'^[\w-]{4,64}$').hasMatch(key)) return null;
  final p = '$dir/voice/$key.wav';
  if (await File(p).exists()) return p;
  try {
    final data = await e2e.decBlob(await relay.bytes('/agent/voice/$key'), fromParent: !key.startsWith('c-'));
    if (data == null) return null;
    await File(p).parent.create(recursive: true);
    await File('$p.tmp').writeAsBytes(data, flush: true);
    await File('$p.tmp').rename(p);
    return p;
  } catch (e) {
    logd('voice get failed $key: $e');
    return null;
  }
}
