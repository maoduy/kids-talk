// Live voice call on the child's phone: WebRTC, the relay passes only the SDP (with all ICE candidates,
// encrypted with the family key). Same flow as agent/call.html on the computers.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

import 'agent.dart' show callUuid, parentName;
import 'config.dart';
import 'e2e.dart';
import 'notify.dart';
import 'relay.dart';
import 'video.dart';

const _name = {'bo': 'Bố', 'me': 'Mẹ', 'con': 'Con'};

/// What the call screen shows: the child's CallController or the parents' ParentCall.
abstract interface class CallView implements Listenable {
  String get title;
  String get sub;
  String get mode; // idle | ringing | calling | talking | over
  bool get muted;
  bool get speaker;
  Future<void> answer({bool cam = false});
  void hangup([String? text]);
  void toggleMute();
  Future<void> toggleSpeaker();
  // Video: see video.dart.
  bool get offerVideo; // ringing: the caller can do video (show "Nghe có hình")
  bool get canCam; // our camera button
  Cam get cam;
  List<RTCVideoRenderer> get remoteVideos; // the other sides whose camera is on
  Future<void> toggleCam();
  Future<void> flipCam();
}

class CallController extends ChangeNotifier implements CallView {
  CallController(Config cfg) : relay = Relay(cfg), e2e = E2E(cfg.key);

  final Relay relay;
  final E2E e2e;

  String? id;
  String dir = 'down';
  @override
  String title = '';
  @override
  String sub = '';
  @override
  String mode = 'idle'; // idle | ringing | calling | talking | over
  @override
  bool muted = false;
  @override
  bool speaker = true;
  Map<String, dynamic> info = {};

  RTCPeerConnection? _pc;
  bool _turn = false; // the relay gave TURN servers (see gatheredSdp)
  TrickleOut? _tout; // trickle ICE (video.dart)
  TrickleIn? _tin;
  MediaStream? _mic;
  Timer? _poll, _tick;
  DateTime? _t0;
  bool _ended = false, _remoteSet = false;

  @override
  final cam = Cam();
  RemoteVid _rv = RemoteVid();
  RTCDataChannel? _dc;
  bool _auto = false, _vid = false;
  String? _via;
  @override
  bool offerVideo = false;
  @override
  bool get canCam => _vid && !_auto && (mode == 'talking' || mode == 'calling');
  @override
  List<RTCVideoRenderer> get remoteVideos => _rv.cam ? [_rv.renderer] : [];

  void _useDc(RTCDataChannel dc) {
    _dc = dc;
    Vid.listen(dc, () => cam.on, (on) {
      _rv.cam = on;
      notifyListeners();
    });
  }

  @override
  Future<void> toggleCam() async {
    if (!canCam) return;
    try {
      if (cam.on) {
        await Vid.send(_pc, null);
        await cam.stop();
      } else {
        await Vid.send(_pc, await cam.start());
      }
    } catch (e) {
      sub = '$e';
    }
    Vid.say(_dc, cam.on);
    notifyListeners();
  }

  @override
  Future<void> flipCam() async {
    await cam.flip();
    notifyListeners();
  }

  bool get busy => mode != 'idle' && mode != 'over';

  void _show(String t, String s, String m) {
    title = t;
    sub = s;
    mode = m;
    notifyListeners();
  }

  void _reset() {
    _ended = false;
    _tout?.stop();
    _tout = null;
    _tin = null;
    _rv = RemoteVid();
    _dc = null;
    _vid = false;
    _auto = false;
    _via = null;
    offerVideo = false;
    _remoteSet = false;
    _t0 = null;
    muted = false;
    info = {};
  }

  Future<Map<String, dynamic>> _info() async {
    final j = await relay.get('/agent/call/$id');
    for (final k in ['offer', 'answer']) {
      if (j[k] is String) j[k] = await e2e.openText(j[k]); // a plaintext SDP is refused with a key: no MITM
    }
    info = j;
    return j;
  }

