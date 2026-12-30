// The Backups, Restore and Files pages of a target, without a server: what they show, what the mouse and the keyboard
// do, in English and in French. Run: flutter test test/cible_screens_test.dart --update-goldens
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/app_state.dart';
import 'package:deploiement/backups_view.dart';
import 'package:deploiement/files_view.dart';
import 'package:deploiement/git.dart';
import 'package:deploiement/i18n.dart';
import 'package:deploiement/main.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/restore_session.dart';

import 'support.dart';

final settingsFolder = Directory(p.join(Directory.systemTemp.path, 'deploy-screens'));

(AppState, Target) sample() {
  final a = Target(id: 'aaaa', name: 'production', url: 'https://shop.example.com', transport: Transport.sftp, host: 'x', user: 'x', environment: 'production');
  final b = Target(id: 'bbbb', name: 'staging', url: 'http://staging.example.lan/shop', transport: Transport.folder, remotePath: r'\\server\www\shop', environment: 'staging');
  final app = AppState(settings: AppSettings()..backupFolder = settingsFolder.path, projects: [Project(id: 'p', name: 'demo-shop', targets: [a, b])], persist: false);
  app.health['aaaa'] = app.health['bbbb'] = true;
  app.statuses['aaaa'] = {'agent': 10, 'php': '8.2.12'};
  final now = DateTime(2026, 12, 30, 14, 5);
  void add(Target t, DateTime d, String format, Map<String, dynamic> more) {
    final f = app.backups.free(t, d, format);
    if (more['status'] != 'failed') f.writeAsStringSync('x');
    app.backups.write(f, {
      'id': '${d.millisecondsSinceEpoch}', 'name': p.basename(f.path), 'format': format, 'date': d.toIso8601String(), 'target_id': t.id, 'cible': t.name, 'project': 'demo-shop',
      'environment': t.environment, 'url': t.baseUrl, 'status': 'done', 'seconds': 12.4, ...more,
    });
  }

  add(a, now, 'zip', {'size': 48213344, 'tables': 42, 'rows': 178204, 'files': 1312, 'seconds': 74.0, 'sha256': '9f2c' * 16, 'database': {'name': 'shop', 'version': '10.4.32-MariaDB'},
    'excluded': [['.env', 'sensitive'], ['cache/', 'excluded'], ['.deploy/', 'agent']], 'excluded_count': {'sensitive': 1, 'excluded': 1, 'agent': 2}});
  add(a, now.subtract(const Duration(days: 1)), 'sql', {'size': 6213344, 'tables': 42, 'rows': 178011});
  add(a, now.subtract(const Duration(days: 4)), 'zip', {'status': 'failed', 'error': 'Cannot reach the target (https://shop.example.com): connection refused', 'seconds': 21.0});
  add(b, now.subtract(const Duration(days: 9)), 'zip', {'status': 'incomplete', 'size': 31213344, 'tables': 41, 'rows': 9011, 'files': 1290, 'warnings': ['Could not be read on the target: uploads/locked.pdf']});
  return (app, a);
}

final folders = <String, List<Map<String, dynamic>>>{
  '': [
    for (final (i, n) in ['app', 'config', 'public', 'uploads', 'vendor'].indexed) {'n': n, 'd': true, 's': null, 'm': 1798000000 + i * 90000},
    {'n': '.env', 'd': false, 's': 312, 'm': 1797000000, 'p': true},
    {'n': 'composer.json', 'd': false, 's': 1840, 'm': 1797200000},
    {'n': 'index.php', 'd': false, 's': 2201, 'm': 1798100000},
    {'n': 'invoice 10.pdf', 'd': false, 's': 182044, 'm': 1798200000},
    {'n': 'invoice 9.pdf', 'd': false, 's': 90112, 'm': 1798300000},
    {'n': 'logo.png', 'd': false, 's': 48213, 'm': 1790000000},
    {'n': 'dump.sql', 'd': false, 's': 7340032, 'm': 1798400000},
  ],
  'uploads': [for (var i = 0; i < 12000; i++) {'n': 'photo $i.jpg', 'd': false, 's': 1000 + i, 'm': 1790000000 + i}],
};

Future<void> open(WidgetTester tester, AppState app, String route, {Size size = const Size(1440, 900), ThemeMode theme = ThemeMode.light}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.runAsync(fonts);
  app.route = route;
  await tester.pumpWidget(DeploiementApp(app, themeMode: theme));
  await tester.pumpAndSettle();
}

Future<void> shot(String name) => expectLater(find.byType(DeploiementApp), matchesGoldenFile('captures/$name.png'));

