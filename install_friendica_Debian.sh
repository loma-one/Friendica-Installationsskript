#!/bin/bash
#
# Friendica Installationsskript für Debian stable (getestet auf Debian 13 "Trixie")
# Voraussetzungen: Ausführung als root, Debian stable, Internetzugang.
#
# Was das Skript leistet:
#   - Erkennt Systemdaten (RAM, CPU-Kerne) und installiert/konfiguriert
#     Apache2, MariaDB und Redis (falls nicht vorhanden).
#   - Installiert alle PHP-Abhängigkeiten, die Friendica sicher benötigt.
#   - Erstellt vor jeder Konfigurationsänderung eine *.bak-Sicherung.
#   - Erzeugt eine an RAM/CPU angepasste MariaDB-Konfiguration (my.cnf).
#   - Trägt Redis (falls verfügbar) in die local.config.php ein.
#   - Richtet einen Apache-VirtualHost für die Friendica-Domain ein.
#   - Härtet das System: Firewall (ufw), SSH (Key-Only), Fail2ban,
#     automatische Sicherheitsupdates, Apache/PHP/Redis/MariaDB-Härtung,
#     Dateirechte (local.config.php 640).
#   - Richtet tägliche Backups, Logrotate und den Friendica-Worker-Cron ein.
#
# Aufruf:
#   chmod +x install_friendica_Debian.sh
#   sudo ./install_friendica_Debian.sh

set -euo pipefail

# ----------------------------------------------------------------------------
# Konfiguration (hier anpassen)
# ----------------------------------------------------------------------------
FRIENDICA_DOMAIN="friendica.deine-domain.de"   # <-- eigene Domain oder IP eintragen
FRIENDICA_DIR="/var/www/html/friendica"
DB_NAME="friendica"
DB_USER="friendica"
# Logdatei im /home-Verzeichnis (Wunschvorgabe)
LOG_FILE="/home/friendica_install.log"

# ----------------------------------------------------------------------------
# Farben und Logging
# ----------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "$1" | tee -a "$LOG_FILE"; }
info() { log "${YELLOW}[INFO]${NC} $*"; }
ok()   { log "${GREEN}[OK]${NC} $*"; }
err()  { log "${RED}[FEHLER]${NC} $*"; }

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "Dieses Skript muss als root ausgeführt werden (sudo ./install_friendica_Debian.sh)."
        exit 1
    fi
}

# ----------------------------------------------------------------------------
# Hilfsfunktionen
# ----------------------------------------------------------------------------
is_package_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

install_package() {
    if is_package_installed "$1"; then
        ok "$1 ist bereits installiert."
    elif apt-cache show "$1" >/dev/null 2>&1; then
        info "Installiere Paket: $1"
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y "$1" >>"$LOG_FILE" 2>&1; then
            err "Installation von $1 fehlgeschlagen – siehe $LOG_FILE"
        fi
    else
        err "Paket $1 nicht in den Paketquellen verfügbar – übersprungen."
    fi
}

# Erstellt vor jeder Änderung an einer Datei eine timestamped .bak-Datei
backup_file() {
    local f="$1"
    if [ -f "$f" ]; then
        cp -a "$f" "${f}.bak.$(date +%Y%m%d_%H%M%S)"
        ok "Backup erstellt: ${f}.bak.*"
    fi
}

# ----------------------------------------------------------------------------
# 0. Voraussetzungen prüfen
# ----------------------------------------------------------------------------
require_root
touch "$LOG_FILE"
info "Friendica-Installation gestartet ($(date))"

# Domain interaktiv abfragen (Default: oben konfigurierte FRIENDICA_DOMAIN)
read -r -p "Domain oder IP-Adresse für Friendica [${FRIENDICA_DOMAIN}]: " DOMAIN_INPUT
if [ -n "$DOMAIN_INPUT" ]; then
    FRIENDICA_DOMAIN="$DOMAIN_INPUT"
fi
info "Verwendete Domain: ${FRIENDICA_DOMAIN}"

# Friendica-Version interaktiv abfragen (stable = Default)
read -r -p "Friendica-Version [stable] (stable/develop/<git-tag>): " VERSION_INPUT
FRIENDICA_VERSION="${VERSION_INPUT:-stable}"
info "Verwendete Friendica-Version: ${FRIENDICA_VERSION}"

