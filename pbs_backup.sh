#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Root Permission Check
# -----------------------------------------------------------------------------
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: This script must be run as root." >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Load Environment Configuration
# -----------------------------------------------------------------------------
ENV_FILE="/opt/plex-pbs-backup-restore/pbs_media_stack.env"
if [[ ! -f "$ENV_FILE" ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: Configuration file $ENV_FILE not found." >&2
    exit 1
fi

# shellcheck source=/dev/null
set -a
. "$ENV_FILE"
set +a

PBS_NAMESPACE="${PBS_NAMESPACE:-pve-server}"
PBS_LOG="${PBS_LOG:-info}"

# -----------------------------------------------------------------------------
# Dependency Check (Distro-native only)
# -----------------------------------------------------------------------------
if ! command -v proxmox-backup-client >/dev/null 2>&1; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: 'proxmox-backup-client' is not installed." >&2
    exit 1
fi

if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Installing missing prerequisite: sqlite3..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y --no-install-recommends sqlite3
fi

# -----------------------------------------------------------------------------
# Parse Arguments & Dry-Run Flag
# -----------------------------------------------------------------------------
DRY_RUN=0

for arg in "$@"; do
    case "$arg" in
        --dry-run|-n)
            DRY_RUN=1
            ;;
        --help|-h)
            echo "Usage: $0 [--dry-run|-n]"
            echo "  --dry-run, -n    Simulate backup, verify DBs, and pass --dry-run to proxmox-backup-client"
            exit 0
            ;;
    esac
done

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "================================================================"
    echo "    *** PBS CLIENT DRY-RUN MODE (NO DATA COMMITTED) ***        "
    echo "================================================================"
fi

# -----------------------------------------------------------------------------
# Paths
# -----------------------------------------------------------------------------
export LD_LIBRARY_PATH="/usr/lib/plexmediaserver/lib:${LD_LIBRARY_PATH:-}"
PLEX_SQLITE="/usr/lib/plexmediaserver/Plex SQLite"
PLEX_DATA="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
DB_DIR="$PLEX_DATA/Plug-in Support/Databases"

STAGE_DIR="/var/tmp/media_stack_backup"
STAGE_PLEX_DB="$STAGE_DIR/plex_db"
STAGE_OMBI="$STAGE_DIR/ombi"
STAGE_TAUTULLI="$STAGE_DIR/tautulli"
STAGE_SYSTEM="$STAGE_DIR/system_config"

cleanup() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Cleaning staging area and ensuring services run..."
    if [[ "$DRY_RUN" -eq 0 ]]; then
        systemctl start ombi 2>/dev/null || true
        systemctl start tautulli 2>/dev/null || true
    fi
    rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

