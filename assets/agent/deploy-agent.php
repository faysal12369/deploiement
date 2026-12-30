<?php
declare(strict_types=1);

/**
 * deploy-agent.php — the agent of "Déploiement" (source: assets/agent/ of the app).
 *
 * One self-contained file for ANY PHP + MySQL/MariaDB project. The app places it in the project's root folder on a
 * target (shared hosting such as Hostinger, a VPS, an office server) under a random name. It obeys only the app: every
 * request carries the token whose SHA-256 is written below. All the work happens on the target itself, so the target's
 * database never has to accept outside connections.
 *
 * WEB MODE  (POST ?a=<action>, JSON body, header X-Deploy-Token)
 *   status          PHP, extensions, database (and where its settings come from), last release, limits
 *   configure       store the database connection in the agent's private folder (otherwise: auto-detected from
 *                   .env, wp-config.php or define('DB_…') in config/*.php)
 *   upload          one chunk of a file (raw body; ?name=…&offset=…) ; upload_done checks its SHA-256
 *   plan            what a release would change: new / changed / removed files, pending migrations
 *   backup          database (.sql.gz) and files (.zip) backup, step by step
 *   migrate         run pending migrations (recorded in the `_deploy_migrations` table)
 *   apply_files     write the release's files (only those that differ), remove files dropped from the project
 *   sync            upsert the rows of the tables whose data is sent (never deletes), step by step — dry_run: true = simulation
 *   counts          exact number of rows of every table
 *   verify          tables and columns of the developer's database still missing on the target
 *   tables          the structure of chosen tables made like the developer's: table created, columns and indexes
 *                   added, columns changed - never a column, an index or a row removed. dry_run: true = simulation
 *   import_db       load a full database copy (.sql / .sql.gz) step by step ; replace: true drops the tables first
 *   create_db       create the target database when it does not exist (its settings are known, the database is not)
 *   mark_migrations record every migration of a release as applied (after importing an up-to-date copy)
 *   export          the database (.sql) or the database and the files (.zip with a manifest and checksums), made in the
 *                   private folder, brought to the PC by the app, then removed. The target is only read
 *   restore_check   checks a .sql / .zip and compares it with the target: nothing changed
 *   restore_run     applies it once confirmed: recovery point, database, files, checks; an error puts everything back
 *   restore_undo    puts back the recovery point of a restoration
 *   fs_…            the file manager: list, search, new folder, move, bin, send, download — the project folder only
 *   summary         tables and row counts of the target database
 *   list, download, delete   files of the private folder (packages, backups)
 *   schema_sql      the structure as SQL (CREATE TABLE / VIEW), for the Delta Schéma tool
 *   inventory       rows of each table recognised by a natural key (never the id), to compare two databases
 *
 * CLI MODE  (on the developer's PC, run by the app):  php deploy-agent.php cli <action> <config.json> <output>
 *   schema, sync_export, tables_ddl, dump, summary, structure, schema_sql, inventory, import — same database code, local database
 *   given in config.json.
 *
 * Files never touched by a release: the "keep" patterns of the project (.env, uploads/…), the private folder, the
 * agent itself, .git/.
 */

const TOKEN_SHA256  = '{{TOKEN_SHA256}}';   // written by the app when it places the agent
const PRIVATE_DIR   = '{{PRIVATE_DIR}}';    // relative to this folder: ".deploy", "../.deploy-myshop"…
const AGENT_VERSION = 10;
const WORK_SECONDS  = 15.0;                 // work per request; long tasks resume where they stopped
/** Columns that name a row when two databases are compared, the first present wins (after the key). */
const DP_LABELS = ['numero', 'code', 'raison_sociale', 'nom', 'name', 'title', 'titre', 'intitule', 'libelle', 'label',
                   'full_name', 'username', 'email', 'objet', 'setting_key', 'designation', 'slug', 'sku'];
/** Files that hold secrets: never in an export, never written by a restoration, never shown by the file manager. */
const DP_SENSITIVE = ['.env', '.env.*', '*.env', 'wp-config.php', '*.local.php', '.htpasswd', 'auth.json', '*.pem', '*.key', '*.pfx', '*.p12', '*.ppk', 'id_rsa*',
    'id_ed25519*', '.aws/', '.ssh/', 'credentials*.json', 'service-account*.json', '.git-credentials', '.my.cnf', '.netrc', '.pgpass'];
/** Settings of a session carried from one step of a load to the next. */
const DP_SESSION = ['sql_mode', 'time_zone', 'foreign_key_checks', 'unique_checks', 'character_set_client', 'character_set_results', 'collation_connection'];

define('DP_ROOT', str_replace('\\', '/', __DIR__));
define('DP_START', microtime(true));

@ini_set('display_errors', '0');
error_reporting(E_ALL);
$GLOBALS['dp_warnings'] = [];
set_error_handler(static function (int $no, string $msg, string $f = '', int $l = 0): bool {
    if (error_reporting() & $no) {
        $GLOBALS['dp_warnings'][] = $msg . ' (' . basename($f) . ':' . $l . ')';
    }
    return true;
});

if (PHP_SAPI === 'cli') {
    exit(dpCli($argv ?? []));
}

@set_time_limit(300);
@ignore_user_abort(true);
ob_start();

if (strlen(TOKEN_SHA256) !== 64 || !ctype_xdigit(TOKEN_SHA256)) {
    dpRespond(['ok' => false, 'code' => 'not_configured', 'message' => 'Agent not configured.'], 503);
}
$token = (string)($_SERVER['HTTP_X_DEPLOY_TOKEN'] ?? '');
if ($token === '' || !hash_equals(TOKEN_SHA256, hash('sha256', $token))) {
    usleep(800000);
    dpRespond(['ok' => false, 'code' => 'denied', 'message' => 'Access denied.'], 403);
}
if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'POST') {
    dpRespond(['ok' => false, 'message' => 'POST expected.'], 405);
}

$A = (string)($_GET['a'] ?? '');
$P = $A === 'upload' ? $_GET : (json_decode((string)file_get_contents('php://input'), true) ?: []);
if (is_numeric($P['step_seconds'] ?? null)) {
    $GLOBALS['dp_seconds'] = max(0.0, min(WORK_SECONDS - 2, (float)$P['step_seconds']));
}

try {
    dpPrepare();
    if (!str_ends_with(basename(__FILE__), '-next.php') && $A !== 'update_agent' && is_file(DP_ROOT . '/' . dpNextName())) {
        @unlink(DP_ROOT . '/' . dpNextName());   // what is left of an update
    }
    dpRespond(match ($A) {
        'status'          => aStatus(),
        'configure'       => aConfigure($P),
        'upload'          => aUpload($P),
        'upload_done'     => aUploadDone($P),
        'plan'            => aPlan($P),
        'backup'          => aBackup($P),
        'migrate'         => aMigrate($P),
        'apply_files'     => aApplyFiles($P),
        'sync'            => aSync($P),
        'verify'          => aVerify($P),
        'tables'          => aTables($P),
        'import_db'       => aImportDb($P),
        'create_db'       => aCreateDb(),
        'mark_migrations' => aMarkMigrations($P),
        'export'          => aExport($P),
        'restore_check'   => aRestoreCheck($P),
        'restore_run'     => aRestoreRun($P),
        'restore_undo'    => aRestoreUndo($P),
        'job_delete'      => aJobDelete($P),
        'fs_list'         => aFsList($P),
        'fs_search'       => aFsSearch($P),
        'fs_mkdir'        => aFsMkdir($P),
        'fs_move'         => aFsMove($P),
        'fs_delete'       => aFsDelete($P),
        'fs_bin'          => aFsBin(),
        'fs_bin_do'       => aFsBinDo($P),
        'fs_put'          => aFsPut($P),
        'fs_read'         => aFsRead($P),
        'fs_download'     => aFsDownload($P),
        'summary'         => dpSummary(dpPdo()),
        'counts'          => ['ok' => true, 'tables' => (object)dpCounts(dpPdo())],
        'list'            => aList(),
        'download'        => aDownload($P),
        'delete'          => aDelete($P),
        'file'            => aFile($P),
        'compare'         => aCompare($P),
        'update_agent'    => aUpdateAgent($P),
        'take_over'       => aTakeOver(),
        'table'           => aTable($P),
        'structure'       => ['ok' => true, 'tables' => dpStructureAll(dpPdo())],
        'schema_sql'      => ['ok' => true, 'sql' => dpSchemaSql(dpPdo())],
        'inventory'       => aInventory($P),
        'sql'             => aSql($P),
        default           => ['ok' => false, 'message' => 'Unknown action: ' . $A],
    });
} catch (\Throwable $e) {
    dpRespond(['ok' => false, 'message' => $e->getMessage(), 'where' => basename($e->getFile()) . ':' . $e->getLine()], 500);
}

// =====================================================================================================================
//  Tools
// =====================================================================================================================

function dpRespond(array $d, int $code = 200): never
{
    $out = '';
    while (ob_get_level() > 0) {
        $out = (string)ob_get_clean() . $out;
    }
    if (!headers_sent()) {
        http_response_code($code);
        header('Content-Type: application/json; charset=utf-8');
        header('Cache-Control: no-store');
        header('X-Robots-Tag: noindex, nofollow');
    }
    if (trim($out) !== '') {
        $d['output'] = mb_substr($out, 0, 20000);
    }
    if ($GLOBALS['dp_warnings'] !== []) {
        $d['warnings'] = array_slice(array_values(array_unique($GLOBALS['dp_warnings'])), 0, 30);
    }
    echo json_encode($d, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PARTIAL_OUTPUT_ON_ERROR);
    exit;
}

function dpTimeLeft(): float
{
    return WORK_SECONDS - (microtime(true) - DP_START);
}

function dpSafeName(mixed $n): string
{
    $n = (string)$n;
    if (preg_match('/^[A-Za-z0-9][A-Za-z0-9._-]{0,150}$/', $n) !== 1 || str_contains($n, '..')) {
        throw new RuntimeException('File name refused: ' . $n);
    }
    return $n;
}

/** The private folder: packages, backups, last manifest, database settings. Never served to a browser. */
function dpPrivate(string $sub = ''): string
{
    $base = DP_ROOT . '/' . trim(str_replace('\\', '/', PRIVATE_DIR), '/');
    $d = $sub === '' ? $base : $base . '/' . $sub;
    if (!is_dir($d) && !@mkdir($d, 0775, true) && !is_dir($d)) {
        throw new RuntimeException('Cannot create ' . $d);
    }
    return $d;
}

function dpPrepare(): void
{
    $p = dpPrivate();
    foreach (['packages', 'backups', 'tmp'] as $s) {
        dpPrivate($s);
    }
    if (!is_file($p . '/.htaccess')) {
        @file_put_contents($p . '/.htaccess', "<IfModule mod_authz_core.c>\n    Require all denied\n</IfModule>\n<IfModule !mod_authz_core.c>\n    Order allow,deny\n    Deny from all\n</IfModule>\n");
        @file_put_contents($p . '/web.config', "<?xml version=\"1.0\"?>\n<configuration><system.webServer><authorization><deny users=\"*\" /></authorization></system.webServer></configuration>\n");
        @file_put_contents($p . '/index.html', '');
    }
}

/** The private folder relative to the project root ('' when it lives outside the project). */
function dpPrivateRel(): string
{
    $rel = trim(str_replace('\\', '/', PRIVATE_DIR), '/');
    return str_starts_with($rel, '..') ? '' : $rel . '/';
}

/** gitignore-like pattern → regex: "storage/", "*.log", "config/app.local.php", "/public/uploads/", "**\/cache/". */
function dpGlob(string $g): string
{
    $g = trim(str_replace('\\', '/', $g));
    $anchored = str_starts_with($g, '/');
    $g = ltrim($g, '/');
    $dir = str_ends_with($g, '/');
    $g = rtrim($g, '/');
    $re = '';
    for ($i = 0, $n = strlen($g); $i < $n; $i++) {
        $c = $g[$i];
        if ($c === '*' && ($g[$i + 1] ?? '') === '*') {
            $re .= '.*';
            $i++;
            if (($g[$i + 1] ?? '') === '/') {
                $i++;
            }
        } elseif ($c === '*') {
            $re .= '[^/]*';
        } elseif ($c === '?') {
            $re .= '[^/]';
        } else {
            $re .= preg_quote($c, '#');
        }
    }
    $start = ($anchored || str_contains($g, '/')) ? '^' : '(^|/)';
    return '#' . $start . $re . ($dir ? '/' : '(/|$)') . '#i';
}

/** Files a release never writes nor deletes: keep patterns, private folder, agents, .git. */
function dpKept(string $rel, array $keep): bool
{
    $rel = ltrim(str_replace('\\', '/', $rel), '/');
    if (preg_match('#^deploy-agent[A-Za-z0-9_-]*\.php$#', $rel) === 1 || str_starts_with($rel, '.git/')) {
        return true;
    }
    $priv = dpPrivateRel();
    if ($priv !== '' && str_starts_with($rel, $priv)) {
        return true;
    }
    foreach ($keep as $k) {
        if (trim((string)$k) !== '' && preg_match(dpGlob((string)$k), $rel) === 1) {
            return true;
        }
    }
    return false;
}

/** A relative path from a package: no "..", no absolute path. */
function dpSafePath(string $rel): ?string
{
    $rel = str_replace('\\', '/', $rel);
    if ($rel === '' || str_starts_with($rel, '/') || preg_match('#(^|/)\.\.(/|$)#', $rel) === 1 || preg_match('#^[A-Za-z]:#', $rel) === 1) {
        return null;
    }
    return $rel;
}

function dpWrite(string $path, string $content): void
{
    $dir = dirname($path);
    if (!is_dir($dir) && !@mkdir($dir, 0775, true) && !is_dir($dir)) {
        throw new RuntimeException('Cannot create folder ' . $dir);
    }
    $tmp = $path . '.dp-tmp';
    if (file_put_contents($tmp, $content) === false) {
        throw new RuntimeException('Cannot write ' . $path);
    }
    dpSwapIn($tmp, $path);
}

function dpLastManifest(): ?array
{
    $f = dpPrivate() . '/manifest.json';
    $m = is_file($f) ? json_decode((string)file_get_contents($f), true) : null;
    return is_array($m) ? $m : null;
}

/** An uploaded package: [ZipArchive, manifest]. */
function dpPackage(mixed $name): array
{
    $f = dpPrivate('packages') . '/' . dpSafeName($name);
    if (!is_file($f)) {
        throw new RuntimeException('Package not found on the target: ' . $name);
    }
    $zip = new ZipArchive();
    if ($zip->open($f) !== true) {
        throw new RuntimeException('Unreadable package: ' . $name);
    }
    $m = json_decode((string)$zip->getFromName('__deploy/manifest.json'), true);
    if (!is_array($m) || !is_array($m['files'] ?? null)) {
        throw new RuntimeException('This package has no manifest.');
    }
    return [$zip, $m];
}

// =====================================================================================================================
//  Database
// =====================================================================================================================

/** The target's database settings: the agent's own config, else .env, wp-config.php, define('DB_…') in config/*.php. */
function dpDbConfig(): array
{
    static $c = null;
    if ($c !== null) {
        return $c;
    }
    $f = dpPrivate() . '/config.php';
    if (is_file($f)) {
        $x = include $f;
        if (is_array($x) && !empty($x['db']['name'])) {
            return $c = $x['db'] + ['source' => 'agent settings'];
        }
    }
    $d = dpDetectDb();
    if ($d === null) {
        throw new RuntimeException('No database settings: enter them in the target settings, or provide a .env / wp-config.php the agent can read.');
    }
    return $c = $d;
}

function dpDetectDb(): ?array
{
    $env = DP_ROOT . '/.env';
    if (is_file($env)) {
        $v = [];
        foreach (file($env, FILE_IGNORE_NEW_LINES) ?: [] as $l) {
            if (preg_match('/^\s*(?:export\s+)?([A-Z0-9_]+)\s*=\s*(.*?)\s*$/', $l, $m) === 1 && !str_starts_with(trim($l), '#')) {
                $v[$m[1]] = trim(preg_replace('/\s+#.*$/', '', $m[2]) ?? '', "\"'");
            }
        }
        $name = $v['DB_DATABASE'] ?? $v['DB_NAME'] ?? '';
        if ($name !== '') {
            return ['host' => $v['DB_HOST'] ?? 'localhost', 'port' => $v['DB_PORT'] ?? '3306', 'name' => $name,
                'user' => $v['DB_USERNAME'] ?? $v['DB_USER'] ?? '', 'pass' => $v['DB_PASSWORD'] ?? $v['DB_PASS'] ?? '', 'source' => '.env'];
        }
    }
    $candidates = [DP_ROOT . '/wp-config.php'];
    foreach (['/config/*.local.php', '/config/*.php', '/*.local.php'] as $g) {
        foreach (glob(DP_ROOT . $g) ?: [] as $f) {
            $candidates[] = $f;
        }
    }
    $found = [];
    $from = [];
    foreach (array_unique($candidates) as $f) {
        if (!is_file($f) || filesize($f) > 300000) {
            continue;
        }
        $txt = (string)file_get_contents($f);
        if (preg_match_all('/define\(\s*[\'"](DB_(?:HOST|PORT|NAME|USER|PASSWORD|PASS))[\'"]\s*,\s*[\'"]((?:[^\'"\\\\]|\\\\.)*)[\'"]\s*\)/', $txt, $mm, PREG_SET_ORDER) > 0) {
            foreach ($mm as $m) {
                $k = $m[1] === 'DB_PASSWORD' ? 'DB_PASS' : $m[1];
                if (!isset($found[$k])) {
                    $found[$k] = stripcslashes($m[2]);
                    $from[] = basename($f);
                }
            }
        }
    }
    if (empty($found['DB_NAME'])) {
        return null;
    }
    $host = $found['DB_HOST'] ?? 'localhost';
    $port = $found['DB_PORT'] ?? '3306';
    if (preg_match('/^(.*):(\d+)$/', $host, $m) === 1) {   // wp-config: "localhost:3307"
        [$host, $port] = [$m[1], $m[2]];
    }
    return ['host' => $host, 'port' => $port, 'name' => $found['DB_NAME'], 'user' => $found['DB_USER'] ?? '',
        'pass' => $found['DB_PASS'] ?? '', 'source' => implode(', ', array_unique($from))];
}

function dpConnect(array $c): PDO
{
    $pdo = new PDO(sprintf('mysql:host=%s;port=%s;dbname=%s;charset=utf8mb4', $c['host'] ?? 'localhost', ($c['port'] ?? '') !== '' ? $c['port'] : '3306', $c['name'] ?? ''),
        (string)($c['user'] ?? ''), (string)($c['pass'] ?? ''), [
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION, PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
            PDO::ATTR_EMULATE_PREPARES => false, PDO::ATTR_STRINGIFY_FETCHES => false,
        ]);
    $pdo->exec("SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION,NO_AUTO_VALUE_ON_ZERO'");
    $pdo->exec('SET FOREIGN_KEY_CHECKS = 0');
    return $pdo;
}

function dpPdo(): PDO
{
    static $pdo = null;
    return $pdo ??= dpConnect(dpDbConfig());
}

function dpQ(string $ident): string
{
    return '`' . str_replace('`', '``', $ident) . '`';
}

function dpTables(PDO $pdo, string $type = 'BASE TABLE'): array
{
    $st = $pdo->prepare('SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = ? ORDER BY TABLE_NAME');
    $st->execute([$type]);
    return array_map('strval', $st->fetchAll(PDO::FETCH_COLUMN));
}

