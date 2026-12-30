// A target: its actions, its state, the simulation report (the manifest of what a deployment sends) or its status,
// the activity log — and its settings page.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'app_state.dart';
import 'attention.dart';
import 'backup_library.dart';
import 'auto_save.dart';
import 'db_compare_view.dart';
import 'dialogs.dart';
import 'format.dart';
import 'git.dart' show kGitHub;
import 'i18n.dart';
import 'models.dart';
import 'agent_client.dart' show AgentError;
import 'local.dart' show Patterns;
import 'operations.dart';
import 'package.dart' show PackageBuilder;
import 'pickers.dart';
import 'report_view.dart';
import 'restore_view.dart' show PendingRestore;
import 'sql_view.dart';
import 'result_view.dart';
import 'results.dart' show DeployParts;
import 'site_config.dart';
import 'target_frame.dart';
import 'theme.dart';
import 'widgets.dart';

class TargetPage extends StatefulWidget {
  const TargetPage(this.app, this.project, this.target, {super.key});
  final AppState app;
  final Project project;
  final Target target;
  @override
  State<TargetPage> createState() => _TargetPageState();
}

class _TargetPageState extends State<TargetPage> {
  AppState get app => widget.app;
  Project get pr => widget.project;
  Target get t => widget.target;
  final scroll = ScrollController();

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------------------------
  //  Actions
  // ---------------------------------------------------------------------------------------------------------------

  Future<Report?> _simulate() async {
    final r = await app.run(t, (o) => o.simulate(pr, t));
    if (r != null) {
      app.reports[t.id] = r;
      app.health[t.id] = true;
      app.activityOpen = false;
      app.changed();
    }
    return r;
  }

  Future<void> _deploy() async {
    var r = app.reports[t.id];
    // an old simulation, one that found nothing, or one made with another choice of tables: simulated again
    if (r == null || DateTime.now().difference(r.time).inMinutes > 30 || r.upToDate || r.tablesKey != pr.tablesKey) {
      r = await _simulate();
      if (r == null || !mounted) return;
    }
    // data ticked for a table whose rows cannot be recognised on the target: taken out of the list (the package is the
    // same: the agent left those rows out anyway, so no new simulation)
    final dropped = dropNoKeyData(pr, r);
    if (dropped.isNotEmpty) {
      r.tablesKey = pr.tablesKey;
      app.save();
      app.journal.info(tr('Data taken out of the list (no key shared with the target, so it can never be sent): {t}', {'t': dropped.join(', ')}));
    }
    // the choice of tables can change in the dialog: then a new simulation with it, and the dialog again
    final zips = app.backups.list(target: t).where((b) => b.format == 'zip' && b.present);
    final lastZip = zips.isEmpty ? '' : '${dateTime(zips.first.date)}, ${fileSize(zips.first.size)}';
    late DeployParts parts;
    DeployParts? kept; // the boxes left before "Simulate with this choice": the next dialog shows them as they were
    while (true) {
      if (r!.upToDate && tableCandidates(pr, r).every((c) => !c.differs)) {
        // nothing new (asked 17/11/2026): said plainly, nothing is sent, no backup is made
        app.journal.ok(tr('"{name}" is already up to date: nothing to deploy.', {'name': t.name}));
        await showUpToDate(context, t, r);
        return;
      }
      final c = await confirmDeploy(context, t, r, project: pr, gitBranch: kGitHub && pr.gitReady ? pr.gitBranch.trim() : '', parts: kept, lastZip: lastZip);
      if (c == null || !mounted) return;
      if (c.tables == null) {
        parts = c.parts;
        break;
      }
      kept = c.parts;
      applyTableChoice(pr, c.tables!);
      app.save();
      r = await _simulate();
      if (r == null || !mounted) return;
    }
    final pkg = r.package;
    final started = DateTime.now();
    t.zipBefore = parts.zip;
    app.save();
    // the version online today, complete, on this PC; the deployment starts only when it is there and checked
    BackupRecord? zip;
    if (parts.zip) {
      zip = await app.run(t, (o) => o.exportCible(pr, t, 'zip'), canStop: true);
      if (zip == null) {
        final e = app.errors[t.id];
        if (e == null) {
          app.notify(tr('Stopped: nothing was deployed.'), severity: Severity.info);
          return;
        }
        app.errors[t.id] = '${tr('The backup before the update failed: nothing was deployed.')} $e';
        app.changed();
        Attention.call(ok: false);
        final c = app.navigatorKey.currentContext;
        if (c != null && c.mounted) await showDeployEnd(c, target: t.name, r: null, error: app.errors[t.id]);
        return;
      }
    }
    final done = await app.run(t, (o) => o.deploy(pr, t, package: pkg, parts: parts, zip: zip?.file.path ?? ''));
    app.reports.remove(t.id);
    app.activityOpen = false;
    app.changed();
    // The end, said so it cannot be missed (26/11/2026: "I don't see when the deployment is finished or not"): the
    // taskbar flashes when the window is behind, the page goes back to its top where the result is, and a dialog says
    // finished or failed until OK — also when another page was opened meanwhile.
    final last = app.lastResult[t.id]; // a failed deployment leaves its result there (an older one: not this time)
    final res = done ?? (last != null && !last.time.isBefore(started) ? last : null);
    if (res == null && app.errors[t.id] == null) return; // it did not start (another operation was running)
    Attention.call(ok: done != null);
    if (mounted && scroll.hasClients) {
      unawaited(scroll.animateTo(0, duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic));
    }
    final ctx = app.navigatorKey.currentContext;
    if (ctx != null && ctx.mounted) {
      app.messengerKey.currentState?.hideCurrentSnackBar(); // the error, if any, is in the dialog
      await showDeployEnd(ctx, target: t.name, r: res, error: app.errors[t.id]);
    }
  }

