// Gọi điện - Nhắn tin con — one app, two modes:
// - the child's phone (Android / iPhone): pair by scanning the QR from "Thêm máy của con"; then the phone
//   receives messages (read aloud), tasks, calls and the lock like the child's computer does
// - a parent's phone (lib/parent/): pair by the QR from "Ứng dụng điện thoại của bố mẹ" (or a setup/invite
//   code); the same features as the parents' web app, and a child's call rings like a phone call
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:kt_device/kt_device.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';

import 'agent.dart';
import 'call.dart';
import 'config.dart';
import 'e2e.dart';
import 'files.dart';
import 'notify.dart';
import 'parent/home.dart';
import 'parent/watch.dart';
import 'relay.dart';

// ---------------------------------------------------------------- Android background service
@pragma('vm:entry-point')
void startCallback() => FlutterForegroundTask.setTaskHandler(AgentTask());

class AgentTask extends TaskHandler {
  Agent? agent;
  ParentWatch? watch;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    final cfg = await Config.load();
    if (cfg == null) return;
    if (cfg.parent) {
      watch = ParentWatch(cfg);
      await watch!.start();
    } else {
      agent = Agent(cfg);
      await agent!.start();
    }
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    agent?.reconcileLock();
    agent?.applyApps();   // every 30 s: apps that reached their daily time get paused
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    watch?.stop();
    await agent?.stop();
  }

  @override
  void onNotificationPressed() => FlutterForegroundTask.launchApp('/');
}

Future<void> restartService() async {
  if (await FlutterForegroundTask.isRunningService) await FlutterForegroundTask.stopService();
  await startService();
}

Future<void> startService() async {
  final parent = (await Config.load())?.parent ?? false;
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'agent',
      channelName: 'Đang chạy',
      channelDescription: 'Giữ kết nối để nhận tin và cuộc gọi của bố mẹ',
      channelImportance: NotificationChannelImportance.LOW,
      priority: NotificationPriority.LOW,
      onlyAlertOnce: true,
    ),
    iosNotificationOptions: const IOSNotificationOptions(showNotification: false),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: parent
          ? ForegroundTaskEventAction.nothing()
          : ForegroundTaskEventAction.repeat(2000), // re-lock quickly while locked
      autoRunOnBoot: true,
      autoRunOnMyPackageReplaced: true,
      allowWakeLock: true,
      allowWifiLock: true,
    ),
  );
  if (await FlutterForegroundTask.isRunningService) return;
  await FlutterForegroundTask.startService(
    serviceId: 7,
    serviceTypes: [ForegroundServiceTypes.specialUse],
    notificationTitle: 'Gọi điện - Nhắn tin con',
    notificationText: parent ? 'Nhận tin nhắn và cuộc gọi của các con' : 'Bố mẹ nhắn tin và gọi được cho con',
    callback: startCallback,
  );
}

// ---------------------------------------------------------------- app
Agent? localAgent; // iOS: the agent runs with the app

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final cfg = await Config.load();
  runApp(KidsApp(cfg: cfg));
}

class KidsApp extends StatefulWidget {
  const KidsApp({super.key, this.cfg});
  final Config? cfg;
  @override
  State<KidsApp> createState() => _KidsAppState();
}

class _KidsAppState extends State<KidsApp> {
  Config? cfg;

  @override
  void initState() {
    super.initState();
    cfg = widget.cfg;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Gọi điện - Nhắn tin con',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: const Color(0xff1a7f37), useMaterial3: true),
      home: cfg == null
          ? SetupScreen(onPaired: (c) => setState(() => cfg = c))
          : cfg!.parent
          ? ParentHome(
              key: ValueKey(cfg!.key), // a new family key: start over with it
              cfg: cfg!,
              onUnpaired: () => setState(() => cfg = null),
              onConfig: (c) {
                setState(() => cfg = c);
                if (Platform.isAndroid) restartService();
              },
              startService: startService,
            )
          : Home(cfg: cfg!, onUnpaired: () => setState(() => cfg = null)),
    );
  }
}

// ---------------------------------------------------------------- pairing
class SetupScreen extends StatefulWidget {
  const SetupScreen({super.key, required this.onPaired});
  final void Function(Config) onPaired;
  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _code = TextEditingController();
  final _url = TextEditingController(text: 'https://'), _invite = TextEditingController(), _key = TextEditingController();
  String _who = 'bo';
  bool _scan = false, _busy = false;
  String _err = '';