# Von Friendica deklarierte PHP-Mindestanforderung aus composer.json ermitteln
# (z. B. "^8.2" -> 8.2) und als bevorzugte PHP-Version verwenden
PHP_MIN_REQ=$(curl -fsSL "https://raw.githubusercontent.com/friendica/friendica/${FRIENDICA_VERSION}/composer.json" 2>/dev/null \
    | grep -oE '"php"\s*:\s*"[^"]+"' | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1 || true)
if [ -n "$PHP_MIN_REQ" ]; then
    info "Friendica ${FRIENDICA_VERSION} verlangt PHP >= ${PHP_MIN_REQ} – versuche diese Version zu installieren."
    if apt-cache pkgnames "php${PHP_MIN_REQ}-cli" 2>/dev/null | grep -q "^php${PHP_MIN_REQ}-cli$"; then
        PREFERRED_PHP_VERSION="$PHP_MIN_REQ"
    fi
fi

if ! grep -qE '^VERSION_CODENAME=' /etc/os-release 2>/dev/null; then
    err "/etc/os-release nicht gefunden – ist das ein Debian-System?"
    exit 1
fi
DEBIAN_CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
info "Debian-Codename erkannt: $DEBIAN_CODENAME"

# ----------------------------------------------------------------------------
# 1. System aktualisieren
# ----------------------------------------------------------------------------
info "System wird aktualisiert..."
DEBIAN_FRONTEND=noninteractive apt-get update >>"$LOG_FILE" 2>&1
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y >>"$LOG_FILE" 2>&1
ok "System ist aktuell."

# ----------------------------------------------------------------------------
# 2. Systemdaten ermitteln (RAM, CPU) – Basis für die MariaDB-Optimierung
# ----------------------------------------------------------------------------
RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
CPU_CORES=$(nproc)
ARCH=$(uname -m)
PKG_ARCH=$(dpkg --print-architecture 2>/dev/null || echo "$ARCH")
LONG_BIT=$(getconf LONG_BIT 2>/dev/null || echo 64)

# Raspberry Pi erkennen (Device-Tree-Modell) und 32-Bit-Userland erkennen
IS_RASPBERRY_PI=false
if [ -r /proc/device-tree/model ] && grep -qi "raspberry pi" /proc/device-tree/model 2>/dev/null; then
    IS_RASPBERRY_PI=true
fi
IS_32BIT=false
if [ "$LONG_BIT" = "32" ] || [ "$PKG_ARCH" = "armhf" ] || [ "$PKG_ARCH" = "armel" ]; then
    IS_32BIT=true
fi

info "Systemdaten: ${RAM_MB} MB RAM, ${CPU_CORES} CPU-Kerne, Kernel ${ARCH}, Pakete ${PKG_ARCH}, ${LONG_BIT}-Bit"
if [ "$IS_RASPBERRY_PI" = true ]; then
    info "Raspberry Pi erkannt (Modell: $(tr -d '\0' < /proc/device-tree/model 2>/dev/null)) – angepasste Limits aktiv."
fi
if [ "$IS_32BIT" = true ]; then
    info "32-Bit-Userland erkannt – MariaDB Buffer Pool wird auf max. 1024M begrenzt (32-Bit-Adressraum)."
fi

# ----------------------------------------------------------------------------
# 3. PHP-Version erkennen und alle Friendica-Abhängigkeiten installieren
# ----------------------------------------------------------------------------
info "Ermittle installierte PHP-Version..."
PHP_VERSION=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR;' 2>/dev/null || true)
if [ -n "${PREFERRED_PHP_VERSION:-}" ]; then
    # Von Friendica deklarierte Mindestversion hat Vorrang (bekannt kompatibel)
    INSTALLED_PHP_VERSION="$PHP_VERSION"
    PHP_VERSION="$PREFERRED_PHP_VERSION"
    info "Verwende Friendica-Mindestanforderung: PHP ${PHP_VERSION} (vorhanden war: ${INSTALLED_PHP_VERSION:-keine})"
elif [ -z "$PHP_VERSION" ]; then
    # Neueste verfügbare PHP-Version aus den Paketquellen bestimmen
    # apt-cache pkgnames liefert reine Paketnamen (zeilenweise, ohne Beschreibung)
    PHP_VERSION=$(apt-cache pkgnames php \
        | grep -E '^php[0-9]+\.[0-9]+-cli$' \
        | sed -E 's/^php([0-9]+\.[0-9]+)-cli$/\1/' | sort -V | tail -1)
    [ -z "$PHP_VERSION" ] && PHP_VERSION="8.2"   # Fallback: Debian-stable-Default
    info "Keine PHP-Version installiert – verwende neueste verfügbare: PHP ${PHP_VERSION}"