  Future<void> _test() async {
    final s = await app.run(t, (o) => o.test(t));
    app.health[t.id] = s != null;
    if (s != null) {
      app.statuses[t.id] = s;
      app.reports.remove(t.id);
      app.activityOpen = false;
    }
    app.changed();
  }

  Future<void> _placeAgent() async {
    final s = await app.run(t, (o) async {
      await o.placeAgent(t);
      return true;
    });
    if (s == true) await _test();
  }

  /// The agent saved where the user chooses — the project folder of the target on a shared drive, a USB key… —
  /// 19/11/2026, on another PC: "it does not create the agent.php, so I can put it into the target folder". The file
  /// keeps the target's agent name whatever was typed; an error is always shown, never swallowed.
  Future<void> _saveAgent() async {
    try {
      final where = await pickSaveFile(name: t.agentName, filter: 'PHP (*.php)|*.php', title: tr('Save the agent in the project folder of the target'));
      if (where == null) return;
      final f = await Operations(app.settings, app.journal).saveAgent(t, folder: File(where).parent.path);
      final renamed = where.split(RegExp(r'[\\/]')).last.toLowerCase() != t.agentName.toLowerCase();
      app.journal.ok(tr('Agent saved: {path} — copy it into the project folder of the target.', {'path': f.path}));
      if (renamed) app.journal.warn(tr('The agent keeps its name {file}: the app calls it by this name.', {'file': t.agentName}));
      app.notify(tr('Agent saved'),
          text: tr('{path} — if this is not the project folder of the target, copy the file there, then Test.', {'path': f.path}),
          action: (tr('Show'), () => Process.start('explorer', ['/select,', f.path])));
    } catch (e) {
      app.notify(tr('The agent could not be saved'), text: '$e'.replaceFirst('AgentError: ', '').replaceFirst('FileSystemException: ', ''), severity: Severity.error);
    }
  }

  Future<void> _install() async {
    final c = await chooseSource(context, pr, t, install: true);
    if (c == null || !mounted) return;
    if (c.source != null) {
      final pv = await app.run(t, (o) => o.previewDb(pr, t, c.source!));
      if (pv == null || !mounted) return;
      if (!await confirmDb(context, t, c.source!, pv.$1, pv.$2, install: true)) return;
    } else if (!await confirm(context, tr('Install on "{name}"?', {'name': t.name}), tr('All the project files are sent to the target. Kept files (.env, uploads…) are not touched.'))) {
      return;
    }
    await app.run(t, (o) async {
      await o.install(pr, t, c.source);
      return true;
    });
  }

  Future<void> _replaceDb() async {
    final c = await chooseSource(context, pr, t, install: false);
    if (c?.source == null || !mounted) return;
    final pv = await app.run(t, (o) => o.previewDb(pr, t, c!.source!));
    if (pv == null || !mounted) return;
    if (!await confirmDb(context, t, c!.source!, pv.$1, pv.$2, install: false)) return;
    await app.run(t, (o) async {
      await o.replaceDb(pr, t, c.source!);
      return true;
    });
  }

