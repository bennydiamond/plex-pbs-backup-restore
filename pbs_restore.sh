#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Root Permission Check
# -----------------------------------------------------------------------------
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "ERROR: This script must be run as root." >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Load / Bootstrap Environment Configuration
# -----------------------------------------------------------------------------
ENV_FILE="/opt/plex-pbs-backup-restore/pbs_media_stack.env"
if [[ -f "$ENV_FILE" ]]; then
    # shellcheck source=/dev/null
    set -a
    . "$ENV_FILE"
    set +a
else
    if [[ -z "${PBS_REPOSITORY:-}" || -z "${PBS_PASSWORD:-}" ]]; then
        echo "Configuration file $ENV_FILE not found. Entering initial setup:"
        read -rp "Enter PBS Repository (e.g. user@pbs@IP:Datastore): " PBS_REPOSITORY
        read -rsp "Enter PBS Password: " PBS_PASSWORD
        echo ""
        read -rp "Enter PBS Fingerprint: " PBS_FINGERPRINT
        read -rp "Enter PBS Namespace [default: pve-server]: " PBS_NAMESPACE_INPUT
        PBS_NAMESPACE="${PBS_NAMESPACE_INPUT:-pve-server}"
        PBS_LOG="info"
        export PBS_REPOSITORY PBS_PASSWORD PBS_FINGERPRINT PBS_NAMESPACE PBS_LOG

        cat << EOF > "$ENV_FILE"
PBS_PASSWORD="$PBS_PASSWORD"
PBS_FINGERPRINT="$PBS_FINGERPRINT"
PBS_LOG="info"
PBS_REPOSITORY="$PBS_REPOSITORY"
PBS_NAMESPACE="$PBS_NAMESPACE"
EOF
        chmod 600 "$ENV_FILE"
        echo "Saved credentials to $ENV_FILE"
    fi
fi

PBS_NAMESPACE="${PBS_NAMESPACE:-pve-server}"
PBS_LOG="${PBS_LOG:-info}"

# -----------------------------------------------------------------------------
# Pre-Flight Check: Ensure PBS client exists
# -----------------------------------------------------------------------------
if ! command -v proxmox-backup-client >/dev/null 2>&1; then
    echo "ERROR: 'proxmox-backup-client' is required to restore from PBS." >&2
    echo "Please install proxmox-backup-client on this system first." >&2
    exit 1
fi

PLEX_DATA="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
DB_DIR="$PLEX_DATA/Plug-in Support/Databases"
OMBI_DIR="/etc/Ombi"
TAUTULLI_DIR="/opt/Tautulli"
STAGE_DIR="/var/tmp/media_restore_staging"

