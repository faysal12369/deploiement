// Export, import and files of a target. Everything here is about the target (its database and its project folder),
// never about this app: the agent, its private folder and the settings that hold secrets stay out of a backup.
part of 'operations.dart';

/// What a backup would do to a target, checked and measured by its agent: nothing has been changed yet.
class RestorePlan {
  RestorePlan(this.r, {required this.uploaded, this.source = ''});
  final Map<String, dynamic> r;
  final List<String> uploaded; // the files sent to the target for this restoration, removed at the end
  final String source;

  String get id => '${r['id']}';
  bool get valid => r['valid'] == true;
  bool get hasDb => r['has_db'] == true;
  bool get hasFiles => r['has_files'] == true;
  Map<String, dynamic> _map(Object? x) => ((x as Map?) ?? {}).cast<String, dynamic>();
  Map<String, dynamic> get manifest => _map(r['manifest'] is Map ? r['manifest'] : null);
  Map<String, dynamic> get db => _map(r['db'] is Map ? r['db'] : null);
  List<Map<String, dynamic>> get problems => [for (final x in (r['problems'] as List? ?? [])) _map(x)];
  List<Map<String, dynamic>> get warnings => [for (final x in (r['warnings'] as List? ?? [])) _map(x)];
  List<Map<String, dynamic>> get tables => [for (final x in (db['tables'] as List? ?? [])) _map(x)];
  List<String> get onlyTarget => [for (final x in (db['only_target'] as List? ?? [])) x is Map ? '${x['name'] ?? x}' : '$x'];
  Map<String, int> get counts => _counts(_map(r['files'])['count']);
  int count(String state) => counts[state] ?? 0;

  /// (path, state, size in the backup, size on the target, date on the target)
  List<(String, String, int, int?, String?)> get list => [
        for (final x in (_map(r['files'])['list'] as List? ?? []))
          ('${(x as List)[0]}', '${x[1]}', (x[2] as num).toInt(), (x[3] as num?)?.toInt(), x[4] as String?),
      ];
  int get replacedRows => tables.fold(0, (n, t) => n + ((t['rows_now'] as num?)?.toInt() ?? 0));

  /// A problem of the check, in words.
  static String problem(Map<String, dynamic> x) {
    final items = [for (final i in (x['items'] as List? ?? [])) '$i'];
    final n = (x['count'] as num?)?.toInt() ?? items.length;
    final list = '${items.take(5).join(', ')}${n > 5 ? '…' : ''}';
    return switch ('${x['code']}') {
      'unreadable' => tr('The archive cannot be read: it is cut or damaged.'),
      'too_many' => tr('Too many files in the archive.'),
      'unsafe_path' => tr('Paths that leave the project folder: {list}', {'list': list}),
      'unsafe_name' => tr('File names the target refuses: {list}', {'list': list}),
      'link' => tr('Symbolic links in the archive: {list}', {'list': list}),
      'encrypted' => tr('Encrypted files in the archive: {list}', {'list': list}),
      'duplicate' => tr('The same path twice in the archive: {list}', {'list': list}),
      'bomb' => tr('The archive unpacks to an abnormal size: {list}', {'list': list}),
      'disk' => tr('Not enough room on the disk of the target: {list}', {'list': list}),
      'no_manifest' => tr('Not a backup made by Déploiement: manifest.json or checksums.txt is missing.'),
      'version' => tr('Backup made by a newer version of Déploiement: update the app first.'),
      'size' => tr('The size of the archive is not the one of its manifest: it is cut or was changed.'),
      'missing' => tr('Files of the list are missing in the archive: {list}', {'list': list}),
      'unexpected' => tr('Files that are not in its list: {list}', {'list': list}),
      'damaged' => tr('Damaged files (their checksum differs): {list}', {'list': list}),
      'blocked' => tr('These files cannot be put on the target (a link, a folder or a file is in the way): {list}', {'list': list}),
      'sql_refused' => tr('SQL that a restoration never runs (another database, users, server settings, files): {list}', {'list': list}),
      'no_table' => tr('The database copy creates no table.'),
      'rows_without_table' => tr('Rows for tables the copy does not create: {list}', {'list': list}),
      'drops_other' => tr('The copy deletes things it does not create again: {list}', {'list': list}),
      'collation' => tr('Text encodings this database server does not know: {list}', {'list': list}),
      'packet' => tr('A row is bigger than what the database server accepts (max_allowed_packet): {list}', {'list': list}),
      'letter_case' => tr('Table names that differ only by capitals, which this server cannot hold: {list}', {'list': list}),
      'engine' => tr('Made by another database server or a newer version: {list}. The restoration can be refused; the recovery point is then put back.', {'list': list}),
      final c => '$c: $list',
    };
  }
}