  /// A copy of the target on this PC to work on — production is only read.
  Future<void> _clone() async {
    final c = await chooseClone(context, app, pr, t);
    if (c == null || !mounted) return;
    final clone = await app.run(t, (o) => o.cloneToPc(pr, t, folder: c.folder, url: c.url, db: c.db, withDb: c.withDb, replace: c.replace));
    if (clone == null) return;
    pr.targets.add(clone);
    app.health[clone.id] = true;
    app.route = 't:${clone.id}';
    app.activityOpen = true;
    app.save();
    app.notify(tr('Clone ready: {url}', {'url': clone.baseUrl}), text: tr('Production was not changed. Deploy your work here first, then to "{name}".', {'name': t.name}));
  }

  // ---------------------------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final busy = app.busy;
    final missing = t.missingSettings();
    VoidCallback? on(VoidCallback f) => busy ? null : f;
    VoidCallback? need(VoidCallback f) => busy || missing.isNotEmpty ? null : f; // needs a target that is set up
    final ty = Ty.of(context);
    final report = app.reports[t.id];
    final status = app.statuses[t.id];
    final result = app.lastResult[t.id];
    final history = app.history[t.id] ?? const [];
    return TargetFrame(
      app,
      pr,
      t,
      section: '',
      controller: scroll,
      actions: [
        OutlinedButton(key: const ValueKey('target-simulate'), onPressed: need(_simulate), child: Text(tr('Simulate'))),
        FilledButton(key: const ValueKey('target-deploy'), onPressed: need(_deploy), child: Text(tr('Deploy'))),
        MoreMenu(buttonKey: const ValueKey('target-more'), [
          (tr('Test connection'), need(_test)),
          if (t.transport != Transport.agentOnly) (tr('Place the agent'), need(_placeAgent)),
          (tr('Save the agent to a file'), on(_saveAgent)),
          ('-', null),
          (tr('Compare databases…'), need(() => compareDatabases(context, app, pr, t))),
          (tr('SQL…'), need(() => showSqlDialog(context, app, pr, target: t))),
          (tr('Clone to this PC…'), need(_clone)),
          (tr('Install…'), need(_install)),
          (tr('Replace the database…'), need(_replaceDb)),
          ('-', null),
          (tr('Open the site'), t.hasUrl ? t.open : null),
          ('-', null),
          (tr('Delete this target…'), on(() => askRemoveTarget(context, app, pr, t))),
        ]),
      ],
      children: [
        if (!busy && missing.isNotEmpty)
          Notice(
            color: ty.p.accent,
            icon: Icons.build_outlined,
            title: tr('Set up this target first'),
            text: tr('Missing: {list}.', {'list': missing.join(', ')}),
            action: Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(onPressed: () => app.go('t:${t.id}:settings'), child: Text(tr('Open the settings'))),
            ),
          ),
        // the database of the target is gone (19/11/2026: deleted on a test PC to start again): "Install…" makes it
        if (((app.statuses[t.id]?['db'] as Map?) ?? {}).cast<String, dynamic>() case final db
            when !busy && missing.isEmpty && db.isNotEmpty && db['ok'] != true && dbMissing(db))
          Notice(
            color: ty.p.changed,
            icon: Icons.storage_outlined,
            title: tr('The database "{name}" does not exist on the target', {'name': dbNameOf(db)}),
            text: tr('Install… creates it and copies a database into it: this PC\'s, or another target\'s, with the files of the project. Deploying waits until then.'),
            action: Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(key: const ValueKey('install-missing-db'), onPressed: on(_install), child: Text(tr('Install…'))),
            ),
          ),
        if (!busy) PendingRestore(app, t),
        if (app.watchProblems[t.id] case final problems? when !busy)
          Notice(
            color: ty.p.removed,
            icon: Icons.notifications_active_outlined,
            title: tr('Problem found by the email alerts'),
            text: problems.map((x) => x.text).join('\n'),
            action: OutlinedButton(onPressed: () => app.go('settings'), child: Text(tr('Email alerts…'))),
          ),
        TargetProgress(app, t),
        if (report != null)
          ReportView(report, app: app, project: pr, target: t, key: ValueKey(report.time))
        else if (result != null)
          ResultView(result, onClose: () {
            app.lastResult.remove(t.id);
            app.changed();
          })
        else if (status != null)
          StatusView(status)
        else
          _firstSteps(context, need),
        if (history.isNotEmpty) HistoryView(history, onOpen: (r) => showResult(context, r)),
        ActivityView(app),
      ],
    );
  }

  Widget _firstSteps(BuildContext context, VoidCallback? Function(VoidCallback) on) {
    Widget step(int n, String title, String text, Widget? button) => StepRow(n, title, text, button: button);
    return Section(
      tr('Getting started'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        step(
          1,
          tr('Place the agent'),
          t.transport == Transport.agentOnly
              ? tr('Save it to a file and copy it into the project folder of the target.')
              : tr('The app sends one PHP file to {path} by {transport}.', {'path': t.remotePath.isEmpty ? tr('the project folder') : t.remotePath, 'transport': t.transport.label}),
          t.transport == Transport.agentOnly
              ? OutlinedButton(key: const ValueKey('step-save-agent'), onPressed: on(_saveAgent), child: Text(tr('Save the agent to a file')))
              : OutlinedButton(key: const ValueKey('step-place-agent'), onPressed: on(_placeAgent), child: Text(tr('Place the agent'))),
        ),
        step(2, tr('Test'), tr('Checks PHP, its extensions, the database and the last release.'),
            OutlinedButton(key: const ValueKey('step-test'), onPressed: on(_test), child: Text(tr('Test')))),
        step(3, tr('Simulate'), tr('Shows what a deployment would change — files, migrations, synced rows — without changing anything.'),
            OutlinedButton(onPressed: on(_simulate), child: Text(tr('Simulate')))),
        step(4, tr('Deploy'), tr('Backs up the target, then sends only what is missing or changed. Empty target: More › Install…'), null),
      ]),
    );
  }
}

