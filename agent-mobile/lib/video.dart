// Video in a call, the same rules as KTV in the call pages (agent/call.html, app.js): every call has a video
// slot both ways from the start (no camera on = no video traffic), so either side turns its camera on or off
// at any time without a new offer; a small data channel ('kt', negotiated id 0) says {"cam": true|false}.
// The camera captures 720p; a call that goes direct sends HD (720p, up to 2 Mbps), one through the TURN relay
// (or not known yet) 360p at most 600 kbps. The camera only starts from a button press, never by itself.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

class Vid {
  static const bps = 600000, bpsHd = 2000000;
  static final _via = Expando<String>(); // how each call goes, once connected (path())
  static final _mline = RegExp(r'm=video [1-9]');

  /// The SDP of the other side has a usable video slot (an older app has none).
  static bool inSdp(String? sdp) => sdp != null && _mline.hasMatch(sdp);

  /// The caller: before createOffer. The answerer: after setRemoteDescription(offer), before createAnswer.
  static Future<RTCDataChannel> slot(RTCPeerConnection pc, MediaStream stream, {required bool offerer}) async {
    if (offerer) {
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv, streams: [stream]),
      );
    } else {
      final t = await tx(pc);
      if (t != null) {
        await t.setDirection(TransceiverDirection.SendRecv);
        try {
          await t.sender.setStreams([stream]);
        } catch (_) {}
      }
    }
    return pc.createDataChannel(
      'kt',
      RTCDataChannelInit()
        ..negotiated = true
        ..id = 0,
    );
  }

  static Future<RTCRtpTransceiver?> tx(RTCPeerConnection? pc) async {
    if (pc == null) return null;
    for (final t in await pc.getTransceivers()) {
      if (t.receiver.track?.kind == 'video' || t.sender.track?.kind == 'video') return t;
    }
    return null;
  }

  /// Our camera (or nothing) on this call's video slot.
  static Future<void> send(RTCPeerConnection? pc, MediaStreamTrack? track) async {
    final t = await tx(pc);
    if (t == null) return;
    await t.sender.replaceTrack(track);
    if (track != null) await cap(pc);
  }

  /// HD on a direct path, else 360p at most 600 kbps (only once negotiated: again when connected).
  static Future<void> cap(RTCPeerConnection? pc) async {
    try {
      final t = await tx(pc);
      if (pc == null || t?.sender.track == null) return;
      final p = t!.sender.parameters;
      if (p.encodings == null || p.encodings!.isEmpty) return;
      final hd = _via[pc] == 'direct';
      p.encodings![0].maxBitrate = hd ? bpsHd : bps;
      p.encodings![0].scaleResolutionDownBy = hd ? 1.0 : 2.0; // the camera gives 720p
      await t.sender.setParameters(p);
    } catch (_) {}
  }

  /// How this call goes, once connected: 'direct' → HD.
  static Future<void> path(RTCPeerConnection pc, String? via) async {
    if (via != null) _via[pc] = via;
    await cap(pc);
  }

  static void say(RTCDataChannel? dc, bool cam) {
    if (dc?.state == RTCDataChannelState.RTCDataChannelOpen) {
      dc!.send(RTCDataChannelMessage(jsonEncode({'cam': cam})));
    }
  }

  static void listen(RTCDataChannel dc, bool Function() camNow, void Function(bool on) onCam) {
    dc.onDataChannelState = (s) {
      if (s == RTCDataChannelState.RTCDataChannelOpen) say(dc, camNow());
    };
    dc.onMessage = (m) {
      if (m.isBinary) return;
      try {
        final j = jsonDecode(m.text);
        if (j is Map && j.containsKey('cam')) onCam(j['cam'] == true);
      } catch (_) {}
    };
  }

  /// 'direct' (device to device) or 'turn' (through the TURN relay): the relay counts them to size TURN.
  static Future<String?> via(RTCPeerConnection pc) async {
    try {
      final all = {for (final r in await pc.getStats()) r.id: r};
      StatsReport? pair;
      for (final r in all.values) {
        final id = r.values['selectedCandidatePairId'];
        if (r.type == 'transport' && id != null) pair = all[id];
      }
      pair ??= all.values
          .where((r) => r.type == 'candidate-pair' && r.values['nominated'] == true && r.values['state'] == 'succeeded')
          .firstOrNull;
      if (pair == null) return null;
      final a = all[pair.values['localCandidateId']], b = all[pair.values['remoteCandidateId']];
      return a?.values['candidateType'] == 'relay' || b?.values['candidateType'] == 'relay' ? 'turn' : 'direct';
    } catch (_) {
      return null;
    }
  }
}

/// Our camera, shared by every leg of a call, with its preview.
class Cam {
  MediaStream? stream;
  final preview = RTCVideoRenderer();
  bool front = true;
  bool _init = false;

  bool get on => stream != null;
  MediaStreamTrack? get track => stream?.getVideoTracks().firstOrNull;

  Future<MediaStreamTrack> start() async {
    if (!(await Permission.camera.request()).isGranted) throw Exception('Chưa cho phép dùng camera');
    if (!_init) {
      await preview.initialize();
      _init = true;
    }
    stream ??= await navigator.mediaDevices.getUserMedia({
      'audio': false,
      'video': {
        'facingMode': 'user',
        'width': {'ideal': 1280},
        'height': {'ideal': 720},
        'frameRate': {'ideal': 30, 'max': 30},
      },
    });
    front = true;
    preview.srcObject = stream;
    return track!;
  }

