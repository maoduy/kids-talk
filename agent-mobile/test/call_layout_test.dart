// The call screen fills the whole width (calling, talking, over), with nothing pushed to one side.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:kids_talk_kid/call.dart';
import 'package:kids_talk_kid/video.dart';

class FakeCall extends ChangeNotifier implements CallView {
  FakeCall(this.mode, this.title);
  @override
  String mode, title;
  @override
  String sub = 'Đang đổ chuông';
  @override
  bool muted = false, speaker = true, offerVideo = true;
  @override
  bool get canCam => mode == 'calling' || mode == 'talking';
  @override
  final cam = Cam();
  @override
  List<RTCVideoRenderer> get remoteVideos => [];
  @override
  Future<void> answer({bool cam = false}) async {}
  @override
  void hangup([String? text]) {}
  @override
  void toggleMute() {}
  @override
  Future<void> toggleSpeaker() async {}
  @override
  Future<void> toggleCam() async {}
  @override
  Future<void> flipCam() async {}
}

void main() {
  for (final m in [('calling', 'Đang gọi Lít…'), ('talking', 'Đang nói chuyện với Lít'), ('over', 'Đã kết thúc'), ('ringing', 'Lít đang gọi')]) {
    testWidgets('full width: ${m.$1}', (t) async {
      t.view.physicalSize = const Size(1080, 2340);
      t.view.devicePixelRatio = 1080 / 412;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(home: CallScreen(c: FakeCall(m.$1, m.$2))));
      final w = t.getSize(find.byType(Stack).first).width;
      final title = t.getCenter(find.text(m.$2));
      expect(w, closeTo(412, 1));
      expect(title.dx, closeTo(206, 2));
      if (m.$1 != 'over') expect(t.getCenter(find.byType(Wrap)).dx, closeTo(206, 2));
    });
  }
}
