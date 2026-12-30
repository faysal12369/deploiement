// The backups of the targets kept on this PC: one folder per target, one .json next to each backup (what it holds, its
// SHA-256, how it went — also for an export that failed). No password is ever written there.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'format.dart';
import 'i18n.dart';
import 'models.dart';
import 'zip_reader.dart';

enum BackupStatus { done, incomplete, failed }

class BackupRecord {
  BackupRecord(this.json, this.sheet);

  /// What is written in the .json.
  final Map<String, dynamic> json;
  final File sheet;

  String get id => '${json['id']}';
  String get name => '${json['name']}';
  String get format => '${json['format']}'; // sql | zip
  String get targetId => '${json['target_id'] ?? ''}';
  String get cible => '${json['cible'] ?? ''}';
  String get project => '${json['project'] ?? ''}';
  String get environment => '${json['environment'] ?? ''}';
  String get url => '${json['url'] ?? ''}';
  DateTime get date => DateTime.tryParse('${json['date']}') ?? DateTime.fromMillisecondsSinceEpoch(0);
  int get size => _int('size') ?? 0;
  int? get tables => _int('tables');
  int? get rows => _int('rows');
  int? get files => _int('files');
  double get seconds => (json['seconds'] as num?)?.toDouble() ?? 0;
  String get sha => '${json['sha256'] ?? ''}';
  String get error => '${json['error'] ?? ''}';
  List<String> get warnings => [for (final w in (json['warnings'] as List? ?? [])) '$w'];
  Map<String, dynamic> get database => ((json['database'] as Map?) ?? {}).cast<String, dynamic>();
  Map<String, int> get excludedCount => {for (final e in ((json['excluded_count'] as Map?) ?? {}).entries) '${e.key}': (e.value as num).toInt()};
  List<(String, String)> get excluded => [for (final e in (json['excluded'] as List? ?? [])) ('${(e as List)[0]}', '${e[1]}')];
  BackupStatus get status => BackupStatus.values.firstWhere((s) => s.name == json['status'], orElse: () => BackupStatus.failed);

  File get file => File(p.join(sheet.parent.path, name));
  bool get present => status != BackupStatus.failed && file.existsSync();
  int? _int(String k) => (json[k] as num?)?.toInt();
}

class BackupLibrary {
  BackupLibrary(this.settings);
  final AppSettings settings;

  Directory get root => Directory(settings.backupFolder.trim().isEmpty ? Store.backups : settings.backupFolder.trim());

  /// Why a folder cannot keep backups: null when it can. A folder a web server publishes is refused: the backups hold
  /// the whole database.
  static String? refuse(String folder) {
    if (!p.isAbsolute(folder)) return tr('Choose a folder on this PC.');
    final parts = p.split(p.normalize(folder)).map((x) => x.toLowerCase()).toSet();
    if (parts.intersection(const {'htdocs', 'www', 'wwwroot', 'public_html', 'public', 'html'}).isNotEmpty) {
      return tr('This folder can be published by a web server: choose another one, a backup holds the whole database.');
    }
    try {
      Directory(folder).createSync(recursive: true);
      File(p.join(folder, '.write-test'))
        ..writeAsStringSync('ok')
        ..deleteSync();
    } catch (_) {
      return tr('This folder cannot be written.');
    }
    return null;
  }

  Directory folderOf(Target t) => Directory(p.join(root.path, '${safeName(t.name)}-${t.id}'));

  /// Newest first. [target]: only those of this target.
  List<BackupRecord> list({Target? target}) {
    final out = <BackupRecord>[];
    if (!root.existsSync()) return out;
    for (final d in root.listSync().whereType<Directory>()) {
      if (target != null && !d.path.endsWith('-${target.id}')) continue;
      final List<FileSystemEntity> inside;
      try {
        inside = d.listSync();
      } catch (_) {
        continue;
      }
      for (final f in inside.whereType<File>().where((f) => f.path.endsWith('.json'))) {
        try {
          final r = BackupRecord((jsonDecode(f.readAsStringSync()) as Map).cast<String, dynamic>(), f);
          if (r.name == p.basename(r.name) && (target == null || r.targetId == target.id)) out.add(r);
        } catch (_) {}
      }
    }
    out.sort((a, b) => b.date.compareTo(a.date));
    return out;
  }

  /// CIBLE_BACKUP_2026-12-30.zip, then CIBLE_BACKUP_2026-12-30_2.zip…
  File free(Target t, DateTime d, String ext) {
    final dir = folderOf(t)..createSync(recursive: true);
    for (var i = 1;; i++) {
      final f = File(p.join(dir.path, 'CIBLE_BACKUP_${d.year}-${two(d.month)}-${two(d.day)}${i == 1 ? '' : '_$i'}.$ext'));
      if (!f.existsSync() && !File('${f.path}.json').existsSync()) return f;
    }
  }

  BackupRecord write(File backup, Map<String, dynamic> json) {
    final sheet = File('${backup.path}.json')..parent.createSync(recursive: true);
    final tmp = File('${sheet.path}.tmp')..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(json));
    tmp.renameSync(sheet.path);
    return BackupRecord(json, sheet);
  }

  /// The backup and its sheet, nothing else.
  void delete(BackupRecord r) {
    if (r.name == p.basename(r.name) && r.file.existsSync()) r.file.deleteSync();
    if (r.sheet.existsSync()) r.sheet.deleteSync();
  }

  /// The file is still the one that was exported.
  static Future<bool> intact(BackupRecord r) async => '${await sha256.bind(r.file.openRead()).first}' == r.sha;
}

