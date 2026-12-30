// Dates, sizes and durations, written the same way everywhere.
import 'i18n.dart';

String two(int n) => n.toString().padLeft(2, '0');

/// 30/12/2026 14:05
String dateTime(DateTime d) => '${day(d)} ${hourMinute(d)}';
String day(DateTime d) => '${two(d.day)}/${two(d.month)}/${d.year}';
String hourMinute(DateTime d) => '${two(d.hour)}:${two(d.minute)}';

/// For the name of a file: 20261230-1405 (with [seconds]: 20261230-140507).
String stamp(DateTime d, {bool seconds = false}) => '${d.year}${two(d.month)}${two(d.day)}-${two(d.hour)}${two(d.minute)}${seconds ? two(d.second) : ''}';

/// Always in megabytes: 12.3 MB (the log, and lists where sizes are compared).
String mb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} MB';

/// In the unit that reads best: 812 B, 14 KB, 3.2 MB, 1.4 GB (o, Ko, Mo, Go in French).
String fileSize(int bytes) {
  final u = language.value == 'fr' ? const ['o', 'Ko', 'Mo', 'Go', 'To'] : const ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var i = 0;
  while (v >= 1000 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  final n = i == 0 || v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
  return '${language.value == 'fr' ? n.replaceAll('.', ',') : n} ${u[i]}';
}

/// 4.2 s, 38 s, 3 min 12 s
String duration(double seconds) => seconds < 60 ? '${seconds.toStringAsFixed(seconds < 10 ? 1 : 0)} s' : '${seconds ~/ 60} min ${(seconds % 60).floor()} s';

/// A name that Windows accepts for a file or a folder.
String safeName(String s) {
  final n = s.trim().replaceAll(RegExp(r'[\\/:*?"<>|\s\x00-\x1f]+'), '_').replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  return n.isEmpty ? '_' : n;
}
