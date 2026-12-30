// The files of this PC, on the left of the file manager, and what both sides share: rows, columns, selection. This side
// is read: nothing is renamed, moved or deleted here, the Explorer does that. Files brought from the target are added.
part of 'files_view.dart';

/// Next to a name: what the other side has.
enum SideMark { alone, differs }

/// Files of this PC being dragged (those of the target are a list of paths).
class LocalDrag {
  LocalDrag(this.paths);
  final List<String> paths;
}

IconData entryIcon(RemoteEntry e) => e.link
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

/// The rows of a side: which ones are chosen, with the mouse and the keyboard, and how they are drawn.
mixin _Rows<T extends StatefulWidget> on State<T> {
  static const rowHeight = 34.0;
  static const _wDate = 148.0, _wSize = 96.0, _wType = 120.0;

  List<RemoteEntry> entries = [];
  SortBy by = SortBy.name;
  bool down = false;
  final selected = <String>{}; // paths
  String? cursor, anchor; // the row of the keyboard, the start of a range
  final focus = FocusNode(debugLabel: 'files');
  final scroll = ScrollController();
  DateTime _clicked = DateTime(0);
  String _clickedPath = '';

  List<RemoteEntry> get chosen => [for (final e in entries) if (selected.contains(e.path)) e];

  /// Double click, or Enter.
  void _enter(RemoteEntry e);

  @override
  void dispose() {
    focus.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _sort(SortBy b) => setState(() {
        down = by == b ? !down : b == SortBy.date || b == SortBy.size; // newest and biggest first
        by = b;
        sortEntries(entries, by, down);
      });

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

  Widget _head(String id, bool narrow, bool tiny) {
    final ty = Ty.of(context);
    Widget h(SortBy b, String text, {bool right = false}) => InkWell(
          key: ValueKey('$id-sort-${b.name}'),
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
              key: ValueKey('$id-all'), tristate: true, value: all ? true : (selected.isEmpty ? false : null), onChanged: entries.isEmpty ? null : (_) => all ? _none() : _all()),
        ),
        Expanded(child: h(SortBy.name, tr('Name'))),
        if (!narrow) SizedBox(width: _wType, child: h(SortBy.type, tr('Type'))),
        if (!tiny) SizedBox(width: _wDate, child: h(SortBy.date, tr('Modified'))),
        SizedBox(width: _wSize, child: h(SortBy.size, tr('Size'), right: true)),
      ]),
    );
  }

  Widget _line(RemoteEntry e, bool narrow, bool tiny, {bool over = false, SideMark? mark, String? where}) {
    final ty = Ty.of(context);
    final on = selected.contains(e.path);
    final small = ty.small.copyWith(fontSize: 13);
    return Container(
          height: rowHeight,
          padding: const EdgeInsets.only(left: 12, right: 20),
          decoration: BoxDecoration(
            color: over ? ty.p.accent.withValues(alpha: .20) : (on ? ty.p.accent.withValues(alpha: .11) : null),
            border: Border(left: BorderSide(width: 0, color: Colors.transparent), top: BorderSide(color: cursor == e.path && focus.hasFocus ? ty.p.accent.withValues(alpha: .5) : Colors.transparent), bottom: BorderSide(color: cursor == e.path && focus.hasFocus ? ty.p.accent.withValues(alpha: .5) : ty.p.rule.withValues(alpha: .5))),
          ),
          child: Row(children: [
            SizedBox(width: 28, child: Checkbox(value: on, onChanged: (_) => _pick(e, toggle: true))),
            Icon(entryIcon(e), size: 18, color: e.folder ? ty.p.accent : ty.p.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Row(children: [
                Flexible(child: Text(e.name, style: ty.body.copyWith(fontSize: 13.5, height: 1.2), overflow: TextOverflow.ellipsis)),
                if (e.secret) Padding(padding: const EdgeInsets.only(left: 8), child: Tooltip(message: tr('Holds secrets: neither shown nor changed here'), child: Icon(Icons.lock_outline, size: 14, color: ty.p.faint))),
                if (e.readOnly) Padding(padding: const EdgeInsets.only(left: 8), child: Text(tr('read only'), style: ty.small)),
                if (mark != null) Padding(padding: const EdgeInsets.only(left: 8), child: _MarkDot(mark)),
                if (where != null) Flexible(child: Padding(padding: const EdgeInsets.only(left: 12), child: Text(where, style: ty.small.copyWith(color: ty.p.faint), overflow: TextOverflow.ellipsis))),
              ]),
            ),
            if (!narrow) SizedBox(width: _wType, child: Text(e.type, style: small, overflow: TextOverflow.ellipsis)),
            if (!tiny) SizedBox(width: _wDate, child: Text(dateTime(e.modified), style: ty.figure(size: 13, color: ty.p.muted))),
            SizedBox(width: _wSize, child: Text(e.folder ? '' : fileSize(e.size), style: ty.figure(size: 13, color: ty.p.muted), textAlign: TextAlign.right)),
          ]),
        );
  }
}