else
    info "Gefundene PHP-Version: ${PHP_VERSION}"
fi

PHP_PKGS=(
    "php${PHP_VERSION}"
    "php${PHP_VERSION}-cli"
    "php${PHP_VERSION}-common"
    "php${PHP_VERSION}-curl"
    "php${PHP_VERSION}-gd"
    "php${PHP_VERSION}-mbstring"
    "php${PHP_VERSION}-mysql"
    "php${PHP_VERSION}-xml"
    "php${PHP_VERSION}-zip"
    "php${PHP_VERSION}-intl"
    "php${PHP_VERSION}-bcmath"
    "php${PHP_VERSION}-gmp"
    "php${PHP_VERSION}-opcache"
)
# Optionale, aber empfohlene Extensions – werden installiert, falls verfügbar
OPTIONAL_PKGS=(
    "php${PHP_VERSION}-imagick"
    "php${PHP_VERSION}-redis"
)

info "Installiere PHP ${PHP_VERSION} und Abhängigkeiten..."
for pkg in "${PHP_PKGS[@]}"; do
    install_package "$pkg"
done
for pkg in "${OPTIONAL_PKGS[@]}"; do
    if apt-cache show "$pkg" >/dev/null 2>&1; then
        install_package "$pkg"
    else
        info "Paket $pkg nicht verfügbar – wird übersprungen."
    fi
done
install_package git
install_package curl
install_package wget
install_package unzip

# Apache-PHP-Modul: versioniertes Paket, Fallback auf das Metapaket
if apt-cache show "libapache2-mod-php${PHP_VERSION}" >/dev/null 2>&1; then
    install_package "libapache2-mod-php${PHP_VERSION}"
else
    install_package libapache2-mod-php
fi
# Passendes PHP-Modul aktivieren, andere PHP-Module deaktivieren
for mod in /etc/apache2/mods-enabled/php*.load; do
    [ -e "$mod" ] || continue
    modname=$(basename "$mod" .load)
    if [ "$modname" != "php${PHP_VERSION}" ]; then
        a2dismod "$modname" >>"$LOG_FILE" 2>&1 || true
    fi
done
a2enmod "php${PHP_VERSION}" >>"$LOG_FILE" 2>&1 || true

# ----------------------------------------------------------------------------
# 4. Apache2 installieren und konfigurieren
# ----------------------------------------------------------------------------
install_package apache2

info "PHP-Konfiguration wird angepasst..."
PHP_INI="/etc/php/${PHP_VERSION}/apache2/php.ini"
if [ -f "$PHP_INI" ]; then
    backup_file "$PHP_INI"
    sed -i -E \
        -e 's/^;?memory_limit = .*/memory_limit = 512M/' \
        -e 's/^;?upload_max_filesize = .*/upload_max_filesize = 64M/' \
        -e 's/^;?post_max_size = .*/post_max_size = 64M/' \
        -e 's/^;?max_execution_time = .*/max_execution_time = 300/' \
        -e 's/^;?max_input_vars = .*/max_input_vars = 3000/' \
        -e 's/^;?expose_php = .*/expose_php = Off/' \
        -e 's/^;?display_errors = .*/display_errors = Off/' \
        -e 's/^;?log_errors = .*/log_errors = On/' \
        -e 's/^;?disable_functions = .*/disable_functions = exec,passthru,shell_exec,system,popen,proc_open/' \
        "$PHP_INI"
    # Sicherheitswerte setzen, falls sie noch nicht existieren
    grep -q '^expose_php' "$PHP_INI" || echo 'expose_php = Off' >> "$PHP_INI"
    grep -q '^display_errors' "$PHP_INI" || echo 'display_errors = Off' >> "$PHP_INI"
    grep -q '^disable_functions' "$PHP_INI" || echo 'disable_functions = exec,passthru,shell_exec,system,popen,proc_open' >> "$PHP_INI"
    ok "PHP-Konfiguration angepasst ($PHP_INI)."
else
    err "PHP-Konfigurationsdatei $PHP_INI nicht gefunden."
    exit 1
fi

info "Apache-Module aktivieren..."
a2enmod rewrite >>"$LOG_FILE" 2>&1
a2enmod headers >>"$LOG_FILE" 2>&1
systemctl enable apache2 >>"$LOG_FILE" 2>&1

