// Parent mode calls, as in app.js: call one child or all of them (one WebRTC leg per device, one mic),
// "Gọi tự trả lời" (the child's device answers by itself), or answer a child's call. The relay passes only
// the SDP, encrypted with the family key; a plaintext SDP is refused while a key is set (no MITM).
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

import '../agent.dart' show callUuid;
import '../call.dart' show CallView;
import '../notify.dart';
import '../relay.dart';
import '../video.dart';
import 'api.dart';

class _Leg {
  _Leg(this.dev, [this.id]);
  final String dev;
  String? id;
  RTCPeerConnection? pc;
  bool up = false, over = false, remote = false;
  final rv = RemoteVid();
  RTCDataChannel? dc;
  bool vid = false; // the child's device took the video slot
  bool turn = false; // the relay gave TURN servers (see gatheredSdp)
  TrickleOut? tout; // trickle ICE (video.dart)
  TrickleIn? tin;
  String? got; // the other side's SDP as last read (encrypted or not)
  String? via;
}

class ParentCall extends ChangeNotifier implements CallView {
  ParentCall(this.api);
  final ParentApi api;

  @override
  String title = '', sub = '', mode = 'idle'; // idle | ringing | calling | talking | over
  String dir = 'down';
  @override
  bool muted = false;
  @override
  bool speaker = true;
  bool answering = false;
  final _legs = <_Leg>[];
  MediaStream? _mic;
  Timer? _poll, _clock;
  DateTime? _t0;
  Map<String, String> names = {};
  final dismissed = <String>{};
  bool _auto = false;
  String? _me; // 'bo' | 'me'
  // This phone, for the relay: only the device that answered a child's call can end it (Từ chối on another device
  // still showing the call does not end the conversation).
  final _leg = 'm${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
  String _answeredText(Object? who) =>
      who == _me ? 'Đã nghe máy trên thiết bị khác' : '${parentLabel[who] ?? 'Người khác'} đã nghe máy';

  @override
  final cam = Cam();
  @override
  bool offerVideo = false;
  @override
  bool get canCam => !_auto && (mode == 'talking' || mode == 'calling') && _legs.any((l) => !l.over && l.vid);
  @override
  List<RTCVideoRenderer> get remoteVideos => [
    for (final l in _legs)
      if (l.rv.cam && !l.over) l.rv.renderer,
  ];

  void _useDc(_Leg l, RTCDataChannel dc) {
    l.dc = dc;
    Vid.listen(dc, () => cam.on, (on) {
      l.rv.cam = on;
      notifyListeners();
    });
  }

  Future<void> _camOn(bool on) async {
    try {
      final t = on ? await cam.start() : null;
      for (final l in _legs.where((l) => !l.over && l.pc != null && l.vid)) {
        await Vid.send(l.pc, t);
        Vid.say(l.dc, on);
      }
      if (!on) await cam.stop();
    } catch (e) {
      sub = '$e';
    }
    notifyListeners();
  }

  @override
  Future<void> toggleCam() async {
    if (canCam) await _camOn(!cam.on);
  }

  @override
  Future<void> flipCam() async {
    await cam.flip();
    notifyListeners();
  }

  bool get busy => mode != 'idle' && mode != 'over';
  String _n(String dev) => names[dev] ?? 'con';

  void _show(String t, String s, String m) {
    title = t;
    sub = s;
    mode = m;
    notifyListeners();
  }

  Future<String> _openSdp(String s) async {
    final p = await api.e2e.openText(s, fromParent: true);
    if (p == null) {
      throw Exception(api.e2e.on ? 'Cuộc gọi không mã hoá hoặc khác khóa: đã từ chối' : 'Thiếu khóa gia đình');
    }
    return p;
  }

