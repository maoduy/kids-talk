import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kids_talk_kid/config.dart';
import 'package:kids_talk_kid/e2e.dart';

// Interop with worker/public/crypto.js: text and blobs sealed by Node (WebCrypto, same code path as the
// parents' app) must open here, and the other way round.
void main() {
  const key = 'qWm8m3c9mUqFjUpbmRk1mLwPnnN8l5Xg0ZsQb2xQk3E';
  final node = File('test/crypto_interop.mjs').absolute.path;

  Future<String> js(List<String> args) async {
    final r = await Process.run('node', [node, ...args]);
    if (r.exitCode != 0) throw Exception(r.stderr);
    return (r.stdout as String).trim();
  }

  test('text from the parents opens on the phone', () async {
    final sealed = await js(['enc', key, 'Bố nhắn: về ăn cơm nhé 🍚']);
    expect(await E2E(key).decText(sealed), 'Bố nhắn: về ăn cơm nhé 🍚');
    expect(await E2E(key).openText('plain from relay'), isNull); // refused with a key
    expect(await E2E(null).openText('plain'), 'plain');
  });

  test('text from the phone opens in the parents app', () async {
    final sealed = await E2E(key).encText('Dạ, con nghe rồi ạ');
    expect(await js(['dec', key, sealed]), 'Dạ, con nghe rồi ạ');
  });

  test('blobs both ways', () async {
    final data = utf8.encode('RIFF....WAVEfmt fake audio');
    final b = await E2E(key).encBlob(data);
    expect(String.fromCharCodes(b.sublist(0, 3)), 'KT1');
    final back = await js(['decblob', key, base64.encode(b)]);
    expect(base64.decode(back), data);
    final fromJs = base64.decode(await js(['encblob', key, base64.encode(data)]));
    expect(await E2E(key).decBlob(fromJs), data);
    expect(await E2E(key).decBlob(data), isNull); // a plaintext clip "from a parent" is refused
    expect(await E2E('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA').decBlob(fromJs), isNull); // other key
  });

  test('key fingerprint matches crypto.js', () async {
    expect(await E2E.fp(key), await js(['fp', key]));
    expect(E2E.newKey().length, 43);
  });

  test('parent pairing code', () async {
    final code = await js(['pairp', 'https://kids-talk.example.workers.dev', 'pt_abcdefghijklmnopqrstuvwxyz0123', key, 'me']);
    final c = Config.parse(code);
    expect(c.parent, isTrue);
    expect(c.who, 'me');
    expect(c.name, 'Mẹ');
  });

  test('pairing code from the parents app', () async {
    final code = await js(['pair', 'https://kids-talk.example.workers.dev', 'tok_abcdefghijklmnopqrstuvwxyz', key, 'Ăn']);
    final c = Config.parse(code);
    expect(c.url, 'https://kids-talk.example.workers.dev');
    expect(c.key, key);
    expect(c.name, 'Ăn');
    expect(() => Config.parse('kidstalk:xxxx'), throwsA(anything));
  });
}
