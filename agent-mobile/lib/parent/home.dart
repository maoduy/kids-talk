// Parent mode screens: the same four tabs as the parents' web app (Tin nhắn, Việc, Máy con, Cài đặt).
// The screen refreshes /api/state when something changes: Android's background watcher wakes it, an iPhone waits on
// the relay itself while open (WebSocket, or long-poll). Plus a refresh every 30 s for the online dots.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:record/record.dart';

import '../call.dart';
import '../config.dart';
import '../e2e.dart';
import '../files.dart';
import '../notify.dart';
import '../relay.dart';
import '../sched.dart';
import 'api.dart';
import 'pcall.dart';
import 'watch.dart';
import '../waiter.dart';

class ParentHome extends StatefulWidget {
  const ParentHome({super.key, required this.cfg, required this.onUnpaired, required this.onConfig, required this.startService});
  final Config cfg;
  final VoidCallback onUnpaired;
  final void Function(Config) onConfig; // the family key changed
  final Future<void> Function() startService;
  @override
  State<ParentHome> createState() => _ParentHomeState();
}

class _ParentHomeState extends State<ParentHome> with WidgetsBindingObserver {
  late final api = ParentApi(widget.cfg);
  late final call = ParentCall(api);
  final _inbox = ReceivePort();
  Map<String, dynamic> s = {'messages': [], 'tasks': [], 'devices': [], 'calls': []};
  List messages = [];
  int lastId = 0, tab = 0, gen = 0;
  String dev = 'all', pcDev = '';
  String err = '';
  Timer? _timer;
  bool _busy = false;
  StreamSubscription? _ck;

  List get devices => s['devices'] as List? ?? [];
  Map? devObj(String id) => devices.where((d) => d['id'] == id).firstOrNull as Map?;
  String devName(String? id) => devObj(id ?? '')?['name'] ?? 'con';
  String get me => s['me'] as String? ?? widget.cfg.who;
  bool online(Map? d) => d != null && (d['online'] ?? (d['lastSeen'] != null && (s['now'] ?? 0) - d['lastSeen'] < 90000)) == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    IsolateNameServer.removePortNameMapping(uiPort);
    IsolateNameServer.registerPortWithName(_inbox.sendPort, uiPort);
    _inbox.listen((m) {
      final e = Map<String, dynamic>.from(m as Map);
      if (e['evt'] == 'wake') poll();
      if (e['evt'] == 'call') call.incoming(Map<String, dynamic>.from(e['call']));
    });
    call.addListener(() => setState(() {}));
    _boot();
  }

  Future<void> _boot() async {
    final notes = Notes();
    await notes.init(
      onTap: (r) {
        if ((r.payload ?? '').startsWith('call:') && r.actionId != 'decline') {
          _answerById(r.payload!.substring(5), now: r.actionId == 'answer');
        }
        if (r.actionId == 'decline' && (r.payload ?? '').startsWith('call:')) {
          api.relay.post('/api/call/${r.payload!.substring(5)}/end', {}).catchError((_) => <String, dynamic>{});
        }
      },
    );
    await notes.requestPermission();
    await Permission.microphone.request();
    if (Platform.isAndroid) {
      await widget.startService();
    } else {
      _ck = FlutterCallkitIncoming.onEvent.listen(_onCallKit);
      unawaited(registerParentPush(widget.cfg));
      final calls = await FlutterCallkitIncoming.activeCalls();
      if (calls.isNotEmpty) {
        final extra = Map<String, dynamic>.from((calls.first as Map)['extra'] ?? {});
        if (extra['call'] != null && (calls.first as Map)['isAccepted'] == true) _answerById(extra['call'], now: true);
      }
    }
    final launched = await notes.launchedBy();
    if ((launched?.payload ?? '').startsWith('call:') && launched!.actionId != 'decline') {
      _answerById(launched.payload!.substring(5), now: launched.actionId == 'answer');
    }
    await poll();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => poll());
    if (Platform.isIOS) unawaited(_waitLoop());
  }

  /// iPhone (no background watcher): long-poll /api/wait while this screen exists, refresh on a change.
  bool _gone = false;
  Waiter? _w;
  Future<void> _waitLoop() async {
    _w = Waiter(api.relay, '/api', waitS: 25, onVer: (v) {
      if (!_gone) unawaited(poll());
    });
    await _w!.run();
  }

  Future<void> _answerById(String id, {bool now = false}) async {
    try {
      final c = await api.relay.get('/api/call/$id');
      if (c['state'] == 'ringing') call.incoming(c, answerNow: now);
    } catch (_) {}
  }

  void _onCallKit(CallEvent? e) {
    String? idOf(CallKitParams p) => (p.extra ?? const {})['call'] as String?;
    switch (e) {
      case CallEventActionDidUpdateDevicePushTokenVoip():
        registerParentPush(widget.cfg);
      case CallEventActionCallAccept(:final callKitParams):
        final id = idOf(callKitParams);
        if (id != null) _answerById(id, now: true);
      case CallEventActionCallDecline(:final callKitParams):
        final id = idOf(callKitParams);
        if (id != null) api.relay.post('/api/call/$id/end', {}).catchError((_) => <String, dynamic>{});
      case CallEventActionCallEnded():
        if (call.busy) call.hangup();
      default:
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState st) {
    if (st == AppLifecycleState.resumed) poll();
  }

  @override
  void dispose() {
    _gone = true;
    _w?.stop();
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _ck?.cancel();
    _inbox.close();
    IsolateNameServer.removePortNameMapping(uiPort);
    super.dispose();
  }

  Future<void> poll() async {
    if (_busy || !mounted) return;
    if (WidgetsBinding.instance.lifecycleState != null &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed &&
        !call.busy) {
      return;
    }
    _busy = true;
    final g = gen;
    try {
      final j = await api.state(dev: dev, since: lastId, live: true);
      if (g != gen) return;
      final fresh = j['messages'] as List;
      if (lastId > 0) {
        messages.addAll(fresh);
      } else {
        messages = fresh;
      }
      if (messages.isNotEmpty) lastId = messages.last['id'];
      final rc = {for (final r in j['receipts'] as List) r['id']: r};
      for (final m in messages) {
        final r = rc[m['id']];
        if (r != null) {
          m['delivered_at'] = r['delivered_at'];
          m['read_at'] = r['read_at'];
        }
      }
      setState(() {
        s = j;
        err = '';
      });
      if (devObj(dev) == null && dev != 'all') setDev('all');
      if (pcDev.isEmpty || devObj(pcDev) == null) pcDev = devices.isEmpty ? '' : devices.first['id'];
      call.names = {for (final d in devices) d['id'] as String: d['name'] as String};
      call.watch(j['calls'] as List? ?? [], me);
    } on RelayError catch (e) {
      setState(() => err = e.status == 401 ? 'Mã của ứng dụng đã bị gỡ: ghép lại trong Cài đặt' : e.message);
    } catch (e) {
      setState(() => err = 'Mất kết nối');
    } finally {
      if (g == gen) _busy = false;
    }
  }

  void setDev(String id) {
    setState(() {
      dev = id;
      lastId = 0;
      messages = [];
      gen++;
      _busy = false;
      if (id != 'all') pcDev = id;
    });
    poll();
  }

  void toast(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  bool needKey() {
    if (!api.needKey(s)) return false;
    toast('Điện thoại này chưa có khóa gia đình (Cài đặt → Mã hóa)');
    setState(() => tab = 3);
    return true;
  }

  String presence(Map? d) {
    if (d == null) return '';
    final st = d['status'] as Map?;
    final ph = st?['phone'] as Map?;
    if (!online(d) && ph?['platform'] == 'iPhone') return 'iPhone · nhắn và gọi được · mở app lần cuối ${when(d['lastSeen'])}';
    if (!online(d)) return d['lastSeen'] != null ? 'Máy tắt · ${when(d['lastSeen'])}' : 'Máy chưa kết nối';
    if (st?['session'] == 'active') {
      return (st?['idle_s'] ?? 0) > 120 ? '${d['name']} rời máy ${dur(st!['idle_s'])}' : '${d['name']} đang dùng máy';
    }
    return st?['session'] == 'locked' ? 'Máy đang khoá màn hình' : 'Máy bật, chưa đăng nhập';
  }

  void _startCall({bool auto = false, bool video = false}) {
    if (needKey()) return;
    final targets = dev == 'all'
        ? devices.where((d) => online(d as Map) || _reachable(d)).toList()
        : devices.where((d) => d['id'] == dev).toList();
    if (targets.isEmpty) return toast(dev == 'all' ? 'Không có máy nào đang bật' : 'Máy của ${devName(dev)} đang tắt');
    call.call([for (final d in targets) d['id'] as String], auto: auto, video: video);
  }

  // An iPhone with Apple push is woken by the call itself.
  bool _reachable(Map d) => (d['status'] as Map?)?['phone']?['platform'] == 'iPhone';

  @override
  Widget build(BuildContext context) {
    if (call.mode != 'idle') return CallScreen(c: call);
    final many = devices.length > 1;
    final pages = [_Chat(h: this), _Tasks(h: this), _Device(h: this), _Settings(h: this)];
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(['Tin nhắn', 'Việc cần làm', 'Máy con', 'Cài đặt'][tab]),
            Text(
              err.isNotEmpty
                  ? '⚠ $err'
                  : (dev == 'all' && many
                        ? '${devices.length} máy'
                        : presence(devObj(dev) ?? (devices.isEmpty ? null : devices.first))),
              style: TextStyle(fontSize: 13, color: err.isNotEmpty ? Colors.red : Colors.grey[700]),
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.call, color: Color(0xff1a7f37)),
            tooltip: 'Gọi',
            onSelected: (v) => _startCall(auto: v == 'auto', video: v == 'video'),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'call', child: Text('📞 Gọi')),
              PopupMenuItem(value: 'video', child: Text('📹 Gọi video')),
              PopupMenuItem(value: 'auto', child: Text('📞 Gọi tự trả lời')),
            ],
          ),
        ],
        bottom: many && tab < 3
            ? PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      for (final d in [
                        ...devices,
                        {'id': 'all', 'name': 'Tất cả'},
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6, bottom: 6),
                          child: ChoiceChip(
                            avatar: d['id'] == 'all'
                                ? null
                                : Icon(Icons.circle, size: 10, color: online(d) ? Colors.green : Colors.grey),
                            label: Text(d['name']),
                            selected: dev == d['id'],
                            onSelected: (_) => setDev(d['id']),
                          ),
                        ),
                    ],
                  ),
                ),
              )
            : null,
      ),
      body: pages[tab],
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.chat), label: 'Tin nhắn'),
          NavigationDestination(icon: Icon(Icons.checklist), label: 'Việc'),
          NavigationDestination(icon: Icon(Icons.computer), label: 'Máy con'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'Cài đặt'),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- chat
