// The target (CIBLE) exported to this PC and restored, on isolated targets made for the test: SQL, ZIP, checksums,
// records, relationships, conflicts, undo, refused archives, failures that put everything back.
// Run: flutter test test/cible_backup_test.dart   (Apache and MySQL started; see support.dart)
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/agent_client.dart';
import 'package:deploiement/backup_library.dart';
import 'package:deploiement/i18n.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/zip_reader.dart';

import 'support.dart';

final from = Directory(p.join(htdocs, 'TEST_CIBLE_FROM')), to = Directory(p.join(htdocs, 'TEST_CIBLE_TO'));
const password = 'S3cret-backup-pw';

Future<void> seed(Directory d, String db, {bool full = true}) async {
  if (d.existsSync()) d.deleteSync(recursive: true);
  d.createSync(recursive: true);
  writeIn(d, '.env', 'DB_HOST=127.0.0.1\nDB_DATABASE=$db\nDB_USERNAME=deploy_test\nDB_PASSWORD=$password\n');
  await sql("CREATE USER IF NOT EXISTS 'deploy_test'@'%' IDENTIFIED BY '$password'; CREATE USER IF NOT EXISTS 'deploy_test'@'localhost' IDENTIFIED BY '$password';"
      "DROP DATABASE IF EXISTS $db; CREATE DATABASE $db CHARACTER SET utf8mb4; GRANT ALL ON $db.* TO 'deploy_test'@'%'; GRANT ALL ON $db.* TO 'deploy_test'@'localhost';");
  if (!full) return;
  writeIn(d, 'index.php', '<?php echo "source";');
  writeIn(d, 'uploads/été 2026/reçu n°1.txt', 'accents');
  writeIn(d, 'uploads/photo.bin', String.fromCharCodes(List.generate(3000, (i) => 33 + i * 7 % 90)));
  writeIn(d, 'cache/page.html', 'rebuilt');
  writeIn(d, 'error.log', 'noise');
  await sql('''
CREATE TABLE client (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(80) NOT NULL, UNIQUE KEY u_name (name)) AUTO_INCREMENT=501;
CREATE TABLE orders (id INT AUTO_INCREMENT PRIMARY KEY, client_id INT NOT NULL, total DECIMAL(10,2), note TEXT, KEY k_client (client_id), CONSTRAINT fk_client FOREIGN KEY (client_id) REFERENCES client (id) ON DELETE CASCADE);
INSERT INTO client (id, name) VALUES (1, 'Élodie; O''Brien'), (2, 'Zoé');
INSERT INTO orders (client_id, total, note) VALUES (1, 12.50, 'line 1\\nline 2'), (2, 99.99, NULL), (2, 0, '');
CREATE VIEW big AS SELECT * FROM orders WHERE total > 50;
''', db: db);
}

Target target(String name, Directory d) => Target(
    id: name.toLowerCase(), name: name, url: 'http://localhost/${p.basename(d.path)}', transport: Transport.folder, remotePath: d.path, environment: 'test');

/// Every file of a target but its agent and its private folder: path → content.
Map<String, String> tree(Directory d) => {
      for (final f in d.listSync(recursive: true).whereType<File>())
        if (!p.split(p.relative(f.path, from: d.path)).first.startsWith('.deploy') && !p.basename(f.path).startsWith('deploy-agent-'))
          p.relative(f.path, from: d.path).replaceAll('\\', '/'): '${sha256.convert(f.readAsBytesSync())}',
    };