/** Columns (=> nullable), primary key, auto-increment of a table; null when absent. */
function dpStructure(PDO $pdo, string $t): ?array
{
    $st = $pdo->prepare('SELECT COLUMN_NAME c, IS_NULLABLE n, COLUMN_KEY k, EXTRA e FROM information_schema.COLUMNS
                          WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION');
    $st->execute([$t]);
    $rows = $st->fetchAll();
    if ($rows === []) {
        return null;
    }
    $s = ['columns' => [], 'pk' => [], 'auto' => false];
    foreach ($rows as $r) {
        $s['columns'][(string)$r['c']] = $r['n'] === 'YES';
        if ($r['k'] === 'PRI') {
            $s['pk'][] = (string)$r['c'];
            $s['auto'] = $s['auto'] || str_contains((string)$r['e'], 'auto_increment');
        }
    }
    return $s;
}

function dpSchema(PDO $pdo): array
{
    $out = [];
    foreach ($pdo->query('SELECT TABLE_NAME t, COLUMN_NAME c FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME, ORDINAL_POSITION') as $r) {
        $out[(string)$r['t']][] = (string)$r['c'];
    }
    unset($out['_deploy_migrations']);
    return $out;
}

function dpSummary(PDO $pdo): array
{
    $rows = $pdo->query("SELECT TABLE_NAME t, COALESCE(TABLE_ROWS, 0) r FROM information_schema.TABLES
                          WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE' AND TABLE_NAME <> '_deploy_migrations'
                          ORDER BY TABLE_ROWS DESC")->fetchAll();
    $top = [];
    foreach (array_slice($rows, 0, 12) as $r) {
        $top[] = ['table' => (string)$r['t'], 'rows' => (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ((string)$r['t']))->fetchColumn()];
    }
    usort($top, static fn (array $a, array $b): int => $b['rows'] <=> $a['rows']);
    return ['ok' => true, 'tables' => count($rows), 'rows_estimate' => array_sum(array_map(static fn (array $r): int => (int)$r['r'], $rows)),
        'top' => $top, 'version' => (string)$pdo->query('SELECT VERSION()')->fetchColumn()];
}

// =====================================================================================================================
//  SQL files: statement by statement (quotes, comments, DELIMITER), resumable at a byte offset
// =====================================================================================================================

final class SqlReader
{
    /** @var resource */
    private $fh;
    private int $pos;
    private string $delim = ';';

    public function __construct(string $file, int $pos = 0, string $delim = ';')
    {
        $fh = fopen($file, 'rb');
        if ($fh === false) {
            throw new RuntimeException('Cannot read ' . $file);
        }
        $this->fh = $fh;
        $this->delim = $delim;
        $this->pos = $pos;
        fseek($this->fh, $pos);
    }

    public function position(): int
    {
        return $this->pos;
    }

    /** The delimiter in force: to go on from a position, it must be known too. */
    public function delimiter(): string
    {
        return $this->delim;
    }

    public function next(): ?string
    {
        $buf = '';
        $state = null;   // null | ' | " | ` | /*
        while (($line = fgets($this->fh)) !== false) {
            $len = strlen($line);
            if ($state === null && trim(self::lead($buf)) === '' && preg_match('/^\s*DELIMITER\s+(\S+)\s*$/i', $line, $m) === 1) {
                $this->delim = $m[1];
                $this->pos += $len;
                $buf = '';
                continue;
            }
            $dl = strlen($this->delim);
            $i = 0;
            while ($i < $len) {
                if ($state === null) {
                    $i += strcspn($line, "'\"`#/-" . $this->delim[0], $i);
                    if ($i >= $len) {
                        break;
                    }
                    $c = $line[$i];
                    if ($c === "'" || $c === '"' || $c === '`') {
                        $state = $c;
                        $i++;
                    } elseif ($c === '#' || ($c === '-' && ($line[$i + 1] ?? '') === '-' && ($i + 2 >= $len || ctype_space($line[$i + 2])))) {
                        break;
                    } elseif ($c === '/' && ($line[$i + 1] ?? '') === '*') {
                        $state = '/*';
                        $i += 2;
                    } elseif (substr($line, $i, $dl) === $this->delim) {
                        $buf .= substr($line, 0, $i);
                        $this->pos += $i + $dl;
                        fseek($this->fh, $this->pos);
                        $s = trim(self::lead($buf));
                        if ($s === '') {
                            $buf = '';
                            continue 2;
                        }
                        return $s;
                    } else {
                        $i++;
                    }
                } elseif ($state === '/*') {
                    $p = strpos($line, '*/', $i);
                    if ($p === false) {
                        $i = $len;
                        break;
                    }
                    $i = $p + 2;
                    $state = null;
                } else {
                    $i += strcspn($line, $state . '\\', $i);
                    if ($i >= $len) {
                        break;
                    }
                    if ($line[$i] === '\\' && $state !== '`') {
                        $i += 2;
                    } elseif (($line[$i + 1] ?? '') === $state) {
                        $i += 2;
                    } else {
                        $state = null;
                        $i++;
                    }
                }
            }
            $buf .= $line;
            $this->pos += $len;
        }
        $s = trim(self::lead($buf));
        return $s === '' ? null : $s;
    }

    /** Drops LEADING comments (not the /*! … *\/ ones MySQL executes). */
    private static function lead(string $s): string
    {
        while (true) {
            $s = ltrim($s);
            if (str_starts_with($s, '--') || str_starts_with($s, '#')) {
                $p = strpos($s, "\n");
                $s = $p === false ? '' : substr($s, $p + 1);
            } elseif (str_starts_with($s, '/*') && !str_starts_with($s, '/*!')) {
                $p = strpos($s, '*/');
                $s = $p === false ? '' : substr($s, $p + 2);
            } else {
                return $s;
            }
        }
    }
}

/** Statements tied to the session of a mysqldump export (@OLD_… variables, locks): irrelevant here. */
function dpSkip(string $s): bool
{
    return preg_match('/^\/\*!\d+\s+SET\s+(@\w+\s*:?=|[\w@]+\s*=\s*@)/i', $s) === 1
        || preg_match('/^(\/\*!\d+\s+)?(LOCK|UNLOCK)\s+TABLES/i', $s) === 1;
}

/**
 * SQL typed in the app ("SQL…"): each statement run in turn. One that reads (SELECT, SHOW, DESCRIBE, EXPLAIN, WITH)
 * gives its columns and up to [max] rows; the others say how many rows they changed. Stops at the first error: what
 * ran before stays (MySQL cannot undo ALTER, CREATE, DROP) — the app backs the database up first.
 */
function dpSqlRun(PDO $pdo, string $sql, int $max = 500): array
{
    $tmp = (string)tempnam(sys_get_temp_dir(), 'dpsql');
    file_put_contents($tmp, $sql);
    $out = [];
    try {
        $r = new SqlReader($tmp);
        while (($s = $r->next()) !== null) {
            $t0 = microtime(true);
            $one = ['sql' => mb_substr(trim(preg_replace('/\s+/', ' ', $s) ?? ''), 0, 400)];
            try {
                if (preg_match('/^\(?\s*(SELECT|SHOW|DESCRIBE|DESC|EXPLAIN|WITH)\b/i', $s) === 1) {
                    $st = $pdo->query($s);
                    $cols = [];
                    for ($i = 0; $i < $st->columnCount(); $i++) {
                        $m = $st->getColumnMeta($i);
                        $cols[] = (string)($m['name'] ?? ('col' . $i));
                    }
                    $rows = [];
                    $n = 0;
                    while (($row = $st->fetch(PDO::FETCH_NUM)) !== false) {
                        if (++$n <= $max) {
                            $rows[] = array_map(static fn($v) => $v === null ? null : (string)$v, $row);
                        }
                    }
                    $st->closeCursor();
                    $one += ['columns' => $cols, 'rows' => $rows, 'count' => $n];
                } else {
                    $one['affected'] = (int)$pdo->exec($s);
                }
            } catch (\PDOException $e) {
                $one['error'] = (string)($e->errorInfo[2] ?? $e->getMessage());
                $one['ms'] = (int)round((microtime(true) - $t0) * 1000);
                $out[] = $one;
                return ['ok' => true, 'results' => $out, 'stopped' => true];
            }
            $one['ms'] = (int)round((microtime(true) - $t0) * 1000);
            $out[] = $one;
        }
    } finally {
        @unlink($tmp);
    }
    return ['ok' => true, 'results' => $out, 'stopped' => false];
}

function aSql(array $p): array
{
    @set_time_limit(600);
    return dpSqlRun(dpPdo(), (string)($p['sql'] ?? ''));
}

function dpRunSql(PDO $pdo, string $sql, string $label): int
{
    $tmp = dpPrivate('tmp') . '/sql-' . bin2hex(random_bytes(6)) . '.sql';
    file_put_contents($tmp, $sql);
    try {
        $r = new SqlReader($tmp);
        $n = 0;
        while (($s = $r->next()) !== null) {
            if (dpSkip($s)) {
                continue;
            }
            try {
                $st = $pdo->query($s);
                if ($st !== false) {
                    do {
                        try {
                            $st->fetchAll();
                        } catch (\Throwable) {
                        }
                    } while ($st->nextRowset());
                    $st->closeCursor();
                }
            } catch (\PDOException $e) {
                throw new RuntimeException($label . ': ' . ($e->errorInfo[2] ?? $e->getMessage()) . ' — in: ' . mb_substr(preg_replace('/\s+/', ' ', $s) ?? '', 0, 300));
            }
            $n++;
        }
        return $n;
    } finally {
        @unlink($tmp);
    }
}

// =====================================================================================================================
//  Long jobs: their state stays on the target (work/<id>/job.json), one step at a time (lock). A step asked again after
//  a cut connection waits for the one still running, then goes on from where it really stopped: nothing written twice.
// =====================================================================================================================

function dpJobDir(string $id): string
{
    return dpPrivate('work/' . dpSafeName($id));
}

function dpJobLoad(string $id): ?array
{
    $f = dpPrivate('work') . '/' . dpSafeName($id) . '/job.json';
    $s = is_file($f) ? json_decode((string)file_get_contents($f), true) : null;
    return is_array($s) ? $s : null;
}

function dpJobSave(array $s): void
{
    dpWrite(dpJobDir($s['id']) . '/job.json', (string)json_encode($s, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PARTIAL_OUTPUT_ON_ERROR | JSON_PRESERVE_ZERO_FRACTION));
}

/**
 * One step of a job. $start gives its first state; $step works on it and returns null (not finished: "progress" is in
 * the state) or the final answer, kept so that the same question gets the same answer. $died: the step before never
 * ended (PHP stopped by the host, server restarted).
 */
function dpJob(string $kind, array $p, callable $start, callable $step): array
{
    $id = dpSafeName($p['state']['id'] ?? $p['job'] ?? (date('Ymd-His') . '-' . bin2hex(random_bytes(8))));
    $lock = fopen(dpJobDir($id) . '/lock', 'c');
    if ($lock === false || !flock($lock, LOCK_EX)) {
        throw new RuntimeException('Cannot lock the job ' . $id);
    }
    try {
        $s = dpJobLoad($id);
        if ($s === null) {
            if (isset($p['state']['id'])) {
                throw new RuntimeException('This job is no longer on the target: start again.');
            }
            dpJobPurge($id);
            $s = $start($id) + ['id' => $id, 'kind' => $kind, 'started' => microtime(true), 'running' => false, 'steps' => 0];
            dpJobSave($s);
        }
        if ($s['kind'] !== $kind) {
            throw new RuntimeException('This job is of another kind.');
        }
        if (isset($s['result'])) {
            return $s['result'];
        }
        $died = (bool)$s['running'];
        $s['running'] = true;
        $s['steps']++;
        dpJobSave($s);
        try {
            $r = $step($s, $died);
        } catch (\Throwable $e) {
            $s['running'] = false;
            $s['error'] = $e->getMessage();
            dpJobSave($s);
            throw $e;
        }
        $s['running'] = false;
        if ($r !== null) {
            $s['result'] = $r = $r + ['ok' => true, 'done' => true, 'id' => $id, 'seconds' => round(microtime(true) - $s['started'], 1)];
        }
        dpJobSave($s);
        return $r ?? ['ok' => true, 'done' => false, 'state' => ['id' => $id], 'progress' => (string)($s['progress'] ?? ''), 'step' => $s['step'] ?? null];
    } finally {
        flock($lock, LOCK_UN);
        fclose($lock);
    }
}

/** Jobs left behind for two days are removed — never a restoration that stopped halfway. */
function dpJobPurge(string $but = ''): void
{
    foreach (glob(dpPrivate('work') . '/*', GLOB_ONLYDIR) ?: [] as $d) {
        $id = basename($d);
        if ($id === $but || (int)@filemtime(is_file($d . '/job.json') ? $d . '/job.json' : $d) > time() - 172800) {
            continue;
        }
        $s = dpJobLoad($id);
        if (($s['kind'] ?? '') === 'restore_run' && !isset($s['result'])) {
            continue;
        }
        dpRemoveTree($d);
    }
    foreach (glob(dpPrivate('packages') . '/{restore-,fs-}*', GLOB_BRACE) ?: [] as $f) {   // sent, then the app was closed
        if (is_file($f) && (int)filemtime($f) < time() - 172800) {
            @unlink($f);
        }
    }
}

/** A symbolic link, or a Windows junction (for PHP neither a link, nor always a folder): it leads elsewhere, it is never followed. */
function dpIsLink(string $abs): bool
{
    if (is_link($abs)) {
        return true;
    }
    if (PHP_OS_FAMILY !== 'Windows' || is_file($abs)) {
        return false;
    }
    $real = realpath($abs);
    return $real === false || mb_strtolower($real) !== mb_strtolower(rtrim((string)realpath(dirname($abs)), '\\') . '\\' . basename($abs));
}

/** Deletes a folder of the private folder, never anything else; a link is removed, not followed. */
function dpRemoveTree(string $d): void
{
    $d = str_replace('\\', '/', $d);
    $in = dpPrivate() . '/';
    if (!str_starts_with($d, $in) || str_contains(substr($d, strlen($in)), '..') || !is_dir($d)) {
        return;
    }
    foreach (array_diff(scandir($d) ?: [], ['.', '..']) as $n) {
        $f = $d . '/' . $n;
        if (dpIsLink($f)) {
            @unlink($f) || @rmdir($f);   // the link itself
        } elseif (is_dir($f)) {
            dpRemoveTree($f);
        } else {
            @unlink($f);
        }
    }
    @rmdir($d);
}

// =====================================================================================================================
//  Dump: the whole database as SQL (backup on the target, export, copy of the local database in CLI mode)
//  Tables with their rows, keys, foreign keys and counters, then functions and procedures, views, triggers, events.
//  Plain SQL: any MySQL client can load it.
// =====================================================================================================================

function dpDumpState(PDO $pdo, string $db): array
{
    return ['tables' => dpTables($pdo), 'i' => 0, 'last' => null, 'offset' => 0, 'db' => $db, 'rows' => [], 'len' => 0, 'steps' => 0,
        'objects' => ['views' => 0, 'routines' => 0, 'triggers' => 0, 'events' => 0], 'warnings' => [], 'done' => false];
}

/** Columns of a table for a dump: name => [kind, SQL expression to read it]; generated columns are left out. */
function dpDumpColumns(PDO $pdo, string $t): array
{
    $st = $pdo->prepare('SELECT COLUMN_NAME c, DATA_TYPE d, EXTRA e FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION');
    $st->execute([$t]);
    $out = [];
    foreach ($st->fetchAll() as $r) {
        if (preg_match('/VIRTUAL|STORED|PERSISTENT/i', (string)$r['e']) === 1) {
            continue;
        }
        $c = (string)$r['c'];
        $d = strtolower((string)$r['d']);
        $kind = match (true) {
            in_array($d, ['tinyint', 'smallint', 'mediumint', 'int', 'bigint', 'year'], true) => 'int',
            $d === 'float', $d === 'double', $d === 'real' => 'float',
            $d === 'bit' => 'bit',
            str_contains($d, 'binary'), str_contains($d, 'blob'), $d === 'vector', str_contains($d, 'point'), str_contains($d, 'polygon'),
                str_contains($d, 'linestring'), str_starts_with($d, 'geom') => 'binary',
            in_array($d, ['char', 'varchar', 'date', 'datetime', 'timestamp', 'decimal'], true) => 'text',
            default => 'other',   // text, enum, set, json, time, uuid…: written like text, not used to page
        };
        // a FLOAT is shown rounded: read as the double it really is
        $out[$c] = [$kind, match (true) {
            $d === 'float' => '(' . dpQ($c) . ' + 0e0)',
            $kind === 'bit' => 'CAST(' . dpQ($c) . ' + 0 AS UNSIGNED)',
            default => dpQ($c),
        } . ' AS ' . dpQ($c)];
    }
    return $out;
}

function dpLiteral(PDO $pdo, mixed $v, string $kind): string
{
    return match (true) {
        $v === null => 'NULL',
        is_int($v) => (string)$v,
        is_float($v) => var_export($v, true),
        is_bool($v) => $v ? '1' : '0',
        ($kind === 'int' || $kind === 'bit') && preg_match('/^-?\d+$/', (string)$v) === 1 => (string)$v,
        $kind === 'binary' && $v !== '' => strlen((string)$v) <= 1048576 ? "x'" . bin2hex((string)$v) . "'" : '_binary ' . $pdo->quote((string)$v),
        default => $pdo->quote((string)$v),
    };
}

/** One step of a dump into a .sql or a .sql.gz. Rows are read after the last key seen: none twice, none forgotten. */
function dpDumpStep(PDO $pdo, string $file, array &$s, float $until): void
{
    @ini_set('serialize_precision', '-1');
    clearstatcache(true, $file);
    if (is_file($file) && filesize($file) > $s['len']) {   // what a stopped step wrote after the last known position
        $h = fopen($file, 'r+b');
        ftruncate($h, (int)$s['len']);
        fclose($h);
    }
    $gzip = str_ends_with($file, '.gz');
    $out = $gzip ? gzopen($file, 'ab6') : fopen($file, 'ab');
    if ($out === false) {
        throw new RuntimeException('Cannot write ' . basename($file));
    }
    $w = static function (string $x) use ($out, $gzip): void {
        if (($gzip ? gzwrite($out, $x) : fwrite($out, $x)) !== strlen($x)) {
            throw new RuntimeException('Cannot write the export: is the disk full?');
        }
    };
    $zone = (string)$pdo->query('SELECT @@SESSION.time_zone')->fetchColumn();
    $pdo->exec("SET SESSION time_zone = '+00:00'");
    $s['steps']++;
    try {
        $pdo->exec('SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ');
        $pdo->exec('START TRANSACTION WITH CONSISTENT SNAPSHOT');   // every table of this step as it is at the same instant
        if ($s['len'] === 0) {
            $w('-- Déploiement: database ' . preg_replace('/[^\w$-]/', '_', $s['db']) . ', ' . date('Y-m-d H:i:s') . "\n-- Server version: "
                . $pdo->query('SELECT VERSION()')->fetchColumn() . "\n\nSET NAMES utf8mb4;\nSET TIME_ZONE = '+00:00';\nSET FOREIGN_KEY_CHECKS = 0;\nSET SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';\n\n");
        }
        do {   // at least one read, however slow the server: a step always moves forward
            if ($s['i'] >= count($s['tables'])) {
                break;
            }
            dpDumpTable($pdo, (string)$s['tables'][$s['i']], $s, $w, $until);
        } while (microtime(true) < $until);
        if ($s['i'] >= count($s['tables'])) {
            dpDumpObjects($pdo, $s, $w);
            $w("SET FOREIGN_KEY_CHECKS = 1;\n");
            $s['done'] = true;
        }
    } finally {
        $gzip ? gzclose($out) : fclose($out);
        try {
            $pdo->exec('COMMIT');
            $pdo->exec('SET SESSION time_zone = ' . $pdo->quote($zone));
        } catch (\Throwable) {
        }
    }
    clearstatcache(true, $file);
    $s['len'] = (int)filesize($file);
}

function dpDumpTable(PDO $pdo, string $t, array &$s, callable $w, float $until): void
{
    $cols = dpDumpColumns($pdo, $t);
    if (!isset($s['rows'][$t])) {
        $create = $pdo->query('SHOW CREATE TABLE ' . dpQ($t))->fetch(PDO::FETCH_NUM);
        $w('DROP TABLE IF EXISTS ' . dpQ($t) . ";\n" . $create[1] . ";\n");
        $s['rows'][$t] = 0;
    }
    $key = [];
    foreach ($pdo->query('SHOW KEYS FROM ' . dpQ($t) . " WHERE Key_name = 'PRIMARY'")->fetchAll() as $k) {
        $key[] = (string)$k['Column_name'];
        if ($k['Sub_part'] !== null || !in_array($cols[$k['Column_name']][0] ?? '', ['int', 'text', 'binary'], true)) {
            $key = [];
            break;
        }
    }
    $st = $pdo->prepare('SELECT AVG_ROW_LENGTH FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?');
    $st->execute([$t]);
    $limit = max(10, min(2000, intdiv(4194304, max(1, (int)$st->fetchColumn()))));
    $select = 'SELECT ' . implode(', ', array_column($cols, 1)) . ' FROM ' . dpQ($t);
    $head = 'INSERT INTO ' . dpQ($t) . ' (' . implode(', ', array_map(static fn ($c): string => dpQ((string)$c), array_keys($cols))) . ") VALUES\n";
    do {
        if ($key !== []) {
            $where = '';
            if ($s['last'] !== null) {
                $or = [];
                foreach ($key as $i => $c) {
                    $and = [];
                    for ($j = 0; $j < $i; $j++) {
                        $and[] = dpQ($key[$j]) . ' = ' . $s['last'][$j];
                    }
                    $or[] = '(' . implode(' AND ', [...$and, dpQ($c) . ' > ' . $s['last'][$i]]) . ')';
                }
                $where = ' WHERE ' . implode(' OR ', $or);
            }
            $q = $select . $where . ' ORDER BY ' . implode(', ', array_map(static fn (string $c): string => dpQ($t) . '.' . dpQ($c), $key)) . ' LIMIT ' . $limit;
        } else {
            $q = $select . ' LIMIT ' . $limit . ' OFFSET ' . (int)$s['offset'];
        }
        $rows = $pdo->query($q)->fetchAll();
        $vals = [];
        $size = 0;
        foreach ($rows as $r) {
            $one = [];
            foreach ($cols as $c => [$kind]) {
                $one[] = dpLiteral($pdo, $r[$c], $kind);
            }
            $v = '(' . implode(', ', $one) . ')';
            if ($vals !== [] && $size + strlen($v) > 262144) {
                $w($head . implode(",\n", $vals) . ";\n");
                $vals = [];
                $size = 0;
            }
            $vals[] = $v;
            $size += strlen($v) + 2;
        }
        if ($vals !== []) {
            $w($head . implode(",\n", $vals) . ";\n");
        }
        $s['rows'][$t] += count($rows);
        $s['offset'] += count($rows);
        if (count($rows) < $limit) {
            $s['i']++;
            $s['offset'] = 0;
            $s['last'] = null;
            $w("\n");
            return;
        }
        $end = $rows[count($rows) - 1];
        $s['last'] = array_map(static fn (string $c): string => dpLiteral($pdo, $end[$c], $cols[$c][0]), $key);
        unset($rows, $end);
    } while (microtime(true) < $until);
}

/** Without the account that created it: on another server that account does not exist. */
function dpNoDefiner(string $sql): string
{
    $head = substr($sql, 0, 1500);
    $new = preg_replace('/\bDEFINER\s*=\s*(?:`(?:[^`]|``)*`|\'[^\']*\'|"[^"]*"|[\w.%-]+)\s*@\s*(?:`(?:[^`]|``)*`|\'[^\']*\'|"[^"]*"|[\w.%-]+)\s*/i', '', $head, 1);
    return ($new ?? $head) . substr($sql, 1500);
}

/** Everything of a database that is not a table: [kind => [name => row of SHOW CREATE …]]; what cannot be read goes to $warnings. */
function dpObjectNames(PDO $pdo): array
{
    $list = static function (string $q) use ($pdo): array {
        try {
            return array_map('strval', $pdo->query($q)->fetchAll(PDO::FETCH_COLUMN));
        } catch (\Throwable) {
            return [];
        }
    };
    return [
        'FUNCTION' => $list("SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_TYPE = 'FUNCTION' ORDER BY 1"),
        'PROCEDURE' => $list("SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_TYPE = 'PROCEDURE' ORDER BY 1"),
        'VIEW' => dpTables($pdo, 'VIEW'),
        'TRIGGER' => $list('SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE() ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER'),
        'EVENT' => $list('SELECT EVENT_NAME FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE() ORDER BY 1'),
    ];
}

function dpDumpObjects(PDO $pdo, array &$s, callable $w): void
{
    $mode = "SET SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';\n";
    foreach (dpObjectNames($pdo) as $kind => $names) {
        if ($kind === 'VIEW' && count($names) > 1) {
            // a view may use another one written after it: each first exists as an empty stand-in with the same columns
            foreach ($names as $n) {
                $c = $pdo->prepare('SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION');
                $c->execute([$n]);
                $c = $c->fetchAll(PDO::FETCH_COLUMN);
                if ($c !== []) {
                    $w('DROP VIEW IF EXISTS ' . dpQ($n) . ";\nCREATE VIEW " . dpQ($n) . ' AS SELECT ' . implode(', ', array_map(static fn ($x): string => '1 AS ' . dpQ((string)$x), $c)) . ";\n");
                }
            }
        }
        foreach ($names as $n) {
            try {
                $r = $pdo->query('SHOW CREATE ' . $kind . ' ' . dpQ($n))->fetch();
            } catch (\Throwable $e) {
                $s['warnings'][] = strtolower($kind) . ' ' . $n . ' not exported: ' . $e->getMessage();
                continue;
            }
            $sql = $r['Create ' . ucfirst(strtolower($kind))] ?? ($kind === 'TRIGGER' ? ($r['SQL Original Statement'] ?? null) : null);
            if (!is_string($sql) || $sql === '') {
                $s['warnings'][] = strtolower($kind) . ' ' . $n . ' not exported: the database user may not read it';
                continue;
            }
            $sql = dpNoDefiner($sql);
            $w('DROP ' . $kind . ' IF EXISTS ' . dpQ($n) . ";\n");
            if ($kind === 'VIEW') {
                $w($sql . ";\n\n");
                $s['objects']['views']++;
                continue;
            }
            if ($kind === 'EVENT') {
                $w('SET TIME_ZONE = ' . $pdo->quote((string)($r['time_zone'] ?? 'SYSTEM')) . ";\n");
            }
            $w('SET SQL_MODE = ' . $pdo->quote((string)($r['sql_mode'] ?? '')) . ";\nDELIMITER ;;\n" . $sql . ";;\nDELIMITER ;\n" . $mode
                . ($kind === 'EVENT' ? "SET TIME_ZONE = '+00:00';\n" : '') . "\n");
            $s['objects'][['FUNCTION' => 'routines', 'PROCEDURE' => 'routines', 'TRIGGER' => 'triggers', 'EVENT' => 'events'][$kind]]++;
        }
    }
    $st = $pdo->query("SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE NOT IN ('BASE TABLE', 'VIEW')");
    foreach ($st->fetchAll(PDO::FETCH_NUM) as [$n, $type]) {
        $s['warnings'][] = strtolower((string)$type) . ' ' . $n . ' not exported: this kind of object is not supported';
    }
}

// =====================================================================================================================
//  Loading a .sql: step by step, with the settings of its session (time zone, SQL mode, character set…) carried from
//  one step to the next
// =====================================================================================================================

function dpLoadState(string $file): array
{
    return ['offset' => 0, 'delim' => ';', 'session' => null, 'vars' => [], 'statements' => 0, 'size' => (int)filesize($file), 'skipped' => [], 'done' => false];
}

/** Statements that mean nothing on the target: another database chosen, locks, transactions, settings of the server. */
function dpLoadSkip(string $s): bool
{
    $h = ltrim((string)preg_replace('~^/\*!\d*~', '', substr($s, 0, 400)));
    return preg_match('/^(USE|LOCK|UNLOCK|START TRANSACTION|BEGIN|COMMIT|(CREATE|ALTER)\s+(DATABASE|SCHEMA))\b/i', $h) === 1
        || preg_match('/^SET\b.*(\bGLOBAL\b|\bPERSIST|\bPASSWORD\b|GTID_PURGED|SQL_LOG_BIN|\bAUTOCOMMIT\b|SQL_NOTES)/is', $h) === 1;
}


function dpLoadStep(PDO $pdo, string $file, array &$s, float $until): void
{
    if ($s['session'] !== null) {
        foreach ($s['session'] as $k => $v) {
            $pdo->exec('SET SESSION ' . $k . ' = ' . ($v === null ? 'NULL' : (is_numeric($v) ? $v : $pdo->quote((string)$v))));
        }
        foreach ($s['vars'] as $k => $v) {
            $pdo->exec('SET @' . $k . ' = ' . ($v === null ? 'NULL' : (is_numeric($v) ? $v : $pdo->quote((string)$v))));
        }
    }
    $r = new SqlReader($file, (int)$s['offset'], (string)$s['delim']);
    $pdo->exec('SET autocommit = 0');
    try {
        do {
            $q = $r->next();
            if ($q === null) {
                $s['done'] = true;
                break;
            }
            if (!dpLoadSkip($q)) {
                if (preg_match('/^(\/\*!\d+\s*)?SET\b/i', $q) === 1 && preg_match_all('/@(\w+)\s*:?=/', $q, $m) > 0) {
                    foreach ($m[1] as $v) {
                        $s['vars'][$v] = null;
                    }
                }
                if (preg_match('/^(\/\*!\d+\s*)?CREATE\b/i', $q) === 1) {
                    $q = dpNoDefiner($q);
                }
                try {
                    $pdo->exec($q);
                } catch (\PDOException $e) {
                    // a function, trigger or event this database user may not create: said, the rest goes on
                    if (in_array((int)($e->errorInfo[1] ?? 0), [1227, 1370, 1419], true) && preg_match('/^\W*(?:!\d+\s*)?CREATE\b.{0,200}?\b(FUNCTION|PROCEDURE|TRIGGER|EVENT)\s+(\S+)/is', $q, $m) === 1) {
                        $s['skipped'][] = strtolower($m[1]) . ' ' . trim($m[2], '`(') . ': ' . ($e->errorInfo[2] ?? '');
                    } else {
                        throw new RuntimeException(($e->errorInfo[2] ?? $e->getMessage()) . ' — in: ' . mb_substr(preg_replace('/\s+/', ' ', mb_scrub(substr($q, 0, 1200))) ?? '', 0, 300));
                    }
                }
                $s['statements']++;
            }
            $s['offset'] = $r->position();
            $s['delim'] = $r->delimiter();
        } while (microtime(true) < $until);
        $pdo->exec('COMMIT');
        if (!$s['done']) {
            $s['session'] = $pdo->query('SELECT ' . implode(', ', array_map(static fn (string $k): string => '@@SESSION.' . $k . ' AS ' . $k, DP_SESSION)))->fetch();
            foreach (array_keys($s['vars']) as $v) {
                $s['vars'][$v] = $pdo->query('SELECT @' . $v)->fetchColumn();
            }
        }
    } finally {
        try {
            $pdo->exec('COMMIT');
            $pdo->exec("SET autocommit = 1, SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION,NO_AUTO_VALUE_ON_ZERO', foreign_key_checks = 0");
            $pdo->exec('SET NAMES utf8mb4');
        } catch (\Throwable) {
        }
    }
    $s['progress'] = (int)round(100 * $s['offset'] / max(1, (int)$s['size']));
}

/** Drops tables, and the other objects of the database when $names is null: before a full copy is loaded. */
function dpDropAll(PDO $pdo): void
{
    $pdo->exec('SET FOREIGN_KEY_CHECKS = 0');
    foreach (dpObjectNames($pdo) as $kind => $names) {
        foreach ($names as $n) {
            $pdo->exec('DROP ' . $kind . ' IF EXISTS ' . dpQ($n));
        }
    }
    foreach (dpTables($pdo) as $t) {
        $pdo->exec('DROP TABLE IF EXISTS ' . dpQ($t));
    }
}

/** A .sql or .sql.gz (also made of several gzip members) as a plain .sql. */
function dpPlainSql(string $src, string $dest): void
{
    $in = str_ends_with($src, '.gz') ? gzopen($src, 'rb') : fopen($src, 'rb');
    $out = fopen($dest, 'wb');
    if ($in === false || $out === false) {
        throw new RuntimeException('Cannot read ' . basename($src));
    }
    $gz = str_ends_with($src, '.gz');
    while (!($gz ? gzeof($in) : feof($in))) {
        $b = (string)($gz ? gzread($in, 1048576) : fread($in, 1048576));
        if ($b === '' && $gz && !gzeof($in)) {
            throw new RuntimeException('Damaged archive: ' . basename($src));
        }
        if (fwrite($out, $b) !== strlen($b)) {
            throw new RuntimeException('Cannot write on the target: is the disk full?');
        }
    }
    $gz ? gzclose($in) : fclose($in);
    fclose($out);
}

// =====================================================================================================================
//  Writing a ZIP step by step (ZipArchive writes the whole archive again each time a file is added): each file is read
//  once, compressed, and its SHA-256 noted. Beyond 4 GB: ZIP64.
// =====================================================================================================================

final class DpZip
{
    /** @var resource */
    private $z;
    /** @var resource */
    private $c;
    private const STORED = ['zip', 'gz', 'bz2', 'xz', '7z', 'rar', 'jpg', 'jpeg', 'png', 'gif', 'webp', 'avif', 'mp4', 'mov', 'avi', 'webm', 'mp3', 'ogg', 'm4a',
        'woff', 'woff2', 'docx', 'xlsx', 'pptx', 'odt', 'ods', 'apk', 'jar', 'phar'];

    /** $s: ['pos' => 0, 'cd' => 0, 'n' => 0], kept in the job; what a stopped step wrote after it is cut off. */
    public function __construct(private string $file, private array &$s)
    {
        $this->z = self::at($file, (int)$s['pos']);
        $this->c = self::at($file . '.cd', (int)$s['cd']);
    }

    public static function state(): array
    {
        return ['pos' => 0, 'cd' => 0, 'n' => 0];
    }

    /** @return resource */
    private static function at(string $f, int $pos)
    {
        $h = fopen($f, 'c+b');
        if ($h === false) {
            throw new RuntimeException('Cannot write ' . basename($f));
        }
        ftruncate($h, $pos);
        fseek($h, $pos);
        return $h;
    }

    private static function put($h, string $b): void
    {
        if (fwrite($h, $b) !== strlen($b)) {
            throw new RuntimeException('Cannot write the archive: is the disk full?');
        }
    }

    private static function dos(int $t): string
    {
        $d = getdate(max($t, 315619200));
        return pack('vv', ($d['hours'] << 11) | ($d['minutes'] << 5) | ($d['seconds'] >> 1), (($d['year'] - 1980) << 9) | ($d['mon'] << 5) | $d['mday']);
    }

    private function central(string $name, int $at, int $method, string $time, int $crc, int $csize, int $size, int $attr): void
    {
        $max = 0xFFFFFFFF;
        $x = '';
        if ($size >= $max || $csize >= $max || $at >= $max) {
            $x = ($size >= $max || $csize >= $max ? pack('PP', $size, $csize) : '') . ($at >= $max ? pack('P', $at) : '');
            $x = pack('vv', 1, strlen($x)) . $x;
            if ($size >= $max || $csize >= $max) {
                $size = $csize = $max;
            }
            $at = min($at, $max);
        }
        $b = pack('Vvvvv', 0x02014b50, 0x0300 | 45, $x === '' ? 20 : 45, 0x0800, $method) . $time
            . pack('VVVvvvvvVV', $crc, $csize, $size, strlen($name), strlen($x), 0, 0, 0, $attr, $at) . $name . $x;
        self::put($this->c, $b);
        $this->s['cd'] += strlen($b);
        $this->s['n']++;
    }

    /** @return array{size:int, sha256:string} */
    public function addFile(string $name, string $path): array
    {
        $in = @fopen($path, 'rb');
        if ($in === false) {
            throw new DpUnreadable($name);
        }
        clearstatcache(true, $path);
        $big = (int)@filesize($path) > 4000000000;
        $deflate = function_exists('deflate_init') && !in_array(strtolower(pathinfo($name, PATHINFO_EXTENSION)), self::STORED, true);
        $at = (int)$this->s['pos'];
        $time = self::dos((int)@filemtime($path));
        $method = $deflate ? 8 : 0;
        self::put($this->z, pack('Vvvv', 0x04034b50, $big ? 45 : 20, 0x0800, $method) . $time . pack('VVVvv', 0, 0, 0, strlen($name), $big ? 20 : 0) . $name . ($big ? pack('vvPP', 1, 16, 0, 0) : ''));
        $sha = hash_init('sha256');
        $crc = hash_init('crc32b');
        $size = $csize = 0;
        $d = $deflate ? deflate_init(ZLIB_ENCODING_RAW, ['level' => 6]) : null;
        while (!feof($in)) {
            $b = fread($in, 1048576);
            if ($b === false) {
                fclose($in);
                fseek($this->z, $at);
                ftruncate($this->z, $at);
                throw new DpUnreadable($name);
            }
            $size += strlen($b);
            hash_update($sha, $b);
            hash_update($crc, $b);
            $o = $deflate ? (string)deflate_add($d, $b, ZLIB_NO_FLUSH) : $b;
            $csize += strlen($o);
            self::put($this->z, $o);
        }
        fclose($in);
        if ($deflate) {
            $o = (string)deflate_add($d, '', ZLIB_FINISH);
            $csize += strlen($o);
            self::put($this->z, $o);
        }
        $end = ftell($this->z);
        $crc = (int)hexdec(hash_final($crc));
        fseek($this->z, $at + 14);
        self::put($this->z, pack('VVV', $crc, $big ? 0xFFFFFFFF : $csize, $big ? 0xFFFFFFFF : $size));
        if ($big) {
            fseek($this->z, $at + 30 + strlen($name) + 4);
            self::put($this->z, pack('PP', $size, $csize));
        }
        fseek($this->z, $end);
        $this->central($name, $at, $method, $time, $crc, $csize, $size, (0o100644 << 16));
        $this->s['pos'] = $end;
        return ['size' => $size, 'sha256' => hash_final($sha)];
    }

    /** Kept as it is, not compressed: its place in the archive is known before its content. */
    public function addText(string $name, string $text): void
    {
        $at = (int)$this->s['pos'];
        $time = self::dos(time());
        $crc = crc32($text);
        $b = pack('Vvvv', 0x04034b50, 20, 0x0800, 0) . $time . pack('VVVvv', $crc, strlen($text), strlen($text), strlen($name), 0) . $name . $text;
        self::put($this->z, $b);
        $this->s['pos'] += strlen($b);
        $this->central($name, $at, 0, $time, $crc, strlen($text), strlen($text), (0o100644 << 16));
    }

    public function addFolder(string $name): void
    {
        $at = (int)$this->s['pos'];
        $time = self::dos(time());
        $name = rtrim($name, '/') . '/';
        $b = pack('Vvvv', 0x04034b50, 20, 0x0800, 0) . $time . pack('VVVvv', 0, 0, 0, strlen($name), 0) . $name;
        self::put($this->z, $b);
        $this->s['pos'] += strlen($b);
        $this->central($name, $at, 0, $time, 0, 0, 0, (0o40755 << 16) | 0x10);
    }

    /** The size the archive will have once texts of these [name => length] are added and it is closed. */
    public function finalSize(array $texts): int
    {
        $pos = (int)$this->s['pos'];
        $cd = (int)$this->s['cd'];
        $n = (int)$this->s['n'];
        foreach ($texts as $name => $len) {
            $cd += 46 + strlen($name) + ($pos >= 0xFFFFFFFF ? 12 : 0);
            $pos += 30 + strlen($name) + $len;
            $n++;
        }
        return $pos + $cd + 22 + ($n >= 0xFFFF || $pos >= 0xFFFFFFFF || $cd >= 0xFFFFFFFF ? 76 : 0);
    }

    public function close(bool $finish = false): void
    {
        if (!is_resource($this->z)) {
            return;
        }
        if ($finish) {
            $at = (int)$this->s['pos'];
            $len = (int)$this->s['cd'];
            $n = (int)$this->s['n'];
            fseek($this->c, 0);
            if (stream_copy_to_stream($this->c, $this->z) !== $len) {
                throw new RuntimeException('Cannot write the archive: is the disk full?');
            }
            if ($n >= 0xFFFF || $at >= 0xFFFFFFFF || $len >= 0xFFFFFFFF) {
                self::put($this->z, pack('VPvvVVPPPP', 0x06064b50, 44, 45, 45, 0, 0, $n, $n, $len, $at) . pack('VVPV', 0x07064b50, 0, $at + $len, 1));
            }
            self::put($this->z, pack('VvvvvVVv', 0x06054b50, 0, 0, min($n, 0xFFFF), min($n, 0xFFFF), min($len, 0xFFFFFFFF), min($at, 0xFFFFFFFF), 0));
        }
        fclose($this->z);
        fclose($this->c);
        if ($finish) {
            @unlink($this->file . '.cd');
        }
    }
}

/** A file that cannot be read (rights, removed meanwhile): said in the result, the rest goes on. */
final class DpUnreadable extends RuntimeException
{
}

// =====================================================================================================================
//  Table sync (export on the PC, apply on the target)
// =====================================================================================================================

/** The unique indexes of every table but the primary key (table => list of column lists), fewest columns first. */
function dpUniqueKeys(PDO $pdo): array
{
    $u = [];
    foreach ($pdo->query("SELECT TABLE_NAME t, INDEX_NAME i, COLUMN_NAME c FROM information_schema.STATISTICS
                           WHERE TABLE_SCHEMA = DATABASE() AND NON_UNIQUE = 0 AND INDEX_NAME <> 'PRIMARY' ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX") as $r) {
        $u[(string)$r['t']][(string)$r['i']][] = (string)$r['c'];
    }
    foreach ($u as $t => $l) {
        $l = array_values($l);
        usort($l, static fn (array $a, array $b): int => count($a) <=> count($b));
        $u[$t] = $l;
    }
    return $u;
}

/**
 * Local export of the tables whose data is sent, as lines (NDJSON, so the target reads them step by step): a first
 * line says how each table's rows are recognised from one database to the other — its KEY (the given columns, else a
 * unique index, else a non-auto primary key; never an auto-increment id) — and what its columns point at: LINKS (a
 * table sent too: id → key → id), REFS (a table not sent: the row pointed at is found on the target by its own key —
 * hf_ref, code, username… — given in "refkeys"), LOCAL (never written: ignored columns, a row of the same table, a
 * table without any key). Then one line per row, tables parents first.
 */
function dpSyncExport(PDO $pdo, array $wanted, string $out): array
{
    $names = array_map(static fn (array $w): string => (string)$w['table'], $wanted);
    $fks = [];
    foreach ($pdo->query('SELECT TABLE_NAME t, COLUMN_NAME c, REFERENCED_TABLE_NAME r FROM information_schema.KEY_COLUMN_USAGE
                           WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IS NOT NULL') as $r) {
        $fks[(string)$r['t']][(string)$r['c']] = (string)$r['r'];
    }
    $uniques = dpUniqueKeys($pdo);
    $keyable = static function (string $ref) use ($pdo, $uniques): bool {
        $s = dpStructure($pdo, $ref);
        return $s !== null && count($s['pk']) === 1 && (($uniques[$ref] ?? []) !== [] || !$s['auto']);
    };
    $meta = [];
    $data = [];
    $refIds = [];
    foreach ($wanted as $w) {
        $t = (string)$w['table'];
        $s = dpStructure($pdo, $t);
        if ($s === null) {
            throw new RuntimeException('Table not found in the local database: ' . $t);
        }
        $key = array_values(array_filter((array)($w['key'] ?? []), 'strlen'));
        if ($key === []) {
            $key = $uniques[$t][0] ?? (!$s['auto'] ? $s['pk'] : []);
        }
        if ($key === []) {   // its rows cannot be recognised on the target: left out, with the reason (the others still go)
            $meta[$t] = ['table' => $t, 'columns' => [], 'pk' => $s['pk'], 'auto' => $s['auto'], 'key' => [], 'links' => [], 'refs' => [], 'local' => [],
                'count' => 0, 'nokey' => (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn()];
            $data[$t] = [];
            continue;
        }
        $ignore = array_values(array_filter((array)($w['ignore'] ?? []), 'strlen'));
        $links = [];
        $refs = [];
        $local = $ignore;
        foreach ($fks[$t] ?? [] as $col => $ref) {
            if (in_array($col, $ignore, true)) {
                continue;
            }
            if ($ref !== $t && in_array($ref, $names, true)) {
                $links[$col] = $ref;
            } elseif ($ref !== $t && $keyable($ref)) {
                $refs[$col] = $ref;
            } else {
                $local[] = $col;
            }
        }
        foreach ((array)($w['links'] ?? []) as $col => $ref) {
            $links[(string)$col] = (string)$ref;
            unset($refs[(string)$col]);
            $local = array_values(array_diff($local, [(string)$col]));
        }
        $cols = array_keys($s['columns']);
        $where = trim((string)($w['where'] ?? ''));
        $rows = $pdo->query('SELECT * FROM ' . dpQ($t) . ($where !== '' ? ' WHERE ' . $where : '') . ($s['pk'] !== [] ? ' ORDER BY ' . implode(', ', array_map('dpQ', $s['pk'])) : ''))
            ->fetchAll(PDO::FETCH_NUM);
        foreach ($refs as $col => $ref) {
            $ci = array_search($col, $cols, true);
            foreach ($rows as $r) {
                if ($r[$ci] !== null) {
                    $refIds[$ref][(string)$r[$ci]] = true;
                }
            }
        }
        $meta[$t] = ['table' => $t, 'columns' => $cols, 'pk' => $s['pk'], 'auto' => $s['auto'], 'key' => $key,
            'links' => $links, 'refs' => $refs, 'local' => array_values(array_unique($local)), 'count' => count($rows)];
        $data[$t] = $rows;
    }
    // the key of each row pointed at in a table not sent: its first unique index with no empty value
    $refkeys = [];
    foreach ($refIds as $ref => $ids) {
        $s = dpStructure($pdo, $ref);
        $pk = $s['pk'][0];
        $cands = $uniques[$ref] ?? [];
        if ($cands === []) {   // a primary key that is not a counter (a code): it is its own key
            foreach (array_keys($ids) as $id) {
                $refkeys[$ref][(string)$id] = [[$pk], [(string)$id]];
            }
            continue;
        }
        $all = array_values(array_unique(array_merge(...$cands)));
        foreach (array_chunk(array_keys($ids), 1000) as $chunk) {
            $st = $pdo->prepare('SELECT ' . dpQ($pk) . ', ' . implode(', ', array_map('dpQ', $all)) . ' FROM ' . dpQ($ref)
                . ' WHERE ' . dpQ($pk) . ' IN (' . implode(',', array_fill(0, count($chunk), '?')) . ')');
            $st->execute(array_map('strval', $chunk));
            foreach ($st->fetchAll() as $r) {
                foreach ($cands as $k) {
                    $vals = array_map(static fn (string $c): ?string => $r[$c] === null ? null : (string)$r[$c], $k);
                    if (!in_array(null, $vals, true) && !in_array('', $vals, true)) {
                        $refkeys[$ref][(string)$r[$pk]] = [$k, $vals];
                        break;
                    }
                }
            }
        }
    }
    // parents first (a table after the tables it links to)
    $sorted = [];
    $visit = static function (string $t, array $seen) use (&$visit, &$sorted, $meta): void {
        if (isset($sorted[$t]) || isset($seen[$t])) {
            return;
        }
        $seen[$t] = true;
        foreach ($meta[$t]['links'] as $ref) {
            if (isset($meta[$ref])) {
                $visit($ref, $seen);
            }
        }
        $sorted[$t] = $meta[$t];
    };
    foreach (array_keys($meta) as $t) {
        $visit($t, []);
    }
    $flags = JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PRESERVE_ZERO_FRACTION | JSON_THROW_ON_ERROR;
    $h = fopen($out, 'wb');
    if ($h === false) {
        throw new RuntimeException('Cannot write ' . $out);
    }
    fwrite($h, json_encode(['format' => 3, 'tables' => array_values($sorted), 'refkeys' => (object)$refkeys], $flags) . "\n");
    foreach (array_keys($sorted) as $t) {
        foreach ($data[$t] as $row) {
            fwrite($h, json_encode($row, $flags) . "\n");
        }
    }
    fclose($h);
    return ['tables' => count($sorted), 'rows' => array_sum(array_map('count', $data))];
}

/** Columns computed by the database (GENERATED): never written. */
function dpGenerated(PDO $pdo, string $t): array
{
    $st = $pdo->prepare("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND EXTRA REGEXP 'VIRTUAL|STORED|PERSISTENT'");
    $st->execute([$t]);
    return array_map('strval', $st->fetchAll(PDO::FETCH_COLUMN));
}

/**
 * Applies the rows of a sync export to the target, step by step (each request works WORK_SECONDS, then says where it
 * stopped). Never deletes a row. A row is found by its key: same → nothing, different → updated, absent → added
 * (with its id of the PC when that id is free). A link is translated: to a row sent before (its new id), to a row of
 * a table not sent (found by that row's key); not found on the target: the link is left empty when the column allows
 * it, otherwise the row is not written. Simulation ($dryRun): nothing is written — rows are only compared and counted
 * (18/11/2026: 178 000 rows of stock took 3.5 min to simulate when each was written then rolled back).
 */
function dpSyncStep(PDO $pdo, array $head, $h, array &$st, bool $dryRun): void
{
    $tables = $head['tables'];
    $refkeys = (array)($head['refkeys'] ?? []);
    $parents = [];
    foreach ($tables as $T) {
        foreach ((array)$T['links'] as $ref) {
            $parents[$ref] = true;
        }
    }
    $refCache = [];
    $refPk = [];
    $ctx = null;
    $pdo->beginTransaction();
    try {
        while ($st['ti'] < count($tables) && dpTimeLeft() > 2) {
            $ti = $st['ti'];
            $T = $tables[$ti];
            $t = (string)$T['table'];
            if (!isset($st['res'][$ti])) {
                $st['res'][$ti] = ['table' => $t, 'added' => 0, 'updated' => 0, 'same' => 0, 'skipped' => 0, 'unlinked' => 0, 'details' => [],
                    'missing_columns' => [], 'columns' => [], 'rows' => []];
            }
            $r = &$st['res'][$ti];
            if (isset($T['nokey'])) {
                $r['skipped'] = (int)$T['nokey'];
                $r['nokey'] = true;
                // 18/11/2026: "but it has a primary key" — say that this key is a counter, numbered apart on each database
                $pkCols = (array)($T['pk'] ?? []);
                $why = $pkCols !== [] && !empty($T['auto'])
                    ? 'its primary key ' . implode(', ', $pkCols) . ' is only a counter, numbered apart on each database (the same number can be another row on the target), and it has no other unique index'
                    : 'no primary key and no unique index';
                $r['details'] = [['skip', $why . ': its rows cannot be recognised on the target. Set its key columns in the project settings.']];
                $st['ti']++;
                $st['ri'] = 0;
                unset($r);
                continue;
            }
            if ($ctx === null || $ctx['ti'] !== $ti) {
                $s = dpStructure($pdo, $t);
                $colsPc = array_map('strval', (array)$T['columns']);
                $ctx = ['ti' => $ti, 's' => $s, 'colsPc' => $colsPc];
                if ($s !== null) {
                    $cols = array_values(array_intersect($colsPc, array_keys($s['columns'])));
                    $r['missing_columns'] = array_values(array_diff($colsPc, $cols));
                    $r['columns'] = $cols;
                    $ctx['cols'] = $cols;
                    $ctx['local'] = array_merge((array)$T['local'], ['updated_at'], dpGenerated($pdo, $t));   // never written
                }
            }
            if ($st['ri'] >= (int)$T['count']) {
                $st['ti']++;
                $st['ri'] = 0;
                unset($r);
                continue;
            }
            $line = fgets($h);
            $st['ri']++;
            if ($line === false) {
                throw new RuntimeException('The rows of ' . $t . ' end too early in the package.');
            }
            $s = $ctx['s'];
            if ($s === null) {   // not there yet (created at deployment by a migration or "Structure"): its rows come then
                $r['table_missing'] = true;
                $r['pending'] = (int)$T['count'];
                unset($r);
                continue;
            }
            $vals = json_decode($line, true);
            $colsPc = $ctx['colsPc'];
            if (!is_array($vals) || count($vals) !== count($colsPc)) {
                unset($r);
                continue;
            }
            $note = static function (string $kind, string $text) use (&$r): void {
                $r[match ($kind) { 'add' => 'added', 'update' => 'updated', 'unlink' => 'unlinked', default => 'skipped' }]++;
                if (count(array_filter($r['details'], static fn (array $d): bool => $d[0] === $kind)) < 10) {
                    $r['details'][] = [$kind, $text];
                }
            };
            $cols = $ctx['cols'];
            $grid = static function (string $kind, string $label, array $row, array $old = []) use (&$r, $cols): void {
                if (count($r['rows']) < 200) {
                    $r['rows'][] = ['k' => $kind, 'key' => $label, 'values' => array_map(static fn (string $c): ?string => dpCell($row[$c] ?? null), $cols),
                        'old' => array_map(static fn (mixed $v): ?string => dpCell($v), $old)];
                }
            };
            $row = array_combine($colsPc, $vals);
            $key = (array)$T['key'];
            $links = (array)$T['links'];
            $local = $ctx['local'];
            $pkPc = (array)$T['pk'];
            $pkOne = count($pkPc) === 1 ? $pkPc[0] : null;
            $pk = $s['pk'];
            $auto = $s['auto'];
            $idPc = $pkOne !== null && isset($row[$pkOne]) ? (string)$row[$pkOne] : null;
            $label = implode(' / ', array_map(static fn (string $c): string => isset($links[$c]) && $row[$c] !== null
                ? ($st['labels'][$links[$c]][(string)$row[$c]] ?? '#' . $row[$c]) : (string)$row[$c], $key));
            if ($idPc !== null && isset($parents[$t])) {
                $st['labels'][$t][$idPc] = $label;
            }
            foreach ($links as $col => $ref) {
                if (!array_key_exists($col, $row) || $row[$col] === null) {
                    continue;
                }
                $id = $st['ids'][$ref][(string)$row[$col]] ?? null;
                if ($id === null) {
                    $note('skip', $label . ': ' . $col . ' points at a row of ' . $ref . ' that was not synced');
                    unset($r);
                    continue 2;
                }
                $row[$col] = $id;
            }
            foreach ((array)$T['refs'] as $col => $ref) {
                if (!array_key_exists($col, $row) || $row[$col] === null || !array_key_exists($col, $s['columns'])) {
                    continue;
                }
                $rk = $refkeys[$ref][(string)$row[$col]] ?? null;
                $found = null;
                if ($rk !== null) {
                    $ck = $ref . "\0" . implode("\0", (array)$rk[1]);
                    if (!array_key_exists($ck, $refCache)) {
                        if (!isset($refPk[$ref])) {
                            $refPk[$ref] = dpStructure($pdo, $ref)['pk'][0] ?? null;
                        }
                        $refCache[$ck] = null;
                        if ($refPk[$ref] !== null) {
                            $q = $pdo->prepare('SELECT ' . dpQ($refPk[$ref]) . ' FROM ' . dpQ($ref) . ' WHERE '
                                . implode(' AND ', array_map(static fn (string $c): string => dpQ($c) . ' = ?', (array)$rk[0])) . ' LIMIT 1');
                            $q->execute((array)$rk[1]);
                            $v = $q->fetchColumn();
                            $refCache[$ck] = $v === false ? null : $v;
                        }
                    }
                    $found = $refCache[$ck];
                }
                if ($found !== null) {
                    $row[$col] = $found;
                    continue;
                }
                $what = $ref . ' ' . ($rk !== null ? implode(' / ', (array)$rk[1]) : '#' . $row[$col]);
                if ($s['columns'][$col]) {   // may be empty: the row comes, without this link
                    $row[$col] = null;
                    $note('unlink', $label . ': ' . $col . ' → ' . $what . ' not on the target, left empty');
                } else {
                    $note('skip', $label . ': ' . $col . ' → ' . $what . ' not on the target');
                    unset($r);
                    continue 2;
                }
            }
            $where = [];
            $par = [];
            foreach ($key as $c) {
                if (!array_key_exists($c, $row) || $row[$c] === null || $row[$c] === '') {
                    $note('skip', $label . ': empty ' . $c);
                    unset($r);
                    continue 2;
                }
                $where[] = dpQ($c) . ' = ?';
                $par[] = $row[$c];
            }
            $q = $pdo->prepare('SELECT * FROM ' . dpQ($t) . ' WHERE ' . implode(' AND ', $where) . ' LIMIT 1');
            $q->execute($par);
            $cur = $q->fetch() ?: null;
            if ($cur !== null) {
                if ($idPc !== null && count($pk) === 1 && isset($parents[$t])) {
                    $st['ids'][$t][$idPc] = $cur[$pk[0]];
                }
                $changed = [];
                foreach ($cols as $c) {
                    // who created or last changed a row stays the target's own (18/11/2026: settings "updated" only for that)
                    if (in_array($c, $pk, true) || in_array($c, $key, true) || in_array($c, $local, true) || $c === 'created_at'
                        || preg_match('/^(created|updated|modified)_by(_id)?$/', $c) === 1) {
                        continue;
                    }
                    $a = $row[$c];
                    $b = $cur[$c] ?? null;
                    if (($a === null) !== ($b === null) || ($a !== null && (string)$a !== (string)$b)) {
                        $changed[] = $c;
                    }
                }
                if ($changed === []) {
                    $r['same']++;
                    unset($r);
                    continue;
                }
                if ($dryRun) {
                    $note('update', $label . ': ' . implode(', ', array_map(static fn (string $c): string =>
                        $c . ' ' . dpShow($cur[$c] ?? null) . ' → ' . dpShow($row[$c]), $changed)));
                    $grid('update', $label, $row, array_combine($changed, array_map(static fn (string $c): mixed => $cur[$c] ?? null, $changed)));
                    unset($r);
                    continue;
                }
                try {
                    $pdo->prepare('UPDATE ' . dpQ($t) . ' SET ' . implode(', ', array_map(static fn (string $c): string => dpQ($c) . ' = ?', $changed))
                        . ' WHERE ' . implode(' AND ', array_map(static fn (string $c): string => dpQ($c) . ' = ?', $pk)))
                        ->execute(array_merge(array_map(static fn (string $c): mixed => $row[$c], $changed), array_map(static fn (string $c): mixed => $cur[$c], $pk)));
                    $note('update', $label . ': ' . implode(', ', array_map(static fn (string $c): string =>
                        $c . ' ' . dpShow($cur[$c] ?? null) . ' → ' . dpShow($row[$c]), $changed)));
                    $grid('update', $label, $row, array_combine($changed, array_map(static fn (string $c): mixed => $cur[$c] ?? null, $changed)));
                } catch (\PDOException $e) {
                    $note('skip', $label . ': ' . ($e->errorInfo[2] ?? $e->getMessage()));
                }
                unset($r);
                continue;
            }
            if ($dryRun) {   // would be added: the rows pointing at it get its id of this PC, for the count
                if ($idPc !== null && isset($parents[$t])) {
                    $st['ids'][$t][$idPc] = $idPc;
                }
                $note('add', $label);
                $grid('add', $label, $row);
                unset($r);
                continue;
            }
            $ins = array_values(array_filter($cols, static fn (string $c): bool => !in_array($c, $local, true) && !($auto && count($pk) === 1 && $c === $pk[0])));
            $withId = false;
            if ($auto && count($pk) === 1 && $idPc !== null) {
                $chk = $pdo->prepare('SELECT COUNT(*) FROM ' . dpQ($t) . ' WHERE ' . dpQ($pk[0]) . ' = ?');
                $chk->execute([$idPc]);
                if ((int)$chk->fetchColumn() === 0) {
                    $ins[] = $pk[0];
                    $withId = true;
                }
            }
            try {
                $pdo->prepare('INSERT INTO ' . dpQ($t) . ' (' . implode(', ', array_map('dpQ', $ins)) . ') VALUES (' . implode(', ', array_fill(0, count($ins), '?')) . ')')
                    ->execute(array_map(static fn (string $c): mixed => $row[$c], $ins));
                if ($idPc !== null && isset($parents[$t])) {
                    $st['ids'][$t][$idPc] = ($auto && !$withId) ? (int)$pdo->lastInsertId() : ($row[$pk[0] ?? $pkOne] ?? $idPc);
                }
                $note('add', $label);
                $grid('add', $label, $row);
            } catch (\PDOException $e) {
                $note('skip', $label . ': ' . ($e->errorInfo[2] ?? $e->getMessage()));
            }
            unset($r);
        }
        $dryRun ? $pdo->rollBack() : $pdo->commit();
    } catch (\Throwable $e) {
        if ($pdo->inTransaction()) {
            $pdo->rollBack();
        }
        throw $e;
    }
}

/** The tables whose rows cannot be recognised from one database to the other: no unique index, a counter as key. */
function dpNoKey(PDO $pdo): array
{
    $u = dpUniqueKeys($pdo);
    $out = [];
    foreach (dpTables($pdo) as $t) {
        $s = dpStructure($pdo, $t);
        if ($t !== '_deploy_migrations' && $s !== null && ($u[$t] ?? []) === [] && ($s['auto'] || $s['pk'] === [])) {
            $out[] = $t;
        }
    }
    return $out;
}

/** Exact number of rows of every table. */
function dpCounts(PDO $pdo): array
{
    $out = [];
    foreach (dpTables($pdo) as $t) {
        if ($t !== '_deploy_migrations') {
            $out[$t] = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn();
        }
    }
    return $out;
}

// =====================================================================================================================
//  Migrations (table `_deploy_migrations`)
// =====================================================================================================================

function dpMigrationsTable(PDO $pdo): void
{
    $pdo->exec('CREATE TABLE IF NOT EXISTS `_deploy_migrations` (`name` VARCHAR(255) NOT NULL PRIMARY KEY, `checksum` CHAR(40) NOT NULL,
                `applied_at` DATETIME NOT NULL) DEFAULT CHARSET=utf8mb4');
}

/** name => checksum of the applied migrations; null when the table does not exist yet (never deployed by the app). */
function dpApplied(PDO $pdo): ?array
{
    if (!in_array('_deploy_migrations', dpTables($pdo), true)) {
        return null;
    }
    $out = [];
    foreach ($pdo->query('SELECT name, checksum FROM `_deploy_migrations`') as $r) {
        $out[(string)$r['name']] = (string)$r['checksum'];
    }
    return $out;
}

/**
 * Pending migrations of a release. Already recorded: skipped (re-run if its file changed and "rerun_changed").
 * Never recorded (first deployment by the app): a migration whose file is already in the project folder on the target
 * is considered applied (baseline) — the target was deployed by other means up to that file.
 */
function dpPendingMigrations(PDO $pdo, array $m): array
{
    $mig = (array)($m['migrations']['files'] ?? []);
    $rerun = (bool)($m['migrations']['rerun_changed'] ?? false);
    $applied = dpApplied($pdo);
    // An empty database has applied nothing, whatever files are already there (e.g. after a files-only install).
    $empty = array_diff(dpTables($pdo), ['_deploy_migrations']) === [];
    $run = $baseline = [];
    foreach ($mig as $f) {
        $p = dpSafePath((string)($f['path'] ?? ''));
        if ($p === null) {
            continue;
        }
        $name = basename($p);
        $sha = (string)($f['sha1'] ?? '');
        if ($applied !== null && isset($applied[$name])) {
            if ($rerun && $applied[$name] !== $sha) {
                $run[] = ['path' => $p, 'reason' => 'changed'];
            }
            continue;
        }
        if ($applied === null && !$empty && is_file(DP_ROOT . '/' . $p)) {
            if ($rerun && sha1_file(DP_ROOT . '/' . $p) !== $sha) {
                $run[] = ['path' => $p, 'reason' => 'changed'];
            } else {
                $baseline[] = $p;
            }
            continue;
        }
        $run[] = ['path' => $p, 'reason' => 'new'];
    }
    return ['run' => $run, 'baseline' => $baseline, 'tracked' => $applied !== null];
}

// =====================================================================================================================
//  Web actions
// =====================================================================================================================

function aStatus(): array
{
    $ext = [];
    foreach (['pdo_mysql', 'zip', 'zlib', 'mbstring', 'json', 'openssl', 'curl', 'gd', 'intl', 'fileinfo'] as $x) {
        $ext[$x] = extension_loaded($x);
    }
    $m = dpLastManifest();
    $e = [
        'ok' => true, 'agent' => AGENT_VERSION, 'agent_sha1' => (string)sha1_file(__FILE__),
        'features' => ['file', 'compare', 'update_agent', 'row_values', 'row_grid', 'table', 'structure', 'clone', 'schema_sql', 'inventory', 'sql', 'tables', 'sync_steps', 'counts', 'create_db', 'export', 'restore', 'fs'], 'php' => PHP_VERSION, 'os' => PHP_OS_FAMILY,
        'server' => (string)($_SERVER['SERVER_SOFTWARE'] ?? ''), 'extensions' => $ext,
        'root' => DP_ROOT, 'writable' => is_writable(DP_ROOT), 'private' => str_replace('\\', '/', dpPrivate()),
        'files' => count(array_diff(scandir(DP_ROOT) ?: [], ['.', '..'])),
        'release' => $m !== null ? ['label' => $m['label'] ?? '', 'date' => $m['date'] ?? '', 'source' => $m['source'] ?? '', 'project' => $m['project'] ?? ''] : null,
        'limits' => ['memory_limit' => ini_get('memory_limit'), 'max_execution_time' => ini_get('max_execution_time'),
            'upload_max_filesize' => ini_get('upload_max_filesize'), 'post_max_size' => ini_get('post_max_size')],
        'restore' => dpPendingRestore(),
        'disk_free_mb' => ($f = @disk_free_space(DP_ROOT)) !== false ? (int)($f / 1048576) : null,
    ];
    try {
        $c = dpDbConfig();
        $pdo = dpPdo();
        $e['db'] = ['ok' => true, 'name' => $c['name'], 'host' => $c['host'], 'source' => $c['source'],
            'version' => (string)$pdo->query('SELECT VERSION()')->fetchColumn(), 'tables' => count(dpTables($pdo)),
            'tracked' => dpApplied($pdo) !== null];
    } catch (\Throwable $t) {
        $e['db'] = ['ok' => false, 'error' => $t->getMessage()];
        // the settings are known but the database is not there (deleted, never made): "Install…" can create it
        if ($t instanceof PDOException && (str_contains($t->getMessage(), '[1049]') || str_contains($t->getMessage(), 'Unknown database'))) {
            $e['db'] += ['missing' => true, 'name' => (string)(dpDbConfig()['name'] ?? '')];
        }
    }
    return $e;
}

function aConfigure(array $p): array
{
    $f = dpPrivate() . '/config.php';
    $db = (array)($p['db'] ?? []);
    if (trim((string)($db['name'] ?? '')) === '') {
        @unlink($f);   // back to auto-detection
        return ['ok' => true, 'auto' => true];
    }
    $c = ['host' => (string)($db['host'] ?? 'localhost'), 'port' => (string)($db['port'] ?? '3306'), 'name' => (string)$db['name'],
        'user' => (string)($db['user'] ?? ''), 'pass' => (string)($db['pass'] ?? '')];
    $pdo = dpConnect($c);
    dpWrite($f, "<?php\n// Written by the Déploiement agent on " . date('Y-m-d H:i') . ".\nreturn " . var_export(['db' => $c], true) . ";\n");
    return ['ok' => true, 'version' => (string)$pdo->query('SELECT VERSION()')->fetchColumn(), 'tables' => count(dpTables($pdo))];
}

function aUpload(array $p): array
{
    $name = dpSafeName($p['name'] ?? '');
    $off = (int)($p['offset'] ?? 0);
    $f = dpPrivate('packages') . '/' . $name . '.part';
    clearstatcache();
    $size = is_file($f) ? (int)filesize($f) : 0;
    if ($off === 0 && $size > 0) {
        @unlink($f);
        $size = 0;
    }
    if ($off !== $size) {
        return ['ok' => false, 'message' => 'Chunk expected at ' . $size . ', received at ' . $off . '.', 'size' => $size];
    }
    $in = fopen('php://input', 'rb');
    $out = fopen($f, 'ab');
    if ($in === false || $out === false) {
        throw new RuntimeException('Cannot write ' . $f);
    }
    $n = stream_copy_to_stream($in, $out);
    fclose($in);
    fclose($out);
    return ['ok' => true, 'size' => $size + (int)$n];
}

/** End of a transfer (HTTP chunks, FTP, SFTP, folder): "<name>.part" checked (SHA-256), then renamed "<name>". */
function aUploadDone(array $p): array
{
    $name = dpSafeName($p['name'] ?? '');
    $part = dpPrivate('packages') . '/' . $name . '.part';
    $final = dpPrivate('packages') . '/' . $name;
    $want = strtolower((string)($p['sha256'] ?? ''));
    if (!is_file($part)) {
        if (is_file($final) && hash_file('sha256', $final) === $want) {
            return ['ok' => true, 'size' => filesize($final)];
        }
        throw new RuntimeException('Received file not found: ' . $name . '.part');
    }
    if (!hash_equals($want, (string)hash_file('sha256', $part))) {
        @unlink($part);
        throw new RuntimeException('The file ' . $name . ' arrived damaged (checksum differs): send it again.');
    }
    @unlink($final);
    if (!rename($part, $final)) {
        throw new RuntimeException('Cannot rename ' . $name);
    }
    return ['ok' => true, 'size' => filesize($final)];
}

function aPlan(array $p): array
{
    [$zip, $m] = dpPackage($p['package'] ?? '');
    $zip->close();
    $keep = (array)($m['keep'] ?? []);
    $force = array_flip((array)($m['force'] ?? []));   // the target's own files (".env.production" sent as ".env")
    $last = dpLastManifest();
    $new = $changed = $removed = [];
    foreach ($m['files'] as $rel => $sha1) {
        $rel = dpSafePath((string)$rel);
        if ($rel === null || (dpKept($rel, $keep) && !isset($force[$rel]))) {
            continue;
        }
        $f = DP_ROOT . '/' . $rel;
        if (!is_file($f)) {
            $new[] = $rel;
        } elseif (sha1_file($f) !== $sha1) {
            $changed[] = $rel;
        }
    }
    if ($last !== null) {
        foreach (array_keys($last['files'] ?? []) as $rel) {
            $rel = dpSafePath((string)$rel);
            if ($rel !== null && !isset($m['files'][$rel]) && !dpKept($rel, $keep) && is_file(DP_ROOT . '/' . $rel)) {
                $removed[] = $rel;
            }
        }
    }
    [$zip2] = dpPackage($p['package'] ?? '');
    $stale = dpStale($zip2, $m, array_merge($new, $changed));
    $zip2->close();
    $out = ['ok' => true, 'label' => $m['label'] ?? '', 'date' => $m['date'] ?? '', 'source' => $m['source'] ?? '',
        'total' => count($m['files']), 'new' => $new, 'changed' => $changed, 'removed' => $removed, 'stale' => $stale,
        'first_release' => $last === null, 'migrations' => ['run' => [], 'baseline' => [], 'tracked' => false], 'db_ok' => false];
    try {
        $pdo = dpPdo();
        $out['db_ok'] = true;
        $out['migrations'] = dpPendingMigrations($pdo, $m);
    } catch (\Throwable $e) {
        $out['db_error'] = $e->getMessage();
    }
    return $out;
}

function aMigrate(array $p): array
{
    [$zip, $m] = dpPackage($p['package'] ?? '');
    $pdo = dpPdo();
    dpMigrationsTable($pdo);
    $sha = [];
    foreach ((array)($m['migrations']['files'] ?? []) as $f) {
        $sha[(string)$f['path']] = (string)$f['sha1'];
    }
    $rec = $pdo->prepare('REPLACE INTO `_deploy_migrations` (name, checksum, applied_at) VALUES (?, ?, NOW())');
    foreach ((array)($p['baseline'] ?? []) as $path) {
        $rec->execute([basename((string)$path), $sha[(string)$path] ?? '']);
    }
    $done = [];
    foreach ((array)($p['run'] ?? []) as $path) {
        $path = dpSafePath((string)$path);
        if ($path === null) {
            continue;
        }
        $sql = $zip->getFromName($path);
        if ($sql === false) {
            $zip->close();
            return ['ok' => false, 'message' => 'Not in the package: ' . $path, 'done' => $done];
        }
        try {
            $n = dpRunSql($pdo, $sql, basename($path));
        } catch (\Throwable $e) {
            $zip->close();
            return ['ok' => false, 'message' => $e->getMessage(), 'done' => $done, 'failed' => $path];
        }
        $rec->execute([basename($path), $sha[$path] ?? sha1($sql)]);
        $done[] = ['path' => $path, 'statements' => $n];
    }
    $zip->close();
    return ['ok' => true, 'done' => $done];
}

function aMarkMigrations(array $p): array
{
    [$zip, $m] = dpPackage($p['package'] ?? '');
    $zip->close();
    $pdo = dpPdo();
    dpMigrationsTable($pdo);
    $rec = $pdo->prepare('REPLACE INTO `_deploy_migrations` (name, checksum, applied_at) VALUES (?, ?, NOW())');
    $n = 0;
    foreach ((array)($m['migrations']['files'] ?? []) as $f) {
        $rec->execute([basename((string)$f['path']), (string)$f['sha1']]);
        $n++;
    }
    return ['ok' => true, 'marked' => $n];
}

function aApplyFiles(array $p): array
{
    [$zip, $m] = dpPackage($p['package'] ?? '');
    $keep = (array)($m['keep'] ?? []);
    $force = array_flip((array)($m['force'] ?? []));
    $last = dpLastManifest();
    $written = $same = 0;
    $bad = [];
    $differ = [];
    foreach ($m['files'] as $rel => $sha1) {
        $rel = dpSafePath((string)$rel);
        if ($rel !== null && !(dpKept($rel, $keep) && !isset($force[$rel])) && (!is_file(DP_ROOT . '/' . $rel) || sha1_file(DP_ROOT . '/' . $rel) !== $sha1)) {
            $differ[] = $rel;
        }
    }
    $stale = dpStale($zip, $m, $differ);
    if ($stale !== []) {   // a package with only some files, and the target changed since: nothing is written
        $zip->close();
        return ['ok' => false, 'code' => 'stale', 'stale' => array_slice($stale, 0, 20),
            'message' => 'The target changed since the simulation (' . count($stale) . ' file(s), e.g. ' . $stale[0] . '): simulate again.'];
    }
    for ($i = 0; $i < $zip->numFiles; $i++) {
        $rel = $zip->getNameIndex($i);
        if ($rel === false || str_ends_with($rel, '/') || str_starts_with($rel, '__deploy/')) {
            continue;
        }
        $rel = dpSafePath($rel);
        if ($rel === null || (dpKept($rel, $keep) && !isset($force[$rel]))) {
            continue;
        }
        $f = DP_ROOT . '/' . $rel;
        $sha = $m['files'][$rel] ?? null;
        if ($sha !== null && is_file($f) && sha1_file($f) === $sha) {
            $same++;
            continue;
        }
        $c = $zip->getFromIndex($i);
        if ($c === false) {
            $bad[] = $rel;
            continue;
        }
        dpWrite($f, $c);
        $written++;
    }
    $zip->close();
    $removed = 0;
    if ($last !== null) {
        foreach (array_keys($last['files'] ?? []) as $rel) {
            $rel = dpSafePath((string)$rel);
            if ($rel !== null && !isset($m['files'][$rel]) && !dpKept($rel, $keep) && is_file(DP_ROOT . '/' . $rel) && @unlink(DP_ROOT . '/' . $rel)) {
                $removed++;
            }
        }
    }
    file_put_contents(dpPrivate() . '/manifest.json', json_encode($m, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES));
    if (function_exists('opcache_reset')) {
        @opcache_reset();
    }
    return ['ok' => $bad === [], 'written' => $written, 'same' => $same, 'removed' => $removed, 'unreadable' => $bad,
        'message' => $bad === [] ? null : count($bad) . ' unreadable file(s) in the package.'];
}

function aSync(array $p): array
{
    $dry = (bool)($p['dry_run'] ?? true);
    $work = dpPrivate('work');
    $st = $p['state'] ?? null;
    if (!is_array($st)) {
        [$zip] = dpPackage($p['package'] ?? '');
        $in = $zip->getStream('__deploy/sync.ndjson');
        if ($in === false) {
            $zip->close();
            return ['ok' => true, 'done' => true, 'tables' => [], 'none' => true, 'dry_run' => $dry];
        }
        foreach (glob($work . '/sync-*') ?: [] as $old) {   // what an interrupted sync left
            if (filemtime($old) < time() - 86400) {
                @unlink($old);
            }
        }
        $id = bin2hex(random_bytes(6));
        $o = fopen($work . '/sync-' . $id . '.ndjson', 'wb');
        stream_copy_to_stream($in, $o);
        fclose($o);
        fclose($in);
        $zip->close();
        $h = fopen($work . '/sync-' . $id . '.ndjson', 'rb');
        fgets($h);
        $state = ['offset' => ftell($h), 'ti' => 0, 'ri' => 0, 'ids' => [], 'labels' => [], 'res' => []];
        fclose($h);
        file_put_contents($work . '/sync-' . $id . '.state', json_encode($state, JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE));
        $st = ['id' => $id];
    }
    $id = dpSafeName($st['id'] ?? '');
    $file = $work . '/sync-' . $id . '.ndjson';
    $sf = $work . '/sync-' . $id . '.state';
    if (!is_file($file) || !is_file($sf)) {
        throw new RuntimeException('The rows of this synchronisation are gone from the target: simulate again.');
    }
    $lock = fopen($sf . '.lock', 'c');
    if ($lock !== false) {
        flock($lock, LOCK_EX);   // a step asked again while the cut one still runs: it waits, then goes on from there
    }
    $state = json_decode((string)file_get_contents($sf), true);
    $h = fopen($file, 'rb');
    $head = json_decode((string)fgets($h), true);
    if (!is_array($head['tables'] ?? null) || !is_array($state)) {
        throw new RuntimeException('Unreadable sync data in the package.');
    }
    fseek($h, (int)$state['offset']);
    dpSyncStep(dpPdo(), $head, $h, $state, $dry);
    $state['offset'] = ftell($h);
    fclose($h);
    if ($state['ti'] >= count($head['tables'])) {
        @unlink($file);
        @unlink($sf);
        if ($lock !== false) {
            fclose($lock);
            @unlink($sf . '.lock');
        }
        return ['ok' => true, 'done' => true, 'tables' => array_values($state['res']), 'dry_run' => $dry];
    }
    file_put_contents($sf . '.tmp', json_encode($state, JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE));
    rename($sf . '.tmp', $sf);   // never half written
    if ($lock !== false) {
        fclose($lock);
    }
    $T = $head['tables'][$state['ti']];
    $done = array_sum(array_map(static fn (array $x): int => (int)$x['count'], array_slice($head['tables'], 0, $state['ti']))) + $state['ri'];
    $all = array_sum(array_map(static fn (array $x): int => (int)$x['count'], $head['tables']));
    return ['ok' => true, 'done' => false, 'state' => ['id' => $id],
        'progress' => $T['table'] . ': ' . $state['ri'] . ' / ' . $T['count'] . '  (' . ($all > 0 ? (int)(100 * $done / $all) : 100) . ' %)'];
}

function aVerify(array $p): array
{
    [$zip] = dpPackage($p['package'] ?? '');
    $ref = json_decode((string)$zip->getFromName('__deploy/schema.json'), true);
    $zip->close();
    if (!is_array($ref['tables'] ?? null)) {
        return ['ok' => true, 'missing' => [], 'none' => true];
    }
    $have = dpSchema(dpPdo());
    $missing = [];
    foreach ($ref['tables'] as $t => $cols) {
        if (!isset($have[$t])) {
            $missing[] = ['table' => $t, 'column' => null];
            continue;
        }
        foreach (array_diff((array)$cols, $have[$t]) as $c) {
            $missing[] = ['table' => $t, 'column' => $c];
        }
    }
    return ['ok' => true, 'missing' => $missing, 'tables' => count($ref['tables'])];
}

// =====================================================================================================================
//  Structure of chosen tables (asked 17/11/2026: "some tables with their data, some only their structure")
// =====================================================================================================================

/** CREATE TABLE of each wanted table that exists (its counter removed: not a difference of structure). */
function dpTablesDdl(PDO $pdo, array $wanted): array
{
    $have = dpTables($pdo);
    $out = [];
    foreach ($wanted as $t) {
        $t = (string)$t;
        if (!in_array($t, $have, true)) {
            continue;
        }
        $row = $pdo->query('SHOW CREATE TABLE ' . dpQ($t))->fetch(PDO::FETCH_NUM);
        $out[$t] = preg_replace('/ AUTO_INCREMENT=\d+/', '', (string)$row[1]);
    }
    return $out;
}

/**
 * The parts of a CREATE TABLE: columns (name => definition, in order) and indexes (name => definition; PRIMARY for
 * the primary key). Constraints (foreign keys, checks) are left out: never added nor compared.
 * @return array{columns: array<string,string>, keys: array<string,string>}
 */
function dpDdlParts(string $ddl): array
{
    $cols = [];
    $keys = [];
    foreach (preg_split('/\R/', $ddl) ?: [] as $line) {
        $l = rtrim(trim($line), ',');
        if (preg_match('/^`((?:[^`]|``)+)`\s+(.+)$/s', $l, $m) === 1) {
            $cols[str_replace('``', '`', $m[1])] = $l;
        } elseif (str_starts_with($l, 'PRIMARY KEY')) {
            $keys['PRIMARY'] = $l;
        } elseif (preg_match('/^(?:UNIQUE |FULLTEXT |SPATIAL )?(?:KEY|INDEX) `((?:[^`]|``)+)`/', $l, $m) === 1) {
            $keys[str_replace('``', '`', $m[1])] = $l;
        }
    }
    return ['columns' => $cols, 'keys' => $keys];
}

/** A column definition written the same way by two servers: no display width, no character set, same defaults. */
function dpColumnNorm(string $def): string
{
    $d = strtolower($def);
    $d = (string)preg_replace('/\b(tinyint|smallint|mediumint|int|bigint)\(\d+\)/', '$1', $d);
    $d = (string)preg_replace('/ (character set|charset) [a-z0-9_]+| collate [a-z0-9_]+/', '', $d);
    $d = str_replace(['current_timestamp()', 'now()'], 'current_timestamp', $d);
    $d = (string)preg_replace("/default '(-?\\d+(?:\\.\\d+)?)'/", 'default $1', $d);
    $d = (string)preg_replace('/ default null\b/', '', $d);   // a column that may be null has null by default
    return trim((string)preg_replace('/\s+/', ' ', $d));
}

/**
 * What makes the target's tables like the developer's ($ddl: table => CREATE TABLE of this PC): the table when it is
 * missing, the columns missing (at the same place), the columns that differ, the indexes missing. Nothing is removed:
 * a column or an index only on the target stays. Not dry: run in order, stops at the first error.
 */
function dpTablesApply(PDO $pdo, array $ddl, bool $dryRun): array
{
    $have = dpTables($pdo);
    $out = [];
    foreach ($ddl as $t => $create) {
        $t = (string)$t;
        $missing = !in_array($t, $have, true);
        $todo = [];
        $kept = [];
        if ($missing) {
            $todo[] = ['what' => 'create', 'name' => $t, 'sql' => (string)preg_replace('/^CREATE TABLE /', 'CREATE TABLE IF NOT EXISTS ', (string)$create, 1)];
        } else {
            $row = $pdo->query('SHOW CREATE TABLE ' . dpQ($t))->fetch(PDO::FETCH_NUM);
            $mine = dpDdlParts((string)$create);
            $there = dpDdlParts((string)$row[1]);
            $prev = null;
            foreach ($mine['columns'] as $c => $def) {
                if (!isset($there['columns'][$c])) {
                    $todo[] = ['what' => 'add_column', 'name' => $c,
                        'sql' => 'ALTER TABLE ' . dpQ($t) . ' ADD COLUMN ' . $def . ($prev === null ? ' FIRST' : ' AFTER ' . dpQ($prev))];
                } elseif (dpColumnNorm($def) !== dpColumnNorm($there['columns'][$c])) {
                    $todo[] = ['what' => 'change_column', 'name' => $c, 'sql' => 'ALTER TABLE ' . dpQ($t) . ' MODIFY COLUMN ' . $def,
                        'before' => $there['columns'][$c], 'after' => $def];
                }
                $prev = $c;
            }
            foreach ($mine['keys'] as $k => $def) {
                if (!isset($there['keys'][$k])) {
                    $todo[] = ['what' => 'add_key', 'name' => $k, 'sql' => 'ALTER TABLE ' . dpQ($t) . ' ADD ' . $def];
                }
            }
            $kept = array_values(array_diff(array_keys($there['columns']), array_keys($mine['columns'])));
        }
        $r = ['table' => $t, 'create' => $missing, 'changes' => $todo, 'kept_columns' => $kept, 'done' => 0];
        if (!$dryRun && $todo !== []) {
            $pdo->exec('SET FOREIGN_KEY_CHECKS = 0');
            try {
                foreach ($todo as $x) {
                    $pdo->exec($x['sql']);
                    $r['done']++;
                }
            } catch (\Throwable $e) {
                $r['error'] = $e->getMessage();
                $out[] = $r;
                $pdo->exec('SET FOREIGN_KEY_CHECKS = 1');
                return ['tables' => $out, 'stopped' => true];
            }
            $pdo->exec('SET FOREIGN_KEY_CHECKS = 1');
        }
        $out[] = $r;
    }
    return ['tables' => $out, 'stopped' => false];
}

function aTables(array $p): array
{
    [$zip] = dpPackage($p['package'] ?? '');
    $json = $zip->getFromName('__deploy/tables.json');
    $zip->close();
    if ($json === false) {
        return ['ok' => true, 'tables' => [], 'none' => true];
    }
    $d = json_decode($json, true);
    if (!is_array($d['tables'] ?? null)) {
        throw new RuntimeException('Unreadable table structures in the package.');
    }
    $dry = (bool)($p['dry_run'] ?? true);
    $r = dpTablesApply(dpPdo(), $d['tables'], $dry);
    $last = end($r['tables']);
    return ['ok' => !$r['stopped'], 'tables' => $r['tables'], 'dry_run' => $dry]
        + ($r['stopped'] ? ['message' => 'Table ' . $last['table'] . ': ' . ($last['error'] ?? '')] : []);
}

/**
 * Creates the target database when it is missing (asked 19/11/2026: the database of a test PC was deleted, "Install…"
 * could not make it again). Connects without a database; the user of the settings needs the right to create one —
 * on shared hosting it is created in the host's panel instead, and the message says so.
 */
function aCreateDb(): array
{
    $c = dpDbConfig();
    $name = (string)($c['name'] ?? '');
    if (preg_match('/^[A-Za-z0-9_$-]{1,64}$/', $name) !== 1) {
        throw new RuntimeException('Invalid database name: ' . $name);
    }
    try {
        dpConnect($c);
        return ['ok' => true, 'created' => false, 'name' => $name];   // already there
    } catch (\Throwable) {
    }
    try {
        dpConnect(['name' => ''] + $c)->exec('CREATE DATABASE IF NOT EXISTS ' . dpQ($name) . ' CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci');
    } catch (\PDOException $e) {
        return ['ok' => false, 'code' => 'create_refused', 'message' => 'The database "' . $name . '" could not be created with the user "' . ($c['user'] ?? '')
            . '": ' . ($e->errorInfo[2] ?? $e->getMessage()) . '. Create it in your host\'s panel (or phpMyAdmin), then try again.'];
    }
    return ['ok' => true, 'created' => true, 'name' => $name];
}

function aList(): array
{
    $out = [];
    foreach (['backups', 'packages'] as $d) {
        foreach (glob(dpPrivate($d) . '/*') ?: [] as $f) {
            if (is_file($f)) {
                $out[] = ['folder' => $d, 'name' => basename($f), 'size' => filesize($f), 'date' => date('Y-m-d H:i:s', (int)filemtime($f))];
            }
        }
    }
    usort($out, static fn (array $a, array $b): int => strcmp($b['date'], $a['date']));
    return ['ok' => true, 'files' => $out];
}

function aDownload(array $p): never
{
    if (isset($p['job'])) {   // the archive of an export
        $f = dpPrivate('work') . '/' . dpSafeName($p['job']) . '/' . (($p['file'] ?? '') === 'database.sql.gz' ? 'database.sql.gz' : 'export.zip');
    } else {
        $f = dpPrivate(($p['folder'] ?? 'backups') === 'packages' ? 'packages' : 'backups') . '/' . dpSafeName($p['file'] ?? '');
    }
    if (!is_file($f)) {
        throw new RuntimeException('File not found: ' . ($p['file'] ?? ''));
    }
    dpStream($f, $p);
}

/** A part of a file (offset, length), as it is. */
function dpStream(string $f, array $p): never
{
    $total = (int)filesize($f);
    $off = max(0, (int)($p['offset'] ?? 0));
    $len = max(1, min((int)($p['length'] ?? 4194304), 8388608));
    while (ob_get_level() > 0) {
        ob_end_clean();
    }
    $left = min($len, max(0, $total - $off));
    header('Content-Type: application/octet-stream');
    header('X-Deploy-Total: ' . $total);
    header('Content-Length: ' . $left);
    header('Cache-Control: no-store');
    $fh = fopen($f, 'rb');
    fseek($fh, $off);
    while ($left > 0 && !feof($fh)) {
        $b = (string)fread($fh, min(65536, $left));
        echo $b;
        $left -= strlen($b);
    }
    fclose($fh);
    exit;
}

function aDelete(array $p): array
{
    $folder = ($p['folder'] ?? 'packages') === 'backups' ? 'backups' : 'packages';
    $f = dpPrivate($folder) . '/' . dpSafeName($p['file'] ?? '');
    return ['ok' => !is_file($f) || @unlink($f)];
}

// =====================================================================================================================
//  Export of the target: its database and its files, never the agent nor what it keeps
// =====================================================================================================================

function dpSensitive(string $rel): bool
{
    static $re = null;
    $re ??= '~' . implode('|', array_map(static fn (string $g): string => str_replace('~', '\~', substr(dpGlob($g), 1, -2)), DP_SENSITIVE)) . '~i';
    if (preg_match('/\.env\.(example|sample|dist|template)$/i', $rel) === 1) {
        return false;
    }
    return preg_match($re, $rel) === 1;
}

/** A settings file, under whatever name, that carries the password of the database. */
function dpHoldsPassword(string $path): bool
{
    static $re = null;
    if ($re === null) {
        $re = [];
        try {
            $c = dpDbConfig();
            $pass = (string)($c['pass'] ?? '');
            if ($pass !== '') {
                foreach (array_unique([$pass, addcslashes($pass, "'\\"), rawurlencode($pass)]) as $x) {
                    $x = preg_quote($x, '~');
                    $re[] = '~(?:pass|pwd)\w*[\'"\]]*\s*(?:=>|=|:|,)\s*[\'"]?' . $x . '[\'"]?\s*(?:[,;)}\]<\s]|$)~im';
                    $re[] = '~[\'"]' . preg_quote((string)($c['user'] ?? ''), '~') . '[\'"]\s*,\s*[\'"]' . $x . '[\'"]~';
                    $re[] = '~://[^\s/@]*:' . $x . '@~';
                }
            }
        } catch (\Throwable) {
        }
    }
    if ($re === [] || preg_match('/\.(php|inc|ini|json|ya?ml|xml|conf|cfg|txt|properties|toml|bak|old|save|dist|orig)$/i', $path) !== 1 || (int)@filesize($path) > 524288) {
        return false;
    }
    $txt = (string)@file_get_contents($path);
    foreach ($re as $r) {
        if (preg_match($r, $txt) === 1) {
            return true;
        }
    }
    return false;
}

/** An archive left by a backup: exports of this app, and archives or dumps kept in a folder of backups. */
function dpOldBackup(string $rel): bool
{
    return preg_match('#(^|/)(CIBLE_BACKUP_[^/]*|db-\d{8}-\d{6}-[^/]*\.sql\.gz|files-\d{8}-\d{6}-[^/]*\.zip)$#i', $rel) === 1
        || preg_match('#(^|/)(backups?|sauvegardes?|dumps?)/(.*/)?[^/]+\.(zip|sql|gz|tgz|tar|bz2|xz|7z|rar|bak|dump)$#i', $rel) === 1;
}

/** Why a path stays out of an export ('' = it is exported). $rel of a folder ends with "/". */
function dpExportOut(string $rel, array $exclude): string
{
    if (dpKept($rel, [])) {
        return 'agent';
    }
    if (dpSensitive($rel)) {
        return 'sensitive';
    }
    if (dpOldBackup($rel)) {
        return 'backup';
    }
    foreach ($exclude as $g) {
        if (trim((string)$g) !== '' && preg_match(dpGlob((string)$g), $rel) === 1) {
            return 'excluded';
        }
    }
    return '';
}

/**
 * Everything under $from ('' = the project folder), folders before what they hold: [relative path, kind, reason].
 * Kinds: f a file, d a folder that is empty or left out, x left out (reason). A link is never followed.
 * @return Generator<array{0:string,1:string,2:string}>
 */
function dpWalk(string $from, callable $out): Generator
{
    $dir = DP_ROOT . ($from === '' ? '' : '/' . $from);
    $names = @scandir($dir);
    if ($names === false) {
        yield [$from . '/', 'x', 'unreadable'];
        return;
    }
    $n = 0;
    foreach ($names as $name) {
        if ($name === '.' || $name === '..') {
            continue;
        }
        $n++;
        $rel = ($from === '' ? '' : $from . '/') . $name;
        $abs = $dir . '/' . $name;
        if (dpIsLink($abs)) {
            yield [$rel, 'x', 'link'];
        } elseif (is_dir($abs)) {
            $why = $out($rel . '/');
            if ($why !== '') {
                yield [$rel . '/', 'x', $why];
            } else {
                yield from dpWalk($rel, $out);
            }
        } else {
            $why = str_ends_with($name, '.dp-tmp') ? 'excluded' : $out($rel);
            yield $why === '' ? [$rel, 'f', ''] : [$rel, 'x', $why];
        }
    }
    if ($n === 0 && $from !== '') {
        yield [$from . '/', 'd', ''];
    }
}

/** Seconds of work of one step of a job (shorter in the tests). */
function dpUntil(): float
{
    return DP_START + (float)($GLOBALS['dp_seconds'] ?? WORK_SECONDS - 2);
}

/** Lines of JSON written to / read from a file of a job. */
function dpAddLine($h, array $x): void
{
    if (fwrite($h, json_encode($x, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE) . "\n") === false) {
        throw new RuntimeException('Cannot write on the target: is the disk full?');
    }
}

/** Goes on in a list from $s['at'], one call of $do per line, until the end (true) or the end of the step (false). */
function dpEachLine(string $file, array &$s, callable $do): bool
{
    $h = fopen($file, 'rb');
    fseek($h, (int)$s['at']);
    try {
        while (($l = fgets($h)) !== false) {
            $x = json_decode($l, true);
            if (is_array($x)) {
                $do($x);
            }
            $s['at'] = ftell($h);
            $s['n'] = ($s['n'] ?? 0) + 1;
            if (microtime(true) > dpUntil()) {
                return feof($h) || $s['at'] >= (int)filesize($file);
            }
        }
        return true;
    } finally {
        fclose($h);
    }
}

function dpLog(string $text): void
{
    @file_put_contents(dpPrivate() . '/operations.log', date('Y-m-d H:i:s') . '  ' . str_replace(["\r", "\n"], ' ', $text) . "\n", FILE_APPEND | LOCK_EX);
}

/**
 * Export of the target. format: "sql" the database alone (.sql.gz), "zip" the database and the files with a manifest
 * and checksums, "files" only the chosen paths (select), for the file manager. Nothing of the target is changed: the
 * archive is made in the private folder, brought to the PC by the app, then removed.
 */
function aExport(array $p): array
{
    return dpJob('export', $p, static function (string $id) use ($p): array {
        $format = in_array($p['format'] ?? '', ['sql', 'zip', 'files'], true) ? $p['format'] : 'zip';
        $s = ['format' => $format, 'phase' => 'list', 'exclude' => array_values(array_map('strval', (array)($p['exclude'] ?? []))),
            'select' => [], 'info' => array_intersect_key((array)($p['info'] ?? []), array_flip(['cible', 'project', 'cible_id', 'url', 'environment', 'manager_version'])),
            'zip' => DpZip::state(), 'sums' => 0, 'files' => 0, 'bytes' => 0, 'out' => [], 'out_n' => [], 'failed' => []];
        foreach ((array)($p['select'] ?? []) as $rel) {
            $s['select'][] = dpFsPath((string)$rel)[0];
        }
        if ($format !== 'files' && ($p['db'] ?? true)) {
            $s['dump'] = dpDumpState(dpPdo(), (string)dpDbConfig()['name']);
            $s['phase'] = 'db';
        } elseif ($format === 'sql') {
            throw new RuntimeException('This target has no database.');
        }
        return $s;
    }, static function (array &$s, bool $died): ?array {
        $dir = dpJobDir($s['id']);
        $sql = $dir . '/database.sql' . ($s['format'] === 'sql' ? '.gz' : '');
        if ($s['phase'] === 'db') {
            dpDumpStep(dpPdo(), $sql, $s['dump'], dpUntil());
            $s['step'] = ['phase' => 'db', 'n' => $s['dump']['i'], 'total' => count($s['dump']['tables']), 'bytes' => $s['dump']['len']];
            $s['progress'] = 'database: table ' . min($s['dump']['i'] + 1, count($s['dump']['tables'])) . ' / ' . count($s['dump']['tables']);
            if (!$s['dump']['done']) {
                return null;
            }
            if ($s['format'] === 'sql') {
                dpLog('Export of the database (' . count($s['dump']['tables']) . ' tables, ' . array_sum($s['dump']['rows']) . ' rows)');
                return ['file' => 'database.sql.gz', 'size' => (int)filesize($sql), 'sha256' => hash_file('sha256', $sql)] + dpExportCounts($s);
            }
            $s['phase'] = 'list';
        }
        if ($s['phase'] === 'list') {
            $list = fopen($dir . '/files.lst', 'wb');
            $total = $bytes = 0;
            $s['out'] = $s['out_n'] = [];
            $keep = static fn (string $rel): string => dpExportOut($rel, $s['exclude']);
            $walk = (static function () use ($s, $keep): Generator {
                foreach ($s['select'] === [] ? [''] : $s['select'] as $from) {
                    if ($from !== '' && is_file(DP_ROOT . '/' . $from)) {
                        $why = $keep($from);
                        yield $why === '' ? [$from, 'f', ''] : [$from, 'x', $why];
                    } else {
                        yield from dpWalk($from, $keep);
                    }
                }
            })();
            foreach ($walk as [$rel, $kind, $why]) {
                if ($kind === 'x') {
                    $s['out_n'][$why] = ($s['out_n'][$why] ?? 0) + 1;
                    if ($s['out_n'][$why] <= 200) {
                        $s['out'][] = [$rel, $why];
                    }
                    if ($why !== 'excluded' || !str_ends_with($rel, '/')) {
                        continue;
                    }
                    $kind = 'd';   // the folder of a cache stays, empty: the application expects it
                }
                dpAddLine($list, [$rel, $kind]);
                if ($kind === 'f') {
                    $total++;
                    $bytes += (int)@filesize(DP_ROOT . '/' . $rel);
                }
            }
            fclose($list);
            $free = @disk_free_space($dir);
            if ($free !== false && $free < $bytes * 0.6 + 20971520) {
                throw new RuntimeException('Not enough space on the target to prepare the archive: ' . intdiv((int)$free, 1048576) . ' MB free for ' . intdiv($bytes, 1048576) . ' MB of files.');
            }
            $s += ['total' => $total, 'at' => 0, 'n' => 0];
            $s['total_bytes'] = $bytes;
            $s['phase'] = 'files';
        }
        $prefix = $s['format'] === 'zip' ? 'files/' : '';
        $sums = fopen($dir . '/checksums.txt', 'c+b');
        ftruncate($sums, (int)$s['sums']);
        fseek($sums, (int)$s['sums']);
        $zip = new DpZip($dir . '/export.zip', $s['zip']);
        try {
            if ($s['phase'] === 'files') {
                $end = dpEachLine($dir . '/files.lst', $s, static function (array $x) use (&$s, $zip, $sums, $prefix): void {
                    [$rel, $kind] = $x;
                    if ($kind === 'd') {
                        $zip->addFolder($prefix . $rel);
                        return;
                    }
                    if (dpHoldsPassword(DP_ROOT . '/' . $rel)) {
                        $s['out_n']['sensitive'] = ($s['out_n']['sensitive'] ?? 0) + 1;
                        $s['out'][] = [$rel, 'sensitive'];
                        return;
                    }
                    try {
                        $r = $zip->addFile($prefix . $rel, DP_ROOT . '/' . $rel);
                    } catch (DpUnreadable) {
                        $s['failed'][] = $rel;
                        return;
                    }
                    fwrite($sums, $r['sha256'] . '  ' . $prefix . $rel . "\n");
                    $s['files']++;
                    $s['bytes'] += $r['size'];
                });
                fflush($sums);
                $s['sums'] = ftell($sums);
                $s['step'] = ['phase' => 'files', 'n' => $s['n'], 'total' => $s['total'], 'bytes' => $s['bytes'], 'total_bytes' => $s['total_bytes']];
                $s['progress'] = 'files: ' . $s['files'] . ' / ' . $s['total'];
                if (!$end) {
                    return null;
                }
                $s['phase'] = 'end';
                if (microtime(true) > dpUntil()) {
                    return null;
                }
            }
            if ($s['format'] === 'zip') {
                dpExportEnd($s, $dir, $zip, $sums);
            }
            $zip->close(true);
        } finally {
            $zip->close();
            fclose($sums);
        }
        $f = $dir . '/export.zip';
        dpLog('Export of the ' . ($s['format'] === 'zip' ? 'database and the files' : 'chosen files') . ' (' . $s['files'] . ' files, ' . filesize($f) . ' bytes)');
        return ['file' => 'export.zip', 'size' => (int)filesize($f), 'sha256' => hash_file('sha256', $f)] + dpExportCounts($s);
    });
}

function dpExportCounts(array $s): array
{
    $d = $s['dump'] ?? null;
    return ['format' => $s['format'], 'tables' => $d === null ? null : count($d['tables']), 'rows' => $d === null ? null : array_sum($d['rows']), 'objects' => $d['objects'] ?? null,
        'files' => $s['format'] === 'sql' ? null : $s['files'], 'bytes' => $s['bytes'], 'excluded' => $s['out'], 'excluded_count' => (object)$s['out_n'],
        'failed' => $s['failed'], 'warnings_db' => $d['warnings'] ?? [], 'snapshot' => $d === null || $d['steps'] === 1];
}

/** The last entries of the archive: the database, what describes it, the checksums. Never a password nor a user name. */
function dpExportEnd(array &$s, string $dir, DpZip $zip, $sums): void
{
    $flags = JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT | JSON_INVALID_UTF8_SUBSTITUTE;
    $db = null;
    if (isset($s['dump'])) {
        $r = $zip->addFile('database/database.sql', $dir . '/database.sql');
        fwrite($sums, $r['sha256'] . "  database/database.sql\n");
        $pdo = dpPdo();
        $v = (string)$pdo->query('SELECT VERSION()')->fetchColumn();
        $set = $pdo->query('SELECT DEFAULT_CHARACTER_SET_NAME c, DEFAULT_COLLATION_NAME l FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = DATABASE()')->fetch() ?: [];
        $db = ['engine' => stripos($v, 'mariadb') !== false ? 'MariaDB' : 'MySQL', 'version' => $v, 'name' => $s['dump']['db'],
            'charset' => $set['c'] ?? '', 'collation' => $set['l'] ?? ''];
        $info = json_encode($db + ['tables' => array_map(static fn ($t, $n): array => ['name' => (string)$t, 'rows' => $n], array_keys($s['dump']['rows']), $s['dump']['rows']),
            'objects' => $s['dump']['objects'], 'size' => $r['size'], 'single_snapshot' => $s['dump']['steps'] === 1, 'not_exported' => $s['dump']['warnings']], $flags);
        $zip->addText('database/database_info.json', $info);
        fwrite($sums, hash('sha256', $info) . "  database/database_info.json\n");
    }
    $m = dpLastManifest();
    $manifest = [
        'format' => 'cible-backup', 'format_version' => 1,
        'cible' => ['id' => (string)($s['info']['cible_id'] ?? ''), 'name' => (string)($s['info']['cible'] ?? ''), 'project' => (string)($s['info']['project'] ?? '')],
        'source' => ['environment' => (string)($s['info']['environment'] ?? ''), 'url' => (string)($s['info']['url'] ?? ''), 'php' => PHP_VERSION, 'os' => PHP_OS_FAMILY],
        'exported_at' => date('c'), 'app_version' => $m === null ? null : (string)($m['label'] ?? ''), 'manager_version' => (string)($s['info']['manager_version'] ?? ''), 'agent_version' => AGENT_VERSION,
        'database' => $db === null ? null : $db + ['tables' => count($s['dump']['tables']), 'rows' => array_sum($s['dump']['rows'])],
        'files' => ['count' => $s['files'], 'bytes' => $s['bytes']],
        'excluded' => ['count' => (object)$s['out_n'], 'paths' => array_map(static fn (array $x): array => ['path' => $x[0], 'reason' => $x[1]], $s['out'])],
        'unreadable' => $s['failed'],
        'archive_size' => 1000000000000000,   // replaced below by the real size, padded to the same length
    ];
    $text = (string)json_encode($manifest, $flags);
    fflush($sums);
    $size = $zip->finalSize(['manifest.json' => strlen($text), 'checksums.txt' => ftell($sums) + 64 + strlen("  manifest.json\n")]);
    $text = str_replace('1000000000000000', str_pad((string)$size, 16, ' ', STR_PAD_LEFT), $text);
    $zip->addText('manifest.json', $text);
    fwrite($sums, hash('sha256', $text) . "  manifest.json\n");
    fflush($sums);
    $zip->addText('checksums.txt', (string)file_get_contents($dir . '/checksums.txt'));
}

/**
 * Backup kept on the target (its private folder): the database (db-….sql.gz) and the files a release may touch
 * (files-….zip); all: every file, for a clone. The 6 latest of each kind are kept.
 */
function aBackup(array $p): array
{
    return dpJob('backup', $p, static function (string $id) use ($p): array {
        $s = ['phase' => 'files', 'files' => (bool)($p['files'] ?? true), 'all' => (bool)($p['all'] ?? false), 'made' => [], 'zip' => DpZip::state(), 'at' => 0, 'n' => 0,
            'keep' => (array)($p['keep'] ?? (dpLastManifest()['keep'] ?? [])), 'name' => date('Ymd-His') . '-' . bin2hex(random_bytes(8))];
        if ($p['db'] ?? true) {
            $s['dump'] = dpDumpState(dpPdo(), (string)dpDbConfig()['name']);
            $s['phase'] = 'db';
        }
        return $s;
    }, static function (array &$s, bool $died): ?array {
        $to = dpPrivate('backups');
        if ($s['phase'] === 'db') {
            $f = 'db-' . $s['name'] . '.sql.gz';
            dpDumpStep(dpPdo(), $to . '/' . $f, $s['dump'], dpUntil());
            $s['progress'] = 'database: table ' . min($s['dump']['i'] + 1, count($s['dump']['tables'])) . ' / ' . count($s['dump']['tables']);
            $s['step'] = ['phase' => 'db', 'n' => $s['dump']['i'], 'total' => count($s['dump']['tables'])];
            if (!$s['dump']['done']) {
                return null;
            }
            $s['made'] = [$f];
            $s['phase'] = 'files';
        }
        if ($s['files']) {
            $f = 'files-' . $s['name'] . '.zip';
            $list = dpJobDir($s['id']) . '/files.lst';
            if (!isset($s['total'])) {
                $h = fopen($list, 'wb');
                $s['total'] = 0;
                // kept files are never touched by a release: not backed up — but in a clone
                foreach (dpWalk('', static fn (string $rel): string => dpKept($rel, $s['all'] ? [] : $s['keep']) ? 'kept' : '') as [$rel, $kind]) {
                    if ($kind === 'f') {
                        dpAddLine($h, [$rel]);
                        $s['total']++;
                    }
                }
                fclose($h);
            }
            $zip = new DpZip($to . '/' . $f, $s['zip']);
            $end = dpEachLine($list, $s, static function (array $x) use (&$s, $zip): void {
                try {
                    $zip->addFile($x[0], DP_ROOT . '/' . $x[0]);
                } catch (DpUnreadable) {
                    $s['failed'][] = $x[0];
                }
            });
            $zip->close($end);
            $s['progress'] = 'files: ' . $s['n'] . ' / ' . $s['total'];
            $s['step'] = ['phase' => 'files', 'n' => $s['n'], 'total' => $s['total']];
            if (!$end) {
                return null;
            }
            $s['made'][] = $f;
        }
        dpPruneBackups();
        dpLog('Backup kept on the target: ' . implode(', ', $s['made']));
        return ['files' => $s['made'], 'sizes' => array_map(static fn (string $n): int => (int)@filesize($to . '/' . $n), $s['made']), 'failed' => $s['failed'] ?? []];
    });
}

function dpPruneBackups(): void
{
    foreach (['db-*.sql.gz', 'files-*.zip'] as $g) {
        $all = glob(dpPrivate('backups') . '/' . $g) ?: [];
        rsort($all);
        foreach (array_slice($all, 6) as $old) {
            @unlink($old);
        }
    }
}

/** Loads a .sql / .sql.gz from packages/ or backups/ into the whole database. replace: everything in it is dropped first. */
function aImportDb(array $p): array
{
    return dpJob('import_db', $p, static function (string $id) use ($p): array {
        $folder = ($p['folder'] ?? 'packages') === 'backups' ? 'backups' : 'packages';
        $src = dpPrivate($folder) . '/' . dpSafeName($p['file'] ?? '');
        if (!is_file($src)) {
            throw new RuntimeException('File not found on the target: ' . ($p['file'] ?? ''));
        }
        $tables = dpTables(dpPdo());
        if ($tables !== [] && !($p['replace'] ?? false)) {
            throw new RuntimeException('The target database is not empty (' . count($tables) . ' tables).');
        }
        dpPlainSql($src, dpJobDir($id) . '/import.sql');   // read whole before anything is dropped
        return ['load' => null, 'tries' => 0];
    }, static function (array &$s, bool $died): ?array {
        $f = dpJobDir($s['id']) . '/import.sql';
        dpReload(dpPdo(), $f, $s, $died, static fn () => dpDropAll(dpPdo()));
        $s['progress'] = $s['load']['progress'] . ' %';
        $s['step'] = ['phase' => 'load', 'n' => $s['load']['progress'], 'total' => 100];
        if (!$s['load']['done']) {
            return null;
        }
        @unlink($f);
        return ['statements' => $s['load']['statements'], 'tables' => count(dpTables(dpPdo())), 'skipped' => $s['load']['skipped']];
    });
}

/** One step of a load; from the beginning again ($drop, then the file) when a step before it never ended. */
function dpReload(PDO $pdo, string $file, array &$s, bool $died, callable $drop): void
{
    if ($s['load'] === null || $died) {
        if (++$s['tries'] > 3) {
            throw new RuntimeException('The load was stopped by the server three times.');
        }
        $s['load'] = dpLoadState($file);
        $drop();
    }
    dpLoadStep($pdo, $file, $s['load'], dpUntil());
}

// =====================================================================================================================
//  Restoration: the archive is checked whole and compared with the target (restore_check, nothing changed), then, once
//  confirmed in the app, applied (restore_run): recovery point, database, files, checks. Any error puts the recovery
//  point back. Nothing imported is ever executed.
// =====================================================================================================================

/** Why the name of an entry is refused ('' = accepted). */
function dpBadEntry(string $n): string
{
    if (dpSafePath($n) === null || str_contains($n, '\\') || str_contains($n, '//') || preg_match('#(^|/)\.(/|$)#', $n) === 1) {
        return 'path';
    }
    if (preg_match('/[\x00-\x1F\x7F]/', $n) === 1 || strlen($n) > 1000 || !mb_check_encoding($n, 'UTF-8')) {
        return 'name';
    }
    // Windows: "file.php:stream", reserved names, a final dot or space (another name for the same file)
    if (PHP_OS_FAMILY === 'Windows' && preg_match('#[:*?"<>|]|[. ](/|$)|(^|/)(con|prn|aux|nul|com\d|lpt\d)(\.[^/]*)?(/|$)#i', $n) === 1) {
        return 'name';
    }
    return '';
}

/**
 * What a statement of an imported file does: [kind, object, on]. Only what an export writes is accepted: anything that
 * reads or changes something else (other databases, accounts, files of the server, existing rows) is refused.
 */
function dpClassify(string $q, string $db): array
{
    if (dpLoadSkip($q)) {
        return ['skip', '', ''];
    }
    $h = substr($q, 0, 30000);
    $h = (string)preg_replace(['~/\*(?!!).*?\*/~s', '~/\*!\d*~', '~\*/~'], ' ', $h);
    $h = trim((string)preg_replace('/\s+/', ' ', dpNoDefiner($h)));
    $one = '(?:`(?:[^`]|``)+`|[\w$]+)';
    $obj = '(' . $one . ')(?: ?\. ?(' . $one . '))?';
    $name = static function (array $m, int $i) use ($db): string {
        $clean = static fn (string $x): string => str_replace('``', '`', trim($x, '`'));
        if (($m[$i + 1] ?? '') !== '') {
            if (strcasecmp($clean($m[$i]), $db) !== 0) {
                throw new DpRefused('other_database');
            }
            return $clean($m[$i + 1]);
        }
        return $clean($m[$i]);
    };
    return match (true) {
        preg_match('/^(?:INSERT|REPLACE)(?: (?:LOW_PRIORITY|DELAYED|HIGH_PRIORITY|IGNORE))* INTO ' . $obj . ' ?(?:\([^)]*\) ?)?(?:VALUES?\b|SET\b)/iu', $h, $m) === 1
            || preg_match('/^(?:INSERT|REPLACE)(?: (?:LOW_PRIORITY|DELAYED|HIGH_PRIORITY|IGNORE))* INTO ' . $obj . ' ?(?:\([^)]*\) ?)?(?:VALUES?\b|SET\b)/i', $h, $m) === 1 => ['rows', $name($m, 1), ''],
        preg_match('/^SET\b/i', $h) === 1 => ['set', '', ''],
        preg_match('/^CREATE (?:OR REPLACE )?TABLE (?:IF NOT EXISTS )?' . $obj . ' ?(LIKE|AS|SELECT)?/i', $h, $m) === 1 && ($m[3] ?? '') === ''
            && preg_match('/\)[^()\'"`]*\bSELECT\b[^()\'"`]*$/i', substr($h, -400)) !== 1 => ['table', $name($m, 1), ''],
        preg_match('/^CREATE (?:OR REPLACE )?(?:ALGORITHM ?= ?\w+ )?(?:SQL SECURITY \w+ )?VIEW (?:IF NOT EXISTS )?' . $obj . '/i', $h, $m) === 1 => ['view', $name($m, 1), ''],
        preg_match('/^CREATE (?:OR REPLACE )?TRIGGER (?:IF NOT EXISTS )?' . $obj . ' (?:BEFORE|AFTER) \w+ ON ' . $obj . '/i', $h, $m) === 1 => ['trigger', $name($m, 1), $name($m, 3)],
        preg_match('/^CREATE (?:OR REPLACE )?(?:AGGREGATE )?(PROCEDURE|FUNCTION|EVENT) (?:IF NOT EXISTS )?' . $obj . '/i', $h, $m) === 1 && preg_match('/\bSONAME\b/i', $h) !== 1
            => [strtolower($m[1]), $name($m, 2), ''],
        preg_match('/^DROP (TABLE|VIEW|TRIGGER|PROCEDURE|FUNCTION|EVENT) (?:IF EXISTS )?' . $obj . ' ?$/i', $h, $m) === 1 => ['drop', $name($m, 2), strtolower($m[1])],
        preg_match('/^ALTER TABLE (?:ONLY )?' . $obj . ' (?!RENAME|EXCHANGE|DISCARD|IMPORT|DROP)/i', $h, $m) === 1 => ['alter', $name($m, 1), ''],
        preg_match('/^CREATE (?:UNIQUE |FULLTEXT |SPATIAL )?INDEX (?:IF NOT EXISTS )?' . $one . ' (?:USING \w+ )?ON ' . $obj . '/i', $h, $m) === 1 => ['alter', $name($m, 1), ''],
        default => throw new DpRefused(preg_match('/^(?:INSERT|REPLACE)/i', $h) === 1 ? 'insert_select' : 'statement'),
    };
}

/** A statement a restoration does not run (code in the message). */
final class DpRefused extends RuntimeException
{
}

/** Reads the whole .sql without running anything: its tables, views…, and what is refused. */
function dpScanStep(string $file, array &$s, string $db, float $until): void
{
    $r = new SqlReader($file, (int)$s['offset'], (string)$s['delim']);
    do {
        $q = $r->next();
        if ($q === null) {
            $s['done'] = true;
            break;
        }
        $s['longest'] = max($s['longest'], strlen($q));
        try {
            [$kind, $name, $on] = dpClassify($q, $db);
            if ($kind === 'table') {
                $s['tables'][$name] = dpNoDefiner(trim((string)preg_replace('~^/\*!\d*|\*/$~', '', $q)));
                preg_match_all('/\bCOLLATE\s*=?\s*(\w+)/i', $q, $m);
                foreach ($m[1] as $c) {
                    $s['collations'][strtolower($c)] = true;
                }
            } elseif (in_array($kind, ['view', 'trigger', 'procedure', 'function', 'event'], true)) {
                $s['objects'][$kind][$name] = true;
                if ($kind === 'trigger') {
                    $s['needs'][$on] = true;
                }
            } elseif ($kind === 'drop') {
                $s['drops'][$on . ' ' . $name] = [$on, $name];
            } elseif ($kind === 'rows' || $kind === 'alter') {
                $s['needs'][$name] = true;
                if ($kind === 'alter') {
                    $s['altered'][$name] = true;
                } else {
                    $s['with_rows'][$name] = true;
                }
            }
        } catch (DpRefused $e) {
            $s['refused_count']++;
            if (count($s['refused']) < 20) {
                $s['refused'][] = [$e->getMessage(), mb_substr(preg_replace('/\s+/', ' ', mb_scrub(substr($q, 0, 600))) ?? '', 0, 160)];
            }
        }
        $s['offset'] = $r->position();
        $s['delim'] = $r->delimiter();
    } while (microtime(true) < $until);
}

/** The entries of an exported ZIP and what is wrong with it: [entries, manifest, info of the database, problems]. */
function dpOpenBackup(string $file): array
{
    $bad = [];
    $add = static function (string $code, string $item = '') use (&$bad): void {
        $bad[$code] ??= ['code' => $code, 'items' => [], 'count' => 0];
        $bad[$code]['count']++;
        if ($item !== '' && count($bad[$code]['items']) < 50) {
            $bad[$code]['items'][] = $item;
        }
    };
    $zip = new ZipArchive();
    $r = $zip->open($file, ZipArchive::CHECKCONS);
    if ($r !== true && $zip->open($file) !== true) {
        $add('unreadable');
        return [null, [], null, null, $bad];
    }
    if ($zip->numFiles > 500000) {
        $add('too_many');
        return [$zip, [], null, null, $bad];
    }
    $entries = [];
    $seen = [];
    $total = 0;
    for ($i = 0; $i < $zip->numFiles; $i++) {
        $st = $zip->statIndex($i);
        $n = (string)($st['name'] ?? '');
        $why = dpBadEntry($n);
        if ($why !== '') {
            $add('unsafe_' . $why, mb_scrub(mb_substr(mb_scrub($n), 0, 200)));
            continue;
        }
        $os = $attr = 0;
        if ($zip->getExternalAttributesIndex($i, $os, $attr) && $os === ZipArchive::OPSYS_UNIX && (($attr >> 16) & 0xF000) === 0xA000) {
            $add('link', $n);
            continue;
        }
        if (($st['encryption_method'] ?? 0) !== 0) {
            $add('encrypted', $n);
            continue;
        }
        $k = PHP_OS_FAMILY === 'Windows' ? mb_strtolower($n) : $n;
        if (isset($seen[$k])) {
            $add('duplicate', $n);
            continue;
        }
        $seen[$k] = true;
        // a tiny entry that opens into gigabytes
        if ($st['size'] > 104857600 && $st['size'] > 900 * max(1, $st['comp_size'])) {
            $add('bomb', $n);
        }
        $total += (int)$st['size'];
        $entries[$n] = (int)$st['size'];
    }
    $free = @disk_free_space(dpPrivate());
    if ($free !== false && $total * 1.1 + 20971520 > $free) {
        $add('disk', intdiv($total, 1048576) . ' MB / ' . intdiv((int)$free, 1048576) . ' MB');
    }
    $json = static function (string $n) use ($zip, $entries): ?array {
        $j = isset($entries[$n]) && $entries[$n] < 33554432 ? json_decode((string)$zip->getFromName($n), true) : null;
        return is_array($j) ? $j : null;
    };
    $m = $json('manifest.json');
    if ($m === null || ($m['format'] ?? '') !== 'cible-backup') {
        $add('no_manifest');
        return [$zip, $entries, null, null, $bad];
    }
    if ((int)($m['format_version'] ?? 0) !== 1) {
        $add('version', (string)($m['format_version'] ?? '?'));
    }
    if (isset($m['archive_size']) && (int)$m['archive_size'] !== (int)filesize($file)) {
        $add('size', $m['archive_size'] . ' / ' . filesize($file));
    }
    $info = null;
    if (($m['database'] ?? null) !== null) {
        $info = $json('database/database_info.json');
        if (!isset($entries['database/database.sql']) || $info === null) {
            $add('missing', isset($entries['database/database.sql']) ? 'database/database_info.json' : 'database/database.sql');
        }
    }
    if (!isset($entries['checksums.txt'])) {
        $add('missing', 'checksums.txt');
        return [$zip, $entries, $m, $info, $bad];
    }
    $sums = [];
    foreach (preg_split('/\r?\n/', (string)$zip->getFromName('checksums.txt')) ?: [] as $l) {
        if (preg_match('/^([0-9a-f]{64}) [ *](.+)$/', $l, $x) === 1) {
            $sums[$x[2]] = $x[1];
        }
    }
    foreach ($sums as $n => $_) {
        if (!isset($entries[$n])) {
            $add('missing', (string)$n);
        }
    }
    foreach ($entries as $n => $size) {
        $n = (string)$n;
        $known = in_array($n, ['manifest.json', 'checksums.txt', 'database/database.sql', 'database/database_info.json'], true) || str_starts_with($n, 'files/');
        if (!$known || (!str_ends_with($n, '/') && $n !== 'checksums.txt' && !isset($sums[$n]))) {
            $add('unexpected', $n);
        }
    }
    return [$zip, $entries, $m, $info, $bad, $sums];
}

/** Reads an entry to the end, never more than its announced size: its SHA-256. $to: also written there. */
function dpReadEntry(ZipArchive $zip, string $name, int $size, $to = null): string
{
    $in = $zip->getStream($name);
    if ($in === false) {
        throw new RuntimeException('Unreadable entry: ' . $name);
    }
    $h = hash_init('sha256');
    $n = 0;
    try {
        while (!feof($in)) {
            $b = @fread($in, 1048576);
            if ($b === false || ($n += strlen($b)) > $size) {
                break;
            }
            hash_update($h, $b);
            if ($to !== null && fwrite($to, $b) !== strlen($b)) {
                throw new RuntimeException('Cannot write on the target: is the disk full?');
            }
        }
    } finally {
        fclose($in);
    }
    return $n === $size ? hash_final($h) : '';
}

/** The place of a file under the project folder; null when a link on the way leads elsewhere, or a file is where a folder is expected. */
function dpPlaceOf(string $rel): ?string
{
    $root = str_replace('\\', '/', (string)realpath(DP_ROOT));
    $d = DP_ROOT . '/' . $rel;
    if (is_dir($d) || realpath($d) !== false && dpIsLink($d) || is_link($d)) {
        return null;
    }
    while (($up = dirname($d)) !== $d) {
        $d = $up;
        if (($real = realpath($d)) !== false || is_link($d)) {   // realpath: the only one that always sees a junction
            $real = str_replace('\\', '/', (string)$real);
            return !is_file($d) && ($real === $root || str_starts_with($real, rtrim($root, '/') . '/')) ? DP_ROOT . '/' . $rel : null;
        }
    }
    return null;
}

/**
 * Checks a backup and compares it with the target; changes nothing. file: an uploaded .zip or .sql(.gz) in packages/,
 * or (folder: backups) a db-….sql.gz and/or files (files-….zip) kept on the target.
 */
function aRestoreCheck(array $p): array
{
    return dpJob('restore_check', $p, static function (string $id) use ($p): array {
        $folder = ($p['folder'] ?? 'packages') === 'backups' ? 'backups' : 'packages';
        $s = ['folder' => $folder, 'db_file' => '', 'zip_file' => '', 'own' => false, 'phase' => 'open', 'at' => 0, 'n' => 0, 'count' => ['new' => 0, 'same' => 0, 'different' => 0, 'protected' => 0, 'blocked' => 0],
            'list' => [], 'problems' => [], 'warnings' => [], 'scan' => null];
        foreach (['file', 'files'] as $k) {
            $n = (string)($p[$k] ?? '');
            if ($n === '') {
                continue;
            }
            $f = dpPrivate($folder) . '/' . dpSafeName($n);
            if (!is_file($f)) {
                throw new RuntimeException('File not found on the target: ' . $n);
            }
            if (preg_match('/\.sql(\.gz)?$/i', $n) === 1) {
                $s['db_file'] = $n;
            } elseif (preg_match('/\.zip$/i', $n) === 1) {
                $s['zip_file'] = $n;
                $s['own'] = $folder === 'packages';   // exported by the app: manifest and checksums expected
            } else {
                throw new RuntimeException('Neither a .sql nor a .zip: ' . $n);
            }
        }
        if ($s['db_file'] . $s['zip_file'] === '') {
            throw new RuntimeException('No backup chosen.');
        }
        return $s;
    }, static function (array &$s, bool $died): ?array {
        $dir = dpJobDir($s['id']);
        if ($s['phase'] === 'open') {
            $list = fopen($dir . '/entries.lst', 'wb');
            $total = 0;
            if ($s['zip_file'] !== '' && $s['own']) {
                $open = dpOpenBackup(dpPrivate($s['folder']) . '/' . $s['zip_file']);
                [, $entries, $s['manifest'], $s['info'], $bad] = $open;
                $s['problems'] = array_values($bad);
                if ($bad === []) {
                    foreach ($entries as $n => $size) {
                        $n = (string)$n;
                        if ($n !== 'checksums.txt') {
                            dpAddLine($list, [$n, $size, str_ends_with($n, '/') ? '' : ($open[5][$n] ?? '')]);
                            $total++;
                        }
                    }
                }
            } elseif ($s['zip_file'] !== '') {   // a files backup of this target, made by its agent
                $zip = new ZipArchive();
                if ($zip->open(dpPrivate($s['folder']) . '/' . $s['zip_file']) !== true) {
                    throw new RuntimeException('Unreadable files backup: ' . $s['zip_file']);
                }
                for ($i = 0; $i < $zip->numFiles; $i++) {
                    $st = $zip->statIndex($i);
                    if (dpBadEntry((string)$st['name']) === '' && !str_ends_with((string)$st['name'], '/')) {
                        dpAddLine($list, [(string)$st['name'], (int)$st['size'], '']);
                        $total++;
                    }
                }
            }
            fclose($list);
            $s['total'] = $total;
            file_put_contents($dir . '/plan.lst', '');
            $s['plan'] = 0;
            $s['phase'] = $s['problems'] === [] ? 'verify' : 'end';
        }
        if ($s['phase'] === 'verify') {
            $plan = fopen($dir . '/plan.lst', 'c+b');
            ftruncate($plan, (int)$s['plan']);
            fseek($plan, (int)$s['plan']);
            $zip = new ZipArchive();
            if ($s['zip_file'] !== '' && $zip->open(dpPrivate($s['folder']) . '/' . $s['zip_file']) !== true) {
                throw new RuntimeException('Unreadable archive.');
            }
            $damaged = [];
            $end = dpEachLine($dir . '/entries.lst', $s, static function (array $x) use (&$s, $zip, $dir, $plan, &$damaged): void {
                dpCheckEntry($zip, $x, $s, $dir, $plan, $damaged);
            });
            if ($damaged !== []) {
                $s['damaged'] = array_merge($s['damaged'] ?? [], $damaged);
            }
            fflush($plan);
            $s['plan'] = ftell($plan);
            fclose($plan);
            $s['progress'] = 'check: ' . $s['n'] . ' / ' . $s['total'];
            $s['step'] = ['phase' => 'verify', 'n' => $s['n'], 'total' => $s['total']];
            if (!$end) {
                return null;
            }
            if (($s['damaged'] ?? []) !== []) {
                $s['problems'][] = ['code' => 'damaged', 'items' => array_slice($s['damaged'], 0, 50), 'count' => count($s['damaged'])];
            }
            if ($s['db_file'] !== '') {
                dpPlainSql(dpPrivate($s['folder']) . '/' . $s['db_file'], $dir . '/database.sql');
            }
            $s['phase'] = $s['problems'] === [] && is_file($dir . '/database.sql') ? 'scan' : 'end';
        }
        if ($s['phase'] === 'scan') {
            $f = $dir . '/database.sql';
            $s['scan'] ??= ['offset' => 0, 'delim' => ';', 'size' => (int)filesize($f), 'longest' => 0, 'tables' => [], 'objects' => [], 'collations' => [], 'needs' => [], 'drops' => [], 'altered' => [],
                'with_rows' => [], 'refused' => [], 'refused_count' => 0, 'done' => false];
            dpScanStep($f, $s['scan'], (string)dpDbConfig()['name'], dpUntil());
            $s['step'] = ['phase' => 'scan', 'n' => (int)round(100 * $s['scan']['offset'] / max(1, $s['scan']['size'])), 'total' => 100];
            $s['progress'] = 'SQL: ' . $s['step']['n'] . ' %';
            if (!$s['scan']['done']) {
                return null;
            }
            $s['db'] = dpCompareBackup($s);
        }
        $s['phase'] = 'end';
        $m = $s['manifest'] ?? null;
        if ($s['count']['blocked'] > 0) {
            $s['problems'][] = ['code' => 'blocked', 'items' => array_column(array_filter($s['list'], static fn (array $x): bool => $x[1] === 'blocked'), 0), 'count' => $s['count']['blocked']];
        }
        return ['valid' => $s['problems'] === [], 'problems' => $s['problems'], 'warnings' => $s['warnings'],
            'manifest' => $m === null ? null : array_diff_key($m, ['excluded' => 1]) + ['excluded_count' => $m['excluded']['count'] ?? null, 'excluded' => array_slice((array)($m['excluded']['paths'] ?? []), 0, 300)],
            'has_db' => $s['scan'] !== null, 'has_files' => $s['zip_file'] !== '', 'db' => $s['db'] ?? null,
            'files' => ['count' => $s['count'], 'list' => $s['list']], 'root' => DP_ROOT];
    });
}

/** One entry of the archive: its checksum, and the file of the target it would write. */
function dpCheckEntry(ZipArchive $zip, array $x, array &$s, string $dir, $plan, array &$damaged): void
{
    [$n, $size, $sum] = $x;
    if (str_ends_with($n, '/')) {
        return;
    }
    $to = null;
    if ($n === 'database/database.sql') {
        $to = fopen($dir . '/database.sql', 'wb');
    }
    $sha = dpReadEntry($zip, $n, (int)$size, $to);
    if ($to !== null) {
        fclose($to);
    }
    if ($sha === '' || ($s['own'] && !hash_equals($sum, $sha))) {
        $damaged[] = $n;
        return;
    }
    if ($s['own'] && !str_starts_with($n, 'files/')) {
        return;
    }
    $rel = $s['own'] ? substr($n, 6) : $n;
    $now = null;
    if (dpKept($rel, []) || dpSensitive($rel)) {
        $state = 'protected';
    } elseif (($f = dpPlaceOf($rel)) === null) {
        $state = 'blocked';
    } elseif (!is_file($f)) {
        $state = 'new';
    } else {
        $now = [(int)filesize($f), (int)filemtime($f)];
        $state = $now[0] === (int)$size && hash_file('sha256', $f) === $sha ? 'same' : 'different';
        if ($state === 'different' && dpHoldsPassword($f)) {
            $state = 'protected';
        }
    }
    $s['count'][$state]++;
    if ($state !== 'same') {
        $k = $state . '_listed';
        $s[$k] = ($s[$k] ?? 0) + 1;
        if ($s[$k] <= 500) {
            $s['list'][] = [$rel, $state, (int)$size, $now[0] ?? null, $now === null ? null : date('Y-m-d H:i:s', $now[1])];
        }
    }
    dpAddLine($plan, [$rel, $n, $sha, (int)$size, $state]);
}

/** The database of a backup against the one of the target: tables made, replaced, untouched; structures; compatibility. */
function dpCompareBackup(array &$s): array
{
    $c = $s['scan'];
    $pdo = dpPdo();
    $problem = static function (string $code, array $items) use (&$s): void {
        if ($items !== []) {
            $s['problems'][] = ['code' => $code, 'items' => array_slice(array_values($items), 0, 50), 'count' => count($items)];
        }
    };
    if ($c['refused_count'] > 0) {
        $s['problems'][] = ['code' => 'sql_refused', 'items' => array_map(static fn (array $x): string => $x[1], $c['refused']), 'count' => $c['refused_count']];
    }
    $here = array_map('strval', array_keys($c['tables']));
    $views = array_map('strval', array_keys($c['objects']['view'] ?? []));
    if ($here === [] && $c['refused_count'] === 0) {
        $problem('no_table', ['CREATE TABLE']);
    }
    $problem('rows_without_table', array_diff(array_map('strval', array_keys($c['needs'])), $here, $views));
    $drops = [];
    foreach ($c['drops'] as [$kind, $n]) {
        if (!in_array($n, [...$here, ...$views], true) && !isset($c['objects'][$kind][$n])) {
            $drops[] = $kind . ' ' . $n;
        }
    }
    $problem('drops_other', $drops);
    $known = array_map('strtolower', array_map('strval', $pdo->query('SELECT COLLATION_NAME FROM information_schema.COLLATIONS')->fetchAll(PDO::FETCH_COLUMN)));
    $problem('collation', array_diff(array_keys($c['collations']), $known));
    $packet = (int)$pdo->query('SELECT @@max_allowed_packet')->fetchColumn();
    if ($c['longest'] + 1024 > $packet) {
        $problem('packet', [intdiv($c['longest'], 1048576) . ' MB / ' . intdiv($packet, 1048576) . ' MB']);
    }
    $v = (string)$pdo->query('SELECT VERSION()')->fetchColumn();
    $engine = stripos($v, 'mariadb') !== false ? 'MariaDB' : 'MySQL';
    $from = $s['manifest']['database'] ?? null;
    if ($from !== null && (($from['engine'] ?? '') !== $engine || (int)($from['version'] ?? 0) > (int)$v)) {
        $s['warnings'][] = ['code' => 'engine', 'items' => [$from['engine'] . ' ' . $from['version'], $engine . ' ' . $v]];
    }
    $counts = [];
    foreach ($s['info']['tables'] ?? [] as $t) {
        $counts[(string)$t['name']] = (int)$t['rows'];
    }
    $target = dpTables($pdo);
    $lower = array_combine(array_map('strtolower', $target), $target);
    $tables = $case = [];
    foreach ($here as $t) {
        $row = ['name' => $t, 'state' => in_array($t, $target, true) ? 'replace' : 'new', 'rows_backup' => $counts[$t] ?? (isset($c['with_rows'][$t]) ? null : 0), 'rows_now' => null, 'changes' => []];
        if ($row['state'] === 'new' && isset($lower[strtolower($t)])) {
            $case[] = $t . ' / ' . $lower[strtolower($t)];
        }
        if ($row['state'] === 'replace') {
            $row['rows_now'] = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn();
            $row['changes'] = dpTableDiff((string)$c['tables'][$t], (string)$pdo->query('SHOW CREATE TABLE ' . dpQ($t))->fetch(PDO::FETCH_NUM)[1], isset($c['altered'][$t]));
        }
        $tables[] = $row;
    }
    $problem('letter_case', $case);
    $only = [];
    foreach (array_diff($target, $here) as $t) {
        $only[] = ['name' => $t, 'rows' => (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn()];
    }
    $others = [];
    foreach (dpObjectNames($pdo) as $kind => $names) {
        foreach (array_diff($names, array_map('strval', array_keys($c['objects'][strtolower($kind)] ?? []))) as $n) {
            $others[] = strtolower($kind) . ' ' . $n;
        }
    }
    return ['tables' => $tables, 'only_target' => $only, 'only_target_objects' => $others, 'objects' => array_map('count', $c['objects']), 'version' => $v, 'name' => (string)dpDbConfig()['name'],
        'size' => $c['size']];
}

/** What differs between the table of the backup and the target's: columns, and indexes unless the file adds them later. */
function dpTableDiff(string $backup, string $target, bool $altered): array
{
    $a = dpDdlParts($backup);
    $b = dpDdlParts($target);
    $out = [];
    foreach ($altered ? ['columns'] : ['columns', 'keys'] as $k) {
        $what = $k === 'columns' ? 'column' : 'index';
        foreach ($a[$k] as $n => $d) {
            if (!isset($b[$k][$n])) {
                $out[] = ['what' => $what, 'name' => (string)$n, 'state' => 'only_backup', 'backup' => $d];
            } elseif (dpColumnNorm($d) !== dpColumnNorm($b[$k][$n])) {
                $out[] = ['what' => $what, 'name' => (string)$n, 'state' => 'different', 'backup' => $d, 'target' => $b[$k][$n]];
            }
        }
        foreach (array_diff_key($b[$k], $a[$k]) as $n => $d) {
            $out[] = ['what' => $what, 'name' => (string)$n, 'state' => 'only_target', 'target' => $d];
        }
    }
    return $out;
}

/** The work of a check, as restore_run needs it (its state, without its answer). */
function dpCheckedBackup(string $id): array
{
    $c = dpJobLoad($id);
    if ($c === null || $c['kind'] !== 'restore_check' || empty($c['result']['valid'])) {
        throw new RuntimeException('This backup was not checked, or was refused: check it again.');
    }
    if ($c['started'] < time() - 86400) {
        throw new RuntimeException('This check is more than a day old: check the backup again.');
    }
    return $c;
}

/**
 * Applies a checked backup. check: the job of restore_check; db, files: what is restored; conflicts: "overwrite" the
 * different files, or "skip" them; drop_extra: also remove the tables that are not in the backup; confirmed: true.
 * The job is always "<check>-run": asked twice, it runs once.
 */
function aRestoreRun(array $p): array
{
    if (!isset($p['state']['id'])) {
        $p['job'] = dpSafeName($p['check'] ?? '') . '-run';
    }
    return dpJob('restore_run', $p, static function (string $id) use ($p): array {
        if (($p['confirmed'] ?? false) !== true) {
            throw new RuntimeException('The restoration was not confirmed.');
        }
        $c = dpCheckedBackup((string)$p['check']);
        $s = ['check' => $c['id'], 'db' => (bool)($p['db'] ?? false) && $c['result']['has_db'], 'files' => (bool)($p['files'] ?? false) && $c['result']['has_files'],
            'conflicts' => ($p['conflicts'] ?? '') === 'overwrite' ? 'overwrite' : 'skip', 'drop_extra' => (bool)($p['drop_extra'] ?? false), 'own' => $c['own'],
            'zip_file' => $c['zip_file'], 'folder' => $c['folder'], 'recovery' => ['db' => '', 'files' => ''], 'phase' => 'save', 'touched_db' => false, 'touched_files' => false,
            'load' => null, 'tries' => 0, 'at' => 0, 'n' => 0, 'total' => array_sum($c['count']), 'zip' => DpZip::state(), 'made' => 0,
            'done_db' => null, 'done_files' => ['written' => 0, 'created' => 0, 'kept' => 0, 'same' => 0, 'protected' => 0]];
        if (!$s['db'] && !$s['files']) {
            throw new RuntimeException('Nothing to restore in this backup.');
        }
        $name = date('Ymd-His') . '-' . bin2hex(random_bytes(8));
        if ($s['db']) {
            $s['recovery']['db'] = 'db-' . $name . '.sql.gz';
            $s['dump'] = dpDumpState(dpPdo(), (string)dpDbConfig()['name']);
        }
        if ($s['files']) {
            $s['recovery']['files'] = 'files-' . $name . '.zip';
        }
        dpLog('Restoration started: ' . ($s['db'] ? 'database ' : '') . ($s['files'] ? 'files ' : '') . 'from ' . trim($c['db_file'] . ' ' . $c['zip_file']));
        return $s;
    }, static function (array &$s, bool $died): ?array {
        if (!str_starts_with($s['phase'], 'undo')) {
            try {
                $r = dpRestoreStep($s, $died);
            } catch (\Throwable $e) {
                $s['failure'] = ['message' => $e->getMessage(), 'phase' => $s['phase']];
                dpLog('Restoration stopped (' . $s['phase'] . '): ' . $e->getMessage());
                if (!$s['touched_db'] && !$s['touched_files']) {
                    return ['restored' => false, 'untouched' => true, 'failure' => $s['failure'], 'recovery' => $s['recovery']];
                }
                dpStartUndo($s);
                return null;
            }
            return $r;
        }
        try {
            return dpUndoStep($s, $died);
        } catch (\Throwable $e) {
            dpLog('Recovery point NOT put back: ' . $e->getMessage());
            $s['failure']['undo'] = $e->getMessage();
            return ['restored' => false, 'rolled_back' => false, 'failure' => $s['failure'], 'recovery' => $s['recovery'], 'run' => $s['id']];
        }
    });
}

function dpStartUndo(array &$s): void
{
    $s['phase'] = $s['touched_db'] ? 'undo_db' : 'undo_files';
    $s['load'] = null;
    $s['tries'] = 0;
    $s['at'] = $s['n'] = 0;
}

function dpRestoreStep(array &$s, bool $died): ?array
{
    $work = dpPrivate('work') . '/' . $s['check'];
    $say = static function (string $phase, int $n, int $total) use (&$s): void {
        $s['step'] = ['phase' => $phase, 'n' => $n, 'total' => $total];
        $s['progress'] = $phase . ': ' . $n . ' / ' . $total;
    };
    if ($s['phase'] === 'save') {   // the recovery point: the database, and every file about to be replaced
        if ($s['db'] && !$s['dump']['done']) {
            dpDumpStep(dpPdo(), dpPrivate('backups') . '/' . $s['recovery']['db'], $s['dump'], dpUntil());
            $say('save_db', $s['dump']['i'], count($s['dump']['tables']));
            if (!$s['dump']['done']) {
                return null;
            }
            if ($s['dump']['warnings'] !== [] && $s['drop_extra']) {
                throw new RuntimeException('The recovery point would be incomplete: ' . implode('; ', $s['dump']['warnings']));
            }
        }
        if ($s['files']) {
            $made = fopen(dpJobDir($s['id']) . '/made.lst', 'c+b');
            ftruncate($made, (int)$s['made']);
            fseek($made, (int)$s['made']);
            $zip = new DpZip(dpPrivate('backups') . '/' . $s['recovery']['files'], $s['zip']);
            $end = dpEachLine($work . '/plan.lst', $s, static function (array $x) use (&$s, $zip, $made): void {
                [$rel, , $sha, , $state] = $x;
                if ($state === 'protected' || $state === 'blocked' || $state === 'same') {
                    return;
                }
                $f = dpPlaceOf($rel);
                if ($f === null) {
                    throw new RuntimeException('A folder or a link now stands where this file goes: ' . $rel);
                }
                if (is_file($f)) {
                    if ($s['conflicts'] === 'overwrite') {
                        try {
                            $zip->addFile($rel, $f);
                        } catch (DpUnreadable) {
                            throw new RuntimeException('This file cannot be read, so not saved first: ' . $rel);
                        }
                    }
                } else {
                    $dirs = [];
                    for ($d = dirname($rel); $d !== '.' && !is_dir(DP_ROOT . '/' . $d); $d = dirname($d)) {
                        $dirs[] = $d;
                    }
                    dpAddLine($made, [$rel, $sha, $dirs]);
                }
            });
            $zip->close($end);
            fflush($made);
            $s['made'] = ftell($made);
            fclose($made);
            $say('save_files', $s['n'], $s['total']);
            if (!$end) {
                return null;
            }
        }
        $s['at'] = $s['n'] = 0;
        $s['phase'] = $s['db'] ? 'db' : 'files';
        return null;   // the state with the recovery point is saved before anything changes
    }
    if ($s['phase'] === 'db') {
        $s['touched_db'] = true;
        $c = dpJobLoad($s['check']);
        dpReload(dpPdo(), $work . '/database.sql', $s, $died, static function () use ($s, $c): void {
            dpJobSave($s);   // "touched" is known even if PHP is stopped right after
            $pdo = dpPdo();
            if ($s['drop_extra']) {
                dpDropAll($pdo);
                return;
            }
            foreach (['event', 'trigger', 'view', 'procedure', 'function'] as $kind) {
                foreach (array_keys($c['scan']['objects'][$kind] ?? []) as $n) {
                    $pdo->exec('DROP ' . strtoupper($kind) . ' IF EXISTS ' . dpQ((string)$n));
                }
            }
            $views = dpTables($pdo, 'VIEW');
            foreach (array_keys($c['scan']['tables']) as $n) {
                $pdo->exec('DROP ' . (in_array((string)$n, $views, true) ? 'VIEW' : 'TABLE') . ' IF EXISTS ' . dpQ((string)$n));
            }
        });
        $say('db', $s['load']['progress'], 100);
        if (!$s['load']['done']) {
            return null;
        }
        $s['done_db'] = dpCheckLoaded($c);
        if ($s['done_db']['missing'] !== []) {
            throw new RuntimeException('Tables missing after the load: ' . implode(', ', $s['done_db']['missing']));
        }
        $s['phase'] = 'files';
        if ($s['files']) {
            return null;
        }
    }
    if ($s['files']) {
        $s['touched_files'] = true;
        dpJobSave($s);
        $zip = new ZipArchive();
        if ($zip->open(dpPrivate($s['folder']) . '/' . $s['zip_file']) !== true) {
            throw new RuntimeException('The archive is no longer readable on the target.');
        }
        $end = dpEachLine($work . '/plan.lst', $s, static function (array $x) use (&$s, $zip): void {
            [$rel, $entry, $sha, $size, $state] = $x;
            if ($state === 'same' || $state === 'protected') {
                $s['done_files'][$state]++;
                return;
            }
            $f = dpPlaceOf($rel);
            if ($f === null) {
                throw new RuntimeException('A folder or a link now stands where this file goes: ' . $rel);
            }
            $there = is_file($f);
            if ($there && $state === 'different' && $s['conflicts'] !== 'overwrite') {
                $s['done_files']['kept']++;
                return;
            }
            dpPutEntry($zip, $entry, (int)$size, $sha, $f);
            $s['done_files'][$there && $state === 'different' ? 'written' : 'created']++;
        });
        $say('files', $s['n'], $s['total']);
        if (!$end) {
            return null;
        }
        @unlink(dpPrivate() . '/manifest.json');   // the release there is no longer known: the next one compares every file
    }
    dpPruneBackups();
    dpLog('Restoration done. Recovery point: ' . trim($s['recovery']['db'] . ' ' . $s['recovery']['files']));
    return ['restored' => true, 'db' => $s['done_db'] === null ? null : $s['done_db'] + ['statements' => $s['load']['statements'], 'skipped' => $s['load']['skipped']],
        'files' => $s['files'] ? $s['done_files'] : null, 'recovery' => $s['recovery'], 'run' => $s['id']];
}

/** Writes an entry of the archive beside its place, checks it, then puts it there. */
function dpPutEntry(ZipArchive $zip, string $entry, int $size, string $sha, string $f): void
{
    $dir = dirname($f);
    if (!is_dir($dir) && !@mkdir($dir, 0775, true) && !is_dir($dir)) {
        throw new RuntimeException('Cannot create folder ' . $dir);
    }
    $tmp = $f . '.dp-tmp';
    $to = @fopen($tmp, 'wb');
    if ($to === false) {
        throw new RuntimeException('Cannot write ' . $f);
    }
    try {
        $got = dpReadEntry($zip, $entry, $size, $to);
    } finally {
        fclose($to);
    }
    if ($sha !== '' && !hash_equals($sha, $got)) {
        @unlink($tmp);
        throw new RuntimeException('Damaged in the archive: ' . $entry);
    }
    dpSwapIn($tmp, $f);
}

function dpSwapIn(string $tmp, string $path): void
{
    if (!@rename($tmp, $path)) {
        @unlink($path);
        if (!@rename($tmp, $path)) {
            @unlink($tmp);
            throw new RuntimeException('Cannot replace ' . $path);
        }
    }
    if (function_exists('opcache_invalidate')) {
        @opcache_invalidate($path, true);
    }
}

/** After a load: every table there, with the rows the backup announced, and no row pointing at nothing. */
function dpCheckLoaded(array $c): array
{
    $pdo = dpPdo();
    $have = array_map('strtolower', dpTables($pdo));
    $here = array_map('strval', array_keys($c['scan']['tables']));
    $missing = array_values(array_filter($here, static fn (string $t): bool => !in_array(strtolower($t), $have, true)));
    $rows = 0;
    $differ = [];
    $want = array_column($c['info']['tables'] ?? [], 'rows', 'name');
    foreach (array_diff($here, $missing) as $t) {
        $n = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn();
        $rows += $n;
        if (isset($want[$t]) && (int)$want[$t] !== $n) {
            $differ[] = ['table' => $t, 'expected' => (int)$want[$t], 'rows' => $n];
        }
    }
    return ['tables' => count($here) - count($missing), 'rows' => $rows, 'missing' => $missing, 'rows_differ' => $differ, 'orphans' => dpOrphans($pdo, $here)];
}

/** Rows whose foreign key points at a row that is not there: [table, column, references, n]. */
function dpOrphans(PDO $pdo, array $tables): array
{
    $fk = [];
    foreach ($pdo->query('SELECT CONSTRAINT_NAME, TABLE_NAME, COLUMN_NAME, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_SCHEMA = DATABASE() ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION')->fetchAll(PDO::FETCH_NUM) as [$k, $t, $c, $rt, $rc]) {
        $fk[$t . "\0" . $k][] = [(string)$t, (string)$c, (string)$rt, (string)$rc];
    }
    $out = [];
    foreach ($fk as $cols) {
        [$t, , $rt] = $cols[0];
        if ((!in_array($t, $tables, true) && !in_array($rt, $tables, true)) || microtime(true) > DP_START + 60) {
            continue;
        }
        try {
            $n = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t) . ' c LEFT JOIN ' . dpQ($rt) . ' p ON ' . implode(' AND ', array_map(static fn (array $x): string => 'p.' . dpQ($x[3]) . ' = c.' . dpQ($x[1]), $cols))
                . ' WHERE p.' . dpQ($cols[0][3]) . ' IS NULL AND ' . implode(' AND ', array_map(static fn (array $x): string => 'c.' . dpQ($x[1]) . ' IS NOT NULL', $cols)))->fetchColumn();
        } catch (\Throwable) {
            continue;   // the table it points at is not there
        }
        if ($n > 0) {
            $out[] = ['table' => $t, 'column' => implode(', ', array_column($cols, 1)), 'references' => $rt, 'rows' => $n];
        }
    }
    return $out;
}

/** Puts the recovery point back: the whole database as it was, the files replaced, without the files added. */
function dpUndoStep(array &$s, bool $died): ?array
{
    if ($s['phase'] === 'undo_db') {
        $f = dpJobDir($s['id']) . '/undo.sql';
        if ($s['load'] === null) {
            dpPlainSql(dpPrivate('backups') . '/' . $s['recovery']['db'], $f);
        }
        dpReload(dpPdo(), $f, $s, $died, static fn () => dpDropAll(dpPdo()));
        $s['step'] = ['phase' => 'undo_db', 'n' => $s['load']['progress'], 'total' => 100];
        $s['progress'] = 'undo_db: ' . $s['load']['progress'] . ' %';
        if (!$s['load']['done']) {
            return null;
        }
        $now = dpCounts(dpPdo());
        foreach ($s['dump']['rows'] as $t => $n) {
            if ($t !== '_deploy_migrations' && ($now[$t] ?? -1) !== $n) {
                throw new RuntimeException('Table ' . $t . ': ' . ($now[$t] ?? 'missing') . ' rows instead of ' . $n);
            }
        }
        $s['phase'] = 'undo_files';
        if ($s['touched_files']) {
            return null;
        }
    }
    if ($s['touched_files']) {
        $zip = new ZipArchive();
        $zf = dpPrivate('backups') . '/' . $s['recovery']['files'];
        if ($zip->open($zf) === true) {   // no file replaced: an empty archive, which cannot be opened everywhere
            for ($i = $s['n']; $i < $zip->numFiles; $i++) {
                $st = $zip->statIndex($i);
                $f = dpPlaceOf((string)$st['name']);
                try {
                    if ($f === null) {
                        throw new RuntimeException('its place is taken');
                    }
                    // the restoration did not reach this one: left alone (it may be the very file that cannot be written)
                    if (!is_file($f) || filesize($f) !== (int)$st['size'] || hash_file('sha256', $f) !== dpReadEntry($zip, (string)$st['name'], (int)$st['size'])) {
                        dpPutEntry($zip, (string)$st['name'], (int)$st['size'], '', $f);
                    }
                } catch (\Throwable $e) {
                    $s['not_back'][] = $st['name'] . ' (' . $e->getMessage() . ')';   // the others are still put back
                }
                $s['n'] = $i + 1;
                if (microtime(true) > dpUntil()) {
                    $s['step'] = ['phase' => 'undo_files', 'n' => $s['n'], 'total' => $zip->numFiles];
                    return null;
                }
            }
        } elseif ((int)$s['zip']['n'] > 0) {
            throw new RuntimeException('Unreadable recovery point: ' . $s['recovery']['files']);
        }
        $dirs = [];
        foreach (@file(dpJobDir($s['id']) . '/made.lst') ?: [] as $l) {
            [$rel, $sha, $d] = json_decode($l, true);
            $f = DP_ROOT . '/' . $rel;
            if (is_file($f) && hash_file('sha256', $f) === $sha) {   // only the file this restoration added
                @unlink($f);
            }
            foreach ($d as $x) {
                $dirs[$x] = strlen($x);
            }
        }
        arsort($dirs);
        foreach (array_keys($dirs) as $d) {
            @rmdir(DP_ROOT . '/' . $d);   // the empty ones
        }
    }
    if (($s['not_back'] ?? []) !== []) {
        $left = $s['not_back'];
        unset($s['not_back']);
        throw new RuntimeException('Files not put back: ' . implode(', ', array_slice($left, 0, 20)));
    }
    dpLog('Recovery point put back: ' . trim($s['recovery']['db'] . ' ' . $s['recovery']['files']));
    return ['restored' => false, 'rolled_back' => true, 'by_hand' => (bool)($s['by_hand'] ?? false), 'failure' => $s['failure'] ?? null, 'recovery' => $s['recovery'], 'run' => $s['id']];
}

/** Puts back the recovery point of a restoration that is done, that stopped halfway, or whose own return failed. */
function aRestoreUndo(array $p): array
{
    if (!isset($p['state']['id'])) {
        $id = dpSafeName($p['run'] ?? '');
        $lock = fopen(dpPrivate('work') . '/' . $id . '/lock', 'c');
        if ($lock === false || !flock($lock, LOCK_EX)) {
            throw new RuntimeException('This restoration is no longer known on the target.');
        }
        $s = dpJobLoad($id);
        if ($s === null || $s['kind'] !== 'restore_run') {
            throw new RuntimeException('This restoration is no longer known on the target.');
        }
        if (!str_starts_with($s['phase'], 'undo') || (isset($s['result']) && empty($s['result']['rolled_back']))) {
            if (!$s['touched_db'] && !$s['touched_files']) {
                $s['result'] = ['ok' => true, 'done' => true, 'restored' => false, 'untouched' => true, 'recovery' => $s['recovery']];
            } else {
                unset($s['result']);
                dpStartUndo($s);
                $s['by_hand'] = true;
                $s['running'] = false;
            }
            dpJobSave($s);
        }
        flock($lock, LOCK_UN);
        fclose($lock);
        $p['state'] = ['id' => $id];
    }
    return aRestoreRun($p);
}

/** A restoration that began and never ended (connection lost, app closed). */
function dpPendingRestore(): ?array
{
    foreach (glob(dpPrivate('work') . '/*-run', GLOB_ONLYDIR) ?: [] as $d) {
        $s = dpJobLoad(basename($d));
        $bad = isset($s['result']) && ($s['result']['rolled_back'] ?? null) === false;
        if ($s !== null && (!isset($s['result']) || $bad) && ($s['touched_db'] || $s['touched_files'])) {
            return ['run' => $s['id'], 'phase' => $s['phase'], 'started' => date('Y-m-d H:i:s', (int)$s['started']), 'recovery' => $s['recovery'], 'failure' => $s['failure'] ?? null];
        }
    }
    return null;
}

/** Forgets a finished job and its files; never a restoration that is not over. */
function aJobDelete(array $p): array
{
    $id = dpSafeName($p['id'] ?? '');
    $s = dpJobLoad($id);
    if ($s !== null && $s['kind'] === 'restore_run' && !isset($s['result'])) {
        throw new RuntimeException('This restoration is not over.');
    }
    dpRemoveTree(dpPrivate('work') . '/' . $id);
    return ['ok' => true];
}

// =====================================================================================================================
//  File manager: the project folder only. The agent, its private folder and .git are not shown; files that hold secrets
//  are shown but can be neither read nor changed. What is deleted or replaced goes to a bin in the private folder.
// =====================================================================================================================

/** A path given by the app: [relative, absolute], inside the project folder whatever links it goes through. */
function dpFsPath(string $rel, bool $exists = true): array
{
    $rel = trim(str_replace('\\', '/', $rel), '/');
    if ($rel !== '' && (dpBadEntry($rel) !== '' || dpKept($rel, []) || dpKept($rel . '/', []))) {
        throw new RuntimeException('Path refused: ' . $rel);
    }
    $abs = DP_ROOT . ($rel === '' ? '' : '/' . $rel);
    if ($exists && !file_exists($abs)) {
        throw new RuntimeException('No longer on the target: ' . ($rel === '' ? '/' : $rel));
    }
    $root = rtrim(str_replace('\\', '/', (string)realpath(DP_ROOT)), '/');
    for ($there = $abs; realpath($there) === false; $there = dirname($there)) {
    }
    $real = str_replace('\\', '/', (string)realpath($there));
    if ($real !== $root && !str_starts_with($real, $root . '/')) {
        throw new RuntimeException('Path refused (outside the project folder): ' . $rel);
    }
    $priv = str_replace('\\', '/', (string)realpath(dpPrivate()));
    if ($real === $priv || str_starts_with($real, $priv . '/')) {
        throw new RuntimeException('Path refused: ' . $rel);
    }
    return [$rel, $abs];
}

/** One line of the list: n name, d folder, s size, m modified, l link, p protected (holds secrets), w writable. */
function dpFsEntry(string $rel, string $abs): array
{
    $d = is_dir($abs);
    $e = ['n' => basename($rel), 'd' => $d, 's' => $d ? null : (int)@filesize($abs), 'm' => (int)@filemtime($abs)];
    if (dpIsLink($abs)) {
        $e['l'] = true;
        $e['d'] = $d || !is_file($abs);
    }
    if (dpSensitive($d ? $rel . '/' : $rel)) {
        $e['p'] = true;
    }
    if (PHP_OS_FAMILY !== 'Windows' ? !is_writable($abs) : !$d && (fileperms($abs) & 0200) === 0) {
        $e['w'] = false;
    }
    return $e;
}

function aFsList(array $p): array
{
    [$rel, $abs] = dpFsPath((string)($p['path'] ?? ''));
    if (!is_dir($abs)) {
        throw new RuntimeException('Not a folder: ' . $rel);
    }
    $names = @scandir($abs);
    if ($names === false) {
        throw new RuntimeException('PHP may not read this folder: ' . ($rel === '' ? '/' : $rel));
    }
    $out = [];
    $hidden = 0;
    foreach ($names as $n) {
        if ($n === '.' || $n === '..') {
            continue;
        }
        $r = ($rel === '' ? '' : $rel . '/') . $n;
        if (dpKept($r, []) || dpKept($r . '/', [])) {
            $hidden++;
            continue;
        }
        $out[] = dpFsEntry($r, $abs . '/' . $n);
        if (count($out) >= 50000) {
            break;
        }
    }
    return ['ok' => true, 'path' => $rel, 'entries' => $out, 'hidden' => $hidden, 'writable' => is_writable($abs), 'root' => DP_ROOT, 'cut' => count($out) >= 50000];
}

/** Files and folders under a folder whose name contains the text (or matches a pattern with * and ?). */
function aFsSearch(array $p): array
{
    [$from] = dpFsPath((string)($p['path'] ?? ''));
    $q = trim((string)($p['q'] ?? ''));
    if ($q === '') {
        return ['ok' => true, 'entries' => [], 'cut' => false];
    }
    $re = '#' . (strpbrk($q, '*?') !== false ? '^' . str_replace(['\*', '\?'], ['.*', '.'], preg_quote($q, '#')) . '$' : preg_quote($q, '#')) . '#iu';
    $out = [];
    $cut = false;
    $stack = [$from];
    while ($stack !== [] && !$cut) {
        $dir = array_pop($stack);
        foreach (@scandir(DP_ROOT . '/' . $dir) ?: [] as $n) {
            if ($n === '.' || $n === '..') {
                continue;
            }
            $r = ($dir === '' ? '' : $dir . '/') . $n;
            $abs = DP_ROOT . '/' . $r;
            if (dpKept($r, []) || dpKept($r . '/', [])) {
                continue;
            }
            if (preg_match($re, $n) === 1) {
                $out[] = ['path' => $r] + dpFsEntry($r, $abs);
            }
            if (!dpIsLink($abs) && is_dir($abs)) {
                $stack[] = $r;
            }
        }
        $cut = count($out) >= 2000 || dpTimeLeft() < 2;
    }
    return ['ok' => true, 'entries' => array_slice($out, 0, 2000), 'cut' => $cut && ($stack !== [] || count($out) > 2000)];
}

function dpFsChange(string $rel, string $abs): void
{
    if ($rel === '') {
        throw new RuntimeException('The project folder itself cannot be changed.');
    }
    if (dpSensitive(is_dir($abs) ? $rel . '/' : $rel) || (is_file($abs) && dpHoldsPassword($abs))) {
        throw new RuntimeException('Protected: this file holds secrets of the site (' . $rel . ').');
    }
}

function aFsMkdir(array $p): array
{
    [$rel, $abs] = dpFsPath((string)($p['path'] ?? ''), false);
    if ($rel === '' || file_exists($abs)) {
        throw new RuntimeException('This name is already taken: ' . basename($rel));
    }
    if (!@mkdir($abs, 0775)) {
        throw new RuntimeException('PHP may not create a folder here.');
    }
    return ['ok' => true];
}

/** Moves or renames: moves [{from, to}]. Never over something that exists. All or none of them are refused first. */
function aFsMove(array $p): array
{
    $todo = [];
    foreach ((array)($p['moves'] ?? []) as $m) {
        [$from, $a] = dpFsPath((string)($m['from'] ?? ''));
        [$to, $b] = dpFsPath((string)($m['to'] ?? ''), false);
        dpFsChange($from, $a);
        if ($to === '' || dpSensitive($to)) {
            throw new RuntimeException('Name refused: ' . $to);
        }
        if (str_starts_with($to . '/', $from . '/') && $to !== $from) {
            throw new RuntimeException('A folder cannot go into itself: ' . $from);
        }
        // changing only the case of a name is the same file on Windows
        if (file_exists($b) && !(strcasecmp($from, $to) === 0 && $from !== $to && realpath($a) === realpath($b))) {
            throw new RuntimeException('Already there: ' . $to);
        }
        $todo[] = [$from, $a, $to, $b];
    }
    $n = 0;
    foreach ($todo as [$from, $a, , $b]) {
        if (!@rename($a, $b)) {
            throw new RuntimeException('PHP may not move ' . $from . ' (' . $n . ' moved before it).');
        }
        $n++;
    }
    dpLog('Files moved: ' . implode(', ', array_map(static fn (array $x): string => $x[0] . ' -> ' . $x[2], array_slice($todo, 0, 20))));
    return ['ok' => true, 'moved' => $n];
}

/** To the bin: "bin/<id>/content", with where it comes from. */
function dpToBin(string $rel, string $abs): string
{
    $us = explode(' ', microtime()); // the ids sort by time, also within one second
    $id = date('Ymd-His', (int)$us[1]) . substr($us[0], 2, 6) . '-' . bin2hex(random_bytes(6));
    $dir = dpPrivate('bin/' . $id);
    $info = ['path' => $rel, 'folder' => is_dir($abs), 'date' => date('Y-m-d H:i:s'), 'size' => is_dir($abs) ? null : (int)filesize($abs)];
    file_put_contents($dir . '/info.json', json_encode($info, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES));
    if (!@rename($abs, $dir . '/content')) {
        dpRemoveTree($dir);
        throw new RuntimeException('PHP may not remove ' . $rel);
    }
    return $id;
}

function aFsDelete(array $p): array
{
    $todo = [];
    foreach ((array)($p['paths'] ?? []) as $x) {
        [$rel, $abs] = dpFsPath((string)$x);
        dpFsChange($rel, $abs);
        $todo[] = [$rel, $abs];
    }
    $ids = [];
    foreach ($todo as [$rel, $abs]) {
        $ids[] = dpToBin($rel, $abs);
    }
    dpLog('To the bin: ' . implode(', ', array_column(array_slice($todo, 0, 20), 0)));
    return ['ok' => true, 'bin' => $ids];
}

function aFsBin(): array
{
    $out = [];
    foreach (glob(dpPrivate('bin') . '/*', GLOB_ONLYDIR) ?: [] as $d) {
        $i = json_decode((string)@file_get_contents($d . '/info.json'), true);
        if (is_array($i)) {
            $out[] = ['id' => basename($d)] + $i;
        }
    }
    return ['ok' => true, 'items' => array_reverse($out)];
}

/** Puts items of the bin back where they were (never over something), or removes them for good. */
function aFsBinDo(array $p): array
{
    $purge = ($p['do'] ?? '') === 'purge';
    if ($purge && ($p['confirmed'] ?? false) !== true) {
        throw new RuntimeException('Not confirmed.');
    }
    $n = 0;
    foreach ((array)($p['ids'] ?? []) as $id) {
        $d = dpPrivate('bin') . '/' . dpSafeName($id);
        $i = json_decode((string)@file_get_contents($d . '/info.json'), true);
        if (!is_array($i)) {
            continue;
        }
        if (!$purge) {
            [$rel, $abs] = dpFsPath((string)$i['path'], false);
            if (file_exists($abs)) {
                throw new RuntimeException('Already there: ' . $rel);
            }
            if (!is_dir(dirname($abs)) && !@mkdir(dirname($abs), 0775, true)) {
                throw new RuntimeException('PHP may not create the folder of ' . $rel);
            }
            if (!@rename($d . '/content', $abs)) {
                throw new RuntimeException('PHP may not put back ' . $rel);
            }
        }
        dpRemoveTree($d);
        $n++;
    }
    dpLog(($purge ? 'Removed from the bin: ' : 'Put back from the bin: ') . $n);
    return ['ok' => true, 'done' => $n];
}

/** A file sent by the app (packages/) put in its place; the one it replaces goes to the bin. */
function aFsPut(array $p): array
{
    [$rel, $abs] = dpFsPath((string)($p['to'] ?? ''), false);
    $src = dpPrivate('packages') . '/' . dpSafeName($p['file'] ?? '');
    try {
        if ($rel === '' || is_dir($abs)) {
            throw new RuntimeException('A folder has this name: ' . $rel);
        }
        dpFsChange($rel, $abs);
        if (is_file($abs)) {
            if (($p['replace'] ?? false) !== true) {
                return ['ok' => false, 'code' => 'exists', 'message' => 'Already there: ' . $rel];
            }
            dpToBin($rel, $abs);
        }
        dpSwapIn($src, $abs);
    } finally {
        @unlink($src);
    }
    dpLog('File sent: ' . $rel);
    return ['ok' => true];
}

/** A small text file, to look at it. */
function aFsRead(array $p): array
{
    [$rel, $abs] = dpFsPath((string)($p['path'] ?? ''));
    if (!is_file($abs)) {
        throw new RuntimeException('Not a file: ' . $rel);
    }
    if (dpSensitive($rel) || dpHoldsPassword($abs)) {
        return ['ok' => true, 'protected' => true];
    }
    $c = (string)file_get_contents($abs, false, null, 0, 524288);
    return ['ok' => true, 'size' => (int)filesize($abs), 'text' => str_contains($c, "\0") ? null : mb_scrub($c), 'cut' => (int)filesize($abs) > 524288];
}

function aFsDownload(array $p): never
{
    [$rel, $abs] = dpFsPath((string)($p['path'] ?? ''));
    if (!is_file($abs)) {
        throw new RuntimeException('Not a file: ' . $rel);
    }
    if (dpSensitive($rel) || dpHoldsPassword($abs)) {
        throw new RuntimeException('Protected: this file holds secrets of the site (' . $rel . ').');
    }
    dpStream($abs, $p);
}

// =====================================================================================================================
//  CLI mode (the developer's PC)
// =====================================================================================================================

/** A value in a report: NULL, a number, or a short quoted text. */
function dpShow(mixed $v): string
{
    if ($v === null) {
        return 'NULL';
    }
    $s = (string)$v;
    if (strlen($s) > 60) {
        $s = (function_exists('mb_substr') ? mb_substr($s, 0, 40) : substr($s, 0, 40)) . '…';
    }
    return is_numeric($s) ? $s : '"' . str_replace(["\r", "\n"], ' ', $s) . '"';
}

/** Files a deployment must write ([$differ]) that a package does not carry: it was built for an older state. */
function dpStale(ZipArchive $zip, array $m, array $differ): array
{
    $in = [];
    for ($i = 0; $i < $zip->numFiles; $i++) {
        $n = $zip->getNameIndex($i);
        if ($n !== false) {
            $in[$n] = true;
        }
    }
    return array_values(array_filter($differ, static fn (string $rel): bool => isset($m['files'][$rel]) && !isset($in[$rel])));
}

/** A file of the project as it is on the target, to show what a deployment would change in it. */
function aFile(array $p): array
{
    [, $f] = dpFsPath((string)($p['path'] ?? ''), false);
    if (!is_file($f)) {
        return ['ok' => true, 'exists' => false];
    }
    $size = (int)filesize($f);
    if ($size > 2 * 1048576) {
        return ['ok' => true, 'exists' => true, 'size' => $size, 'sha1' => (string)sha1_file($f), 'too_big' => true];
    }
    $c = (string)file_get_contents($f);
    return ['ok' => true, 'exists' => true, 'size' => $size, 'sha1' => sha1($c), 'base64' => base64_encode($c)];
}

/** Which files of the project ({path: sha1} sent by the app) are missing or different here: only they are sent. */
function aCompare(array $p): array
{
    $keep = (array)($p['keep'] ?? []);
    $force = array_flip((array)($p['force'] ?? []));
    $differ = [];
    $same = 0;
    foreach ((array)($p['files'] ?? []) as $rel => $sha1) {
        $rel = dpSafePath((string)$rel);
        if ($rel === null || (dpKept($rel, $keep) && !isset($force[$rel]))) {
            continue;
        }
        $f = DP_ROOT . '/' . $rel;
        if (is_file($f) && sha1_file($f) === (string)$sha1) {
            $same++;
        } else {
            $differ[] = $rel;
        }
    }
    return ['ok' => true, 'differ' => $differ, 'same' => $same];
}

/** Replaces this agent by a newer one from the app: refused unless it has the same key and the same private folder. */
function aUpdateAgent(array $p): array
{
    $code = (string)($p['code'] ?? '');
    if (!str_starts_with($code, '<?php')
        || !str_contains($code, "const TOKEN_SHA256  = '" . TOKEN_SHA256 . "';")
        || !str_contains($code, "const PRIVATE_DIR   = '" . PRIVATE_DIR . "';")
        || preg_match('/const AGENT_VERSION = (\d+);/', $code, $v) !== 1) {
        throw new RuntimeException('Agent update refused: not an agent for this key and this private folder.');
    }
    if ((int)$v[1] < AGENT_VERSION) {
        throw new RuntimeException('Agent update refused: version ' . $v[1] . ' is older than ' . AGENT_VERSION . '.');
    }
    // A running PHP file cannot be replaced on Windows: the new agent is written next to this one ("…-next.php"),
    // then the app asks it to take over (this file is not running then), and this file deletes it afterwards.
    dpWrite(DP_ROOT . '/' . dpNextName(), $code);
    return ['ok' => true, 'version' => (int)$v[1], 'next' => dpNextName()];
}

function dpNextName(): string
{
    return basename(__FILE__, '.php') . '-next.php';
}

/** Run from "<agent>-next.php": copies itself over the agent, which is not running at that moment. */
function aTakeOver(): array
{
    $me = basename(__FILE__);
    if (!str_ends_with($me, '-next.php')) {
        throw new RuntimeException('Only the next agent takes over.');
    }
    $main = substr($me, 0, -strlen('-next.php')) . '.php';
    @copy(DP_ROOT . '/' . $main, dpPrivate() . '/agent-previous.php');
    dpWrite(DP_ROOT . '/' . $main, (string)file_get_contents(__FILE__));
    return ['ok' => true, 'agent' => $main];
}

/** Loads a .sql / .sql.gz into the database of [$pdo] (this PC): refused when it has tables, unless [$replace]. */
function dpCliImport(PDO $pdo, string $file, bool $replace): int
{
    if (!is_file($file)) {
        throw new RuntimeException('File not found: ' . $file);
    }
    $tables = dpTables($pdo);
    if ($tables !== [] && !$replace) {
        throw new RuntimeException('The database is not empty (' . count($tables) . ' tables).');
    }
    $sql = $file . '.plain.sql';
    try {
        dpPlainSql($file, $sql);   // read whole before anything is dropped
        dpDropAll($pdo);
        $s = dpLoadState($sql);
        dpLoadStep($pdo, $sql, $s, INF);
        return $s['statements'];
    } finally {
        @unlink($sql);
    }
}

/** A value for a grid: text cut at 120 characters, binary shown as such, NULL kept. */
function dpCell(mixed $v): ?string
{
    if ($v === null) {
        return null;
    }
    $s = (string)$v;
    if (!mb_check_encoding($s, 'UTF-8')) {
        return '[binary ' . strlen($s) . ' B]';
    }
    return mb_strlen($s) > 120 ? mb_substr($s, 0, 119) . '…' : $s;
}

/** Every base table: its columns with type, null, key, default, extra (in column order). */
function dpStructureAll(PDO $pdo): array
{
    $q = $pdo->query("SELECT c.TABLE_NAME, c.COLUMN_NAME, c.COLUMN_TYPE, c.IS_NULLABLE, c.COLUMN_KEY, c.COLUMN_DEFAULT, c.EXTRA
        FROM information_schema.COLUMNS c JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
        WHERE c.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE = 'BASE TABLE' AND c.TABLE_NAME <> '_deploy_migrations'
        ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION");
    $out = [];
    foreach ($q->fetchAll(PDO::FETCH_NUM) as [$t, $c, $type, $null, $key, $def, $extra]) {
        $out[(string)$t][(string)$c] = ['type' => (string)$type, 'null' => $null === 'YES', 'key' => (string)$key, 'default' => $def, 'extra' => (string)$extra];
    }
    return $out;
}

/** One table of the target, read-only: its columns, its row count, a page of rows. Secrets are masked. */
function aTable(array $p): array
{
    $pdo = dpPdo();
    $t = (string)($p['table'] ?? '');
    if (!in_array($t, dpTables($pdo), true)) {
        throw new RuntimeException('Unknown table: ' . $t);
    }
    $limit = max(1, min(200, (int)($p['limit'] ?? 50)));
    $offset = max(0, (int)($p['offset'] ?? 0));
    $cols = [];
    $pk = [];
    foreach ($pdo->query('SHOW FULL COLUMNS FROM ' . dpQ($t))->fetchAll() as $c) {
        $cols[] = ['name' => (string)$c['Field'], 'type' => (string)$c['Type'], 'null' => $c['Null'] === 'YES', 'key' => (string)$c['Key'],
            'default' => $c['Default'], 'extra' => (string)$c['Extra']];
        if ($c['Key'] === 'PRI') {
            $pk[] = dpQ((string)$c['Field']);
        }
    }
    $secret = array_map(static fn (array $c): bool => preg_match('/pass|pwd|secret|token|hash|salt|api_?key/i', $c['name']) === 1, $cols);
    $count = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn();
    $rows = [];
    $sql = 'SELECT * FROM ' . dpQ($t) . ($pk !== [] ? ' ORDER BY ' . implode(', ', $pk) : '') . ' LIMIT ' . $limit . ' OFFSET ' . $offset;
    foreach ($pdo->query($sql)->fetchAll(PDO::FETCH_NUM) as $row) {
        $rows[] = array_map(static fn (mixed $v, bool $hide): ?string => $hide && $v !== null && $v !== '' ? '••••••' : dpCell($v), $row, $secret);
    }
    return ['ok' => true, 'table' => $t, 'columns' => $cols, 'count' => $count, 'offset' => $offset, 'rows' => $rows];
}

// =====================================================================================================================
//  Comparing two databases (this PC and a target): the structure as SQL, and an inventory of the rows
// =====================================================================================================================

/**
 * The structure as a structure-only export: CREATE TABLE of every table, then CREATE VIEW. The first line names the
 * server ("-- Server version: 10.4.32-MariaDB"), which the Delta Schéma tool reads to write a script it accepts.
 */
function dpSchemaSql(PDO $pdo): string
{
    $out = '-- Server version: ' . (string)$pdo->query('SELECT VERSION()')->fetchColumn() . "\n"
        . '-- Database: ' . (string)$pdo->query('SELECT DATABASE()')->fetchColumn() . "\n"
        . '-- Structure exported by Déploiement, ' . date('Y-m-d H:i:s') . "\n\nSET NAMES utf8mb4;\n\n";
    foreach (dpTables($pdo) as $t) {
        if ($t === '_deploy_migrations') {
            continue;
        }
        $row = $pdo->query('SHOW CREATE TABLE ' . dpQ($t))->fetch(PDO::FETCH_NUM);
        // the counter differs on every copy: not a difference of structure
        $out .= '-- Table ' . $t . "\n" . preg_replace('/ AUTO_INCREMENT=\d+/', '', (string)$row[1]) . ";\n\n";
    }
    foreach (dpTables($pdo, 'VIEW') as $t) {
        $row = $pdo->query('SHOW CREATE VIEW ' . dpQ($t))->fetch(PDO::FETCH_NUM);
        $out .= '-- View ' . $t . "\n" . (string)$row[1] . ";\n\n";
    }
    return $out;
}

/**
 * The key that recognises a row from one database to the other — never the id, which differs between copies:
 * hf_ref (a reference imported from another system), else a unique index containing "code", else the first unique
 * index, else a primary key that is not a lone counter. Empty: the table is compared by its number of rows only.
 * @param array<string,list<string>> $uniques  index => columns
 * @param list<array{c:string,auto:bool}> $pk
 */
function dpKeyOf(array $cols, array $uniques, array $pk): array
{
    if (in_array('hf_ref', $cols, true)) {
        return ['hf_ref'];
    }
    foreach ($uniques as $index) {
        if (in_array('code', $index, true)) {
            return $index;
        }
    }
    if ($uniques !== []) {
        return array_values($uniques)[0];
    }
    if ($pk !== [] && !(count($pk) === 1 && $pk[0]['auto'])) {
        return array_column($pk, 'c');
    }
    return [];
}

/** "*_log", "*sessions*"… → does the table match one of them (case ignored)? */
function dpNameMatches(string $name, array $patterns): bool
{
    foreach ($patterns as $g) {
        $g = trim((string)$g);
        if ($g !== '' && preg_match('/^' . str_replace(['\*', '\?'], ['.*', '.'], preg_quote($g, '/')) . '$/i', $name) === 1) {
            return true;
        }
    }
    return false;
}

/**
 * Each table: its rows, its key, and the key of each row with a label ("CODE / Name"). A key column that points to
 * another table (a role, a category…) is replaced by the key of the row it points to, since ids differ between copies.
 * Log-like tables ($countOnly) are counted only. $special: table => key columns, chosen by the developer for a table
 * without a useful unique index. Read only. Rows matched by key, as a hand-written comparison script would.
 */
function dpInventory(PDO $pdo, array $countOnly, int $max = 200000, array $special = []): array
{
    $max = max(1000, $max);
    $cols = [];
    foreach ($pdo->query("SELECT c.TABLE_NAME t, c.COLUMN_NAME c FROM information_schema.COLUMNS c
                          JOIN information_schema.TABLES x ON x.TABLE_SCHEMA = c.TABLE_SCHEMA AND x.TABLE_NAME = c.TABLE_NAME
                          WHERE c.TABLE_SCHEMA = DATABASE() AND x.TABLE_TYPE = 'BASE TABLE' AND c.TABLE_NAME <> '_deploy_migrations'
                          ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION") as $r) {
        $cols[(string)$r['t']][] = (string)$r['c'];
    }
    $uniques = [];
    foreach ($pdo->query("SELECT TABLE_NAME t, INDEX_NAME i, COLUMN_NAME c FROM information_schema.STATISTICS
                          WHERE TABLE_SCHEMA = DATABASE() AND NON_UNIQUE = 0 AND INDEX_NAME <> 'PRIMARY'
                          ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX") as $r) {
        $uniques[(string)$r['t']][(string)$r['i']][] = (string)$r['c'];
    }
    $pks = [];
    foreach ($pdo->query("SELECT TABLE_NAME t, COLUMN_NAME c, EXTRA e FROM information_schema.COLUMNS
                          WHERE TABLE_SCHEMA = DATABASE() AND COLUMN_KEY = 'PRI' ORDER BY TABLE_NAME, ORDINAL_POSITION") as $r) {
        $pks[(string)$r['t']][] = ['c' => (string)$r['c'], 'auto' => str_contains((string)$r['e'], 'auto_increment')];
    }
    $fks = [];   // table => column => [referenced table, referenced column]
    foreach ($pdo->query('SELECT TABLE_NAME t, COLUMN_NAME c, REFERENCED_TABLE_NAME r, REFERENCED_COLUMN_NAME rc FROM information_schema.KEY_COLUMN_USAGE
                          WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IS NOT NULL') as $r) {
        $fks[(string)$r['t']][(string)$r['c']] = [(string)$r['r'], (string)$r['rc']];
    }
    $keys = [];
    foreach ($cols as $t => $c) {
        $want = array_values(array_filter(array_map('strval', (array)($special[$t] ?? [])), static fn (string $x): bool => $x !== ''));
        $keys[$t] = $want !== [] && array_diff($want, $c) === [] ? $want : dpKeyOf($c, $uniques[$t] ?? [], $pks[$t] ?? []);
    }
    $label = static fn (string $t, array $key): ?string => array_values(array_diff(array_intersect(DP_LABELS, $cols[$t] ?? []), $key))[0] ?? null;

    // referenced table + column => [value => readable key of that row]
    $maps = [];
    $translate = static function (string $t, string $col) use (&$maps, $keys, $cols, $fks, $pdo, $label): array {
        $id = $t . "\0" . $col;
        if (isset($maps[$id])) {
            return $maps[$id];
        }
        $key = $keys[$t] ?? [];
        // no translation when that key points to other tables itself, or already is the column pointed to
        if ($key === [] || in_array($col, $key, true) || !in_array($col, $cols[$t] ?? [], true)
            || array_intersect($key, array_keys($fks[$t] ?? [])) !== []) {
            return $maps[$id] = [];
        }
        $lib = $label($t, $key);
        $map = [];
        $sql = 'SELECT ' . dpQ($col) . ' AS _ref, ' . implode(', ', array_map('dpQ', $key)) . ($lib !== null ? ', ' . dpQ($lib) . ' AS _lib' : '') . ' FROM ' . dpQ($t);
        foreach ($pdo->query($sql) as $r) {
            $vals = array_map(static fn (string $c): string => trim((string)($r[$c] ?? '')), $key);
            $map[(string)$r['_ref']] = !in_array('', $vals, true) ? implode('/', $vals)
                : (isset($r['_lib']) && (string)$r['_lib'] !== '' ? (string)$r['_lib'] : '#' . $r['_ref']);
        }
        return $maps[$id] = $map;
    };

    $out = [];
    foreach ($cols as $t => $c) {
        $rows = (int)$pdo->query('SELECT COUNT(*) FROM ' . dpQ($t))->fetchColumn();
        $key = $keys[$t];
        $e = ['rows' => $rows, 'key' => $key, 'keyFrom' => (object)[], 'countOnly' => dpNameMatches($t, $countOnly),
              'noKey' => 0, 'values' => [], 'truncated' => false];
        if ($key !== [] && !$e['countOnly'] && $rows > 0) {
            $lib = $label($t, $key);
            $by = [];
            $from = [];
            foreach ($key as $k) {
                [$rt, $rc] = $fks[$t][$k] ?? [null, null];
                if ($rt !== null && $rt !== $t) {
                    $by[$k] = $translate($rt, $rc);
                    if ($by[$k] !== []) {
                        $from[$k] = $rt;
                    }
                }
            }
            $e['keyFrom'] = (object)$from;
            $seen = [];
            $sql = 'SELECT ' . implode(', ', array_map('dpQ', $key)) . ($lib !== null ? ', ' . dpQ($lib) . ' AS _lib' : '') . ' FROM ' . dpQ($t) . ' LIMIT ' . $max;
            foreach ($pdo->query($sql) as $r) {
                $vals = array_map(static function (string $k) use ($r, $by): string {
                    $v = trim((string)($r[$k] ?? ''));
                    return $v !== '' && ($by[$k] ?? []) !== [] ? ($by[$k][$v] ?? '#' . $v) : $v;
                }, $key);
                if (in_array('', $vals, true)) {
                    $e['noKey']++;
                    continue;
                }
                $k = mb_strtolower(implode(' | ', $vals));
                if (isset($seen[$k])) {
                    continue;
                }
                $seen[$k] = true;
                // pairs, not an object: PHP would turn keys "0", "1"… into a list
                $e['values'][] = [$k, mb_substr(implode(' / ', $vals) . (isset($r['_lib']) && (string)$r['_lib'] !== '' ? ' — ' . (string)$r['_lib'] : ''), 0, 160)];
            }
            $e['truncated'] = $rows > $max;
        }
        $out[$t] = $e;
    }
    return ['server' => (string)$pdo->query('SELECT VERSION()')->fetchColumn(), 'database' => (string)$pdo->query('SELECT DATABASE()')->fetchColumn(),
            'host' => (string)gethostname(), 'time' => date('Y-m-d H:i:s'), 'tables' => (object)$out];
}

/** The inventory of the target's database, read only (see dpInventory). */
function aInventory(array $p): array
{
    @ini_set('memory_limit', '512M');
    @set_time_limit(600);
    return ['ok' => true] + dpInventory(dpPdo(), (array)($p['count_only'] ?? []), (int)($p['max'] ?? 100000), (array)($p['keys'] ?? []));
}

function dpCli(array $argv): int
{
    [, $mode, $action, $cfgFile, $out] = array_pad($argv, 5, '');
    if ($mode !== 'cli' || $action === '' || $out === '') {
        fwrite(STDERR, "Usage: php deploy-agent.php cli <schema|sync_export|tables_ddl|counts|dump|summary|structure|schema_sql|inventory|import|sql> <config.json> <output>\n");
        return 2;
    }
    @set_time_limit(0);
    ini_set('memory_limit', '-1');
    try {
        $cfg = json_decode((string)@file_get_contents($cfgFile), true);
        if (!is_array($cfg) || !is_array($cfg['db'] ?? null)) {
            throw new RuntimeException('Unreadable config: ' . $cfgFile);
        }
        if ($action === 'import') {   // the database of the copy is created when missing
            $name = (string)($cfg['db']['name'] ?? '');
            if (preg_match('/^[A-Za-z0-9_$-]{1,64}$/', $name) !== 1) {
                throw new RuntimeException('Invalid database name: ' . $name);
            }
            dpConnect(['name' => ''] + $cfg['db'])->exec('CREATE DATABASE IF NOT EXISTS ' . dpQ($name) . ' CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci');
        }
        $pdo = dpConnect($cfg['db']);
        $flags = JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE;
        switch ($action) {
            case 'schema':
                file_put_contents($out, json_encode(['tables' => dpSchema($pdo)], $flags));
                break;
            case 'tables_ddl':
                file_put_contents($out, json_encode(['server' => (string)$pdo->query('SELECT VERSION()')->fetchColumn(),
                    'tables' => dpTablesDdl($pdo, (array)($cfg['tables'] ?? []))], $flags | JSON_THROW_ON_ERROR));
                break;
            case 'sync_export':
                dpSyncExport($pdo, (array)($cfg['tables'] ?? []), $out);
                break;
            case 'summary':
                file_put_contents($out, json_encode(dpSummary($pdo), $flags));
                break;
            case 'counts':
                file_put_contents($out, json_encode(['tables' => (object)dpCounts($pdo), 'nokey' => dpNoKey($pdo)], $flags));
                break;
            case 'structure':
                file_put_contents($out, json_encode(['tables' => dpStructureAll($pdo)], $flags));
                break;
            case 'schema_sql':
                file_put_contents($out, dpSchemaSql($pdo));
                break;
            case 'inventory':
                file_put_contents($out, json_encode(dpInventory($pdo, (array)($cfg['count_only'] ?? []), (int)($cfg['max'] ?? 200000), (array)($cfg['keys'] ?? [])), $flags | JSON_THROW_ON_ERROR));
                break;
            case 'sql':
                file_put_contents($out, json_encode(dpSqlRun($pdo, (string)($cfg['sql'] ?? '')), $flags | JSON_PARTIAL_OUTPUT_ON_ERROR));
                break;
            case 'import':
                $n = dpCliImport($pdo, (string)($cfg['file'] ?? ''), (bool)($cfg['replace'] ?? false));
                file_put_contents($out, json_encode(['statements' => $n, 'tables' => count(dpTables($pdo))], $flags));
                break;
            case 'dump':
                @unlink($out);
                $s = dpDumpState($pdo, (string)$cfg['db']['name']);
                while (!$s['done']) {
                    dpDumpStep($pdo, $out, $s, microtime(true) + 3600);
                }
                break;
            default:
                throw new RuntimeException('Unknown CLI action: ' . $action);
        }
        echo json_encode(['ok' => true, 'size' => @filesize($out) ?: 0]), PHP_EOL;
        return 0;
    } catch (\Throwable $e) {
        fwrite(STDERR, $e->getMessage() . PHP_EOL);
        return 1;
    }
}
