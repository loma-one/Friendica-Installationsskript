#!/bin/bash
#
#   Komplettinstallation Friendica auf Debian stable (inkl. Härtung)
#   Phase 1: Systembasis (Domain, PHP+Deps, Apache2, MariaDB, Redis lokal,
#            DB+User, Erreichbarkeitstests, VHost, Backups/Logrotate/Worker-Cron)
#   Phase 2: Friendica + Addons klonen, Composer, Rechte, .htaccess
#   Phase 3: Web-Installer unter http://<domain>/install manuell ausführen.
#


set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
LOG_FILE="/home/friendica_install.log"
log()  { echo -e "$1" | tee -a "$LOG_FILE"; }
info() { log "${YELLOW}[INFO]${NC} $*"; }
ok()   { log "${GREEN}[OK]${NC} $*"; }
err()  { log "${RED}[FEHLER]${NC} $*"; }

[ "$(id -u)" -eq 0 ] || { echo "Bitte als root ausführen: sudo ./install4.sh"; exit 1; }
touch "$LOG_FILE"

clear 2>/dev/null || true
log "=============================================================="
log "  WILLKOMMEN zur Friendica-Installation (Debian stable)"
log "=============================================================="
log "  Dieses Skript richtet ein: Apache2, PHP (alle Abhaengigkeiten),"
log "  MariaDB (optimiert), Redis (lokal).";
log "  Optional per Abfrage: Firewall (ufw), Fail2ban, Mailserver (Postfix), SSH-Haertung."
log "  automatische Sicherheitsupdates, Backups + Cron-Jobs."
log "  Danach wird Friendica inkl. Addons heruntergeladen und vorbereitet."
log "  Den Web-Installer (/install) fuehrst du anschliessend selbst aus."
log "=============================================================="
log ""
read -r -p "Installation jetzt starten? [J/n]: " GO
[ "${GO:-J}" = "n" ] || [ "${GO:-J}" = "N" ] && { log "Abgebrochen."; exit 0; }

info "Phase 1 gestartet ($(date))"

# --- Domain abfragen ---------------------------------------------------------
read -r -p "Domain oder IP-Adresse für Friendica: " FRIENDICA_DOMAIN
[ -z "$FRIENDICA_DOMAIN" ] && { err "Keine Domain angegeben – Abbruch."; exit 1; }
info "Domain: ${FRIENDICA_DOMAIN}"

# --- System aktualisieren ----------------------------------------------------
info "System wird aktualisiert..."
DEBIAN_FRONTEND=noninteractive apt-get update >>"$LOG_FILE" 2>&1
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y >>"$LOG_FILE" 2>&1
ok "System aktuell."

# --- Systemdaten --------------------------------------------------------------
RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
CPU_CORES=$(nproc)
info "System: ${RAM_MB} MB RAM, ${CPU_CORES} Kerne, $(uname -m)"

# --- PHP-Version ermitteln ---------------------------------------------------
PHP_VERSION=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR;' 2>/dev/null || true)
if [ -z "$PHP_VERSION" ]; then
    PHP_VERSION=$(apt-cache pkgnames php | grep -E '^php[0-9]+\.[0-9]+-cli$' \
        | sed -E 's/^php([0-9]+\.[0-9]+)-cli$/\1/' | sort -V | tail -1)
    [ -z "$PHP_VERSION" ] && PHP_VERSION="8.2"
fi
info "PHP-Version: ${PHP_VERSION}"

# --- Pakete installieren ------------------------------------------------------
is_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
install_pkg() {
    if is_installed "$1"; then ok "$1 bereits installiert."
    elif apt-cache show "$1" >/dev/null 2>&1; then
        info "Installiere $1..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y "$1" >>"$LOG_FILE" 2>&1 || err "Installation von $1 fehlgeschlagen"
    else
        err "Paket $1 nicht verfügbar – übersprungen."
    fi
}

