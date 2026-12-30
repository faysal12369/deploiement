// The database settings of a target written into the site's config file (lib/site_config.dart).
import 'dart:convert';
import 'dart:io';

import 'package:deploiement/models.dart';
import 'package:deploiement/site_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final db = DbSettings(host: 'db.host', port: '3306', name: 'shop_prod', user: 'shop', pass: r"it's $5\#");
  String w(String rel, String s, [DbSettings? d]) => SiteConfig.write(rel, s, d ?? db);

  test('.env: values changed, missing ones added, the rest and its line ends kept', () {
    expect(w('.env', 'APP=x\r\n#DB_HOST=old\r\nDB_HOST=a\r\nDB_DATABASE=b\r\nDB_USERNAME=c\r\nDB_PASSWORD=d\r\nMAIL=e\r\n'),
        'APP=x\r\n#DB_HOST=old\r\nDB_HOST=db.host\r\nDB_DATABASE=shop_prod\r\nDB_USERNAME=shop\r\nDB_PASSWORD="it\'s \\\$5\\\\#"\r\nMAIL=e\r\nDB_PORT=3306\r\n');
    expect(w('.env', 'DB_NAME=b\nDB_USER=c', DbSettings(host: 'h', name: 'n', user: 'u', pass: 'a b')), "DB_NAME=n\nDB_USER=u\nDB_HOST=h\nDB_PORT=3306\nDB_PASS='a b'\n");
    expect(w('.env', 'DATABASE_URL="mysql://a:b@127.0.0.1:3306/x?serverVersion=8"\n', DbSettings(host: 'h', name: 'n', user: 'u', pass: 'p@s/')),
        'DATABASE_URL="mysql://u:p%40s%2F@h:3306/n?serverVersion=8"\n');
  });

  test('a class with commented settings next to the ones in use', () {
    const s = '''<?php
class Database {
    // private \$host = "old.host";
    private \$host = "localhost";
    private \$db_name = "shop"; # private \$db_name = "x";
    /* private \$username = "a"; */
    private \$username = "root";
    private \$password = "";
    public \$conn;
}
''';
    final out = w('config/db.php', s);
    expect(out, contains('// private \$host = "old.host";'));
    expect(out, contains("    private \$host = 'db.host';"));
    expect(out, contains("private \$db_name = 'shop_prod'; # private \$db_name = \"x\";"));
    expect(out, contains('/* private \$username = "a"; */'));
    expect(out, contains(r"private $password = 'it\'s $5\\#';"));
    expect(out.length - s.length < 60, true, reason: 'nothing else changed');
    expect(SiteConfig.write('config/db.php', out, db), out, reason: 'written twice: the same file');
  });

  test('define, const, arrays', () {
    expect(w('c.php', "<?php\ndefined('DB_NAME') || define('DB_NAME', 'a');\ndefine('DB_USER','b');define(\"DB_PASS\", \"c\"); define('DB_HOST', 'd');\ndefine('SITE_NAME','S');", DbSettings(host: 'h', name: 'n', user: 'u', pass: 'p')),
        "<?php\ndefined('DB_NAME') || define('DB_NAME', 'n');\ndefine('DB_USER','u');define(\"DB_PASS\", 'p'); define('DB_HOST', 'h');\ndefine('SITE_NAME','S');");
    // the mail settings beside them are not touched
    const a = "<?php\n\$cfg = [];\n\$cfg['base'] = [\n  'hote' => 'localhost', 'port' => 3306,\n  'nom' => 'x', 'utilisateur' => 'root', 'mot_de_passe' => '',\n];\n\$cfg['mail'] = ['host' => 'smtp', 'port' => 25, 'name' => 'Shop', 'user' => 'm', 'password' => 'secret'];\n";
    final out = w('inc/db.php', a, DbSettings(host: 'h', port: '3307', name: 'n', user: 'u', pass: 'p'));
    expect(out, contains("'hote' => 'h', 'port' => 3307,\n  'nom' => 'n', 'utilisateur' => 'u', 'mot_de_passe' => 'p',"));
    expect(out, contains("['host' => 'smtp', 'port' => 25, 'name' => 'Shop', 'user' => 'm', 'password' => 'secret']"));
    expect(w('c.php', "<?php return ['database' => ['host' => 'a', 'dbname' => 'b', 'user' => 'c', 'pass' => 'd']];", DbSettings(host: 'h', name: 'n', user: 'u', pass: 'p')),
        "<?php return ['database' => ['host' => 'h', 'dbname' => 'n', 'user' => 'u', 'pass' => 'p']];");
  });

  test('wp-config: the port goes with the host; elsewhere a port without a place is refused', () {
    const s = "<?php\ndefine( 'DB_NAME', 'wp' );\ndefine( 'DB_USER', 'a' );\ndefine( 'DB_PASSWORD', 'b' );\ndefine( 'DB_HOST', 'localhost' );\n";
    final d = DbSettings(host: 'h', port: '3307', name: 'n', user: 'u', pass: 'p');
    expect(w('wp-config.php', s, d), contains("define( 'DB_HOST', 'h:3307' );"));
    expect(() => w('config.php', s, d), throwsA(isA<SiteConfigError>()));
  });

  test('refused, never guessed: nothing found, settings from the environment, two connections, a value twice', () {
    for (final s in [
      '<?php echo 1;',
      "<?php \$mail = ['host' => 'smtp', 'user' => 'a', 'password' => 'b'];",
      "<?php define('DB_HOST', getenv('DB_HOST')); define('DB_NAME', getenv('DB_NAME'));",
      "<?php \$c = ['db1' => ['host'=>'a','name'=>'b','user'=>'c','pass'=>'d'], 'db2' => ['host'=>'a','name'=>'b','user'=>'c','pass'=>'d']];",
      "<?php \$host='a'; \$dbname='b'; \$user='c'; \$pass='d'; \$host='z';",
    ]) {
      expect(() => w('x.php', s), throwsA(isA<SiteConfigError>()), reason: s);
      expect(SiteConfig.holds('x.php', s), false, reason: s);
    }
  });

  test('passwords are never shown in the comparison', () {
    final (a, b) = SiteConfig.mask('db.php', "<?php \$host='a'; \$dbname='b'; \$user='c'; \$pass='old1';", "<?php \$host='a'; \$dbname='b'; \$user='c'; \$pass='new1';");
    expect('$a$b', isNot(anyOf(contains('old1'), contains('new1'))));
    expect(a == b, false, reason: 'a change is seen');
    final (c, d) = SiteConfig.mask('.env', 'APP_KEY=k1\nDB_PASSWORD=old1\n', 'APP_KEY=k1\nDB_PASSWORD=new1\n');
    expect('$c$d', isNot(anyOf(contains('old1'), contains('new1'), contains('k1'))));
    expect(c.split('\n').first, d.split('\n').first);
  });

  test('the files of a project, and a file that does not exist yet', () async {
    final d = Directory.systemTemp.createTempSync('site_config');
    addTearDown(() => d.deleteSync(recursive: true));
    void put(String rel, String s) => File('${d.path}/$rel')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(s);
    put('config/app.php', "<?php\ndefined('DB_HOST') || define('DB_HOST', 'a');\ndefined('DB_NAME') || define('DB_NAME', 'b');\ndefined('DB_USER') || define('DB_USER', 'c');\n");
    put('config/mail.php', "<?php return ['host' => 'x'];");
    put('vendor/x/config.php', "<?php \$host='a'; \$dbname='b'; \$user='c'; \$pass='d';");
    put('.env.example', 'APP=1\nDB_HOST=\nDB_DATABASE=\n');
    expect(await SiteConfig.candidates(d.path), ['config/app.php']);
    final env = utf8.decode(SiteConfig.build('.env', null, DbSettings(host: 'h', name: 'n', user: 'u', pass: 'p'), d.path));
    expect(env, 'APP=1\nDB_HOST=h\nDB_DATABASE=n\nDB_PORT=3306\nDB_USERNAME=u\nDB_PASSWORD=p\n');
    final local = utf8.decode(SiteConfig.build('config/app.local.php', null, db, d.path));
    expect(local, startsWith('<?php\n// Database settings written by Déploiement.\ndefined(\'DB_HOST\') || define(\'DB_HOST\', \'db.host\');'));
    final kept = utf8.decode(SiteConfig.build('config/app.local.php', utf8.encode("<?php\ndefine('SESSION', 'x');\n"), db, d.path));
    expect(kept, contains("define('SESSION', 'x');"));
    expect(utf8.decode(SiteConfig.build('config/app.local.php', utf8.encode(kept), db, d.path)), kept, reason: 'a second time: the same file');
  });
}
