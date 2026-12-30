// The screens of 1.2.0 without a server: the settings of a target, what is shown while files are sent, the files of
// this PC next to those of the target. Run: flutter test test/two_sides_test.dart --update-goldens
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/app_state.dart';
import 'package:deploiement/dialogs.dart';
import 'package:deploiement/files_view.dart';
import 'package:deploiement/git.dart';
import 'package:deploiement/i18n.dart';
import 'package:deploiement/main.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/pickers.dart';
import 'package:deploiement/results.dart';

import 'support.dart';

final root = Directory(p.join(Directory.systemTemp.path, 'deploy-two-sides', 'demo-shop'));

(AppState, Target) sample() {
  final t = Target(id: 'aaaa', name: 'production', url: 'https://shop.example.com', host: 'ftp.example.com', user: 'shop', pass: 'x', remotePath: '/public_html', environment: 'production',
      db: DbSettings(host: 'localhost', name: 'shop_prod', user: 'shop_user', pass: 'secret-db'), siteConfig: 'config/db.php');
  final app = AppState(settings: AppSettings(), projects: [Project(id: 'p', name: 'demo-shop', folder: root.path, targets: [t])], persist: false);
  app.health['aaaa'] = true;
  app.statuses['aaaa'] = {'agent': 10, 'php': '8.2.12'};
  return (app, t);
}

Future<void> open(WidgetTester tester, AppState app, String route, {Size size = const Size(1440, 900), ThemeMode theme = ThemeMode.light, bool settle = true}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.runAsync(fonts);
  app.route = route;
  await tester.pumpWidget(DeploiementApp(app, key: UniqueKey(), themeMode: theme));
  if (!settle) return tester.pump(const Duration(milliseconds: 600));
  await tester.pumpAndSettle();
  for (var i = 0; i < 25; i++) {
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 10))); // the project is searched for its config
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<void> shot(String name) => expectLater(find.byType(DeploiementApp), matchesGoldenFile('captures/$name.png'));