/// How a restoration ended.
class RestoreResult {
  RestoreResult(this.r);
  final Map<String, dynamic> r;
  bool get restored => r['restored'] == true;
  bool get rolledBack => r['rolled_back'] == true;
  bool get untouched => r['untouched'] == true;

  /// Neither restored nor put back: the target needs a hand.
  bool get stuck => !restored && !rolledBack && !untouched;
  String get run => '${r['run'] ?? r['id'] ?? ''}';
  Map<String, dynamic> _map(Object? x) => x is Map ? x.cast<String, dynamic>() : {};
  Map<String, dynamic> get db => _map(r['db']);
  Map<String, dynamic> get files => _map(r['files']);
  Map<String, dynamic> get recovery => _map(r['recovery']);
  Map<String, dynamic> get failure => _map(r['failure']);
  List<String> get recoveryFiles => [for (final k in ['db', 'files']) if ('${recovery[k] ?? ''}'.isNotEmpty) '${recovery[k]}'];

  /// Differences between what was in the backup and what is on the target afterwards (empty: all there).
  List<String> get differences => [
        for (final x in (db['missing'] as List? ?? [])) tr('Missing after the restoration: {x}', {'x': '$x'}),
        for (final x in (db['rows_differ'] as List? ?? [])) tr('Not the same number of rows: {x}', {'x': x is Map ? tr('{table}: {n} instead of {expected}', {'table': x['table'], 'n': x['rows'], 'expected': x['expected']}) : '$x'}),
        for (final x in (db['orphans'] as List? ?? [])) tr('Rows whose linked row does not exist: {x}', {'x': x is Map ? '${x['table']}.${x['column']} → ${x['references']} (${x['rows']})' : '$x'}),
      ];
}

extension CibleOperations on Operations {
  /// The agent, set up and up to date; refused when it is too old for this.
  Future<Map<String, dynamic>> _cible(AgentClient a, Target t, String feature) async {
    await _configure(a, t);
    final st = await _status(a, t);
    if (!Operations.features(st).contains(feature)) {
      throw AgentError(tr('The agent on "{name}" is too old for this: copy it again once (More › Save the agent to a file).', {'name': t.name}));
    }
    return st;
  }

  void _restoreStep(Map<String, dynamic> s) =>
      _step({...s, 'phase': switch ('${s['phase']}') { 'db' => 'load', 'files' => 'put_files', final x => x }});

  void _step(Map<String, dynamic> s) {
    final n = (s['n'] as num?)?.toInt() ?? 0, total = (s['total'] as num?)?.toInt() ?? 0;
    final bytes = (s['bytes'] as num?)?.toInt();
    final part = total <= 0 ? null : (n / total).clamp(0, 1).toDouble();
    final of = {'n': fmtInt(n), 'total': fmtInt(total)};
    log.progress(
        switch ('${s['phase']}') {
          'db' => tr('Database: table {n} of {total}', of),
          'files' => tr('Files: {n} of {total}', of),
          'verify' => tr('Check of the archive: {n} of {total}', of),
          'scan' => tr('Check of the SQL: {n} %', of),
          'save_db' => tr('Recovery point, database: table {n} of {total}', of),
          'save_files' => tr('Recovery point, files: {n} of {total}', of),
          'load' => tr('Loading the database: {n} %', of),
          'put_files' => tr('Putting the files in place: {n} of {total}', of),
          'undo_db' => tr('Putting the database back: {n} %', of),
          'undo_files' => tr('Putting the files back: {n} of {total}', of),
          final x => '$x: ${of['n']} / ${of['total']}',
        } +
            (bytes == null ? '' : '  ·  ${fileSize(bytes)}'),
        part);
  }