class _MarkDot extends StatelessWidget {
  const _MarkDot(this.mark);
  final SideMark mark;
  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final alone = mark == SideMark.alone;
    return Tooltip(
      message: alone ? tr('Only on this side') : tr('Not the same on the other side'),
      child: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(shape: BoxShape.circle, color: alone ? null : p.changed, border: Border.all(color: alone ? p.accent : p.changed, width: 1.5)),
      ),
    );
  }
}

class _Dragged extends StatelessWidget {
  const _Dragged(this.paths);
  final List<String> paths;
  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return Material(
      color: Colors.transparent,
      child: Container(
        margin: const EdgeInsets.only(left: 14, top: 10),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(color: ty.p.ink, borderRadius: BorderRadius.circular(6)),
        child: Text(paths.length == 1 ? p.posix.basename(paths.first) : pl(paths.length, '{n} item', '{n} items', '{n} élément', '{n} éléments'), style: ty.small.copyWith(color: ty.p.bg)),
      ),
    );
  }
}

class _Pane extends StatelessWidget {
  const _Pane({required this.child, this.over = false});
  final Widget child;
  final bool over; // something is about to be dropped here
  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final shape = BorderRadius.circular(8);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: p.surface, borderRadius: shape),
      foregroundDecoration: BoxDecoration(borderRadius: shape, border: Border.all(color: over ? p.accent : p.rule, width: over ? 2 : 1)),
      child: child,
    );
  }
}

/// Whose files these are.
class _PaneTitle extends StatelessWidget {
  const _PaneTitle(this.icon, this.title, {this.note = '', this.action = const []});
  final IconData icon;
  final String title, note;
  final List<Widget> action;
  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    return Container(
      height: 44,
      padding: const EdgeInsets.only(left: 16, right: 8),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: ty.p.rule))),
      child: Row(children: [
        Icon(icon, size: 18, color: ty.p.muted),
        const SizedBox(width: 10),
        Expanded(
          child: Row(children: [
            Flexible(child: Text(title, style: ty.strong, overflow: TextOverflow.ellipsis)),
            const SizedBox(width: 10),
            Flexible(child: Text(note, style: ty.small.copyWith(color: ty.p.faint), overflow: TextOverflow.ellipsis)),
          ]),
        ),
        ...action,
      ]),
    );
  }
}

/// Where the left side is: a folder of this PC ('' = the drives), its files, whether it follows the target.
class LocalSide extends ChangeNotifier {
  LocalSide(String project) : home = _slashes(project) {
    path = home.isNotEmpty && _has(home) ? home : '';
    linked = path.isNotEmpty;
    read();
  }

  static String _slashes(String s) => s.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');

  /// A drive without its disc, a share that is gone: not there, no error.
  static bool _has(String folder) {
    try {
      return Directory(folder).existsSync();
    } on FileSystemException {
      return false;
    }
  }

  final String home; // the project folder
  late String path;
  late bool linked;
  bool there = true;
  int version = 0; // of what is listed
  List<RemoteEntry> entries = [];
  Set<String> picked = {}; // what the pane shows as selected

  List<RemoteEntry> get chosen => [for (final e in entries) if (picked.contains(e.path)) e];

  /// The open folder seen from the project ('' = the project itself); null: elsewhere on this PC.
  String? get relative {
    if (home.isEmpty) return null;
    final a = path.toLowerCase(), b = home.toLowerCase();
    return a == b ? '' : a.startsWith('$b/') ? path.substring(home.length + 1) : null;
  }

  void link(bool on) {
    linked = on;
    notifyListeners();
  }

  void open(String to) {
    path = to;
    read();
  }

  /// The folder opened on the target, here too — unless this PC does not have it.
  void follow(String rel) {
    if (home.isEmpty || relative == rel) return;
    final to = rel.isEmpty ? home : '$home/$rel';
    there = _has(to);
    if (there) return open(to);
    path = to;
    version++;
    entries = [];
    picked = {};
    notifyListeners();
  }

  void pick(Set<String> now) {
    picked = {...now};
    notifyListeners();
  }

