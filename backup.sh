#!/usr/bin/env bash
#
# openhabian Backup Script
# Backup various services to NAS via SMB/CIFS
#
# Usage: sudo ./backup.sh [service]
#   service: openhab|opentodo|paperless|grafana|influxdb|pihole|phoscon|all (default)

set -euo pipefail

# Ensure sbin directories are in PATH (cron has minimal PATH)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ============ CONFIGURATION ============

NAS_SHARE="//ds418.local/homes/heiko/Backup/openhabian/Script"
MOUNT_POINT="/home/heiko/NAS/openhabianbackup"
CREDENTIALS_FILE="/etc/openhabian-backup/nas-credentials"
LOG_FILE="/var/log/openhabian-backup.log"
BACKUP_RETENTION_DAYS=30

# Timestamp for this backup run
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="${MOUNT_POINT}/backup_${TIMESTAMP}"

# ============ FUNCTIONS ============

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

check_requirements() {
    log "Checking requirements..."
    
    if [[ $EUID -ne 0 ]]; then
        log "ERROR: This script must be run as root (use sudo)"
        exit 1
    fi
    
    if ! command -v mount.cifs &> /dev/null; then
        log "ERROR: cifs-utils is not installed. Install with: apt install cifs-utils"
        exit 1
    fi
    
    if [[ ! -f "$CREDENTIALS_FILE" ]]; then
        log "ERROR: Credentials file not found at $CREDENTIALS_FILE"
        log "Please create it with:"
        log "  sudo mkdir -p /etc/openhabian-backup"
        log "  sudo nano $CREDENTIALS_FILE"
        log "  Content:"
        log "    username=heiko"
        log "    password=YOUR_NAS_PASSWORD"
        log "  Then: sudo chmod 600 $CREDENTIALS_FILE"
        exit 1
    fi
    
    log "Requirements OK"
}

mount_nas() {
    log "Mounting NAS share $NAS_SHARE..."
    
    if mountpoint -q "$MOUNT_POINT"; then
        log "NAS already mounted at $MOUNT_POINT"
        return 0
    fi
    
    mkdir -p "$MOUNT_POINT"
    
    # Try SMB versions in order: 3.0, 2.1, 2.0, 1.0
    local versions="3.0 2.1 2.0 1.0"
    local vers
    
    for vers in $versions; do
        log "  Trying SMB version $vers..."
        if mount -t cifs "$NAS_SHARE" "$MOUNT_POINT" \
            -o "credentials=$CREDENTIALS_FILE,vers=$vers,uid=$(id -u),gid=$(id -g)" 2>/dev/null; then
            log "NAS mounted successfully with SMB $vers"
            return 0
        fi
    done
    
    log "ERROR: Failed to mount NAS with all SMB versions (tried: $versions)"
    log "Please check:"
    log "  1. NAS is reachable: ping ds418.local"
    log "  2. SMB is enabled on NAS (Control Panel > File Services > SMB)"
    log "  3. Credentials are correct"
    return 1
}

umount_nas() {
    log "Unmounting NAS..."
    
    if mountpoint -q "$MOUNT_POINT"; then
        umount "$MOUNT_POINT"
        log "NAS unmounted"
    fi
}

cleanup() {
    umount_nas
}

trap cleanup EXIT

create_backup_dir() {
    log "Creating backup directory: $BACKUP_DIR"
    mkdir -p "$BACKUP_DIR"
}

# rsync wrapper: tolerate exit code 24 (files vanished during transfer)
rsync_backup() {
    rsync -a "$@" || {
        local code=$?
        if [[ $code -eq 24 ]]; then
            log "  WARNING: Some files changed during backup (rsync code 24), continuing..."
            return 0
        else
            log "  ERROR: rsync failed with code $code"
            return $code
        fi
    }
}

write_restore_note() {
    local target_dir=$1
    mkdir -p "$target_dir"
    cat > "$target_dir/RESTORE.txt"
}

# Create a tar.gz archive of a directory, preserving permissions.
# Usage: create_tar_backup <source_dir> <target_dir> <archive_name> [extra tar opts]
create_tar_backup() {
    local source_dir=$1
    local target_dir=$2
    local target_name=$3
    shift 3
    mkdir -p "$target_dir"
    log "  Creating archive: $target_name.tar.gz"
    tar czf "$target_dir/$target_name.tar.gz" -C / "$@" "${source_dir#/}" || \
        log "  WARNING: Failed to create archive for $source_dir"
}