info "Apache-Sicherheitshärtung (ServerTokens, Trace, Signatur)..."
SEC_CONF="/etc/apache2/conf-available/security-hardening.conf"
cat > "$SEC_CONF" <<'EOF'
ServerTokens Prod
ServerSignature Off
TraceEnable Off
EOF
a2enconf security-hardening.conf >>"$LOG_FILE" 2>&1

systemctl restart apache2
ok "Apache2 läuft (gehärtet)."

# ----------------------------------------------------------------------------
# 5. MariaDB installieren, sichern und optimieren
# ----------------------------------------------------------------------------
install_package mariadb-server
install_package mariadb-client
systemctl enable mariadb >>"$LOG_FILE" 2>&1
# Nicht fatal: eine evtl. vorhandene fehlerhafte alte Config wird unten überschrieben
systemctl start mariadb 2>>"$LOG_FILE" \
    || info "MariaDB startet aktuell nicht (alte Config?) – Neustart erfolgt nach dem Schreiben der neuen Config."

MY_CNF="/etc/mysql/mariadb.conf.d/99-friendica.cnf"
info "Erstelle optimierte MariaDB-Konfiguration für ${RAM_MB} MB RAM / ${CPU_CORES} Kerne..."

# InnoDB-Puffer an RAM koppeln (Faustregel: 60 % des RAM, gedeckelt)
# 32-Bit-Systeme (z. B. Raspberry Pi mit armhf-Userland) können große Puffer
# nicht mappen -> dort hart auf 1024M deckeln
INNODB_BP_MB=$(( RAM_MB * 60 / 100 ))
MAX_BP_MB=4096
if [ "$IS_32BIT" = true ] || [ "$IS_RASPBERRY_PI" = true ]; then
    MAX_BP_MB=1024
fi
[ "$INNODB_BP_MB" -gt "$MAX_BP_MB" ] && INNODB_BP_MB=$MAX_BP_MB
[ "$INNODB_BP_MB" -lt 128 ] && INNODB_BP_MB=128

# Weitere Pi-/32-Bit-spezifische Limits
MAX_CONNECTIONS=$(( CPU_CORES * 50 ))
TMP_TABLE_MB=64
if [ "$IS_32BIT" = true ] || [ "$IS_RASPBERRY_PI" = true ]; then
    [ "$MAX_CONNECTIONS" -gt 100 ] && MAX_CONNECTIONS=100
    TMP_TABLE_MB=32
fi

# Config als Funktion, damit wir sie bei Bedarf mit kleinerem Puffer neu schreiben
write_my_cnf() {
    cat > "$MY_CNF" <<EOF
# Automatisch erzeugt durch install_friendica_Debian.sh am $(date)
# Basis: ${RAM_MB} MB RAM, ${CPU_CORES} CPU-Kerne
[mysqld]
# InnoDB
innodb_buffer_pool_size = ${INNODB_BP_MB}M
innodb_log_file_size = $(( INNODB_BP_MB / 4 ))M
innodb_flush_log_at_trx_commit = 2
innodb_flush_method = O_DIRECT
innodb_file_per_table = 1

# Verbindungen
max_connections = ${MAX_CONNECTIONS}
max_allowed_packet = 64M
wait_timeout = 600

# Zeichensatz (Friendica benötigt UTF-8 / utf8mb4)
character-set-server = utf8mb4
collation-server = utf8mb4_general_ci

# Performance
table_open_cache = 4000
thread_cache_size = $(( CPU_CORES * 8 ))
tmp_table_size = ${TMP_TABLE_MB}M
max_heap_table_size = ${TMP_TABLE_MB}M

[client]
default-character-set = utf8mb4
EOF
}
write_my_cnf

# Vor der Optimierung der Hauptkonfiguration ebenfalls sichern
backup_file /etc/mysql/my.cnf
backup_file /etc/mysql/mariadb.cnf 2>/dev/null || true

# MariaDB nur lokal erreichbar (kein Remote-Zugriff von außen)
MY_SEC_CNF="/etc/mysql/mariadb.conf.d/98-friendica-security.cnf"
cat > "$MY_SEC_CNF" <<'EOF'
[mysqld]
bind-address = 127.0.0.1
skip-name-resolve
EOF

# Neustart mit Retry: falls der Puffer nicht gemappt werden kann (z. B. auf
# Systemen mit eingeschränktem Adressraum wie dem Raspberry Pi), Puffer halbieren
MARIADB_OK=false
for attempt in 1 2 3 4; do
    if systemctl restart mariadb 2>>"$LOG_FILE"; then
        ok "MariaDB optimiert und neu gestartet (Buffer Pool: ${INNODB_BP_MB}M)."
        MARIADB_OK=true
        break
    fi
    INNODB_BP_MB=$(( INNODB_BP_MB / 2 ))
    [ "$INNODB_BP_MB" -lt 128 ] && INNODB_BP_MB=128
    info "MariaDB-Neustart fehlgeschlagen – versuche erneut mit Buffer Pool ${INNODB_BP_MB}M..."
    write_my_cnf
