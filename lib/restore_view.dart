// Restoring a backup on a target, on one page: the backup and its destination, the check, what would change, the
// choices, the confirmation, the result. Nothing changes on the target before the last button.
import 'dart:io';

import 'package:flutter/material.dart';

import 'app_state.dart';
import 'backup_library.dart';
import 'dialogs.dart';
import 'format.dart';
import 'i18n.dart';
import 'models.dart';
import 'operations.dart';
import 'pickers.dart';
import 'restore_session.dart';
import 'target_frame.dart';
import 'theme.dart';
import 'widgets.dart';

/// Opens the restoration of a backup on [t]; without one, it is chosen on the page.
void openRestore(AppState app, Target t, {BackupRecord? record, File? file, String? remoteDb, String? remoteFiles}) {
  if (app.busy) return;
  app.restore = RestoreSession(t, record: record, file: file, remoteDb: remoteDb, remoteFiles: remoteFiles);
  app.go('t:${t.id}:restore');
}

/// A .zip or .sql of this PC, whatever folder it is in.
Future<File?> pickBackupFile() async {
  final f = await pickFile(filter: '${tr('Backups')} (*.zip;*.sql;*.sql.gz)|*.zip;*.sql;*.gz');
  return f == null ? null : File(f);
}

/// A restoration that began on the target and never ended: it must be put back before anything else.
class PendingRestore extends StatelessWidget {
  const PendingRestore(this.app, this.target, {super.key});
  final AppState app;
  final Target target;

  @override
  Widget build(BuildContext context) {
    final x = (app.statuses[target.id]?['restore'] as Map?)?.cast<String, dynamic>();
    if (x == null) return const SizedBox();
    return Notice(
      color: Palette.of(context).removed,
      icon: Icons.warning_amber_outlined,
      title: tr('A restoration stopped before its end'),
      text: tr('It began {date} and was cut: the target may be half restored. Its recovery point is still there: {files}.',
          {'date': x['started'], 'files': ((x['recovery'] as Map?) ?? {}).values.where((v) => '$v'.isNotEmpty).join(', ')}),
      action: FilledButton(
        key: const ValueKey('restore-pending-undo'),
        onPressed: app.busy
            ? null
            : () async {
                final r = await app.run(target, (o) => o.undoRestore(target, '${x['run']}'));
                if (r != null && !r.stuck) app.statuses[target.id]?.remove('restore');
                app.changed();
              },
        child: Text(tr('Put the recovery point back')),
      ),
    );
  }
}

class RestorePage extends StatefulWidget {
  const RestorePage(this.app, this.project, this.target, {super.key});
  final AppState app;
  final Project project;
  final Target target;
  @override
  State<RestorePage> createState() => _RestorePageState();
}

class _RestorePageState extends State<RestorePage> {
  AppState get app => widget.app;
  Target get t => widget.target;
  late RestoreSession s = _session();
  final typed = TextEditingController();

  RestoreSession _session() {
    final x = app.restore;
    return x != null && x.target.id == t.id ? x : app.restore = RestoreSession(t);
  }

  @override
  void dispose() {
    typed.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final f = s.file;
    s
      ..plan = null
      ..inspection = null;
    final plan = await app.run<RestorePlan?>(t, (o) async {
      if (f != null && !s.remote) {
        o.log.step(tr('Check of {file} on this PC', {'file': s.name}));
        final i = await BackupInspection.of(f, progress: (n, total) => o.log.progress(tr('Check of the archive: {n} of {total}', {'n': fmtInt(n), 'total': fmtInt(total)}), total == 0 ? null : n / total));
        s.inspection = i;
        if (!i.ok) {
          for (final x in i.problems) {
            o.log.error(x);
          }
          return null;
        }
      }
      return o.checkRestore(t, local: s.remote ? null : f, db: s.remoteDb, files: s.remoteFiles);
    });
    s.plan = plan;
    if (plan != null) {
      s.mode = plan.hasDb && plan.hasFiles ? RestoreMode.full : (plan.hasDb ? RestoreMode.database : RestoreMode.files);
      app.activityOpen = false;
    }
    app.changed();
  }

