// The files of a target, like the Windows Explorer: folders, path, back and forward, search, sorting, selection with
// the mouse and the keyboard, drag and drop (inside the list, and from the Explorer), send, download, rename, move,
// a bin. The agent limits it to the project folder; its own files and the ones that hold secrets cannot be opened.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'app_state.dart';
import 'backups_view.dart' show RowMenu, showInFolder;
import 'dialogs.dart';
import 'format.dart';
import 'i18n.dart';
import 'models.dart';
import 'operations.dart';
import 'pickers.dart';
import 'target_frame.dart';
import 'theme.dart';
import 'widgets.dart';

/// A file or a folder of the target.
class RemoteEntry {
  RemoteEntry(String folder, Map<String, dynamic> j)
      : path = j['path'] as String? ?? (folder.isEmpty ? '${j['n']}' : '$folder/${j['n']}'),
        name = '${j['n']}',
        folder = j['d'] == true,
        size = (j['s'] as num?)?.toInt() ?? 0,
        modified = DateTime.fromMillisecondsSinceEpoch(((j['m'] as num?)?.toInt() ?? 0) * 1000),
        link = j['l'] == true,
        secret = j['p'] == true,
        readOnly = j['w'] == false;
  final String path, name;
  final bool folder, link, secret, readOnly;
  final int size;
  final DateTime modified;

  String get extension => folder || !name.contains('.', 1) ? '' : name.substring(name.lastIndexOf('.') + 1).toLowerCase();
  String get parent => path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';
  String get type => link
      ? tr('Link')
      : folder
          ? tr('Folder')
          : extension.isEmpty
              ? tr('File')
              : tr('{ext} file', {'ext': extension.toUpperCase()});
}

enum SortBy { name, type, date, size }

/// Folders first, then by [by]; names compared like the Explorer does (2 before 10).
void sortEntries(List<RemoteEntry> l, SortBy by, bool down) {
  final keys = {for (final e in l) e: _natural(e.name)};
  l.sort((a, b) {
    if (a.folder != b.folder) return a.folder ? -1 : 1;
    final n = keys[a]!.compareTo(keys[b]!);
    final r = switch (by) {
      SortBy.name => n,
      SortBy.type => a.type.compareTo(b.type),
      SortBy.date => a.modified.compareTo(b.modified),
      SortBy.size => a.size.compareTo(b.size),
    };
    return r == 0 ? n : (down ? -r : r);
  });
}

String _natural(String s) => s.toLowerCase().replaceAllMapped(RegExp(r'\d{1,15}'), (m) => m[0]!.padLeft(15, '0'));

class FilesPage extends StatefulWidget {
  const FilesPage(this.app, this.project, this.target, {super.key});
  final AppState app;
  final Project project;
  final Target target;

  /// Tests answer instead of the agent.
  static Future<Map<String, dynamic>> Function(String action, Map<String, dynamic> params)? testAgent;
  static final _last = <String, String>{}; // the folder left open, per target