backup_openhab() {
    log "Backing up openHAB..."
    mkdir -p "$BACKUP_DIR/openhab"
    
    # openHAB configuration and data
    local dirs=("/etc/openhab" "/var/lib/openhab" "/opt/openhab")
    
    for dir in "${dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            log "  Backing up $dir"
            local name
            name=$(echo "$dir" | sed 's|^/||; s|/|-|g')
            create_tar_backup "$dir" "$BACKUP_DIR/openhab" "$name" --exclude='*.log'
        else
            log "  WARNING: $dir not found, skipping"
        fi
    done
    
    # openHAB backup via openhab-cli if available
    if command -v openhab-cli &> /dev/null; then
        log "  Creating openHAB backup via CLI..."
        openhab-cli backup --backup /tmp/openhab_backup.zip || log "  WARNING: openHAB CLI backup failed"
        if [[ -f /tmp/openhab_backup.zip ]]; then
            mv /tmp/openhab_backup.zip "$BACKUP_DIR/openhab/"
        fi
    fi
    
    write_restore_note "$BACKUP_DIR/openhab" <<'EOF'
openHAB Restore
===============

Option A - CLI Backup (openhab_backup.zip):
  openhab-cli restore --backup openhab_backup.zip

Option B - Archive (Permissions bleiben erhalten):
  1. Stoppe openHAB: sudo systemctl stop openhab
  2. tar xzf etc-openhab.tar.gz -C /
  3. tar xzf var-lib-openhab.tar.gz -C /
  4. Starte openHAB: sudo systemctl start openhab
EOF
}