  Future<void> stop() async {
    final s = stream;
    stream = null;
    if (_init) preview.srcObject = null;
    for (final t in s?.getTracks() ?? <MediaStreamTrack>[]) {
      await t.stop();
    }
    await s?.dispose();
  }

  Future<void> flip() async {
    final t = track;
    if (t == null) return;
    await Helper.switchCamera(t);
    front = !front;
  }
}

/// The other side's picture.
class RemoteVid {
  final renderer = RTCVideoRenderer();
  bool cam = false;
  bool _init = false;

  Future<void> init() async {
    if (_init) return;
    await renderer.initialize();
    _init = true;
  }

  Future<void> onTrack(RTCTrackEvent e) async {
    if (e.track.kind != 'video') return;
    await init();
    if (e.streams.isNotEmpty) {
      renderer.srcObject = e.streams.first;
    } else {
      final s = await createLocalMediaStream('remote');
      await s.addTrack(e.track);
      renderer.srcObject = s;
    }
  }

  void dispose() {
    cam = false;
    if (!_init) return;
    _init = false;
    renderer.srcObject = null;
    // Later: the call screen may still show it for a frame.
    Timer(const Duration(seconds: 1), renderer.dispose);
  }
}

/// The relay's ICE servers include TURN.
bool hasTurn(dynamic servers) => (servers is List ? servers : []).any(
  (s) => (s is Map ? (s['urls'] is List ? s['urls'] as List : [s['urls']]) : []).any((u) => '$u'.startsWith('turn')),
);

/// The local SDP with the ICE candidates gathered so far, the same rule as gather() in the call pages: the SDP
/// carries every candidate (no trickle), and waiting for gathering to complete can take seconds (one STUN/TURN
/// address or network interface that does not answer holds it up to the time limit). It is enough once there is
/// a way through the TURN relay (or, with no TURN, a public address), plus a moment for the others.
///
/// [first]: only until the first candidate (a network path exists at all), for trickle ICE (TrickleOut).
Future<String> gatheredSdp(RTCPeerConnection pc, bool turn, {int ms = 4000, bool first = false}) async {
  final good = RegExp(first ? r'a=candidate' : (turn ? r' typ relay' : r' typ srflx'));
  final t0 = DateTime.now();
  DateTime? seen;
  while (true) {
    final sdp = (await pc.getLocalDescription())?.sdp ?? '';
    final now = DateTime.now();
    if (seen == null && good.hasMatch(sdp)) seen = now;
    if (pc.iceGatheringState == RTCIceGatheringState.RTCIceGatheringStateComplete ||
        (seen != null && (first || now.difference(seen).inMilliseconds >= 300)) ||
        now.difference(t0).inMilliseconds >= ms) {
      return sdp;
    }
    await Future.delayed(const Duration(milliseconds: 60));
  }
}

// Trickle ICE, as TRK in the call pages: the relay keeps one SDP per side. The caller sends its offer at once
// ('trickle': true) and each side sends its whole SDP again as ICE candidates come (TrickleOut); the other side
// adds the candidates it has not had yet (TrickleIn). A side that does not know trickle reads the SDP when it
// answers or connects, with the candidates of that time.

/// The SDP's ICE candidates (Chrome and libwebrtc put a=mid after the candidates of their m= section).
List<RTCIceCandidate> sdpCands(String sdp) {
  final secs = sdp.split(RegExp(r'\r?\n(?=m=)')).skip(1).toList();
  final out = <RTCIceCandidate>[];
  for (var i = 0; i < secs.length; i++) {
    final mid = RegExp(r'^a=mid:(\S+)', multiLine: true).firstMatch(secs[i])?.group(1);
    for (final m in RegExp(r'^a=(candidate:.+?)\r?$', multiLine: true).allMatches(secs[i])) {
      out.add(RTCIceCandidate(m.group(1)!.trim(), mid, i));
    }
  }
  return out;
}

/// Sends our SDP again whenever it has gained candidates (checked every 250 ms, for 30 s at most).
class TrickleOut {
  TrickleOut(RTCPeerConnection pc, String sent, Future<void> Function(String sdp) send) {
    var busy = false;
    final t0 = DateTime.now();
    _t = Timer.periodic(const Duration(milliseconds: 250), (t) async {
      if (busy) return;
      if (DateTime.now().difference(t0).inSeconds > 30) return t.cancel();
      busy = true;
      try {
        final sdp = (await pc.getLocalDescription())?.sdp;
        if (sdp != null && sdp != sent) {
          await send(sdp);
          sent = sdp;
        } else if (pc.iceGatheringState == RTCIceGatheringState.RTCIceGatheringStateComplete) {
          t.cancel();
        }
      } catch (_) {
        // closed, or the relay refused (call over): try again with the next candidate, until the time limit
      } finally {
        busy = false;
      }
    });
  }
  Timer? _t;
  void stop() => _t?.cancel();
}

/// Adds the other side's candidates not added yet. [sdp]: the remote description already set (its candidates
/// are in).
class TrickleIn {
  TrickleIn([String? sdp]) {
    if (sdp != null) _seen.addAll(sdpCands(sdp).map((c) => c.candidate!));
  }
  final _seen = <String>{};
  Future<void> add(RTCPeerConnection? pc, String? sdp) async {
    if (pc == null || sdp == null) return;
    for (final c in sdpCands(sdp)) {
      if (!_seen.add(c.candidate!)) continue;
      try {
        await pc.addCandidate(c);
      } catch (_) {}
    }
  }
}