  /// What the check left on the target is removed; another backup can be chosen.
  Future<void> _drop() async {
    final plan = s.plan;
    if (plan != null) {
      s.plan = null;
      await app.run(t, (o) => o.dropRestore(t, plan));
    }
  }

  Future<void> _run() async {
    final plan = s.plan!;
    final r = await app.run(t, (o) => o.runRestore(t, plan, db: s.db, files: s.files, overwrite: s.overwrite, dropExtra: s.dropExtra));
    typed.clear();
    if (r != null) {
      s.result = r;
      app.reports.remove(t.id); // what was simulated before is no longer true
      app.activityOpen = false;
    }
    app.changed();
  }

  Future<void> _undo() async {
    if (!await confirm(context, tr('Undo the restoration?'), tr('What the restoration replaced on "{name}" is put back, what it added is removed. What was entered since is lost.', {'name': t.name}),
        button: tr('Undo'), danger: true)) {
      return;
    }
    final r = await app.run(t, (o) => o.undoRestore(t, s.result!.run));
    if (r != null) s.result = r;
    app.changed();
  }

  Future<void> _leave() async {
    await _drop();
    app.restore = null;
    app.go('t:${t.id}:backups');
  }

  @override
  Widget build(BuildContext context) {
    final busy = app.busy;
    final plan = s.plan;
    final done = s.result;
    final ty = Ty.of(context);
    final problems = s.inspection?.problems ?? const <String>[];
    return TargetFrame(
      app,
      widget.project,
      t,
      section: 'backups',
      actions: [if (done == null) TextButton(key: const ValueKey('restore-leave'), onPressed: busy ? null : _leave, child: Text(tr('Cancel')))],
      children: [
        TargetProgress(app, t),
        if (done != null)
          _result(done)
        else ...[
          _source(),
          if (!busy && problems.isNotEmpty)
            Notice(color: ty.p.removed, icon: Icons.block, title: tr('This file cannot be restored; nothing was sent'), text: problems.join('\n')),
          if (!busy && plan != null) ...[
            if (!plan.valid)
              Notice(
                  color: ty.p.removed,
                  icon: Icons.block,
                  title: tr('Backup refused by the target; nothing was changed'),
                  text: plan.problems.map(RestorePlan.problem).join('\n'))
            else ...[
              if (plan.warnings.isNotEmpty)
                Notice(color: ty.p.changed, icon: Icons.warning_amber_outlined, title: tr('To know before you restore'), text: plan.warnings.map(RestorePlan.problem).join('\n')),
              _mode(plan),
              if (s.files) _files(plan),
              if (s.db) _tables(plan),
              _confirm(plan),
            ],
          ],
        ],
      ],
    );
  }

