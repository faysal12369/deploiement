// The database settings typed in the app, written into the config of a real target at each deployment; the complete
// ZIP before; the two sides of the file manager. Run: flutter test test/site_config_deploy_test.dart   (Apache and
// MySQL started; see support.dart)
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/agent_client.dart';
import 'package:deploiement/diff_view.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/results.dart';

import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('typed settings reach the config of the target, never the file of this PC', () async {
    final src = Directory.systemTemp.createTempSync('site-config-src'), site = Directory(p.join(htdocs, 'TEST_SITE_CONFIG'));
    final store = Directory.systemTemp.createTempSync('site-config-app');
    Store.testFolder = store.path;
    const local = "<?php\nclass Database {\n    // private \$host = \"other\";\n    private \$host = \"127.0.0.1\";\n    private \$db_name = \"dev_only\";\n    private \$username = \"dev\";\n    private \$password = \"dev-secret\";\n}\n";
    writeIn(src, 'config/db.php', local);
    writeIn(src, 'index.php', '<?php echo "v1";');
    final settings = AppSettings()..backupFolder = p.join(store.path, 'zips');
    final ops = Operations(settings, Journal());
    final pr = Project(id: 'sc', name: 'site-config', folder: src.path, keep: ['.env', 'uploads/']);
    final t = Target(
        id: 'sc', name: 'prod', url: 'http://localhost/TEST_SITE_CONFIG', transport: Transport.folder, remotePath: site.path,
        db: DbSettings(name: 'test_site_config', user: 'siteuser', pass: "p'w \$1"), siteConfig: 'config/db.php');
    pr.targets.add(t);
    String onSite(String rel) => File(p.join(site.path, rel)).readAsStringSync();
    try {
      if (site.existsSync()) site.deleteSync(recursive: true);
      site.createSync(recursive: true);
      writeIn(site, 'uploads/photo.txt', 'kept');
      writeIn(site, '.env', 'APP_KEY=server-only\nDB_HOST=x\nDB_DATABASE=x\n');
      await sql("DROP DATABASE IF EXISTS test_site_config; CREATE DATABASE test_site_config; CREATE OR REPLACE USER 'siteuser'@'%' IDENTIFIED BY 'p\\'w \$1'; GRANT ALL ON test_site_config.* TO 'siteuser'@'%'; CREATE TABLE test_site_config.people (id INT PRIMARY KEY, name VARCHAR(20)); INSERT INTO test_site_config.people VALUES (1, 'Ana');");
      await ops.placeAgent(t);
      expect(await ops.tryTransfer(t), isNotEmpty);
      expect(await ops.tryDatabase(t), contains('Connected: 1 tables'));

      final r = await ops.simulate(pr, t);
      expect(r.newFiles.toSet(), {'config/db.php', 'index.php'});
      expect((await ops.deploy(pr, t, package: r.package)).ok, true);
      expect(onSite('config/db.php'), contains("private \$db_name = 'test_site_config';"));
      expect(onSite('config/db.php'), contains(r"private $password = 'p\'w $1';"));
      expect(onSite('config/db.php'), contains('// private \$host = "other";'));
      expect(File(p.join(src.path, 'config', 'db.php')).readAsStringSync(), local, reason: 'the file of this PC does not change');
      expect((await ops.simulate(pr, t)).upToDate, true, reason: 'the same settings: nothing to send');

      // the comparison shows what is sent, without the passwords
      t.db.pass = 'other-secret';
      final (a, b) = await fileVersions(settings, pr, t, 'config/db.php', 'M');
      final both = '${utf8.decode(a!)}${utf8.decode(b!)}';
      expect(both, isNot(anyOf(contains('other-secret'), contains('dev-secret'), contains(r"p\'w"))));
      expect(utf8.decode(a) == utf8.decode(b), false);

      // wrong settings: refused before anything is sent
      writeIn(src, 'index.php', '<?php echo "v2";');
      await expectLater(ops.deploy(pr, t), throwsA(isA<AgentError>()));
      expect(onSite('index.php'), contains('v1'));
      t.db.pass = "p'w \$1";

      // the complete ZIP before the update: every file, the kept ones too, and the database
      final zip = await ops.exportCible(pr, t, 'zip');
      final names = ZipDecoder().decodeBytes(zip.file.readAsBytesSync()).files.map((f) => f.name).toList();
      expect(names.any((n) => n.endsWith('uploads/photo.txt')), true);
      expect(names.any((n) => n.endsWith('index.php')), true);
      expect(names.any((n) => n.contains('.sql')), true);
      final done = await ops.deploy(pr, t, parts: const DeployParts(zip: true), zip: zip.file.path);
      expect((done.ok, onSite('index.php').contains('v2')), (true, true));
      expect(DeployResult.fromJson(done.toJson()).zip, zip.file.path);

      // a file kept on the target: its own copy is changed, the rest of it stays
      t.siteConfig = '.env';
      final rewritten = await ops.deploy(pr, t);
      expect(rewritten.ok, true);
      // what it was is in the backup made on the target just before; the other kept files, never touched, are not
      final before = ZipDecoder().decodeBytes(File(p.join(site.path, t.privateDir, 'backups', rewritten.backups.last)).readAsBytesSync());
      expect(utf8.decode(before.findFile('.env')!.content as List<int>), 'APP_KEY=server-only\nDB_HOST=x\nDB_DATABASE=x\n');
      expect(before.findFile('uploads/photo.txt'), null);
      expect(onSite('.env'), startsWith('APP_KEY=server-only\nDB_HOST=127.0.0.1\nDB_DATABASE=test_site_config\n'));
      expect(File(p.join(src.path, '.env')).existsSync(), false);

      // a file that is not a config: refused, nothing sent
      t.siteConfig = 'index.php';
      await expectLater(ops.simulate(pr, t), throwsA(isA<AgentError>().having((e) => '$e', 'message', contains('index.php'))));

      // sending says how many bytes went
      final seen = <int>[];
      final big = File(p.join(store.path, 'big.bin'))..writeAsBytesSync(Uint8List(3 * 1024 * 1024 + 7));
      ops.log.addListener(() => ops.log.transfer == null ? null : seen.add(ops.log.transfer!.done));
      await ops.sendFile(t, big, 'big.bin', onBytes: (n, total) => ops.log.sending('big', n, total));
      expect(seen.last, big.lengthSync());
      expect(File(p.join(site.path, 'big.bin')).lengthSync(), big.lengthSync());
    } finally {
      if (site.existsSync()) site.deleteSync(recursive: true);
      src.deleteSync(recursive: true);
      Store.testFolder = null;
      store.deleteSync(recursive: true);
      await sql("DROP DATABASE IF EXISTS test_site_config; DROP USER IF EXISTS 'siteuser'@'%';");
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