class _Chat extends StatefulWidget {
  const _Chat({required this.h});
  final _ParentHomeState h;
  @override
  State<_Chat> createState() => _ChatState();
}

class _ChatState extends State<_Chat> {
  final _text = TextEditingController();
  final _rec = AudioRecorder();
  final _player = AudioPlayer();
  bool speak = true, repeat = false, _recording = false, _sending = false;
  DateTime? _recStart;
  String? _playing;
  final _uploads = <Map<String, dynamic>>[]; // photos/files being sent from this phone: name, kind, path, size, error

  _ParentHomeState get h => widget.h;

  Future<void> _attach() async {
    if (h.needKey()) return h.toast('Điện thoại này chưa có khóa gia đình (Cài đặt → Mã hóa)');
    Picked? f;
    try {
      f = await pickAttachment(context);
    } catch (e) {
      return h.toast(e.toString().replaceFirst('Exception: ', ''));
    }
    if (f == null) return;
    final p = '${(await getTemporaryDirectory()).path}/out/${DateTime.now().millisecondsSinceEpoch}-${safeName(f.name)}';
    await File(p).parent.create(recursive: true);
    await File(p).writeAsBytes(f.bytes, flush: true);
    final u = <String, dynamic>{'name': f.name, 'kind': f.kind, 'path': p, 'size': f.bytes.length, 'dev': h.dev};
    setState(() => _uploads.add(u));
    await _upload(u);
  }

  Future<void> _upload(Map<String, dynamic> u) async {
    setState(() => u['error'] = null);
    try {
      await h.api.file(await File(u['path']).readAsBytes(), u['name'], u['kind'], dev: u['dev']);
      if (!mounted) return;
      setState(() => _uploads.remove(u));
      await h.poll();
    } catch (e) {
      if (mounted) setState(() => u['error'] = '$e');
    }
  }