backup_docker_service() {
    local service_name=$1
    local compose_dir=$2
    
    log "Backing up Docker service: $service_name"
    
    if [[ ! -d "$compose_dir" ]]; then
        log "  WARNING: $compose_dir not found, skipping"
        return 0
    fi
    
    mkdir -p "$BACKUP_DIR/$service_name/config" "$BACKUP_DIR/$service_name/volumes"
    
    # Backup only docker-compose and env files (not the full source tree)
    log "  [$service_name] Copying config files..."
    find "$compose_dir" -maxdepth 1 -type f \( \
        -name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' -o \
        -name 'compose*.yml' -o -name 'compose*.yaml' -o \
        -name '.env' -o -name '.env.*' -o -name '*.env' -o \
        -name 'Dockerfile*' \
    \) -exec cp -a {} "$BACKUP_DIR/$service_name/config/" \;
    log "  [$service_name] Config files copied, finding containers..."
    
    # Find running containers of this compose project
    local project
    project=$(basename "$compose_dir" | tr '[:upper:]' '[:lower:]')
    local containers
    containers=$(docker ps -q --filter "label=com.docker.compose.project=$project" 2>/dev/null)
    
    if [[ -z "$containers" ]]; then
        containers=$(docker ps -q --filter "name=^/${service_name}" 2>/dev/null)
    fi
    log "  [$service_name] Found containers: ${containers:-none}"
    
    if [[ -z "$containers" ]]; then
        log "  WARNING: No running containers found for '$service_name', skipping volumes"
        return 0
    fi
    
    # Backup all mounts (named volumes and bind mounts) of each container
    local cid
    for cid in $containers; do
        local mounts
        mounts=$(docker inspect "$cid" --format '{{ range .Mounts }}{{ .Type }}|{{ .Name }}|{{ .Source }}{{ "\n" }}{{ end }}' 2>/dev/null)
        
        local type name source
        while IFS='|' read -r type name source; do
            [[ -z "$type" ]] && continue
            if [[ "$type" == "volume" && -n "$name" ]]; then
                log "  Backing up Docker volume: $name"
                docker run --rm -v "$name:/data:ro" -v "$BACKUP_DIR/$service_name/volumes:/backup" \
                    alpine tar czf "/backup/${name}.tar.gz" -C /data . 2>/dev/null || \
                    log "  WARNING: Failed to backup volume $name"
            elif [[ "$type" == "bind" && -n "$source" && -d "$source" ]]; then
                log "  Backing up bind mount: $source"
                local safe_name
                safe_name=$(echo "$source" | sed 's|^/||; s|/|_|g')
                create_tar_backup "$source" "$BACKUP_DIR/$service_name/volumes" "$safe_name"
            fi
        done <<< "$mounts"
    done
    
    write_restore_note "$BACKUP_DIR/$service_name" <<EOF
$service_name Restore
=====================

1. Config:
   Kopiere config/ nach $compose_dir/

2. Volumes (in volumes/):
   - .tar.gz Dateien: docker volume create <name>, dann:
     docker run --rm -v <name>:/data:ro -v \$(pwd)/volumes:/backup \\
       alpine tar xzf /backup/<name>.tar.gz -C /data
   - Bind-Mount Archive (z.B. home_heiko_paperless-ngx_media.tar.gz):
     tar xzf volumes/<name>.tar.gz -C /

3. Container starten:
   cd $compose_dir && docker compose up -d
EOF
}

backup_opentodo() {
    backup_docker_service "opentodo" "/home/heiko/OpenTodo"
}

backup_paperless() {
    backup_docker_service "paperless-ngx" "/home/heiko/paperless-ngx"
    
    write_restore_note "$BACKUP_DIR/paperless-ngx" <<'EOF'
Paperless-ngx Restore
=====================

1. Postgres Database (paperless-db.dump):
   docker exec <postgres-container> pg_restore -U paperless -d paperless -Fc < paperless-db.dump

2. Dateien:
   - config/ nach /home/heiko/paperless-ngx/ kopieren
   - tar xzf volumes/home_heiko_paperless-ngx_media.tar.gz -C /
   - tar xzf volumes/home_heiko_paperless-ngx_consume.tar.gz -C /

3. Container starten:
   cd /home/heiko/paperless-ngx && docker compose up -d
EOF
    
    # Postgres database dump
    log "Creating Paperless Postgres dump..."
    local project
    project=$(basename "/home/heiko/paperless-ngx" | tr '[:upper:]' '[:lower:]')
    
    local pg_container
    pg_container=$(docker ps -q --filter "label=com.docker.compose.project=$project" 2>/dev/null | while read -r cid; do
        if docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null | grep -q postgres; then
            echo "$cid"
            break
        fi
    done)
    
    if [[ -z "$pg_container" ]]; then
        pg_container=$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=db" 2>/dev/null | head -1)
    fi
    
    if [[ -z "$pg_container" ]]; then
        pg_container=$(docker ps --format '{{.ID}} {{.Names}} {{.Image}}' 2>/dev/null | grep -i postgres | awk '{print $1}' | head -1)
    fi
    
    if [[ -z "$pg_container" ]]; then
        log "  WARNING: Postgres container not found, skipping database dump"
        return 0
    fi
    
    local dbname dbuser
    dbname=$(docker exec "$pg_container" env 2>/dev/null | grep -oP 'POSTGRES_DB=\K.*' || echo "paperless")
    dbuser=$(docker exec "$pg_container" env 2>/dev/null | grep -oP 'POSTGRES_USER=\K.*' || echo "paperless")
    
    log "  Dumping database '$dbname' as user '$dbuser'..."
    mkdir -p "$BACKUP_DIR/paperless-ngx"
    if docker exec "$pg_container" pg_dump -U "$dbuser" -Fc "$dbname" 2>/dev/null > "$BACKUP_DIR/paperless-ngx/paperless-db.dump"; then
        log "  Postgres dump saved to paperless-db.dump"
    else
        log "  WARNING: Postgres dump failed"
        rm -f "$BACKUP_DIR/paperless-ngx/paperless-db.dump"
    fi
}

backup_grafana() {
    log "Backing up Grafana..."
    mkdir -p "$BACKUP_DIR/grafana"
    
    local dirs=("/var/lib/grafana" "/etc/grafana")
    
    for dir in "${dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            log "  Backing up $dir"
            local name
            name=$(echo "$dir" | sed 's|^/||; s|/|-|g')
            create_tar_backup "$dir" "$BACKUP_DIR/grafana" "$name"
        else
            log "  WARNING: $dir not found, skipping"
        fi
    done
    
    write_restore_note "$BACKUP_DIR/grafana" <<'EOF'
Grafana Restore
===============

1. Stoppe Grafana: sudo systemctl stop grafana-server
2. tar xzf var-lib-grafana.tar.gz -C /
3. tar xzf etc-grafana.tar.gz -C /
4. Starte Grafana: sudo systemctl start grafana-server
EOF
}

backup_influxdb() {
    log "Backing up InfluxDB..."
    mkdir -p "$BACKUP_DIR/influxdb"
    
    local backed_up=false
    
    # InfluxDB 1.x: influxd backup
    if command -v influxd &> /dev/null; then
        log "  Trying influxd backup (1.x)..."
        if influxd backup -portable "$BACKUP_DIR/influxdb/" 2>/dev/null; then
            backed_up=true
        else
            log "  influxd backup failed, trying alternatives"
        fi
    fi
    
    # InfluxDB 2.x: influx backup
    if [[ "$backed_up" == false ]] && command -v influx &> /dev/null; then
        log "  Trying influx backup (2.x)..."
        if influx backup -portable "$BACKUP_DIR/influxdb/" 2>/dev/null; then
            backed_up=true
        fi
    fi
    
    # Fallback: archive data directory
    if [[ "$backed_up" == false ]]; then
        for dir in /var/lib/influxdb /var/lib/influxdb2; do
            if [[ -d "$dir" ]]; then
                log "  Backing up $dir"
                local name
                name=$(echo "$dir" | sed 's|^/||; s|/|-|g')
                create_tar_backup "$dir" "$BACKUP_DIR/influxdb" "$name"
                backed_up=true
                break
            fi
        done
    fi
    
    if [[ "$backed_up" == false ]]; then
        log "  WARNING: InfluxDB not found or backup failed, skipping"
    fi
    
    write_restore_note "$BACKUP_DIR/influxdb" <<'EOF'
InfluxDB Restore
================

Variante A - Portable Backup (.manifest + .tar.gz Dateien):
  influxd restore -portable ./influxdb/

Variante B - Datenverzeichnis Archiv:
  1. Stoppe InfluxDB
  2. tar xzf var-lib-influxdb.tar.gz -C /  (oder var-lib-influxdb2.tar.gz)
  3. Starte InfluxDB
EOF
}

backup_pihole() {
    log "Backing up Pi-hole..."
    mkdir -p "$BACKUP_DIR/pihole"
    
    local dirs=("/etc/pihole" "/var/www/html/admin")
    
    for dir in "${dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            log "  Backing up $dir"
            local name
            name=$(echo "$dir" | sed 's|^/||; s|/|-|g')
            create_tar_backup "$dir" "$BACKUP_DIR/pihole" "$name"
        else
            log "  WARNING: $dir not found, skipping"
        fi
    done
    
    write_restore_note "$BACKUP_DIR/pihole" <<'EOF'
Pi-hole Restore
===============

1. Stoppe Pi-hole
2. tar xzf etc-pihole.tar.gz -C /  (inkl. gravity.db)
3. tar xzf var-www-html-admin.tar.gz -C /
4. Starte Pi-hole
EOF
}

backup_phoscon() {
    log "Backing up Phoscon/deCONZ..."
    mkdir -p "$BACKUP_DIR/phoscon"
    
    local dirs=("/home/openhabian/.local/share/dresden-elektronik/deCONZ")
    
    for dir in "${dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            log "  Backing up $dir"
            local name
            name=$(echo "$dir" | sed 's|^/||; s|/|-|g')
            create_tar_backup "$dir" "$BACKUP_DIR/phoscon" "$name"
        else
            log "  WARNING: $dir not found, skipping"
        fi
    done
    
    write_restore_note "$BACKUP_DIR/phoscon" <<'EOF'
Phoscon/deCONZ Restore
======================

1. Stoppe deCONZ: sudo systemctl stop deconz
2. tar xzf home-openhabian-.local-share-dresden-elektronik-deCONZ.tar.gz -C /
   (enthält zll.db, config.ini, cert.pem, key.pem)
3. Starte deCONZ: sudo systemctl start deconz
EOF
}

cleanup_old_backups() {
    log "Cleaning up backups older than $BACKUP_RETENTION_DAYS days..."
    
    find "$MOUNT_POINT" -maxdepth 1 -type d -name "backup_*" -mtime +$BACKUP_RETENTION_DAYS -exec rm -rf {} \; 2>/dev/null || true
}

# ============ MAIN ============

main() {
    local service=${1:-all}
    
    log "=== Backup started ==="
    check_requirements
    mount_nas
    create_backup_dir
    
    case "$service" in
        openhab)
            backup_openhab
            ;;
        opentodo)
            backup_opentodo
            ;;
        paperless)
            backup_paperless
            ;;
        grafana)
            backup_grafana
            ;;
        influxdb)
            backup_influxdb
            ;;
        pihole)
            backup_pihole
            ;;
        phoscon)
            backup_phoscon
            ;;
        all)
            backup_openhab
            backup_opentodo
            backup_paperless
            backup_grafana
            backup_influxdb
            backup_pihole
            backup_phoscon
            ;;
        *)
            log "ERROR: Unknown service '$service'"
            log "Usage: $0 [openhab|opentodo|paperless|grafana|influxdb|pihole|phoscon|all]"
            exit 1
            ;;
    esac
    
    cleanup_old_backups
    log "=== Backup completed successfully ==="
    log "Backup location: $BACKUP_DIR"
}

main "$@"
