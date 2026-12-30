// The backups: those of one target (export, history on this PC, what is kept on the target) and those of every target.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import 'app_state.dart';
import 'backup_library.dart';
import 'dialogs.dart';
import 'format.dart';
import 'i18n.dart';
import 'models.dart';
import 'operations.dart';
import 'pickers.dart';
import 'restore_view.dart';
import 'target_frame.dart';
import 'theme.dart';
import 'widgets.dart';

// =====================================================================================================================
//  One target
// =====================================================================================================================

class TargetBackups extends StatefulWidget {
  const TargetBackups(this.app, this.project, this.target, {super.key});
  final AppState app;
  final Project project;
  final Target target;
  @override
  State<TargetBackups> createState() => _TargetBackupsState();
}

class _TargetBackupsState extends State<TargetBackups> {
  AppState get app => widget.app;
  Target get t => widget.target;
  late List<BackupRecord> records = app.backups.list(target: t);
  List<Map<String, dynamic>>? there; // kept on the target; null: not read yet
  String? thereError;
  bool reading = false;

  @override
  void initState() {
    super.initState();
    if (app.health[t.id] == true && !app.busy && app.persist) _readTarget();
  }

  void _reload() => setState(() => records = app.backups.list(target: t));

  /// Quietly: it is only a list, not an operation told in the log.
  Future<void> _readTarget() async {
    setState(() {
      reading = true;
      thereError = null;
    });
    try {
      there = await Operations(app.settings, Journal()).backups(t);
    } catch (e) {
      thereError = '$e'.split('\n').first;
    }
    if (mounted) setState(() => reading = false);
  }

  Future<void> _export(String format) async {
    final r = await app.run(t, (o) => o.exportCible(widget.project, t, format), canStop: true);
    if (r != null) {
      app.health[t.id] = true;
      app.activityOpen = false;
      app.notify(r.status == BackupStatus.done ? tr('Backup ready') : tr('Backup ready, but incomplete'),
          text: '${r.name}  ·  ${fileSize(r.size)}',
          severity: r.status == BackupStatus.done ? Severity.success : Severity.warning,
          action: (tr('Show'), () => showInFolder(r.file)));
    }
    if (mounted) _reload();
  }