  Future<void> _makePc() async {
    if (!(await Permission.microphone.request()).isGranted) throw Exception('Chưa cho phép micro');
    final ice = await relay.get('/agent/ice');
    _mic = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
      'video': false,
    });
    _turn = hasTurn(ice['iceServers']);
    _pc = await createPeerConnection({'iceServers': ice['iceServers'] ?? [], 'sdpSemantics': 'unified-plan'});
    for (final t in _mic!.getTracks()) {
      await _pc!.addTrack(t, _mic!);
    }
    await _rv.init();
    _pc!.onTrack = (e) => _rv.onTrack(e);
    _pc!.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        final pc = _pc;
        Vid.cap(pc);
        Timer(const Duration(milliseconds: 1500), () async {
          if (pc != null && !_ended) {
            _via = await Vid.via(pc) ?? _via;
            await Vid.path(pc, _via);
          }
        });
        _talking();
      }
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) hangup('Không kết nối được');
    };
    await Helper.setSpeakerphoneOn(speaker);
  }

  Future<String> _gathered() => gatheredSdp(_pc!, _turn);

  void _trickle(String sent) {
    final cid = id, pc = _pc;
    if (cid == null || pc == null) return;
    _tout = TrickleOut(pc, sent, (sdp) async => relay.post('/agent/call/$cid/sdp', {'sdp': await e2e.encText(sdp)}));
  }

  void _talking() {
    if (_t0 != null) return;
    _t0 = DateTime.now();
    if (Platform.isIOS && id != null) FlutterCallkitIncoming.setCallConnected(callUuid(id!));
    final who = dir == 'down' ? _name[info['caller']] : (_name[info['answerer']] ?? 'bố mẹ');
    void tick() => _show('Đang nói chuyện với $who', _clock(DateTime.now().difference(_t0!)), 'talking');
    tick();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  static String _clock(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  String _endText(Map x) {
    if (x['reason'] == 'hangup') {
      final t = x['ended_by'] == 'con' ? 'Đã kết thúc' : '${_name[x['ended_by']] ?? 'Bố mẹ'} đã tắt máy';
      final len = x['answered_at'] != null && x['ended_at'] != null
          ? ' · ${_clock(Duration(milliseconds: (x['ended_at'] as int) - (x['answered_at'] as int)))}'
          : '';
      return t + len;
    }
    if (x['dir'] == 'down') {
      return {
            'cancelled': '${_name[x['caller']]} đã tắt máy',
            'missed': 'Cuộc gọi nhỡ',
            'lost': 'Mất kết nối',
          }[x['reason']] ??
          'Đã kết thúc';
    }
    return {
          'declined': '${_name[x['ended_by']] ?? 'Bố mẹ'} đang bận, con nhắn tin nhé',
          'missed': 'Bố mẹ chưa nghe máy, con nhắn tin nhé',
          'lost': 'Mất kết nối',
        }[x['reason']] ??
        'Đã kết thúc';
  }

  void _startPolling() {
    _poll?.cancel();
    var polled = DateTime(2000);
    var busy = false;
    // Every second while ringing, 4 times a second while connecting (the other side's ICE candidates come this
    // way), every 5 s once talking (the relay's lost-call timeout is 20 s).
    _poll = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      if (_ended || busy) return;
      final gap = _t0 != null ? 5000 : (_tin != null ? 250 : 1000);
      if (DateTime.now().difference(polled).inMilliseconds < gap) return;
      polled = DateTime.now();
      busy = true;
      try {
        final x = await _info();
        if (x['state'] == 'ended') return _over(_endText(x));
        if (dir == 'up' && x['state'] == 'active' && x['answer'] != null && !_remoteSet) {
          _remoteSet = true;
          _show('${_name[x['answerer']] ?? 'Bố mẹ'} đã nghe máy', 'Đang kết nối…', 'calling');
          _vid = Vid.inSdp(x['answer']);
          await _pc!.setRemoteDescription(RTCSessionDescription(x['answer'], 'answer'));
          _tin = TrickleIn(x['answer']);
        } else {
          await _tin?.add(_pc, dir == 'up' ? x['answer'] : x['offer']); // more candidates (trickle)
        }
      } on RelayError catch (e) {
        if (e.status == 404) _over('Đã kết thúc');
      } catch (_) {
      } finally {
        busy = false;
      }
    });
  }

  /// A parent is calling (id from the relay). auto: "Gọi tự trả lời", pick up at once.
  Future<void> incoming(String callId, {bool auto = false}) async {
    if (busy && id == callId) {
      if (auto && mode == 'ringing') await answer();
      return;
    }
    if (busy) return;
    _reset();
    id = callId;
    dir = 'down';
    try {
      final x = await _info();
      if (x['state'] != 'ringing') return _over(x['state'] == 'ended' ? _endText(x) : 'Đã kết thúc');
      _auto = auto;
      offerVideo = !auto && Vid.inSdp(x['offer']);
      _show(
        '${_name[x['caller']] ?? 'Bố'} đang gọi${x['video'] == true ? ' video' : ''}',
        offerVideo ? 'Bấm Nghe, hoặc 📹 để nghe có hình' : 'Bấm Nghe để nói chuyện',
        'ringing',
      );
      _startPolling();
      if (auto) await answer();
    } catch (e) {
      _over('Lỗi: $e');
    }
  }

  @override
  Future<void> answer({bool cam = false}) async {
    if (mode != 'ringing') return;
    toAgent({'cmd': 'call_gone'});
    _show('Đang kết nối…', '', 'calling');
    try {
      final y = await _info();
      if (y['state'] != 'ringing') return _over(_endText(y));
      if (y['offer'] == null) throw Exception('cuộc gọi không mã hoá, đã từ chối');
      await _makePc();
      await _pc!.setRemoteDescription(RTCSessionDescription(y['offer'], 'offer'));
      _tin = TrickleIn(y['offer']);
      _useDc(await Vid.slot(_pc!, _mic!, offerer: false));
      _vid = !_auto && Vid.inSdp(y['offer']);
      if (cam && _vid) {
        try {
          await Vid.send(_pc, await this.cam.start());
        } catch (e) {
          sub = '$e';
        }
      }
      await _pc!.setLocalDescription(await _pc!.createAnswer());
      // The parent's app trickles: answer at once, the candidates follow.
      final sdp = y['trickle'] == true ? await gatheredSdp(_pc!, _turn, ms: 1000, first: true) : await _gathered();
      await relay.post('/agent/call/$id/answer', {'answer': await e2e.encText(sdp)});
      _trickle(sdp);
    } catch (e) {
      hangup('Không nghe được: $e');
    }
  }

  /// The child calls Mẹ, Bố or both ([to] 'me' | 'bo' | 'both').
  Future<void> outgoing([String to = 'both']) async {
    if (busy) return;
    _reset();
    id = null;
    dir = 'up';
    final n = {'bo': 'Bố', 'me': 'Mẹ'}[to] ?? 'bố mẹ';
    _show('Đang gọi $n…', 'Đang bật micro', 'calling');
    try {
      await _makePc();
      _useDc(await Vid.slot(_pc!, _mic!, offerer: true));
      _vid = true;
      await _pc!.setLocalDescription(await _pc!.createOffer({'offerToReceiveAudio': true}));
      _show('Đang gọi $n…', 'Đang chuẩn bị…', 'calling');
      final sdp = await gatheredSdp(_pc!, _turn, ms: 1000, first: true); // trickle: the rest follows
      if (_ended) return;
      final r = await relay.post('/agent/call', {'offer': await e2e.encText(sdp), 'to': to, 'trickle': true});
      id = r['id'];
      _trickle(sdp);
      _show(
        'Đang gọi $n…',
        r['reach'] == 0 ? '$n chưa bật nhận cuộc gọi, có thể sẽ không nghe thấy' : 'Máy của $n đang đổ chuông',
        'calling',
      );
      _startPolling();
    } catch (e) {
      _over('Không gọi được: $e');
    }
  }

  @override
  void hangup([String? text]) {
    if (_ended) return;
    if (id != null) relay.post('/agent/call/$id/end', {'via': ?_via}).catchError((_) => <String, dynamic>{});
    _over(text ?? (dir == 'down' && _pc == null ? 'Đã từ chối' : 'Đã kết thúc'));
  }

  void _over(String text) {
    if (_ended) return;
    _ended = true;
    _poll?.cancel();
    _tick?.cancel();
    _tout?.stop();
    _mic?.getTracks().forEach((t) => t.stop());
    _mic?.dispose();
    cam.stop();
    _rv.dispose();
    _pc?.close();
    _pc = null;
    _mic = null;
    toAgent({'cmd': 'call_gone'});
    toAgent({'cmd': 'sync'});
    if (Platform.isIOS && id != null) FlutterCallkitIncoming.endCall(callUuid(id!));
    _show(text, '', 'over');
    Timer(const Duration(seconds: 3), () {
      if (mode == 'over') _show('', '', 'idle');
    });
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

class CallScreen extends StatelessWidget {
  const CallScreen({super.key, required this.c});
  final CallView c;

  Widget _btn(String icon, String label, Color bg, VoidCallback onTap, {Color fg = Colors.white}) => SizedBox(
    width: 88,
    child: Column(
      children: [
        SizedBox(
          width: 72,
          height: 72,
          child: ElevatedButton(
            onPressed: onTap,
            style: ElevatedButton.styleFrom(
              shape: const CircleBorder(),
              backgroundColor: bg,
              foregroundColor: fg,
              padding: EdgeInsets.zero,
            ),
            child: Text(icon, style: const TextStyle(fontSize: 28)),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white, fontSize: 14, shadows: _shadow),
        ),
      ],
    ),
  );

  static const _shadow = [Shadow(blurRadius: 4)];
  static const _green = Color(0xff1a7f37), _grey = Color(0xff3d4b5c), _red = Color(0xffd1242f), _bg = Color(0xff0d1b2a);

  Widget _remote(List<RTCVideoRenderer> r) {
    const fit = RTCVideoViewObjectFit.RTCVideoViewObjectFitContain;
    if (r.length == 1) return RTCVideoView(r.first, objectFit: fit);
    return Column(
      children: [for (final x in r) Expanded(child: RTCVideoView(x, objectFit: fit))],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final remotes = c.remoteVideos;
        final video = remotes.isNotEmpty;
        final talking = c.mode == 'talking' || c.mode == 'calling';
        return Scaffold(
          backgroundColor: video ? Colors.black : _bg,
          body: Stack(
            fit: StackFit.expand, // the whole screen (not just as wide as the title and buttons)
            children: [
              if (video) Positioned.fill(child: _remote(remotes)),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisAlignment: video ? MainAxisAlignment.spaceBetween : MainAxisAlignment.center,
                    children: [
                      Padding(
                        // keep the title clear of our camera preview (top right)
                        padding: EdgeInsets.only(right: c.cam.on && c.mode != 'over' ? 116 : 0),
                        child: Column(
                          children: [
                            if (!video) const Text('📞', style: TextStyle(fontSize: 72)),
                            if (!video) const SizedBox(height: 14),
                            Text(
                              c.title,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 24,
                                fontWeight: FontWeight.w600,
                                shadows: _shadow,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              c.sub,
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70, fontSize: 17, shadows: _shadow),
                            ),
                          ],
                        ),
                      ),
                      if (!video) const SizedBox(height: 44),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 14,
                        children: [
                          if (c.mode == 'ringing') _btn('📞', 'Nghe', _green, () => c.answer()),
                          if (c.mode == 'ringing' && c.offerVideo)
                            _btn('📹', 'Nghe có hình', _green, () => c.answer(cam: true)),
                          if (c.mode == 'talking')
                            _btn(
                              '🎤',
                              c.muted ? 'Bật tiếng' : 'Tắt tiếng',
                              c.muted ? Colors.white : _grey,
                              c.toggleMute,
                              fg: c.muted ? _bg : Colors.white,
                            ),
                          if (c.canCam)
                            _btn(
                              '📷',
                              c.cam.on ? 'Tắt camera' : 'Bật camera',
                              c.cam.on ? Colors.white : _grey,
                              c.toggleCam,
                              fg: c.cam.on ? _bg : Colors.white,
                            ),
                          if (c.canCam && c.cam.on) _btn('🔄', 'Đổi camera', _grey, c.flipCam),
                          if (talking) _btn('🔊', c.speaker ? 'Loa ngoài' : 'Loa trong', _grey, c.toggleSpeaker),
                          if (c.mode != 'over')
                            _btn(
                              '✆',
                              c.mode == 'ringing'
                                  ? 'Từ chối'
                                  : c.mode == 'calling'
                                  ? 'Hủy'
                                  : 'Kết thúc',
                              _red,
                              () => c.hangup(),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              if (c.cam.on && c.mode != 'over')
                Positioned(
                  top: MediaQuery.of(context).padding.top + 12,
                  right: 12,
                  width: 108,
                  height: 144,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      color: Colors.black,
                      child: RTCVideoView(
                        c.cam.preview,
                        mirror: c.cam.front,
                        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Used by notifications and CallKit events to name the caller.
String callerName(String? who) => parentName[who] ?? 'Bố';
