// End-to-end encryption with the family key (AES-256-GCM, 32 bytes). Same format as worker/public/crypto.js
// and the computer agents: text "e1:" + base64url(iv | ciphertext+tag), blobs "KT1" | iv | ciphertext+tag,
// additional data "kids-talk/1". With a key set, content that claims to come from a parent but is not
// encrypted is refused: only the relay could have written it.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

final _aad = utf8.encode('kids-talk/1');
const _magic = [0x4b, 0x54, 0x31]; // "KT1"
final _rnd = Random.secure();

String b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');
Uint8List unb64u(String s) => base64Url.decode(s + '=' * ((4 - s.length % 4) % 4));

class E2E {
  E2E(String? key) : _key = (key == null || key.isEmpty) ? null : SecretKey(_check(unb64u(key)));

  static List<int> _check(Uint8List k) {
    if (k.length != 32) throw const FormatException('Khóa gia đình phải dài 32 byte (43 ký tự)');
    return k;
  }

  final SecretKey? _key;
  final _gcm = AesGcm.with256bits();
  bool get on => _key != null;

  static bool isEnc(Object? s) => s is String && s.startsWith('e1:');

  /// A new random family key (base64url, 43 characters).
  static String newKey() => b64u(List.generate(32, (_) => _rnd.nextInt(256)));

  /// The key's fingerprint, as crypto.js fp(): lets the relay tell two phones hold the same key.
  static Future<String> fp(String key) async {
    final h = await Sha256().hash([...utf8.encode('kids-talk/fp/'), ...unb64u(key)]);
    return b64u(h.bytes.sublist(0, 12));
  }

  Uint8List _iv() => Uint8List.fromList(List.generate(12, (_) => _rnd.nextInt(256)));

  Future<Uint8List> _seal(List<int> plain) async {
    final box = await _gcm.encrypt(plain, secretKey: _key!, nonce: _iv(), aad: _aad);
    return Uint8List.fromList([...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  Future<Uint8List?> _open(List<int> b) async {
    if (b.length < 28) return null;
    try {
      final box = SecretBox(b.sublist(12, b.length - 16), nonce: b.sublist(0, 12), mac: Mac(b.sublist(b.length - 16)));
      return Uint8List.fromList(await _gcm.decrypt(box, secretKey: _key!, aad: _aad));
    } catch (_) {
      return null;
    }
  }

  Future<String> encText(String s) async => (!on || s.isEmpty) ? s : 'e1:${b64u(await _seal(utf8.encode(s)))}';

  /// Plain text of an "e1:" string; null when unreadable (no key, other key, tampered).
  Future<String?> decText(String s) async {
    if (!isEnc(s)) return s;
    if (!on) return null;
    final p = await _open(unb64u(s.substring(3)));
    return p == null ? null : utf8.decode(p);
  }

  /// Decrypt; with a family key, plaintext that claims to come from a parent is refused (null).
  Future<String?> openText(String s, {bool fromParent = true}) async {
    if (isEnc(s)) return decText(s);
    if (on && fromParent && s.isNotEmpty) return null;
    return s;
  }

  Future<Uint8List> encBlob(Uint8List b) async {
    if (!on || b.isEmpty) return b;
    return Uint8List.fromList([..._magic, ...await _seal(b)]);
  }

  Future<Uint8List?> decBlob(Uint8List b, {bool fromParent = true}) async {
    final magic = b.length > 3 && b[0] == _magic[0] && b[1] == _magic[1] && b[2] == _magic[2];
    if (!magic) return (on && fromParent) ? null : b;
    if (!on) return null;
    return _open(b.sublist(3));
  }
}
