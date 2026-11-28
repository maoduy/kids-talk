// Relay wake-ups, the same rules as Waiter in the Python programs and app.js: WebSocket first (GET <base>/ws,
// the relay pushes {"t":"hello"|"ver","ver":N}, "ping" → "pong" every 30 s), long-poll (<base>/wait) by itself
// where WebSocket does not work: the relay answers 404, the network blocks it (but a long-poll gets through),
// or it keeps dropping (3 times in 5 min). WebSocket is tried again after 15 min (then longer). Both carry the
// same version, so a switch never misses a change. mode: 'auto' | 'ws' | 'poll'.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'relay.dart';

class Waiter {
  Waiter(this.relay, this.base, {required this.onVer, this.mode = 'auto', this.waitS = 25, this.onAuth, this.log});

  final Relay relay;
  final String base; // '/agent' or '/api'
  final void Function(int ver) onVer;
  final String mode;
  final int waitS;
  final Future<void> Function()? onAuth;
  final void Function(String)? log;

  int ver = 0;
  String via = '';
  bool _stopped = false;
  WebSocket? _ws;
  DateTime _until = DateTime(2000);

  static const _ping = Duration(seconds: 30), _dead = Duration(seconds: 70), _hello = Duration(seconds: 10);

  void stop() {
    _stopped = true;
    _ws?.close();
  }

  /// Back online or on a new network: reconnect now instead of after the next missed ping.
  void kick() {
    _until = DateTime(2000);
    _ws?.close();
  }

  void _seen(Object? v, String how) {
    via = how;
    final n = (v as num?)?.toInt();
    if (n != null && n != ver) {
      ver = n;
      onVer(n);
    }
  }

  Future<void> _nap(int s) => Future.delayed(Duration(seconds: s) + Duration(milliseconds: Random().nextInt(2000)));

  Future<void> run() async {
    var gap = 15, back = 2; // gap: minutes on long-poll before trying WebSocket again
    final drops = <DateTime>[];
    while (!_stopped) {
      if (mode != 'poll' && DateTime.now().isAfter(_until)) {
        final t0 = DateTime.now();
        final r = await _session();
        if (_stopped) return;
        if (r == 'auth') {
          await onAuth?.call();
          await _nap(60);
          continue;
        }
        if (r == 'hello') {
          gap = 15;
          back = 2;
          drops.removeWhere((t) => DateTime.now().difference(t).inMinutes >= 5);
          if (DateTime.now().difference(t0).inMinutes < 2) drops.add(DateTime.now());
          if (drops.length >= 3 && mode == 'auto') {
            log?.call('WebSocket keeps dropping: long-poll for 30 min');
            _until = DateTime.now().add(const Duration(minutes: 30));
            drops.clear();
          } else {
            await _nap(1);
          }
          continue;
        }
        if (r == 'nows' && mode == 'auto') {
          _until = DateTime.now().add(const Duration(hours: 6));
          continue;
        }
        // No WebSocket: the network, or only WebSocket? A long-poll that works means it is blocked here.
        if (mode == 'auto' && await _poll()) {
          log?.call('WebSocket does not work here: long-poll, trying again in $gap min');
          _until = DateTime.now().add(Duration(minutes: gap));
          gap = min(gap * 2, 60);
        } else {
          await _nap(back);
          back = min(back * 2, 60);
        }
        continue;
      }
      if (await _poll()) {
        back = 2;
      } else {
        await _nap(back);
        back = min(back * 2, 60);
      }
    }
  }

  Future<bool> _poll() async {
    try {
      final r = await relay.get('$base/wait?ver=$ver&t=$waitS', timeout: Duration(seconds: waitS + 15));
      _seen(r['ver'], 'poll');
      return true;
    } on RelayError catch (e) {
      if (e.status == 401) await onAuth?.call();
      log?.call('wait failed: ${e.status}');
    } catch (e) {
      log?.call('wait failed: $e');
    }
    return false;
  }

  /// One WebSocket session: 'hello' (was connected), 'nows' (the relay has none), 'auth', 'fail'.
  Future<String> _session() async {
    var hello = false;
    final client = HttpClient()..connectionTimeout = _hello;
    try {
      final u = Uri.parse('${relay.cfg.url}$base/ws');
      // By hand (not WebSocket.connect) to see the status: 401 / 404 decide what to do next.
      final req = await client.getUrl(u).timeout(_hello);
      final key = base64.encode(List<int>.generate(16, (_) => Random.secure().nextInt(256)));
      req.headers
        ..set('connection', 'Upgrade')
        ..set('upgrade', 'websocket')
        ..set('sec-websocket-key', key)
        ..set('sec-websocket-version', '13');
      relay.headers.forEach(req.headers.set);
      final res = await req.close().timeout(_hello);
      if (res.statusCode == 401) return 'auth';
      if (res.statusCode == 404) return 'nows';
      if (res.statusCode != 101) throw Exception('handshake ${res.statusCode}');
      final ws = WebSocket.fromUpgradedSocket(await res.detachSocket(), serverSide: false);
      _ws = ws;
      final t0 = DateTime.now();
      var last = t0, pinged = t0;
      final done = Completer<void>();
      final timer = Timer.periodic(const Duration(seconds: 5), (_) {
        final now = DateTime.now();
        if ((!hello && now.difference(t0) > _hello) || now.difference(last) > _dead) {
          ws.close(); // no hello, or a silent dead connection
          return;
        }
        if (now.difference(pinged) >= _ping) {
          pinged = now;
          try {
            ws.add('ping');
          } catch (_) {}
        }
      });
      ws.listen(
        (m) {
          last = DateTime.now();
          if (m is! String || m == 'pong') return;
          try {
            final j = jsonDecode(m) as Map;
            if (j['t'] == 'hello') {
              if (!hello) log?.call('WebSocket connected');
              hello = true;
            }
            if (j.containsKey('ver')) _seen(j['ver'], 'ws');
          } catch (_) {}
        },
        onDone: () => done.isCompleted ? null : done.complete(),
        onError: (_) => done.isCompleted ? null : done.complete(),
        cancelOnError: true,
      );
      await done.future;
      timer.cancel();
      log?.call('WebSocket closed');
    } catch (e) {
      log?.call('WebSocket: $e');
    } finally {
      _ws = null;
      client.close(force: true);
    }
    return hello ? 'hello' : 'fail';
  }
}
