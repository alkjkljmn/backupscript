# openhabian Backup Script

Backup-Skript für diverse Dienste auf einem openhabian Raspberry Pi, das regelmäßig Backups auf ein NAS im LAN erstellt.

## Dienste

- **openHAB** - Configuration und Daten
- **openTODO** (Docker) - Compose files und Volumes
- **paperless-ngx** (Docker) - Compose files und Volumes
- **Grafana** - Daten und Configuration
- **InfluxDB** - Datenbank-Backup
- **pi-hole** - Configuration und Teleporter
- **Phoscon** (deCONZ) - Configuration und Daten

## Voraussetzungen

- `cifs-utils` installiert: `sudo apt install cifs-utils`
- `rsync` installiert: `sudo apt install rsync`
- `docker` (für Docker-Services)

## Einrichtung

### 1. Credentials-Datei erstellen

```bash
sudo mkdir -p /etc/openhabian-backup
sudo cp nas-credentials.example /etc/openhabian-backup/nas-credentials
sudo nano /etc/openhabian-backup/nas-credentials
```

Fülle `password=DEIN_NAS_PASSWORT` ein und setze die Rechte:

```bash
sudo chmod 600 /etc/openhabian-backup/nas-credentials
```

### 2. Skript installier

```bash
sudo cp backup.sh /usr/local/sbin/openhabian-backup
sudo chmod +x /usr/local/sbin/openhabian-backup
```

### 3. Testlauf

```bash
sudo openhabian-backup all
```

### 4. Cronjob einrichten (täglich um 2:00 Uhr)

```bash
sudo crontab -e
```

Füge hinzu:

```
0 2 * * * /usr/local/sbin/openhabian-backup all >> /var/log/openhabian-backup-cron.log 2>&1
```

## Verwendung

```bash
# Komplettes Backup
sudo openhabian-backup all

# Einzelner Service
sudo openhabian-backup openhab
sudo openhabian-backup grafana
sudo openhabian-backup influxdb
# etc.
```

## Konfiguration

Passe diese Variablen im Skript an:

| Variable | Beschreibung | Standard |
|----------|-------------|----------|
| `NAS_SHARE` | NAS-Pfad | `//ds418.local/homes/heiko/Backup/openhabian/Script` |
| `MOUNT_POINT` | Mountpunkt | `/mnt/nas-backup` |
| `CREDENTIALS_FILE` | Credentials-Pfad | `/etc/openhabian-backup/nas-credentials` |
| `BACKUP_RETENTION_DAYS` | Tage bis Löschung | `30` |

## Logs

- Backup-Log: `/var/log/openhabian-backup.log`
- Cron-Log: `/var/log/openhabian-backup-cron.log`
