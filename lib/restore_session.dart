// A restoration being prepared: what to restore, where, what the checks found, what was chosen, how it ended.
import 'dart:io';

import 'package:path/path.dart' as p;

import 'backup_library.dart';
import 'models.dart';
import 'operations.dart';

enum RestoreMode { full, database, files }

class RestoreSession {
  RestoreSession(this.target, {this.record, this.file, this.remoteDb, this.remoteFiles}) {
    file ??= record?.file;
  }
  final Target target;
  BackupRecord? record; // from the history of this PC
  File? file; // any .zip or .sql of this PC
  final String? remoteDb, remoteFiles; // backups already on the target

  BackupInspection? inspection;
  RestorePlan? plan;
  RestoreResult? result;

  RestoreMode mode = RestoreMode.full;
  bool overwrite = false; // files that differ: false = those of the target are kept
  bool dropExtra = false; // tables that are not in the backup: false = kept

  bool get remote => remoteDb != null || remoteFiles != null;
  bool get chosen => remote || file != null;
  String get name => remote ? [?remoteDb, ?remoteFiles].join(' + ') : (file == null ? '' : p.basename(file!.path));

  bool get db => plan != null && plan!.hasDb && mode != RestoreMode.files;
  bool get files => plan != null && plan!.hasFiles && mode != RestoreMode.database;

  /// The backup says it comes from another target.
  Map<String, dynamic>? get otherCible {
    final c = (plan?.manifest['cible'] ?? inspection?.manifest['cible']) as Map?;
    final id = '${c?['id'] ?? record?.targetId ?? ''}';
    return id.isEmpty || id == target.id ? null : {'name': '${c?['name'] ?? record?.cible ?? ''}', 'project': '${c?['project'] ?? record?.project ?? ''}'};
  }

  void choose({BackupRecord? record, File? file}) {
    this.record = record;
    this.file = file ?? record?.file;
    inspection = null;
    plan = null;
    result = null;
    mode = RestoreMode.full;
    overwrite = dropExtra = false;
  }
}