PKGS=(
    "php${PHP_VERSION}" "php${PHP_VERSION}-cli" "php${PHP_VERSION}-common"
    "php${PHP_VERSION}-curl" "php${PHP_VERSION}-gd" "php${PHP_VERSION}-mbstring"
    "php${PHP_VERSION}-mysql" "php${PHP_VERSION}-xml" "php${PHP_VERSION}-zip"
    "php${PHP_VERSION}-intl" "php${PHP_VERSION}-bcmath" "php${PHP_VERSION}-gmp"
    "php${PHP_VERSION}-opcache" "php${PHP_VERSION}-apcu"
    "libapache2-mod-php${PHP_VERSION}"
    apache2 mariadb-server mariadb-client
    git curl wget unzip cron
)
for p in "${PKGS[@]}"; do install_pkg "$p"; done
for p in "php${PHP_VERSION}-imagick" "php${PHP_VERSION}-redis"; do
    apt-cache show "$p" >/dev/null 2>&1 && install_pkg "$p"
done
# Redis-Server (nur lokal gebunden)
install_pkg redis-server
if is_installed redis-server; then
    REDIS_CONF=/etc/redis/redis.conf
    [ -f "$REDIS_CONF" ] && cp -a "$REDIS_CONF" "${REDIS_CONF}.bak.$(date +%Y%m%d_%H%M%S)"
    sed -i -E -e 's/^#?bind .*/bind 127.0.0.1 -::1/' -e 's/^#?protected-mode .*/protected-mode yes/' "$REDIS_CONF"
    systemctl enable redis-server >>"$LOG_FILE" 2>&1
    systemctl restart redis-server 2>>"$LOG_FILE" && ok "Redis installiert, lokal gebunden, aktiv." || err "Redis-Neustart fehlgeschlagen"