  /// A parent without a QR: the relay address and the setup code (first parent) or an invite code.
  Future<void> _parentByCode() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _err = '';
    });
    try {
      final url = _url.text.trim().replaceAll(RegExp(r'/+$'), '');
      if (!url.startsWith('https://')) throw const FormatException('Địa chỉ relay phải bắt đầu bằng https://');
      final key = _key.text.trim().isEmpty ? null : _key.text.trim();
      if (key != null) E2E(key);
      final r = await Relay(
        Config(url: url, token: ''),
      ).post('/auth/app', {'code': _invite.text.trim(), 'who': _who, 'name': Platform.isIOS ? 'iPhone' : 'Android'});
      final c = Config(url: url, token: r['token'], key: key, name: _who == 'me' ? 'Mẹ' : 'Bố', role: 'parent', who: _who);
      await c.save();
      widget.onPaired(c);
    } catch (e) {
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pair(String code) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _err = '';
      _scan = false;
    });
    try {
      final c = Config.parse(code);
      if (c.parent) {
        await Relay(c).get('/api/devices'); // checks the app token
      } else {
        await Relay(c).post('/agent/sync', {'outbox': [], 'msg_since': 0}); // checks the agent token
      }
      await c.save();
      widget.onPaired(c);
    } catch (e) {
      setState(() => _err = e is RelayError && e.status == 401 ? 'Mã đã bị thu hồi hoặc không đúng' : '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Gọi điện - Nhắn tin con')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text('Ghép điện thoại này', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          const Text('Điện thoại của con: trên ứng dụng của bố mẹ, Cài đặt → Thêm máy của con → Tạo mã cài, rồi quét mã QR.'),
          const SizedBox(height: 6),
          const Text(
            'Điện thoại của bố mẹ: trên trang web đã đăng nhập, Cài đặt → Ứng dụng điện thoại của bố mẹ → Tạo mã, '
            'rồi quét mã QR. Chưa có trang web? Dùng mã thiết lập ở dưới.',
          ),
          const SizedBox(height: 16),
          if (_scan)
            SizedBox(
              height: 320,
              child: MobileScanner(
                onDetect: (cap) {
                  final v = cap.barcodes.map((b) => b.rawValue).whereType<String>().where((s) => s.startsWith('kidstalk:'));
                  if (v.isNotEmpty) _pair(v.first);
                },
              ),
            )
          else
            FilledButton.icon(
              onPressed: _busy ? null : () => setState(() => _scan = true),
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Quét mã QR'),
            ),
          const SizedBox(height: 24),
          TextField(
            controller: _code,
            decoration: const InputDecoration(labelText: 'Hoặc dán mã (kidstalk:…)'),
            maxLines: 3,
          ),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: _busy ? null : () => _pair(_code.text), child: const Text('Ghép')),
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_err.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(_err, style: const TextStyle(color: Colors.red)),
            ),
          const SizedBox(height: 24),
          ExpansionTile(
            title: const Text('Bố mẹ: đăng nhập bằng mã thiết lập / mã mời'),
            childrenPadding: const EdgeInsets.symmetric(horizontal: 4),
            children: [
              TextField(
                controller: _url,
                decoration: const InputDecoration(labelText: 'Địa chỉ relay (https://kids-talk.<tên>.workers.dev)'),
              ),
              TextField(
                controller: _invite,
                decoration: const InputDecoration(labelText: 'SETUP_CODE (lần đầu) hoặc mã mời 6 số'),
              ),
              TextField(
                controller: _key,
                decoration: const InputDecoration(labelText: 'Khóa gia đình (nếu gia đình đã bật mã hoá)'),
              ),
              Row(
                children: [
                  const Text('Tôi là: '),
                  ChoiceChip(label: const Text('Bố'), selected: _who == 'bo', onSelected: (_) => setState(() => _who = 'bo')),
                  const SizedBox(width: 8),
                  ChoiceChip(label: const Text('Mẹ'), selected: _who == 'me', onSelected: (_) => setState(() => _who = 'me')),
                ],
              ),
              const SizedBox(height: 8),
              OutlinedButton(onPressed: _busy ? null : _parentByCode, child: const Text('Đăng nhập')),
              const SizedBox(height: 12),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- home
class Home extends StatefulWidget {
  const Home({super.key, required this.cfg, required this.onUnpaired});
  final Config cfg;
  final VoidCallback onUnpaired;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  final _inbox = ReceivePort();
  late final CallController call = CallController(widget.cfg);
  Map<String, dynamic> s = {};
  int tab = 0;
  StreamSubscription? _ck;
  Timer? _hello;
  bool? _admin; // Android: device admin granted, so the parents' lock locks the phone (not only this app)

  Future<void> _checkAdmin() async {
    if (!Platform.isAndroid) return;
    final a = await KtDevice.adminActive();
    if (mounted && a != _admin) setState(() => _admin = a);
  }

  /// Right after pairing (and at every start until granted): without device admin Android does not let the app
  /// lock the phone, and the parents' lock only covers this app.
  Future<void> _askAdmin() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('🔒 Cho phép bố mẹ khóa điện thoại'),
        content: const Text(
          'Android chỉ cho ứng dụng khóa điện thoại khi được bật quyền "quản trị thiết bị". '
          'Chưa bật thì khi bố mẹ khóa, chỉ ứng dụng này bị khóa chứ điện thoại vẫn dùng được.\n\n'
          'Quyền này chỉ dùng để khóa màn hình, không xoá gì.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Để sau')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Cho phép')),
        ],
      ),
    );
    if (ok == true) await KtDevice.requestAdmin();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    IsolateNameServer.removePortNameMapping(uiPort);
    IsolateNameServer.registerPortWithName(_inbox.sendPort, uiPort);
    _inbox.listen((m) => _onEvent(Map<String, dynamic>.from(m as Map)));
    call.addListener(() => setState(() {}));
    _boot();
  }

  Future<void> _boot() async {
    final notes = Notes();
    await notes.init(
      onTap: (r) {
        if ((r.payload ?? '').startsWith('call:') && r.actionId != 'decline') {
          call.incoming(r.payload!.substring(5), auto: r.actionId == 'answer');
        } else if (r.actionId == null || r.actionId == 'open') {
          setState(() => tab = 0);
        }
        onNotificationAction(r);
      },
    );
    await notes.requestPermission();
    if (Platform.isAndroid) {
      await Permission.microphone.request();
      await startService();
      await _checkAdmin();
      if (_admin == false && mounted) await _askAdmin();
    } else {
      _ck = FlutterCallkitIncoming.onEvent.listen(_onCallKit);
      if (localAgent == null) {
        localAgent = Agent(widget.cfg);
        await localAgent!.start();
      }
      await _callKitAtLaunch();
    }
    final launched = await notes.launchedBy();
    if ((launched?.payload ?? '').startsWith('call:') && launched!.actionId != 'decline') {
      call.incoming(launched.payload!.substring(5), auto: launched.actionId == 'answer');
    }
    // The agent may still be starting (the service just started): say hello until it answers.
    _hello = Timer.periodic(const Duration(milliseconds: 700), (t) {
      if (toAgent({'cmd': 'hello'}) && s.isNotEmpty) t.cancel();
    });
  }

  // iOS: CallKit (a VoIP push while the app was closed, or showCallKit while it is open)
  Future<void> _callKitAtLaunch() async {
    final calls = await FlutterCallkitIncoming.activeCalls();
    if (calls.isNotEmpty) {
      final extra = Map<String, dynamic>.from((calls.first as Map)['extra'] ?? {});
      if (extra['call'] != null && (calls.first as Map)['isAccepted'] == true) call.incoming(extra['call'], auto: true);
    }
  }

  void _onCallKit(CallEvent? e) {
    String? idOf(CallKitParams p) => (p.extra ?? const {})['call'] as String?;
    switch (e) {
      case CallEventActionDidUpdateDevicePushTokenVoip():
        toAgent({'cmd': 'push'}); // PushKit gave the token after the agent registered: send it
      case CallEventActionCallAccept(:final callKitParams):
        final id = idOf(callKitParams);
        if (id != null) call.incoming(id, auto: true);
      case CallEventActionCallDecline(:final callKitParams):
        final id = idOf(callKitParams);
        if (id != null) Relay(widget.cfg).post('/agent/call/$id/end', {}).catchError((_) => <String, dynamic>{});
      case CallEventActionCallEnded(:final callKitParams):
        final id = idOf(callKitParams);
        if (id != null && call.id == id) call.hangup();
      default:
    }
  }

  void _onEvent(Map<String, dynamic> m) {
    if (m['evt'] == 'state') {
      setState(() => s = Map<String, dynamic>.from(m['state']));
      final c = s['call'];
      // A ringing call seen by the agent while this screen is open (Android opens /call too).
      if (Platform.isAndroid && c is Map && c['dir'] == 'down' && c['state'] == 'ringing' && !call.busy && _wantCall(c)) {
        call.incoming(c['id'], auto: c['auto'] == 1);
      }
    } else if (m['evt'] == 'call') {
      final c = Map<String, dynamic>.from(m['call']);
      call.incoming(c['id'], auto: c['auto'] == 1);
    }
  }

  final _seenCalls = <String>{};
  bool _wantCall(Map c) => _seenCalls.add(c['id']);

  @override
  void didChangeAppLifecycleState(AppLifecycleState st) {
    if (st == AppLifecycleState.resumed) {
      toAgent({'cmd': 'sync'});
      _checkAdmin();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hello?.cancel();
    _ck?.cancel();
    _inbox.close();
    IsolateNameServer.removePortNameMapping(uiPort);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (call.mode != 'idle') return CallScreen(c: call);
    final lock = Map<String, dynamic>.from(s['lock'] ?? {});
    if (lock['on'] == true) return LockScreen(lock: lock);
    final pages = [
      ChatPage(s: s, cfg: widget.cfg),
      TasksPage(s: s),
      SettingsPage(cfg: widget.cfg, onUnpaired: widget.onUnpaired),
    ];
    return Scaffold(
      appBar: AppBar(
        title: Text(['Tin nhắn', 'Việc cần làm', 'Cài đặt'][tab]),
        actions: [
          if (s.isNotEmpty && s['online'] != true)
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: Icon(Icons.cloud_off, color: Colors.orange),
            ),
          PopupMenuButton<String>(
            tooltip: 'Gọi bố mẹ',
            icon: const Icon(Icons.call, color: Color(0xff1a7f37)),
            onSelected: (to) => call.outgoing(to),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'me', child: Text('📞 Gọi Mẹ')),
              PopupMenuItem(value: 'bo', child: Text('📞 Gọi Bố')),
              PopupMenuItem(value: 'both', child: Text('📞 Gọi cả Bố và Mẹ')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (_admin == false)
            Material(
              color: const Color(0xffffe1e1),
              child: ListTile(
                leading: const Icon(Icons.lock_open, color: Colors.red),
                title: const Text('Bố mẹ chưa khóa được điện thoại này'),
                subtitle: const Text('Bấm để bật "Cho phép khóa máy"'),
                onTap: KtDevice.requestAdmin,
              ),
            ),
          Expanded(child: pages[tab]),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.chat), label: 'Tin nhắn'),
          NavigationDestination(icon: Icon(Icons.checklist), label: 'Việc'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'Cài đặt'),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- lock screen
class LockScreen extends StatelessWidget {
  const LockScreen({super.key, required this.lock});
  final Map<String, dynamic> lock;

  @override
  Widget build(BuildContext context) {
    final by = parentName[lock['by']] ?? 'Bố mẹ';
    final until = lock['until'] as int?;
    String t = '';
    if (until != null) {
      final d = DateTime.fromMillisecondsSinceEpoch(until);
      t = ' đến ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    }
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: const Color(0xff0d1b2a),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('🔒', style: TextStyle(fontSize: 80)),
                const SizedBox(height: 16),
                Text(
                  lock['why'] == 'sched' ? 'Hết giờ dùng điện thoại$t' : '$by đã khóa điện thoại$t',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 24),
                ),
                const SizedBox(height: 12),
                if ((lock['msg'] as String?)?.isNotEmpty == true)
                  Text(
                    lock['msg'],
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 18),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- chat
class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.s, required this.cfg});
  final Map<String, dynamic> s;
  final Config cfg;
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _text = TextEditingController();
  final _rec = AudioRecorder();
  final _player = AudioPlayer();
  late final _relay = Relay(widget.cfg);
  late final _e2e = E2E(widget.cfg.key);
  bool _recording = false;
  DateTime? _recStart;
  String? _playing;
  int _readUpto = 0;

  @override
  void dispose() {
    _rec.dispose();
    _player.dispose();
    super.dispose();
  }

  void _markRead(List msgs) {
    // where().lastOrNull, not lastWhere(orElse: () => null): the list is a List<Map>, so null fails at runtime
    final last = msgs.where((m) => parentName.containsKey(m['sender']) && m['id'] != null && m['read_at'] == null).lastOrNull;
    if (last != null && last['id'] > _readUpto) {
      _readUpto = last['id'];
      toAgent({'cmd': 'read', 'upto': _readUpto});
    }
  }

  Future<void> _recordStart() async {
    if (!await _rec.hasPermission()) return;
    final dir = (await getApplicationSupportDirectory()).path;
    final p = '$dir/rec-${DateTime.now().millisecondsSinceEpoch}.wav';
    await _rec.start(const RecordConfig(encoder: AudioEncoder.wav, sampleRate: 16000, numChannels: 1), path: p);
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
    if (p == null) return;
    if (!send || ms < 700) {
      await File(p).delete().catchError((_) => File(p));
      return;
    }
    toAgent({'cmd': 'voice', 'path': p, 'ms': ms});
  }

  Future<void> _play(Map m) async {
    final key = m['audio'] as String?;
    final local = m['local_audio'] as String?;
    final tag = key ?? local!;
    if (_playing == tag) {
      await _player.stop();
      setState(() => _playing = null);
      return;
    }
    setState(() => _playing = tag);
    final dir = (await getApplicationSupportDirectory()).path;
    final p = local ?? await fetchVoice(_relay, _e2e, dir, key!);
    if (p == null) {
      setState(() => _playing = null);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Không mở được tin nhắn thoại')));
      return;
    }
    await _player.play(DeviceFileSource(p));
    _player.onPlayerComplete.first.then((_) => mounted ? setState(() => _playing = null) : null);
  }

  Future<void> _attach() async {
    try {
      final f = await pickAttachment(context);
      if (f == null) return;
      // The agent (another isolate on Android) uploads it from the app's folder, also after a restart.
      final dir = (await getApplicationSupportDirectory()).path;
      final p = '$dir/out/${DateTime.now().millisecondsSinceEpoch}-${safeName(f.name)}';
      await File(p).parent.create(recursive: true);
      await File(p).writeAsBytes(f.bytes, flush: true);
      toAgent({'cmd': 'file', 'path': p, 'name': f.name, 'kind': f.kind, 'size': f.bytes.length});
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${e is Exception ? e.toString().replaceFirst('Exception: ', '') : e}')));
    }
  }

  Widget _file(Map m) {
    final local = m['local_file'] as String?;
    final key = m['file'] as String?;
    final err = m['file_error'] as String?;
    final view = FileView(
      key: ValueKey(local ?? key),
      kind: m['file_kind'] == 'img' ? 'img' : 'file',
      name: (m['file_name'] as String?) ?? 'tep',
      size: m['file_size'] as int?,
      note: err != null ? '⚠ Không gửi được: $err' : null,
      load: () async => local ?? await fetchFile(_relay, _e2e, (await getApplicationSupportDirectory()).path, key!, m['file_name']),
    );
    if (err == null) return view;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        view,
        TextButton(onPressed: () => toAgent({'cmd': 'file_drop', 'cid': m['cid']}), child: const Text('Xoá')),
      ],
    );
  }

  Widget _bubble(Map m) {
    final me = m['sender'] == 'con';
    final he = m['sender'] == 'he';
    final who = parentName[m['sender']];
    final hasAudio = m['audio'] != null || m['local_audio'] != null;
    final t = DateTime.fromMillisecondsSinceEpoch((m['created_at'] ?? 0) as int);
    final time = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (he) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Center(
          child: Text(
            '${m['body']} · $time',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.grey, fontSize: 13),
          ),
        ),
      );
    }
    return Align(
      alignment: me ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.78),
        decoration: BoxDecoration(
          color: me ? const Color(0xffd8f5dc) : const Color(0xffeef1f5),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (who != null) Text(who, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            if (hasAudio)
              TextButton.icon(
                onPressed: () => _play(m),
                icon: Icon(_playing == (m['audio'] ?? m['local_audio']) ? Icons.stop : Icons.play_arrow),
                label: Text('🎤 ${((m['audio_ms'] ?? 0) as num) ~/ 1000} giây'),
              ),
            if (m['file'] != null || m['local_file'] != null) _file(m),
            if ((m['body'] as String?)?.isNotEmpty == true) Text(m['body'], style: const TextStyle(fontSize: 17)),
            Text('$time${m['pending'] == true && m['file_error'] == null ? ' · đang gửi' : ''}', style: const TextStyle(fontSize: 11, color: Colors.grey)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final msgs = (widget.s['messages'] as List? ?? []).reversed.toList();
    _markRead(widget.s['messages'] as List? ?? []);
    final rp = widget.s['repeat'] as Map?;
    return Column(
      children: [
        if (rp != null)
          MaterialBanner(
            content: Text('🔁 ${rp['name']} nhắn: ${rp['body']} (đã phát ${rp['n']} lần)'),
            actions: [
              FilledButton(onPressed: () => toAgent({'cmd': 'stop_repeat'}), child: const Text('⏸ Dừng phát')),
            ],
          ),
        Expanded(
          child: msgs.isEmpty
              ? const Center(child: Text('Chưa có tin nhắn'))
              : ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: msgs.length,
                  itemBuilder: (_, i) => _bubble(msgs[i]),
                ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              for (final q in [...quick.values, 'Con đang làm bài', 'Con về ngay ạ'])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(label: Text(q), onPressed: () => toAgent({'cmd': 'send', 'text': q})),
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
                            hintText: 'Nhắn bố mẹ…',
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
                IconButton.filled(
                  icon: const Icon(Icons.send),
                  onPressed: () {
                    if (_text.text.trim().isEmpty) return;
                    toAgent({'cmd': 'send', 'text': _text.text});
                    _text.clear();
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- tasks
class TasksPage extends StatelessWidget {
  const TasksPage({super.key, required this.s});
  final Map<String, dynamic> s;

  String _due(int? ms) {
    if (ms == null) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '⏰ ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')} ${d.day}/${d.month}';
  }

  Future<void> _add(BuildContext context) async {
    final c = TextEditingController();
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Thêm việc'),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Việc con sẽ làm'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Hủy')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Thêm')),
        ],
      ),
    );
    if (title != null && title.trim().isNotEmpty) toAgent({'cmd': 'task_add', 'title': title.trim()});
  }

  @override
  Widget build(BuildContext context) {
    final tasks = s['tasks'] as List? ?? [];
    return Scaffold(
      floatingActionButton: FloatingActionButton(onPressed: () => _add(context), child: const Icon(Icons.add)),
      body: tasks.isEmpty
          ? const Center(child: Text('Chưa có việc nào'))
          : ListView(
              children: [
                for (final t in tasks)
                  CheckboxListTile(
                    value: t['done_at'] != null,
                    onChanged: (v) => toAgent({'cmd': 'task_done', 'id': t['id'], 'done': v == true}),
                    title: Text(
                      t['title'] ?? '',
                      style: TextStyle(decoration: t['done_at'] != null ? TextDecoration.lineThrough : null, fontSize: 17),
                    ),
                    subtitle: Text(
                      [
                        _due(t['due_at'] as int?),
                        t['created_by'] == 'con' ? 'con tự thêm' : 'của ${parentName[t['created_by']] ?? 'bố mẹ'}',
                      ].where((x) => x.isNotEmpty).join(' · '),
                    ),
                    secondary: t['created_by'] == 'con'
                        ? IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => toAgent({'cmd': 'task_del', 'id': t['id']}),
                          )
                        : null,
                  ),
              ],
            ),
    );
  }
}

