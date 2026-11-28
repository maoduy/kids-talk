// The pairing: relay URL, this phone's token, the family key and a name. It comes from a QR code made by
// the parents' web app: "kidstalk:" + base64url(JSON {u, t, k, n, r?, w?}).
//  - child's phone ("Thêm máy của con"): t = agent token, n = the child's name
//  - parent's phone ("Ứng dụng điện thoại của bố mẹ"): r = p, t = pt_… app token, w = bo | me
// Kept in the app's private files (config.json), read by the background service and the screen alike.
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'e2e.dart';

class Config {
  Config({required this.url, required this.token, this.key, this.name = 'Con', this.role = 'kid', this.who = 'bo'});

  final String url;
  final String token;
  final String? key;
  final String name;
  final String role; // 'kid' | 'parent'
  final String who; // parent mode: 'bo' | 'me'

  bool get parent => role == 'parent';

  Config copyWith({String? key, bool clearKey = false}) =>
      Config(url: url, token: token, key: clearKey ? null : (key ?? this.key), name: name, role: role, who: who);

  static Config parse(String code) {
    var s = code.trim();
    if (!s.startsWith('kidstalk:')) throw const FormatException('Mã không đúng (phải bắt đầu bằng kidstalk:)');
    final j = jsonDecode(utf8.decode(unb64u(s.substring(9)))) as Map<String, dynamic>;
    final url = (j['u'] as String? ?? '').replaceAll(RegExp(r'/+$'), '');
    final tok = j['t'] as String? ?? '';
    if (!url.startsWith('https://') || tok.length < 20) throw const FormatException('Mã thiếu địa chỉ hoặc token');
    final key = j['k'] as String?;
    if (key != null) E2E(key); // throws on a bad key
    final parent = j['r'] == 'p';
    return Config(
      url: url,
      token: tok,
      key: key,
      name: (j['n'] as String?) ?? (parent ? 'Bố' : 'Con'),
      role: parent ? 'parent' : 'kid',
      who: j['w'] == 'me' ? 'me' : 'bo',
    );
  }

  Map<String, dynamic> toJson() => {'url': url, 'token': token, 'key': key, 'name': name, 'role': role, 'who': who};

  static Future<File> _file() async => File('${(await getApplicationSupportDirectory()).path}/config.json');

  static Future<Config?> load() async {
    try {
      final j = jsonDecode(await (await _file()).readAsString()) as Map<String, dynamic>;
      return Config(
        url: j['url'],
        token: j['token'],
        key: j['key'],
        name: j['name'] ?? 'Con',
        role: j['role'] ?? 'kid',
        who: j['who'] ?? 'bo',
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save() async {
    final f = await _file();
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode(toJson()), flush: true);
  }

  static Future<void> clear() async {
    final f = await _file();
    if (await f.exists()) await f.delete();
  }
}