  Future<String?> _fileLoad(Map x) async => cachedFile(
    (await getTemporaryDirectory()).path,
    x['file'],
    x['file_name'],
    () => h.api.fileBytes(x['file']),
  );

  Widget _pending(Map<String, dynamic> u) => Align(
    alignment: Alignment.centerRight,
    child: Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.8),
      decoration: BoxDecoration(color: const Color(0xffd8f5dc), borderRadius: BorderRadius.circular(14)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FileView(
            key: ValueKey(u['path']),
            kind: u['kind'],
            name: u['name'],
            size: u['size'],
            note: u['error'] != null ? '⚠ Không gửi được: ${u['error']}' : 'đang gửi…',
            load: () async => u['path'] as String,
          ),
          if (u['error'] == null) const SizedBox(width: 120, child: LinearProgressIndicator()),
          if (u['error'] != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(onPressed: () => _upload(u), child: const Text('Gửi lại')),
                TextButton(onPressed: () => setState(() => _uploads.remove(u)), child: const Text('Bỏ')),
              ],
            ),
        ],
      ),
    ),
  );

  @override
  void dispose() {
    _rec.dispose();
    _player.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    if (t.isEmpty || h.needKey() || _sending) return;
    setState(() => _sending = true);
    try {
      await h.api.send(t, speak: speak, repeat: repeat, devices: h.dev);
      _text.clear();
      setState(() => repeat = false);
      await h.poll();
    } catch (e) {
      h.toast('$e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _recordStart() async {
    if (h.needKey() || !await _rec.hasPermission()) return;
    final p = '${(await getTemporaryDirectory()).path}/rec.wav';
    await _rec.start(const RecordConfig(encoder: AudioEncoder.wav, sampleRate: 22050, numChannels: 1), path: p);
    setState(() {
      _recording = true;
      _recStart = DateTime.now();
    });
  }

  Future<void> _recordStop({bool send = true}) async {
    if (!_recording) return;
    final p = await _rec.stop();
    final ms = DateTime.now().difference(_recStart!).inMilliseconds;
    setState(() => _recording = false);
    if (p == null || !send) return;
    if (ms < 600) return h.toast('Ghi âm quá ngắn');
    try {
      await h.api.voice(await File(p).readAsBytes(), ms, speak: speak, repeat: repeat, dev: h.dev);
      setState(() => repeat = false);
      await h.poll();
    } catch (e) {
      h.toast('Không gửi được ghi âm: $e');
    }
  }

  Future<void> _play(String key) async {
    if (_playing == key) {
      await _player.stop();
      return setState(() => _playing = null);
    }
    setState(() => _playing = key);
    try {
      final f = File('${(await getTemporaryDirectory()).path}/v-$key.wav');
      if (!await f.exists()) {
        final b = await h.api.voiceBytes(key);
        if (b == null) throw Exception('không đọc được (thiếu khóa gia đình)');
        await f.writeAsBytes(b);
      }
      await _player.play(DeviceFileSource(f.path));
      _player.onPlayerComplete.first.then((_) => mounted ? setState(() => _playing = null) : null);
    } catch (e) {
      setState(() => _playing = null);
      h.toast('$e');
    }
  }

  Widget _bubble(Map x) {
    final parent = parentLabel.containsKey(x['sender']);
    if (x['sender'] == 'he') {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Center(
          child: Text(
            '${x['body']} · ${hm(x['created_at'])}',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.grey, fontSize: 13),
          ),
        ),
      );
    }
    var tick = '';
    if (parent) {
      tick = x['read_at'] != null
          ? ' · ✓✓ con đã xem'
          : x['delivered_at'] != null
          ? ' · ✓ đã tới máy'
          : ' · đang chờ';
    }
    final spoke = parent && x['speak'] == 1 ? (x['repeat_play'] == 1 ? ' 🔁' : ' 🔊') : '';
    final open = h.s['keyFp'] != null && x['sealed'] != true && x['audio'] == null && x['file'] == null ? ' · 🔓 không mã hoá' : '';
    final len = x['audio'] != null && x['audio_ms'] != null ? ' · 🎤 ${((x['audio_ms'] as num) / 1000).round()}s' : '';
    final who = [
      if (h.dev == 'all' && h.devices.length > 1) '${parent ? '→ ' : ''}${h.devName(x['device'])}',
      if (parent && x['sender'] != h.me) parentLabel[x['sender']]!,
    ].join(' · ');
    return Align(
      alignment: parent ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.8),
        decoration: BoxDecoration(
          color: parent ? const Color(0xffd8f5dc) : const Color(0xffeef1f5),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (x['audio'] != null)
              TextButton.icon(
                onPressed: () => _play(x['audio']),
                icon: Icon(_playing == x['audio'] ? Icons.stop : Icons.play_arrow),
                label: const Text('Nghe'),
              ),
            if (x['file'] != null)
              FileView(
                key: ValueKey(x['file']),
                kind: x['file_kind'] == 'img' ? 'img' : 'file',
                name: (x['file_name'] as String?) ?? 'tep',
                size: x['file_size'] as int?,
                load: () => _fileLoad(x),
              ),
            if ((x['body'] as String?)?.isNotEmpty == true) Text(x['body'], style: const TextStyle(fontSize: 16)),
            Text(
              '${who.isEmpty ? '' : '$who · '}${hm(x['created_at'])}$len$spoke$tick$open',
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final msgs = [..._uploads.reversed, ...h.messages.reversed];
    return Column(
      children: [
        Expanded(
          child: msgs.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('Chưa có tin nhắn. Tin gửi sẽ hiện trên máy con và được đọc to.'),
                  ),
                )
              : ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: msgs.length,
                  itemBuilder: (_, i) => i < _uploads.length ? _pending(msgs[i] as Map<String, dynamic>) : _bubble(msgs[i]),
                ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              FilterChip(
                label: const Text('🔊 Đọc to'),
                selected: speak,
                onSelected: (v) => setState(() {
                  speak = v;
                  if (!v) repeat = false;
                }),
              ),
              const SizedBox(width: 6),
              FilterChip(
                label: const Text('🔁 Lặp lại'),
                selected: repeat,
                onSelected: (v) => setState(() {
                  repeat = v;
                  if (v) speak = true;
                }),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: _recording
                      ? const Padding(
                          padding: EdgeInsets.all(14),
                          child: Text('🔴 Đang ghi âm… thả tay để gửi', style: TextStyle(color: Colors.red)),
                        )
                      : TextField(
                          controller: _text,
                          minLines: 1,
                          maxLines: 4,
                          decoration: InputDecoration(
                            hintText: h.dev == 'all' ? 'Nhắn cho tất cả các con…' : 'Nhắn cho ${h.devName(h.dev)}…',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(tooltip: 'Gửi ảnh, tệp', icon: const Icon(Icons.attach_file), onPressed: _attach),
                          ),
                        ),
                ),
                const SizedBox(width: 6),
                GestureDetector(
                  onLongPressStart: (_) => _recordStart(),
                  onLongPressEnd: (_) => _recordStop(),
                  onLongPressCancel: () => _recordStop(send: false),
                  child: CircleAvatar(
                    radius: 26,
                    backgroundColor: _recording ? Colors.red : const Color(0xffeef1f5),
                    child: Icon(Icons.mic, color: _recording ? Colors.white : Colors.black87),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filled(icon: const Icon(Icons.send), onPressed: _sending ? null : _send),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- tasks
class _Tasks extends StatelessWidget {
  const _Tasks({required this.h});
  final _ParentHomeState h;

  Future<void> _add(BuildContext context) async {
    if (h.needKey()) return;
    final c = TextEditingController();
    DateTime? due;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(h.dev == 'all' ? 'Giao việc cho tất cả' : 'Giao việc cho ${h.devName(h.dev)}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: c,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Việc cần làm'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.alarm),
                label: Text(due == null ? 'Hạn (không bắt buộc)' : when(due!.millisecondsSinceEpoch)),
                onPressed: () async {
                  final d = await showDatePicker(
                    context: ctx,
                    firstDate: DateTime.now(),
                    lastDate: DateTime.now().add(const Duration(days: 365)),
                    initialDate: DateTime.now(),
                  );
                  if (d == null || !ctx.mounted) return;
                  final t = await showTimePicker(
                    context: ctx,
                    initialTime: TimeOfDay.fromDateTime(DateTime.now().add(const Duration(hours: 1))),
                  );
                  if (t == null) return;
                  set(() => due = DateTime(d.year, d.month, d.day, t.hour, t.minute));
                },
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Thêm')),
          ],
        ),
      ),
    );
    if (ok != true || c.text.trim().isEmpty) return;
    try {
      await h.api.addTask(c.text.trim(), due?.millisecondsSinceEpoch, h.dev);
      await h.poll();
    } catch (e) {
      h.toast('$e');
    }
  }

  Widget _row(BuildContext context, Map t) {
    final now = h.s['now'] ?? DateTime.now().millisecondsSinceEpoch;
    final over = t['done_at'] == null && t['due_at'] != null && t['due_at'] < now;
    final meta = [
      if (t['created_by'] == 'con') 'con tự thêm' else if (t['created_by'] != h.me) '${parentLabel[t['created_by']] ?? ''} giao',
      if (h.dev == 'all' && h.devices.length > 1) h.devName(t['device']),
      if (t['due_at'] != null) 'hạn ${when(t['due_at'])}',
      if (t['done_at'] != null) 'xong ${when(t['done_at'])}',
      if (over) 'quá hạn',
    ].join(' · ');
    return CheckboxListTile(
      value: t['done_at'] != null,
      onChanged: (v) async {
        await h.api.taskDone(t['id'], v == true).catchError((e) => h.toast('$e'));
        h.poll();
      },
      title: Text(t['title'] ?? '', style: TextStyle(decoration: t['done_at'] != null ? TextDecoration.lineThrough : null)),
      subtitle: Text(meta, style: TextStyle(color: over ? Colors.red : null)),
      secondary: IconButton(
        icon: const Icon(Icons.delete_outline),
        onPressed: () async {
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text('Xoá “${t['title']}”?'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Thôi')),
                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Xoá')),
              ],
            ),
          );
          if (ok == true) {
            await h.api.taskDelete(t['id']).catchError((e) => h.toast('$e'));
            h.poll();
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tasks = h.s['tasks'] as List? ?? [];
    final open = tasks.where((t) => t['done_at'] == null).toList(), done = tasks.where((t) => t['done_at'] != null).toList();
    return Scaffold(
      floatingActionButton: FloatingActionButton(onPressed: () => _add(context), child: const Icon(Icons.add)),
      body: ListView(
        children: [
          if (open.isEmpty) const Padding(padding: EdgeInsets.all(20), child: Text('Không còn việc nào 🎉')),
          for (final t in open) _row(context, t),
          if (done.isNotEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('Đã xong', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
          for (final t in done) _row(context, t),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- the child's device
class _Device extends StatefulWidget {
  const _Device({required this.h});
  final _ParentHomeState h;
  @override
  State<_Device> createState() => _DeviceState();
}

class _DeviceState extends State<_Device> {
  int minutes = 60;
  final _msg = TextEditingController();
  final _shots = <int, Uint8List?>{};
  _ParentHomeState get h => widget.h;

  Widget card(List<Widget> c) => Card(
    margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: c),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final id = h.dev == 'all' ? h.pcDev : h.dev;
    final D = h.devObj(id);
    if (D == null) return const Center(child: Text('Chưa có máy nào. Thêm máy của con trong Cài đặt.'));
    final st = D['status'] as Map?;
    final ph = st?['phone'] as Map?;
    final f = st?['focus'] as Map? ?? {};
    final L = D['lock'] as Map?, A = st?['lock'] as Map?;
    final now = h.s['now'] ?? 0;
    final want = L?['on'] == true && (L?['until'] == null || L!['until'] > now);
    final on = h.online(D);
    String lockState;
    if (want) {
      final by = parentLabel[L!['by']] ?? '';
      lockState = 'Đã khóa${by.isEmpty ? '' : ' bởi $by'}${L['until'] != null ? ' đến ${when(L['until'])}' : ' (đến khi mở)'}';
      lockState += on ? (A?['on'] == true ? ' · máy đã khóa ✓' : ' · đang chờ máy…') : ' · máy đang tắt, sẽ khóa khi bật';
      if ((L['msg'] as String?)?.isNotEmpty == true) lockState += ' · “${L['msg']}”';
    } else {
      final (sl, sat) = schedState(D['sched'], now);
      if (sl) {
        lockState = 'Ngoài giờ dùng máy: máy khóa${sat != null ? ' đến ${when(sat)}' : ''}';
        if (on) lockState += A?['on'] == true ? ' ✓' : ' · đang chờ máy…';
      } else {
        lockState = A?['on'] == true && on ? 'Đang mở khóa…' : 'Máy đang mở.';
      }
    }
    if (A?['pass'] == true && on) lockState += ' · đang có cuộc gọi, khóa tạm mở';
    if (ph?['platform'] == 'Android' && ph?['admin'] != true && (want || A?['on'] == true || schedState(D['sched'], now).$1)) {
      lockState += ' · ⚠ điện thoại chưa bật "Cho phép khóa máy": chỉ ứng dụng bị khóa, điện thoại vẫn dùng được';
    }
    final today = st?['today'] as List? ?? [];
    final recent = st?['recent'] as List? ?? [];
    final shots = D['shots'] as List? ?? [];
    final shot = shots.isEmpty ? null : shots.first as Map;
    if (shot != null && shot['result'] == 'ok' && !_shots.containsKey(shot['id'])) {
      _shots[shot['id']] = null;
      h.api.shotBytes(shot['id']).then((b) => mounted ? setState(() => _shots[shot['id']] = b) : null).catchError((_) => null);
    }
    String phLine() => ph == null
        ? ''
        : '📱 ${ph['platform']}${ph['battery'] != null ? ' · pin ${ph['battery']}%${ph['charging'] == true ? ' ⚡' : ''}' : ''}'
              '${ph['platform'] == 'Android' && ph['admin'] != true ? ' · chưa cho phép khóa máy' : ''}'
              '${ph['platform'] == 'Android' && ph['usage'] != true ? ' · chưa cho xem thời gian dùng' : ''}';
    return RefreshIndicator(
      onRefresh: h.poll,
      child: ListView(
        children: [
          if (h.dev == 'all' && h.devices.length > 1)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Row(
                children: [
                  for (final d in h.devices)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        label: Text(d['name']),
                        selected: d['id'] == id,
                        onSelected: (_) => setState(() => h.pcDev = d['id']),
                      ),
                    ),
                ],
              ),
            ),
          card([
            if (ph?['platform'] == 'iPhone' && !on) ...[
              Text('iPhone của ${D['name']}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
              const Text('iPhone chỉ cập nhật khi con mở ứng dụng; tin nhắn và cuộc gọi vẫn tới bằng thông báo.'),
            ] else if (st == null || !on) ...[
              Text(
                'Máy của ${D['name']} đang tắt hoặc mất mạng',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              ),
              if (D['lastSeen'] != null) Text('Lần cuối thấy: ${when(D['lastSeen'])}'),
            ] else if (st['session'] == 'active') ...[
              const Text('Đang mở', style: TextStyle(color: Colors.grey)),
              Text('${f['app'] ?? '—'}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
              if ((f['title'] as String?)?.isNotEmpty == true) Text(f['title']),
              if ((st['idle_s'] ?? 0) > 120)
                Text('Không chạm máy ${dur(st['idle_s'])}', style: const TextStyle(color: Colors.grey)),
            ] else
              Text(
                st['session'] == 'locked' ? 'Màn hình đang khoá' : 'Chưa có ai đăng nhập',
                style: const TextStyle(fontSize: 20),
              ),
            if (ph != null) Text(phLine(), style: const TextStyle(color: Colors.grey)),
            if (st?['at'] != null)
              Text(
                '${ph == null ? 'Âm lượng ${st!['volume'] ?? '?'} · ' : ''}cập nhật ${hm(st!['at'])}',
                style: const TextStyle(color: Colors.grey),
              ),
          ]),
          card([
            const Text('🔒 Khóa máy', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            Text(lockState),
            const SizedBox(height: 8),
            if (want)
              FilledButton(
                onPressed: () async {
                  await h.api.unlock(id).catchError((e) => h.toast('$e'));
                  h.poll();
                },
                child: const Text('Mở khóa'),
              )
            else ...[
              DropdownButton<int>(
                value: minutes,
                onChanged: (v) => setState(() => minutes = v ?? 60),
                items: const [
                  DropdownMenuItem(value: 30, child: Text('30 phút')),
                  DropdownMenuItem(value: 60, child: Text('1 giờ')),
                  DropdownMenuItem(value: 120, child: Text('2 giờ')),
                  DropdownMenuItem(value: 0, child: Text('Đến khi bố/mẹ mở')),
                ],
              ),
              TextField(
                controller: _msg,
                decoration: const InputDecoration(hintText: 'Lời nhắn cho con (không bắt buộc)'),
              ),
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: () async {
                  if (h.needKey()) return;
                  await h.api.lock(id, minutes: minutes, msg: _msg.text.trim()).catchError((e) => h.toast('$e'));
                  _msg.clear();
                  h.poll();
                },
                child: const Text('Khóa máy'),
              ),
            ],
          ]),
          _SchedCard(key: ValueKey('sched-$id'), h: h, dev: D),
          if (ph?['owner'] == true) _AppsCard(key: ValueKey('apps-$id'), h: h, dev: D),
          card([
            Row(
              children: [
                const Expanded(
                  child: Text('📸 Màn hình', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                ),
                OutlinedButton(
                  onPressed: () async {
                    await h.api.screenshot(id).catchError((e) => h.toast('$e'));
                    h.poll();
                  },
                  child: const Text('Chụp'),
                ),
              ],
            ),
            if (shot != null && shot['done_at'] == null) Text('Đang chụp… (${hm(shot['created_at'])})'),
            if (shot != null && shot['done_at'] != null && shot['result'] != 'ok') Text('Không chụp được: ${shot['result']}'),
            if (shot != null && shot['result'] == 'ok') ...[
              Text('Chụp lúc ${when(shot['done_at'])}'),
              if (_shots[shot['id']] != null)
                GestureDetector(
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => Scaffold(
                        appBar: AppBar(),
                        body: InteractiveViewer(child: Image.memory(_shots[shot['id']]!)),
                      ),
                    ),
                  ),
                  child: Image.memory(_shots[shot['id']]!),
                )
              else
                const Text('đang giải mã…'),
            ],
          ]),
          card([
            const Text('Hôm nay', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            if (st?['screen_s'] != null) Text('Tổng thời gian dùng: ${dur(st!['screen_s'])}'),
            if (today.isEmpty) const Text('Chưa có dữ liệu hôm nay.', style: TextStyle(color: Colors.grey)),
            for (final a in today.take(12))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  children: [
                    Expanded(child: Text('${a['app']}')),
                    Text(dur(a['sec'])),
                  ],
                ),
              ),
          ]),
          card([
            const Text('Gần đây', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            if (recent.isEmpty) const Text('—'),
            for (final r in recent.take(15))
              Text('${hm(r['at'])}  ${r['app']}${(r['title'] as String?)?.isNotEmpty == true ? ' — ${r['title']}' : ''}'),
          ]),
          const SizedBox(height: 20),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- settings
class _Settings extends StatefulWidget {
  const _Settings({required this.h});
  final _ParentHomeState h;
  @override
  State<_Settings> createState() => _SettingsState();
}

class _SettingsState extends State<_Settings> {
  final _key = TextEditingController(), _devName = TextEditingController();
  String keyNote = '', invite = '';
  Map<String, String>? newDev;
  List apps = [];
  _ParentHomeState get h => widget.h;
  Config get cfg => h.widget.cfg;

  @override
  void initState() {
    super.initState();
    h.api.apps().then((a) => mounted ? setState(() => apps = a) : null).catchError((_) => null);
  }

  Widget card(List<Widget> c) => Card(
    margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: c),
    ),
  );

  Future<void> _deleteDevice(Map d) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Xoá máy “${d['name']}”?'),
        content: const Text('Máy này sẽ ngừng kết nối, và tin nhắn, việc, cuộc gọi của máy này bị xoá.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Thôi')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Xoá')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await h.api.deleteDevice(d['id']);
      if (h.dev == d['id']) h.setDev('all');
      await h.poll();
    } catch (e) {
      h.toast('$e');
    }
  }

  Future<void> _useKey(String k, {bool create = false}) async {
    try {
      E2E(k); // checks it
      if (create) await h.api.setKeyFp(k);
      final fp = await E2E.fp(k);
      if (!create && h.s['keyFp'] != null && h.s['keyFp'] != fp) {
        throw Exception('Khác khóa của gia đình (dấu vân tay không khớp)');
      }
      if (!create && h.s['keyFp'] == null) await h.api.setKeyFp(k);
      final c = cfg.copyWith(key: k);
      await c.save();
      h.widget.onConfig(c);
    } catch (e) {
      setState(() => keyNote = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final fpOk = cfg.key != null;
    return ListView(
      children: [
        card([
          Text(
            '${parentLabel[cfg.who]} · ${Uri.parse(cfg.url).host}',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
          Text(
            h.s['keyFp'] == null
                ? '🔓 Gia đình chưa bật mã hoá đầu-cuối'
                : fpOk
                ? '🔒 Mã hoá đầu-cuối: bật'
                : '⚠ Gia đình đã có khóa, điện thoại này chưa có',
          ),
        ]),
        card([
          const Text('🔒 Mã hóa đầu-cuối', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          if (h.s['keyFp'] == null && !fpOk)
            FilledButton(onPressed: () => _useKey(E2E.newKey(), create: true), child: const Text('Bật mã hóa (tạo khóa mới)')),
          if (!fpOk) ...[
            TextField(
              controller: _key,
              decoration: const InputDecoration(hintText: 'Dán khóa gia đình (43 ký tự)'),
            ),
            OutlinedButton(onPressed: () => _useKey(_key.text.trim()), child: const Text('Nhập khóa')),
          ],
          if (fpOk)
            OutlinedButton(
              onPressed: () => setState(() => keyNote = 'Khóa gia đình (giữ kín, ai có khóa này đọc được mọi tin): ${cfg.key}'),
              child: const Text('Hiện khóa'),
            ),
          if (keyNote.isNotEmpty) SelectableText(keyNote),
        ]),
        card([
          const Text('💻📱 Thêm máy của con', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          for (final d in h.devices)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text('${d['name']}'),
              subtitle: Text(h.presence(d as Map)),
              trailing: IconButton(
                tooltip: 'Xoá máy này',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => _deleteDevice(d),
              ),
            ),
          TextField(
            controller: _devName,
            decoration: const InputDecoration(hintText: 'Tên con (vd: An)'),
          ),
          OutlinedButton(
            onPressed: () async {
              if (_devName.text.trim().isEmpty || h.needKey()) return;
              try {
                final d = await h.api.addDevice(_devName.text.trim());
                setState(() => newDev = {...d, 'name': _devName.text.trim()});
                _devName.clear();
                h.poll();
              } catch (e) {
                h.toast('$e');
              }
            },
            child: const Text('Tạo mã cài'),
          ),
          if (newDev != null) ...[
            const SizedBox(height: 8),
            Text('Máy của ${newDev!['name']} (mã này chỉ hiện một lần, giữ kín).'),
            const Text('📱 Điện thoại của con: mở ứng dụng trên máy con → Quét mã QR:'),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(10),
                child: QrImageView(data: newDev!['pair']!, size: 240),
              ),
            ),
            const Text('💻 Máy tính: chạy lệnh cài (bấm để chép):'),
            for (final cmd in [
              'sudo ./install.sh ${cfg.url} ${newDev!['token']} <tài-khoản-của-con>${cfg.key != null ? ' ${cfg.key}' : ''}',
              '.\\install.ps1 -Url ${cfg.url} -Token ${newDev!['token']} -Kid <tài-khoản-của-con>${cfg.key != null ? ' -Key ${cfg.key}' : ''}',
            ])
              ListTile(
                dense: true,
                title: Text(cmd, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                trailing: const Icon(Icons.copy, size: 18),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: cmd));
                  h.toast('Đã chép');
                },
              ),
          ],
        ]),
        card([
          const Text('👨‍👩‍👧 Thêm bố/mẹ', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          const Text('Mã mời 10 phút: dùng trong ứng dụng (chọn "Bố mẹ" → nhập mã) hoặc trên trình duyệt để tạo passkey.'),
          OutlinedButton(
            onPressed: () async {
              try {
                final code = await h.api.invite();
                setState(() => invite = code);
              } catch (e) {
                h.toast('$e');
              }
            },
            child: const Text('Tạo mã mời'),
          ),
          if (invite.isNotEmpty) ...[
            SelectableText('Mã mời: $invite', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
            if (cfg.key != null)
              SelectableText('Link cho trình duyệt (có khóa gia đình, gửi qua kênh riêng): ${cfg.url}/#i=$invite&k=${cfg.key}'),
          ],
        ]),
        card([
          const Text('📱 Ứng dụng của bố mẹ đã ghép', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          if (apps.isEmpty) const Text('—'),
          for (final a in apps)
            ListTile(
              dense: true,
              title: Text('${a['name']} (${parentLabel[a['who']] ?? 'Bố'})'),
              subtitle: Text('ghép ${when(a['at'])}'),
              trailing: IconButton(
                icon: const Icon(Icons.link_off),
                onPressed: () async {
                  await h.api.revokeApp(a['id']).catchError((e) => h.toast('$e'));
                  final l = await h.api.apps();
                  setState(() => apps = l);
                },
              ),
            ),
        ]),
        if (Platform.isAndroid)
          card([
            const Text('Chạy nền', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            const Text('Để nhận tin và cuộc gọi của con khi đóng ứng dụng.'),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: () => FlutterForegroundTask.requestIgnoreBatteryOptimization(),
                  child: const Text('Không tối ưu pin'),
                ),
                OutlinedButton(
                  onPressed: () => FlutterForegroundTask.openSystemAlertWindowSettings(),
                  child: const Text('Hiện trên ứng dụng khác'),
                ),
                OutlinedButton(onPressed: () => Notes().requestFullScreen(), child: const Text('Cuộc gọi toàn màn hình')),
              ],
            ),
          ]),
        ListTile(
          leading: const Icon(Icons.link_off),
          title: const Text('Gỡ ghép nối điện thoại này'),
          subtitle: const Text('Giữ lâu để gỡ'),
          onLongPress: () async {
            if (Platform.isAndroid) await FlutterForegroundTask.stopService();
            await Config.clear();
            h.widget.onUnpaired();
          },
        ),
        const ListTile(
          title: Text('Phiên bản $agentVersion', style: TextStyle(color: Colors.grey)),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- allowed hours
class _SchedCard extends StatefulWidget {
  const _SchedCard({super.key, required this.h, required this.dev});
  final _ParentHomeState h;
  final Map dev;
  @override
  State<_SchedCard> createState() => _SchedCardState();
}

class _SchedCardState extends State<_SchedCard> {
  bool on = false, dirty = false;
  int extra = 30;
  final win = <int, (TimeOfDay?, TimeOfDay?)>{};
  Object? _seen = const Object();

  Map get S => widget.dev['sched'] as Map? ?? {'on': false, 'days': {}};

  static TimeOfDay? _t(String? x) =>
      x == null || x.length < 5 ? null : TimeOfDay(hour: int.parse(x.substring(0, 2)), minute: int.parse(x.substring(3, 5)));
  static String _s(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// Take the relay's schedule, unless the parent is editing.
  void _load() {
    if (dirty || _seen == S['at']) return;
    _seen = S['at'];
    on = S['on'] == true;
    final days = S['days'] as Map? ?? {};
    for (final (k, _) in schedDays) {
      final w = (days['$k'] as List?)?.firstOrNull as List?;
      if (w != null) {
        win[k] = (_t(w[0]), _t(w[1]));
      } else if (days.isNotEmpty) {
        win[k] = (null, null);
      } else if (k == 0 || k == 6) {
        win[k] = (const TimeOfDay(hour: 8, minute: 0), const TimeOfDay(hour: 21, minute: 30));
      } else {
        win[k] = (const TimeOfDay(hour: 7, minute: 0), const TimeOfDay(hour: 21, minute: 0));
      }
    }
  }

  void _edit(void Function() f) => setState(() {
    dirty = true;
    f();
  });

  Future<void> _pick(int k, bool from) async {
    final cur = from ? win[k]!.$1 : win[k]!.$2;
    final t = await showTimePicker(
      context: context,
      initialTime: cur ?? TimeOfDay(hour: from ? 7 : 21, minute: 0),
    );
    if (t != null) _edit(() => win[k] = from ? (t, win[k]!.$2) : (win[k]!.$1, t));
  }

  Future<void> _save() async {
    final days = <String, List>{};
    for (final (k, n) in schedDays) {
      final (a, b) = win[k]!;
      if (a != null && b != null && _s(a).compareTo(_s(b)) >= 0) {
        return widget.h.toast('$n: giờ bắt đầu phải trước giờ kết thúc');
      }
      days['$k'] = [
        if (a != null && b != null) [_s(a), _s(b)],
      ];
    }
    try {
      await widget.h.api.schedule(widget.dev['id'], on: on, days: days);
      dirty = false;
      widget.h.toast('Đã lưu giờ dùng máy');
      await widget.h.poll();
    } catch (e) {
      widget.h.toast('$e');
    }
  }

  Future<void> _extra(int min) async {
    await widget.h.api.extraTime(widget.dev['id'], min).catchError((e) => widget.h.toast('$e'));
    await widget.h.poll();
  }

  Future<void> _openToday(bool on) async {
    await widget.h.api.openToday(widget.dev['id'], on).catchError((e) => widget.h.toast('$e'));
    await widget.h.poll();
  }

  @override
  Widget build(BuildContext context) {
    _load();
    final now = widget.h.s['now'] ?? DateTime.now().millisecondsSinceEpoch;
    final (locked, at) = schedState(S, now);
    final open = openToday(S, now);
    final ex = S['extra_until'] as int?;
    final extraOn = ex != null && ex > now;
    final String state;
    if (open) {
      state = '${parentLabel[S['open_by']] ?? 'Bố'} đã mở máy cả hôm nay (đến 0:00).';
    } else if (S['on'] != true) {
      state = 'Chưa bật: máy dùng được cả ngày.';
    } else if (extraOn) {
      state = '${parentLabel[S['extra_by']] ?? 'Bố'} cho thêm giờ đến ${when(ex)}.';
    } else if (locked) {
      state = 'Bây giờ ngoài giờ dùng máy: máy khóa${at != null ? ' đến ${when(at)}' : ''}.';
    } else {
      state = 'Bây giờ trong giờ dùng máy.';
    }
    String show(TimeOfDay? t) => t == null ? '--:--' : _s(t);
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('⏰ Giờ dùng máy', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                ),
                Switch(value: on, onChanged: (v) => _edit(() => on = v)),
              ],
            ),
            Text(state),
            for (final (k, n) in schedDays)
              Row(
                children: [
                  SizedBox(
                    width: 36,
                    child: Text(n, style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  TextButton(onPressed: () => _pick(k, true), child: Text(show(win[k]!.$1))),
                  const Text('→'),
                  TextButton(onPressed: () => _pick(k, false), child: Text(show(win[k]!.$2))),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Không dùng cả ngày',
                    icon: const Icon(Icons.block, size: 18),
                    onPressed: () => _edit(() => win[k] = (null, null)),
                  ),
                ],
              ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: () => _edit(() {
                    for (final k in [2, 3, 4, 5]) {
                      win[k] = win[1]!;
                    }
                  }),
                  child: const Text('T2 → T3…T6'),
                ),
                FilledButton(onPressed: _save, child: const Text('Lưu')),
              ],
            ),
            const Text(
              'Ngoài giờ này máy tự khóa (theo đồng hồ của máy, cả khi mất mạng). Để trống một ngày = không dùng cả '
              'ngày. Khi khóa, con vẫn nghe được cuộc gọi của bố mẹ; gọi xong máy khóa lại.',
              style: TextStyle(color: Colors.grey),
            ),
            const Divider(),
            Row(
              children: [
                DropdownButton<int>(
                  value: extra,
                  onChanged: (v) => setState(() => extra = v ?? 30),
                  items: const [
                    DropdownMenuItem(value: 15, child: Text('15 phút')),
                    DropdownMenuItem(value: 30, child: Text('30 phút')),
                    DropdownMenuItem(value: 60, child: Text('1 giờ')),
                    DropdownMenuItem(value: 120, child: Text('2 giờ')),
                  ],
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(onPressed: () => _extra(extra), child: const Text('➕ Cho thêm giờ')),
                if (extraOn) TextButton(onPressed: () => _extra(0), child: const Text('Thôi')),
              ],
            ),
            Row(
              children: [
                open
                    ? OutlinedButton(onPressed: () => _openToday(false), child: const Text('Thôi mở cả hôm nay'))
                    : FilledButton.tonal(onPressed: () => _openToday(true), child: const Text('🔓 Mở cả hôm nay')),
              ],
            ),
            const Text(
              'Mở cả hôm nay: mở khóa ngay và bỏ qua giờ dùng máy đến 0:00 đêm nay. Bố mẹ vẫn khóa tay được.',
              style: TextStyle(color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }
}


/// Apps on a child's Android phone that runs as Device Owner: block one, or allow it N minutes a day. The phone
/// applies the rules itself (its own clock and usage data, also offline); a paused app opens again at midnight.
class _AppsCard extends StatefulWidget {
  const _AppsCard({super.key, required this.h, required this.dev});
  final _ParentHomeState h;
  final Map dev;
  @override
  State<_AppsCard> createState() => _AppsCardState();
}

class _AppsCardState extends State<_AppsCard> {
  static const _opts = [('', 'Cho dùng'), ('block', '⛔ Chặn'), ('15', '15 phút/ngày'), ('30', '30 phút/ngày'),
    ('60', '1 giờ/ngày'), ('120', '2 giờ/ngày'), ('180', '3 giờ/ngày')];
  Map<String, dynamic> rules = {'apps': <String, dynamic>{}};
  bool dirty = false, sure = false;
  Object? _seen = const Object();

  void _load() {
    final pol = widget.dev['policy'] as Map?;
    if (dirty || _seen == pol?['at']) return;
    _seen = pol?['at'];
    final r = pol?['rules'] is Map ? Map<String, dynamic>.from(pol!['rules']) : <String, dynamic>{};
    rules = {
      'apps': Map<String, dynamic>.from(r['apps'] as Map? ?? {}),
      'no_install': r['no_install'] == true,
      'no_debug': r['no_debug'] == true,
    };
  }

  void _edit(VoidCallback f) => setState(() {
    f();
    dirty = true;
  });

  Future<void> _save(Map r) async {
    if (widget.h.needKey()) return;
    try {
      await widget.h.api.policy(widget.dev['id'], r);
      dirty = false;
      widget.h.toast('Đã lưu');
      await widget.h.poll();
    } catch (e) {
      widget.h.toast('$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    _load();
    final apps = [for (final a in (widget.dev['status']?['apps'] as List? ?? [])) if (a['keep'] != true) a as Map];
    final A = rules['apps'] as Map<String, dynamic>;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('📱 Ứng dụng trên điện thoại', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            const Text(
              'Chặn hẳn, hoặc cho dùng bao lâu mỗi ngày. Hết giờ thì ứng dụng tạm dừng đến 0:00; điện thoại tự làm '
              'theo đồng hồ của nó, cả khi mất mạng.',
              style: TextStyle(color: Colors.grey),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: rules['no_install'] == true,
              onChanged: (v) => _edit(() => rules['no_install'] = v == true),
              title: const Text('Con không tự cài hay gỡ ứng dụng'),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: rules['no_debug'] == true,
              onChanged: (v) => _edit(() => rules['no_debug'] = v == true),
              title: const Text('Chặn tùy chọn nhà phát triển (USB)'),
            ),
            if (apps.isEmpty) const Text('Chưa có danh sách ứng dụng.', style: TextStyle(color: Colors.grey)),
            for (final a in apps)
              Builder(builder: (_) {
                final r = A[a['pkg']] as Map?;
                final v = r?['block'] == true ? 'block' : r?['min'] != null ? '${r!['min']}' : '';
                final opts = [..._opts, if (!_opts.any((o) => o.$1 == v)) (v, '$v phút/ngày')];
                return Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${a['off'] == true ? '⏸ ' : ''}${a['app']}'),
                          if ((a['sec'] ?? 0) > 0)
                            Text('hôm nay ${dur(a['sec'])}', style: const TextStyle(color: Colors.grey, fontSize: 12)),
                        ],
                      ),
                    ),
                    DropdownButton<String>(
                      value: v,
                      onChanged: (x) => _edit(() {
                        if (x == null || x.isEmpty) {
                          A.remove(a['pkg']);
                        } else {
                          A[a['pkg']] = x == 'block' ? {'block': true} : {'min': int.parse(x)};
                        }
                      }),
                      items: [for (final (k, n) in opts) DropdownMenuItem(value: k, child: Text(n))],
                    ),
                  ],
                );
              }),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(onPressed: () => _save(rules), child: const Text('Lưu')),
                OutlinedButton(
                  onPressed: () async {
                    if (!sure) {
                      setState(() => sure = true);
                      Future.delayed(const Duration(seconds: 5), () => mounted ? setState(() => sure = false) : null);
                      return;
                    }
                    setState(() => sure = false);
                    await _save({'release': true});
                  },
                  child: Text(sure ? 'Bấm lần nữa: gỡ hết quy định' : 'Thôi quản lý điện thoại'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