  @override
  State<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends State<FilesPage> {
  static const _drop = MethodChannel('deploiement/drop');

  AppState get app => widget.app;
  Target get t => widget.target;
  String path = '';
  List<RemoteEntry> entries = [];
  final back = <String>[], forward = <String>[];
  SortBy by = SortBy.name;
  bool down = false, loading = false, ready = false, writable = true, cut = false;
  String? error, root;
  final selected = <String>{}; // paths
  String? cursor, anchor; // the row of the keyboard, the start of a range
  final search = TextEditingController();
  String? found; // what the list is the result of a search for
  Timer? _later;
  final focus = FocusNode(debugLabel: 'files'), searchFocus = FocusNode();
  final scroll = ScrollController();
  final menu = MenuController();
  DateTime _clicked = DateTime(0);
  String _clickedPath = '';
  int _asked = 0; // only the last request is shown

  static const rowHeight = 34.0;

  bool get idle => !app.busy && t.missingSettings().isEmpty;
  bool get canChange => idle && ready && !loading;
  List<RemoteEntry> get chosen => [for (final e in entries) if (selected.contains(e.path)) e];

  @override
  void initState() {
    super.initState();
    path = FilesPage._last[t.id] ?? '';
    _drop.setMethodCallHandler((c) async {
      if (c.method == 'files' && mounted) await _send([for (final x in c.arguments as List) '$x'], path);
    });
    _drop.invokeMethod<void>('accept', true).catchError((_) {});
    if (idle) _load();
  }

  @override
  void dispose() {
    _drop.invokeMethod<void>('accept', false).catchError((_) {});
    _drop.setMethodCallHandler(null);
    _later?.cancel();
    search.dispose();
    focus.dispose();
    searchFocus.dispose();
    scroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------------------------
  //  Reading
  // ---------------------------------------------------------------------------------------------------------------

  Future<Map<String, dynamic>> _ask(String action, [Map<String, dynamic> params = const {}]) async {
    final fake = FilesPage.testAgent;
    if (fake != null) return fake(action, params);
    final ops = Operations(app.settings, Journal());
    if (!ready) await ops.openFiles(t);
    return ops.fs(t, action, params);
  }

  Future<void> _load({List<String> select = const []}) async {
    final n = ++_asked;
    final q = found;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final r = q == null ? await _ask('fs_list', {'path': path}) : await _ask('fs_search', {'path': path, 'q': q});
      if (!mounted || n != _asked) return;
      entries = [for (final e in r['entries'] as List) RemoteEntry(path, (e as Map).cast<String, dynamic>())];
      sortEntries(entries, by, down);
      cut = r['cut'] == true;
      if (q == null) {
        writable = r['writable'] != false;
        root = r['root'] as String?;
      }
      ready = true;
      FilesPage._last[t.id] = path;
      app.health[t.id] = true;
      final there = {for (final e in entries) e.path};
      selected.retainAll(there);
      if (select.isNotEmpty) {
        selected
          ..clear()
          ..addAll(select.where(there.contains));
        cursor = anchor = selected.firstOrNull;
      }
    } catch (e) {
      if (!mounted || n != _asked) return;
      error = '$e'.split('\n').first;
      entries = [];
      selected.clear();
    }
    setState(() => loading = false);
  }

  void _open(String to, {bool remember = true}) {
    if (to == path && found == null) return;
    if (remember) {
      back.add(path);
      forward.clear();
    }
    path = to;
    _endSearch();
    selected.clear();
    cursor = anchor = null;
    if (scroll.hasClients) scroll.jumpTo(0);
    _load();
  }

  void _goBack() {
    if (back.isEmpty) return;
    forward.add(path);
    _open(back.removeLast(), remember: false);
  }

  void _goForward() {
    if (forward.isEmpty) return;
    back.add(path);
    _open(forward.removeLast(), remember: false);
  }

  void _up() {
    if (path.isEmpty) return;
    _open(path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '');
  }

  void _endSearch() {
    _later?.cancel();
    found = null;
    search.clear();
  }

  void _typed(String s) {
    _later?.cancel();
    _later = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      final q = s.trim();
      if (q == (found ?? '')) return;
      found = q.isEmpty ? null : q;
      selected.clear();
      _load();
    });
  }

  void _sort(SortBy b) => setState(() {
        down = by == b ? !down : b == SortBy.date || b == SortBy.size; // newest and biggest first
        by = b;
        sortEntries(entries, by, down);
      });

  // ---------------------------------------------------------------------------------------------------------------
  //  Selection
  // ---------------------------------------------------------------------------------------------------------------

  static bool get _ctrl => HardwareKeyboard.instance.isControlPressed;
  static bool get _shift => HardwareKeyboard.instance.isShiftPressed;

  void _pick(RemoteEntry e, {bool toggle = false, bool range = false}) => setState(() {
        if (range && anchor != null) {
          final a = entries.indexWhere((x) => x.path == anchor), b = entries.indexOf(e);
          selected.clear();
          if (a >= 0) selected.addAll([for (final x in entries.sublist(a < b ? a : b, (a < b ? b : a) + 1)) x.path]);
        } else if (toggle) {
          selected.contains(e.path) ? selected.remove(e.path) : selected.add(e.path);
          anchor = e.path;
        } else {
          selected
            ..clear()
            ..add(e.path);
          anchor = e.path;
        }
        cursor = e.path;
      });

  void _press(RemoteEntry e) {
    focus.requestFocus();
    final now = DateTime.now();
    final twice = _clickedPath == e.path && now.difference(_clicked).inMilliseconds < 450 && !_ctrl && !_shift;
    _clicked = twice ? DateTime(0) : now;
    _clickedPath = e.path;
    if (twice) return _enter(e);
    if (_ctrl || _shift) return _pick(e, toggle: _ctrl, range: _shift);
    _pick(e);
  }

  void _enter(RemoteEntry e) => e.folder ? (e.link ? app.notify(tr('A link leads outside: it is not followed.'), severity: Severity.info) : _open(e.path)) : _preview(e);

  void _all() => setState(() => selected.addAll([for (final e in entries) e.path]));
  void _none() => setState(selected.clear);

  void _move1(int step, {bool range = false}) {
    if (entries.isEmpty) return;
    final at = entries.indexWhere((e) => e.path == cursor);
    final i = (at < 0 ? (step > 0 ? 0 : entries.length - 1) : at + step).clamp(0, entries.length - 1);
    _pick(entries[i], range: range);
    if (!scroll.hasClients) return;
    final top = i * rowHeight, view = scroll.position.viewportDimension;
    if (top < scroll.offset) scroll.jumpTo(top);
    if (top + rowHeight > scroll.offset + view) scroll.jumpTo(top + rowHeight - view);
  }

  KeyEventResult _key(FocusNode n, KeyEvent e) {
    if (e is KeyUpEvent || searchFocus.hasFocus) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final page = scroll.hasClients ? (scroll.position.viewportDimension / rowHeight).floor() : 10;
    final alt = HardwareKeyboard.instance.isAltPressed;
    final VoidCallback? f = switch (k) {
      LogicalKeyboardKey.arrowDown => () => _move1(1, range: _shift),
      LogicalKeyboardKey.arrowUp => alt ? _up : () => _move1(-1, range: _shift),
      LogicalKeyboardKey.arrowLeft when alt => _goBack,
      LogicalKeyboardKey.arrowRight when alt => _goForward,
      LogicalKeyboardKey.pageDown => () => _move1(page, range: _shift),
      LogicalKeyboardKey.pageUp => () => _move1(-page, range: _shift),
      LogicalKeyboardKey.home => () => _move1(-entries.length, range: _shift),
      LogicalKeyboardKey.end => () => _move1(entries.length, range: _shift),
      LogicalKeyboardKey.enter when chosen.length == 1 => () => _enter(chosen.first),
      LogicalKeyboardKey.backspace => _goBack,
      LogicalKeyboardKey.escape => _none,
      LogicalKeyboardKey.keyA when _ctrl => _all,
      LogicalKeyboardKey.keyF when _ctrl => searchFocus.requestFocus,
      LogicalKeyboardKey.f5 => _load,
      LogicalKeyboardKey.f2 when canChange && chosen.length == 1 => _rename,
      LogicalKeyboardKey.delete when canChange && selected.isNotEmpty => _delete,
      LogicalKeyboardKey.space when cursor != null => () => _pick(entries.firstWhere((x) => x.path == cursor, orElse: () => entries.first), toggle: true),
      _ => null,
    };
    if (f == null) return KeyEventResult.ignored;
    f();
    return KeyEventResult.handled;
  }

  // ---------------------------------------------------------------------------------------------------------------
  //  Changes
  // ---------------------------------------------------------------------------------------------------------------

  /// One quick change: told in the log, an error in a message, then the list is read again.
  Future<bool> _change(String action, Map<String, dynamic> params, String said, {List<String> select = const [], (String, VoidCallback)? undo}) async {
    try {
      await _ask(action, params);
      app.journal.ok('${t.name}: $said');
      if (!mounted) return true;
      if (undo != null) app.notify(said, action: undo);
      await _load(select: select);
      return true;
    } catch (e) {
      app.journal.error('${t.name}: $e');
      app.notify(tr('Refused'), text: '$e'.split('\n').first, severity: Severity.error);
      if (mounted) await _load();
      return false;
    }
  }

  String _in(String folder, String name) => folder.isEmpty ? name : '$folder/$name';

  Future<void> _newFolder() async {
    final n = await _askName(tr('New folder'), '', tr('Create'));
    if (n != null) await _change('fs_mkdir', {'path': _in(path, n)}, tr('Folder created: {path}', {'path': _in(path, n)}), select: [_in(path, n)]);
  }

  Future<void> _rename() async {
    final e = chosen.first;
    final n = await _askName(tr('Rename'), e.name, tr('Rename'));
    if (n == null || n == e.name) return;
    final to = _in(e.parent, n);
    await _change('fs_move', {'moves': [{'from': e.path, 'to': to}]}, tr('Renamed: {from} → {to}', {'from': e.path, 'to': n}), select: [to]);
  }

  Future<String?> _askName(String title, String value, String button) {
    final c = TextEditingController(text: value)..selection = TextSelection(baseOffset: 0, extentOffset: value.contains('.', 1) ? value.lastIndexOf('.') : value.length);
    String? bad(String s) => s.trim().isEmpty || RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(s) || s.trim() == '.' || s.trim() == '..' ? tr('This name is not allowed.') : null;
    return showSheet<String>(
      context,
      width: 440,
      title: title,
      body: (ctx, set) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          key: const ValueKey('files-name'),
          controller: c,
          autofocus: true,
          onChanged: (_) => set(() {}),
          onSubmitted: (s) => bad(s) == null ? Navigator.pop(ctx, s.trim()) : null,
        ),
        if (c.text.isNotEmpty && bad(c.text) != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(bad(c.text)!, style: Ty.of(ctx).small.copyWith(color: Palette.of(ctx).removed))),
      ]),
      actions: (ctx, _) => [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
        FilledButton(key: const ValueKey('files-name-ok'), onPressed: bad(c.text) != null ? null : () => Navigator.pop(ctx, c.text.trim()), child: Text(button)),
      ],
    );
  }

  Future<void> _delete() async {
    final l = chosen;
    if (l.isEmpty) return;
    final what = l.length == 1 ? '"${l.first.name}"' : pl(l.length, '{n} item', '{n} items', '{n} élément', '{n} éléments');
    if (!await confirm(
        context,
        tr('Move {what} to the bin?', {'what': what}),
        '${l.take(8).map((e) => e.path).join('\n')}${l.length > 8 ? '\n…' : ''}\n\n${tr('The site no longer has it. The bin of the target keeps it until you empty it.')}',
        button: tr('Move to the bin'),
        danger: true)) {
      return;
    }
    await _change('fs_delete', {'paths': [for (final e in l) e.path]}, tr('In the bin: {what}', {'what': what}));
  }

  Future<void> _moveTo(List<String> paths, String folder) async {
    final moves = [
      for (final x in paths)
        if (_in(folder, p.posix.basename(x)) != x && x != folder) {'from': x, 'to': _in(folder, p.posix.basename(x))},
    ];
    if (moves.isEmpty) return;
    final place = folder.isEmpty ? tr('the project folder') : folder;
    await _change('fs_move', {'moves': moves},
        pl(moves.length, '{n} item moved to {place}', '{n} items moved to {place}', '{n} élément déplacé vers {place}', '{n} éléments déplacés vers {place}').replaceAll('{place}', place),
        undo: (tr('Undo'), () => mounted ? _change('fs_move', {'moves': [for (final m in moves) {'from': m['to'], 'to': m['from']}]}, tr('Moved back')) : null));
  }

  Future<void> _moveDialog() async {
    final l = [for (final e in chosen) e.path];
    final to = await _pickFolder(l);
    if (to != null) await _moveTo(l, to);
  }

  /// A folder of the target, to move the selection there.
  Future<String?> _pickFolder(List<String> moving) {
    var at = path;
    List<RemoteEntry>? folders;
    String? wrong;
    Future<void> read(StateSetter set) async {
      try {
        final r = await _ask('fs_list', {'path': at});
        folders = [for (final e in r['entries'] as List) RemoteEntry(at, (e as Map).cast<String, dynamic>())]..removeWhere((e) => !e.folder || e.link || moving.contains(e.path));
        sortEntries(folders!, SortBy.name, false);
      } catch (e) {
        wrong = '$e';
      }
      if (mounted) set(() {});
    }

    var asked = false;
    return showSheet<String>(
      context,
      width: 520,
      title: tr('Move to'),
      body: (ctx, set) {
        final ty = Ty.of(ctx);
        if (!asked) {
          asked = true;
          read(set);
        }
        void go(String x) {
          set(() {
            at = x;
            folders = null;
          });
          read(set);
        }

        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _Crumbs(at, onOpen: go),
          const SizedBox(height: 8),
          Container(
            height: 280,
            decoration: BoxDecoration(border: Border.all(color: ty.p.rule), borderRadius: BorderRadius.circular(6)),
            child: wrong != null
                ? Center(child: Text(wrong!, style: ty.small))
                : folders == null
                    ? const Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)))
                    : folders!.isEmpty
                        ? Center(child: Text(tr('No folder in it'), style: ty.small))
                        : ListView.builder(
                            itemCount: folders!.length,
                            itemExtent: rowHeight,
                            itemBuilder: (_, i) => InkWell(
                              onTap: () => go(folders![i].path),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                child: Row(children: [Icon(Icons.folder, size: 18, color: ty.p.accent), const SizedBox(width: 10), Expanded(child: Text(folders![i].name, overflow: TextOverflow.ellipsis))]),
                              ),
                            ),
                          ),
          ),
        ]);
      },
      actions: (ctx, _) => [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
        FilledButton(key: const ValueKey('files-move-here'), onPressed: () => Navigator.pop(ctx, at), child: Text(tr('Move here'))),
      ],
    );
  }

  // ---------------------------------------------------------------------------------------------------------------
  //  Transfers
  // ---------------------------------------------------------------------------------------------------------------

  Future<void> _sendDialog() async {
    final f = await pickFiles(title: tr('Files to send'));
    if (f.isNotEmpty) await _send(f, path);
  }

  /// Files and folders of this PC into a folder of the target. What is already there is asked about, once.
  Future<void> _send(List<String> locals, String folder) async {
    if (!canChange || found != null || locals.isEmpty) return;
    final files = <(File, String)>[];
    final dirs = <String>[];
    for (final l in locals) {
      if (FileSystemEntity.isDirectorySync(l)) {
        final base = p.dirname(p.normalize(l));
        String at(FileSystemEntity e) => _in(folder, p.relative(e.path, from: base).replaceAll('\\', '/'));
        dirs.add(at(Directory(l)));
        for (final e in Directory(l).listSync(recursive: true, followLinks: false)) {
          if (e is Directory) dirs.add(at(e));
          if (e is File) files.add((e, at(e)));
        }
      } else if (FileSystemEntity.isFileSync(l)) {
        files.add((File(l), _in(folder, p.basename(l))));
      }
    }
    final there = <String, Map<String, bool>>{}; // folder → name → is a folder
    Future<Map<String, bool>> names(String d) async {
      if (there[d] case final x?) return x;
      try {
        final r = await _ask('fs_list', {'path': d});
        return there[d] = {for (final e in r['entries'] as List) '${(e as Map)['n']}': e['d'] == true};
      } catch (_) {
        return there[d] = {}; // not there yet
      }
    }

    String parent(String x) => x.contains('/') ? x.substring(0, x.lastIndexOf('/')) : '';
    final same = <String>{};
    for (final (_, to) in files) {
      if ((await names(parent(to))).containsKey(p.posix.basename(to))) same.add(to);
    }
    if (!mounted) return;
    var replace = false;
    if (same.isNotEmpty) {
      final a = await showSheet<bool>(
        context,
        title: pl(same.length, '{n} file is already on the target', '{n} files are already on the target', '{n} fichier existe déjà sur la cible', '{n} fichiers existent déjà sur la cible'),
        body: (ctx, _) => Text('${same.take(10).join('\n')}${same.length > 10 ? '\n…' : ''}\n\n${tr('The files replaced go to the bin of the target.')}'),
        actions: (ctx, _) => [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
          OutlinedButton(key: const ValueKey('files-skip'), onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Skip them'))),
          FilledButton(key: const ValueKey('files-replace'), onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Replace'))),
        ],
      );
      if (a == null) return;
      replace = a;
    }
    final todo = [for (final x in files) if (replace || !same.contains(x.$2)) x];
    final total = todo.fold(0, (n, x) => n + x.$1.lengthSync());
    final sent = await app.run(t, (o) async {
      o.log.step(tr('Sending files to "{name}"', {'name': t.name}));
      for (final d in dirs) {
        if (!(await names(parent(d))).containsKey(p.posix.basename(d))) await o.fs(t, 'fs_mkdir', {'path': d});
      }
      var before = 0;
      for (final (i, (f, to)) in todo.indexed) {
        void say(int n, int _) => o.log.progress('${i + 1} / ${todo.length}  ·  ${p.basename(f.path)}  ·  ${fileSize(before + n)} / ${fileSize(total)}', total == 0 ? null : (before + n) / total);
        say(0, 0);
        await o.sendFile(t, f, to, replace: replace, onBytes: say);
        before += f.lengthSync();
      }
      o.log.ok(pl(todo.length, '{n} file sent', '{n} files sent', '{n} fichier envoyé', '{n} fichiers envoyés'));
      return true;
    }, canStop: true);
    app.activityOpen = false;
    if (sent == true) app.notify(pl(todo.length, '{n} file sent', '{n} files sent', '{n} fichier envoyé', '{n} fichiers envoyés'));
    if (mounted) await _load(select: [for (final l in locals) _in(folder, p.basename(l))]);
  }

  Future<void> _download() async {
    final l = chosen;
    if (l.isEmpty) return;
    final one = l.length == 1 && !l.first.folder;
    final name = one ? l.first.name : '${safeName(l.length == 1 ? l.first.name : (path.isEmpty ? t.name : p.posix.basename(path)))}.zip';
    final where = await pickSaveFile(name: name, filter: one ? '${tr('All files')} (*.*)|*.*' : 'ZIP (*.zip)|*.zip', title: tr('Download'));
    if (where == null) return;
    final dest = File(where), part = File('$where.part');
    final done = await app.run(t, (o) async {
      o.log.step(tr('Download from "{name}": {what}', {'name': t.name, 'what': one ? l.first.path : pl(l.length, '{n} item', '{n} items', '{n} élément', '{n} éléments')}));
      try {
        if (one) {
          await o.fetchFile(t, l.first.path, part, onBytes: (n, total) => o.log.progress('${l.first.name}: ${fileSize(n)} / ${fileSize(total)}', total == 0 ? null : n / total));
        } else {
          await o.fetchSelection(t, [for (final e in l) e.path], part);
        }
        if (dest.existsSync()) dest.deleteSync(); // the Windows dialog asked before
        part.renameSync(dest.path);
      } finally {
        if (part.existsSync()) part.deleteSync();
      }
      o.log.ok(tr('Saved: {path}', {'path': where}));
      return true;
    }, canStop: true);
    app.activityOpen = false;
    app.changed();
    if (done == true) app.notify(tr('Saved'), text: where, action: (tr('Show'), () => showInFolder(dest)));
  }

  Future<void> _preview(RemoteEntry e) async {
    const images = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'ico'};
    Map<String, dynamic> r;
    File? image;
    try {
      if (images.contains(e.extension) && e.size < 12 * 1024 * 1024 && FilesPage.testAgent == null) {
        image = File(p.join(Store.work.path, 'preview-${t.id}.${e.extension}'));
        await FileImage(image).evict();
        await Operations(app.settings, Journal()).fetchFile(t, e.path, image);
        r = {};
      } else {
        r = await _ask('fs_read', {'path': e.path});
      }
    } catch (x) {
      app.notify(tr('Refused'), text: '$x'.split('\n').first, severity: Severity.error);
      return;
    }
    if (!mounted) return;
    await showSheet<void>(
      context,
      width: 900,
      title: e.name,
      body: (ctx, _) {
        final ty = Ty.of(ctx);
        final text = r['text'] as String?;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('${e.path}  ·  ${fileSize(e.size)}  ·  ${dateTime(e.modified)}', style: ty.small),
          const SizedBox(height: 12),
          if (image != null)
            ConstrainedBox(constraints: const BoxConstraints(maxHeight: 480), child: Image.file(image, fit: BoxFit.scaleDown, errorBuilder: (_, _, _) => Text(tr('This image cannot be shown.'))))
          else if (r['protected'] == true)
            Text(tr('This file holds secrets of the site (passwords, keys): it is neither shown nor changed here.'))
          else if (text == null)
            Text(tr('This is not a text file. Download it to open it.'))
          else ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: ty.p.sunken, border: Border.all(color: ty.p.rule), borderRadius: BorderRadius.circular(6)),
              child: SelectableText(text.isEmpty ? tr('(empty)') : text, style: ty.mono()),
            ),
            if (r['cut'] == true) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr('Only the beginning is shown.'), style: ty.small)),
          ],
        ]);
      },
      actions: (ctx, _) => [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Close')))],
    );
    if (image != null && image.existsSync()) image.deleteSync();
  }

  Future<void> _bin() async {
    List<Map<String, dynamic>>? items;
    String? wrong;
    var asked = false;
    await showSheet<void>(
      context,
      width: 760,
      title: tr('Bin of "{name}"', {'name': t.name}),
      body: (ctx, set) {
        final ty = Ty.of(ctx);
        Future<void> read() async {
          try {
            items = [for (final x in (await _ask('fs_bin'))['items'] as List) (x as Map).cast<String, dynamic>()];
          } catch (e) {
            wrong = '$e';
          }
          if (ctx.mounted) set(() {});
        }

        Future<void> act(List<String> ids, {bool purge = false}) async {
          if (purge && !await confirm(ctx, tr('Delete for good?'), '${pl(ids.length, '{n} item', '{n} items', '{n} élément', '{n} éléments')}\n\n${tr('It cannot be recovered.')}', button: tr('Delete'), danger: true)) return;
          try {
            await _ask('fs_bin_do', {'ids': ids, 'do': purge ? 'purge' : 'restore', if (purge) 'confirmed': true});
            wrong = null;
            app.journal.ok('${t.name}: ${purge ? tr('Bin: deleted for good') : tr('Bin: put back')} (${ids.length})');
          } catch (e) {
            wrong = '$e';
          }
          await read();
        }

        if (!asked) {
          asked = true;
          read();
        }
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (wrong != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(wrong!, style: ty.body.copyWith(color: ty.p.removed))),
          if (items == null && wrong == null)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))))
          else if ((items ?? const []).isEmpty)
            EmptyState(icon: Icons.delete_outline, title: tr('The bin is empty'))
          else
            for (final x in items!)
              LedgerRow(
                vertical: 4,
                child: Row(children: [
                  Icon(x['folder'] == true ? Icons.folder : Icons.insert_drive_file_outlined, size: 18, color: ty.p.muted),
                  const SizedBox(width: 10),
                  Expanded(child: Text('${x['path']}', style: ty.mono(), overflow: TextOverflow.ellipsis)),
                  Text('${x['date']}', style: ty.small),
                  RowMenu([(tr('Put back'), () => act(['${x['id']}'])), (tr('Delete for good…'), () => act(['${x['id']}'], purge: true))]),
                ]),
              ),
        ]);
      },
      actions: (ctx, set) => [
        if ((items ?? const []).isNotEmpty)
          TextButton(
            onPressed: () async {
              if (!await confirm(ctx, tr('Empty the bin?'), tr('Everything in it is deleted for good.'), button: tr('Empty the bin'), danger: true)) return;
              try {
                await _ask('fs_bin_do', {'ids': [for (final x in items!) x['id']], 'do': 'purge', 'confirmed': true});
                items = [];
              } catch (e) {
                wrong = '$e';
              }
              if (ctx.mounted) set(() {});
            },
            child: Text(tr('Empty the bin…')),
          ),
        FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Close'))),
      ],
    );
    if (mounted) await _load();
  }

  // ---------------------------------------------------------------------------------------------------------------
  //  The screen
  // ---------------------------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return TargetFrame(
      app,
      widget.project,
      t,
      section: 'files',
      fill: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(color: p.surface, borderRadius: BorderRadius.circular(8), border: Border.all(color: p.rule)),
        child: Focus(
          focusNode: focus,
          autofocus: true,
          onKeyEvent: _key,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _bar(),
            _tools(),
            Expanded(child: _list()),
            _status(),
          ]),
        ),
      ),
    );
  }

  Widget _bar() {
    final ty = Ty.of(context);
    Widget nav(IconData i, String tip, VoidCallback? f, String key) => IconButton(key: ValueKey(key), tooltip: tip, onPressed: f, icon: Icon(i, size: 18));
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
      child: LayoutBuilder(
        builder: (context, c) => Row(children: [
          nav(Icons.arrow_back, tr('Back (Alt + ←)'), back.isEmpty ? null : _goBack, 'files-back'),
          nav(Icons.arrow_forward, tr('Forward (Alt + →)'), forward.isEmpty ? null : _goForward, 'files-forward'),
          nav(Icons.arrow_upward, tr('Parent folder (Alt + ↑)'), path.isEmpty ? null : _up, 'files-up'),
          nav(Icons.refresh, tr('Refresh (F5)'), idle && !loading ? _load : null, 'files-refresh'),
          const SizedBox(width: 8),
          Expanded(
            child: Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(color: ty.p.sunken, borderRadius: BorderRadius.circular(6), border: Border.all(color: ty.p.rule)),
              child: _Crumbs(path, onOpen: _open, onDrop: canChange ? _moveTo : null),
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: c.maxWidth < 620 ? 150 : 240,
            height: 36,
            child: TextField(
              key: const ValueKey('files-search'),
              controller: search,
              focusNode: searchFocus,
              onChanged: _typed,
              style: ty.body.copyWith(fontSize: 13.5),
              decoration: InputDecoration(
                hintText: tr('Search'),
                prefixIcon: Icon(Icons.search, size: 17, color: ty.p.faint),
                suffixIcon: found == null
                    ? null
                    : fieldButton(Icons.close, tr('End the search'), () {
                        _endSearch();
                        _load();
                      }),
              ),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _tools() {
    final ty = Ty.of(context);
    final n = selected.length;
    final some = canChange && n > 0;
    return LayoutBuilder(builder: (context, c) {
      final compact = c.maxWidth < 820;
      Widget b(String key, IconData i, String text, VoidCallback? f) => compact
          ? IconButton(key: ValueKey(key), tooltip: text, onPressed: f, icon: Icon(i, size: 18))
          : TextButton.icon(
              key: ValueKey(key),
              style: TextButton.styleFrom(minimumSize: const Size(0, 32), padding: const EdgeInsets.symmetric(horizontal: 10), textStyle: ty.button.copyWith(fontSize: 13, fontWeight: FontWeight.w400)),
              onPressed: f,
              icon: Icon(i, size: 17),
              label: Text(text));
      Widget line() => Container(width: 1, height: 20, margin: const EdgeInsets.symmetric(horizontal: 6), color: ty.p.rule);
      final here = canChange && writable && found == null;
      return Container(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: Row(children: [
          b('files-new', Icons.create_new_folder_outlined, tr('New folder'), here ? _newFolder : null),
          b('files-send', Icons.upload_outlined, tr('Send files…'), here ? _sendDialog : null),
          line(),
          b('files-download', Icons.download_outlined, tr('Download'), some ? _download : null),
          b('files-rename', Icons.drive_file_rename_outline, tr('Rename'), some && n == 1 ? _rename : null),
          b('files-move', Icons.drive_file_move_outlined, tr('Move to…'), some ? _moveDialog : null),
          b('files-delete', Icons.delete_outline, tr('Delete'), some ? _delete : null),
          const Spacer(),
          b('files-bin', Icons.restore_from_trash_outlined, tr('Bin'), canChange ? _bin : null),
        ]),
      );
    });
  }

  static const _wDate = 148.0, _wSize = 96.0, _wType = 120.0;

  Widget _head(bool narrow) {
    final ty = Ty.of(context);
    Widget h(SortBy b, String text, {bool right = false}) => InkWell(
          key: ValueKey('files-sort-${b.name}'),
          onTap: () => _sort(b),
          child: Row(mainAxisAlignment: right ? MainAxisAlignment.end : MainAxisAlignment.start, children: [
            Flexible(child: Text(text, style: ty.head(color: by == b ? ty.p.ink : null), overflow: TextOverflow.ellipsis)),
            if (by == b) Icon(down ? Icons.arrow_drop_down : Icons.arrow_drop_up, size: 18, color: ty.p.ink),
          ]),
        );
    final all = entries.isNotEmpty && selected.length == entries.length;
    return Container(
      height: 32,
      padding: const EdgeInsets.only(left: 12, right: 20),
      decoration: BoxDecoration(color: ty.p.sunken, border: Border.symmetric(horizontal: BorderSide(color: ty.p.rule))),
      child: Row(children: [
        SizedBox(
          width: 28,
          child: Checkbox(
              key: const ValueKey('files-all'), tristate: true, value: all ? true : (selected.isEmpty ? false : null), onChanged: entries.isEmpty ? null : (_) => all ? _none() : _all()),
        ),
        Expanded(child: h(SortBy.name, tr('Name'))),
        if (!narrow) SizedBox(width: _wType, child: h(SortBy.type, tr('Type'))),
        SizedBox(width: _wDate, child: h(SortBy.date, tr('Modified'))),
        SizedBox(width: _wSize, child: h(SortBy.size, tr('Size'), right: true)),
      ]),
    );
  }

  Widget _list() {
    if (t.missingSettings().isNotEmpty) {
      return Center(child: EmptyState(icon: Icons.build_outlined, title: tr('Set up this target first'), text: tr('Missing: {list}.', {'list': t.missingSettings().join(', ')})));
    }
    if (error != null) {
      return Center(
          child: EmptyState(icon: Icons.error_outline, title: tr('This folder could not be read'), text: error, action: OutlinedButton(onPressed: _load, child: Text(tr('Try again')))));
    }
    return LayoutBuilder(builder: (context, c) {
      final narrow = c.maxWidth < 700;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _head(narrow),
        SizedBox(height: 2, child: loading ? const LinearProgressIndicator() : null),
        Expanded(
          child: entries.isEmpty
              ? (loading || !ready
                  ? Center(child: Text(loading ? tr('Reading the folder…') : '', style: Ty.of(context).small))
                  : Center(
                      child: found != null
                          ? EmptyState(icon: Icons.search_off, title: tr('Nothing named "{q}" here', {'q': found}), text: tr('The search looks in this folder and the ones under it. * and ? can be used.'))
                          : EmptyState(icon: Icons.folder_open_outlined, title: tr('This folder is empty'), text: writable ? tr('Drop files here, or press "Send files…".') : null)))
              : MenuAnchor(
                  controller: menu,
                  menuChildren: _menuItems(),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _none,
                    child: Scrollbar(
                      controller: scroll,
                      child: ListView.builder(
                        key: const ValueKey('files-list'),
                        controller: scroll,
                        itemExtent: rowHeight,
                        itemCount: entries.length,
                        itemBuilder: (_, i) => _row(entries[i], narrow),
                      ),
                    ),
                  ),
                ),
        ),
      ]);
    });
  }

  List<Widget> _menuItems() {
    final l = chosen;
    Widget m(String text, VoidCallback? f) => MenuItemButton(onPressed: f, child: Text(text));
    return [
      if (l.length == 1) m(tr('Open'), () => _enter(l.first)),
      m(tr('Download…'), canChange ? _download : null),
      const Divider(height: 9),
      if (l.length == 1) m(tr('Rename…'), canChange ? _rename : null),
      m(tr('Move to…'), canChange ? _moveDialog : null),
      if (l.length == 1)
        m(tr('Copy the path'), () {
          Clipboard.setData(ClipboardData(text: l.first.path));
          app.notify(tr('Path copied'));
        }),
      const Divider(height: 9),
      m(tr('Delete…'), canChange ? _delete : null),
    ];
  }

  Widget _row(RemoteEntry e, bool narrow) {
    final ty = Ty.of(context);
    final on = selected.contains(e.path);
    final small = ty.small.copyWith(fontSize: 13);
    Widget body(bool over) => Container(
          height: rowHeight,
          padding: const EdgeInsets.only(left: 12, right: 20),
          decoration: BoxDecoration(
            color: over ? ty.p.accent.withValues(alpha: .20) : (on ? ty.p.accent.withValues(alpha: .11) : null),
            border: Border(left: BorderSide(width: 0, color: Colors.transparent), top: BorderSide(color: cursor == e.path && focus.hasFocus ? ty.p.accent.withValues(alpha: .5) : Colors.transparent), bottom: BorderSide(color: cursor == e.path && focus.hasFocus ? ty.p.accent.withValues(alpha: .5) : ty.p.rule.withValues(alpha: .5))),
          ),
          child: Row(children: [
            SizedBox(width: 28, child: Checkbox(value: on, onChanged: (_) => _pick(e, toggle: true))),
            Icon(_icon(e), size: 18, color: e.folder ? ty.p.accent : ty.p.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Row(children: [
                Flexible(child: Text(e.name, style: ty.body.copyWith(fontSize: 13.5, height: 1.2), overflow: TextOverflow.ellipsis)),
                if (e.secret) Padding(padding: const EdgeInsets.only(left: 8), child: Tooltip(message: tr('Holds secrets: neither shown nor changed here'), child: Icon(Icons.lock_outline, size: 14, color: ty.p.faint))),
                if (e.readOnly) Padding(padding: const EdgeInsets.only(left: 8), child: Text(tr('read only'), style: ty.small)),
                if (found != null) Flexible(child: Padding(padding: const EdgeInsets.only(left: 12), child: Text(e.parent.isEmpty ? '/' : e.parent, style: ty.small.copyWith(color: ty.p.faint), overflow: TextOverflow.ellipsis))),
              ]),
            ),
            if (!narrow) SizedBox(width: _wType, child: Text(e.type, style: small, overflow: TextOverflow.ellipsis)),
            SizedBox(width: _wDate, child: Text(dateTime(e.modified), style: ty.figure(size: 13, color: ty.p.muted))),
            SizedBox(width: _wSize, child: Text(e.folder ? '' : fileSize(e.size), style: ty.figure(size: 13, color: ty.p.muted), textAlign: TextAlign.right)),
          ]),
        );
    final paths = on ? [for (final x in chosen) x.path] : [e.path];
    Widget row(bool over) => GestureDetector(
          key: ValueKey('file-${e.path}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _press(e),
          onSecondaryTapUp: (d) {
            focus.requestFocus();
            if (!on) _pick(e);
            final box = scroll.position.context.storageContext.findRenderObject() as RenderBox?;
            menu.open(position: box?.globalToLocal(d.globalPosition) ?? d.localPosition);
          },
          child: MouseRegion(child: body(over)),
        );
    final drag = Draggable<List<String>>(
      data: paths,
      maxSimultaneousDrags: canChange ? 1 : 0,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          margin: const EdgeInsets.only(left: 14, top: 10),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(color: ty.p.ink, borderRadius: BorderRadius.circular(6)),
          child: Text(paths.length == 1 ? e.name : pl(paths.length, '{n} item', '{n} items', '{n} élément', '{n} éléments'), style: ty.small.copyWith(color: ty.p.bg)),
        ),
      ),
      child: row(false),
    );
    if (!e.folder || e.link) return drag;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (d) => !d.data.contains(e.path),
      onAcceptWithDetails: (d) => _moveTo(d.data, e.path),
      builder: (_, over, _) => over.isEmpty ? drag : row(true),
    );
  }

  static IconData _icon(RemoteEntry e) => e.link
      ? Icons.link
      : e.folder
          ? Icons.folder
          : switch (e.extension) {
              'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'svg' || 'ico' || 'bmp' => Icons.image_outlined,
              'php' || 'js' || 'ts' || 'css' || 'scss' || 'html' || 'htm' || 'json' || 'xml' || 'yml' || 'yaml' || 'sh' || 'vue' => Icons.code,
              'zip' || 'gz' || 'rar' || '7z' || 'tar' => Icons.folder_zip_outlined,
              'pdf' => Icons.picture_as_pdf_outlined,
              'mp4' || 'mov' || 'avi' || 'webm' || 'mkv' => Icons.movie_outlined,
              'mp3' || 'wav' || 'ogg' => Icons.audiotrack_outlined,
              'sql' || 'sqlite' || 'db' => Icons.storage_outlined,
              'xls' || 'xlsx' || 'csv' => Icons.table_chart_outlined,
              'txt' || 'md' || 'log' || 'doc' || 'docx' => Icons.description_outlined,
              _ => Icons.insert_drive_file_outlined,
            };

  /// Under the list: how many, what is selected, the transfer running.
  Widget _status() {
    final ty = Ty.of(context);
    final l = chosen;
    final mine = app.busy && app.busyTarget == t.id;
    return Container(
      constraints: const BoxConstraints(minHeight: 36),
      padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
      decoration: BoxDecoration(color: ty.p.sunken, border: Border(top: BorderSide(color: ty.p.rule))),
      child: mine
          ? ListenableBuilder(
              listenable: app.journal,
              builder: (context, _) => Row(children: [
                Expanded(child: Text(app.journal.current ?? tr('Working…'), style: ty.small, overflow: TextOverflow.ellipsis)),
                const SizedBox(width: 16),
                SizedBox(width: 180, child: LinearProgressIndicator(value: app.journal.part?.clamp(0, 1).toDouble(), minHeight: 4, backgroundColor: ty.p.rule)),
                if (app.canStop) SmallButton(tr('Stop'), onPressed: app.stop),
              ]),
            )
          : Row(children: [
              Expanded(
                child: Text(
                    [
                      if (found != null)
                        pl(entries.length, '{n} found', '{n} found', '{n} trouvé', '{n} trouvés') + (cut ? '  ·  ${tr('the search was cut: be more precise')}' : '')
                      else
                        pl(entries.length, '{n} item', '{n} items', '{n} élément', '{n} éléments'),
                      if (l.isNotEmpty) pl(l.length, '{n} selected', '{n} selected', '{n} sélectionné', '{n} sélectionnés'),
                      if (l.any((e) => !e.folder)) fileSize(l.fold(0, (n, e) => n + (e.folder ? 0 : e.size))),
                      if (ready && !writable) tr('PHP cannot write in this folder'),
                    ].join('  ·  '),
                    style: ty.small,
                    overflow: TextOverflow.ellipsis),
              ),
              if (l.isNotEmpty) SmallButton(tr('Deselect'), onPressed: _none),
              if (l.isEmpty && root != null) Flexible(child: Text(root!, style: ty.mono(size: 11.5, color: ty.p.faint), overflow: TextOverflow.ellipsis)),
            ]),
    );
  }
}

