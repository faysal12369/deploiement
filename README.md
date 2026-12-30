<p align="center"><img src="docs/icon.png" width="96" alt=""></p>

<h1 align="center">Déploiement</h1>

<p align="center">Deploy a PHP + MySQL project from your Windows PC to any server — shared hosting, a VPS, an office server —<br>
sending only what changed, with a backup before every change. No SSH needed.</p>

<p align="center"><img src="docs/screenshots/14_confirm.png" width="860" alt="The Deploy window: files, structure, data, table by table"></p>

---

## Why

Updating a PHP site by hand means copying files by FTP, running SQL by hand in phpMyAdmin, and hoping nothing was
forgotten. I made Déploiement because these updates kept coming, and each one was the same slow, risky routine.
Now a deployment is: **Simulate** (see exactly what would change), then **Deploy**.

## What it does

- **Files** — only the files that differ from the server are sent (SHA-1 compared on both sides). Files you list as
  *kept* (`.env`, `uploads/`…) are never sent, overwritten nor deleted on the server.
- **Structure** — your SQL migrations run once on each server, recorded in a `_deploy_migrations` table. Or, table by
  table, the app makes the server's table like yours: table created, columns and indexes added, columns changed —
  never anything removed, no SQL to write.
- **Data** — for the tables you choose, rows are added or updated, never deleted. Rows are matched by a key
  (a unique index), never by their id; links to other tables are translated by the key of the row they point at.
  Big tables go step by step, and a cut connection resumes where it stopped.
- **Database settings typed in the app** — in the settings of a target; ticked, the app also writes them in the site's own
  config file (`.env`, `wp-config.php`, `config/*.php`…) in the copy it sends. The file on your PC never changes, and no
  config has to be prepared for each server.
- **Safety** — a simulation first, a backup of the server's database and files before every deployment, also saved on your
  PC as one ZIP (if that ZIP fails, nothing is deployed), and the *Backups* tab of the target to go back.
- **Backups of a target** — its whole database (`.sql`), or its database and its files (`.zip`), exported to your PC
  and restored on this target or another one. See below.
- **Files of a target** — your PC on the left, the server on the right, in the same folder, with a mark on what differs.
  Send or bring files with the arrows or by dragging them. Folders, search, sorting, multiple selection, rename, move, a
  bin; a file replaced on your PC goes to the Recycle Bin.
- **Transports** — FTP, FTPES, FTPS, SFTP, a Windows folder or network share, or an agent placed by hand.
- **More** — compare the databases of your PC and a server, run SQL on a server, clone a server to your PC,
  install a project on an empty server, send the code to a GitHub branch after a deployment, e-mail alerts when a
  server stops answering. English and French.

## How it works

The app places one small PHP file, the **agent** ([`assets/agent/deploy-agent.php`](assets/agent/deploy-agent.php)),
in the project folder on the server, under a random name. It obeys only the app: every request carries a secret key,
stored encrypted on your PC (Windows DPAPI). Everything happens on the server itself, so its database never has to
accept outside connections. The agent updates itself when the app brings a newer one.

<p align="center"><img src="docs/screenshots/09_report.png" width="860" alt="A simulation: files, migrations, rows"></p>

## Backups: export and restore

The backup is that of the **target** (the site: its database and its files), never of Déploiement itself.

<p align="center"><img src="docs/screenshots/21_backups.png" width="860" alt="The backups of a target: the last one, the exports, the history"></p>

- **Export** — the target is only read. `CIBLE_BACKUP_<date>.zip` holds `database/database.sql`,
  `database/database_info.json`, `files/…`, `manifest.json` and `checksums.txt`; the `.sql` alone can be loaded with
  any MySQL client. ("Cible" is French for target.)
- **Left out**, and listed in the manifest: the agent and its private folder, `.git`, former backups, caches and logs (a
  list you can edit), links, and the files that hold passwords (`.env`, `wp-config.php`…).