RestorePlan plan() => RestorePlan({
      'id': 'x', 'valid': true, 'problems': [], 'warnings': [], 'has_db': true, 'has_files': true,
      'manifest': {
        'format': 'cible-backup', 'cible': {'id': 'aaaa', 'name': 'production', 'project': 'demo-shop'}, 'source': {'environment': 'production', 'url': 'https://shop.example.com'},
        'exported_at': '2026-12-30T14:05:00', 'database': {'engine': 'MariaDB', 'version': '10.4.32-MariaDB', 'name': 'shop', 'tables': 3, 'rows': 178204},
      },
      'db': {
        'name': 'shop_staging', 'version': '10.4.32-MariaDB', 'only_target': [{'name': 'old_carts', 'rows': 12}],
        'tables': [
          {'name': 'clients', 'state': 'replace', 'rows_now': 811, 'rows_backup': 1204, 'changes': []},
          {'name': 'orders', 'state': 'replace', 'rows_now': 9120, 'rows_backup': 17011, 'changes': ['+ paid_at']},
          {'name': 'vouchers', 'state': 'new', 'rows_now': null, 'rows_backup': 40, 'changes': []},
        ],
      },
      'files': {
        'count': {'new': 14, 'same': 1290, 'different': 2, 'protected': 1, 'blocked': 0},
        'list': [
          ['index.php', 'different', 2201, 2100, '2026-12-02 10:11:00'], ['app/Cart.php', 'different', 9100, 9000, '2026-12-01 10:11:00'],
          ['uploads/invoice 10.pdf', 'new', 182044, null, null], ['.env', 'protected', 312, 330, '2026-11-02 10:11:00'],
        ],
      },
    }, uploaded: []);