// =====================================================================================================================
//  Status (after "Test")
// =====================================================================================================================

class StatusView extends StatelessWidget {
  const StatusView(this.s, {super.key});
  final Map<String, dynamic> s;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final db = ((s['db'] as Map?) ?? {}).cast<String, dynamic>();
    final rel = (s['release'] as Map?)?.cast<String, dynamic>();
    final ext = ((s['extensions'] as Map?) ?? {}).cast<String, dynamic>();
    final missing = ['pdo_mysql', 'zip', 'zlib', 'mbstring'].where((x) => ext[x] != true).toList();
    final lim = ((s['limits'] as Map?) ?? {}).cast<String, dynamic>();
    return Section(
      tr('Target status'),
      meta: tr('What the agent answered.'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Fact('PHP', '${s['php']}  ·  ${s['os']}  ·  ${s['server']}',
            note: missing.isEmpty ? null : tr('missing: {list}', {'list': missing.join(', ')}), color: missing.isEmpty ? null : p.removed),
        Fact(tr('Folder'), '${s['root']}', mono: true, note: s['writable'] == true ? null : tr('not writable'), color: s['writable'] == true ? null : p.removed),
        Fact(
          tr('Database'),
          db['ok'] == true ? '${db['name']} @ ${db['host']}  ·  ${db['tables']} ${tr('tables')}' : '${db['error'] ?? '—'}',
          color: db['ok'] == true ? null : p.removed,
          note: db['ok'] == true ? '${tr('settings from')} ${db['source']}${db['tracked'] == true ? '' : ' · ${tr('migrations not tracked yet')}'}' : null,
        ),
        Fact(tr('Last release'), rel == null ? tr('none placed by the app yet') : '${rel['label']}  ·  ${rel['date']}  ·  ${tr('from')} ${rel['source']}'),
        Fact(tr('Limits'),
            'memory ${lim['memory_limit']}  ·  time ${lim['max_execution_time']} s  ·  upload ${lim['upload_max_filesize']}  ·  ${tr('disk')} ${fmtInt((s['disk_free_mb'] as num?)?.toInt() ?? 0)} MB'),
      ]),
    );
  }
}

// =====================================================================================================================
//  Target settings
// =====================================================================================================================

class TargetSettings extends StatefulWidget {
  const TargetSettings(this.app, this.project, this.target, {super.key});
  final AppState app;
  final Project project;
  final Target target;
  @override
  State<TargetSettings> createState() => _TargetSettingsState();
}

