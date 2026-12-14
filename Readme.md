# Friendica Installationsskript für Debian stable

Automatisierte Installation von [Friendica](https://friendica.github.io/) auf einem
Debian stable Server (getestet auf Debian 13 "Trixie") mit Apache2, MariaDB und Redis.

## Dateien

| Datei | Zweck |
|---|---|
| `install_friendica_Debian.sh` | Das Installationsskript (ausführbar) |
| `Readme.md` | Diese Dokumentation |
| `Archiv/` | Ältere Skriptversionen und die ursprüngliche Anweisung – wird nicht verändert |

## Voraussetzungen

- Debian stable (frische Installation empfohlen)
- Ausführung als **root** mit Internetzugang
- Eine Domain oder IP-Adresse, unter der Friendica erreichbar sein soll

## Ausführung

```bash
chmod +x install_friendica_Debian.sh
sudo ./install_friendica_Debian.sh
```

## Anpassungen vor dem Start

Die **Domain bzw. IP-Adresse** wird während der Ausführung **interaktiv abgefragt**
(Default: `FRIENDICA_DOMAIN` im Skript-Kopf, kann dort auch fest eingetragen werden).

Die **Friendica-Version** wird ebenfalls abgefragt: `stable` (Default), `develop`
oder ein konkreter git-Tag. Passend dazu werden auch die Addons ausgecheckt.

Das **Datenbank-Passwort** wird ebenfalls interaktiv abgefragt.

## Zusammenfassung nach der Installation

Am Ende gibt das Skript eine Zusammenfassung aus (Domain, Pfade, Datenbankname/-benutzer,
Log- und Backup-Pfade, nächste Schritte). **Passwörter werden aus Sicherheitsgründen
nicht ausgegeben** – weder im Terminal noch im Logfile. Admin-Zugangsdaten legst du bei
der Web-Installation an und speicherst sie in einem Passwort-Manager.

## Was das Skript automatisch erledigt

1. **System aktualisieren** (`apt-get update && upgrade`)
2. **Systemdaten ermitteln**: RAM, CPU-Kerne und Architektur
3. **PHP installieren**: Version wird automatisch erkannt (oder neueste verfügbare
   gewählt), inklusive aller von Friendica benötigten Extensions
   (curl, gd, mbstring, mysql, xml, zip, intl, bcmath, gmp, opcache, optional imagick/redis)
4. **Apache2 installieren/konfigurieren**: Module `rewrite` und `headers`, angepasste
   `php.ini` (memory_limit 512M, upload 64M, max_execution_time 300)
5. **MariaDB installieren und optimieren**: optimierte Konfiguration
   (`/etc/mysql/mariadb.conf.d/99-friendica.cnf`) auf Basis von RAM und CPU-Kernen,
   z. B. `innodb_buffer_pool_size` = 60 % des RAM (256M–4G)
6. **Redis installieren** (falls nicht vorhanden) und als Cache in die
   `local.config.php` eintragen
7. **Friendica herunterladen** (git clone, gewählte Version) nach `/var/www/html/friendica`,
   inkl. Composer-Abhängigkeiten (`bin/composer.phar run install:prod`) und
   **Addons** von `https://git.friendi.ca/friendica/friendica-addons` nach
   `/var/www/html/friendica/addon`
8. **Datenbank anlegen**: Datenbank `friendica`, Benutzer `friendica` mit dem
   abgefragten Passwort
9. **Berechtigungen setzen** (www-data), `local.config.php` auf `640`
10. **Backups**: Vor jeder Konfigurationsänderung wird eine timestamped
    `*.bak.*`-Datei erstellt (php.ini, my.cnf, sshd_config, redis.conf)

## Sicherheitsmaßnahmen (automatisch umgesetzt)

- **Firewall (ufw)**: nur Ports 22, 80, 443 offen
- **SSH-Härtung**: `PasswordAuthentication no`, `PermitRootLogin prohibit-password`, Key-Only
- **Fail2ban**: Brute-Force-Schutz für SSH und Apache
- **Automatische Sicherheitsupdates** via `unattended-upgrades`
- **Apache**: `ServerTokens Prod`, `ServerSignature Off`, `TraceEnable Off`, `Options -Indexes`, Sicherheits-Header (nosniff, X-Frame-Options, Referrer-Policy)
- **PHP**: `expose_php=Off`, `display_errors=Off`, `disable_functions` (exec, shell_exec, system u. a.)
- **MariaDB**: `bind-address = 127.0.0.1`, `skip-name-resolve`, eigener DB-User nur für `friendica.*`
- **Redis**: `bind 127.0.0.1`, `protected-mode yes`
- **Dateirechte**: `local.config.php` nur für Owner/Group lesbar (640)
- **Backups**: tägliches `mysqldump` + `local.config.php` nach `/home/friendica_backups` (700, 14 Tage Aufbewahrung)
- **Logrotate** für `/home/friendica_install.log`
- **Friendica-Worker** als Cronjob alle 5 Minuten (www-data)

> **Achtung SSH**: Nach der Härtung ist nur noch Login per SSH-Key möglich.
> Stelle sicher, dass ein Key für root bzw. deinen Benutzer hinterlegt ist
> (`~/.ssh/authorized_keys`), **bevor** du eine bestehende SSH-Sitzung schließt.

## Manuelle Schritte nach dem Skript

1. Rufe die Web-Installation auf: `http://deine-domain.de`
2. Gib im Web-Installer die Datenbankdaten ein:
   - Datenbankname: `friendica`
   - Benutzer: `friendica`
   - Passwort: das beim Skript gewählte Passwort
3. **HTTPS einrichten** (empfohlen), z. B. mit Let's Encrypt:

   ```bash
   sudo apt-get install certbot python3-certbot-apache
   sudo certbot --apache -d deine-domain.de
   ```

## Hinweise

- Das Installations-Log liegt unter `/home/friendica_install.log` (mit Logrotate).
- Backups liegen unter `/home/friendica_backups` (täglich, 14 Tage).
- **Admin-2FA** ist nicht automatisiert – aktiviere es nach der Web-Installation manuell in den Friendica-Admin-Einstellungen.
- Die PHP-Version wird automatisch erkannt. Sind **mehrere** PHP-Versionen
  installiert, kann es zu Konflikten kommen – ggf. nicht benötigte Versionen vorher
  entfernen (`apt-get remove phpX.Y-*`).
- Läuft das Skript erneut, wird eine bestehende Friendica-Installation per
  `git pull` aktualisiert statt neu geklont.
