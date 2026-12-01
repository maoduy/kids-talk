// HTTP to the family's relay with this phone's token: /agent/* (child mode, agent token) or /api/* (parent
// mode, "pt_…" app token, the same API as the parents' web app).
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'config.dart';

const agentVersion = 'm2';

class RelayError implements Exception {
  RelayError(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}

class Relay {
  Relay(this.cfg);
  final Config cfg;
  final _c = http.Client();

  Map<String, String> get _h => {'authorization': 'Bearer ${cfg.token}', 'user-agent': 'kids-talk-mobile/$agentVersion'};
  Map<String, String> get headers => _h;

  Uri _u(String path) => Uri.parse(cfg.url + path);

  Future<Map<String, dynamic>> _json(http.Response r) async {
    Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      j = {'error': 'HTTP ${r.statusCode}'};
    }
    if (r.statusCode >= 400) throw RelayError(r.statusCode, (j['error'] ?? 'HTTP ${r.statusCode}').toString());
    return j;
  }

  Future<Map<String, dynamic>> get(String path, {Duration timeout = const Duration(seconds: 15)}) async =>
      _json(await _c.get(_u(path), headers: _h).timeout(timeout));

  Future<Map<String, dynamic>> post(String path, Object body, {Duration timeout = const Duration(seconds: 20)}) async => _json(
    await _c.post(_u(path), headers: {..._h, 'content-type': 'application/json'}, body: jsonEncode(body)).timeout(timeout),
  );

  Future<Uint8List> bytes(String path) async {
    final r = await _c.get(_u(path), headers: _h).timeout(const Duration(seconds: 120));
    if (r.statusCode != 200) throw RelayError(r.statusCode, 'HTTP ${r.statusCode}');
    return r.bodyBytes;
  }

  Future<Map<String, dynamic>> postBytes(String path, Uint8List data, String type, {Map<String, String> extra = const {}}) async =>
      _json(
        await _c.post(_u(path), headers: {..._h, 'content-type': type, ...extra}, body: data).timeout(const Duration(seconds: 120)),
      );

  Future<Map<String, dynamic>> put(String path, Uint8List data, String type, {Map<String, String> extra = const {}}) async =>
      _json(
        await _c.put(_u(path), headers: {..._h, 'content-type': type, ...extra}, body: data).timeout(const Duration(seconds: 120)),
      );
}