  Future<void> _backupThere() async {
    await app.run(t, (o) async {
      await o.backup(t);
      return true;
    });
    if (mounted) await _readTarget();
  }

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final ok = !app.busy && t.missingSettings().isEmpty;
    final last = records.where((r) => r.status != BackupStatus.failed).firstOrNull;
    return TargetFrame(
      app,
      widget.project,
      t,
      section: 'backups',
      actions: [OutlinedButton(key: const ValueKey('backup-import'), onPressed: ok ? () => openRestore(app, t) : null, child: Text(tr('Restore a backup…')))],
      children: [
        TargetProgress(app, t),
        if (!app.busy) PendingRestore(app, t),
        AppCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            RouteLine(t.name, tr('This PC')),
            const SizedBox(height: 16),
            Text(
                last == null
                    ? tr('No backup of this target on this PC yet')
                    : tr('Last backup: {date}', {'date': dateTime(last.date)}),
                style: ty.title),
            const SizedBox(height: 4),
            Text(
                last == null
                    ? tr('An export copies the database and the files of the target here. The target is only read.')
                    : [last.name, fileSize(last.size), if (!last.present) tr('the file is no longer there')].join('  ·  '),
                style: ty.small),
            const SizedBox(height: 20),
            Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              FilledButton(key: const ValueKey('export-zip'), onPressed: ok ? () => _export('zip') : null, child: Text(tr('Export database and files (.zip)'))),
              OutlinedButton(key: const ValueKey('export-sql'), onPressed: ok ? () => _export('sql') : null, child: Text(tr('Export the database (.sql)'))),
              TextButton(key: const ValueKey('export-exclude'), onPressed: app.busy ? null : () => _editExclude(context, app, t), child: Text(tr('Left out of the files…'))),
            ]),
          ]),
        ),
        Section(
          tr('On this PC'),
          meta: app.backups.folderOf(t).path,
          flush: true,
          child: records.isEmpty
              ? EmptyState(icon: Icons.inventory_2_outlined, title: tr('Nothing here yet'), text: tr('Each export is listed here with its size, its tables and its files.'))
              : BackupTable(app, records, onChanged: _reload),
        ),
        Section(
          tr('On the target'),
          meta: tr('Recovery points made before each deployment or restoration; the 6 latest of each kind are kept.'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            SmallButton(tr('Back up now'), onPressed: ok ? _backupThere : null),
            SmallButton(there == null ? tr('Read the list') : tr('Refresh'), onPressed: ok && !reading ? _readTarget : null),
          ]),
          flush: true,
          child: _there(ok),
        ),
        if (app.journal.lines.isNotEmpty) ActivityView(app),
      ],
    );
  }

  Widget _there(bool ok) {
    final ty = Ty.of(context);
    Widget note(String s, [Color? c]) => Padding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 16), child: Text(s, style: ty.small.copyWith(color: c)));
    if (thereError != null) return note(thereError!, ty.p.removed);
    if (there == null) return note(reading ? tr('Reading…') : tr('The list is read from the target when you ask for it.'));
    if (there!.isEmpty) return note(tr('No backup on the target yet.'));
    return Column(children: [
      for (final f in there!)
        LedgerRow(
          vertical: 6,
          child: Padding(
            padding: const EdgeInsets.only(left: 20, right: 12),
            child: Row(children: [
              Expanded(flex: 4, child: Text('${f['name']}'.startsWith('db-') ? tr('Database') : tr('Files'), style: ty.strong)),
              Expanded(flex: 5, child: Text(_date('${f['date']}'), style: ty.figure(size: 13.5))),
              Expanded(flex: 3, child: Text(fileSize((f['size'] as num).toInt()), style: ty.figure(size: 13.5), textAlign: TextAlign.right)),
              const SizedBox(width: 24),
              Expanded(flex: 8, child: Text('${f['name']}', style: ty.mono(size: 12, color: ty.p.muted), overflow: TextOverflow.ellipsis)),
              RowMenu([
                (tr('Restore…'), ok ? () => openRestore(app, t, remoteDb: '${f['name']}'.startsWith('db-') ? '${f['name']}' : null, remoteFiles: '${f['name']}'.startsWith('files-') ? '${f['name']}' : null) : null),
                (tr('Download…'), ok ? () => _download('${f['name']}') : null),
                ('-', null),
                (tr('Delete…'), ok ? () => _delete('${f['name']}') : null),
              ]),
            ]),
          ),
        ),
    ]);
  }

  String _date(String s) => DateTime.tryParse(s) == null ? s : dateTime(DateTime.parse(s));

  Future<void> _download(String name) async {
    final where = await pickSaveFile(name: name, filter: name.endsWith('.zip') ? 'ZIP (*.zip)|*.zip' : 'SQL (*.sql.gz)|*.sql.gz', title: tr('Save the backup'));
    if (where == null) return;
    final done = await app.run(t, (o) async {
      await o.downloadTargetBackup(t, name, File(where));
      return true;
    }, canStop: true);
    if (done == true) app.notify(tr('Saved'), text: where, action: (tr('Show'), () => showInFolder(File(where))));
  }

  Future<void> _delete(String name) async {
    if (!await confirm(context, tr('Delete this backup from the target?'), '$name\n\n${tr('It cannot be recovered.')}', button: tr('Delete'), danger: true)) return;
    await app.run(t, (o) async {
      await o.deleteTargetBackup(t, name);
      return true;
    });
    if (mounted) await _readTarget();
  }
}

Future<void> _editExclude(BuildContext context, AppState app, Target t) async {
  final c = TextEditingController(text: t.backupExclude.join('\n'));
  final ok = await showSheet<bool>(
    context,
    width: 560,
    title: tr('Left out of the files'),
    body: (ctx, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(tr('One pattern per line: caches, logs and temporary files the site makes again by itself.')),
      const SizedBox(height: 16),
      Field(tr('Patterns'), c, monospace: true, maxLines: 12),
      const SizedBox(height: 12),
      Text(tr('Always left out: the agent and its private folder, .git, former backups, and the files that hold passwords (.env, wp-config.php…). They are listed in the backup.'), style: Ty.of(ctx).small),
    ]),
    actions: (ctx, set) => [
      TextButton(onPressed: () => set(() => c.text = Target.defaultBackupExclude.join('\n')), child: Text(tr('Default list'))),
      TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Cancel'))),
      FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Save'))),
    ],
  );
  if (ok == true) {
    t.backupExclude = [for (final l in c.text.split('\n')) if (l.trim().isNotEmpty) l.trim()];
    app.save();
  }
}

void showInFolder(File f) => Process.start('explorer', ['/select,', p.normalize(f.path)]);

// =====================================================================================================================
//  The history of this PC
// =====================================================================================================================

/// The backups of this PC as a table; [targets]: with the column of the target.
class BackupTable extends StatelessWidget {
  const BackupTable(this.app, this.records, {super.key, required this.onChanged, this.targets = false});
  final AppState app;
  final List<BackupRecord> records;
  final VoidCallback onChanged;
  final bool targets;