done
if [ "$MARIADB_OK" = false ]; then
    err "MariaDB-Neustart auch mit 128M fehlgeschlagen – Details: journalctl -xeu mariadb.service (siehe $LOG_FILE)"
fi

# ----------------------------------------------------------------------------
# 6. Datenbank und Benutzer anlegen (root über Unix-Socket, kein Passwort nötig)
# ----------------------------------------------------------------------------
info "MariaDBGrundabsicherung wird durchgeführt (interaktiv)..."
mysql_secure_installation || info "mysql_secure_installation abgebrochen/übersprungen – fahre fort."

read -r -s -p "Passwort für die Friendica-Datenbank eingeben: " DB_PASSWORD; echo
if [ -z "$DB_PASSWORD" ]; then
    err "Kein Passwort eingegeben – Abbruch."
    exit 1
fi

mysql -u root <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL
ok "Datenbank '${DB_NAME}' und Benutzer '${DB_USER}' angelegt."

# ----------------------------------------------------------------------------
# 7. Redis installieren und konfigurieren
# ----------------------------------------------------------------------------
REDIS_ACTIVE=false
if install_package redis-server && systemctl enable redis-server >>"$LOG_FILE" 2>&1; then
    # Redis nur lokal binden und schützen
    REDIS_CONF="/etc/redis/redis.conf"
    backup_file "$REDIS_CONF"
    sed -i -E \
        -e 's/^#?bind .*/bind 127.0.0.1 -::1/' \
        -e 's/^#?protected-mode .*/protected-mode yes/' \
        "$REDIS_CONF"
    grep -q '^bind 127.0.0.1' "$REDIS_CONF" || echo 'bind 127.0.0.1 -::1' >> "$REDIS_CONF"
    grep -q '^protected-mode yes' "$REDIS_CONF" || echo 'protected-mode yes' >> "$REDIS_CONF"
    if systemctl restart redis-server; then
        REDIS_ACTIVE=true
        ok "Redis installiert, gehärtet (bind 127.0.0.1, protected-mode) und gestartet."
    else
        err "Redis-Neustart fehlgeschlagen."
    fi
else
    info "Redis konnte nicht installiert werden – Friendica läuft auch ohne (Datei-Cache)."
fi

# ----------------------------------------------------------------------------
# 8. Friendica herunterladen
# ----------------------------------------------------------------------------
info "Friendica wird heruntergeladen..."
if [ -d "$FRIENDICA_DIR/.git" ]; then
    info "Bestehende Installation gefunden – aktualisiere per git pull."
    git -C "$FRIENDICA_DIR" pull
    git -C "$FRIENDICA_DIR" checkout "$FRIENDICA_VERSION" >>"$LOG_FILE" 2>&1 || true
else
    rm -rf "$FRIENDICA_DIR"
    git clone https://github.com/friendica/friendica.git "$FRIENDICA_DIR" >>"$LOG_FILE" 2>&1
    git -C "$FRIENDICA_DIR" checkout "$FRIENDICA_VERSION"
fi
ok "Friendica liegt in $FRIENDICA_DIR."

# Friendica-Addons nach /var/www/html/friendica/addon laden (vor Composer,
# damit der Autoloader die Addon-Klassen scannen kann)
info "Friendica-Addons werden installiert..."
ADDON_DIR="$FRIENDICA_DIR/addon"
if [ -d "$ADDON_DIR/.git" ]; then
    info "Bestehende Addons gefunden – aktualisiere per git pull."
    git -C "$ADDON_DIR" pull >>"$LOG_FILE" 2>&1
    git -C "$ADDON_DIR" checkout "$FRIENDICA_VERSION" >>"$LOG_FILE" 2>&1 || true
else
    git clone https://git.friendi.ca/friendica/friendica-addons.git "$ADDON_DIR" >>"$LOG_FILE" 2>&1
    # Branch passend zur Friendica-Version, Fallback auf stable
    git -C "$ADDON_DIR" checkout "$FRIENDICA_VERSION" 2>>"$LOG_FILE" \
        || git -C "$ADDON_DIR" checkout stable >>"$LOG_FILE" 2>&1