fi
# ext-apcu ist Pflicht für Friendica (Composer-Plattformcheck)
# Prüfung über conf.d UND php -m (mit apc.enable_cli=1, da CLI-default oft 0)
apcu_ok() {
    "php${PHP_VERSION}" -d apc.enable_cli=1 -m 2>/dev/null | grep -qi '^apcu$' \
        || ls /etc/php/"${PHP_VERSION}"/*/conf.d/*apcu* >/dev/null 2>&1
}
if ! apcu_ok; then
    info "ext-apcu nicht aktiv – installiere php${PHP_VERSION}-apcu..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y "php${PHP_VERSION}-apcu" >>"$LOG_FILE" 2>&1 \
        || err "apt install php${PHP_VERSION}-apcu fehlgeschlagen (siehe $LOG_FILE)"
    phpenmod -v "${PHP_VERSION}" apcu >>"$LOG_FILE" 2>&1 || true
fi
if apcu_ok; then
    ok "ext-apcu aktiv."
else
    err "ext-apcu weiterhin nicht aktiv! Debug: dpkg -l | grep apcu; ls /etc/php/${PHP_VERSION}/*/conf.d/ | grep -i apcu; php${PHP_VERSION} -m | grep -i apcu"
fi
# Fallback Apache-PHP-Modul
apt-cache show "libapache2-mod-php${PHP_VERSION}" >/dev/null 2>&1 || install_pkg libapache2-mod-php
# passende PHP-Version aktivieren, andere deaktivieren
for m in /etc/apache2/mods-enabled/php*.load; do
    [ -e "$m" ] || continue
    n=$(basename "$m" .load); [ "$n" != "php${PHP_VERSION}" ] && a2dismod "$n" >>"$LOG_FILE" 2>&1 || true
done
a2enmod "php${PHP_VERSION}" >>"$LOG_FILE" 2>&1 || true

# --- PHP-Konfiguration (minimal) ---------------------------------------------
PHP_INI="/etc/php/${PHP_VERSION}/apache2/php.ini"
if [ -f "$PHP_INI" ]; then
    cp -a "$PHP_INI" "${PHP_INI}.bak.$(date +%Y%m%d_%H%M%S)"
    sed -i -E \
        -e 's/^;?memory_limit = .*/memory_limit = 512M/' \
        -e 's/^;?upload_max_filesize = .*/upload_max_filesize = 64M/' \
        -e 's/^;?post_max_size = .*/post_max_size = 64M/' \
        -e 's/^;?max_execution_time = .*/max_execution_time = 300/' \
        "$PHP_INI"
    ok "php.ini angepasst (Backup erstellt)."
fi

# --- Apache -------------------------------------------------------------------
a2enmod rewrite >>"$LOG_FILE" 2>&1
# Rest-VHosts mit nicht existierendem DocumentRoot deaktivieren, Default aktivieren
for s in /etc/apache2/sites-enabled/*.conf; do
    [ -e "$s" ] || continue
    dr=$(grep -oE 'DocumentRoot[[:space:]]+[^[:space:]]+' "$s" | awk '{print $2}' | head -1)
    if [ -n "$dr" ] && [ ! -d "$dr" ]; then
        info "Deaktiviere VHost $(basename "$s") (DocumentRoot $dr existiert nicht)..."
        a2dissite "$(basename "$s")" >>"$LOG_FILE" 2>&1 || true
    fi
done
a2ensite 000-default >>"$LOG_FILE" 2>&1 || true
systemctl enable apache2 >>"$LOG_FILE" 2>&1
systemctl restart apache2
ok "Apache2 läuft."

# --- MariaDB: optimierte Config (RAM-basiert, mit Retry) ----------------------
# 32-Bit-Userland (z. B. Raspberry Pi armhf) kann große Puffer nicht mappen
LONG_BIT=$(getconf LONG_BIT 2>/dev/null || echo 64)
PKG_ARCH=$(dpkg --print-architecture 2>/dev/null || echo "$(uname -m)")
MAX_BP_MB=4096
if [ "$LONG_BIT" = "32" ] || [ "$PKG_ARCH" = "armhf" ] || [ "$PKG_ARCH" = "armel" ]; then
    MAX_BP_MB=1024
    info "32-Bit erkannt – MariaDB Buffer Pool max. ${MAX_BP_MB}M."
fi
INNODB_BP_MB=$(( RAM_MB * 60 / 100 ))
[ "$INNODB_BP_MB" -gt "$MAX_BP_MB" ] && INNODB_BP_MB=$MAX_BP_MB
[ "$INNODB_BP_MB" -lt 128 ] && INNODB_BP_MB=128
write_my_cnf() {
    # Vor jeder Änderung der Hauptconfig sichern
    for f in /etc/mysql/my.cnf /etc/mysql/mariadb.cnf; do
        [ -f "$f" ] && [ ! -f "${f}.bak.$(date +%Y%m%d)" ] && cp -a "$f" "${f}.bak.$(date +%Y%m%d_%H%M%S)"
    done
    cat > /etc/mysql/mariadb.conf.d/99-friendica.cnf <<EOF
[mysqld]
innodb_buffer_pool_size = ${INNODB_BP_MB}M
innodb_log_file_size = $(( INNODB_BP_MB / 4 ))M
innodb_file_per_table = 1
max_connections = $(( CPU_CORES * 50 ))
max_allowed_packet = 64M
character-set-server = utf8mb4
collation-server = utf8mb4_general_ci
bind-address = 127.0.0.1
EOF
}
write_my_cnf
systemctl enable mariadb >>"$LOG_FILE" 2>&1
for attempt in 1 2 3 4; do
    if systemctl restart mariadb 2>>"$LOG_FILE"; then break; fi
    INNODB_BP_MB=$(( INNODB_BP_MB / 2 )); [ "$INNODB_BP_MB" -lt 128 ] && INNODB_BP_MB=128
    info "MariaDB-Neustart fehlgeschlagen – Retry mit ${INNODB_BP_MB}M..."
    write_my_cnf
done
systemctl is-active --quiet mariadb && ok "MariaDB läuft (Buffer Pool ${INNODB_BP_MB}M)." || err "MariaDB startet nicht!"

# --- Friendica-Datenbank + User ----------------------------------------------
read -r -s -p "Passwort für die Friendica-Datenbank: " DB_PASSWORD; echo
[ -z "$DB_PASSWORD" ] && { err "Kein Passwort – Abbruch."; exit 1; }
mysql -u root <<SQL
CREATE DATABASE IF NOT EXISTS friendica CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS 'friendica'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER 'friendica'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON friendica.* TO 'friendica'@'localhost';
FLUSH PRIVILEGES;
SQL
ok "Datenbank 'friendica' und Benutzer 'friendica' angelegt."

# --- Erreichbarkeitstests (VOR dem Friendica-VHost, damit 000-default greift) --
info "Teste Erreichbarkeit..."
DOCROOT="/var/www/html"
mkdir -p "$DOCROOT"
cat > "$DOCROOT/phptest.php" <<'EOF'
<?php echo "PHP OK " . PHP_VERSION;
EOF
CODE=$(curl -s -o /tmp/phptest.out -w "%{http_code}" http://127.0.0.1/phptest.php)
if [ "$CODE" = "200" ] && grep -q "PHP OK" /tmp/phptest.out; then
    ok "Apache2 + PHP erreichbar: $(cat /tmp/phptest.out)"
else
    err "Apache/PHP-Test fehlgeschlagen (HTTP $CODE, Body: $(cat /tmp/phptest.out 2>/dev/null))"
fi
rm -f "$DOCROOT/phptest.php"
# MariaDB: SELECT 1 mit dem Friendica-User
if mysql -u friendica -p"${DB_PASSWORD}" friendica -e 'SELECT 1;' >/dev/null 2>&1; then
    ok "MariaDB erreichbar (SELECT 1 als friendica@localhost OK)."
else
    err "MariaDB-Test fehlgeschlagen!"
fi

# --- Tägliche Backups, Logrotate, Friendica-Worker-Cron --------------------------
info "Backup-Cron, Logrotate und Worker-Cron werden eingerichtet..."
BACKUP_DIR="/home/friendica_backups"
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"
cat > /usr/local/bin/friendica-backup.sh <<'EOF'
#!/bin/bash
set -euo pipefail
BACKUP_DIR="/home/friendica_backups"
STAMP=$(date +%Y%m%d_%H%M%S)
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
mysqldump -u root friendica > "$BACKUP_DIR/friendica_db_${STAMP}.sql" 2>/dev/null || true
[ -f /var/www/html/friendica/config/local.config.php ] && \
    tar -czf "$BACKUP_DIR/friendica_config_${STAMP}.tar.gz" -C /var/www/html/friendica config/local.config.php
chmod 600 "$BACKUP_DIR"/* 2>/dev/null || true
find "$BACKUP_DIR" -type f -mtime +14 -delete
EOF
chmod 700 /usr/local/bin/friendica-backup.sh
cat > /etc/cron.d/friendica-backup <<'EOF'
30 2 * * * root /usr/local/bin/friendica-backup.sh >> /home/friendica_install.log 2>&1
EOF
cat > /etc/logrotate.d/friendica_install <<EOF
${LOG_FILE} {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
EOF
cat > /etc/cron.d/friendica <<'EOF'
*/5 * * * * www-data cd /var/www/html/friendica && /usr/bin/php bin/console.php worker start >> /home/friendica_worker.log 2>&1
EOF
systemctl enable cron >>"$LOG_FILE" 2>&1
systemctl restart cron >>"$LOG_FILE" 2>&1 || systemctl restart crond >>"$LOG_FILE" 2>&1 || true
systemctl is-active --quiet cron && ok "cron läuft." || err "cron-Dienst nicht aktiv!"
ok "Backups (täglich 02:30, 14 Tage), Logrotate und Worker-Cron (alle 5 Min.) eingerichtet."

# --- Apache-VHost für Friendica (nach den Tests, DocumentRoot existiert dann durch manuelle Installation) ---
info "Apache-VHost für Friendica wird eingerichtet..."
cat > /etc/apache2/sites-available/friendica.conf <<EOF
<VirtualHost *:80>
    ServerAdmin webmaster@${FRIENDICA_DOMAIN}
    DocumentRoot /var/www/html/friendica
    ServerName ${FRIENDICA_DOMAIN}

    <Directory /var/www/html/friendica>
        Options +FollowSymLinks -Indexes
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/friendica_error.log
    CustomLog \${APACHE_LOG_DIR}/friendica_access.log combined
</VirtualHost>
EOF
a2dissite 000-default >>"$LOG_FILE" 2>&1 || true
a2ensite friendica.conf >>"$LOG_FILE" 2>&1
if apache2ctl configtest >>"$LOG_FILE" 2>&1 && systemctl restart apache2 2>>"$LOG_FILE"; then
    ok "VHost friendica.conf aktiv (DocumentRoot /var/www/html/friendica)."
else
    err "Apache configtest/restart fehlgeschlagen – siehe $LOG_FILE"
fi


info "Phase 2 gestartet ($(date))"

FRIENDICA_DIR="/var/www/html/friendica"

# --- Phase 2: Version (Release-Tag) abfragen -------------------------------------------
read -r -p "Friendica-Version [stable] (stable/develop/<release-tag z.B. 2026.08-rc>): " VERSION_INPUT
FRIENDICA_VERSION="${VERSION_INPUT:-stable}"
info "Version: ${FRIENDICA_VERSION}"

# --- Friendica klonen ----------------------------------------------------------
cd /var/www/html
if [ -d "$FRIENDICA_DIR/.git" ]; then
    info "Bestehende Installation – aktualisiere..."
    git -C "$FRIENDICA_DIR" fetch --tags
    git -C "$FRIENDICA_DIR" checkout "$FRIENDICA_VERSION"
else
    git clone "https://github.com/friendica/friendica" -b "$FRIENDICA_VERSION" "$FRIENDICA_DIR" >>"$LOG_FILE" 2>&1
fi
cd "$FRIENDICA_DIR"
git checkout "$FRIENDICA_VERSION" >>"$LOG_FILE" 2>&1 || true
ok "Friendica ${FRIENDICA_VERSION} in $FRIENDICA_DIR."

# --- Addons klonen -------------------------------------------------------------
if [ -d "$FRIENDICA_DIR/addon/.git" ]; then
    git -C "$FRIENDICA_DIR/addon" fetch --tags
    git -C "$FRIENDICA_DIR/addon" checkout "$FRIENDICA_VERSION" >>"$LOG_FILE" 2>&1 || true
else
    git clone "https://github.com/friendica/friendica-addons.git" -b "$FRIENDICA_VERSION" "$FRIENDICA_DIR/addon" >>"$LOG_FILE" 2>&1
fi
ok "Addons in $FRIENDICA_DIR/addon."

# --- Composer-Abhängigkeiten (als www-data, damit vendor/ beschreibbar ist) ----
git config --system --add safe.directory "$FRIENDICA_DIR"
git config --system --add safe.directory "$FRIENDICA_DIR/addon" 2>/dev/null || true
chown -R www-data:www-data "$FRIENDICA_DIR"
info "Composer install --no-dev (als www-data)..."
cd "$FRIENDICA_DIR"
if sudo -u www-data env COMPOSER_CACHE_DIR=/tmp/composer-cache php bin/composer.phar install --no-dev --optimize-autoloader >>"$LOG_FILE" 2>&1; then
    ok "Composer OK."
elif sudo -u www-data env COMPOSER_CACHE_DIR=/tmp/composer-cache php bin/composer.phar install --no-dev --optimize-autoloader --prefer-source >>"$LOG_FILE" 2>&1; then
    ok "Composer OK (Fallback --prefer-source)."
else
    err "Composer fehlgeschlagen – siehe $LOG_FILE"
fi

# --- Rechte --------------------------------------------------------------------
chown -R www-data:www-data "$FRIENDICA_DIR"
chmod -R 755 "$FRIENDICA_DIR"
chown www-data:www-data "$FRIENDICA_DIR/view/smarty3"
chmod 775 "$FRIENDICA_DIR/view/smarty3"
ok "Rechte gesetzt (smarty3: 775, www-data)."

# --- .htaccess aus .htaccess-dist ----------------------------------------------
if [ ! -f "$FRIENDICA_DIR/.htaccess" ] && [ -f "$FRIENDICA_DIR/.htaccess-dist" ]; then
    cp "$FRIENDICA_DIR/.htaccess-dist" "$FRIENDICA_DIR/.htaccess"
    chown www-data:www-data "$FRIENDICA_DIR/.htaccess"
    ok ".htaccess aus .htaccess-dist übernommen."
fi

# --- WICHTIG: Prüfen ob config/local.config.php existiert! ---------------------------
if [ -f "$FRIENDICA_DIR/config/local.config.php" ]; then
    err "Achtung: config/local.config.php existiert – Web-Installer (/install) liefert sonst 403! Bitte löschen."
fi

# --- Apache neu starten ---------------------------------------------------------
systemctl restart apache2



# --- Phase 3: optionale Systemhärtung (alles per Opt-in) ----------------------
info "Phase 3: optionale Systemhärtung..."

read -r -p "Firewall (ufw) aktivieren: nur 22/80/443 freigeben? [j/N]: " UFW_IN
case "${UFW_IN:-N}" in
    j|J|y|Y|ja|JA)
        install_pkg ufw
        ufw allow OpenSSH >>"$LOG_FILE" 2>&1 || ufw allow 22/tcp >>"$LOG_FILE" 2>&1
        ufw allow 80/tcp >>"$LOG_FILE" 2>&1; ufw allow 443/tcp >>"$LOG_FILE" 2>&1
        ufw --force enable >>"$LOG_FILE" 2>&1
        ok "Firewall (ufw) aktiv: 22, 80, 443." ;;
    *) info "Firewall wird NICHT aktiviert." ;;