  static (String, Color) state(BackupRecord r, Palette p) => switch (r.status) {
        BackupStatus.failed => (tr('Failed'), p.removed),
        _ when !r.present => (tr('File missing'), p.removed),
        BackupStatus.incomplete => (tr('Incomplete'), p.changed),
        BackupStatus.done => (tr('Complete'), p.added),
      };

  Target? _target(BackupRecord r) => [for (final p in app.projects) ...p.targets].where((t) => t.id == r.targetId).firstOrNull;

  Future<void> _copy(BackupRecord r) async {
    final where = await pickSaveFile(name: r.name, filter: r.format == 'zip' ? 'ZIP (*.zip)|*.zip' : 'SQL (*.sql)|*.sql', title: tr('Save the backup'));
    if (where == null) return;
    try {
      await r.file.copy(where);
      app.notify(tr('Saved'), text: where, action: (tr('Show'), () => showInFolder(File(where))));
    } catch (e) {
      app.notify(tr('The copy failed'), text: '$e', severity: Severity.error);
    }
  }

  Future<void> _delete(BuildContext context, BackupRecord r) async {
    if (!await confirm(context, tr('Delete this backup?'), '${r.cible}  ·  ${dateTime(r.date)}\n${r.name}\n\n${tr('The file is deleted from this PC and cannot be recovered. The target is not touched.')}',
        button: tr('Delete'), danger: true)) {
      return;
    }
    try {
      app.backups.delete(r);
    } catch (e) {
      app.notify(tr('The backup could not be deleted'), text: '$e', severity: Severity.error);
    }
    onChanged();
  }

  void _restore(BackupRecord r) {
    final t = _target(r) ?? [for (final p in app.projects) ...p.targets].firstOrNull;
    if (t != null) openRestore(app, t, record: r);
  }

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return LayoutBuilder(builder: (context, c) {
      final narrow = c.maxWidth < 760;
      final figure = ty.figure(size: 13.5);
      Widget cell(double w, Widget child, {bool right = false}) => SizedBox(width: w, child: Align(alignment: right ? Alignment.centerRight : Alignment.centerLeft, child: child));
      final head = Container(
        height: 36,
        padding: const EdgeInsets.only(left: 20, right: 12),
        decoration: BoxDecoration(color: ty.p.sunken, border: Border(bottom: BorderSide(color: ty.p.rule))),
        child: Row(children: [
          Expanded(child: Text(tr('Name'), style: ty.head())),
          cell(140, Text(tr('Date'), style: ty.head())),
          cell(84, Text(tr('Size'), style: ty.head()), right: true),
          if (!narrow) ...[
            cell(72, Text(tr('Tables'), style: ty.head()), right: true),
            cell(72, Text(tr('Files'), style: ty.head()), right: true),
            cell(96, Text(tr('Duration'), style: ty.head()), right: true),
          ],
          const SizedBox(width: 24),
          cell(116, Text(tr('Status'), style: ty.head())),
          const SizedBox(width: 32),
        ]),
      );
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        head,
        for (final r in records)
          InkWell(
            key: ValueKey('backup-${r.id}'),
            onTap: () => inspectBackup(context, app, r),
            child: Container(
              height: 48,
              padding: const EdgeInsets.only(left: 20, right: 12),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: ty.p.rule))),
              child: Row(children: [
                Expanded(
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(targets ? '${r.project}  ·  ${r.cible}' : r.name, style: ty.strong.copyWith(fontSize: 13.5, height: 1.3), overflow: TextOverflow.ellipsis),
                    Text(
                        [
                          if (targets) r.name,
                          r.format == 'sql' ? tr('Database') : (r.status != BackupStatus.failed && r.tables == null ? tr('Files') : tr('Database and files')),
                          if (r.environment.isNotEmpty) Target.environmentLabel(r.environment),
                        ].join('  ·  '),
                        style: ty.small.copyWith(height: 1.3),
                        overflow: TextOverflow.ellipsis),
                  ]),
                ),
                cell(140, Text(dateTime(r.date), style: figure)),
                cell(84, Text(r.size == 0 ? '—' : fileSize(r.size), style: figure), right: true),
                if (!narrow) ...[
                  cell(72, Text(r.tables == null ? '—' : fmtInt(r.tables!), style: figure), right: true),
                  cell(72, Text(r.files == null ? '—' : fmtInt(r.files!), style: figure), right: true),
                  cell(96, Text(duration(r.seconds), style: figure), right: true),
                ],
                const SizedBox(width: 24),
                cell(116, StateText(state(r, ty.p).$1, state(r, ty.p).$2)),
                RowMenu([
                  (tr('Restore…'), r.present && !app.busy ? () => _restore(r) : null),
                  (tr('Save a copy…'), r.present ? () => _copy(r) : null),
                  (tr('Show in its folder'), r.present ? () => showInFolder(r.file) : null),
                  (tr('Details…'), () => inspectBackup(context, app, r)),
                  ('-', null),
                  (tr('Delete…'), () => _delete(context, r)),
                ], key: ValueKey('backup-menu-${r.id}')),
              ]),
            ),
          ),
      ]);
    });
  }
}