cleanup() {
    rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# CLI Arguments Parsing (-y, --mode, snapshot)
# -----------------------------------------------------------------------------
AUTO_CONFIRM=0
RESTORE_MODE=""
SNAPSHOT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -y|--yes)
            AUTO_CONFIRM=1
            shift
            ;;
        --mode|-m)
            RESTORE_MODE="$2"
            shift 2
            ;;
        host/*|ct/*|vm/*)
            SNAPSHOT="$1"
            shift
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [snapshot_id] [-y|--yes] [--mode quick|full]"
            exit 1
            ;;
    esac
done

echo "================================================================="
echo "   Media Stack Disaster Recovery & Auto-Provisioning"
echo "================================================================="

# Auto-install jq if missing for snapshot resolution
if ! command -v jq >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y --no-install-recommends jq
fi

# Resolve snapshot
if [[ -z "$SNAPSHOT" ]]; then
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] Querying PBS for latest snapshot..."
    SNAPSHOT=$(proxmox-backup-client snapshot list --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE" --output-format json \
      | jq -r 'sort_by(."backup-time") | last | ."backup-type" + "/" + ."backup-id" + "/" + (."backup-time" | todateiso8601)')
fi

if [[ -z "$SNAPSHOT" || "$SNAPSHOT" == "null" ]]; then
    echo "ERROR: Unable to resolve a valid backup snapshot from PBS." >&2
    exit 1
fi

echo "Target Snapshot: $SNAPSHOT"

# Determine restoration mode
if [[ -z "$RESTORE_MODE" ]]; then
    echo ""
    echo "Select restoration mode:"
    echo "  1) Quick Repair (Restore Plex Databases ONLY to current system)"
    echo "  2) Full Bare-Metal Reinstall & Restore (Install packages + restore data)"
    read -rp "Option [1 or 2]: " OPT_CHOICE
    case "$OPT_CHOICE" in
        1) RESTORE_MODE="quick" ;;
        2) RESTORE_MODE="full" ;;
        *) echo "Invalid option. Aborting."; exit 1 ;;
    esac
fi

case "$RESTORE_MODE" in
    quick|1)
        if [[ "$AUTO_CONFIRM" -eq 0 ]]; then
            read -rp "Stop Plex and restore verified databases from PBS? [y/N]: " CONFIRM
            [[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
        fi

        echo "Stopping Plex Media Server..."
        systemctl stop plexmediaserver 2>/dev/null || true

        mkdir -p "$STAGE_DIR/plex_db"

        echo "Downloading database archive from PBS..."
        proxmox-backup-client restore "$SNAPSHOT" plex-db.pxar "$STAGE_DIR/plex_db" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        # Guard: Ensure archive is not empty before touching production DBs
        if ! compgen -G "$STAGE_DIR/plex_db/*.db" > /dev/null; then
            echo "ERROR: No database files found in restored archive — aborting before touching production DBs." >&2
            systemctl start plexmediaserver 2>/dev/null || true
            exit 1
        fi

        if [[ ! -f "$STAGE_DIR/plex_db/com.plexapp.plugins.library.db" ]]; then
            echo "ERROR: Core library database (com.plexapp.plugins.library.db) missing from archive — aborting." >&2
            systemctl start plexmediaserver 2>/dev/null || true
            exit 1
        fi

        echo "Verifying integrity of restored databases..."
        for db in "$STAGE_DIR/plex_db"/*.db; do
            if [[ -f "$db" ]]; then
                if [[ "$(sqlite3 "$db" "PRAGMA integrity_check;")" != "ok" ]]; then
                    echo "ERROR: Database integrity check failed on restored file: $(basename "$db")" >&2
                    systemctl start plexmediaserver 2>/dev/null || true
                    exit 1
                fi
                echo "  - Verified integrity: $(basename "$db")"
            fi
        done

        mkdir -p "$DB_DIR/pre_restore_backup"
        mv "$DB_DIR"/*.db* "$DB_DIR/pre_restore_backup/" 2>/dev/null || true

        echo "Placing databases and assigning permissions..."
        cp -a "$STAGE_DIR/plex_db"/*.db "$DB_DIR/"
        chown -R plex:plex "$DB_DIR"

        echo "Starting Plex Media Server..."
        systemctl start plexmediaserver
        echo "Plex database restoration complete!"
        ;;

    full|2)
        if [[ "$AUTO_CONFIRM" -eq 0 ]]; then
            read -rp "This will provision/reinstall Plex, Ombi, Tautulli and overwrite configs. Continue? [y/N]: " CONFIRM
            [[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
        fi

        echo ">>> Step 1/6: Installing Base System Prerequisites..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y curl wget git sqlite3 gpg ca-certificates python3 python3-venv python3-pip

        echo ">>> Step 2/6: Restoring System Configurations & Version Manifest..."
        mkdir -p "$STAGE_DIR/system_config"
        proxmox-backup-client restore "$SNAPSHOT" system-config.pxar "$STAGE_DIR/system_config" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        PINNED_TAUTULLI_COMMIT="master"
        PINNED_OMBI_VER="latest"
        if [[ -f "$STAGE_DIR/system_config/version_manifest.json" ]]; then
            PINNED_TAUTULLI_COMMIT=$(jq -r '.tautulli_commit // "master"' "$STAGE_DIR/system_config/version_manifest.json")
            PINNED_OMBI_VER=$(jq -r '.ombi_version // "latest"' "$STAGE_DIR/system_config/version_manifest.json")
            echo "Manifest detected: Pinned Tautulli=$PINNED_TAUTULLI_COMMIT, Ombi=$PINNED_OMBI_VER"
        fi

        echo ">>> Step 3/6: Installing Plex Media Server..."
        if ! command -v plexmediaserver &>/dev/null; then
            mkdir -p /etc/apt/keyrings
            wget -qO- https://downloads.plex.tv/plex-keys/PlexSign.key | gpg --dearmor -o /etc/apt/keyrings/plexmediaserver.gpg --yes
            echo "deb [signed-by=/etc/apt/keyrings/plexmediaserver.gpg] https://downloads.plex.tv/repo/deb public main" > /etc/apt/sources.list.d/plexmediaserver.list
            apt-get update
            apt-get install -y plexmediaserver
        fi
        systemctl stop plexmediaserver 2>/dev/null || true

        echo ">>> Step 4/6: Installing Ombi..."
        id -u ombi &>/dev/null || useradd -r -M -s /usr/sbin/nologin ombi
        mkdir -p /opt/Ombi /etc/Ombi

        if [[ ! -f "/opt/Ombi/Ombi" ]]; then
            OMBI_URL=""
            if [[ "$PINNED_OMBI_VER" != "latest" && "$PINNED_OMBI_VER" != "unknown" ]]; then
                CLEAN_TAG="${PINNED_OMBI_VER#v}"
                OMBI_URL="https://github.com/Ombi-app/Ombi/releases/download/v${CLEAN_TAG}/linux-x64.tar.gz"
            else
                OMBI_URL=$(curl -sSL https://api.github.com/repos/Ombi-app/Ombi/releases/latest | jq -r '.assets[]? | select(.name=="linux-x64.tar.gz") | .browser_download_url' || true)
            fi

            if [[ -z "$OMBI_URL" || "$OMBI_URL" == "null" ]]; then
                echo "WARNING: Pinned or API download URL unavailable. Falling back to canonical latest release..."
                OMBI_URL="https://github.com/Ombi-app/Ombi/releases/latest/download/linux-x64.tar.gz"
            fi

            echo "Downloading Ombi from: $OMBI_URL"
            if ! wget -qO /tmp/ombi.tar.gz "$OMBI_URL"; then
                echo "ERROR: Failed to download Ombi package from $OMBI_URL" >&2
                exit 1
            fi

            tar -xzf /tmp/ombi.tar.gz -C /opt/Ombi/
            rm -f /tmp/ombi.tar.gz
            chmod +x /opt/Ombi/Ombi
            chown -R ombi:nogroup /opt/Ombi
        fi
        systemctl stop ombi 2>/dev/null || true

        echo ">>> Step 5/6: Installing Tautulli & Isolated Python Virtual Environment..."
        id -u tautulli &>/dev/null || useradd --system --no-create-home --user-group -s /usr/sbin/nologin tautulli
        if [[ ! -d "/opt/Tautulli" ]]; then
            git clone https://github.com/Tautulli/Tautulli.git /opt/Tautulli
        fi

        if [[ "$PINNED_TAUTULLI_COMMIT" != "master" ]]; then
            if ! git -C /opt/Tautulli checkout "$PINNED_TAUTULLI_COMMIT" 2>/dev/null; then
                echo "WARNING: Could not check out pinned commit $PINNED_TAUTULLI_COMMIT; continuing with current HEAD." >&2
            fi
        fi

        python3 -m venv /opt/Tautulli/venv
        /opt/Tautulli/venv/bin/pip install --upgrade pip
        if [[ -f "/opt/Tautulli/requirements.txt" ]]; then
            echo "Installing requirements into /opt/Tautulli/venv..."
            /opt/Tautulli/venv/bin/pip install --no-cache-dir -r /opt/Tautulli/requirements.txt
        fi
        systemctl stop tautulli 2>/dev/null || true

        echo ">>> Step 6/6: Restoring Data Archives from PBS..."
        mkdir -p "$STAGE_DIR" "$PLEX_DATA" "$OMBI_DIR" "$TAUTULLI_DIR"

        # 1. Plex metadata and preferences
        echo "Restoring Plex metadata and preferences..."
        proxmox-backup-client restore "$SNAPSHOT" plex-data.pxar "$PLEX_DATA" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        # 2. Plex verified databases
        echo "Restoring verified Plex databases..."
        mkdir -p "$STAGE_DIR/plex_db" "$DB_DIR"
        proxmox-backup-client restore "$SNAPSHOT" plex-db.pxar "$STAGE_DIR/plex_db" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        if ! compgen -G "$STAGE_DIR/plex_db/*.db" > /dev/null; then
            echo "ERROR: No database files found in restored plex-db.pxar archive." >&2
            exit 1
        fi

        for db in "$STAGE_DIR/plex_db"/*.db; do
            if [[ -f "$db" ]]; then
                if [[ "$(sqlite3 "$db" "PRAGMA integrity_check;")" != "ok" ]]; then
                    echo "ERROR: Integrity check failed on restored DB: $(basename "$db")" >&2
                    exit 1
                fi
            fi
        done
        cp -a "$STAGE_DIR/plex_db"/*.db "$DB_DIR/"

        # 3. Ombi configuration and databases
        echo "Restoring Ombi storage..."
        proxmox-backup-client restore "$SNAPSHOT" ombi-data.pxar "$OMBI_DIR" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        # 4. Tautulli database and config
        echo "Restoring Tautulli configuration and database..."
        proxmox-backup-client restore "$SNAPSHOT" tautulli-data.pxar "$TAUTULLI_DIR" --repository "$PBS_REPOSITORY" --ns "$PBS_NAMESPACE"

        if [[ -f "$TAUTULLI_DIR/tautulli.db" ]]; then
            if [[ "$(sqlite3 "$TAUTULLI_DIR/tautulli.db" "PRAGMA integrity_check;")" != "ok" ]]; then
                echo "ERROR: Integrity check failed on restored tautulli.db" >&2
                exit 1
            fi
        fi

        # 5. Schema Migration Protection: Safety copies before boot
        echo "Creating post-restore safety copies before service boot..."
        mkdir -p "$DB_DIR/pre_migration_backup" "$TAUTULLI_DIR/pre_migration_backup"
        cp -a "$DB_DIR"/*.db "$DB_DIR/pre_migration_backup/" 2>/dev/null || true
        cp -a "$TAUTULLI_DIR"/tautulli.db* "$TAUTULLI_DIR/pre_migration_backup/" 2>/dev/null || true

        # 6. Apply systemd units, scripts, environment file, cron, and MOTD
        if [[ -d "$STAGE_DIR/system_config/systemd" ]]; then
            cp -a "$STAGE_DIR/system_config/systemd"/* /etc/systemd/system/ 2>/dev/null || true
        fi

        if [[ ! -f "/etc/systemd/system/ombi.service" ]]; then
            cat << 'SVCEOF' > /etc/systemd/system/ombi.service
[Unit]
Description=Ombi - Media Request System
After=network-online.target

[Service]
User=ombi
Group=nogroup
WorkingDirectory=/opt/Ombi/
ExecStart=/opt/Ombi/Ombi --storage /etc/Ombi/
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
SVCEOF
        fi

        cat << 'SVCEOF' > /etc/systemd/system/tautulli.service
[Unit]
Description=Tautulli - Plex Media Server Monitoring
Wants=network-online.target
After=network-online.target plexmediaserver.service

[Service]
Type=simple
User=tautulli
Group=tautulli
ExecStart=/opt/Tautulli/venv/bin/python3 /opt/Tautulli/Tautulli.py --config /opt/Tautulli/config.ini --datadir /opt/Tautulli --nolaunch
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
SVCEOF

        if [[ -d "$STAGE_DIR/system_config/opt" ]]; then
            cp -a "$STAGE_DIR/system_config/opt"/* /opt/ 2>/dev/null || true
            [[ -f "/opt/pbs_backup.sh" ]] && chmod 700 /opt/pbs_backup.sh
            [[ -f "/opt/pbs_restore.sh" ]] && chmod 700 /opt/pbs_restore.sh
            [[ -f "/opt/pbs_media_stack.env" ]] && chmod 600 /opt/pbs_media_stack.env
            ln -sf /opt/pbs_restore.sh /usr/local/sbin/pbs_restore
            ln -sf /opt/pbs_restore.sh /usr/local/sbin/media-stack-restore
        fi

        if [[ -d "$STAGE_DIR/system_config/cron" ]]; then
            cp -a "$STAGE_DIR/system_config/cron"/* /etc/cron.d/ 2>/dev/null || true
        fi

        if [[ -d "$STAGE_DIR/system_config/motd" ]]; then
            cp -a "$STAGE_DIR/system_config/motd"/* /etc/update-motd.d/ 2>/dev/null || true
            cp -a "$STAGE_DIR/system_config/motd"/media-restore-motd.sh /etc/profile.d/ 2>/dev/null || true
            chmod +x /etc/update-motd.d/* 2>/dev/null || true
        fi

        echo "Setting file permissions & starting services..."
        chown -R plex:plex "/var/lib/plexmediaserver"
        chown -R ombi:nogroup "/opt/Ombi" "/etc/Ombi"
        chown -R tautulli:tautulli "/opt/Tautulli"

        systemctl daemon-reload
        systemctl enable --now plexmediaserver ombi tautulli

        echo "================================================================="
        echo " Full Stack Restoration & Package Provisioning Complete!"
        echo "================================================================="
        ;;

    *)
        echo "Invalid restore mode: $RESTORE_MODE"
        exit 1
        ;;
esac