class _TargetSettingsState extends State<TargetSettings> with AutoSave {
  @override
  AppState get app => widget.app;
  late Target t = widget.target.copy();
  @override
  late final c = <String, TextEditingController>{
    'name': TextEditingController(text: t.name),
    'url': TextEditingController(text: t.url),
    'host': TextEditingController(text: t.host),
    'port': TextEditingController(text: '${t.port}'),
    'user': TextEditingController(text: t.user),
    'pass': TextEditingController(text: t.pass),
    'remotePath': TextEditingController(text: t.remotePath),
    'privateDir': TextEditingController(text: t.privateDir),
    'dbHost': TextEditingController(text: t.db.host),
    'dbPort': TextEditingController(text: t.db.port),
    'dbName': TextEditingController(text: t.db.name),
    'dbUser': TextEditingController(text: t.db.user),
    'dbPass': TextEditingController(text: t.db.pass),
    'siteConfig': TextEditingController(text: t.siteConfig),
  };
  late bool autoDb = !t.db.isSet;
  late bool writeConfig = t.siteConfig.isNotEmpty;
  List<String>? found; // the files of the project that hold its database settings
  late final whereTyped = Listenable.merge([c['host'], c['remotePath']]);
  late final configTyped = Listenable.merge([c['siteConfig'], c['dbHost'], c['dbPort'], c['dbName'], c['dbUser'], c['dbPass']]);

  @override
  void initState() {
    super.initState();
    SiteConfig.candidates(widget.project.folder).then((l) {
      if (!mounted) return;
      found = l;
      redraw.value++; // not setState: nothing to save
    });
  }

  final redraw = ValueNotifier(0);

  @override
  void dispose() {
    super.dispose();
    redraw.dispose();
  }

  DbSettings get typedDb =>
      DbSettings(host: c['dbHost']!.text.trim(), port: c['dbPort']!.text.trim(), name: c['dbName']!.text.trim(), user: c['dbUser']!.text.trim(), pass: c['dbPass']!.text);

  /// The target as it is on the screen, saved first.
  Target typed() {
    flush();
    return widget.target;
  }

  void _transport(Transport v) => setState(() {
        // the port of the old one, never changed by hand: the port of the new one
        final port = c['port']!.text.trim();
        if (v.defaultPort > 0 && (port.isEmpty || port == '0' || Transport.values.any((x) => '${x.defaultPort}' == port))) c['port']!.text = '${v.defaultPort}';
        t.transport = v;
      });

  /// What writing the settings in the chosen file would give, tried on the file of this PC. (true: fine)
  (bool, String) _tryConfig() {
    final rel = SiteConfig.clean(c['siteConfig']!.text), pr = widget.project;
    if (rel.isEmpty) return (false, tr('Choose the file where the site reads its database settings.'));
    if (!typedDb.isSet) return (false, tr('Type the name of the database first.'));
    final kept = Patterns(pr.keep).matches(rel);
    final f = File(PackageBuilder.localPathOf(pr, widget.target, rel));
    final own = tr('This file is kept on the target: its own copy is changed there, only for these settings.');
    if (!f.existsSync() && kept) return (true, own);
    try {
      SiteConfig.build(rel, f.existsSync() ? f.readAsBytesSync() : null, typedDb, pr.folder);
      return (true, kept ? own : f.existsSync() ? tr('Ready: host, database, user and password are changed in the copy that is sent.') : tr('This file does not exist yet: it is created on the target.'));
    } on SiteConfigError catch (e) {
      return kept ? (true, own) : (false, e.message);
    } on FileSystemException {
      return (false, tr('This file could not be read.'));
    }
  }

  /// What is on the screen into the target (an empty name keeps the previous one; an address that is not complete
  /// yet is kept as typed: the target page says what is still missing).
  @override
  void apply() {
    final name = c['name']!.text.trim();
    widget.target
      ..name = name.isEmpty ? widget.target.name : name
      ..url = Target.folderUrl(c['url']!.text) // "…/index.php" typed: the folder is kept
      ..transport = t.transport
      ..host = c['host']!.text.trim()
      ..port = int.tryParse(c['port']!.text.trim()) ?? t.transport.defaultPort
      ..user = c['user']!.text.trim()
      ..pass = c['pass']!.text
      ..remotePath = c['remotePath']!.text.trim()
      ..privateDir = c['privateDir']!.text.trim().isEmpty ? '.deploy' : c['privateDir']!.text.trim()
      ..db = autoDb
          ? DbSettings(host: 'localhost', user: '')
          : typedDb
      ..siteConfig = !autoDb && writeConfig ? SiteConfig.clean(c['siteConfig']!.text) : ''
      ..environment = t.environment
      ..files = [for (final f in t.files) if (f.local.trim().isNotEmpty && f.remote.trim().isNotEmpty) f]
      ..agentName = t.agentName
      ..token = t.token;
    widget.app.errors.remove(widget.target.id);
  }