fi
ok "Friendica-Addons liegen in $ADDON_DIR (Version: ${FRIENDICA_VERSION})."

# .htaccess sicherstellen: von Friendica mitgelieferte .htaccess-dist verwenden
# (keinen eigenen Inhalt erzeugen), sonst 404 bei hübschen URLs wie /install
if [ ! -f "$FRIENDICA_DIR/.htaccess" ]; then
    if [ -f "$FRIENDICA_DIR/.htaccess-dist" ]; then
        cp "$FRIENDICA_DIR/.htaccess-dist" "$FRIENDICA_DIR/.htaccess"
        ok ".htaccess aus .htaccess-dist übernommen."
    else
        err "Weder .htaccess noch .htaccess-dist in $FRIENDICA_DIR gefunden – hübsche URLs werden nicht funktionieren."
    fi
fi

# Eigentum früh setzen (www-data), damit Composer vendor/ anlegen darf,
# und git "dubious ownership" für alle Benutzer erlauben
git config --system --add safe.directory "$FRIENDICA_DIR"
git config --system --add safe.directory "$ADDON_DIR" 2>/dev/null || true
chown -R www-data:www-data "$FRIENDICA_DIR"

# Composer-Abhängigkeiten (vendor/) installieren – sonst "Vendor path not found"
info "Composer-Abhängigkeiten werden installiert (install:prod)..."
cd "$FRIENDICA_DIR"
export COMPOSER_CACHE_DIR=/tmp/composer-cache
if sudo -u www-data env COMPOSER_CACHE_DIR=/tmp/composer-cache php bin/composer.phar run install:prod >>"$LOG_FILE" 2>&1; then
    ok "Composer install:prod erfolgreich."
elif sudo -u www-data env COMPOSER_CACHE_DIR=/tmp/composer-cache php bin/composer.phar install --no-dev --optimize-autoloader >>"$LOG_FILE" 2>&1; then
    ok "Composer install --no-dev erfolgreich (Fallback)."
else
    err "Composer-Installation fehlgeschlagen – siehe $LOG_FILE"
fi

# ----------------------------------------------------------------------------
# 9. local.config.php mit Datenbank- und Redis-Zugang versehen
# ----------------------------------------------------------------------------
info "local.config.php wird erstellt..."
cat > "$FRIENDICA_DIR/local.config.php" <<EOF
<?php
// Automatisch erzeugt durch install_friendica_Debian.sh
\$a->config['database']['hostname'] = 'localhost';
\$a->config['database']['username'] = '${DB_USER}';
\$a->config['database']['password'] = '${DB_PASSWORD}';
\$a->config['database']['database'] = '${DB_NAME}';
\$a->config['system']['dbdriver'] = 'mysql';
EOF
if [ "$REDIS_ACTIVE" = true ]; then
    cat >> "$FRIENDICA_DIR/local.config.php" <<EOF
\$a->config['system']['cache'] = 'redis';
\$a->config['redis']['hostname'] = '127.0.0.1';
\$a->config['redis']['port'] = 6379;
EOF
    ok "Redis in local.config.php eingetragen."
fi
# local.config.php enthält das DB-Passwort -> nur Owner/Group lesbar
chmod 640 "$FRIENDICA_DIR/local.config.php"

# ----------------------------------------------------------------------------
# 10. Berechtigungen
# ----------------------------------------------------------------------------
info "Berechtigungen werden gesetzt..."
chown -R www-data:www-data "$FRIENDICA_DIR"
chmod -R 755 "$FRIENDICA_DIR"
# Schreibrechte nur für Verzeichnisse, die Friendica beschreiben muss
chmod -R 775 "$FRIENDICA_DIR/view" 2>/dev/null || true
chmod 640 "$FRIENDICA_DIR/local.config.php"
ok "Berechtigungen gesetzt (local.config.php: 640)."

# ----------------------------------------------------------------------------
# 11. Apache-VirtualHost für Friendica
# ----------------------------------------------------------------------------
VHOST="/etc/apache2/sites-available/friendica.conf"
info "Apache-VirtualHost wird erstellt ($VHOST)..."
cat > "$VHOST" <<EOF
<VirtualHost *:80>
    ServerAdmin webmaster@${FRIENDICA_DOMAIN}
    DocumentRoot ${FRIENDICA_DIR}
    ServerName ${FRIENDICA_DOMAIN}

    <Directory ${FRIENDICA_DIR}>
        Options +FollowSymLinks -Indexes
        AllowOverride All
        Require all granted
    </Directory>

    # Sicherheits-Header
    Header always set X-Content-Type-Options "nosniff"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"

    ErrorLog \${APACHE_LOG_DIR}/friendica_error.log
    CustomLog \${APACHE_LOG_DIR}/friendica_access.log combined
