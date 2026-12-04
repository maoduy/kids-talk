// Parent mode: the /api/* calls of the parents' web app (worker/public/app.js), with the app token
// ("pt_…") instead of the passkey cookie, and the same family-key encryption (crypto.js).
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../config.dart';
import '../e2e.dart';
import '../relay.dart';
import '../sched.dart';

const parentLabel = {'bo': 'Bố', 'me': 'Mẹ'};
const unreadText = '🔒 Không đọc được: điện thoại này chưa có khóa gia đình (Cài đặt → Mã hóa)';

class ParentApi {
  ParentApi(this.cfg) : relay = Relay(cfg), e2e = E2E(cfg.key);

  final Config cfg;
  final Relay relay;
  final E2E e2e;
  final _plain = <String, String>{};

  Future<String?> _open(String? s) async {
    if (s == null || !E2E.isEnc(s)) return s;
    if (_plain.containsKey(s)) return _plain[s];
    final p = await e2e.decText(s);
    if (p != null) _plain[s] = p;
    return p;
  }

  /// /api/state, decrypted like openState() in app.js. dev: 'all' or one child's id.
  /// live: the screen is open, so the relay asks the child's device for a fresh status.
  Future<Map<String, dynamic>> state({String dev = 'all', int since = 0, bool live = false}) async {
    final j = await relay.get('/api/state?dev=${Uri.encodeComponent(dev)}${since > 0 ? '&since=$since' : ''}${live ? '&live=1' : ''}');
    for (final m in j['messages'] as List) {
      m['sealed'] = E2E.isEnc(m['body']);
      final p = await _open(m['body'] as String?);
      m['unread'] = p == null;
      m['body'] = p ?? unreadText;
      if (m['file'] != null) m['file_name'] = await _open(m['file_name'] as String?) ?? '🔒 tệp';
    }
    for (final t in j['tasks'] as List) {
      t['title'] = await _open(t['title'] as String?) ?? '🔒 (không đọc được)';
    }
    for (final d in j['devices'] as List? ?? []) {
      final st = d['status'];
      if (st is Map && st['e'] is String) {
        final p = await _open(st['e']);
        try {
          if (p != null) st.addAll(jsonDecode(p) as Map);
        } catch (_) {}
        st.remove('e');
      }
      final lock = d['lock'];
      if (lock is Map && lock['msg'] is String && (lock['msg'] as String).isNotEmpty) {
        lock['msg'] = await _open(lock['msg']) ?? '';
      }
      final pol = d['policy'];
      if (pol is Map && pol['p'] is String) {
        final p = await _open(pol['p']);
        try {
          pol['rules'] = p == null ? null : jsonDecode(p);
        } catch (_) {}
      }
    }
    return j;
  }

  /// Once the family has a key, a phone without it must not send plaintext (the relay refuses it anyway).
  bool needKey(Map s) => s['keyFp'] != null && !e2e.on;

  Future<void> send(String text, {required bool speak, required bool repeat, required Object devices}) async =>
      relay.post('/api/message', {'body': await e2e.encText(text), 'speak': speak, 'repeat': repeat, 'devices': devices});

  Future<void> voice(Uint8List wav, int ms, {required bool speak, required bool repeat, required String dev}) async =>
      relay.postBytes(
        '/api/voice?ms=$ms&speak=${speak ? 1 : 0}&repeat=${repeat ? 1 : 0}&dev=${Uri.encodeComponent(dev)}',
        await e2e.encBlob(wav),
        'audio/wav',
      );

  /// A voice clip (decrypted WAV bytes) or null.
  Future<Uint8List?> voiceBytes(String key) async => e2e.decBlob(await relay.bytes('/api/voice/$key'), fromParent: false);

  /// A photo or file to one child ('all': every child). The name is encrypted like a message.
  Future<void> file(Uint8List data, String name, String kind, {required String dev}) async => relay.postBytes(
    '/api/file?dev=${Uri.encodeComponent(dev)}&kind=$kind&size=${data.length}',
    await e2e.encBlob(data),
    'application/octet-stream',
    extra: {'x-name': Uri.encodeComponent(await e2e.encText(name))},
  );

  /// A file's plain bytes, or null (unreadable).
  Future<Uint8List?> fileBytes(String key) async => e2e.decBlob(await relay.bytes('/api/file/$key'), fromParent: false);

  Future<Uint8List?> shotBytes(int id) async => e2e.decBlob(await relay.bytes('/api/shot/$id'), fromParent: false);

  Future<void> addTask(String title, int? due, Object devices) async =>
      relay.post('/api/task', {'title': await e2e.encText(title), 'due_at': due, 'devices': devices});
  Future<void> taskDone(String id, bool done) async => relay.post('/api/task/$id', {'done': done});
  Future<void> taskDelete(String id) async => relay.post('/api/task/$id', {'deleted': true});

