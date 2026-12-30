// The Windows dialogs — the Explorer's own window, with its address bar, search and favourites — opened by the runner
// (windows/runner/shell_dialogs.cpp): no Flutter plugin, so building the app does not need Windows "Developer Mode".
// Where the runner does not answer, PowerShell opens them.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

const _shell = MethodChannel('deploiement/shell');

String _q(String s) => "'${s.replaceAll("'", "''")}'";

/// Tests answer the dialogs instead of a person: each dialog takes the next answer (null or none left = Cancel).
List<String?>? testAnswers;

Future<List<String>> _pick(String kind, {String? title, String? folder, String? name, String? filter}) async {
  final answers = testAnswers;
  if (answers != null) {
    final a = answers.isEmpty ? null : answers.removeAt(0);
    return a == null ? const [] : _lines(a);
  }
  final start = folder == null || folder.trim().isEmpty || !Directory(folder.trim()).existsSync() ? null : folder.trim().replaceAll('/', r'\');
  try {
    final r = await _shell.invokeListMethod<String>('pick', {'kind': kind, 'title': ?title, 'folder': ?start, 'name': ?name, 'filter': ?filter});
    return r ?? const [];
  } on MissingPluginException {
    return _powershell(kind, title: title, folder: start, name: name, filter: filter);
  } on PlatformException {
    return _powershell(kind, title: title, folder: start, name: name, filter: filter);
  }
}

List<String> _lines(String s) => [for (final l in s.split(RegExp(r'\r?\n'))) if (l.trim().isNotEmpty) l.trim()];

Future<List<String>> _powershell(String kind, {String? title, String? folder, String? name, String? filter}) async {
  final type = switch (kind) { 'folder' => 'FolderBrowserDialog', 'save' => 'SaveFileDialog', _ => 'OpenFileDialog' };
  final body = [
    '\$d = New-Object System.Windows.Forms.$type',
    if (title != null) '\$d.${kind == 'folder' ? 'Description' : 'Title'} = ${_q(title)}',
    if (folder != null) '\$d.${kind == 'folder' ? 'SelectedPath' : 'InitialDirectory'} = ${_q(folder)}',
    if (name != null) '\$d.FileName = ${_q(name)}',
    if (filter != null) '\$d.Filter = ${_q(filter)}',
    if (kind == 'openMany') '\$d.Multiselect = \$true',
    'if (\$d.ShowDialog() -eq "OK") { \$d.${switch (kind) { 'folder' => 'SelectedPath', 'openMany' => 'FileNames', _ => 'FileName' }} }',
  ].join('; ');
  final script = '[Console]::OutputEncoding = [Text.Encoding]::UTF8; Add-Type -AssemblyName System.Windows.Forms; $body';
  final r = await Process.run('powershell', ['-NoProfile', '-STA', '-Command', script], stdoutEncoding: utf8);
  return _lines('${r.stdout}');
}

Future<String?> pickFolder({String? initial, String? title}) async => (await _pick('folder', folder: initial, title: title)).firstOrNull;

Future<String?> pickFile({String filter = 'All files (*.*)|*.*', String? title, String? initial}) async =>
    (await _pick('open', filter: filter, title: title, folder: initial)).firstOrNull;

/// Several files; none when cancelled.
Future<List<String>> pickFiles({String? title}) => _pick('openMany', title: title);

Future<String?> pickSaveFile({required String name, String filter = 'JSON (*.json)|*.json', String? title}) async =>
    (await _pick('save', name: name, filter: filter, title: title)).firstOrNull;

/// Files of this PC to the Recycle Bin of Windows; false: it refused, nothing is deleted for good.
Future<bool> toRecycleBin(List<String> paths) async =>
    paths.isEmpty || await _shell.invokeMethod<bool>('recycle', [for (final x in paths) File(x).absolute.path.replaceAll('/', r'\')]) == true;