/// What a backup file holds, read on this PC before anything is sent to a target. The target checks it all again.
class BackupInspection {
  BackupInspection(this.file, this.format);
  final File file;
  final String format; // zip | sql | sql.gz
  final problems = <String>[];
  Map<String, dynamic> manifest = {}, info = {};
  final entries = <ZipEntry>[];
  int tables = 0, inserts = 0; // of a .sql: counted from its text
  bool get ok => problems.isEmpty;
  bool get own => manifest['format'] == 'cible-backup';
  Map<String, dynamic> get cible => ((manifest['cible'] as Map?) ?? {}).cast<String, dynamic>();
  Map<String, dynamic> get source => ((manifest['source'] as Map?) ?? {}).cast<String, dynamic>();
  Map<String, dynamic> get database => ((manifest['database'] as Map?) ?? {}).cast<String, dynamic>();

  static final _bad = RegExp(r'(^|/)\.\.?(/|$)|^/|\\|^[A-Za-z]:|[\x00-\x1f]');

  /// [checksums]: every file inside is read and compared with checksums.txt.
  static Future<BackupInspection> of(File f, {bool checksums = true, void Function(int done, int total)? progress}) async {
    final n = f.path.toLowerCase();
    final r = BackupInspection(f, n.endsWith('.zip') ? 'zip' : (n.endsWith('.sql.gz') ? 'sql.gz' : 'sql'));
    if (!f.existsSync()) {
      r.problems.add(tr('The file is no longer there.'));
    } else if (f.lengthSync() == 0) {
      r.problems.add(tr('The file is empty.'));
    } else if (r.format == 'zip') {
      await r._zip(checksums, progress);
    } else if (n.endsWith('.sql') || n.endsWith('.sql.gz')) {
      await r._sql();
    } else {
      r.problems.add(tr('Only .zip and .sql files can be restored.'));
    }
    return r;
  }

  Future<void> _zip(bool checksums, void Function(int, int)? progress) async {
    final ZipReader z;
    try {
      z = await ZipReader.open(file);
    } catch (_) {
      problems.add(tr('This is not a ZIP, or the file is cut or damaged.'));
      return;
    }
    entries.addAll(z.entries);
    final bad = [for (final e in entries) if (e.link || e.encrypted || _bad.hasMatch(e.name)) e.name];
    if (bad.isNotEmpty) problems.add(tr('Refused: the archive holds paths that leave its folder, links or encrypted files ({list}).', {'list': bad.take(3).join(', ')}));
    final m = z['manifest.json'], c = z['checksums.txt'];
    if (m == null || c == null) {
      problems.add(tr('Not a backup made by Déploiement: manifest.json or checksums.txt is missing.'));
      return;
    }
    if (bad.isNotEmpty) return;
    try {
      manifest = (jsonDecode(await z.text(m)) as Map).cast<String, dynamic>();
      final i = z['database/database_info.json'];
      if (i != null) info = (jsonDecode(await z.text(i)) as Map).cast<String, dynamic>();
      if (!own) problems.add(tr('Not a backup made by Déploiement: manifest.json is of another kind.'));
      if (!checksums || problems.isNotEmpty) return;
      final want = <String, String>{};
      for (final l in const LineSplitter().convert(await z.text(c, max: 512 * 1024 * 1024))) {
        if (l.length > 66) want[l.substring(66)] = l.substring(0, 64);
      }
      final files = [for (final e in entries) if (!e.folder && e.name != 'checksums.txt') e];
      final damaged = <String>[for (final k in want.keys) if (z.entries.length < 200 && z[k] == null) k];
      for (final (n, e) in files.indexed) {
        String? sum;
        try {
          sum = await z.sha(e);
        } catch (_) {}
        if (sum == null || want[e.name] != sum) damaged.add(e.name);
        if (n % 25 == 0) progress?.call(n, files.length);
      }
      if (files.length != want.length && damaged.isEmpty) damaged.add('checksums.txt');
      if (damaged.isNotEmpty) {
        final n = pl(damaged.length, '{n} file of the archive is missing or damaged', '{n} files of the archive are missing or damaged',
            '{n} fichier de l\'archive est absent ou abîmé', '{n} fichiers de l\'archive sont absents ou abîmés');
        problems.add('$n (${damaged.take(3).join(', ')}).');
      }
    } catch (_) {
      problems.add(tr('This is not a ZIP, or the file is cut or damaged.'));
    }
  }

  static final _create = RegExp(r'^\s*CREATE\s+TABLE\s', caseSensitive: false), _insert = RegExp(r'^\s*(INSERT|REPLACE)\s', caseSensitive: false);

  Future<void> _sql() async {
    try {
      final raw = format == 'sql.gz' ? file.openRead().transform(gzip.decoder) : file.openRead();
      var first = true;
      await for (final l in raw.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter())) {
        if (first && l.contains('\x00')) {
          problems.add(tr('This is not a text file of SQL.'));
          return;
        }
        first = false;
        final s = l.length > 40 ? l.substring(0, 40) : l;
        if (_create.hasMatch(s)) tables++;
        if (_insert.hasMatch(s)) inserts++;
      }
      if (tables == 0) problems.add(tr('No table in this file: nothing to restore.'));
    } catch (_) {
      problems.add(tr('The file cannot be read: it is cut or damaged.'));
    }
  }
}