  void _bytes(String what, int done, int total) => log.sending(what, done, total, down: true);

  /// A backup of the target on this PC. "zip": its database and its files with a manifest and checksums; "sql": its
  /// database alone. The target is only read; what was prepared there is removed at the end. A failure is recorded.
  Future<BackupRecord> exportCible(Project pr, Target t, String format) async {
    final library = BackupLibrary(settings);
    final began = DateTime.now();
    final refused = BackupLibrary.refuse(library.root.path);
    if (refused != null) throw AgentError('${library.root.path}: $refused');
    final dest = library.free(t, began, format);
    final sheet = <String, dynamic>{
      'id': '${stamp(began, seconds: true)}-${randomHex(4)}', 'name': p.basename(dest.path), 'format': format, 'date': began.toIso8601String(),
      'target_id': t.id, 'cible': t.name, 'project': pr.name, 'environment': t.environment, 'url': t.baseUrl,
    };
    double seconds() => DateTime.now().difference(began).inMilliseconds / 1000;
    final part = File('${dest.path}.part');
    try {
      return await _with(t, (a) async {
        log.step(format == 'sql'
            ? tr('Export of the database of "{name}" (.sql)', {'name': t.name})
            : tr('Complete export of "{name}" (.zip: database and files)', {'name': t.name}));
        log.plan(const [Stage.prepare, Stage.download, Stage.check]);
        final st = await _cible(a, t, 'export');
        final db = (st['db'] as Map?)?.cast<String, dynamic>() ?? {};
        if (db['ok'] != true) {
          if (format == 'sql') throw AgentError(tr('No database: {error}', {'error': db['error'] ?? '?'}));
          log.warn(tr('The target has no database the agent can read: only its files are exported.'));
        }
        final job = randomHex(16);
        try {
          log.info(tr('The target prepares its backup; nothing is changed there…'));
          final r = await a.loop(
              'export',
              {
                'job': job,
                'format': format,
                if (format == 'zip') 'exclude': t.backupExclude,
                if (db['ok'] != true) 'db': false,
                'info': {'cible': t.name, 'project': pr.name, 'cible_id': t.id, 'url': t.baseUrl, 'environment': t.environment, 'manager_version': appVersion},
              },
              log.progress,
              onStep: _step);
          final size = (r['size'] as num).toInt();
          log.ok([
            if (r['tables'] != null) pl((r['tables'] as num).toInt(), '{n} table', '{n} tables', '{n} table', '{n} tables'),
            if (r['rows'] != null) pl((r['rows'] as num).toInt(), '{n} row', '{n} rows', '{n} ligne', '{n} lignes'),
            if (r['files'] != null) pl((r['files'] as num).toInt(), '{n} file', '{n} files', '{n} fichier', '{n} fichiers'),
            fileSize(size),
          ].join('  ·  '));
          log.at(Stage.download);
          log.info(tr('Download to this PC…'));
          await a.download('${r['file']}', part, log.progress, params: {'job': '${r['id'] ?? job}'}, onBytes: (n, total) => _bytes(tr('Download'), n, total));
          log.at(Stage.check);
          if ('${await sha256.bind(part.openRead()).first}' != '${r['sha256']}') throw AgentError(tr('The backup arrived damaged (its checksum differs): export again.'));
          if (format == 'sql') {
            await part.openRead().transform(gzip.decoder).pipe(dest.openWrite());
            part.deleteSync();
          } else {
            part.renameSync(dest.path);
          }
          final unread = [for (final x in (r['failed'] as List? ?? [])) x is List ? '${x[0]}' : (x is Map ? '${x['path']}' : '$x')];
          final notes = [for (final x in (r['warnings_db'] as List? ?? [])) '$x', for (final x in unread.take(50)) tr('Could not be read on the target: {path}', {'path': x})];
          final rec = library.write(dest, {
            ...sheet,
            'status': notes.isEmpty ? BackupStatus.done.name : BackupStatus.incomplete.name,
            'size': dest.lengthSync(),
            'sha256': format == 'sql' ? '${await sha256.bind(dest.openRead()).first}' : '${r['sha256']}',
            'tables': r['tables'], 'rows': r['rows'], 'files': r['files'], 'bytes': r['bytes'],
            if (r['objects'] is Map) 'objects': r['objects'],
            if (db['ok'] == true) 'database': {'name': db['name'], 'version': db['version'], 'host': db['host']},
            'excluded': [for (final x in (r['excluded'] as List? ?? [])) if (x is List) [x[0], x[1]]],
            if (r['excluded_count'] is Map) 'excluded_count': r['excluded_count'],
            if (notes.isNotEmpty) 'warnings': notes,
            'seconds': seconds(),
          });
          for (final w in notes.take(20)) {
            log.warn(w);
          }
          log.ok(tr('Backup on this PC: {path} ({size}), checksum verified.', {'path': dest.path, 'size': fileSize(rec.size)}));
          return rec;
        } finally {
          try {
            await a.call('job_delete', {'id': job});
          } catch (_) {} // removed by the agent itself after two days
        }
      });
    } catch (e) {
      for (final f in [part, dest]) {
        if (f.existsSync()) f.deleteSync();
      }
      if (e is! Cancelled) library.write(dest, {...sheet, 'status': BackupStatus.failed.name, 'error': '$e', 'seconds': seconds()});
      rethrow;
    }
  }