void main() {
  Git.offline = true;
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    language.value = 'en';
    if (settingsFolder.existsSync()) settingsFolder.deleteSync(recursive: true);
    settingsFolder.createSync();
  });
  tearDown(() {
    FilesPage.testAgent = null;
    if (settingsFolder.existsSync()) settingsFolder.deleteSync(recursive: true);
  });

  testWidgets('backups of a target: the last one, the history, its details', (tester) async {
    final (app, _) = sample();
    await open(tester, app, 't:aaaa:backups', size: const Size(1440, 1000));
    expect(find.text('Last backup: 30/12/2026 14:05'), findsOneWidget);
    expect(find.text('Complete'), findsNWidgets(2));
    expect(find.text('Failed'), findsOneWidget);
    expect(find.text('Incomplete'), findsNothing, reason: 'the one of the other target');
    await shot('b1_backups');
    await tester.tap(find.text('Failed'));
    await tester.pumpAndSettle();
    expect(find.textContaining('connection refused'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(RowMenu).first);
    await tester.pumpAndSettle();
    for (final x in ['Restore…', 'Save a copy…', 'Show in its folder', 'Details…', 'Delete…']) {
      expect(find.text(x), findsOneWidget);
    }
    await tester.tap(find.text('Delete…'));
    await tester.pumpAndSettle();
    expect(find.text('Delete this backup?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.backups.list(target: app.target).length, 3);
    await tester.tap(find.byType(RowMenu).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete…'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(app.backups.list(target: app.target).length, 2);
  });

  testWidgets('every backup, in French and dark', (tester) async {
    final (app, _) = sample();
    language.value = 'fr';
    await open(tester, app, 'backups', theme: ThemeMode.dark);
    expect(find.text('Incomplète'), findsOneWidget);
    expect(find.text('Historique'), findsOneWidget);
    await shot('b2_all_backups_fr_dark');
  });

  testWidgets('restore: preview, choices, the name typed before the button works', (tester) async {
    final (app, _) = sample();
    final t = app.projects.first.targets[1];
    app.restore = RestoreSession(t, record: app.backups.list().first)..plan = plan();
    await open(tester, app, 't:bbbb:restore', size: const Size(1440, 1900));
    expect(find.textContaining('comes from another target: "demo-shop · production"'), findsOneWidget);
    expect(find.text('2 files are on the target with another content'), findsOneWidget);
    FilledButton run() => tester.widget(find.byKey(const ValueKey('restore-run')));
    expect(run().onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('restore-overwrite')));
    await tester.enterText(find.byType(TextField).last, 'staging');
    await tester.pumpAndSettle();
    expect(find.text('2 files are replaced'), findsOneWidget);
    expect(run().onPressed, isNotNull);
    await shot('b3_restore_preview');
    await tester.tap(find.text('Files only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('tables are replaced'), findsNothing);
    app.restore!.result = RestoreResult({'restored': true, 'run': 'x-run', 'db': {'tables': 3, 'rows': 18255, 'missing': [], 'rows_differ': [], 'orphans': []}, 'files': {'written': 2, 'created': 14, 'kept': 0},
      'recovery': {'db': 'db-20261230-1.sql.gz', 'files': 'files-20261230-1.zip'}});
    app.changed();
    await tester.pumpAndSettle();
    expect(find.text('Backup restored'), findsOneWidget);
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    await shot('b4_restore_result');
  });

  testWidgets('files: folders, path, back, sorting, selection, keyboard, search, 12 000 files', (tester) async {
    final (app, _) = sample();
    final asked = <String>[];
    FilesPage.testAgent = (a, q) async {
      asked.add('$a ${jsonEncode(q)}');
      if (a == 'fs_search') return {'ok': true, 'entries': [{'path': 'uploads/photo 77.jpg', 'n': 'photo 77.jpg', 'd': false, 's': 5, 'm': 1790000000}], 'cut': false};
      if (a == 'fs_list') return {'ok': true, 'entries': folders[q['path']] ?? [], 'writable': true, 'root': '/home/shop/public_html', 'cut': false};
      return {'ok': true};
    };
    await open(tester, app, 't:aaaa:files');
    double y(String path) => tester.getTopLeft(find.byKey(ValueKey('file-$path'))).dy;
    expect(y('invoice 9.pdf') < y('invoice 10.pdf'), true, reason: 'natural order');
    expect(y('vendor') < y('.env'), true, reason: 'folders first');
    Future<void> tap(String path) async {
      await tester.tap(find.byKey(ValueKey('file-$path')));
      await tester.pump(const Duration(milliseconds: 500));
    }

    await tap('index.php');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tap('logo.png');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pumpAndSettle();
    expect(find.textContaining('2 selected'), findsOneWidget);
    await shot('f1_files');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tap('composer.json');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pumpAndSettle();
    expect(find.textContaining('12 selected'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.textContaining('selected'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('files-sort-size')));
    await tester.pumpAndSettle();
    expect(y('dump.sql') < y('invoice 10.pdf'), true, reason: 'the biggest first');
    // rename
    await tap('logo.png');
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('files-name')), 'a/b');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('files-name-ok'))).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('files-name')), 'brand.png');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('files-name-ok')));
    await tester.pumpAndSettle();
    expect(asked, contains('fs_move {"moves":[{"from":"logo.png","to":"brand.png"}]}'));
    // delete asks first
    await tap('index.php');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(asked.where((x) => x.startsWith('fs_delete')), isEmpty);
    // drag a file onto a folder
    final g = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('file-index.php'))), kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(0, -20));
    await tester.pump();
    await g.moveTo(tester.getCenter(find.byKey(const ValueKey('file-uploads'))));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(asked, contains('fs_move {"moves":[{"from":"index.php","to":"uploads/index.php"}]}'));
    // a folder of 12 000 files, by double click
    await tester.pump(const Duration(seconds: 9));
    await tester.tap(find.byKey(const ValueKey('file-uploads')));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.byKey(const ValueKey('file-uploads')));
    await tester.pumpAndSettle();
    expect(find.textContaining('12 000 items'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(find.textContaining('1 selected'), findsOneWidget);
    expect(find.byKey(const ValueKey('crumb-uploads')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('files-search')), 'photo 7?');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('1 found'), findsOneWidget);
    expect(asked.last, 'fs_search {"path":"uploads","q":"photo 7?"}');
    await tester.tap(find.byKey(const ValueKey('files-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('file-composer.json')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('files-forward')));
    await tester.pumpAndSettle();
    expect(find.textContaining('12 000 items'), findsOneWidget);
    // right click
    await tester.tap(find.byKey(const ValueKey('files-up')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('file-dump.sql')), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy the path'), findsOneWidget);
  });

  testWidgets('files: an error, an empty folder, a narrow window', (tester) async {
    final (app, _) = sample();
    var fail = true;
    FilesPage.testAgent = (a, q) async => fail ? throw StateError('no answer') : {'ok': true, 'entries': [], 'writable': true, 'root': '/x'};
    await open(tester, app, 't:bbbb:files', size: const Size(760, 700));
    expect(find.text('This folder could not be read'), findsOneWidget);
    fail = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('This folder is empty'), findsOneWidget);
    await shot('f2_files_empty_narrow');
  });

  test('every text of the app has its French version', () {
    final missing = <String>[];
    for (final f in Directory('lib').listSync().whereType<File>().where((f) => f.path.endsWith('.dart') && !f.path.endsWith('fr.dart'))) {
      final s = f.readAsStringSync();
      for (final m in RegExp(r'''\btr\(\s*(r?)('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")''').allMatches(s)) {
        var t = m[2]!.substring(1, m[2]!.length - 1);
        if (m[1]!.isEmpty) t = t.replaceAllMapped(RegExp(r'\\(.)'), (x) => x[1] == 'n' ? '\n' : x[1]!);
        language.value = 'fr';
        if (tr(t) == t && !_same.contains(t)) missing.add('${p.basename(f.path)}: $t');
      }
    }
    language.value = 'en';
    File(p.join(Directory.systemTemp.path, 'deploy-missing-fr.txt')).writeAsStringSync(missing.toSet().join('\n'));
    expect(missing.toSet().join('\n'), '');
  });
}

/// Written the same in both languages.
const _same = {
  'Port', 'Tables', 'tables', 'Table', 'Structure', 'Page', 'OK', 'Structure (migrations)', 'Message', 'Type', 'Menu', 'Production', '{name} (clone)', 'simulation', 'Migrations',
  'Simulation', 'index', 'Null', 'Extra', 'agent {v}', 'SQL…', 'Transport', 'Agent', 'Date', 'Destination', //
};