  Widget _source() {
    final busy = app.busy;
    final ty = Ty.of(context);
    final locked = busy || s.plan != null;
    final list = [for (final r in app.backups.list()) if (r.present) r];
    final other = s.otherCible;
    final targets = [for (final p in app.projects) for (final x in p.targets) (p, x)];
    final info = s.inspection;
    return Section(
      tr('Restore a backup'),
      trailing: s.plan == null ? null : SmallButton(tr('Choose another'), onPressed: busy ? null : _drop),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: 16),
        if (s.remote)
          Fact(tr('Backup on the target'), s.name, mono: true)
        else
          FieldRow([
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(tr('Backup to restore'), style: ty.label),
              const SizedBox(height: 6),
              IgnorePointer(
                ignoring: locked,
                child: Choice<String>(
                  null,
                  value: s.record?.sheet.path ?? (s.file == null ? '' : 'file'),
                  items: [
                    if (s.file == null) ('', tr('Choose a backup…'), true),
                    if (s.file != null && s.record == null) ('file', s.file!.path, true),
                    for (final r in list) (r.sheet.path, '${r.cible}  ·  ${dateTime(r.date)}  ·  ${r.format == 'sql' ? '.sql' : '.zip'}  ·  ${fileSize(r.size)}', true),
                  ],
                  onChanged: (v) {
                    final r = list.where((r) => r.sheet.path == v).firstOrNull;
                    if (r != null) setState(() => s.choose(record: r));
                  },
                ),
              ),
            ]),
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const SizedBox(height: 22),
              OutlinedButton(
                key: const ValueKey('restore-pick'),
                onPressed: locked
                    ? null
                    : () async {
                        final f = await pickBackupFile();
                        if (f != null && mounted) setState(() => s.choose(file: f));
                      },
                child: Text(tr('Choose a file…')),
              ),
            ]),
          ], widths: const [-1, 170]),
        const SizedBox(height: 16),
        IgnorePointer(
          ignoring: locked || s.remote,
          child: Choice<String>(
            tr('Destination'),
            value: t.id,
            items: [for (final (p, x) in targets) (x.id, '${p.name}  ·  ${x.name}  ·  ${x.baseUrl}', true)],
            onChanged: (id) {
              final x = targets.firstWhere((e) => e.$2.id == id).$2;
              if (x.id != t.id) openRestore(app, x, record: s.record, file: s.record == null ? s.file : null);
            },
          ),
        ),
        if (s.chosen) ...[
          const SizedBox(height: 20),
          RouteLine(s.name, t.name, color: other == null ? null : ty.p.changed),
        ],
        if (other != null)
          Notice(
              color: ty.p.changed,
              icon: Icons.warning_amber_outlined,
              title: tr('This backup comes from another target: "{name}"', {'name': [other['project'], other['name']].where((x) => '$x'.isNotEmpty).join(' · ')}),
              text: tr('It would be restored on "{name}". The two can have other tables and other files: read what would change below.', {'name': t.name})),
        if (info != null && info.ok && info.format != 'zip')
          Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(tr('{tables} tables created, {rows} insert statements.', {'tables': fmtInt(info.tables), 'rows': fmtInt(info.inserts)}), style: ty.small)),
        if (s.plan == null)
          Padding(
            padding: const EdgeInsets.only(top: 20),
            child: Row(children: [
              FilledButton(key: const ValueKey('restore-check'), onPressed: busy || !s.chosen || t.missingSettings().isNotEmpty ? null : _check, child: Text(tr('Check the backup'))),
              const SizedBox(width: 16),
              Expanded(child: Text(tr('Its content is verified here, then on the target. Nothing is changed.'), style: ty.small)),
            ]),
          )
        else
          ..._facts(s.plan!),
      ]),
    );
  }

  List<Widget> _facts(RestorePlan plan) {
    final m = plan.manifest;
    final src = ((m['source'] as Map?) ?? {}).cast<String, dynamic>();
    final db = ((m['database'] as Map?) ?? {}).cast<String, dynamic>();
    final when = DateTime.tryParse('${m['exported_at']}')?.toLocal();
    return [
      const SizedBox(height: 12),
      if (m.isNotEmpty) ...[
        Fact(tr('Exported'), [if (when != null) dateTime(when), if ('${src['environment'] ?? ''}'.isNotEmpty) Target.environmentLabel('${src['environment']}'), '${src['url'] ?? ''}'].where((x) => x.isNotEmpty).join('  ·  ')),
        if (db.isNotEmpty)
          Fact(tr('Database'), '${db['version']}'.contains('${db['engine']}') ? '${db['version']}  ·  ${db['name']}' : '${db['engine']} ${db['version']}  ·  ${db['name']}',
              note: tr('This target: {version}', {'version': plan.db['version'] ?? '?'})),
      ],
      if (plan.hasDb) Fact(tr('Tables'), fmtInt(plan.tables.length)),
      if (plan.hasFiles) Fact(tr('Files'), fmtInt(plan.counts.values.fold(0, (a, b) => a + b))),
    ];
  }

  Widget _mode(RestorePlan plan) {
    final both = plan.hasDb && plan.hasFiles;
    Widget line(RestoreMode m, String title, String help, bool enabled) => _Radio(title, help: help, on: s.mode == m, enabled: enabled && !app.busy, onTap: () => setState(() => s.mode = m));
    return Section(
      tr('What to restore'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: 8),
        line(RestoreMode.full, tr('Database and files'), tr('The target becomes what it was when the backup was made.'), both),
        line(RestoreMode.database, tr('Database only'), tr('No file is touched.'), plan.hasDb),
        line(RestoreMode.files, tr('Files only'), tr('No table is touched.'), plan.hasFiles),
      ]),
    );
  }

  Widget _files(RestorePlan plan) {
    final ty = Ty.of(context);
    final p = ty.p;
    final diff = plan.count('different');
    final list = plan.list;
    return Section(
      tr('Files'),
      meta: [
        pl(plan.count('new'), '{n} to add', '{n} to add', '{n} à ajouter', '{n} à ajouter'),
        pl(diff, '{n} different', '{n} different', '{n} différent', '{n} différents'),
        pl(plan.count('same'), '{n} already the same', '{n} already the same', '{n} déjà identique', '{n} déjà identiques'),
        if (plan.count('protected') > 0) pl(plan.count('protected'), '{n} protected, never replaced', '{n} protected, never replaced', '{n} protégé, jamais remplacé', '{n} protégés, jamais remplacés'),
      ].join('  ·  '),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (diff > 0) ...[
          const SizedBox(height: 12),
          Text(pl(diff, '{n} file is on the target with another content', '{n} files are on the target with another content', '{n} fichier existe sur la cible avec un autre contenu',
              '{n} fichiers existent sur la cible avec un autre contenu'), style: ty.strong),
          const SizedBox(height: 4),
          _Radio(tr('Keep the files of the target'), on: !s.overwrite, onTap: () => setState(() => s.overwrite = false)),
          _Radio(tr('Replace them with those of the backup'),
              key: const ValueKey('restore-overwrite'), help: tr('The files replaced go into the recovery point.'), on: s.overwrite, onTap: () => setState(() => s.overwrite = true)),
        ],
        if (list.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 12),
            constraints: const BoxConstraints(maxHeight: 280),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: list.length,
              itemExtent: 32,
              itemBuilder: (_, i) {
                final (path, state, size, now, date) = list[i];
                final (word, color) = switch (state) {
                  'new' => (tr('to add'), p.added),
                  'different' => (s.overwrite ? tr('to replace') : tr('kept'), s.overwrite ? p.changed : p.muted),
                  'protected' => (tr('protected'), p.muted),
                  _ => (tr('refused'), p.removed),
                };
                return Row(children: [
                  Expanded(child: Text(path, style: ty.mono(), overflow: TextOverflow.ellipsis)),
                  if (now != null)
                    Text('${DateTime.tryParse(date ?? '') == null ? '' : dateTime(DateTime.parse(date!))}  ·  ${fileSize(now)} → ${fileSize(size)}', style: ty.small)
                  else
                    Text(fileSize(size), style: ty.small),
                  const SizedBox(width: 16),
                  SizedBox(width: 96, child: StateText(word, color)),
                ]);
              },
            ),
          ),
      ]),
    );
  }

  Widget _tables(RestorePlan plan) {
    final ty = Ty.of(context);
    final p = ty.p;
    final extra = plan.onlyTarget;
    String rows(Object? n) => n == null ? '—' : fmtInt((n as num).toInt());
    return Section(
      tr('Database'),
      meta: tr('"{name}" on the target', {'name': plan.db['name'] ?? ''}),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const _Head([(-1, 'Table'), (120, 'Rows now'), (120, 'Rows after'), (220, 'Change')]),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 340),
          child: ListView(shrinkWrap: true, children: [
            for (final x in plan.tables)
              LedgerRow(
                vertical: 8,
                child: Row(children: [
                  Expanded(child: Text('${x['name']}', style: ty.mono(), overflow: TextOverflow.ellipsis)),
                  SizedBox(width: 120, child: Text(rows(x['rows_now']), style: ty.figure(size: 13.5), textAlign: TextAlign.right)),
                  SizedBox(width: 120, child: Text(rows(x['rows_backup']), style: ty.figure(size: 13.5), textAlign: TextAlign.right)),
                  SizedBox(
                    width: 220,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 24),
                      child: Tooltip(
                        message: [for (final c in (x['changes'] as List? ?? [])) c is List ? c.join(' ') : '$c'].take(12).join('\n'),
                        child: StateText(
                            x['state'] == 'new' ? tr('created') : ((x['changes'] as List? ?? []).isEmpty ? tr('replaced') : tr('replaced, other structure')), x['state'] == 'new' ? p.added : p.changed),
                      ),
                    ),
                  ),
                ]),
              ),
          ]),
        ),
        if (extra.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(pl(extra.length, '{n} table of the target is not in the backup', '{n} tables of the target are not in the backup', '{n} table de la cible n\'est pas dans la sauvegarde',
              '{n} tables de la cible ne sont pas dans la sauvegarde'), style: ty.strong),
          Padding(padding: const EdgeInsets.only(top: 4), child: Text(extra.take(12).join(', ') + (extra.length > 12 ? '…' : ''), style: ty.mono())),
          _Radio(tr('Keep them'), on: !s.dropExtra, onTap: () => setState(() => s.dropExtra = false)),
          _Radio(tr('Delete them'), help: tr('With their rows. They stay in the recovery point.'), on: s.dropExtra, onTap: () => setState(() => s.dropExtra = true)),
        ],
      ]),
    );
  }

  Widget _confirm(RestorePlan plan) {
    final ty = Ty.of(context);
    final ready = !app.busy && typed.text.trim() == t.name.trim();
    final does = [
      if (s.db)
        pl(plan.tables.where((x) => x['state'] == 'replace').length, '{n} table is replaced, with the {rows} rows it holds now', '{n} tables are replaced, with the {rows} rows they hold now',
                '{n} table est remplacée, avec les {rows} lignes qu\'elle contient', '{n} tables sont remplacées, avec les {rows} lignes qu\'elles contiennent')
            .replaceAll('{rows}', fmtInt(plan.replacedRows)),
      if (s.db && s.dropExtra && plan.onlyTarget.isNotEmpty)
        pl(plan.onlyTarget.length, '{n} table that is not in the backup is deleted', '{n} tables that are not in the backup are deleted', '{n} table absente de la sauvegarde est supprimée',
            '{n} tables absentes de la sauvegarde sont supprimées'),
      if (s.files) pl(plan.count('new'), '{n} file is added', '{n} files are added', '{n} fichier est ajouté', '{n} fichiers sont ajoutés'),
      if (s.files && s.overwrite) pl(plan.count('different'), '{n} file is replaced', '{n} files are replaced', '{n} fichier est remplacé', '{n} fichiers sont remplacés'),
    ];
    return Section(
      tr('Confirm'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: 12),
        for (final x in does)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('–  ', style: ty.body.copyWith(color: ty.p.faint)), Expanded(child: Text(x))]),
          ),
        const SizedBox(height: 8),
        Text(tr('A recovery point is made first. If anything fails, it is put back and the target is as it was.'), style: ty.small),
        const SizedBox(height: 16),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          SizedBox(
            width: 320,
            child: Field(tr('Type the name of the target: {name}', {'name': t.name}), typed, key: const ValueKey('restore-typed'), onChanged: (_) => setState(() {})),
          ),
          const SizedBox(width: 12),
          FilledButton(
            key: const ValueKey('restore-run'),
            style: FilledButton.styleFrom(backgroundColor: ty.p.removed, foregroundColor: ty.p.onAccent),
            onPressed: ready ? _run : null,
            child: Text(tr('Restore on "{name}"', {'name': t.name})),
          ),
        ]),
      ]),
    );
  }

  Widget _result(RestoreResult r) {
    final ty = Ty.of(context);
    final p = ty.p;
    final (color, icon, title) = r.restored
        ? (r.differences.isEmpty ? (p.added, Icons.check_circle_outline, tr('Backup restored')) : (p.changed, Icons.warning_amber_outlined, tr('Backup restored, with differences')))
        : r.stuck
            ? (p.removed, Icons.error_outline, tr('The restoration failed and the recovery point could not be put back'))
            : r.failure.isEmpty
                ? (p.added, Icons.undo, tr('Restoration undone: the target is as it was before'))
                : (p.removed, Icons.error_outline, tr('The restoration failed; the target is as it was before'));
    return Section(
      tr('Result'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: 16),
        Row(children: [Icon(icon, color: color, size: 22), const SizedBox(width: 10), Expanded(child: Text(title, style: ty.title))]),
        const SizedBox(height: 12),
        RouteLine(s.name, t.name),
        const SizedBox(height: 12),
        if (r.restored && r.db.isNotEmpty) Fact(tr('Database'), '${fmtInt((r.db['tables'] as num).toInt())} ${tr('tables')}  ·  ${pl((r.db['rows'] as num).toInt(), '{n} row', '{n} rows', '{n} ligne', '{n} lignes')}'),
        if (r.restored && r.files.isNotEmpty)
          Fact(tr('Files'), tr('{written} replaced, {created} added, {kept} kept as they were', {'written': r.files['written'], 'created': r.files['created'], 'kept': r.files['kept']})),
        if (r.restored) Fact(tr('Verified'), r.differences.isEmpty ? tr('Every table is there, with its rows and its links.') : r.differences.join('\n'), color: r.differences.isEmpty ? null : p.changed),
        if (r.failure.isNotEmpty) Fact(tr('What failed'), '${r.failure['message']}', color: p.removed),
        if (r.stuck) Fact(tr('What to do'), tr('Do not use the site yet. Press "Put the recovery point back"; if it fails again, the two files below hold the target as it was before.')),
        if (r.recoveryFiles.isNotEmpty) Fact(tr('Recovery point'), r.recoveryFiles.join('\n'), mono: true, note: tr('Kept on the target, with its backups.')),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton(key: const ValueKey('restore-close'), onPressed: app.busy ? null : _leave, child: Text(tr('Close'))),
          if (r.restored || r.stuck) OutlinedButton(key: const ValueKey('restore-undo'), onPressed: app.busy ? null : _undo, child: Text(r.stuck ? tr('Put the recovery point back') : tr('Undo the restoration…'))),
          if (t.hasUrl) TextButton(onPressed: t.open, child: Text(tr('Open the site'))),
        ]),
      ]),
    );
  }
}

/// The heads of columns; width -1 takes the rest, the others align right.
class _Head extends StatelessWidget {
  const _Head(this.columns);
  final List<(double, String)> columns;
  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return LedgerRow(
      vertical: 8,
      child: Row(children: [
        for (final (w, text) in columns)
          if (w < 0)
            Expanded(child: Text(tr(text), style: ty.head()))
          else if (w > 200)
            SizedBox(width: w, child: Padding(padding: const EdgeInsets.only(left: 24), child: Text(tr(text), style: ty.head())))
          else
            SizedBox(width: w, child: Text(tr(text), style: ty.head(), textAlign: TextAlign.right)),
      ]),
    );
  }
}

class _Radio extends StatelessWidget {
  const _Radio(this.label, {super.key, this.help, required this.on, required this.onTap, this.enabled = true});
  final String label;
  final String? help;
  final bool on, enabled;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return Semantics(
      checked: on,
      inMutuallyExclusiveGroup: true,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(on ? Icons.radio_button_checked : Icons.radio_button_off, size: 18, color: !enabled ? ty.p.field : (on ? ty.p.accent : ty.p.faint)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(label, style: enabled ? ty.body : ty.body.copyWith(color: ty.p.faint)),
                if (help != null) Text(help!, style: ty.small),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}