Future<String> dump(String db) async {
  final out = StringBuffer();
  for (final t in ['client', 'orders', 'big']) {
    out.writeln(await sql('SHOW CREATE TABLE $t; SELECT * FROM $t ORDER BY 1', db: db));
  }
  return out.toString().replaceAll(RegExp(r'DEFINER=`[^`]+`@`[^`]+` '), ''); // a view belongs to who restores it
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  language.value = 'en';
  final settingsFolder = Directory.systemTemp.createTempSync('deploy-test-settings');
  Store.testFolder = settingsFolder.path;
  final log = Journal();
  final settings = AppSettings();
  final ops = Operations(settings, log);
  final library = BackupLibrary(settings);
  final a = target('From', from), b = target('To', to);
  final pr = Project(id: 'bk', name: 'backup-demo', targets: [a, b]);
  late BackupRecord zip, dbOnly;

  setUpAll(() async {
    await seed(from, 'test_cible_from');
    await seed(to, 'test_cible_to', full: false);
    await ops.placeAgent(a);
    await ops.placeAgent(b);
  });
  tearDownAll(() async {
    for (final d in [from, to, settingsFolder]) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    await sql("DROP DATABASE IF EXISTS test_cible_from; DROP DATABASE IF EXISTS test_cible_to; DROP USER IF EXISTS 'deploy_test'@'%'; DROP USER IF EXISTS 'deploy_test'@'localhost';");
  });

  test('complete export: ZIP with database, files, manifest and checksums; the target is not changed', () async {
    final before = tree(from), db = await dump('test_cible_from');
    zip = await ops.exportCible(pr, a, 'zip');
    expect(tree(from), before);
    expect(await dump('test_cible_from'), db);
    expect(zip.name, matches(r'^CIBLE_BACKUP_\d{4}-\d\d-\d\d\.zip$'));
    expect((zip.status, zip.tables, zip.files, zip.cible, zip.environment), (BackupStatus.done, 2, 3, 'From', 'test'));
    expect(await BackupLibrary.intact(zip), true);
    final z = await ZipReader.open(zip.file);
    expect(z.entries.map((e) => e.name).where((n) => !n.endsWith('/')).toSet(), {
      'database/database.sql', 'database/database_info.json', 'manifest.json', 'checksums.txt', //
      'files/index.php', 'files/uploads/photo.bin', 'files/uploads/été 2026/reçu n°1.txt',
    });
    for (final e in z.entries.where((e) => !e.folder)) {
      expect(await z.text(e), isNot(contains(password)), reason: e.name);
    }
    final i = await BackupInspection.of(zip.file);
    expect(i.problems, isEmpty);
    expect(i.manifest['archive_size'], zip.file.lengthSync());
    expect(i.manifest['database']['tables'], 2);
    expect(zip.excluded.map((x) => x.$1), containsAll(['.env', 'cache/', 'error.log']));
    expect(Directory(p.join(from.path, '.deploy', 'work')).listSync(), isEmpty, reason: 'nothing left on the target');
  });

  test('SQL export: a plain .sql the mysql client loads as it is', () async {
    dbOnly = await ops.exportCible(pr, a, 'sql');
    expect(dbOnly.name, endsWith('.sql'));
    expect(dbOnly.files, isNull);
    final i = await BackupInspection.of(dbOnly.file);
    expect((i.ok, i.tables), (true, 2));
    await sql('DROP DATABASE IF EXISTS test_cible_native; CREATE DATABASE test_cible_native CHARACTER SET utf8mb4');
    final load = await Process.start(mysqlExe, ['-u', 'root', '-h', '127.0.0.1', '--default-character-set=utf8mb4', 'test_cible_native']);
    await dbOnly.file.openRead().pipe(load.stdin);
    expect(await load.exitCode, 0);
    expect((await dump('test_cible_native')).replaceAll('test_cible_native', 'test_cible_from'), await dump('test_cible_from'));
    await sql('DROP DATABASE test_cible_native');
  });

  test('restore on an empty target: files, records, relationships; then undone', () async {
    final plan = await ops.checkRestore(b, local: zip.file);
    expect((plan.valid, plan.hasDb, plan.hasFiles, plan.count('new'), plan.tables.length), (true, true, true, 3, 2));
    expect(await sql("SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'test_cible_to'"), '0', reason: 'a check changes nothing');
    final r = await ops.runRestore(b, plan, db: true, files: true);
    expect(r.restored, true);
    expect(r.differences, isEmpty);
    expect(await dump('test_cible_to'), (await dump('test_cible_from')).replaceAll('test_cible_from', 'test_cible_to'));
    expect(await sql("INSERT INTO client (name) VALUES ('next'); SELECT LAST_INSERT_ID()", db: 'test_cible_to'), '501', reason: 'AUTO_INCREMENT kept');
    await expectLater(sql('INSERT INTO orders (client_id) VALUES (999)', db: 'test_cible_to'), throwsA(anything), reason: 'the foreign key is there');
    final src = tree(from), dst = tree(to);
    for (final f in ['index.php', 'uploads/photo.bin', 'uploads/été 2026/reçu n°1.txt']) {
      expect(dst[f], src[f], reason: f);
    }
    expect(File(p.join(to.path, '.env')).readAsStringSync(), contains('test_cible_to'), reason: 'its own settings are kept');
    final u = await ops.undoRestore(b, r.run);
    expect(u.stuck, false);
    expect(await sql("SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'test_cible_to'"), '0');
    expect(tree(to).keys, ['.env']);
    await ops.dropRestore(b, plan);
  });

  test('conflicts: shown before, skipped or replaced as chosen; database alone, files alone', () async {
    writeIn(to, 'index.php', '<?php echo "mine";');
    await sql("CREATE TABLE client (id INT PRIMARY KEY, name VARCHAR(80)); INSERT INTO client VALUES (7, 'here'); CREATE TABLE extra (id INT PRIMARY KEY); INSERT INTO extra VALUES (1)", db: 'test_cible_to');
    var plan = await ops.checkRestore(b, local: zip.file);
    expect((plan.count('new'), plan.count('different'), plan.replacedRows), (2, 1, 1));
    expect(plan.onlyTarget, ['extra']);
    expect(plan.list.firstWhere((x) => x.$2 == 'different').$1, 'index.php');
    var r = await ops.runRestore(b, plan, db: false, files: true);
    expect((r.restored, r.files['kept'], r.files['created']), (true, 1, 2));
    expect(File(p.join(to.path, 'index.php')).readAsStringSync(), contains('mine'));
    expect(await sql('SELECT name FROM client', db: 'test_cible_to'), 'here', reason: 'files only');
    await ops.dropRestore(b, plan);

    plan = await ops.checkRestore(b, local: dbOnly.file);
    expect((plan.hasDb, plan.hasFiles), (true, false));
    r = await ops.runRestore(b, plan, db: true, files: false);
    expect(r.restored, true);
    expect(await sql('SELECT COUNT(*) FROM client; SELECT COUNT(*) FROM extra', db: 'test_cible_to'), '2\n1'.replaceAll('\n', Platform.isWindows ? '\r\n' : '\n'), reason: 'a table that is not in the backup stays');
    await ops.dropRestore(b, plan);

    plan = await ops.checkRestore(b, local: zip.file);
    r = await ops.runRestore(b, plan, db: false, files: true, overwrite: true);
    expect(r.files['written'], 1);
    expect(File(p.join(to.path, 'index.php')).readAsStringSync(), contains('source'));
    await ops.undoRestore(b, r.run);
    expect(File(p.join(to.path, 'index.php')).readAsStringSync(), contains('mine'), reason: 'the recovery point');
    await ops.dropRestore(b, plan);
  });

  test('a failure in the middle: the target is put back as it was', () async {
    const state = 'CHECKSUM TABLE client, orders; SHOW TABLES';
    final before = '${tree(to)} ${await sql(state, db: 'test_cible_to')}';
    final f = File(p.join(settingsFolder.path, 'broken.sql'))
      ..writeAsStringSync("CREATE TABLE client (id INT PRIMARY KEY, name VARCHAR(80));\nINSERT INTO client VALUES (1,'a'),(1,'twice');\n");
    final plan = await ops.checkRestore(b, local: f);
    expect(plan.valid, true);
    final r = await ops.runRestore(b, plan, db: true, files: false);
    expect((r.restored, r.rolledBack), (false, true));
    expect('${r.failure['message']}', contains('Duplicate'));
    expect('${tree(to)} ${await sql(state, db: 'test_cible_to')}', before);
    await ops.dropRestore(b, plan);
  });

  test('refused files: damaged, changed, path traversal, not a backup; on this PC and on the target', () async {
    final before = tree(to);
    File bad(String name, List<int> bytes) => File(p.join(settingsFolder.path, name))..writeAsBytesSync(bytes);
    final good = zip.file.readAsBytesSync();
    final archive = ZipDecoder().decodeBytes(good);
    final changed = Archive();
    for (final f in archive.files.where((f) => f.isFile)) {
      changed.addFile(ArchiveFile.bytes(f.name, f.name == 'files/index.php' ? utf8.encode('<?php /* changed */') : f.readBytes()!));
    }
    final escape = Archive()..addFile(ArchiveFile.string('files/../../evil.php', 'x'));
    for (final (name, bytes) in [
      ('cut.zip', good.sublist(0, good.length ~/ 2)),
      ('changed.zip', ZipEncoder().encode(changed)),
      ('escape.zip', ZipEncoder().encode(escape)),
      ('other.zip', ZipEncoder().encode(Archive()..addFile(ArchiveFile.string('readme.txt', 'x')))),
    ]) {
      final f = bad(name, bytes);
      expect((await BackupInspection.of(f)).ok, false, reason: '$name on this PC');
      final plan = await ops.checkRestore(b, local: f);
      expect(plan.valid, false, reason: '$name on the target');
      expect(plan.problems.map(RestorePlan.problem).join(), isNot(contains('null')));
      await ops.dropRestore(b, plan);
    }
    expect((await BackupInspection.of(bad('empty.sql', utf8.encode('SELECT 1;')))).ok, false);
    expect(File(p.join(p.dirname(to.path), 'evil.php')).existsSync(), false);
    expect(tree(to), before);
  });

  test('backups kept on the target: made, listed, downloaded, restored in one go', () async {
    await ops.backup(b);
    final l = await ops.backups(b);
    final db = l.firstWhere((x) => '${x['name']}'.startsWith('db-'))['name'] as String, files = l.firstWhere((x) => '${x['name']}'.startsWith('files-'))['name'] as String;
    await sql('DELETE FROM client', db: 'test_cible_to');
    writeIn(to, 'index.php', 'broken');
    await ops.restore(b, db: db, files: files);
    expect(await sql('SELECT COUNT(*) FROM client', db: 'test_cible_to'), '2');
    expect(File(p.join(to.path, 'index.php')).readAsStringSync(), contains('mine'));
    final copy = File(p.join(settingsFolder.path, db));
    await ops.downloadTargetBackup(b, db, copy);
    expect((await BackupInspection.of(copy)).tables, greaterThan(1), reason: 'a .sql.gz is read');
    await ops.deleteTargetBackup(b, db);
    expect((await ops.backups(b)).map((x) => x['name']), isNot(contains(db)));
  });

  test('the history: newest first, per target, failures kept, delete removes both files', () async {
    final lost = target('Gone', Directory(p.join(htdocs, 'TEST_CIBLE_NOWHERE')));
    await expectLater(ops.exportCible(pr, lost, 'zip'), throwsA(isA<AgentError>()));
    final all = library.list();
    expect(all.length, 3);
    expect(all.first.status, BackupStatus.failed);
    expect(all.first.error, isNotEmpty);
    expect(all.first.present, false);
    expect(library.list(target: a).length, 2);
    final again = await ops.exportCible(pr, a, 'zip');
    expect(again.name, endsWith('_2.zip'));
    library.delete(again);
    expect(again.file.existsSync() || again.sheet.existsSync(), false);
    expect(library.list(target: a).length, 2);
    expect(BackupLibrary.refuse(p.join(htdocs, 'backups')), isNotNull, reason: 'never in a published folder');
    expect([for (final r in library.list()) jsonEncode(r.json)].join(), isNot(contains(password)));
  });

  test('file manager: list, folder, send, no silent overwrite, move, search, bin, protected and outside paths', () async {
    await ops.openFiles(b);
    Future<List<String>> names(String path) async => [for (final e in (await ops.fs(b, 'fs_list', {'path': path}))['entries'] as List) '${(e as Map)['n']}'];
    expect(await names(''), containsAll(['.env', 'index.php', 'uploads']));
    expect((await names('')).where((n) => n.startsWith('deploy-agent') || n == '.deploy'), isEmpty);
    await ops.fs(b, 'fs_mkdir', {'path': 'docs'});
    final f = File(p.join(settingsFolder.path, 'note.txt'))..writeAsStringSync('one');
    expect(await ops.sendFile(b, f, 'docs/note.txt'), true);
    f.writeAsStringSync('two');
    expect(await ops.sendFile(b, f, 'docs/note.txt'), false, reason: 'already there');
    expect(File(p.join(to.path, 'docs', 'note.txt')).readAsStringSync(), 'one');
    expect(await ops.sendFile(b, f, 'docs/note.txt', replace: true), true);
    await ops.fs(b, 'fs_move', {'moves': [{'from': 'docs/note.txt', 'to': 'uploads/renamed.txt'}]});
    expect(((await ops.fs(b, 'fs_search', {'path': '', 'q': 'renam'}))['entries'] as List).single['path'], 'uploads/renamed.txt');
    final back = File(p.join(settingsFolder.path, 'back.txt'));
    await ops.fetchFile(b, 'uploads/renamed.txt', back);
    expect(back.readAsStringSync(), 'two');
    final many = File(p.join(settingsFolder.path, 'many.zip'));
    await ops.fetchSelection(b, ['uploads', 'index.php'], many);
    expect((await ZipReader.open(many)).entries.map((e) => e.name), containsAll(['index.php', 'uploads/renamed.txt']));
    await ops.fs(b, 'fs_delete', {'paths': ['uploads/renamed.txt']});
    expect(await names('uploads'), isNot(contains('renamed.txt')));
    final bin = (await ops.fs(b, 'fs_bin'))['items'] as List;
    await ops.fs(b, 'fs_bin_do', {'ids': [bin.first['id']], 'do': 'restore'});
    expect(await names('uploads'), contains('renamed.txt'));
    for (final path in ['..', '../TEST_CIBLE_FROM', 'uploads/../../x', '.deploy', b.agentName, r'C:\Windows']) {
      await expectLater(ops.fs(b, 'fs_list', {'path': path}), throwsA(isA<AgentError>()), reason: path);
    }
    await expectLater(ops.fetchFile(b, '.env', back), throwsA(isA<AgentError>()));
    await expectLater(ops.fs(b, 'fs_delete', {'paths': ['.env']}), throwsA(isA<AgentError>()));
  });
}