  /// Checks a backup for a target and measures what it would change. [local]: a .zip, .sql or .sql.gz of this PC, sent
  /// to the target first; else [db] / [files]: backups that are already there. Nothing is changed.
  Future<RestorePlan> checkRestore(Target t, {File? local, String? db, String? files}) => _with(t, (a) async {
        log.step(tr('Check of a backup for "{name}"', {'name': t.name}));
        await _cible(a, t, 'restore');
        final sent = <String>[];
        final Map<String, dynamic> params;
        if (local != null) {
          final n = local.path.toLowerCase();
          final ext = n.endsWith('.zip') ? 'zip' : (n.endsWith('.sql.gz') ? 'sql.gz' : (n.endsWith('.sql') ? 'sql' : ''));
          if (ext.isEmpty) throw AgentError(tr('Only .zip and .sql files can be restored.'));
          final name = 'restore-${stamp(DateTime.now(), seconds: true)}-${randomHex(4)}.$ext';
          log.info(tr('Sending the backup ({mb}) by {transport}…', {'mb': mb(local.lengthSync()), 'transport': t.transport.label}));
          await _withSender(t, (s) => s.deliver(a, local, name, log.progress, onBytes: (n, total) => log.sending(p.basename(local.path), n, total)));
          sent.add(name);
          params = {'file': name};
        } else {
          params = {'folder': 'backups', 'file': ?db, 'files': ?files};
        }
        try {
          log.info(tr('The target checks the backup; nothing is changed…'));
          final plan = RestorePlan(await a.loop('restore_check', {...params, 'job': randomHex(16)}, log.progress, onStep: _step),
              uploaded: sent, source: local != null ? p.basename(local.path) : [?db, ?files].join(' + '));
          if (plan.valid) {
            log.ok(tr('Valid backup: it can be restored on "{name}".', {'name': t.name}));
          } else {
            for (final x in plan.problems) {
              log.error(RestorePlan.problem(x));
            }
            log.warn(tr('Backup refused: nothing was changed on the target.'));
          }
          return plan;
        } catch (_) {
          for (final f in sent) {
            await a.call('delete', {'file': f, 'folder': 'packages'}).catchError((_) => <String, dynamic>{});
          }
          rethrow;
        }
      });