  Future<void> lock(String dev, {required int minutes, required String msg}) async => relay.post('/api/lock', {
    'on': true,
    'minutes': minutes,
    'msg': await e2e.encText(msg),
    'devices': [dev],
  });
  Future<void> unlock(String dev) async => relay.post('/api/lock', {
    'on': false,
    'devices': [dev],
  });

  /// Allowed hours: days {"0".."6": [["07:00","21:00"]]} (0 = Sunday); outside them the device locks itself.
  Future<void> schedule(String dev, {required bool on, required Map<String, List> days}) async => relay.post('/api/schedule', {
    'on': on,
    'days': days,
    'devices': [dev],
  });

  /// "Cho thêm giờ": allowed for `minutes` more whatever the schedule (0 = take it back).
  Future<void> extraTime(String dev, int minutes) async => relay.post('/api/schedule/extra', {'device': dev, 'minutes': minutes});

  /// "Mở cả hôm nay": unlock now and ignore the allowed hours until midnight (on: false takes it back).
  Future<void> openToday(String dev, bool on) async => relay.post('/api/open-today', {'device': dev, 'on': on, 'day': ymd(DateTime.now())});

  /// Apps on a child's Android phone that runs as Device Owner: {apps: {pkg: {block: true} | {min: N}}, no_install,
  /// no_debug} or {release: true}. Sealed with the family key.
  Future<void> policy(String dev, Map rules) async =>
      relay.post('/api/policy', {'device': dev, 'p': await e2e.encText(jsonEncode(rules))});

  Future<void> screenshot(String dev) async => relay.post('/api/command', {'kind': 'shot', 'device': dev});

  /// Pair a new child's device: the phone makes the token (the relay stores only its sha-256) and returns
  /// what the child's computer or phone needs.
  Future<Map<String, String>> addDevice(String name) async {
    final slug = _slug(name);
    final id = slug.isEmpty ? 'may-${Random().nextInt(1 << 20).toRadixString(36)}' : slug;
    final tok = b64u(List.generate(32, (_) => Random.secure().nextInt(256)));
    final hash = (await Sha256().hash(utf8.encode(tok))).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await relay.post('/api/device', {'id': id, 'name': name, 'token_hash': hash});
    final pair =
        'kidstalk:${b64u(utf8.encode(jsonEncode({'u': cfg.url, 't': tok, if (cfg.key != null) 'k': cfg.key, 'n': name})))}';
    return {'id': id, 'token': tok, 'pair': pair};
  }

  /// Remove a child's device and its messages, tasks and calls (the relay refuses the family's first device).
  Future<void> deleteDevice(String id) async => relay.post('/api/device/delete', {'id': id});

  static String _slug(String s) {
    const from = 'àáạảãâầấậẩẫăằắặẳẵèéẹẻẽêềếệểễìíịỉĩòóọỏõôồốộổỗơờớợởỡùúụủũưừứựửữỳýỵỷỹđ';
    const to = 'aaaaaaaaaaaaaaaaaeeeeeeeeeeeiiiiiooooooooooooooooouuuuuuuuuuuyyyyyd';
    final b = StringBuffer();
    for (final c in s.toLowerCase().split('')) {
      final i = from.indexOf(c);
      b.write(i >= 0 ? to[i] : c);
    }
    final x = b.toString().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-|-$'), '');
    return x.length > 20 ? x.substring(0, 20) : x;
  }

  /// Turn on encryption with this phone's key (or a new one), as btnE2eOn in app.js.
  Future<void> setKeyFp(String key, {bool replace = false}) async =>
      relay.post('/api/key', {'fp': await E2E.fp(key), 'replace': replace});

  Future<String> invite() async => (await relay.post('/api/invite', {}))['code'] as String;
  Future<List> apps() async => (await relay.get('/api/app-tokens'))['apps'] as List;
  Future<void> revokeApp(String id) async => relay.post('/api/app-token/revoke', {'id': id});
}

String hm(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

String when(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms), t = DateTime.now();
  if (d.year == t.year && d.month == t.month && d.day == t.day) return hm(ms);
  final y = t.subtract(const Duration(days: 1));
  if (d.year == y.year && d.month == y.month && d.day == y.day) return '${hm(ms)} hôm qua';
  return '${hm(ms)} ${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}';
}

String dur(num s) {
  final m = (s / 60).round();
  return m < 60 ? '$m phút' : '${m ~/ 60} giờ${m % 60 > 0 ? ' ${m % 60} ph' : ''}';
}