- **Restore** — choose the backup and the target; the archive is checked on your PC and again on the server (checksums,
  paths, SQL); the page shows the tables and files that would change; then you type the name of the target. Database
  and files, database only, or files only. Files that differ and tables that are not in the backup are kept unless you
  choose otherwise.
- **Recovery point** — made on the target before anything changes. If a step fails it is put back; if the connection is
  cut, the page of the target offers it. A finished restoration can be undone.

<p align="center">
<img src="docs/screenshots/23_restore.png" width="420" alt="What a restoration would change">
<img src="docs/screenshots/22_files.png" width="420" alt="The files of this PC next to those of the target">
</p>

## Video guide

A 90-second tour of the real app on a made-up shop: [English](docs/guide-en.mp4) · [Français](docs/guide-fr.mp4).

## Try it with the example

[`example/`](example) holds a tiny made-up recipe blog (PHP + MySQL) and its project file
[`recipe-blog.deploy.json`](example/recipe-blog.deploy.json): import it with **Import a project…** and deploy it to a
local folder served by XAMPP. See [`example/README.md`](example/README.md).

## Build

Windows 10 or 11, [Flutter](https://docs.flutter.dev/get-started/install/windows/desktop) 3.44 or later with the
Visual Studio "Desktop development with C++" workload.

```bash
flutter pub get
flutter build windows --release
```

The app is in `build\windows\x64\runner\Release\Deploiement.exe` (copy the whole folder).
To use it you need nothing else for sending files; PHP 8.0 or later on the PC (XAMPP, Laragon, Wamp — found automatically) for
what touches the local database; Git for Windows for the GitHub part.

## Tests

`flutter test --update-goldens` (the screen tests write their captures in `test/captures`; they are not kept in Git). Most tests run alone; the end-to-end ones deploy to folders served by a local XAMPP (Apache and
MySQL started, installed in `C:\xampp8`) and remove what they created at the end. To keep them away from your own sites,
give them a web root and a MySQL of their own: `DEPLOY_TEST_HTDOCS` and `DEPLOY_TEST_MYSQL`, see
[`test/support.dart`](test/support.dart).
The video guide is made from the screens of `test/generic_test.dart`, see [`tool/video`](tool/video/make_videos.ps1).

## Screens

<p align="center">
<img src="docs/screenshots/02_overview.png" width="420" alt="Overview">
<img src="docs/screenshots/15_sending.png" width="420" alt="A deployment under way: stages, size, speed, time left">
<img src="docs/screenshots/16_result.png" width="420" alt="Result of a deployment">
<img src="docs/screenshots/20_dark.png" width="420" alt="Dark theme">
<img src="docs/screenshots/24_settings.png" width="420" alt="Settings of a target: sending the files, database, config file of the site">
</p>

---

## En français

**Déploiement** envoie un projet PHP + MySQL de votre PC Windows vers n'importe quel serveur (hébergement
mutualisé, VPS, serveur du bureau) : seulement ce qui a changé, avec une sauvegarde avant chaque changement, sans SSH.
Une simulation montre d'abord tout ce qui changerait (fichiers, migrations, structure et données des tables choisies),
puis **Déployer** l'envoie. Pour chaque table : sa structure seule, ou aussi ses données (lignes ajoutées ou mises à
jour, jamais supprimées, reconnues par leur clé, jamais par leur id). L'onglet **Sauvegardes** d'une cible exporte sa
base (`.sql`) ou sa base et ses fichiers (`.zip`) sur votre PC et les restaure, avec contrôle, aperçu, point de reprise et
annulation ; l'onglet **Fichiers** montre ce PC et la cible côte à côte. Les paramètres de la base se tapent dans les
réglages de la cible : l'appli peut les écrire elle-même dans le fichier de config du site. Avant chaque déploiement, la
version en ligne est aussi enregistrée sur votre PC en un seul ZIP. Vidéo : [français](docs/guide-fr.mp4).
Pour essayer : [`example/`](example).

## License

[MIT](LICENSE) — © 2026 [faysal12369](https://github.com/faysal12369)