  /// Removes from the target what a check left there (the backup sent, the work folder).
  Future<void> dropRestore(Target t, RestorePlan plan, {String? run}) => _with(t, (a) async {
        for (final f in plan.uploaded) {
          await a.call('delete', {'file': f, 'folder': 'packages'});
        }
        await a.call('job_delete', {'id': plan.id});
      });

  /// Restores a checked backup. The agent first makes a recovery point (the database, and the files about to be
  /// replaced), and puts it back by itself when anything fails.
  Future<RestoreResult> runRestore(Target t, RestorePlan plan, {required bool db, required bool files, bool overwrite = false, bool dropExtra = false}) => _with(t, (a) async {
        log.step(tr('Restoring "{name}"', {'name': t.name}));
        log.info(tr('A recovery point is made first.'));
        final r = RestoreResult(await a.loop(
            'restore_run', {'check': plan.id, 'db': db, 'files': files, 'conflicts': overwrite ? 'overwrite' : 'skip', 'drop_extra': dropExtra, 'confirmed': true}, log.progress,
            onStep: _restoreStep));
        _describeRestore(t, r);
        return r;
      });

  void _describeRestore(Target t, RestoreResult r) {
    if (r.recoveryFiles.isNotEmpty) log.info(tr('Recovery point kept on the target: {files}.', {'files': r.recoveryFiles.join(', ')}));
    if (r.restored) {
      if (r.db.isNotEmpty) log.ok(tr('Database restored: {tables} tables.', {'tables': r.db['tables']}));
      if (r.files.isNotEmpty) {
        log.ok(tr('Files restored: {written} replaced, {created} added, {kept} kept as they were.',
            {'written': r.files['written'], 'created': r.files['created'], 'kept': r.files['kept']}));
      }
      for (final d in r.differences) {
        log.warn(d);
      }
      t.lastAction = tr('Restored {date}', {'date': Operations.now()});
    } else {
      log.error('${r.failure['message'] ?? tr('The restoration did not finish.')}');
      if (r.untouched) log.ok(tr('Nothing was changed on the target.'));
      if (r.rolledBack) log.ok(tr('The recovery point was put back: the target is as it was before.'));
      if (r.stuck) log.error(tr('The recovery point could not be put back: {error}', {'error': r.failure['undo'] ?? '?'}));
    }
  }

  /// Puts back what a restoration replaced (also one that was cut halfway).
  Future<RestoreResult> undoRestore(Target t, String run) => _with(t, (a) async {
        log.step(tr('Putting "{name}" back as it was before the restoration', {'name': t.name}));
        await _cible(a, t, 'restore');
        final r = RestoreResult(await a.loop('restore_undo', {'run': run}, log.progress, onStep: _restoreStep));
        if (r.stuck) {
          log.error(tr('The recovery point could not be put back: {error}', {'error': r.failure['undo'] ?? '?'}));
        } else {
          log.ok(tr('The recovery point was put back: the target is as it was before.'));
          t.lastAction = tr('Restoration undone {date}', {'date': Operations.now()});
        }
        return r;
      });

  /// A backup kept on the target, made before a change or by hand ("Back up now").
  Future<void> backup(Target t) => _with(t, (a) async {
        log.step(tr('Backup of "{name}" (database and files), kept on the target', {'name': t.name}));
        await _configure(a, t);
        final st = await a.require('status');
        final b = await a.loop('backup', {'db': (st['db'] as Map?)?['ok'] == true, 'files': true}, log.progress, onStep: _step);
        final f = (b['files'] as List).cast<String>();
        final z = (b['sizes'] as List? ?? []).cast<num>();
        for (var i = 0; i < f.length; i++) {
          log.ok('${f[i]}${i < z.length ? ' (${mb(z[i].toInt())})' : ''}');
        }
        log.info(tr('The 6 latest backups of each kind are kept on the target, in its private folder.'));
      });

