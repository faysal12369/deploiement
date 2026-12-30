// What a deployment did — shown right after it, and kept in the history of the target: files written, migrations run
// (with their statements), synced rows, the backup made first, how long it took; or where it stopped.
import 'package:flutter/material.dart';

import 'i18n.dart';
import 'format.dart';
import 'motion.dart';
import 'report_view.dart';
import 'results.dart';
import 'theme.dart';
import 'widgets.dart';

class ResultView extends StatelessWidget {
  const ResultView(this.r, {super.key, this.onClose});
  final DeployResult r;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final p = ty.p;
    final color = r.ok ? p.added : p.removed;
    final statements = r.migrations.fold(0, (s, m) => s + m.$2);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      AppCard(
        padding: const EdgeInsets.fromLTRB(18, 14, 8, 14),
        child: Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: color.withValues(alpha: .12), borderRadius: BorderRadius.circular(10)),
            child: PopIn(child: Icon(r.ok ? Icons.check_circle_outline : Icons.error_outline, color: color, size: 21)),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(r.ok ? tr('Deployed: "{name}" is up to date.', {'name': r.target}) : tr('The deployment stopped.'), style: ty.title.copyWith(color: r.ok ? p.ink : p.removed)),
              Text('${dateTime(r.time)}  ·  ${duration(r.seconds)}${r.label.isEmpty ? '' : '  ·  ${r.label}'}${r.parts.all ? '' : '  ·  ${r.parts.label}'}', style: ty.small),
              if (r.error != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(r.error!, style: ty.body.copyWith(color: p.removed, fontSize: 13.5))),
              if (r.git.isNotEmpty || r.gitError.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(r.gitError.isEmpty ? tr('Sent to GitHub: {what}', {'what': r.git}) : tr('Not sent to GitHub: {error}', {'error': r.gitError}),
                      style: ty.small.copyWith(color: r.gitError.isEmpty ? p.added : p.changed)),
                ),
            ]),
          ),
          if (onClose != null) IconButton(onPressed: onClose, icon: const Icon(Icons.close, size: 18), tooltip: tr('Close')),
        ]),
      ),
      TileRow([
        StatTile(
          label: tr('Files written'),
          value: r.parts.files ? fmtInt(r.written) : '—',
          color: r.written > 0 ? p.changed : null,
          caption: !r.parts.files
              ? tr('Not deployed this time.')
              : [
                  pl(r.removed, '{n} removed', '{n} removed', '{n} retiré', '{n} retirés'),
                  tr('{n} already up to date', {'n': fmtInt(r.same)}),
                ].join(' · '),
        ),
        StatTile(
          label: tr('Migrations run'),
          value: r.parts.structure ? fmtInt(r.migrations.length) : '—',
          color: r.migrations.isEmpty ? null : p.accent,
          caption: !r.parts.structure
              ? tr('Not deployed this time.')
              : r.migrations.isEmpty
              ? (r.baseline > 0 ? tr('{n} recorded as applied', {'n': fmtInt(r.baseline)}) : tr('No structure change.'))
              : pl(statements, '{n} statement', '{n} statements', '{n} instruction', '{n} instructions'),
        ),
        StatTile(
          label: tr('Synced rows'),
          value: r.parts.data ? fmtInt(r.rowsAdded + r.rowsUpdated) : '—',
          color: r.rowsAdded + r.rowsUpdated > 0 ? p.changed : null,
          caption: !r.parts.data
              ? tr('Not deployed this time.')
              : [
                  pl(r.rowsAdded, '+{n} added', '+{n} added', '+{n} ajoutée', '+{n} ajoutées'),
                  pl(r.rowsUpdated, '{n} updated', '{n} updated', '{n} mise à jour', '{n} mises à jour'),
                ].join(' · '),
        ),
        StatTile(
          label: tr('Backup first'),
          value: r.backups.isEmpty ? '—' : fmtInt(r.backups.length),
          color: r.backups.isEmpty ? null : p.added,
          caption: r.backups.isEmpty ? tr('none') : tr('the Backups tab puts it back'),
        ),
      ]),
      if (r.newFiles.isNotEmpty || r.changedFiles.isNotEmpty || r.removedFiles.isNotEmpty)
        Section(
          tr('Files'),
          meta: [
            pl(r.newFiles.length, '{n} new', '{n} new', '{n} nouveau', '{n} nouveaux'),
            pl(r.changedFiles.length, '{n} changed', '{n} changed', '{n} modifié', '{n} modifiés'),
            pl(r.removedFiles.length, '{n} removed', '{n} removed', '{n} retiré', '{n} retirés'),
          ].join('  ·  '),
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (final (k, list, c) in [('A', r.newFiles, p.added), ('M', r.changedFiles, p.changed), ('D', r.removedFiles, p.removed)])
                for (final f in list.take(60))
                  Row(children: [
                    SizedBox(width: 22, child: Text(k, style: ty.mono(color: c, weight: FontWeight.w700))),
                    Expanded(child: Text(f, style: ty.mono(), overflow: TextOverflow.ellipsis)),
                  ]),
            ]),
          ),
        ),
      if (r.migrations.isNotEmpty)
        Section(
          tr('Migrations run'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final (name, n) in r.migrations)
              LedgerRow(
                vertical: 8,
                child: Row(children: [
                  Icon(Icons.check, size: 16, color: p.added),
                  const SizedBox(width: 8),
                  Expanded(child: Text(name, style: ty.mono())),
                  Text(pl(n, '{n} statement', '{n} statements', '{n} instruction', '{n} instructions'), style: ty.small),
                ]),
              ),
          ]),
        ),
      if (r.tables.any((t) => t.changes.isNotEmpty || t.error != null))
        Section(tr('Structure of the chosen tables'), meta: tr('nothing removed'), child: TableChanges(r.tables)),
      if (r.sync.isNotEmpty) Section(tr('Synced data'), meta: tr('nothing deleted'), child: SyncTables(r.sync)),
      if (r.backups.isNotEmpty || r.zip.isNotEmpty || r.missingAfter > 0)
        Section(
          tr('Checks'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (r.zip.isNotEmpty) Fact(tr('Backup before the update'), r.zip, mono: true),
            if (r.backups.isNotEmpty) Fact(tr('Backup on the target'), r.backups.join('  ·  '), mono: true),
            Fact(
              tr('Database structure'),
              r.missingAfter == 0 ? tr('complete') : tr('{n} table(s) or column(s) still missing', {'n': r.missingAfter}),
              color: r.missingAfter == 0 ? p.added : p.removed,
            ),
          ]),
        ),
    ]);
  }
}

