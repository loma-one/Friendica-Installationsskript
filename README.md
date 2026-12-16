# Friendica-Installation für Debian – README für Endnutzer

`install_friendica_debian.sh` richtet einen Debian-Server (stable) automatisch so ein, dass du
Friendica direkt im Browser installieren kannst. Das Skript **ändert nichts an der
Friendica-Konfiguration selbst** – die eigentliche Einrichtung machst du anschließend
bequem über den Web-Installer.

## Was du brauchst

- Einen frisch aufgesetzten Debian-Server (stable), z. B. eine VM oder einen Root-Server
- Root-Zugang (`sudo`) und eine Internetverbindung
- Eine Domain oder IP-Adresse, unter der Friendica später erreichbar sein soll

## So startest du die Installation

```bash
sudo ./install_friendica_debian.sh
```

Das Skript begrüßt dich mit einer kurzen Übersicht und fragt vor dem Start, ob du
weitermachen möchtest.

## Was das Skript abfragt

| Frage | Bedeutung |
|---|---|
| Domain oder IP-Adresse | Adresse, unter der Friendica erreichbar ist |
| Passwort für die Datenbank | Wird sicher abgefragt (keine Anzeige) und im Log **nicht** gespeichert |
| Friendica-Version | `stable` (empfohlen), `develop` oder ein Release-Tag wie `2026.08-rc` |
| Firewall (ufw)? `[j/N]` | Optional: nur Ports 22, 80, 443 öffnen |
| Fail2ban? `[j/N]` | Optional: Schutz gegen Brute-Force-Angriffe |
| Mailserver (Postfix)? `[j/N]` | Optional: damit Friendica Mails (z. B. Passwort-Vergessen) senden kann |
| SSH härten? `[y/N]` | Optional: nur noch Login per SSH-Key. **Nur aktivieren, wenn du bereits einen Key hinterlegt hast!** |

Standard bei allen optionalen Fragen ist **Nein** – das System bleibt unverändert,
wenn du einfach Enter drückst.

## Was automatisch passiert

1. **Systembasis**: System aktualisieren, Apache2, PHP mit allen von Friendica
   benötigten Extensions, MariaDB (an deinen RAM angepasst), Redis (lokal als Cache)
2. **Datenbank**: Datenbank `friendica` und Benutzer `friendica` werden angelegt
3. **Erreichbarkeit prüfen**: Apache/PHP und MariaDB werden getestet
4. **Backups & Cron**: tägliche Backups nach `/home/friendica_backups`, Logrotate,
   Friendica-Worker alle 5 Minuten
5. **Apache-VHost**: wird für deine Domain eingerichtet
6. **Friendica herunterladen**: Klon von GitHub inkl. Addons und allen Composer-Abhängigkeiten
   nach `/var/www/html/friendica`, korrekte Dateirechte und `.htaccess`

Vor jeder Konfigurationsänderung legt das Skript automatisch eine `*.bak`-Sicherung an.

## Der letzte Schritt – den du selbst machst

Nach erfolgreichem Lauf erscheint eine Zusammenfassung. Rufe dann im Browser auf:

```
http://deine-domain.de/install
```

Dort legst du den Admin-Account an und trägst die Datenbankdaten ein:

- **Datenbank-Host:** `localhost`
- **Datenbankname:** `friendica`
- **Benutzer:** `friendica`
- **Passwort:** das Passwort, das du beim Skript eingegeben hast

Speichere die Admin-Zugangsdaten in einem Passwort-Manager.

## Danach empfohlen

1. **HTTPS aktivieren** (Let's Encrypt):
   ```bash
   sudo apt-get install certbot python3-certbot-apache
   sudo certbot --apache -d deine-domain.de
   ```
2. **Admin-2FA** in den Friendica-Einstellungen aktivieren

## Wichtige Hinweise

- **Log:** `/home/friendica_install.log`
- **Backups:** `/home/friendica_backups` (täglich, 14 Tage aufbewahrt)
- **Passwörter** werden weder im Terminal noch im Log ausgegeben
- Das Skript legt **keine** `config/local.config.php` an – das übernimmt der
  Web-Installer, damit `/install` erreichbar bleibt
- **SSH-Härtung nur mit Bedacht:** aktiviere sie nur, wenn dein SSH-Key in
  `~/.ssh/authorized_keys` eingetragen ist, sonst sperrst du dich aus

## Dateien im Projekt

| Datei | Zweck |
|---|---|
| `install_friendica_debian.sh` | Aktuelles Installationsskript (Phase 1–3) |
| `Readme.md` | Ältere Dokumentation zum Vorgängerskript |
| `Archiv/` | Archivierte Skriptversionen – wird nicht verändert |