/// What is known of a backup, its errors, and a check of its checksums.
Future<void> inspectBackup(BuildContext context, AppState app, BackupRecord r) {
  BackupInspection? i;
  var checking = false;
  String at = '';
  return showSheet<void>(
    context,
    width: 680,
    title: r.name,
    body: (ctx, set) {
      final ty = Ty.of(ctx);
      final (word, color) = BackupTable.state(r, ty.p);
      final db = r.database;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        RouteLine('${r.project} · ${r.cible}', tr('This PC')),
        const SizedBox(height: 12),
        Fact(tr('Status'), word, color: color, note: r.error.isEmpty ? null : r.error),
        Fact(tr('Exported'), [dateTime(r.date), if (r.environment.isNotEmpty) Target.environmentLabel(r.environment), r.url].join('  ·  '), note: duration(r.seconds)),
        if (db.isNotEmpty) Fact(tr('Database'), '${db['name']}  ·  ${db['version']}'),
        if (r.tables != null) Fact(tr('Tables'), '${fmtInt(r.tables!)}  ·  ${pl(r.rows ?? 0, '{n} row', '{n} rows', '{n} ligne', '{n} lignes')}'),
        if (r.files != null) Fact(tr('Files'), fmtInt(r.files!)),
        if (r.status != BackupStatus.failed) ...[
          Fact(tr('File'), r.file.path, mono: true, note: fileSize(r.size), color: r.present ? null : ty.p.removed),
          Fact('SHA-256', r.sha, mono: true),
        ],
        if (r.warnings.isNotEmpty) Fact(tr('Warnings'), r.warnings.join('\n'), color: ty.p.changed),
        if (r.excluded.isNotEmpty)
          Fact(
              tr('Left out'),
              [
                for (final e in r.excludedCount.entries) '${excludedReason(e.key)}: ${fmtInt(e.value)}',
              ].join('  ·  '),
              note: r.excluded.take(12).map((x) => x.$1).join(', ') + (r.excluded.length > 12 ? '…' : '')),
        if (checking) Padding(padding: const EdgeInsets.only(top: 16), child: Text(at, style: ty.small)),
        if (i != null)
          Notice(
              color: i!.ok ? ty.p.added : ty.p.removed,
              icon: i!.ok ? Icons.check_circle_outline : Icons.error_outline,
              title: i!.ok ? tr('Verified: the backup is whole') : tr('This backup is damaged'),
              text: i!.ok ? null : i!.problems.join('\n')),
      ]);
    },
    actions: (ctx, set) => [
      if (r.present)
        OutlinedButton(
          key: const ValueKey('backup-verify'),
          onPressed: checking
              ? null
              : () async {
                  set(() {
                    checking = true;
                    at = tr('Reading…');
                  });
                  final x = await BackupInspection.of(r.file, progress: (n, total) {
                    if (ctx.mounted) set(() => at = tr('Check of the archive: {n} of {total}', {'n': fmtInt(n), 'total': fmtInt(total)}));
                  });
                  if (!await BackupLibrary.intact(r)) x.problems.add(tr('The file is not the one that was exported (its checksum differs).'));
                  if (ctx.mounted) {
                    set(() {
                      checking = false;
                      i = x;
                    });
                  }
                },
          child: Text(tr('Verify')),
        ),
      FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Close'))),
    ],
  );
}

String excludedReason(String r) => switch (r) {
      'agent' => tr('agent and private folder'),
      'sensitive' => tr('files with passwords'),
      'backup' => tr('former backups'),
      'excluded' => tr('caches and logs'),
      'link' => tr('links'),
      'unreadable' => tr('unreadable'),
      _ => r,
    };

