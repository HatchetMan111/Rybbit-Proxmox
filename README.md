# 📊 Rybbit – Proxmox VE Installer (LAN)

Ein-Klick-Installer (LXC, Community-Scripts-Stil) für **[Rybbit](https://github.com/rybbit-io/rybbit)** (AGPL-3.0) – eine datenschutzfreundliche Open-Source-Alternative zu Google Analytics mit Organisationen, Rollen (Owner/Admin/Editor/Member/Viewer), unbegrenzten Websites, Funnels, Retention, User Journeys, Session-Replays, Web Vitals, Fehler-Tracking und Live-Dashboard.

Der Installer legt einen unprivilegierten Debian-13-LXC an, installiert Docker CE und startet den offiziellen **Docker-Compose-Stack** (Caddy, ClickHouse, PostgreSQL, Redis, Node-Backend, Next.js-Client) im **LAN-Modus auf Port 8779** (`http://<CT-IP>:8779`). Die Version wird auf das letzte stabile Rybbit-Release gepinnt (Fallback `v2.10.0`).

<!-- Vorschaubild folgt nach Live-Test -->
<!-- ![Vorschaubild der Web-UI von Rybbit](docs/preview.png) -->

> **Wichtig – LAN ist Test/Intranet:** Diese Version ist bewusst als LAN-HTTP-Installer auf Port **8779** gebaut. Für das Tracking einer **öffentlichen HTTPS-Webseite** muss Rybbit zusätzlich über **HTTPS** erreichbar sein (Domain + Reverse Proxy), weil Browser ein `http://…/api/script.js` auf einer HTTPS-Seite als Mixed Content blockieren. Details im Abschnitt [HTTPS & Tracking](#https--tracking).

## Installation (One-Liner)

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit `--`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)" -- --non-interactive --id 150 --admin-email admin@example.de
```

**Was das Script tut:** Community-Check (kein offizielles Script) → lädt das Upstream-`docker-compose.yml` passend zum gepinnten Release und prüft die erwarteten Marker → wählt Storage (Thin-Pool nur mit Reserve) und Debian-Template (mit Arch-Filter) → legt einen unprivilegierten Debian-13-LXC an (`hostname rybbit`, `nesting=1,keyctl=1`, `onboot=1`) → installiert Docker CE aus dem offiziellen Debian-Repo (Pakete per `dpkg -s`/`apt-get check` verifiziert, Log-Rotation in `/etc/docker/daemon.json`) → schreibt Compose, LAN-Override (`docker-compose.override.yml`: nur Port 8779, `NODE_ENV=development` für HTTP-taugliche Cookies), Caddyfile (`:8779`, HTTP) und `/opt/rybbit/.env` (Rechte `600`, zufällige Secrets) → `docker compose --profile with-webserver pull` → systemd-Unit `rybbit.service` (oneshot, `RemainAfterExit`, `docker compose up -d`) → Verifikation: `systemctl is-active`, `GET /api/health` = 200, Web-UI `/` = 200, `/api/script.js` = 200 → legt das Admin-Konto per Better-Auth-API an, setzt `DISABLE_SIGNUP=true`, prüft `disableSignup: true` und verifiziert den Login mit dem gewählten Passwort (Cookie ohne `Secure`-Flag, Session via `/api/auth/get-session`).

### Ressourcen

| Lastprofil | vCPU | RAM | Disk | Hinweis |
|---|---|---|---|---|
| Standard (empfohlen) | 2 | 4096 MB | 20 GB | 6 Container (Images zusammen ~1,1 GB Download, ~2,5–3 GB entpackt), OS + Docker + DB-Volumes; Upstream nennt ≥ 2 GB RAM |
| Knapp / Test | 2 | 3072–4096 MB | 8–12 GB | Nur kleine Datenmengen, keine/viele wenige Replays; 8 GB reichen für einen Testlauf, sind aber knapp |
| Viele Replays / Traffic | 4 | 8192 MB | 40 GB+ | Session-Replays (ClickHouse) und lange Aufbewahrung brauchen Disk/RAM |

Default: **2 vCPU, 4096 MB RAM, 2048 MB Swap, 20 GB Disk**, unprivileged, `onboot: 1`, DHCP auf `vmbr0`, Web-Port **8779**. Storage automatisch (Thin-Pool zuerst, aber nur mit 25 %/min. 5 GB Reserve; sonst `dir`/`lvm` mit genug Platz; sonst Abbruch vor `pct create`).

### Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | `pvesh get /cluster/nextid` (CT- und VM-IDs beachtet) |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool mit Reserve zuerst) |
| `--template-storage S` | Template-Storage | `local` |
| `--disk GB` | Root-Disk | `20` (mind. 4; 8 GB für Tests möglich) |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `4096` |
| `--swap MB` | Swap | `2048` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` / `--gateway IP` | statische IP statt DHCP | `dhcp` |
| `--ct-password PW` | Root-Passwort des CT (verdeckt/ generiert) | automatisch generiert |
| `--privileged` | privilegierten CT statt unprivileged | unprivileged |
| `--admin-email EMAIL` | E-Mail des ersten Admin-Kontos | `admin@rybbit.local` |
| `--admin-password PW` | Admin-Passwort (mind. 12 Zeichen, keine Leerzeichen/Quotes/Backslash) | interaktiv verdeckt gefragt; sonst generiert + in Summary |
| `--version TAG` | Rybbit-Release-Tag (z. B. `v2.10.0` oder `2.10.0`) | letztes stabiles GitHub-Release |
| `--update` | Compose/Images aktualisieren, Konfiguration/Daten/Secrets erhalten | – |
| `--status` | CT, Dienst, HTTP-Health, Version, URL, Signup/Telemetrie-Status | – |
| `--uninstall [--yes]` | Container inkl. Datenbank-Volumes löschen (`--purge`) | – |
| `--force` | bestehenden eigenen CT löschen + neu installieren (braucht `--yes` bzw. Rückfrage) | – |
| `--non-interactive` | keine Rückfragen (Defaults / Env-Vars) | – |
| `--debug` | Bash-Trace (`set -x`) | – |

Umgebungsvariablen: `CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV STATIC_IP GATEWAY CT_PASSWORD ADMIN_EMAIL ADMIN_PASSWORD APP_PASSWORD APP_VERSION`.

## Update / Status / Deinstall

```bash
# Update über denselben veröffentlichten One-Liner (neuestes Release, .env + Docker-Volumes bleiben erhalten)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)" -- --update --id <CTID>

# Status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)" -- --status --id <CTID>

# Entfernen (inkl. ClickHouse/Postgres/Redis-Volumes = weg; vorher Backup/Snapshot!)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)" -- --uninstall --id <CTID> --yes
```

Das Update lädt das Upstream-Compose passend zum neuen Release, sichert die alten Dateien als `*.bak` in `/opt/rybbit`, behält `.env`-Secrets, Admin-Mail und eigene Einträge, zieht die neuen Images (bei Fehlschlag werden die alten Dateien wiederhergestellt) und startet den Stack über `systemctl restart rybbit` neu. Ändert sich die CT-IP (LAN-Modus), passt `--update` `BASE_URL`/`DOMAIN_NAME` automatisch an.

## HTTPS & Tracking

Rybbit bindet Websites per Tracking-Snippet ein. Das Snippet aus der Web-UI (Organisation → Website anlegen → Settings/Install) sieht so aus:

```html
<script src="http://<CT-IP>:8779/api/script.js?siteId=1" defer></script>
```

- **LAN-Test:** Auf einer HTTP-Testseite (oder per `localhost`) funktioniert das Snippet mit der LAN-URL. Der Installer nutzt dafür `NODE_ENV=development` im Backend, weil Rybbit/Better Auth bei `production` Cookies mit `Secure`/`SameSite=None` setzt – die sendet ein Browser über `http://<IP>:8779` nicht, Login wäre unmöglich. (Die Log-Stufe ist dadurch `debug`; für öffentlichen Betrieb siehe unten.)
- **Öffentliche HTTPS-Website:** Das Script muss über **HTTPS mit vertrauenswürdigem Zertifikat** erreichbar sein, sonst blockiert der Browser es (Mixed Content) und Besucher werden nicht gezählt. Dafür einen Reverse Proxy mit TLS (Domain, z. B. `analytics.deine-domain.de`) vor Rybbit setzen und `BASE_URL`/`DOMAIN_NAME` in `/opt/rybbit/.env` auf `https://analytics.deine-domain.de` umstellen; im Produktivbetrieb gehört `NODE_ENV=production` (Secure-Cookies) in den LAN-Override-Block bzw. in ein eigenes Compose-Override. Der Caddy im CT lauscht im LAN-Modus nur auf HTTP `:8779`; die TLS-Terminierung kann auf dem Host/Proxy davor passieren (Proxy leitet `/` an `http://<CT-IP>:8779`).
- **Adblocker:** Client-Tracker werden von einem Teil der Besucher blockiert. Für lückenlose Zählung zusätzlich serverseitige Events/Reverse-Proxy-Logs auswerten (z. B. das bestehende GeoMetrikks).
- **Datenschutz:** Rybbit ist im Standard cookielos (Besucher-ID nur im Speicher; `localStorage` nur bei Feature-Flags); Session-Replays sind personenbezogene Aufzeichnungen und brauchen eine Rechtsgrundlage plus Maskierung. Siehe [Rechtliches](#rechtliches).

## Produktiv nutzen – Schritt für Schritt

1. **Vorbereiten & sichern:** Snapshot/Backup des Proxmox-Hosts bzw. der bestehenden CTs/VMs anlegen (`vzdump`), Storage-Platz prüfen (`pvesm status`), feste IP oder DHCP-Reservierung für den CT einplanen (die LAN-`BASE_URL` hängt an der IP).
2. **Installieren:** One-Liner auf dem Proxmox-Host als root ausführen; Abfragen (Container-ID, CPU/RAM/Disk, ggf. statische IP, Root-Passwort, Admin-E-Mail, Admin-Passwort) beantworten. URL, CTID und Admin-Zugang aus der Summary notieren.
3. **Erster Login & Zugänge:** `http://<CT-IP>:8779` öffnen, mit der Admin-E-Mail und dem gewählten Passwort anmelden. Passwort in **Settings → Account → Change Password** ändern, 2FA aktivieren. In der UI eine **Organisation + Website** anlegen; weitere Nutzer legt der Admin in der Organisation an (E-Mail, Name, Passwort, Rolle) – die öffentliche Registrierung ist bereits deaktiviert.
4. **Netzwerk & Absicherung:** Port 8779 nur im LAN/VPN erreichbar lassen; CT-Firewall/PVE-Firewall prüfen. Keine direkte Freigabe ins Internet. Für öffentliche Websites HTTPS-Reverse-Proxy vor den CT setzen (siehe oben) und `BASE_URL` auf die HTTPS-Domain umstellen; Zugriff auf die Admin-UI ggf. per VPN/IP-Allowlist beschränken.
5. **App konfigurieren:** In der UI Domain der Website eintragen, Tracking-Snippet einbauen und das erste Event prüfen (Live-Dashboard). Optional Session-Replay, Web Vitals, Fehler-Tracking, Funnels und Ziele aktivieren. Zeitzone des CT ist `Europe/Berlin`.
6. **Backup einrichten & testen:** Wichtig sind das Docker-Volume `rybbit_postgres-data` (Konten, Orgs, Sites, Einstellungen) und `rybbit_clickhouse-data` (Events, Replays) sowie `/opt/rybbit/.env` (Secrets). Nächtlicher `vzdump`-Job (CT im laufenden Betrieb oder gestoppt) auf ein zweites Ziel; **einmal eine Wiederherstellung proben**. Zusätzlich für logische Backups:
   - Postgres: `pct exec <CTID> -- bash -c 'cd /opt/rybbit && docker compose exec -T postgres pg_dump -U rybbit analytics > /root/rybbit-pg.sql'`
   - `.env` sichern: `pct exec <CTID> -- cat /opt/rybbit/.env > /root/rybbit.env.bak` (Rechte `600` auf dem Host setzen)
   - ClickHouse/Volumes: CT-Snapshot oder `vzdump`; für konsistente Sicherung vorher `systemctl stop rybbit` und danach `systemctl start rybbit`.
7. **Updates:** Regelmäßig mit `--update` über denselben veröffentlichten One-Liner aktualisieren; vorher Backup, danach `--status` und Login prüfen. Release-Tag bleibt in `/opt/rybbit/.env` als `RYBBIT_IMAGE_TAG` dokumentiert.
8. **Betrieb & Monitoring:** `--status` (Service/HTTP/Version), `systemctl status rybbit`, `journalctl -u rybbit -n 100`, `pct exec <CTID> -- bash -c 'cd /opt/rybbit && docker compose --profile with-webserver ps'`; Disk-Auslastung des CTs/Volumes beobachten (`ClickHouse` wächst mit Events/Replays). Einmal `pct reboot <CTID>` testen (Autostart + Erreichbarkeit).
9. **Sicherheit regelmäßig prüfen:** OS- und Rybbit-Updates, starke individuelle Passwörter, 2FA für Admins, keine Standard-Zugänge, öffentliche Registrierung bleibt aus, Logs auf Secrets prüfen, Backups auf unveränderliches/offline Ziel.
10. **Deinstallation / Datenlöschung:** `--uninstall --yes` entfernt den CT inklusive Docker-Volumes (Events, Konten, Replays) unwiderruflich. Eigene Backups/Snapshots separat löschen; Aufbewahrungsfristen (DSGVO) prüfen.
11. **Rechtliches & Grenzen:** AGPL-3.0-Upstream, Datenschutz und bekannte Einschränkungen siehe unten. Öffentliche/gewerbliche Bereitstellung nur nach rechtlicher Prüfung (Impressum, Datenschutzerklärung, ggf. AVV/TOM).

## Bekannte Stolpersteine

- **LAN-HTTP + Cookies:** Ohne die `NODE_ENV=development`-Zeile im LAN-Override würde Better Auth `Secure`-Cookies setzen; Login über `http://<CT-IP>:8779` scheitert dann. Der Installer prüft das explizit und bricht mit klarer Meldung ab.
- **`!override` in `docker-compose.override.yml`:** Ersetzt die Upstream-Ports 80/443 durch `8779:8779`. Benötigt Docker Compose ≥ 2.24 (wird mit aktuellem Docker CE installiert). Der Installer prüft `docker compose config -q` vor dem Start.
- **IP-Wechsel bei DHCP:** `BASE_URL` lautet `http://<CT-IP>:8779`; bei neuer IP schlägt Login/CORS fehl. Statische IP oder DHCP-Reservierung nutzen; nach IP-Wechsel `--update` ausführen (aktualisiert die URL automatisch).
- **Mixed Content:** Ein HTTP-Tracking-Script funktioniert nicht auf einer HTTPS-Website. LAN-Modus ist kein Ersatz für HTTPS-Reverse-Proxy im Produktivbetrieb.
- **Docker-in-LXC:** braucht `nesting=1,keyctl=1` (setzt der Installer); unprivileged Standard. 4 GB RAM ist die empfohlene Größe (Upstream: min. 2 GB), 20 GB Disk wegen Images/ClickHouse.
- **Kein Mailversand:** Im Selfhost ist Resend nicht konfiguriert (`IS_CLOUD=false`); Einladungs-E-Mails werden nicht versendet. Der Admin legt Nutzer direkt in der Organisation an bzw. Nutzer brauchen ein bestehendes Konto. Kein Blocker für den Betrieb.
- **Session-Replays:** standardmäßig nur aktiv, wenn in der Site-Konfiguration eingeschaltet; Aufzeichnungen können sensible Daten enthalten → Maskierung/Consent prüfen.
- **Datenverlust bei Uninstall:** `--uninstall` löscht den kompletten CT inkl. Docker-Volumes. Vorher Snapshot/Backup ziehen.

## Sicherheitshinweis

Vor der Installation Backup/Snapshot der bestehenden CTs/VMs bzw. der PVE-Konfiguration ziehen. Der Container läuft unprivileged (`nesting=1,keyctl=1`), `.env` hat Rechte `600`, Datenbank-/Redis-Ports sind nur auf `127.0.0.1` im CT gebunden, nach außen lauscht nur Caddy auf 8779. Admin- und Root-Passwörter werden nur einmal in der Install-Summary angezeigt; die Logdatei ist `600` (root). Port 8779 nur im LAN/VPN erreichbar lassen; für Internetzugriff HTTPS-Reverse-Proxy mit Zugriffsschutz davor.

## Live-Nachweis

_(wird nach dem Live-Test auf ProxSmartHome ergänzt)_

## Rechtliches

- **Lizenz:** MIT für Installer und Dokumentation – siehe [LICENSE](LICENSE). Upstream: [Rybbit](https://github.com/rybbit-io/rybbit), AGPL-3.0.
- **Drittkomponenten:** siehe [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) (Rybbit, ClickHouse, PostgreSQL, Redis, Caddy, Debian-Template; alle unverändert von offiziellen Quellen).
- **Datenschutz:** Läuft vollständig lokal im Container; keine Rybbit-Telemetrie (`DISABLE_TELEMETRY=true`), keine externen CDNs/Analytics im Selfhost (die Cloud-Tracker im Client sind an `app.rybbit.io`/`demo.rybbit.com` gebunden). Je nach Website-Konfiguration werden Besucher-Events, Seiten-URLs, Referrer, User-Agent, Geo-Infos und optional Session-Replays in ClickHouse/Postgres gespeichert. Verantwortlich für Rechtsgrundlage, Datenschutzerklärung und Löschkonzept ist der Betreiber. Löschung über `--uninstall` sowie Backups separat.
- **Betrieb:** Nur im eigenen Netz/VPN betreiben. Öffentliche oder gewerbliche Bereitstellung (Impressum, Datenschutzerklärung, AVV, TOM, AGPL-Pflichten) liegt in der Verantwortung des Betreibers. Für Tracking auf öffentlichen Websites gelten DSGVO/TTDSG/ePrivacy – bitte rechtlich prüfen (keine Rechtsberatung).
- **Haftung:** Software wird ohne Gewähr bereitgestellt; Nutzung auf eigene Verantwortung. Keine Rechtsberatung.
