// Shared by the tests: where the local web server and MySQL are, and small helpers.
// DEPLOY_TEST_HTDOCS: the folder served as http://localhost/ — set it to a folder made for the tests, so that they
// never touch the sites of this PC.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

final htdocs = Platform.environment['DEPLOY_TEST_HTDOCS'] ?? r'C:\xampp8\htdocs';
final mysqlExe = Platform.environment['DEPLOY_TEST_MYSQL'] ?? r'C:\xampp8\mysql\bin\mysql.exe';

Future<String> sql(String q, {String db = ''}) async {
  final r = await Process.run(mysqlExe, ['-u', 'root', '-h', '127.0.0.1', '--default-character-set=utf8mb4', '-N', '-B', if (db.isNotEmpty) db, '-e', q]);
  if (r.exitCode != 0) throw StateError('${r.stderr}');
  return '${r.stdout}'.trim();
}

/// A file of a test project, its folders made when missing.
void writeIn(Directory root, String rel, String content) => File(p.join(root.path, rel))
  ..parent.createSync(recursive: true)
  ..writeAsStringSync(content);

/// The fonts of the app, for the screenshots.
Future<void> fonts() async {
  Future<void> load(String family, List<String> files) async {
    final l = FontLoader(family);
    for (final f in files.where((f) => File(f).existsSync())) {
      l.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
    }
    await l.load();
  }

  final flutter = Platform.environment['FLUTTER_ROOT'] ?? r'D:\flutter';
  await load('Segoe UI', [r'C:\Windows\Fonts\segoeui.ttf', r'C:\Windows\Fonts\seguisb.ttf', r'C:\Windows\Fonts\segoeuib.ttf']);
  await load('Bahnschrift', [r'C:\Windows\Fonts\bahnschrift.ttf']);
  await load('Cascadia Mono', [r'C:\Windows\Fonts\CascadiaMono.ttf', r'C:\Windows\Fonts\consola.ttf']);
  await load('MaterialIcons', [p.join(flutter, r'bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf')]);
}