  Widget _transferBlock(bool remote, Ty ty) {
    final ftp = const {Transport.ftp, Transport.ftpes, Transport.ftps}.contains(t.transport);
    final byHand = t.transport == Transport.agentOnly;
    return FormBlock(
      title: tr('Sending the files'),
      description: tr('The way from this PC to the project folder of the target. Your host\'s panel gives these settings.'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        OptionGrid([
          OptionTile(key: const ValueKey('via-ftp'), icon: Icons.cloud_upload_outlined, title: 'FTP', text: tr('Most web hosts'), on: ftp, onTap: () => ftp ? null : _transport(Transport.ftp)),
          OptionTile(key: const ValueKey('via-sftp'), icon: Icons.terminal, title: 'SFTP', text: tr('A server reached by SSH'), on: t.transport == Transport.sftp, onTap: () => _transport(Transport.sftp)),
          OptionTile(key: const ValueKey('via-folder'), icon: Icons.folder_outlined, title: tr('Folder'), text: tr('This PC or a network share'), on: t.transport == Transport.folder, onTap: () => _transport(Transport.folder)),
          OptionTile(key: const ValueKey('via-hand'), icon: Icons.language, title: tr('Web address only'), text: tr('You copy the agent there once'), on: byHand, onTap: () => _transport(Transport.agentOnly)),
        ]),
        const SizedBox(height: 16),
        ListenableBuilder(
          listenable: whereTyped,
          builder: (context, _) {
            final folder = c['remotePath']!.text.trim(), host = c['host']!.text.trim();
            final to = byHand ? (t.hasUrl ? t.baseUrl : '…') : remote ? '${host.isEmpty ? '…' : host}  ${folder.isEmpty ? '/' : folder}' : (folder.isEmpty ? '…' : folder);
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(color: ty.p.sunken, borderRadius: BorderRadius.circular(6), border: Border.all(color: ty.p.rule)),
              child: RouteLine(tr('This PC'), to),
            );
          },
        ),
        if (remote) ...[
          const SizedBox(height: 16),
          FieldRow([
            Field(tr('Host'), c['host']!, monospace: true, placeholder: 'ftp.example.com'),
            if (ftp)
              Choice<Transport>(tr('Encryption'),
                  value: t.transport,
                  items: [(Transport.ftp, tr('None'), true), (Transport.ftpes, tr('Explicit TLS (FTPES)'), true), (Transport.ftps, tr('Implicit TLS (FTPS)'), true)],
                  onChanged: _transport),
            Field(tr('Port'), c['port']!, monospace: true),
          ], widths: ftp ? const [-1, 200, 90] : const [-1, 90]),
          const SizedBox(height: 16),
          FieldRow([Field(tr('User'), c['user']!), SecretField(tr('Password'), c['pass']!)]),
        ],
        if (!byHand) ...[
          const SizedBox(height: 16),
          Field(remote ? tr('Project folder on the server') : tr('Project folder (Windows path)'), c['remotePath']!,
              monospace: true,
              placeholder: remote ? '/public_html' : r'\\server\www\app',
              help: remote ? tr('Where the project is (or will be): /public_html for a domain, /public_html/app for a sub-folder…') : tr('This PC or a network share writable by your Windows account.'),
              suffix: remote
                  ? null
                  : fieldButton(Icons.folder_open_outlined, tr('Browse'), () async {
                      final d = await pickFolder(initial: c['remotePath']!.text.trim(), title: tr('Project folder of the target'));
                      if (d != null) c['remotePath']!.text = d;
                    })),
        ],
        const SizedBox(height: 16),
        Field(tr('Private folder of the agent'), c['privateDir']!,
            monospace: true, help: tr('Relative to the project folder. "../.deploy-app" keeps backups outside the web root (recommended when possible).')),
        const SizedBox(height: 16),
        TryButton(byHand ? tr('Test the agent') : tr('Test the connection'),
            key: const ValueKey('try-transfer'), enabled: !widget.app.busy, attempt: () => Operations(widget.app.settings, Journal()).tryTransfer(typed())),
      ]),
    );
  }

  Widget _databaseBlock(Ty ty) => FormBlock(
        title: tr('Database on the target'),
        description: tr('Used by migrations, synced tables, backups and copies, and by the site itself if you tick the last box.'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          OptionGrid(min: 240, [
            OptionTile(
                key: const ValueKey('db-typed'),
                icon: Icons.edit_outlined,
                title: tr('Type the settings here'),
                text: tr('No .env or config copy to prepare'),
                on: !autoDb,
                onTap: () => setState(() {
                      autoDb = false;
                      if (!widget.target.db.isSet && c['siteConfig']!.text.isEmpty && (found ?? const []).isNotEmpty) {
                        c['siteConfig']!.text = found!.first;
                        writeConfig = true;
                      }
                    })),
            OptionTile(
                key: const ValueKey('db-auto'),
                icon: Icons.manage_search,
                title: tr('Read them on the target'),
                text: tr('From its .env, wp-config.php or config/*.php'),
                on: autoDb,
                onTap: () => setState(() => autoDb = true)),
          ]),
          if (!autoDb) ...[
            const SizedBox(height: 16),
            FieldRow([Field(tr('Host'), c['dbHost']!, monospace: true), Field(tr('Port'), c['dbPort']!, monospace: true)], widths: const [-1, 90]),
            const SizedBox(height: 16),
            FieldRow([
              Field(tr('Database'), c['dbName']!, monospace: true),
              Field(tr('User'), c['dbUser']!, monospace: true),
              SecretField(tr('Password'), c['dbPass']!),
            ]),
            const SizedBox(height: 16),
            TryButton(tr('Test the database'), key: const ValueKey('try-database'), enabled: !widget.app.busy, attempt: () {
              final x = typed();
              if (!x.db.isSet) throw AgentError(tr('Type the name of the database first.'));
              return Operations(widget.app.settings, Journal()).tryDatabase(x);
            }),
            const SizedBox(height: 16),
            Divider(height: 1, color: ty.p.rule),
            const SizedBox(height: 12),
            CheckLine(tr('Also write them in the config file of the site'),
                key: const ValueKey('write-config'),
                value: writeConfig,
                onChanged: (v) => setState(() {
                      writeConfig = v;
                      if (v && c['siteConfig']!.text.isEmpty) c['siteConfig']!.text = found?.firstOrNull ?? '';
                    }),
                help: tr('At each deployment the copy sent to the target gets these settings. The file on this PC never changes.')),
            if (writeConfig)
              Padding(
                padding: const EdgeInsets.only(left: 32, top: 12),
                child: ListenableBuilder(
                  listenable: Listenable.merge([configTyped, redraw]),
                  builder: (context, _) {
                    final (ok, said) = _tryConfig();
                    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Field(tr('Config file of the site'), c['siteConfig']!,
                          key: const ValueKey('site-config'),
                          monospace: true,
                          placeholder: 'config/db.php, .env…',
                          suffix: (found ?? const []).isEmpty
                              ? null
                              : MenuAnchor(
                                  builder: (_, m, _) => fieldButton(Icons.expand_more, tr('Files found in the project'), () => m.isOpen ? m.close() : m.open()),
                                  menuChildren: [for (final f in found!) MenuItemButton(onPressed: () => c['siteConfig']!.text = f, child: Text(f, style: ty.mono(size: 13)))],
                                )),
                      const SizedBox(height: 8),
                      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Icon(ok ? Icons.check_circle : Icons.error_outline, size: 16, color: ok ? ty.p.added : ty.p.removed),
                        const SizedBox(width: 8),
                        Expanded(child: Text(said, style: ty.small.copyWith(color: ok ? null : ty.p.removed))),
                      ]),
                    ]);
                  },
                ),
              ),
          ],
        ]),
      );

  Future<void> _remove() async {
    flushQuietly(); // what was just typed goes with it, and comes back with "Undo"
    await askRemoveTarget(context, widget.app, widget.project, widget.target);
  }

  @override
  Widget build(BuildContext context) {
    final remote = t.transport.remote;
    final ty = Ty.of(context);
    void back() => widget.app.go('t:${widget.target.id}');
    return TargetFrame(
      widget.app,
      widget.project,
      widget.target,
      section: 'settings',
      actions: [
        AutoSaveMark(saved),
        FilledButton(
          key: const ValueKey('target-settings-done'),
          onPressed: () {
            flush();
            back();
          },
          child: Text(tr('Done')),
        ),
      ],
      children: [
        FormBlock(
          title: tr('Target'),
          description: tr('Its name in this app and the address of the project.'),
          child: FieldRow([
            Field(tr('Name'), c['name']!, placeholder: 'production'),
            Field(tr('Address of the project'), c['url']!,
                monospace: true,
                placeholder: 'https://example.com',
                help: tr('What you type in a browser: https://example.com, https://example.com/app, http://192.168.1.10/shop')),
            Choice<String>(tr('Environment'),
                value: Target.environments.contains(t.environment) ? t.environment : '',
                items: [for (final e in ['', ...Target.environments]) (e, Target.environmentLabel(e), true)],
                onChanged: (v) => setState(() => t.environment = v)),
          ], widths: const [200, -1, 170]),
        ),
        _transferBlock(remote, ty),
        _databaseBlock(ty),
        FormBlock(
          title: tr('Files of this target only'),
          description: tr('A different config for this target: a file of this PC sent under another name, only here, even over a kept file. E.g. config/app.local.hostinger.php → config/app.local.php, or .env.production → .env. The file of this PC is never sent as itself.'),
          trailing: OutlinedButton(onPressed: () => setState(() => t.files.add(TargetFile(local: '', remote: ''))), child: Text(tr('Add'))),
          child: t.files.isEmpty
              ? Text(tr('None.'), style: ty.small)
              : Column(children: [
                  for (final (i, f) in t.files.indexed) _TargetFileRow(f, key: ValueKey(f), onChanged: saveLater, onRemove: () => setState(() => t.files.removeAt(i))),
                ]),
        ),
        FormBlock(
          title: tr('Agent'),
          description: tr('It obeys only this app (its key is stored encrypted on this PC). After a new key, place the agent again.'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SelectableText(t.agentName, style: ty.mono(size: 13)),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () async {
                // saved at once like every change: the agent there must then be placed again
                if (await confirm(context, tr('Make a new key?'),
                    tr('The agent on the target will no longer obey this app until it is placed again (or copied again by hand with "Agent only").'),
                    button: tr('New key'))) {
                  setState(t.newKey);
                }
              },
              child: Text(tr('New key')),
            ),
          ]),
        ),
        FormBlock(
          title: tr('Delete this target'),
          description: tr('Its settings and its history are deleted from this app. Nothing is touched on the server.'),
          child: Align(alignment: Alignment.centerLeft, child: DangerButton(tr('Delete this target…'), onPressed: widget.app.busy ? null : _remove)),
        ),
      ],
    );
  }
}

