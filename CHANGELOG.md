# Changelog

## 1.2.1 — 2026-12-30

- Fixed: on PHP 8.0 (this PC or a server), "PHP Parse error: syntax error, unexpected identifier "o100644"" stopped the
  simulation and the deployment. Since 1.1.0 the agent held a number only PHP 8.1 can read. It runs again on PHP 8.0 and
  later, and a test now checks it.
- The app uses the first PHP of the PC that is recent enough (PATH, XAMPP, Laragon, Wamp), and says which one is too old
  when there is no other.
- Agent version 11. It updates itself at the next simulation or deployment.

## 1.2.0 — 2026-12-30

- **Database settings of a target** typed in the app can also be written in the site's own config file (`.env`,
  `wp-config.php`, `define()`, variables, arrays…) in the copy that is sent. The file of this PC never changes; the
  comparison hides the passwords; a file the app does not understand is refused before anything is sent.
- **Backup on this PC before each deployment**: the version online (files, kept ones and uploads too, and database) as one
  ZIP, ticked in the Deploy window. If it fails, nothing is deployed. Files that hold passwords are not put in it.
- **Files** tab: this PC and the target side by side, in the same folder, with a mark on what differs; arrows or drag
  and drop to send or bring files. Nothing is replaced without asking; on this PC the old file goes to the Recycle Bin.
- **Settings of a target** redrawn: the ways of sending as cards, a button to test the connection and one to test the
  database, each without leaving the page.
- While files are sent: the stages, the size, the speed and the time left.
- Choosing a folder or a file opens the current Windows window instead of the old folder tree.
- A kept file the app writes itself (a config, a file of this target only) is now in the backup made on the target
  before the deployment.

## 1.1.0 — 2026-12-30

- **Backups** tab of a target: export its database (`.sql`) or its database and files (`.zip` with a manifest and
  checksums) to this PC; the target is only read. History with size, tables, files, duration, status and errors; copy,
  check, delete. "Backups" in the side panel lists those of every target.
- **Restore** a `.zip` or `.sql` on any target: checks on the PC and on the server, preview of the tables and files that
  change, database and files / database only / files only, the name of the target typed to confirm. A recovery point is
  made first and put back when a step fails; a finished restoration can be undone.
- **Files** tab of a target: folders, path, back and forward, search, sorting, multiple selection, keyboard, drag and
  drop (also from the Windows Explorer), send, download, rename, move, a bin. Limited to the project folder; files that
  hold passwords are neither shown nor changed.
- New look, the same on every page; each target has an environment (production, staging, test, development).
- At the end of a deployment a window says whether it succeeded, and the taskbar flashes.
- Settings kept outside the program folder are now in `%APPDATA%\Deploiement Public`. Settings of another installation
  (also those of 1.0) are no longer taken over by themselves: the first page offers to copy them.
- Agent version 10. It updates itself at the next test or simulation.

## 1.0.1 — 2026-11-19

- "Save the agent to a file" asks where to save it (the project folder of the server, a USB key…), keeps the name
  the app calls it by, and says where it is. It never fails silently any more: on a PC where the program sits in a
  folder Windows protects (Program Files, a protected Desktop), the working folder moves to
  `%LOCALAPPDATA%\Deploiement\work`.
- Tables: one control per table, Nothing / Structure / Structure + data, and "All tables:" in the Deploy window.
- A server whose database was deleted: Test says so, Deploy refuses, More › Install… creates the database and copies
  one into it.
- GitHub: the address of a page of the repository (…/branches, …/tree/…) is turned into the repository address; a
  410 or 404 is explained as a wrong address, not as "GitHub cannot be reached".

## 1.0.0 — 2026-11-18

First public version.

- Projects and targets: shared hosting, VPS or office server, by FTP, FTPES, FTPS, SFTP, a Windows folder or network
  share, or an agent placed by hand. Projects saved by themselves, exported and imported as `.deploy.json` (without
  passwords nor keys).
- Simulation: files that differ (with the lines that change), migrations to run, structure and data of the chosen
  tables, both databases side by side; saved as a web page.
- Deployment: files, structure (SQL migrations, or table by table: created, columns and indexes added, columns
  changed, nothing removed), data (rows added or updated, never deleted, matched by key, links translated by key),
  chosen at each deployment, table by table. A backup of the server before every change; restore in one click.
- Big tables sent step by step; a cut connection resumes where it stopped; FTP in binary mode, retried when the
  transfer port does not answer.
- Compare the databases of this PC and a server, SQL console on a server, clone a server to this PC, install a
  project on an empty server, GitHub branch after a deployment, e-mail alerts when a server stops answering.
- English and French, light and dark theme.