  /// The backups kept on the target, newest first.
  Future<List<Map<String, dynamic>>> backups(Target t) => _with(t, (a) async {
        final l = await a.require('list');
        return (l['files'] as List).cast<Map>().map((m) => m.cast<String, dynamic>()).where((m) => m['folder'] == 'backups').toList();
      });

  Future<void> deleteTargetBackup(Target t, String name) => _with(t, (a) async {
        final r = await a.require('delete', {'file': name, 'folder': 'backups'});
        if (r['ok'] == true) log.ok(tr('Deleted from the target: {file}', {'file': name}));
      });

  Future<void> downloadTargetBackup(Target t, String name, File dest) => _with(t, (a) async {
        log.step(tr('Downloading {file}…', {'file': name}));
        await a.download(name, dest, log.progress, onBytes: (n, total) => _bytes(name, n, total));
        log.ok(tr('Saved: {path}', {'path': dest.path}));
      });

  /// Backups of the target put back in one go, without the screens: checked, then restored with the files replaced.
  Future<void> restore(Target t, {String? db, String? files}) async {
    final plan = await checkRestore(t, db: db, files: files);
    if (!plan.valid) throw AgentError(plan.problems.map(RestorePlan.problem).join('\n'));
    final r = await runRestore(t, plan, db: db != null, files: files != null, overwrite: true);
    if (!r.restored) throw AgentError('${r.failure['message']}\n${r.stuck ? tr('The recovery point could not be put back: {error}', {'error': r.failure['undo'] ?? '?'}) : tr('Nothing was changed on the target.')}');
  }

  // -------------------------------------------------------------------------------------------------------------------
  //  Files of the target
  // -------------------------------------------------------------------------------------------------------------------

  /// The agent made ready once, before the file manager talks to it.
  Future<void> openFiles(Target t) => _with(t, (a) => _cible(a, t, 'fs'));

  /// One request of the file manager: "fs_list", "fs_move"… (assets/agent/deploy-agent.php).
  Future<Map<String, dynamic>> fs(Target t, String action, [Map<String, dynamic> params = const {}]) => _with(t, (a) async {
        final r = await a.call(action, params);
        if (r['ok'] != true && r['code'] != 'exists') throw AgentError('${r['message']}', response: r);
        return r;
      });

  /// A file of this PC into a folder of the target. false: a file has this name and [replace] is not set.
  Future<bool> sendFile(Target t, File local, String to, {bool replace = false, void Function(int done, int total)? onBytes}) => _with(t, (a) async {
        final name = 'fs-${randomHex(8)}.bin';
        await _withSender(t, (s) => s.deliver(a, local, name, log.progress, onBytes: onBytes));
        final r = await a.call('fs_put', {'file': name, 'to': to, 'replace': replace});
        if (r['ok'] != true && r['code'] != 'exists') throw AgentError('${r['message']}', response: r);
        return r['ok'] == true;
      });

  Future<void> fetchFile(Target t, String path, File dest, {void Function(int done, int total)? onBytes}) =>
      _with(t, (a) => a.download(p.posix.basename(path), dest, log.progress, action: 'fs_download', params: {'path': path}, onBytes: onBytes));

  /// Several files or folders of the target as one ZIP.
  Future<void> fetchSelection(Target t, List<String> paths, File dest) => _with(t, (a) async {
        final job = randomHex(16);
        try {
          final r = await a.loop('export', {'job': job, 'format': 'files', 'select': paths, 'db': false}, log.progress, onStep: _step);
          await a.download('${r['file']}', dest, log.progress, params: {'job': '${r['id'] ?? job}'}, onBytes: (n, total) => _bytes(tr('Download'), n, total));
        } finally {
          try {
            await a.call('job_delete', {'id': job});
          } catch (_) {}
        }
      });
}
