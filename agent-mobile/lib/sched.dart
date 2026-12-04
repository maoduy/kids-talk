// Allowed hours ("giờ dùng máy"), the same rule as sched_state() in the computer agents and schedState() in
// the parents' web app. Days "0".."6", 0 = Sunday; each day a list of ["HH:MM", "HH:MM"] windows.

const schedDays = [(1, 'T2'), (2, 'T3'), (3, 'T4'), (4, 'T5'), (5, 'T6'), (6, 'T7'), (0, 'CN')];

String ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// "Mở cả hôm nay": a parent opened the device for today (open_day = the device's local date).
bool openToday(Object? S, [int? t]) =>
    S is Map && S['open_day'] is String &&
    S['open_day'] == ymd(DateTime.fromMillisecondsSinceEpoch(t ?? DateTime.now().millisecondsSinceEpoch));

/// Allowed hours ("giờ dùng máy"): {on, days: {"0".."6" (0 = Sunday): [["07:00","21:00"], …]}, extra_until}.
/// Returns (locked now by the schedule, when it opens again). Decided by the phone's clock, also offline.
(bool, int?) schedState(Object? S, [int? t]) {
  if (S is! Map || S['on'] != true) return (false, null);
  t ??= DateTime.now().millisecondsSinceEpoch;
  final extra = S['extra_until'] as int?;
  if (extra != null && t < extra) return (false, null);
  if (openToday(S, t)) return (false, null);
  int mins(String x) => int.parse(x.substring(0, 2)) * 60 + int.parse(x.substring(3, 5));
  List<List<String>> win(int day) => [
    for (final w in (S['days'] as Map?)?['$day'] as List? ?? []) [w[0] as String, w[1] as String],
  ];
  final now = DateTime.fromMillisecondsSinceEpoch(t);
  final day = now.weekday % 7, cur = now.hour * 60 + now.minute;
  if (win(day).any((w) => mins(w[0]) <= cur && cur < mins(w[1]))) return (false, null);
  final midnight = DateTime(now.year, now.month, now.day);
  for (var k = 0; k < 8; k++) {
    final starts = win((day + k) % 7).map((w) => mins(w[0])).toList()..sort();
    for (final a in starts) {
      final d = DateTime(midnight.year, midnight.month, midnight.day + k, a ~/ 60, a % 60).millisecondsSinceEpoch;
      if (d > t) return (true, d);
    }
  }
  return (true, null);
}