void main() {
  setUp(() {
    Git.offline = true;
    language.value = 'en';
    if (root.existsSync()) root.deleteSync(recursive: true);
    writeIn(root, 'config/db.php', "<?php\nclass Database {\n  private \$host = 'localhost';\n  private \$db_name = 'shop';\n  private \$username = 'root';\n  private \$password = '';\n}\n");
    writeIn(root, 'index.php', '<?php echo "new version";');
    writeIn(root, 'composer.json', '{"name": "demo/shop"}');
    writeIn(root, 'about.php', '<?php echo "About us";');
    writeIn(root, 'public/site.css', 'body { margin: 0 }');
    for (final f in root.listSync(recursive: true).whereType<File>()) {
      f.setLastModifiedSync(DateTime(2026, 12, 29, 10, 12));
    }
  });
  tearDown(() {
    FilesPage.testAgent = null;
    FilesPage.testCompare = null;
    testAnswers = null;
    root.parent.deleteSync(recursive: true);
  });

  testWidgets('settings: ways of sending, database typed, config of the site', (tester) async {
    final (app, t) = sample();
    await open(tester, app, 't:aaaa:settings', size: const Size(1440, 1700));
    expect(find.textContaining('Ready: host, database, user and password'), findsOneWidget);
    expect(tester.widget<EditableText>(find.text('secret-db')).obscureText, true);
    await shot('s1_settings');
    await tester.enterText(find.descendant(of: find.byKey(const ValueKey('site-config')), matching: find.byType(TextField)), 'index.php');
    await tester.pumpAndSettle();
    expect(find.textContaining('No database settings the app can change'), findsOneWidget);
    await tester.enterText(find.descendant(of: find.byKey(const ValueKey('site-config')), matching: find.byType(TextField)), '.env');
    await tester.pumpAndSettle();
    expect(find.textContaining('kept on the target'), findsOneWidget);
    // another way of sending: its port, unless one was typed
    await tester.tap(find.byKey(const ValueKey('via-sftp')));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect((t.transport, t.port, t.siteConfig), (Transport.sftp, 22, '.env'));
    await tester.tap(find.byKey(const ValueKey('via-hand')));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(find.text('Project folder on the server'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('via-folder')));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(t.transport, Transport.folder);
    // read on the target again: nothing typed is kept, nothing is written
    await tester.tap(find.byKey(const ValueKey('db-auto')));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect((t.db.isSet, t.siteConfig), (false, ''));
    // typed anew: the config file found in the project is proposed
    await tester.pumpWidget(const SizedBox());
    await open(tester, app, 't:aaaa:settings', size: const Size(1440, 1700));
    await tester.tap(find.byKey(const ValueKey('db-typed')));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(find.text('config/db.php'), findsOneWidget);
    // narrow, dark, in French
    language.value = 'fr';
    await open(tester, app, 't:aaaa:settings', size: const Size(760, 1900), theme: ThemeMode.dark);
    await shot('s2_settings_narrow_fr');
    expect(tester.takeException(), isNull);
  });

  testWidgets('while it is sent: stages, bytes, speed', (tester) async {
    final (app, _) = sample();
    app
      ..busy = true
      ..busyTarget = 'aaaa'
      ..busySince = DateTime.now().subtract(const Duration(seconds: 14))
      ..activityOpen = false;
    app.journal
      ..step('Deploying "demo-shop" to "production": files, migrations, synced tables — the target keeps its data')
      ..plan(const [Stage.prepare, Stage.send, Stage.backup, Stage.database, Stage.files, Stage.check])
      ..at(Stage.send)
      ..ok('18 of 1 312 file(s) differ on the target: only they are sent.')
      ..sending('Package', 0, 48213344);
    app.journal.transfer!.told = app.journal.transfer!.since.add(const Duration(seconds: 6));
    app.journal.transfer!.done = 30213344;
    await open(tester, app, 't:aaaa', settle: false);
    expect(find.text('62 %'), findsOneWidget);
    expect(find.textContaining('left'), findsOneWidget);
    await shot('s3_sending');
    await open(tester, app, 't:aaaa', settle: false, size: const Size(700, 900), theme: ThemeMode.dark);
    await shot('s4_sending_narrow');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Deploy asks for the complete ZIP first, and remembers the choice', (tester) async {
    final (app, t) = sample();
    await open(tester, app, 't:aaaa');
    final r = Report(target: t.name, package: 'x.zip', plan: {'new': ['a.php'], 'changed': ['index.php'], 'removed': [], 'total': 9}, status: {});
    final answer = confirmDeploy(app.navigatorKey.currentContext!, t, r, lastZip: '29/12/2026 10:12, 46.0 MB');
    await tester.pumpAndSettle();
    await shot('s5_confirm_zip');
    await tester.tap(find.byKey(const ValueKey('confirm-deploy')));
    await tester.pumpAndSettle();
    expect((await answer)!.parts.zip, true);
    t.zipBefore = false;
    final other = confirmDeploy(app.navigatorKey.currentContext!, t, r);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-deploy')));
    await tester.pumpAndSettle();
    expect((await other)!.parts.zip, false);
    expect((Target.fromJson(t.toJson()).zipBefore, const DeployParts().zip), (false, false));
  });

  testWidgets('files: this PC next to the target, linked, compared, dragged across', (tester) async {
    final (app, t) = sample();
    final about = '<?php echo "About us";'.length, composer = '{"name": "demo/shop"}'.length;
    final there = <String, List<Map<String, dynamic>>>{
      '': [
        for (final n in ['config', 'public', 'uploads']) {'n': n, 'd': true, 'm': 1798000000},
        {'n': '.env', 'd': false, 's': 312, 'm': 1797000000, 'p': true},
        {'n': 'about.php', 'd': false, 's': about, 'm': 1797000000},
        {'n': 'composer.json', 'd': false, 's': composer, 'm': 1797000000},
        {'n': 'index.php', 'd': false, 's': 12, 'm': 1797000000},
      ],
      'public': [{'n': 'site.css', 'd': false, 's': 18, 'm': 1797000000}, {'n': 'old.css', 'd': false, 's': 5, 'm': 1797000000}],
      'uploads': [{'n': 'photo.jpg', 'd': false, 's': 5, 'm': 1797000000}],
    };
    final asked = <String>[];
    FilesPage.testAgent = (a, q) async {
      asked.add('$a ${q['path']}');
      return {'ok': true, 'entries': there[q['path']] ?? [], 'writable': true, 'root': '/home/shop/public_html'};
    };
    FilesPage.testCompare = (sums) async {
      if (sums.containsKey('about.php')) expect(sums['about.php'], '${sha1.convert('<?php echo "About us";'.codeUnits)}');
      return {'ok': true, 'differ': [if (sums.containsKey('about.php')) 'about.php']};
    };
    await open(tester, app, 't:aaaa:files');
    Finder pc(String n) => find.byKey(ValueKey('pc-$n'));
    Finder far(String n) => find.byKey(ValueKey('file-$n'));
    int marks(Finder row, String said) => find.descendant(of: row, matching: find.byTooltip(said)).evaluate().length;
    const differs = 'Not the same on the other side', alone = 'Only on this side';
    expect((marks(pc('index.php'), differs), marks(far('index.php'), differs)), (1, 1), reason: 'the sizes differ');
    expect((marks(pc('about.php'), differs), marks(far('about.php'), differs)), (1, 1), reason: 'same size, another content');
    expect((marks(pc('composer.json'), differs), marks(pc('composer.json'), alone)), (0, 0));
    expect(marks(far('uploads'), alone), 1);
    await tester.tap(pc('index.php'));
    await tester.pumpAndSettle();
    await shot('f4_two_sides');

    // the same folder on both sides, whichever is opened; a folder this PC does not have is said
    Future<void> enter(Finder f) async {
      await tester.tap(f);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await enter(pc('public'));
    expect((asked.last, pc('site.css').evaluate().length, far('public/old.css').evaluate().length), ('fs_list public', 1, 1));
    await tester.tap(find.byKey(const ValueKey('files-up')));
    await tester.pumpAndSettle();
    expect(pc('index.php'), findsOneWidget);
    await enter(far('uploads'));
    expect(find.text('This PC does not have this folder'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('files-up')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('side-link')));
    await tester.pumpAndSettle();
    await enter(pc('public'));
    expect((pc('site.css').evaluate().length, far('index.php').evaluate().length), (1, 1), reason: 'browsed apart');
    await tester.tap(find.byKey(const ValueKey('pc-home')));
    await tester.pumpAndSettle();

    // dragged across: what is already on the other side is asked about, nothing is replaced before
    Future<void> drag(Finder from, Finder to) async {
      final g = await tester.startGesture(tester.getCenter(from), kind: PointerDeviceKind.mouse);
      await g.moveBy(const Offset(0, -20));
      await tester.pump();
      await g.moveTo(tester.getCenter(to));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
    }

    await tester.pump(const Duration(seconds: 1));
    await drag(pc('index.php'), far('about.php'));
    expect(find.text('1 file is already on the target'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await drag(far('index.php'), pc('about.php'));
    expect(find.text('1 file is already on this PC'), findsOneWidget);
    expect(find.textContaining('Recycle Bin'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(File(p.join(root.path, 'index.php')).readAsStringSync(), contains('new version'));

    // names Windows would take elsewhere are refused
    there['']!.add({'n': r'..\..\evil.php', 'd': false, 's': 1, 'm': 1797000000});
    await tester.tap(find.byKey(const ValueKey('files-refresh')));
    await tester.pumpAndSettle();
    await tester.tap(far(r'..\..\evil.php'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('side-bring')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Windows cannot have a file named'), findsOneWidget);
    expect(app.busy, false);

    // the left side hidden, and remembered; no room for it in a narrow window
    await tester.tap(find.byKey(const ValueKey('side-toggle')));
    await tester.pumpAndSettle();
    expect((find.byKey(const ValueKey('pc-list')).evaluate().length, app.settings.filesBothSides), (0, false));
    app.settings.filesBothSides = true;
    await tester.pump(const Duration(seconds: 9)); // the message goes away
    language.value = 'fr';
    there['']!.removeLast();
    await open(tester, app, 't:aaaa:files', size: const Size(1180, 800), theme: ThemeMode.dark);
    await shot('f5_two_sides_dark_fr');
    await open(tester, app, 't:aaaa:files', size: const Size(800, 800));
    expect(find.byKey(const ValueKey('pc-list')), findsNothing);
    expect(tester.takeException(), isNull);
    expect(t.name, 'production');
  });

  test('the dialogs are asked to Windows, an answer with several files is a list', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final calls = <MethodCall>[];
    const channel = MethodChannel('deploiement/shell');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c);
      return c.method == 'recycle' ? true : [r'C:\a', r'C:\b'];
    });
    expect(await pickFolder(initial: root.path.replaceAll(r'\', '/'), title: 'T'), r'C:\a');
    expect(calls.last.arguments, {'kind': 'folder', 'title': 'T', 'folder': root.path});
    expect(await pickFiles(), [r'C:\a', r'C:\b']);
    expect(await toRecycleBin(['x/y.txt']), true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });
}