esac

read -r -p "Fail2ban gegen Brute-Force installieren? [j/N]: " F2B_IN
case "${F2B_IN:-N}" in
    j|J|y|Y|ja|JA)
        install_pkg fail2ban
        systemctl enable fail2ban >>"$LOG_FILE" 2>&1 && systemctl restart fail2ban && ok "Fail2ban aktiv." || err "Fail2ban-Neustart fehlgeschlagen" ;;
    *) info "Fail2ban wird NICHT installiert." ;;
esac

# Mailserver (Postfix) für Versand von Mails (z. B. Passwort-/Admin-Mails von Friendica)
read -r -p "Mailserver (Postfix, 'Internet Site') für Mailversand einrichten? [j/N]: " MAIL_IN
case "${MAIL_IN:-N}" in
    j|J|y|Y|ja|JA)
        install_pkg postfix
        install_pkg mailutils
        systemctl enable postfix >>"$LOG_FILE" 2>&1 && systemctl restart postfix 2>>"$LOG_FILE" \
            && ok "Postfix aktiv (Mailversand lokal/Internet-Site)." || err "Postfix-Neustart fehlgeschlagen"
        info "Hinweis: system.url in config/local.config.php nach Web-Install auf http://${FRIENDICA_DOMAIN} setzen; Mailversand testen mit: echo test | mail -s test ${SUDO_USER:-root}@localhost" ;;
    *) info "Kein Mailserver installiert." ;;