/// "⋯" at the end of a row of a table.
class RowMenu extends StatelessWidget {
  const RowMenu(this.items, {super.key});
  final List<(String, VoidCallback?)> items;
  @override
  Widget build(BuildContext context) => MenuAnchor(
        menuChildren: [
          for (final (label, f) in items)
            if (label == '-') const Divider(height: 9) else MenuItemButton(onPressed: f, child: Text(label)),
        ],
        builder: (context, ctl, _) =>
            IconButton(tooltip: tr('More'), onPressed: () => ctl.isOpen ? ctl.close() : ctl.open(), icon: const Icon(Icons.more_horiz, size: 18)),
      );
}

// =====================================================================================================================
//  Every target
// =====================================================================================================================

class AllBackupsPage extends StatefulWidget {
  const AllBackupsPage(this.app, {super.key});
  final AppState app;
  @override
  State<AllBackupsPage> createState() => _AllBackupsPageState();
}

class _AllBackupsPageState extends State<AllBackupsPage> {
  AppState get app => widget.app;
  late List<BackupRecord> all = app.backups.list();
  String of = ''; // a target, '' = all

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final targets = [for (final p in app.projects) for (final t in p.targets) (p, t)];
    final shown = [for (final r in all) if (of.isEmpty || r.targetId == of) r];
    final without = [for (final (p, t) in targets) if (!all.any((r) => r.targetId == t.id && r.present)) '${p.name} · ${t.name}'];
    final size = all.where((r) => r.present).fold(0, (n, r) => n + r.size);
    return PageFrame(
      title: tr('Backups'),
      subtitle: MetaLine([
        Text(pl(all.where((r) => r.present).length, '{n} backup on this PC', '{n} backups on this PC', '{n} sauvegarde sur ce PC', '{n} sauvegardes sur ce PC')),
        Text(fileSize(size)),
        Text(app.backups.root.path),
      ]),
      actions: [
        OutlinedButton(
          onPressed: app.busy || targets.isEmpty
              ? null
              : () async {
                  final f = await pickBackupFile();
                  if (f != null) openRestore(app, targets.first.$2, file: f);
                },
          child: Text(tr('Restore from a file…')),
        ),
      ],
      children: [
        if (without.isNotEmpty)
          Notice(
              color: ty.p.changed,
              icon: Icons.info_outline,
              title: pl(without.length, '{n} target has no backup on this PC', '{n} targets have no backup on this PC', '{n} cible n\'a aucune sauvegarde sur ce PC', '{n} cibles n\'ont aucune sauvegarde sur ce PC'),
              text: without.join(', ')),
        Section(
          tr('History'),
          trailing: targets.length < 2
              ? null
              : SizedBox(
                  width: 260,
                  child: Choice<String>(null,
                      value: of, items: [('', tr('All targets'), true), for (final (p, t) in targets) (t.id, '${p.name} · ${t.name}', true)], onChanged: (v) => setState(() => of = v))),
          flush: true,
          child: shown.isEmpty
              ? EmptyState(icon: Icons.inventory_2_outlined, title: tr('Nothing here yet'), text: tr('Open a target, then Backups, to export its database and its files to this PC.'))
              : BackupTable(app, shown, targets: true, onChanged: () => setState(() => all = app.backups.list())),
        ),
      ],
    );
  }
}

/// Settings: where the backups are kept.
class BackupFolderBlock extends StatefulWidget {
  const BackupFolderBlock(this.app, {super.key});
  final AppState app;
  @override
  State<BackupFolderBlock> createState() => _BackupFolderBlockState();
}

class _BackupFolderBlockState extends State<BackupFolderBlock> {
  String? refused;

  Future<void> _change() async {
    final d = await pickFolder(initial: widget.app.backups.root.path, title: tr('Folder of the backups'));
    if (d == null || !mounted) return;
    refused = BackupLibrary.refuse(d);
    if (refused == null) {
      widget.app.settings.backupFolder = d;
      widget.app.save();
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return FormBlock(
      title: tr('Backups'),
      description: tr('Where the exports of the targets are kept on this PC. Never a folder a web server publishes. Backups already made stay where they are.'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SelectableText(widget.app.backups.root.path, style: ty.mono(size: 13)),
        if (refused != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(refused!, style: ty.small.copyWith(color: ty.p.removed))),
        const SizedBox(height: 12),
        Wrap(spacing: 8, children: [
          OutlinedButton(onPressed: _change, child: Text(tr('Change the folder…'))),
          if (widget.app.settings.backupFolder.isNotEmpty)
            TextButton(
              onPressed: () => setState(() {
                widget.app.settings.backupFolder = '';
                widget.app.save();
              }),
              child: Text(tr('Default folder')),
            ),
        ]),
      ]),
    );
  }
}
