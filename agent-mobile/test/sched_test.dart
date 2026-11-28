import 'package:flutter_test/flutter_test.dart';
import 'package:kids_talk_kid/sched.dart';

int at(int wd, int h, int m) {
  // a fixed week: 2026-11-23 is a Monday
  return DateTime(2026, 11, 22 + (wd == 0 ? 7 : wd), h, m).millisecondsSinceEpoch;
}

void main() {
  final weekdays = {
    for (final k in [1, 2, 3, 4, 5])
      '$k': [
        ['07:00', '21:00'],
      ],
    '6': [
      ['08:00', '12:00'],
      ['14:00', '22:00'],
    ],
    '0': [],
  };
  final s = {'on': true, 'days': weekdays};

  test('off: never locked', () => expect(schedState({'on': false, 'days': weekdays}, at(1, 3, 0)).$1, false));
  test('inside a window', () {
    expect(schedState(s, at(1, 7, 0)).$1, false);
    expect(schedState(s, at(1, 20, 59)).$1, false);
  });
  test('before and after: locked until the next start', () {
    expect(schedState(s, at(1, 6, 59)), (true, at(1, 7, 0)));
    expect(schedState(s, at(1, 21, 0)), (true, at(2, 7, 0)));
  });
  test('a gap between two windows on the same day', () => expect(schedState(s, at(6, 13, 0)), (true, at(6, 14, 0))));
  test('a day without windows is skipped', () => expect(schedState(s, at(6, 22, 30)), (true, at(1, 7, 0) + 7 * 86400000)));
  test('extra time wins', () {
    final x = {...s, 'extra_until': at(1, 22, 0)};
    expect(schedState(x, at(1, 21, 30)).$1, false);
    expect(schedState(x, at(1, 22, 0)).$1, true);
  });
}