esac

install_pkg unattended-upgrades
cat > /etc/apt/apt.conf.d/50friendica-unattended <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
EOF
systemctl enable unattended-upgrades >>"$LOG_FILE" 2>&1 || true
ok "Automatische Sicherheitsupdates aktiv."

# Apache-Härtung (ohne disable_functions – proc_open wird von Friendica gebraucht!)
SEC_CONF=/etc/apache2/conf-available/security-hardening.conf
cat > "$SEC_CONF" <<'EOF'
ServerTokens Prod
ServerSignature Off
TraceEnable Off
EOF
a2enconf security-hardening.conf >>"$LOG_FILE" 2>&1
systemctl reload apache2 2>>"$LOG_FILE" || true
ok "Apache gehärtet (ServerTokens Prod, TraceEnable Off)."

# MariaDB nur lokal
cat > /etc/mysql/mariadb.conf.d/98-friendica-security.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1
skip-name-resolve
EOF
systemctl restart mariadb 2>>"$LOG_FILE" && ok "MariaDB nur lokal (127.0.0.1)." || err "MariaDB-Neustart fehlgeschlagen"

# SSH: KEINE Änderung ohne explizites Opt-in (Aussperr-Gefahr!)
SSHD_CONF=/etc/ssh/sshd_config
if [ -f "$SSHD_CONF" ]; then
    log "${YELLOW}[WARNUNG]${NC} SSH wird NICHT automatisch gehaertet."
    log "           'y' deaktiviert Passwort-Login – du kannst dich AUSSPERREN, wenn kein Key existiert!"
    read -r -p "SSH jetzt haierten (PasswordAuthentication no, PermitRootLogin prohibit-password)? [y/N]: " SSH_IN
    case "${SSH_IN:-N}" in
        y|Y|ja|JA)
            SUDO_USER_NAME="${SUDO_USER:-}"
            ROOT_KEYS=no; [ -s /root/.ssh/authorized_keys ] && ROOT_KEYS=yes
            USER_KEYS=no; [ -n "$SUDO_USER_NAME" ] && [ -s "/home/${SUDO_USER_NAME}/.ssh/authorized_keys" ] && USER_KEYS=yes
            if [ "$ROOT_KEYS" = yes ] && [ "$USER_KEYS" = yes ]; then
                cp -a "$SSHD_CONF" "${SSHD_CONF}.bak.$(date +%Y%m%d_%H%M%S)"
                sed -i -E -e 's/^#?PasswordAuthentication .*/PasswordAuthentication no/' \
                    -e 's/^#?PermitRootLogin .*/PermitRootLogin prohibit-password/' \
                    -e 's/^#?PubkeyAuthentication .*/PubkeyAuthentication yes/' "$SSHD_CONF"
                systemctl restart ssh 2>>"$LOG_FILE" && ok "SSH gehaertet (Opt-in + Key-Pruefung bestanden)." || err "SSH-Neustart fehlgeschlagen"
            else
                err "SSH-Haertung verweigert: authorized_keys fehlt. sshd_config UNVERAENDERT."
            fi ;;
        *) info "SSH bleibt unveraendert." ;;
    esac