class _TargetFileRow extends StatefulWidget {
  const _TargetFileRow(this.f, {super.key, required this.onRemove, required this.onChanged});
  final TargetFile f;
  final VoidCallback onRemove, onChanged;
  @override
  State<_TargetFileRow> createState() => _TargetFileRowState();
}

class _TargetFileRowState extends State<_TargetFileRow> {
  late final local = TextEditingController(text: widget.f.local);
  late final remote = TextEditingController(text: widget.f.remote);

  @override
  void dispose() {
    local.dispose();
    remote.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: LayoutBuilder(
        builder: (context, c) => Row(children: [
          Expanded(
            child: TextField(
              controller: local,
              style: ty.mono(size: 13),
              onChanged: (v) {
                widget.f.local = v;
                widget.onChanged();
              },
              decoration: InputDecoration(
                hintText: tr('file on this PC (absolute or relative to the project)'),
                suffixIcon: fieldButton(Icons.folder_open_outlined, tr('Browse'), () async {
                  final x = await pickFile();
                  if (x != null) {
                    local.text = x;
                    widget.f.local = x;
                    widget.onChanged();
                  }
                }),
              ),
            ),
          ),
          Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: Icon(Icons.arrow_forward, size: 16, color: ty.p.faint)),
          SizedBox(
            width: isNarrow(c) ? 110 : 180,
            child: TextField(
                controller: remote,
                style: ty.mono(size: 13),
                onChanged: (v) {
                  widget.f.remote = v;
                  widget.onChanged();
                },
                decoration: const InputDecoration(hintText: '.env')),
          ),
          IconButton(tooltip: tr('Remove'), icon: const Icon(Icons.close, size: 16), onPressed: widget.onRemove),
        ]),
      ),
    );
  }
}