/// The path as folders to click; files can be dropped on them.
class _Crumbs extends StatelessWidget {
  const _Crumbs(this.path, {required this.onOpen, this.onDrop});
  final String path;
  final void Function(String) onOpen;
  final Future<void> Function(List<String> paths, String folder)? onDrop;

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    final parts = path.isEmpty ? const <String>[] : path.split('/');
    Widget part(String text, String to, bool last) {
      Widget look(bool over) => InkWell(
            key: ValueKey('crumb-$to'),
            borderRadius: BorderRadius.circular(4),
            onTap: last ? null : () => onOpen(to),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              decoration: BoxDecoration(color: over ? ty.p.accent.withValues(alpha: .2) : null, borderRadius: BorderRadius.circular(4)),
              child: Text(text, style: ty.body.copyWith(fontSize: 13.5, height: 1.2, color: last ? ty.p.ink : ty.p.muted)),
            ),
          );
      if (onDrop == null || last) return look(false);
      return DragTarget<List<String>>(onAcceptWithDetails: (d) => onDrop!(d.data, to), builder: (_, over, _) => look(over.isNotEmpty));
    }

    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true, // the end of a long path is what matters
        child: Row(mainAxisSize: MainAxisSize.min, children: [
        part(tr('Project folder'), '', parts.isEmpty),
        for (final (i, x) in parts.indexed) ...[
          Icon(Icons.chevron_right, size: 16, color: ty.p.faint),
          part(x, parts.take(i + 1).join('/'), i == parts.length - 1),
        ],
      ])),
    );
  }
}
