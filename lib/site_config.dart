// The database settings of a target, written into the site's own config file: .env, wp-config.php, define('DB_…'),
// variables ($host, $db_name…) or an array ('host' => …). Only the values change, the rest of the file stays as it
// is; commented lines are never read. A file that is not understood is refused with the reason, never guessed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'i18n.dart';
import 'models.dart';

enum _Key { host, port, name, user, pass }

/// A value in a file: where it is, between which quotes, what it is.
class _Spot {
  _Spot(this.key, this.start, this.end, this.text, {this.clear = false, this.group = ''});
  final _Key key;
  final int start, end;
  final String text; // as written, quotes included
  final bool clear; // the name says "database" (DB_HOST, $dbname…), not only "host" or "name"
  final String group;
}

class SiteConfigError implements Exception {
  SiteConfigError(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract final class SiteConfig {
  static String clean(String rel) => rel.trim().replaceAll('\\', '/').replaceAll(RegExp(r'^(\./|/)+'), '');
  static bool isEnv(String rel) => RegExp(r'^\.env($|\.)|\.env$', caseSensitive: false).hasMatch(p.posix.basename(clean(rel)));

  /// Whether [text] holds database settings that [write] can change.
  static bool holds(String rel, String text) {
    try {
      return isEnv(rel) ? RegExp(r'^[ \t]*(export[ \t]+)?(DB_(HOST|DATABASE|NAME|USERNAME|USER)|DATABASE_URL)[ \t]*=', multiLine: true).hasMatch(text) : _php(text).isNotEmpty;
    } on SiteConfigError {
      return false;
    }
  }

  /// [text] with the settings of [db]; what is not a database setting is kept to the letter.
  static String write(String rel, String text, DbSettings db) {
    if (isEnv(rel)) return env(text, db);
    final spots = _php(text);
    if (spots.isEmpty) {
      throw SiteConfigError(tr('No database settings the app can change were found in {file} (DB_HOST, \$host, \'host\' => …, written as plain text). Choose another file, or read them on the target.', {'file': rel}));
    }
    final has = {for (final s in spots) s.key};
    final port = db.port.trim().isEmpty ? '3306' : db.port.trim();
    final wp = p.posix.basename(rel).toLowerCase() == 'wp-config.php';
    final missing = [
      if (!has.contains(_Key.host) && db.host != 'localhost' && db.host != '127.0.0.1') tr('Host'),
      if (!has.contains(_Key.port) && port != '3306' && !(wp && has.contains(_Key.host))) tr('Port'),
      if (!has.contains(_Key.name)) tr('Database'),
      if (!has.contains(_Key.user)) tr('User'),
      if (!has.contains(_Key.pass) && db.pass.isNotEmpty) tr('Password'),
    ];
    if (missing.isNotEmpty) throw SiteConfigError(tr('{file} has no place for: {list}. Nothing was written.', {'file': rel, 'list': missing.join(', ')}));
    return _replace(text, spots, (s) => switch (s.key) {
          _Key.host => phpString(wp && port != '3306' ? '${db.host}:$port' : db.host),
          _Key.port => RegExp(r'^\d+$').hasMatch(s.text) && RegExp(r'^\d+$').hasMatch(port) ? port : phpString(port),
          _Key.name => phpString(db.name),
          _Key.user => phpString(db.user),
          _Key.pass => phpString(db.pass),
        });
  }

  /// Both versions of a file with their secrets hidden; a password that changes is said so, not shown.
  static (String, String) mask(String rel, String a, String b) {
    const dots = '••••••••';
    if (isEnv(rel)) {
      final re = RegExp(r'^([ \t]*(?:export[ \t]+)?(\w*(?:PASS|SECRET|KEY|TOKEN|DATABASE_URL)\w*)[ \t]*=)(.*)$', multiLine: true, caseSensitive: false);
      final before = {for (final m in re.allMatches(a)) m[2]!: m[3]!.trim()}, after = {for (final m in re.allMatches(b)) m[2]!: m[3]!.trim()};
      String hide(String s, String which) => s.replaceAllMapped(re, (m) {
            final k = m[2]!;
            return m[3]!.trim().isEmpty ? m[0]! : '${m[1]}$dots${before[k] == after[k] ? '' : ' $which'}';
          });
      return (hide(a, tr('(old)')), hide(b, tr('(new)')));
    }
    List<_Spot> pass(String s) {
      try {
        return [for (final x in _php(s)) if (x.key == _Key.pass) x];
      } on SiteConfigError {
        return const [];
      }
    }

    final x = pass(a), y = pass(b);
    String value(List<_Spot> l) => l.isEmpty ? '' : l.first.text.replaceAll('"', "'");
    final same = value(x) == value(y);
    return (_replace(a, x, (_) => "'$dots${same ? '' : ' ${tr('(old)')}'}'"), _replace(b, y, (_) => "'$dots${same ? '' : ' ${tr('(new)')}'}'"));
  }

  /// The settings as PHP constants, each only when it is not defined yet: for a file read before the project's own.
  static String phpBlock(DbSettings db) => [
        for (final (k, v) in [
          ('DB_HOST', db.host),
          ('DB_PORT', db.port.isEmpty ? '3306' : db.port),
          ('DB_NAME', db.name),
          ('DB_USER', db.user),
          ('DB_PASS', db.pass),
          ('DB_PASSWORD', db.pass),
        ])
          "defined('$k') || define('$k', ${phpString(v)});\n",
      ].join();

  /// [block] put first in a PHP file.
  static String onTop(String text, String comment, String block) =>
      text.startsWith('<?php') ? '<?php\n$comment\n$block${text.substring(5)}' : '<?php\n$comment\n$block${text.isEmpty ? '' : '?>\n$text'}';

  static String phpString(String v) => "'${v.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";

  // -------------------------------------------------------------------------------------------------------------------
  //  .env
  // -------------------------------------------------------------------------------------------------------------------

  static RegExp _line(String key) => RegExp('^([ \\t]*(?:export[ \\t]+)?$key[ \\t]*=).*\$', multiLine: true);

  static String envValue(String v) {
    if (!RegExp(r'''[\s#"$\\`]|^'|'$''').hasMatch(v)) return v;
    return v.contains("'") ? '"${v.replaceAllMapped(RegExp(r'[\\"$]'), (m) => '\\${m[0]}')}"' : "'$v'";
  }

  /// [add]: the settings that are not in the file are added at its end.
  static String env(String text, DbSettings db, {bool add = true}) {
    var s = text;
    final port = db.port.isEmpty ? '3306' : db.port;
    final url = RegExp(r'^([ \t]*(?:export[ \t]+)?DATABASE_URL[ \t]*=[ \t]*)(["' "'" r']?)(mysql|mariadb|mysqli|pdo-mysql)://[^/\s]*/[^?\s"' "'" r']*(.*)$', multiLine: true);
    final keys = [
      (['DB_HOST'], db.host),
      (['DB_PORT'], port),
      (['DB_DATABASE', 'DB_NAME'], db.name),
      (['DB_USERNAME', 'DB_USER'], db.user),
      (['DB_PASSWORD', 'DB_PASS'], db.pass),
    ];
    final any = keys.any((k) => k.$1.any((x) => _line(x).hasMatch(s)));
    if (url.hasMatch(s)) {
      String e(String v) => Uri.encodeComponent(v);
      s = s.replaceAllMapped(url, (m) => '${m[1]}${m[2]}${m[3]}://${e(db.user)}${db.pass.isEmpty ? '' : ':${e(db.pass)}'}@${db.host}:$port/${e(db.name)}${m[4]}');
      if (!any) return s;
    }
    final plain = _line('DB_NAME').hasMatch(s) || _line('DB_USER').hasMatch(s) || _line('DB_PASS').hasMatch(s); // DB_NAME, not DB_DATABASE
    final more = <String>[];
    for (final (names, v) in keys) {
      final there = [for (final n in names) if (_line(n).hasMatch(s)) n];
      for (final n in there) {
        s = s.replaceAllMapped(_line(n), (m) => '${m[1]}${envValue(v)}');
      }
      if (there.isEmpty) more.add('${plain ? names.last : names.first}=${envValue(v)}');
    }
    if (!add || more.isEmpty) return s;
    final nl = s.contains('\r\n') ? '\r\n' : '\n';
    return '$s${s.isEmpty || s.endsWith('\n') ? '' : nl}${more.join(nl)}$nl';
  }

  // -------------------------------------------------------------------------------------------------------------------
  //  PHP
  // -------------------------------------------------------------------------------------------------------------------

  static String _replace(String text, List<_Spot> spots, String Function(_Spot) by) {
    final l = [...spots]..sort((a, b) => a.start - b.start);
    final out = StringBuffer();
    var at = 0;
    for (final s in l) {
      out
        ..write(text.substring(at, s.start))
        ..write(by(s));
      at = s.end;
    }
    return '$out${text.substring(at)}';
  }

  /// The PHP code alone, every character at its place: comments and what is outside PHP become spaces.
  static String _code(String s) {
    final out = StringBuffer();
    var i = 0;
    void blank(int to) {
      for (; i < to; i++) {
        out.write(s[i] == '\n' ? '\n' : ' ');
      }
    }

    int find(Pattern x) {
      final n = s.indexOf(x, i);
      return n < 0 ? s.length : n;
    }

    while (i < s.length) {
      final open = RegExp(r'<\?(php|=)?', caseSensitive: false).matchAsPrefix(s, find(RegExp(r'<\?(php\b|=|\s)', caseSensitive: false)));
      blank(open?.end ?? s.length);
      while (i < s.length) {
        final c = s[i];
        if (s.startsWith('?>', i)) {
          blank(i + 2);
          break;
        }
        if (s.startsWith('/*', i)) {
          final e = s.indexOf('*/', i + 2);
          blank(e < 0 ? s.length : e + 2);
        } else if (s.startsWith('//', i) || (c == '#' && !s.startsWith('#[', i))) {
          blank(find(RegExp(r'\r|\n|\?>')));
        } else if (c == "'" || c == '"') {
          var e = i + 1;
          while (e < s.length && s[e] != c) {
            e += s[e] == r'\' ? 2 : 1;
          }
          e = e + 1 > s.length ? s.length : e + 1;
          out.write(s.substring(i, e));
          i = e;
        } else {
          out.write(c);
          i++;
        }
      }
    }
    return '$out';
  }

  static const _value = r'''('(?:[^'\\]|\\[\s\S])*'|"(?:[^"\\$]|\\[\s\S])*"|\d+|null|NULL)''';

  static (_Key, bool)? _keyOf(String name) {
    final n = name.toLowerCase().replaceAll('-', '_');
    final m = RegExp(r'^(?:my)?(?:database|mysql|bdd|db|bd)_?(.*)$').firstMatch(n);
    if (n == 'database' || n == 'dbase' || (m != null && m[1]!.isEmpty)) return (_Key.name, true);
    final rest = m == null ? n : m[1]!;
    final k = switch (rest) {
      'host' || 'hote' || 'hostname' || 'server' || 'serveur' || 'servername' || 'server_name' => _Key.host,
      'port' => _Key.port,
      'name' || 'nom' || 'base' || 'database' || 'dbname' => _Key.name,
      'user' || 'username' || 'user_name' || 'login' || 'utilisateur' => _Key.user,
      'pass' || 'password' || 'passwd' || 'pwd' || 'mot_de_passe' || 'motdepasse' || 'mdp' => _Key.pass,
      _ => null,
    };
    return k == null ? null : (k, m != null || rest == 'dbname' || rest == 'database');
  }

  /// The settings of the site's one database connection; empty: none. Several, and no way to tell: an error.
  static List<_Spot> _php(String text) {
    final code = _code(text);
    final found = <String, List<_Spot>>{};
    void add(RegExpMatch m, String name, String group, {bool must = false}) {
      final k = _keyOf(name);
      if (k == null || must && !k.$2) return;
      final v = m.namedGroup('v')!;
      final start = m.end - m.namedGroup('end')!.length - v.length;
      (found[group] ??= []).add(_Spot(k.$1, start, start + v.length, v, clear: k.$2, group: group));
    }

    final v = '(?<v>$_value)';
    for (final m in RegExp('\\bdefine\\s*\\(\\s*([\'"])(\\w+)\\1\\s*,\\s*$v(?<end>\\s*[,)])', caseSensitive: false).allMatches(code)) {
      add(m, m[2]!, 'define', must: true);
    }
    for (final m in RegExp('\\bconst\\s+(?:string\\s+)?(\\w+)\\s*=\\s*$v(?<end>\\s*[;,])', caseSensitive: false).allMatches(code)) {
      add(m, m[1]!, 'const');
    }
    for (final m in RegExp('(?:(?<![\\w>:\$])\\\$|\\\$this->)(\\w+)\\s*=\\s*$v(?<end>\\s*;)').allMatches(code)) {
      add(m, m[1]!, 'var');
    }
    for (final m in RegExp('\\\$(\\w+(?:\\[[\'"]\\w+[\'"]\\])*)\\[([\'"])(\\w+)\\2\\]\\s*=\\s*$v(?<end>\\s*;)').allMatches(code)) {
      add(m, m[3]!, 'item ${m[1]}');
    }
    for (final m in RegExp('([\'"])(\\w+)\\1\\s*=>\\s*$v(?<end>\\s*(?:[,\\])]|\$))', multiLine: true).allMatches(code)) {
      add(m, m[2]!, 'array ${_arrayAt(code, m.start)}');
    }

    // a connection: its name, its user, and a host or a password
    bool whole(List<_Spot> l) {
      final k = {for (final s in l) s.key};
      return k.contains(_Key.name) && k.contains(_Key.user) && (k.contains(_Key.host) || k.contains(_Key.pass));
    }

    bool database(String group, List<_Spot> l) => l.any((s) => s.clear) || RegExp(r'(db|bdd|base|database|mysql|mariadb|connexion|connection)', caseSensitive: false).hasMatch(group.replaceFirst('array', ''));
    final sure = [for (final e in found.entries) if (whole(e.value) && database(e.key, e.value)) e.value];
    if (sure.isEmpty) return const [];
    if (sure.length > 1) throw SiteConfigError(tr('This file holds several database connections: the app cannot tell which one is the site\'s.'));
    var spots = sure.single;
    // "$name" next to "$dbname": the clear one is the database
    for (final k in _Key.values) {
      if (spots.any((s) => s.key == k && s.clear)) spots = [for (final s in spots) if (s.key != k || s.clear) s];
    }
    for (final k in _Key.values) {
      final l = [for (final s in spots) if (s.key == k) s];
      // DB_HOST in an "if" and in its "else": both, whichever the server takes. "$host" twice: two things.
      if (l.length > 1 && l.any((s) => !s.clear)) {
        throw SiteConfigError(tr('This file sets the same database value several times: keep one and put the others in comments.'));
      }
    }
    return spots;
  }

  /// The array an item is in: where it opens, and the name it has.
  static String _arrayAt(String code, int at) {
    var depth = 0;
    for (var i = at - 1; i >= 0; i--) {
      final c = code[i];
      if (c == "'" || c == '"') {
        i--;
        while (i >= 0 && !(code[i] == c && (i == 0 || code[i - 1] != r'\'))) {
          i--;
        }
      } else if (c == ']' || c == ')') {
        depth++;
      } else if (c == '[' || c == '(') {
        if (depth-- > 0) continue;
        final before = code.substring(i > 120 ? i - 120 : 0, i);
        final name = RegExp(r'''(\w+)['"]?\]?\s*(?:=>|=)\s*(?:array\s*)?$''').firstMatch(before)?.group(1) ?? '';
        return '$i $name';
      }
    }
    return '';
  }

  // -------------------------------------------------------------------------------------------------------------------
  //  The files of a project
  // -------------------------------------------------------------------------------------------------------------------

  /// UTF-8, else Latin-1: written back the same way.
  static (String, Encoding) decode(List<int> bytes) {
    try {
      return (utf8.decode(bytes), utf8);
    } on FormatException {
      return (latin1.decode(bytes), latin1);
    }
  }

  static Uint8List encode(String text, Encoding by) {
    try {
      return Uint8List.fromList(by.encode(text));
    } on ArgumentError {
      return Uint8List.fromList(utf8.encode(text));
    }
  }

  static bool _worth(String rel) =>
      !RegExp(r'\.(example|sample|dist|template|test|testing)$|exemple|example|sample', caseSensitive: false).hasMatch(rel) &&
      (isEnv(rel) || RegExp(r'(^|/)(config|conf|includes?|inc)/[^/]+\.php$', caseSensitive: false).hasMatch(rel) || RegExp(r'(config|conf|conn|cnx|db|bdd|database|base|setting|param|init|local)[^/]*\.php$', caseSensitive: false).hasMatch(p.posix.basename(rel)));

  static const _skip = {'.git', '.deploy', '.idea', '.vscode', 'vendor', 'node_modules', 'storage', 'uploads', 'cache', 'tests', 'test', 'assets', 'public', 'dist', 'build'};

  /// The files of a project that hold its database settings (relative paths), the likeliest first.
  static Future<List<String>> candidates(String folder) async {
    final out = <String>[];
    var seen = 0;
    Future<void> walk(Directory d, int depth) async {
      final List<FileSystemEntity> l;
      try {
        l = await d.list(followLinks: false).toList();
      } on FileSystemException {
        return;
      }
      for (final e in l) {
        if (seen > 4000) return;
        final name = p.basename(e.path);
        if (e is Directory) {
          if (depth < 3 && !_skip.contains(name.toLowerCase())) await walk(e, depth + 1);
        } else if (e is File) {
          seen++;
          final rel = p.relative(e.path, from: folder).replaceAll('\\', '/');
          if (!_worth(rel)) continue;
          try {
            if (await e.length() < 300 * 1024 && holds(rel, decode(await e.readAsBytes()).$1)) out.add(rel);
          } on FileSystemException {
            continue; // locked: not proposed
          }
        }
      }
    }

    if (folder.trim().isNotEmpty) await walk(Directory(folder), 0);
    int rank(String r) => r == '.env' ? 0 : isEnv(r) ? 2 : r.endsWith('.local.php') ? 0 : r == 'wp-config.php' ? 0 : 1;
    int depth(String r) => '/'.allMatches(r).length;
    return out..sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : depth(a) != depth(b) ? depth(a) - depth(b) : a.compareTo(b));
  }

  /// Whether the project reads DB_… constants that another file may define first (defined('DB_…') || define(…)).
  static bool guarded(String folder) {
    for (final d in [folder, p.join(folder, 'config'), p.join(folder, 'includes'), p.join(folder, 'inc')]) {
      if (!Directory(d).existsSync()) continue;
      for (final f in Directory(d).listSync(followLinks: false).whereType<File>()) {
        if (!f.path.toLowerCase().endsWith('.php') || f.lengthSync() > 300 * 1024) continue;
        if (RegExp(r'''defined\s*\(\s*['"]DB_(NAME|HOST|USER)''').hasMatch(_code(decode(f.readAsBytesSync()).$1))) return true;
      }
    }
    return false;
  }

  /// The site's config for a target. [current]: the file it starts from (null: none yet). [folder]: the project.
  static Uint8List build(String rel, List<int>? current, DbSettings db, String folder) {
    if (current == null && isEnv(rel)) {
      final models = [for (final n in ['.env.example', '.env.sample', '.env.dist']) File(p.join(folder, p.dirname(rel), n))];
      final model = models.where((f) => f.existsSync()).firstOrNull;
      return encode(write(rel, model == null ? '' : decode(model.readAsBytesSync()).$1, db), utf8);
    }
    final (text, by) = decode(current ?? const []);
    if (rel.toLowerCase().endsWith('.php') && _php(text).isEmpty && guarded(folder)) {
      return encode(onTop(text, '// Database settings written by Déploiement.', phpBlock(db)), by);
    }
    if (current == null) throw SiteConfigError(tr('{file} exists neither in the project nor on the target, and the app does not know how this project reads its settings.', {'file': rel}));
    return encode(write(rel, text, db), by);
  }
}