</VirtualHost>
EOF

a2ensite friendica.conf >>"$LOG_FILE" 2>&1
a2dissite 000-default.conf >>"$LOG_FILE" 2>&1 || true
if apache2ctl configtest >>"$LOG_FILE" 2>&1 && systemctl restart apache2 2>>"$LOG_FILE"; then
    ok "Apache-VirtualHost aktiv."
else
    err "Apache-Neustart fehlgeschlagen – apache2ctl configtest und journalctl -xeu apache2.service prüfen (siehe $LOG_FILE)"
fi

# ----------------------------------------------------------------------------
# 12. Sicherheitshärtung des Systems
# ----------------------------------------------------------------------------
info "Systemhärtung wird durchgeführt..."

# 12.1 Firewall: nur SSH, HTTP, HTTPS zulassen
install_package ufw
ufw allow OpenSSH >>"$LOG_FILE" 2>&1 || ufw allow 22/tcp >>"$LOG_FILE" 2>&1
ufw allow 'Apache Full' >>"$LOG_FILE" 2>&1 || { ufw allow 80/tcp >>"$LOG_FILE" 2>&1; ufw allow 443/tcp >>"$LOG_FILE" 2>&1; }
ufw --force enable >>"$LOG_FILE" 2>&1
ok "Firewall (ufw) aktiv: 22, 80, 443."

# 12.2 SSH härten – AUSSCHLIESSLICH nach expliziter Zustimmung, nie ungefragt.
# GRUNDSATZ: keine Änderung an der SSH-Konfiguration ohne explizites Opt-in.
# WARNUNG: 'y' kann dazu führen, dass du dich aus dem System aussperrst!
SSHD_CONF="/etc/ssh/sshd_config"
if [ -f "$SSHD_CONF" ]; then
    log "${YELLOW}[WARNUNG]${NC} Das Skript ändert die SSH-Konfiguration NICHT von selbst."
    log "           Optionale Härtung nur auf ausdrücklichen Wunsch – 'y' kann dich AUSSPERREN,"
    log "           wenn kein SSH-Key eingerichtet ist!"
    read -r -p "SSH jetzt härten (PasswordAuthentication no, PermitRootLogin prohibit-password)? [y/N]: " SSH_HARDEN_INPUT
    case "${SSH_HARDEN_INPUT:-N}" in
        y|Y|ja|JA)
            SUDO_USER_NAME="${SUDO_USER:-}"
            ROOT_KEYS=no; [ -s /root/.ssh/authorized_keys ] && ROOT_KEYS=yes
            USER_KEYS=no
            if [ -n "$SUDO_USER_NAME" ] && [ -s "/home/${SUDO_USER_NAME}/.ssh/authorized_keys" ]; then
                USER_KEYS=yes
            fi
            if [ "$ROOT_KEYS" = yes ] && [ "$USER_KEYS" = yes ]; then
                backup_file "$SSHD_CONF"
                sed -i -E \
                    -e 's/^#?PasswordAuthentication .*/PasswordAuthentication no/' \
                    -e 's/^#?PermitRootLogin .*/PermitRootLogin prohibit-password/' \
                    -e 's/^#?PubkeyAuthentication .*/PubkeyAuthentication yes/' \
                    "$SSHD_CONF"
                grep -q '^PasswordAuthentication no' "$SSHD_CONF" || echo 'PasswordAuthentication no' >> "$SSHD_CONF"
                grep -q '^PermitRootLogin prohibit-password' "$SSHD_CONF" || echo 'PermitRootLogin prohibit-password' >> "$SSHD_CONF"
                grep -q '^PubkeyAuthentication yes' "$SSHD_CONF" || echo 'PubkeyAuthentication yes' >> "$SSHD_CONF"
                systemctl restart ssh || systemctl restart sshd || true
                ok "SSH gehärtet (explizites Opt-in + Key-Prüfung bestanden). Backup: ${SSHD_CONF}.bak.*"
            else
                err "SSH-Härtung verweigert: authorized_keys fehlt für root oder ${SUDO_USER_NAME:-User}. sshd_config UNVERÄNDERT."
            fi
            ;;
        *)
            info "SSH-Konfiguration bleibt unverändert (Default: keine Härtung)."
            ;;
    esac
