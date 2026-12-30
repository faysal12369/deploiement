// The end of a deployment, said so it cannot be missed (26/11/2026: "in Déploiement I don't see when the deployment is
// finished or not"): a dialog "Deployment finished" / "Deployment failed" that stays until OK, and the page brought
// back to its top where the result is — also when the user scrolled down to the activity log meanwhile.
// Part 2 deploys for real: target C:\xampp8\htdocs\DEPLOY_END ("agent only", served by the local Apache), database
// deploy_end_target, both deleted at the end. Run: flutter test test/deploy_end_test.dart --update-goldens
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:deploiement/app_state.dart';
import 'package:deploiement/attention.dart';
import 'package:deploiement/git.dart';
import 'package:deploiement/i18n.dart';
import 'package:deploiement/main.dart';
import 'package:deploiement/models.dart';
import 'package:deploiement/operations.dart';
import 'package:deploiement/result_view.dart';
import 'package:deploiement/results.dart';
import 'package:deploiement/theme.dart';
import 'package:deploiement/widgets.dart';

import 'support.dart';

final targetDir = '$htdocs\\DEPLOY_END';

void main() {
  Git.offline = true;

  testWidgets('the end dialog: finished with what needs a look, or failed', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 640);
    addTearDown(tester.view.reset);
    addTearDown(() => language.value = 'en');
    await tester.runAsync(fonts);
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Builder(builder: (c) {
      ctx = c;
      return const Scaffold();
    })));

    // like the 26/11/2026 14:51 deployment: through, but GitHub refused and 13 items still missing in the database
    final ok = DeployResult(time: DateTime(2026, 11, 26, 14, 51), project: 'Shop', target: 'Server 192.168.1.10')
      ..ok = true
      ..seconds = 32.9
      ..label = 'Boutique 26/11/2026 14:50'
      ..written = 200
      ..same = 177
      ..migrations = [('204_ao_prefixes.sql', 4)]
      ..backups = ['db-20261126-145047-2a1b3c.sql.gz', 'files-20261126-145047-2a1b3c.zip']
      ..missingAfter = 13
      ..parts = const DeployParts(data: false, github: true)
      ..gitError = "GitHub a déjà sur cette branche des commits qui ne sont pas sur ce PC : récupérez-les d'abord (git pull), puis renvoyez.";

    language.value = 'en';
    showDeployEnd(ctx, target: ok.target, r: ok);
    await tester.pumpAndSettle();
    expect(find.text('Deployment finished'), findsOneWidget);
    expect(find.text('"Server 192.168.1.10" is up to date.'), findsOneWidget);
    expect(find.text('200'), findsOneWidget);
    expect(find.text('files written'), findsOneWidget);
    expect(find.text('Data not sent'), findsOneWidget);
    expect(find.text('Database: 13 table(s) or column(s) still missing after the migrations.'), findsOneWidget);
    expect(find.textContaining('Not sent to GitHub: '), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('deploy-end-ok')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deploy-end')), findsNothing, reason: 'OK closes it');

    language.value = 'fr';
    showDeployEnd(ctx, target: ok.target, r: ok);
    await tester.pumpAndSettle();
    expect(find.text('Déploiement terminé'), findsOneWidget);
    expect(find.text('« Server 192.168.1.10 » est à jour.'), findsOneWidget);
    expect(find.text('fichiers écrits'), findsOneWidget);
    expect(find.text('Données non envoyées'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('captures/e1_deploy_end_fr.png'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    // stopped at a migration
    final failed = DeployResult(time: DateTime(2026, 11, 26, 15, 2), project: 'Shop', target: 'Server 192.168.1.10')
      ..seconds = 21
      ..label = 'Boutique 26/11/2026 15:01'
      ..backups = ['db-20261126-150148-9f8e7d.sql.gz', 'files-20261126-150148-9f8e7d.zip']
      ..error = "205_exemple.sql: Table 'ds.inconnue' doesn't exist — in: ALTER TABLE inconnue ADD COLUMN x INT";
    showDeployEnd(ctx, target: failed.target, r: failed);
    await tester.pumpAndSettle();
    expect(find.text('Le déploiement a échoué'), findsOneWidget);
    expect(find.text('« Server 192.168.1.10 » n\'a pas été mise à jour complètement.'), findsOneWidget);
    expect(find.text(failed.error!), findsOneWidget);
    expect(find.textContaining('L\'onglet Sauvegardes la remet.'), findsOneWidget);
    expect(find.text('fichiers écrits'), findsNothing, reason: 'no figures for a failed deployment: the error first');
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('captures/e2_deploy_failed_fr.png'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    // it stopped before the deployment began (no result): the error of the operation
    showDeployEnd(ctx, target: 'Server 192.168.1.10', error: 'Connection refused');
    await tester.pumpAndSettle();
    expect(find.text('Le déploiement a échoué'), findsOneWidget);
    expect(find.text('Connection refused'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    // no window in the tests: nothing flashes, nothing breaks
    Attention.call(ok: true);
    expect(Attention.windowOf(pid), 0);
  });

  testWidgets('a real deployment: scrolled down meanwhile, the page goes back to the top and the dialog says the end',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 760);
    addTearDown(tester.view.reset);
    addTearDown(() => language.value = 'en');
    HttpOverrides.global = null; // real http to the local Apache (the test binding answers 400 otherwise)
    await tester.runAsync(fonts);
    language.value = 'fr';

    final src = (await tester.runAsync(() async => Directory.systemTemp.createTempSync('deploiement-end')))!;
    void write(String rel, String content) => File(p.join(src.path, rel))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(content);
    final project = Project(id: 'end', name: 'boutique', folder: src.path, keep: ['.env'], migrationsFolder: 'migrations');
    final t = Target(id: 'srv', name: 'Serveur de test', url: 'http://localhost/DEPLOY_END', transport: Transport.agentOnly,
        files: [TargetFile(local: '.env.server', remote: '.env')]);
    project.targets.add(t);
    final app = AppState(settings: AppSettings()..language = 'fr', projects: [project], persist: false)..route = 't:srv';
    final page = find.descendant(of: find.byType(PageFrame), matching: find.byType(Scrollable)).first;
    ScrollPosition pos() => tester.state<ScrollableState>(page).position;

    Future<void> waitFor(Finder f, {int seconds = 90}) async {
      for (var i = 0; i < seconds * 4 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250))); // the agent answers for real
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(f, findsWidgets, reason: 'busy: ${app.busy}\n${app.journal.asText()}');
    }

    try {
      // ---- the project, and the target with its agent copied by hand, files installed (the migration not run yet)
      await tester.runAsync(() async {
        write('index.php', '<?php echo "v1";');
        write('.env', 'DB_HOST=127.0.0.1\nDB_DATABASE=nowhere\nDB_USERNAME=root\nDB_PASSWORD=\n');
        write('.env.server', 'DB_HOST=127.0.0.1\nDB_DATABASE=deploy_end_target\nDB_USERNAME=root\nDB_PASSWORD=\n');
        write('migrations/001_notes.sql', 'CREATE TABLE notes (id INT AUTO_INCREMENT PRIMARY KEY, text VARCHAR(100) NOT NULL);\n');
        await sql('DROP DATABASE IF EXISTS deploy_end_target; CREATE DATABASE deploy_end_target;');
        final td = Directory(targetDir);
        if (td.existsSync()) td.deleteSync(recursive: true);
        td.createSync();
        final ops = Operations(AppSettings(), Journal());
        final agent = await ops.saveAgent(t);
        agent.copySync(p.join(targetDir, t.agentName));
        await ops.install(project, t, null);
      });
      write('index.php', '<?php echo "v2";');

      // ---- Deploy: simulation, confirmation, then the user scrolls down to the activity log while it runs
      await tester.pumpWidget(DeploiementApp(app, themeMode: ThemeMode.light));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('target-deploy')));
      await waitFor(find.byKey(const ValueKey('confirm-deploy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-deploy')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(app.busy, true);
      pos().jumpTo(pos().maxScrollExtent);
      await tester.pump();
      expect(pos().pixels, greaterThan(0), reason: 'the page was scrolled down during the deployment');

      // ---- the end
      await waitFor(find.byKey(const ValueKey('deploy-end')));
      await tester.pumpAndSettle();
      expect(app.busy, false);
      expect(find.text('Déploiement terminé'), findsOneWidget);
      expect(find.text('« Serveur de test » est à jour.'), findsOneWidget);
      expect(pos().pixels, 0, reason: 'back to the top, where the result is');
      expect(await tester.runAsync(() => sql("SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'deploy_end_target' AND table_name = 'notes'")), '1');
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('captures/e3_deploy_end_screen_fr.png'));
      await tester.tap(find.byKey(const ValueKey('deploy-end-ok')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('deploy-end')), findsNothing);
      expect(find.text('Déployé : « Serveur de test » est à jour.'), findsOneWidget, reason: 'the result stays on the page');
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('captures/e4_result_page_fr.png'));

      // ---- a deployment that fails at a migration: said as plainly
      write('migrations/002_bad.sql', 'ALTER TABLE table_absente ADD COLUMN x INT;\n');
      write('index.php', '<?php echo "v3";');
      await tester.tap(find.byKey(const ValueKey('target-deploy')));
      await waitFor(find.byKey(const ValueKey('confirm-deploy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-deploy')));
      await waitFor(find.byKey(const ValueKey('deploy-end')));
      await tester.pumpAndSettle();
      expect(find.text('Le déploiement a échoué'), findsOneWidget);
      expect(find.textContaining('table_absente'), findsWidgets);
      expect(find.textContaining('L\'onglet Sauvegardes la remet.'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('captures/e5_deploy_failed_screen_fr.png'));
      await tester.tap(find.byKey(const ValueKey('deploy-end-ok')));
      await tester.pumpAndSettle();
    } finally {
      await tester.runAsync(() async {
        await sql('DROP DATABASE IF EXISTS deploy_end_target;');
        for (final d in [Directory(targetDir), src]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