  void read({List<String> select = const []}) {
    version++;
    final out = <RemoteEntry>[];
    there = true;
    if (path.isEmpty) {
      for (var c = 65; c <= 90; c++) {
        final d = '${String.fromCharCode(c)}:';
        if (_has('$d/')) out.add(RemoteEntry('', {'n': d, 'd': true}));
      }
    } else {
      try {
        for (final e in Directory('$path/').listSync(followLinks: false)) {
          final s = e.statSync();
          out.add(RemoteEntry(path, {'n': p.basename(e.path), 'd': e is Directory, 'l': e is Link, 's': s.size, 'm': s.modified.millisecondsSinceEpoch ~/ 1000}));
        }
      } on FileSystemException {
        there = false;
      }
    }
    entries = out;
    final known = {for (final e in out) e.path};
    picked = select.isEmpty ? picked.intersection(known) : select.toSet().intersection(known);
    notifyListeners();
  }
}

class _LocalPane extends StatefulWidget {
  const _LocalPane(this.page);
  final _FilesPageState page;
  @override
  State<_LocalPane> createState() => _LocalPaneState();
}

class _LocalPaneState extends State<_LocalPane> with _Rows {
  _FilesPageState get page => widget.page;
  LocalSide get pc => page.pc;
  String shown = '';

  @override
  void initState() {
    super.initState();
    pc.addListener(_changed);
    _take();
  }

  @override
  void dispose() {
    pc.removeListener(_changed);
    super.dispose();
  }

  void _take() {
    entries = [...pc.entries];
    sortEntries(entries, by, down);
    if (shown != pc.path) {
      shown = pc.path;
      cursor = anchor = null;
      if (scroll.hasClients) scroll.jumpTo(0);
    }
    selected
      ..clear()
      ..addAll(pc.picked);
  }

  void _changed() {
    if (mounted) super.setState(_take);
  }