/// The last deployments of a target; a click shows one.
class HistoryView extends StatelessWidget {
  const HistoryView(this.items, {super.key, required this.onOpen});
  final List<DeployResult> items;
  final void Function(DeployResult) onOpen;

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final p = ty.p;
    return Section(
      tr('History'),
      meta: pl(items.length, '{n} deployment', '{n} deployments', '{n} déploiement', '{n} déploiements'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final r in items.take(15))
          LedgerRow(
            vertical: 9,
            onTap: () => onOpen(r),
            child: LayoutBuilder(
              builder: (context, c) => Row(children: [
                Icon(r.ok ? Icons.check_circle : Icons.error, size: 17, color: r.ok ? p.added : p.removed),
                const SizedBox(width: 10),
                SizedBox(width: 128, child: Text(dateTime(r.time), style: ty.figure(size: 13.5))),
                Expanded(
                  child: Text(
                    r.ok
                        ? [
                            if (r.parts.files) pl(r.written, '{n} file', '{n} files', '{n} fichier', '{n} fichiers'),
                            if (r.parts.structure) pl(r.migrations.length, '{n} migration', '{n} migrations', '{n} migration', '{n} migrations'),
                            if (r.parts.data) pl(r.rowsAdded + r.rowsUpdated, '{n} row', '{n} rows', '{n} ligne', '{n} lignes'),
                          ].join('  ·  ')
                        : (r.error ?? tr('The deployment stopped.')),
                    style: ty.small.copyWith(color: r.ok ? p.muted : p.removed),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (!isNarrow(c)) Text(duration(r.seconds), style: ty.small.copyWith(color: p.faint)),
                Icon(Icons.chevron_right, size: 18, color: p.faint),
              ]),
            ),
          ),
      ]),
    );
  }
}

/// The end of a deployment, said so it cannot be missed (26/11/2026: "I don't see when the deployment is finished or
/// not"): a dialog that stays until OK — finished or failed, the main figures, what still needs a look. [r] is null when
/// it stopped before the deployment itself began (then [error] says why).
Future<void> showDeployEnd(BuildContext context, {required String target, DeployResult? r, String? error}) => showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: .35),
      builder: (ctx) => Dialog(
        key: const ValueKey('deploy-end'),
        insetPadding: const EdgeInsets.all(20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
            child: SingleChildScrollView(child: DeployEnd(target: target, r: r, error: error, onClose: () => Navigator.pop(ctx))),
          ),
        ),
      ),
    );

