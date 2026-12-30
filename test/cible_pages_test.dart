// The Backups, Restore and Files pages with real targets made for the test: export, restore on another target, undo,
// send files over existing ones — only with the buttons of the pages.
// Run: flutter test test/cible_pages_test.dart   (Apache and MySQL started; see support.dart)
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/app_state.dart';
import 'package:deploiement/git.dart';
import 'package:deploiement/i18n.dart';
import 'package:deploiement/main.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/pickers.dart';

import 'support.dart';

final a = Directory(p.join(htdocs, 'TEST_PAGES_A')), b = Directory(p.join(htdocs, 'TEST_PAGES_B'));

void main() {
  Git.offline = true;
  testWidgets('export, restore elsewhere, undo, send over a file: with the pages', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 2200);
    addTearDown(tester.view.reset);
    HttpOverrides.global = null;
    await tester.runAsync(fonts);
    language.value = 'en';
    final settings = (await tester.runAsync(() async => Directory.systemTemp.createTempSync('deploy-pages')))!;
    Store.testFolder = settings.path;

    bool shown(Object x) => (x is Finder ? x : find.text('$x')).evaluate().isNotEmpty;

    Future<void> until(bool Function() done, String what) async {
      // a loader that turns never settles: wait for the end of it too
      for (var i = 0; i < 160 && (!done() || shown(find.byType(LinearProgressIndicator)) || shown(find.byType(CircularProgressIndicator))); i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(done(), true, reason: what);
      await tester.pumpAndSettle();
    }

    Future<void> press(String key) async {
      final f = find.byKey(ValueKey(key));
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pump(const Duration(milliseconds: 100));
    }

    Target target(String id, Directory d) => Target(id: id, name: id, url: 'http://localhost/${p.basename(d.path)}', transport: Transport.folder, remotePath: d.path, environment: 'test');
    final ta = target('source', a), tb = target('dest', b);
    final app = AppState(settings: AppSettings(), projects: [Project(id: 'p', name: 'pages', targets: [ta, tb])], persist: false);
    try {
      await tester.runAsync(() async {
        for (final (d, t, db, name) in [(a, ta, 'test_pages_a', 'from A'), (b, tb, 'test_pages_b', 'from B')]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
          writeIn(d, '.env', 'DB_HOST=127.0.0.1\nDB_DATABASE=$db\nDB_USERNAME=root\nDB_PASSWORD=\n');
          writeIn(d, 'index.php', '<?php echo "$name";');
          await sql('DROP DATABASE IF EXISTS $db; CREATE DATABASE $db CHARACTER SET utf8mb4;');
          await sql("CREATE TABLE notes (id INT PRIMARY KEY, text VARCHAR(50)); INSERT INTO notes VALUES (1, '$name');", db: db);
          await Operations(app.settings, Journal()).placeAgent(t);
        }
        writeIn(a, 'only-a.txt', 'a');
        await sql("INSERT INTO notes VALUES (2, 'more')", db: 'test_pages_a');
      });
      Future<String> noteOfB() async => (await tester.runAsync(() => sql('SELECT GROUP_CONCAT(text ORDER BY id) FROM notes', db: 'test_pages_b')))!;
      String index() => File(p.join(b.path, 'index.php')).readAsStringSync();

      app.route = 't:source:backups';
      await tester.pumpWidget(DeploiementApp(app, themeMode: ThemeMode.light));
      await tester.pumpAndSettle();
      await press('export-zip');
      await until(() => !app.busy && app.backups.list().isNotEmpty, 'exported');
      final made = app.backups.list().single;
      expect((made.tables, made.files), (1, 2));
      expect(shown(made.name), true);
      await tester.pump(const Duration(seconds: 9));

      // ---- restored on the other target
      app.go('t:dest:restore');
      await tester.pumpAndSettle();
      app.restore!.choose(record: made);
      app.changed();
      await tester.pumpAndSettle();
      expect(shown(find.textContaining('comes from another target')), true);
      await press('restore-check');
      await until(() => !app.busy && app.restore?.plan != null, 'checked: ${app.journal.lines.lastOrNull?.text}');
      expect(await noteOfB(), 'from B', reason: 'a check changes nothing');
      expect(shown('1 file is on the target with another content'), true);
      await press('restore-overwrite');
      await tester.enterText(find.descendant(of: find.byKey(const ValueKey('restore-typed')), matching: find.byType(TextField)), 'dest');
      await tester.pumpAndSettle();
      await press('restore-run');
      await until(() => !app.busy && app.restore?.result != null, 'restored: ${app.journal.lines.lastOrNull?.text}');
      expect(shown('Backup restored'), true);
      expect((await noteOfB(), index(), File(p.join(b.path, 'only-a.txt')).existsSync()), ('from A,more', '<?php echo "from A";', true));
      expect(File(p.join(b.path, '.env')).readAsStringSync(), contains('test_pages_b'), reason: 'its own settings stay');

      // ---- undone
      await press('restore-undo');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Undo'));
      await until(() => !app.busy && !app.restore!.result!.restored, 'undone');
      expect((await noteOfB(), index(), File(p.join(b.path, 'only-a.txt')).existsSync()), ('from B', '<?php echo "from B";', false));
      await press('restore-close');
      await until(() => !app.busy && app.route == 't:dest:backups', 'closed');

      // ---- files: one that is already there is asked about; replaced, the former one is in the bin
      app.go('t:dest:files');
      await until(() => shown(find.byKey(const ValueKey('file-index.php'))), 'listed');
      final mine = Directory(p.join(settings.path, 'mine'));
      writeIn(mine, 'index.php', 'sent');
      writeIn(mine, 'new.txt', 'new');
      Future<void> send() async {
        testAnswers = [[p.join(mine.path, 'index.php'), p.join(mine.path, 'new.txt')].join('\n')];
        await press('files-send');
      }

      await send();
      await until(() => shown('1 file is already on the target'), 'asked');
      await tester.tap(find.byKey(const ValueKey('files-skip')));
      await until(() => !app.busy && shown(find.byKey(const ValueKey('file-new.txt'))), 'sent');
      expect(index(), '<?php echo "from B";');
      await send();
      await until(() => shown('2 files are already on the target'), 'asked again');
      await tester.tap(find.byKey(const ValueKey('files-replace')));
      await until(() => !app.busy && index() == 'sent', 'replaced');
      await press('files-bin');
      await until(() => shown(find.text('Empty the bin…')), 'the bin');
      expect(find.descendant(of: find.byType(Dialog), matching: find.text('index.php')), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 9));

      // ---- the other way: from the target to the project of this PC; the file replaced goes to the Recycle Bin
      final binned = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('deploiement/shell'), (c) async {
        for (final x in c.arguments as List) {
          binned.add(p.basename('$x'));
          File('$x').deleteSync();
        }
        return true;
      });
      final work = Directory(p.join(settings.path, 'work-copy'));
      writeIn(work, 'index.php', '<?php echo "mine";');
      app.projects.first.folder = work.path;
      app.go('t:dest:backups');
      await tester.pumpAndSettle();
      app.go('t:dest:files');
      await until(() => shown(find.byKey(const ValueKey('file-new.txt'))) && shown(find.byKey(const ValueKey('pc-index.php'))), 'both sides');
      await tester.tap(find.byKey(const ValueKey('files-all')));
      await tester.pump();
      await press('side-bring');
      await until(() => shown('1 file is already on this PC'), 'asked before replacing on this PC');
      expect(File(p.join(work.path, 'index.php')).readAsStringSync(), contains('mine'));
      await tester.tap(find.byKey(const ValueKey('pc-replace')));
      await until(() => !app.busy && File(p.join(work.path, 'new.txt')).existsSync(), 'brought here');
      expect(File(p.join(work.path, 'index.php')).readAsStringSync(), 'sent');
      expect(binned, ['index.php']);
      expect(File(p.join(work.path, '.env')).existsSync(), false, reason: 'the secrets stay on the target');
      expect(work.listSync(recursive: true).where((e) => e.path.endsWith('.part')), isEmpty);
      await tester.pump(const Duration(seconds: 9));

      // ---- Deploy: the complete ZIP first; when it cannot be made, nothing is deployed
      app.projects.first.keep = ['.env', 'uploads/'];
      writeIn(work, 'index.php', '<?php echo "update";');
      Future<void> deploy(String backups) async {
        app.settings.backupFolder = backups;
        app.go('t:dest');
        await tester.pumpAndSettle();
        await press('target-deploy');
        await until(() => shown(find.byKey(const ValueKey('confirm-deploy'))), 'asked: ${app.journal.lines.lastOrNull?.text}');
        await tester.tap(find.byKey(const ValueKey('confirm-deploy')));
        await until(() => !app.busy && shown(find.byKey(const ValueKey('deploy-end-ok'))), 'finished');
      }

      final blocked = File(p.join(settings.path, 'not-a-folder'))..writeAsStringSync('x');
      await deploy(p.join(blocked.path, 'backups'));
      expect(find.textContaining('nothing was deployed'), findsWidgets);
      expect(index(), 'sent');
      await press('deploy-end-ok');
      await tester.pumpAndSettle();
      await deploy('');
      expect(index(), '<?php echo "update";');
      final zips = app.backups.list(target: tb).where((x) => x.present && x.format == 'zip');
      expect(zips.length, 1);
      expect(app.lastResult['dest']!.zip, zips.first.file.path);
      expect(find.textContaining('Backup before the update'), findsWidgets);
      await press('deploy-end-ok');
      await tester.pump(const Duration(seconds: 9));
    } finally {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('deploiement/shell'), null);
      await tester.runAsync(() async {
        for (final d in [a, b, settings]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
        await sql('DROP DATABASE IF EXISTS test_pages_a; DROP DATABASE IF EXISTS test_pages_b;');
      });
      Store.testFolder = null;
      testAnswers = null;
    }
  });
}