  /// The selection made here is what the arrow between the two sides sends.
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    if (selected.length != pc.picked.length || !selected.containsAll(pc.picked)) pc.pick(selected);
  }

  @override
  void _enter(RemoteEntry e) {
    if (e.folder) return pc.open(e.path);
    showInFolder(File(e.path));
  }

  void _up() {
    if (pc.path.isNotEmpty) pc.open(pc.path.contains('/') ? pc.path.substring(0, pc.path.lastIndexOf('/')) : '');
  }

  bool get canSend => page.canChange && page.writable && page.found == null;
  void _send() => page._send([for (final e in chosen) e.path], page.path);

  KeyEventResult _key(FocusNode n, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final alt = HardwareKeyboard.instance.isAltPressed;
    final rows = scroll.hasClients ? (scroll.position.viewportDimension / _Rows.rowHeight).floor() : 10;
    final VoidCallback? f = switch (e.logicalKey) {
      LogicalKeyboardKey.arrowDown => () => _move1(1, range: _Rows._shift),
      LogicalKeyboardKey.arrowUp => alt ? _up : () => _move1(-1, range: _Rows._shift),
      LogicalKeyboardKey.pageDown => () => _move1(rows, range: _Rows._shift),
      LogicalKeyboardKey.pageUp => () => _move1(-rows, range: _Rows._shift),
      LogicalKeyboardKey.home => () => _move1(-entries.length, range: _Rows._shift),
      LogicalKeyboardKey.end => () => _move1(entries.length, range: _Rows._shift),
      LogicalKeyboardKey.enter when chosen.length == 1 => () => _enter(chosen.first),
      LogicalKeyboardKey.backspace => _up,
      LogicalKeyboardKey.escape => _none,
      LogicalKeyboardKey.keyA when _Rows._ctrl => _all,
      LogicalKeyboardKey.f5 => pc.read,
      _ => null,
    };
    if (f == null) return KeyEventResult.ignored;
    f();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final ty = Ty.of(context);
    Widget nav(String key, IconData i, String tip, VoidCallback? f) => IconButton(key: ValueKey(key), tooltip: tip, onPressed: f, icon: Icon(i, size: 18));
    final l = chosen;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (_) => page.canChange && pc.path.isNotEmpty && pc.there,
      onAcceptWithDetails: (d) => page._bring(d.data, pc.path),
      builder: (context, over, _) => _Pane(
        over: over.isNotEmpty,
        child: Focus(
          focusNode: focus,
          onKeyEvent: _key,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _PaneTitle(Icons.computer, tr('This PC'), action: [
              if (pc.path.isNotEmpty && pc.there)
                SmallButton(tr('Open in the Explorer'), onPressed: () => Process.start('explorer', [pc.path.replaceAll('/', '\\')])),
            ]),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
              child: Row(children: [
                nav('pc-up', Icons.arrow_upward, tr('Parent folder (Alt + ↑)'), pc.path.isEmpty ? null : _up),
                nav('pc-home', Icons.home_outlined, tr('Project folder'), pc.home.isEmpty || pc.relative == '' ? null : () => pc.open(pc.home)),
                nav('pc-refresh', Icons.refresh, tr('Refresh (F5)'), pc.read),
                const SizedBox(width: 8),
                Expanded(
                  child: Container(
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(color: ty.p.sunken, borderRadius: BorderRadius.circular(6), border: Border.all(color: ty.p.rule)),
                    child: _Crumbs(pc.path, id: 'pc-crumb', root: tr('This PC'), onOpen: pc.open),
                  ),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: SizedBox(
                height: 32,
                child: Row(children: [
                  TextButton.icon(
                      key: const ValueKey('pc-send'),
                      style: TextButton.styleFrom(minimumSize: const Size(0, 32), padding: const EdgeInsets.symmetric(horizontal: 10), textStyle: ty.button.copyWith(fontSize: 13, fontWeight: FontWeight.w400)),
                      onPressed: canSend && l.isNotEmpty ? _send : null,
                      icon: const Icon(Icons.upload_outlined, size: 17),
                      label: Text(tr('Send to "{name}"', {'name': page.t.name}), overflow: TextOverflow.ellipsis)),
                ]),
              ),
            ),
            Expanded(
              child: LayoutBuilder(builder: (context, c) {
                final narrow = c.maxWidth < 700, tiny = c.maxWidth < 420;
                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _head('pc', narrow, tiny),
                  const SizedBox(height: 2),
                  Expanded(
                    child: entries.isEmpty
                        ? Center(
                            child: pc.there
                                ? EmptyState(icon: Icons.folder_open_outlined, title: tr('This folder is empty'))
                                : EmptyState(icon: Icons.folder_off_outlined, title: tr('This PC does not have this folder'), text: pc.path))
                        : GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _none,
                            child: Scrollbar(
                              controller: scroll,
                              child: ListView.builder(
                                  key: const ValueKey('pc-list'), controller: scroll, itemExtent: _Rows.rowHeight, itemCount: entries.length, itemBuilder: (_, i) => _row(entries[i], narrow, tiny)),
                            ),
                          ),
                  ),
                ]);
              }),
            ),
            Container(
              constraints: const BoxConstraints(minHeight: 36),
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
              decoration: BoxDecoration(color: ty.p.sunken, border: Border(top: BorderSide(color: ty.p.rule))),
              child: Row(children: [
                Expanded(
                  child: Text(
                      [
                        pl(entries.length, '{n} item', '{n} items', '{n} élément', '{n} éléments'),
                        if (l.isNotEmpty) pl(l.length, '{n} selected', '{n} selected', '{n} sélectionné', '{n} sélectionnés'),
                        if (l.any((e) => !e.folder)) fileSize(l.fold(0, (n, e) => n + (e.folder ? 0 : e.size))),
                      ].join('  ·  '),
                      style: ty.small,
                      overflow: TextOverflow.ellipsis),
                ),
                if (l.isEmpty && (page.pcMarks.isNotEmpty || page.targetMarks.isNotEmpty)) ...[
                  const _MarkDot(SideMark.differs),
                  Padding(padding: const EdgeInsets.only(left: 6, right: 14), child: Text(tr('not the same'), style: ty.small)),
                  const _MarkDot(SideMark.alone),
                  Padding(padding: const EdgeInsets.only(left: 6), child: Text(tr('only on one side'), style: ty.small)),
                ],
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _row(RemoteEntry e, bool narrow, bool tiny) {
    final on = selected.contains(e.path);
    final paths = on ? [for (final x in chosen) x.path] : [e.path];
    Widget row(bool over) => GestureDetector(
        key: ValueKey('pc-${e.name}'), behavior: HitTestBehavior.opaque, onTap: () => _press(e), child: MouseRegion(child: _line(e, narrow, tiny, over: over, mark: page.pcMarks[e.name])));
    final drag = Draggable<LocalDrag>(data: LocalDrag(paths), maxSimultaneousDrags: canSend && pc.path.isNotEmpty ? 1 : 0, dragAnchorStrategy: pointerDragAnchorStrategy, feedback: _Dragged(paths), child: row(false));
    if (!e.folder || e.link) return drag;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (_) => page.canChange,
      onAcceptWithDetails: (d) => page._bring(d.data, e.path),
      builder: (_, over, _) => over.isEmpty ? drag : row(true),
    );
  }
}
