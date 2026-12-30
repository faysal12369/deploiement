// The agent runs on PHP 8.0 and later: on the PC as on the servers. Nothing newer may slip into it (30/12/2026: a number
// written 0o100644, PHP 8.1, stopped every simulation on a PC with PHP 8.0). Run: flutter test test/php_versions_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:deploiement/agent_client.dart';
import 'package:deploiement/local.dart';
import 'package:deploiement/models.dart';

/// What PHP 8.0 does not know, found in the code read as PHP reads it (texts and comments apart).
const _newer = r'''
$t = array_values(array_filter(PhpToken::tokenize(file_get_contents($argv[1])), fn($x) => !$x->isIgnorable()));
$bad = []; $defs = []; $depth = 0; $params = -1;
foreach ($t as $i => $x) if ($x->text === 'function' && isset($t[$i + 1])) $defs[strtolower($t[$i + 1]->text)] = 1;
$functions = ['array_is_list', 'fsync', 'fdatasync', 'enum_exists', 'mysqli_execute_query', 'curl_upkeep', 'openssl_cipher_key_length', 'ini_parse_quantity', 'memory_reset_peak_usage',
    'libxml_get_external_entity_loader', 'json_validate', 'mb_str_pad', 'str_increment', 'str_decrement', 'stream_context_set_options', 'array_find', 'array_find_key', 'array_any', 'array_all',
    'mb_trim', 'mb_ltrim', 'mb_rtrim', 'mb_ucfirst', 'mb_lcfirst', 'array_first', 'array_last', 'http_get_last_response_headers', 'http_clear_last_response_headers', 'fpow', 'gc_status_full'];
foreach ($t as $i => $x) {
    $s = strtolower($x->text); $next = $t[$i + 1]->text ?? ''; $prev = $t[$i - 1]->text ?? '';
    $say = function (string $what) use (&$bad, $x) { $bad[] = 'line ' . $x->line . ': ' . $what; };
    if ($x->id === T_LNUMBER && preg_match('/^0o/i', $x->text)) $say('octal number ' . $x->text);
    if ($x->id === T_ENUM) $say('enum');
    if ($x->id === T_READONLY) $say('readonly');
    if ($x->id === T_ELLIPSIS && $prev === '(' && $next === ')') $say('f(...)');
    if ($x->id === T_FINAL && ($next === 'const' || ($t[$i + 2]->text ?? '') === 'const')) $say('final const');
    if ($x->id === T_AMPERSAND_NOT_FOLLOWED_BY_VAR_OR_VARARG && $params >= 0) $say('A&B type');
    if ($x->id === T_CONST && in_array($t[$i + 1]->id, [T_STRING, T_ARRAY], true) && $t[$i + 2]->text !== '=') $say('typed constant');
    if ($x->id === T_STRING && $next === '(' && in_array($s, $functions, true) && !isset($defs[$s]) && !in_array($prev, ['->', '?->', '::', 'function'], true)) $say($x->text . '()');
    if ($s === 'function' || $s === 'fn') { $params = 0; }
    if ($params >= 0 && $x->text === '(') $params++;
    if ($params > 0 && $x->id === T_NEW && $prev === '=') $say('new in a default value');
    if ($params > 0 && $x->text === ')' && --$params === 0) $params = -1;
}
echo implode("\n", $bad);
''';

Future<String> _check(String code) async {
  final d = Directory.systemTemp.createTempSync('php-versions');
  try {
    final checker = File('${d.path}/check.php')..writeAsStringSync('<?php\n$_newer');
    final f = File('${d.path}/code.php')..writeAsStringSync(code);
    final r = await Process.run(await Local(AppSettings()).php(), ['-n', checker.path, f.path]);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    return '${r.stdout}'.trim();
  } finally {
    d.deleteSync(recursive: true);
  }
}

void main() {
  test('the agent holds nothing newer than PHP 8.0', () async {
    expect(await _check(File('assets/agent/deploy-agent.php').readAsStringSync()), '');
    // the check itself sees what it looks for
    for (final (code, said) in [
      (r'$a = 0o100644;', 'octal'),
      (r'$a = strlen(...);', 'f(...)'),
      (r'class A { public readonly int $x; }', 'readonly'),
      (r'enum A { case B; }', 'enum'),
      (r'array_is_list([]);', 'array_is_list'),
      (r'function a(A&B $x) {}', 'A&B'),
      (r'function a($x = new A()) {}', 'new in'),
      (r'class A { final const B = 1; }', 'final const'),
    ]) {
      expect(await _check('<?php\n$code'), contains(said));
    }
    expect(await _check("<?php\n// 0o644 readonly\n\$a = '0o644 enum'; \$b = 0100644; \$c = fn() => new A(); \$d = f(new A());"), '');
  });

  test('the PHP of this PC: the first recent enough, a clear answer when there is none', () async {
    final v = {'five': '5.2.17', 'seven': '7.4.33', 'eight': '8.0.30', 'last': '8.4.1', 'mute': null};
    Future<String> choose(List<String> l) => Local.choosePhp(l, (e) async => v[e]);
    expect(await choose(['seven', 'eight', 'last']), 'eight');
    expect(await choose(['mute', 'five', 'last']), 'last');
    expect(await choose(['five', 'mute']), 'mute');
    await expectLater(choose(['seven', 'five']), throwsA(isA<AgentError>().having((e) => '$e', 'said', allOf(contains('7.4.33'), contains('8.0'), contains('seven')))));
    await expectLater(choose([]), throwsA(isA<AgentError>().having((e) => '$e', 'said', contains('not found'))));
  });
}