fi

log "${GREEN}"
log "=============================================================="
log " ZUSAMMENFASSUNG DER INSTALLATION"
log "=============================================================="
log "Domain:            ${FRIENDICA_DOMAIN}"
log "Aufruf:            http://${FRIENDICA_DOMAIN} (Web-Installation abschließen)"
log "Installationsverz. ${FRIENDICA_DIR} (Version: ${FRIENDICA_VERSION})"
log "Datenbank:         friendica / Benutzer: friendica (Passwort: bei der Eingabe vergeben, wird hier NICHT ausgegeben)"
log "Cache:             Redis lokal – nach Web-Install in config/local.config.php: cache_driver=redis"
log "PHP:               ${PHP_VERSION}"
log "Installations-Log: ${LOG_FILE}"
log "Backups:           /home/friendica_backups (täglich, 14 Tage)"
log "Apache-VHost:      /etc/apache2/sites-available/friendica.conf"
log "MariaDB-Config:    /etc/mysql/mariadb.conf.d/99-friendica.cnf"
log "--------------------------------------------------------------"
log "Nächste Schritte:"
log " 1. Web-Installation unter http://${FRIENDICA_DOMAIN}/install durchführen"
log "    (Admin-Account dabei anlegen – Zugangsdaten im Passwort-Manager speichern)"
log " 2. HTTPS via Let's Encrypt: certbot --apache -d ${FRIENDICA_DOMAIN}"
log " 3. Admin-2FA in den Friendica-Einstellungen aktivieren"
log "=============================================================="
log "${NC}"