class DeployEnd extends StatelessWidget {
  const DeployEnd({super.key, required this.target, this.r, this.error, required this.onClose});
  final String target;
  final DeployResult? r;
  final String? error;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final p = ty.p;
    final r = this.r;
    final ok = r?.ok ?? false;
    final color = ok ? p.added : p.removed;
    Widget line(IconData icon, Color c, String text) => Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: Icon(icon, size: 17, color: c)),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: ty.body.copyWith(fontSize: 13.5))),
          ]),
        );
    Widget figure(bool sent, int n, String label, String notSent) => Expanded(
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
            decoration: BoxDecoration(color: p.sunken, borderRadius: BorderRadius.circular(8), border: Border.all(color: p.rule)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(sent ? fmtInt(n) : '—', style: ty.figure(size: 22, weight: FontWeight.w600, color: sent ? p.ink : p.faint)),
              Text(sent ? label : notSent, style: ty.small, maxLines: 2),
            ]),
          ),
        );
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(color: color.withValues(alpha: .12), borderRadius: BorderRadius.circular(12)),
          child: PopIn(child: Icon(ok ? Icons.check_circle_outline : Icons.error_outline, color: color, size: 28)),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(ok ? tr('Deployment finished') : tr('Deployment failed'), style: ty.title.copyWith(color: ok ? p.ink : p.removed)),
            const SizedBox(height: 2),
            Text(ok ? tr('"{name}" is up to date.', {'name': target}) : tr('"{name}" was not fully updated.', {'name': target}), style: ty.body),
            if (r != null)
              Text('${dateTime(r.time)}  ·  ${duration(r.seconds)}${r.parts.all ? '' : '  ·  ${r.parts.label}'}', style: ty.small),
          ]),
        ),
      ]),
      if (!ok)
        Container(
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: p.removed.withValues(alpha: .07),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: p.removed.withValues(alpha: .35)),
          ),
          child: SelectableText(r?.error ?? error ?? tr('The deployment stopped.'), style: ty.body.copyWith(color: p.removed, fontSize: 13.5)),
        ),
      if (r != null && ok) ...[
        const SizedBox(height: 16),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          figure(r.parts.files, r.written, pl(r.written, 'file written', 'files written', 'fichier écrit', 'fichiers écrits'), tr('Files not sent')),
          const SizedBox(width: 10),
          figure(r.parts.structure, r.migrations.length,
              pl(r.migrations.length, 'migration run', 'migrations run', 'migration passée', 'migrations passées'), tr('Structure not sent')),
          const SizedBox(width: 10),
          figure(r.parts.data, r.rowsAdded + r.rowsUpdated,
              pl(r.rowsAdded + r.rowsUpdated, 'row synced', 'rows synced', 'ligne synchronisée', 'lignes synchronisées'), tr('Data not sent')),
        ]),
        const SizedBox(height: 6),
      ],
      if (r != null && r.backups.isNotEmpty)
        line(Icons.inventory_2_outlined, p.added,
            ok ? tr('Backup made first: {files}', {'files': r.backups.join(' + ')}) : tr('Backup made first: {files}. The Backups tab puts it back.', {'files': r.backups.join(' + ')})),
      if (r != null && r.zip.isNotEmpty) line(Icons.folder_zip_outlined, p.added, tr('Backup before the update: {file}', {'file': r.zip.split(RegExp(r'[\\/]')).last})),
      if (r != null && r.missingAfter > 0)
        line(Icons.warning_amber_rounded, p.removed, tr('Database: {n} table(s) or column(s) still missing after the migrations.', {'n': r.missingAfter})),
      if (r != null && r.git.isNotEmpty) line(Icons.cloud_done_outlined, p.added, tr('Sent to GitHub: {what}', {'what': r.git})),
      if (r != null && r.gitError.isNotEmpty) line(Icons.cloud_off_outlined, p.changed, tr('Not sent to GitHub: {error}', {'error': r.gitError})),
      const SizedBox(height: 20),
      Row(children: [
        Expanded(child: Text(ok ? tr('The details are on the page of the target.') : tr('The activity log shows where it stopped.'), style: ty.small)),
        const SizedBox(width: 12),
        FilledButton(key: const ValueKey('deploy-end-ok'), autofocus: true, onPressed: onClose, child: Text(tr('OK'))),
      ]),
    ]);
  }
}

/// A past deployment, in a dialog.
Future<void> showResult(BuildContext context, DeployResult r) => showDialog(
      context: context,
      barrierColor: Colors.black.withValues(alpha: .35),
      builder: (ctx) {
        final size = MediaQuery.sizeOf(ctx);
        return Dialog(
          insetPadding: const EdgeInsets.all(20),
          backgroundColor: Palette.of(ctx).bg,
          child: SizedBox(
            width: size.width < 1240 ? size.width - 40 : 1200,
            height: size.height * .86,
            child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(20, 4, 20, 20), child: ResultView(r, onClose: () => Navigator.pop(ctx))),
          ),
        );
      },
    );