  Future<void> _makeLeg(_Leg l) async {
    final ice = await api.relay.get('/api/ice');
    final pc = await createPeerConnection({'iceServers': ice['iceServers'] ?? [], 'sdpSemantics': 'unified-plan'});
    l.turn = hasTurn(ice['iceServers']);
    for (final t in _mic!.getTracks()) {
      await pc.addTrack(t, _mic!);
    }
    await l.rv.init();
    pc.onTrack = (e) => l.rv.onTrack(e);
    pc.onConnectionState = (s) {
      if (!_legs.contains(l)) return;
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        l.up = true;
        Vid.cap(pc);
        Timer(const Duration(milliseconds: 1500), () async {
          if (!l.over) {
            l.via = await Vid.via(pc) ?? l.via;
            await Vid.path(pc, l.via);
          }
        });
        _talking();
      }
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) _endLeg(l, 'Không kết nối được');
    };
    l.pc = pc;
  }

  Future<void> _openMic() async {
    if (!(await Permission.microphone.request()).isGranted) throw Exception('Chưa cho phép dùng micro');
    _mic = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
      'video': false,
    });
    await Helper.setSpeakerphoneOn(speaker);
  }

  static String _clockText(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  void _talking() {
    if (_t0 == null) {
      _t0 = DateTime.now();
      _clock = Timer.periodic(const Duration(seconds: 1), (_) => _talking());
      if (Platform.isIOS && dir == 'up' && _legs.first.id != null) {
        FlutterCallkitIncoming.setCallConnected(callUuid(_legs.first.id!));
      }
    }
    final on = _legs.where((l) => l.up && !l.over).map((l) => _n(l.dev)).join(', ');
    final waiting = _legs.where((l) => !l.up && !l.over).map((l) => '${_n(l.dev)}: đang chờ').join(' · ');
    _show(
      'Đang nói chuyện với ${on.isEmpty ? _n(_legs.first.dev) : on}',
      _clockText(DateTime.now().difference(_t0!)) + (waiting.isEmpty ? '' : ' · $waiting'),
      'talking',
    );
  }

  void _closeLeg(_Leg l) {
    l.over = true;
    l.tout?.stop();
    l.rv.dispose();
    l.pc?.close();
    if (l.id != null) dismissed.add(l.id!);
  }

  void _cleanup() {
    _poll?.cancel();
    _clock?.cancel();
    _mic?.getTracks().forEach((t) => t.stop());
    _mic?.dispose();
    _mic = null;
    cam.stop();
    for (final l in _legs) {
      _closeLeg(l);
    }
    if (Platform.isIOS) {
      for (final l in _legs.where((l) => l.id != null)) {
        FlutterCallkitIncoming.endCall(callUuid(l.id!));
      }
    }
    toAgent({'cmd': 'call_gone'});
    Notes().cancel(callNoteId);
    _t0 = null;
    muted = false;
    answering = false;
  }

  void _over(String text) {
    _cleanup();
    _show(text, '', 'over');
    Timer(const Duration(milliseconds: 2500), () {
      if (mode == 'over') {
        _legs.clear();
        _show('', '', 'idle');
      }
    });
  }

  void _endLeg(_Leg l, String text) {
    if (l.over) return;
    _closeLeg(l);
    if (_legs.every((x) => x.over)) return _over(_legs.length > 1 ? 'Đã kết thúc' : text);
    if (_t0 != null) _talking();
  }

  @override
  void hangup([String? text]) {
    if (!busy) return;
    for (final l in _legs) {
      if (l.id != null && !l.over) {
        api.relay.post('/api/call/${l.id}/end', {'via': ?l.via, 'from': _leg}).catchError((_) => <String, dynamic>{});
      }
    }
    _over(text ?? (dir == 'up' && !answering ? 'Đã từ chối' : 'Đã kết thúc'));
  }

  String _endText(Map x) {
    final n = _n(x['device']);
    if (x['auto'] == 1 && x['answered_at'] == null && x['reason'] != 'cancelled') {
      return 'Máy của $n không tự nghe máy được';
    }
    if (x['dir'] == 'up' && x['reason'] == 'cancelled') return '$n đã tắt máy';
    if (x['reason'] == 'hangup') {
      final len = x['answered_at'] != null && x['ended_at'] != null
          ? ' · ${_clockText(Duration(milliseconds: (x['ended_at'] as int) - (x['answered_at'] as int)))}'
          : '';
      return 'Đã kết thúc$len';
    }
    return {
          'declined': '$n từ chối cuộc gọi',
          'missed': '$n không nghe máy',
          'locked': 'Máy của $n đang khóa',
          'nologin': '$n chưa đăng nhập máy',
          'lost': 'Mất kết nối',
          'cancelled': 'Cuộc gọi đã hủy',
        }[x['reason']] ??
        'Đã kết thúc';
  }

  void _startPolling() {
    _poll?.cancel();
    var polled = DateTime(2000);
    var busy = false;
    // Every second while ringing, 4 times a second while connecting (the child's ICE candidates come this way),
    // every 5 s once talking (the relay's lost-call timeout is 20 s).
    _poll = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      if (busy) return;
      final gap = _t0 != null ? 5000 : (_legs.any((l) => l.tin != null && !l.over) ? 250 : 1000);
      if (DateTime.now().difference(polled).inMilliseconds < gap) return;
      polled = DateTime.now();
      busy = true;
      try {
        await _pollLegs();
      } finally {
        busy = false;
      }
    });
  }

  Future<void> _pollLegs() async {
    for (final l in [..._legs]) {
      if (l.id == null || l.over) continue;
      try {
        final x = await api.relay.get('/api/call/${l.id}');
        if (x['state'] == 'ended') {
          _endLeg(l, _endText(x));
          continue;
        }
        if (dir == 'down' && x['state'] == 'active' && x['answer'] != null && !l.remote) {
          l.remote = true;
          if (_t0 == null) _show('Đang kết nối…', _n(l.dev), 'calling');
          final sdp = await _openSdp(x['answer']);
          l.vid = Vid.inSdp(sdp);
          if (!l.vid) await Vid.send(l.pc, null); // an older app: no video slot
          await l.pc!.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
          l.tin = TrickleIn(sdp);
          l.got = x['answer'];
        } else {
          // The other side's SDP again with more ICE candidates (trickle): add the new ones.
          final enc = dir == 'down' ? x['answer'] : x['offer'];
          if (l.tin != null && enc is String && enc != l.got) {
            l.got = enc;
            await l.tin!.add(l.pc, await _openSdp(enc));
          }
        }
      } on RelayError catch (e) {
        if (e.status == 404) _endLeg(l, 'Đã kết thúc');
      } catch (e) {
        api.relay.post('/api/call/${l.id}/end', {}).catchError((_) => <String, dynamic>{});
        _endLeg(l, '$e');
      }
    }
  }

  void _trickle(_Leg l, String sent) {
    final id = l.id, pc = l.pc;
    if (id == null || pc == null) return;
    l.tout = TrickleOut(pc, sent, (sdp) async {
      await api.relay.post('/api/call/$id/sdp', {'sdp': await api.e2e.encText(sdp), 'from': _leg});
    });
  }

  /// Call these children's devices (ids). auto: "Gọi tự trả lời".
  Future<void> call(List<String> devs, {bool auto = false, bool video = false}) async {
    if (busy || devs.isEmpty) return;
    _legs
      ..clear()
      ..addAll(devs.map(_Leg.new));
    dir = 'down';
    _auto = auto;
    offerVideo = false;
    final who = devs.map(_n).join(', ');
    _show(auto ? 'Đang gọi $who (máy tự trả lời)…' : 'Đang gọi $who…', 'Đang bật micro', 'calling');
    try {
      await _openMic();
      if (video && !auto) {
        try {
          await cam.start();
        } catch (_) {}
      }
      final errs = <String>[];
      await Future.wait(
        _legs.map((l) async {
          try {
            await _makeLeg(l);
            _useDc(l, await Vid.slot(l.pc!, _mic!, offerer: true));
            l.vid = true;
            if (cam.on) await Vid.send(l.pc, cam.track);
            await l.pc!.setLocalDescription(await l.pc!.createOffer({'offerToReceiveAudio': true}));
            final sdp = await gatheredSdp(l.pc!, l.turn, ms: 1000, first: true); // trickle: the rest follows
            final r = await api.relay.post('/api/call', {
              'offer': await api.e2e.encText(sdp),
              'auto': auto,
              'video': cam.on,
              'device': l.dev,
              'trickle': true,
            });
            l.id = r['id'];
            _trickle(l, sdp);
          } catch (e) {
            errs.add('$e');
            _closeLeg(l);
          }
        }),
      );
      if (_legs.every((l) => l.over)) throw Exception(errs.isEmpty ? 'Không gọi được' : errs.first);
      _show(
        title,
        (auto ? 'Đang chờ máy tự nghe máy' : 'Đang đổ chuông') + (errs.isEmpty ? '' : ' · ${errs.join(' · ')}'),
        'calling',
      );
      _startPolling();
    } catch (e) {
      _cleanup();
      _show('Không gọi được', '$e', 'over');
      Timer(const Duration(milliseconds: 3500), () => mode == 'over' ? _show('', '', 'idle') : null);
    }
  }

  /// A child is calling (seen in /api/state, the background watcher, a notification or CallKit).
  void incoming(Map c, {bool answerNow = false}) {
    final id = c['id'] as String;
    if (dismissed.contains(id)) return;
    if (busy) {
      if (answerNow && dir == 'up' && _legs.first.id == id) answer();
      return;
    }
    _legs
      ..clear()
      ..add(_Leg(c['device'] as String, id));
    dir = 'up';
    _auto = false;
    offerVideo = true; // the offer is read when answering; an older child app has no video slot
    _show('${_n(c['device'])} đang gọi', 'Bấm Nghe để nói chuyện', 'ringing');
    if (answerNow) answer();
  }

  /// From each /api/state: a child's ringing call to show, or one that ended / was taken by the other parent.
  void watch(List calls, String me) {
    _me = me;
    if (busy && dir == 'up' && !answering) {
      final k = calls.where((x) => x['id'] == _legs.first.id).firstOrNull;
      if (k == null) return _over('${_n(_legs.first.dev)} đã tắt máy');
      if (k['state'] == 'active') return _over(_answeredText(k['answerer']));
    }
    final k = calls
        .where((x) => x['dir'] == 'up' && x['state'] == 'ringing' && !dismissed.contains(x['id']))
        .firstOrNull;
    if (!busy && k != null) incoming(k);
  }

  @override
  Future<void> answer({bool cam = false}) async {
    if (dir != 'up' || answering || mode != 'ringing') return;
    answering = true;
    toAgent({'cmd': 'call_gone'});
    await Notes().cancel(callNoteId);
    final l = _legs.first;
    _show('Đang kết nối…', '', 'calling');
    try {
      final x = await api.relay.get('/api/call/${l.id}');
      if (x['state'] != 'ringing') {
        return _over(x['state'] == 'active' ? _answeredText(x['answerer']) : '${_n(l.dev)} đã tắt máy');
      }
      await _openMic();
      await _makeLeg(l);
      final offer = await _openSdp(x['offer']);
      await l.pc!.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
      l.tin = TrickleIn(offer);
      l.got = x['offer'];
      _useDc(l, await Vid.slot(l.pc!, _mic!, offerer: false));
      l.vid = Vid.inSdp(offer);
      if (cam && l.vid) {
        try {
          await Vid.send(l.pc, await this.cam.start());
        } catch (e) {
          sub = '$e';
        }
      }
      await l.pc!.setLocalDescription(await l.pc!.createAnswer());
      // The child's device trickles: answer at once, the candidates follow.
      final sdp = await gatheredSdp(l.pc!, l.turn, ms: 1000, first: x['trickle'] == true);
      await api.relay.post('/api/call/${l.id}/answer', {'answer': await api.e2e.encText(sdp), 'from': _leg});
      _trickle(l, sdp);
      _startPolling();
    } catch (e) {
      _cleanup();
      _show('Không nghe được', '$e', 'over');
      Timer(const Duration(milliseconds: 3500), () => mode == 'over' ? _show('', '', 'idle') : null);
    }
  }

  @override
  void toggleMute() {
    final t = _mic?.getAudioTracks();
    if (t == null || t.isEmpty) return;
    muted = !muted;
    t.first.enabled = !muted;
    notifyListeners();
  }

  @override
  Future<void> toggleSpeaker() async {
    speaker = !speaker;
    await Helper.setSpeakerphoneOn(speaker);
    notifyListeners();
  }
}