fi

# 12.3 Fail2ban gegen Brute-Force (SSH + Apache)
install_package fail2ban
systemctl enable fail2ban >>"$LOG_FILE" 2>&1
systemctl restart fail2ban
ok "Fail2ban aktiv."

# 12.4 Automatische Sicherheitsupdates
install_package unattended-upgrades
cat > /etc/apt/apt.conf.d/50friendica-unattended <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
systemctl enable unattended-upgrades >>"$LOG_FILE" 2>&1 || true
ok "Automatische Sicherheitsupdates (unattended-upgrades) aktiv."

# ----------------------------------------------------------------------------
# 13. Backups, Logrotation und Friendica-Wartung
# ----------------------------------------------------------------------------
info "Backup-, Logrotate- und Cron-Jobs werden eingerichtet..."

# 13.1 Tägliches Datenbank- und Konfig-Backup nach /home
BACKUP_DIR="/home/friendica_backups"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
cat > /usr/local/bin/friendica-backup.sh <<'EOF'
#!/bin/bash
# Tägliches Backup von Friendica-Datenbank und local.config.php
set -euo pipefail
BACKUP_DIR="/home/friendica_backups"
STAMP=$(date +%Y%m%d_%H%M%S)
DB_NAME="friendica"
FRIENDICA_DIR="/var/www/html/friendica"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
mysqldump -u root "$DB_NAME" > "$BACKUP_DIR/friendica_db_${STAMP}.sql"
tar -czf "$BACKUP_DIR/friendica_config_${STAMP}.tar.gz" -C "$FRIENDICA_DIR" local.config.php
chmod 600 "$BACKUP_DIR"/*
# Backups älter als 14 Tage löschen
find "$BACKUP_DIR" -type f -mtime +14 -delete
EOF
chmod 700 /usr/local/bin/friendica-backup.sh
cat > /etc/cron.d/friendica-backup <<'EOF'
# Tägliches Friendica-Backup um 02:30 Uhr
30 2 * * * root /usr/local/bin/friendica-backup.sh >> /home/friendica_install.log 2>&1
EOF
ok "Backup-Cron eingerichtet (täglich 02:30, Aufbewahrung 14 Tage, /home/friendica_backups)."

# 13.2 Logrotate für das Installations-Log
cat > /etc/logrotate.d/friendica_install <<EOF
${LOG_FILE} {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
EOF
ok "Logrotate für ${LOG_FILE} aktiv."

# 13.3 Friendica-Worker als Cronjob (alle 5 Minuten, als www-data)
cat > /etc/cron.d/friendica <<EOF
# Friendica-Wartungsworker alle 5 Minuten
*/5 * * * * www-data cd ${FRIENDICA_DIR} && /usr/bin/php bin/worker.php >> /home/friendica_worker.log 2>&1
EOF
ok "Friendica-Worker-Cron eingerichtet (alle 5 Minuten)."

# ----------------------------------------------------------------------------
# 14. Abschluss
# ----------------------------------------------------------------------------
log "${GREEN}"
log "=============================================================="
log " ZUSAMMENFASSUNG DER INSTALLATION"
log "=============================================================="
log "Domain:            ${FRIENDICA_DOMAIN}"
log "Aufruf:            http://${FRIENDICA_DOMAIN} (Web-Installation abschließen)"
log "Installationsverz. ${FRIENDICA_DIR}"
log "Datenbank:         ${DB_NAME} / Benutzer: ${DB_USER} (Passwort: bei der Eingabe vergeben, wird hier NICHT ausgegeben)"
[ "$REDIS_ACTIVE" = true ] && log "Cache:             Redis (127.0.0.1:6379)"
log "Installations-Log: ${LOG_FILE}"
log "Backups:           /home/friendica_backups (täglich, 14 Tage)"
log "Apache-VHost:      /etc/apache2/sites-available/friendica.conf"
log "MariaDB-Config:    /etc/mysql/mariadb.conf.d/99-friendica.cnf"
log "--------------------------------------------------------------"
log "Nächste Schritte:"
log " 1. Web-Installation unter http://${FRIENDICA_DOMAIN} durchführen"
log "    (Admin-Account dabei anlegen – Zugangsdaten im Passwort-Manager speichern)"
log " 2. HTTPS via Let's Encrypt: certbot --apache -d ${FRIENDICA_DOMAIN}"
log " 3. Admin-2FA in den Friendica-Einstellungen aktivieren"
log "=============================================================="
log "${NC}"