// ---------------------------------------------------------------- settings / permissions
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.cfg, required this.onUnpaired});
  final Config cfg;
  final VoidCallback onUnpaired;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> with WidgetsBindingObserver {
  Map<String, bool> p = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final r = <String, bool>{'notif': await Permission.notification.isGranted, 'mic': await Permission.microphone.isGranted};
    if (Platform.isAndroid) {
      r['battery'] = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
      r['overlay'] = await FlutterForegroundTask.canDrawOverlays;
      r['usage'] = await KtDevice.usageAccess();
      r['admin'] = await KtDevice.adminActive();
      r['owner'] = await KtDevice.owner();
    }
    if (mounted) setState(() => p = r);
  }

  Widget _perm(String k, String title, String sub, Future<void> Function() fix) => ListTile(
    leading: Icon(p[k] == true ? Icons.check_circle : Icons.error_outline, color: p[k] == true ? Colors.green : Colors.orange),
    title: Text(title),
    subtitle: Text(sub),
    trailing: p[k] == true
        ? null
        : TextButton(onPressed: () async => {await fix(), await _check()}, child: const Text('Cho phép')),
  );

  Future<void> _unpair() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Gỡ ghép nối?'),
        content: const Text('Điện thoại sẽ không nhận tin của bố mẹ nữa. Bố mẹ sẽ thấy máy này mất kết nối.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Thôi')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Gỡ')),
        ],
      ),
    );
    if (ok != true) return;
    if (Platform.isAndroid) await FlutterForegroundTask.stopService();
    await localAgent?.stop();
    localAgent = null;
    await Config.clear();
    widget.onUnpaired();
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        ListTile(
          leading: const Icon(Icons.child_care),
          title: Text('Máy của ${widget.cfg.name}'),
          subtitle: Text(
            '${Uri.parse(widget.cfg.url).host}\n${widget.cfg.key != null ? '🔒 Mã hoá đầu-cuối: bật' : '🔓 Chưa mã hoá'}',
          ),
          isThreeLine: true,
        ),
        const Divider(),
        _perm('notif', 'Thông báo', 'Để hiện tin nhắn và cuộc gọi', () async => Notes().requestPermission()),
        if (Platform.isAndroid)
          ListTile(
            leading: const Icon(Icons.fullscreen),
            title: const Text('Cuộc gọi toàn màn hình'),
            subtitle: const Text('Android 14+: để cuộc gọi hiện cả khi màn hình đang khóa'),
            trailing: TextButton(onPressed: () => Notes().requestFullScreen(), child: const Text('Mở')),
          ),
        _perm('mic', 'Micro', 'Để gọi điện và gửi tin nhắn thoại', () async => Permission.microphone.request()),
        if (Platform.isAndroid) ...[
          _perm(
            'battery',
            'Chạy nền',
            'Không tối ưu pin, để không bị tắt khi màn hình tắt',
            () async => FlutterForegroundTask.requestIgnoreBatteryOptimization(),
          ),
          _perm(
            'overlay',
            'Hiện trên ứng dụng khác',
            'Để tự mở màn hình cuộc gọi',
            () async => FlutterForegroundTask.openSystemAlertWindowSettings(),
          ),
          _perm(
            'usage',
            'Truy cập dữ liệu sử dụng',
            'Để bố mẹ thấy con đang dùng ứng dụng gì, bao lâu',
            KtDevice.openUsageAccess,
          ),
          _perm('admin', 'Cho phép khóa máy', 'Để bố mẹ khóa điện thoại từ xa', KtDevice.requestAdmin),
          ListTile(
            leading: Icon(p['owner'] == true ? Icons.verified_user : Icons.info_outline,
                color: p['owner'] == true ? Colors.green : Colors.grey),
            title: const Text('Bố mẹ quản lý ứng dụng'),
            subtitle: Text(p['owner'] == true
                ? 'Đang bật: bố mẹ đặt giờ cho từng ứng dụng. Ứng dụng này không gỡ được.'
                : 'Chưa bật (bố mẹ cài một lần bằng máy tính, xem hướng dẫn)'),
          ),
        ],
        if (Platform.isIOS)
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('Trên iPhone'),
            subtitle: Text(
              'iPhone không cho ứng dụng khóa máy, xem ứng dụng đang mở hay chạy nền. '
              'Tin nhắn đến bằng thông báo; mở ứng dụng để nghe đọc to. Cuộc gọi đổ chuông như cuộc gọi thường.',
            ),
          ),
        const Divider(),
        // Managed by the parents: only they end it (their app: "Thôi quản lý"), not an unpair from here.
        if (p['owner'] != true)
          ListTile(
            leading: const Icon(Icons.link_off),
            title: const Text('Gỡ ghép nối'),
            subtitle: const Text('Giữ lâu để gỡ'),
            onLongPress: _unpair,
          ),
        const ListTile(
          title: Text('Phiên bản $agentVersion', style: TextStyle(color: Colors.grey)),
        ),
      ],
    );
  }
}