if [[ ! -x "$PLEX_SQLITE" ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: Plex SQLite binary not found at $PLEX_SQLITE" >&2
    exit 1
fi

mkdir -p "$STAGE_PLEX_DB" "$STAGE_OMBI" "$STAGE_TAUTULLI" \
         "$STAGE_SYSTEM/systemd" "$STAGE_SYSTEM/opt" \
         "$STAGE_SYSTEM/cron" "$STAGE_SYSTEM/motd"

# -----------------------------------------------------------------------------
# 1. Capture Exact Application Versions for Disaster Recovery Pinning
# -----------------------------------------------------------------------------
echo "[$(date +'%Y-%m-%d %H:%M:%S')] Capturing application version manifest..."
PLEX_VER=$(dpkg-query -W -f='${Version}' plexmediaserver 2>/dev/null || echo "unknown")
TAUTULLI_COMMIT=$(git -C /opt/Tautulli rev-parse HEAD 2>/dev/null || echo "master")
OMBI_VER="latest"
if [[ -f "/opt/Ombi/Ombi" ]]; then
    OMBI_VER=$(/opt/Ombi/Ombi --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || echo "latest")
fi

cat << EOF > "$STAGE_SYSTEM/version_manifest.json"
{
  "plex_version": "$PLEX_VER",
  "tautulli_commit": "$TAUTULLI_COMMIT",
  "ombi_version": "$OMBI_VER",
  "backup_epoch": $(date +%s)
}
EOF

# -----------------------------------------------------------------------------
# 2. Hot SQLite Backup (Plex Zero-Downtime)
# -----------------------------------------------------------------------------
echo "[$(date +'%Y-%m-%d %H:%M:%S')] Hot-backing up Plex SQLite databases..."
for db_name in "com.plexapp.plugins.library.db" "com.plexapp.plugins.library.blobs.db" "com.plexapp.dlna.db"; do
    src_db="$DB_DIR/$db_name"
    dst_db="$STAGE_PLEX_DB/$db_name"
    if [[ -f "$src_db" ]]; then
        "$PLEX_SQLITE" "$src_db" ".timeout 60000" ".backup '$dst_db'"
        if [[ "$("$PLEX_SQLITE" "$dst_db" "PRAGMA integrity_check;")" != "ok" ]]; then
            echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: Database integrity check failed on $db_name" >&2
            exit 1
        fi
        echo "  - Verified integrity: $db_name"
    fi
done

# -----------------------------------------------------------------------------
# 3. Hot SQLite Backup (Tautulli Zero-Downtime)
# -----------------------------------------------------------------------------
if [[ -f "/opt/Tautulli/tautulli.db" ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Hot-backing up Tautulli SQLite database..."
    sqlite3 "/opt/Tautulli/tautulli.db" ".timeout 60000" ".backup '$STAGE_TAUTULLI/tautulli.db'"
    if [[ "$(sqlite3 "$STAGE_TAUTULLI/tautulli.db" "PRAGMA integrity_check;")" != "ok" ]]; then
        echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: Database integrity check failed on Tautulli database" >&2
        exit 1
    fi
    echo "  - Verified integrity: tautulli.db"
fi

# -----------------------------------------------------------------------------
# 4. Stage Ombi, Tautulli Configs, Scripts, Units, and Environment File
# -----------------------------------------------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Simulating staging without service downtime..."
else
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Quiescing Ombi and Tautulli for config staging..."
    systemctl stop ombi 2>/dev/null || true
    systemctl stop tautulli 2>/dev/null || true
fi

# Ombi State
if [[ -d "/etc/Ombi" ]]; then
    cp -a /etc/Ombi/. "$STAGE_OMBI/"
fi

# Tautulli Config & Internal Backups
if [[ -d "/opt/Tautulli" ]]; then
    cp -a /opt/Tautulli/config.ini "$STAGE_TAUTULLI/" 2>/dev/null || true
    if [[ -d "/opt/Tautulli/backups" ]]; then
        cp -a /opt/Tautulli/backups "$STAGE_TAUTULLI/"
    fi
fi

# Systemd Units
cp -a /etc/systemd/system/plexmediaserver* "$STAGE_SYSTEM/systemd/" 2>/dev/null || true
cp -a /etc/systemd/system/ombi* "$STAGE_SYSTEM/systemd/" 2>/dev/null || true
cp -a /etc/systemd/system/tautulli* "$STAGE_SYSTEM/systemd/" 2>/dev/null || true

# Maintenance Scripts & Environment File
cp -a /opt/plex-pbs-backup-restore/pbs_backup.sh "$STAGE_SYSTEM/opt/" 2>/dev/null || true
cp -a /opt/plex-pbs-backup-restore/pbs_restore.sh "$STAGE_SYSTEM/opt/" 2>/dev/null || true
cp -a /opt/plex-pbs-backup-restore/pbs_media_stack.env "$STAGE_SYSTEM/opt/" 2>/dev/null || true

# Cron & MOTD
cp -a /etc/cron.d/pbs-plex-backup "$STAGE_SYSTEM/cron/" 2>/dev/null || true
cp -a /etc/update-motd.d/99-media-restore "$STAGE_SYSTEM/motd/" 2>/dev/null || true
cp -a /etc/profile.d/media-restore-motd.sh "$STAGE_SYSTEM/motd/" 2>/dev/null || true

if [[ "$DRY_RUN" -eq 0 ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Resuming Ombi and Tautulli..."
    systemctl start ombi 2>/dev/null || true
    systemctl start tautulli 2>/dev/null || true
fi

# -----------------------------------------------------------------------------
# 5. Stream Archives to PBS (Archive-Root Relative Excludes)
# -----------------------------------------------------------------------------
EXTRA_FLAGS=()
if [[ "$DRY_RUN" -eq 1 ]]; then
    EXTRA_FLAGS+=(--dry-run true)
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Invoking proxmox-backup-client with --dry-run true..."
else
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Uploading pure application state to PBS..."
fi

proxmox-backup-client backup \
  plex-data.pxar:"$PLEX_DATA" \
  plex-db.pxar:"$STAGE_PLEX_DB" \
  ombi-data.pxar:"$STAGE_OMBI" \
  tautulli-data.pxar:"$STAGE_TAUTULLI" \
  system-config.pxar:"$STAGE_SYSTEM" \
  --exclude "/Cache" \
  --exclude "/Logs" \
  --exclude "/Crash Reports" \
  --exclude "/Plug-in Support/Databases/*.db" \
  --exclude "/Plug-in Support/Databases/*.db-wal" \
  --exclude "/Plug-in Support/Databases/*.db-shm" \
  --repository "$PBS_REPOSITORY" \
  --ns "$PBS_NAMESPACE" \
  ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}

echo "[$(date +'%Y-%m-%d %H:%M:%S')] Backup complete."

