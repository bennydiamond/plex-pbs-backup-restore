# Proxmox Backup Server Media Stack Backup & Disaster Recovery

A zero-downtime backup and bare-metal disaster recovery framework for **Plex Media Server**, **Ombi**, and **Tautulli** streaming into **Proxmox Backup Server (PBS)** via `proxmox-backup-client`.

---

## Key Features

- **Zero-Downtime Hot Backups**: Uses Plex's internal SQLite binary and `sqlite3` CLI online backup API (`.backup`) to snapshot active databases without stopping running media streams.
- **Automated Integrity Checks**: Performs `PRAGMA integrity_check;` before uploading and immediately after downloading snapshots.
- **Granular Multi-Archive Storage**: Separates metadata from SQLite databases into distinct `.pxar` archives (`plex-data`, `plex-db`, `ombi-data`, `tautulli-data`, `system-config`).
- **Archive-Relative Exclusions**: Automatically excludes cache files, crash reports, transcode logs, and unquiesced raw database locks from `plex-data.pxar`.
- **Disaster Recovery & Version Pinning**: Automatically captures exact versions and git commit hashes into `version_manifest.json` at backup time, preventing destructive database schema migrations during bare-metal recovery.
- **PEP 668 Virtualenv Isolation**: Installs Tautulli into a dedicated Python virtual environment (`/opt/Tautulli/venv`) to remain compatible across all modern Debian/Ubuntu LTS releases.
- **Client-Side Simulation**: Full `--dry-run` flag pass-through to `proxmox-backup-client` to verify staging and check manifest mapping without pushing data to the PBS datastore.

---

## Directory & Archive Layout

PBS stores five discrete archives per snapshot:

| Archive Name | Source Path | Contents / Purpose |
| :--- | :--- | :--- |
| `plex-data.pxar` | `/var/lib/plexmediaserver/...` | Media server metadata, artwork, preferences (`Cache/` & `Logs/` excluded). |
| `plex-db.pxar` | `/var/tmp/media_stack_backup/plex_db` | Hot SQLite verified snapshots of library, blobs, and DLNA databases. |
| `ombi-data.pxar` | `/etc/Ombi` | Ombi settings, users, and request SQLite databases. |
| `tautulli-data.pxar`| `/opt/Tautulli` | Pinned Tautulli configuration and hot-snapshotted database. |
| `system-config.pxar`| `/opt`, `/etc/systemd/...`, cron | Systemd service units, maintenance scripts, environment files, and version manifest. |

---

## Installation & Setup

### 1. Place Scripts & Environment File

```bash
mkdir -p /opt
cp opt/pbs_backup.sh opt/pbs_restore.sh /opt/
cp pbs_media_stack.env.example /opt/pbs_media_stack.env

# Restrict permissions to root
chmod 700 /opt/pbs_backup.sh /opt/pbs_restore.sh
chmod 600 /opt/pbs_media_stack.env

# Symlink restore utility globally
ln -sf /opt/pbs_restore.sh /usr/local/sbin/pbs_restore

