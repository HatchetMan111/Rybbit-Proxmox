# Drittkomponenten / Third-Party Notices

Dieses Repository enthält eigene Installer-Skripte und Dokumentation (MIT, siehe `LICENSE`).
Zur Laufzeit lädt der Installer folgende unveränderte Upstream-Komponenten von offiziellen Quellen:

| Komponente | Version (Stand 2026-12-30) | Lizenz | Quelle |
|---|---|---|---|
| Rybbit (`rybbit-io/rybbit`) | v2.10.0 (Installer pinnt das letzte stabile Release) | AGPL-3.0 | https://github.com/rybbit-io/rybbit |
| `ghcr.io/rybbit-io/rybbit-backend` | Release-Tag (z. B. `v2.10.0`) | AGPL-3.0 | Ghcr.io (offizielle Upstream-Images) |
| `ghcr.io/rybbit-io/rybbit-client` | Release-Tag (z. B. `v2.10.0`) | AGPL-3.0 | Ghcr.io (offizielle Upstream-Images) |
| ClickHouse Server (`clickhouse/clickhouse-server`) | 26.3.62.3 (aus Upstream-Compose) | Apache-2.0 | Docker Hub |
| PostgreSQL (`postgres`) | 17.4 (aus Upstream-Compose) | PostgreSQL License | Docker Hub |
| Redis (`redis`) | 8.6.4-alpine (aus Upstream-Compose) | AGPL-3.0 / RSALv2 / SSPLv1 (Dual/Triple) | Docker Hub |
| Caddy (`caddy`) | 2.11.9 (aus Upstream-Compose) | Apache-2.0 | Docker Hub |
| Debian GNU/Linux (LXC-Template) | 13 (Fallback 12) | diverse freie Lizenzen | Proxmox `pveam` |

Hinweise:

- Die Container-Images werden **nicht** in dieses Repository gebündelt, sondern beim Install bzw. Update
  von den offiziellen Registries (`ghcr.io`, Docker Hub) gezogen. Es werden keine fremden Binaries
  weiterverbreitet.
- Rybbit steht unter **AGPL-3.0**. Wer die Software über ein Netzwerk öffentlich zugänglich betreibt,
  sollte die AGPL-Pflichten (insbesondere Quellcode-Angebot/Verfügbarkeit der eingesetzten Version)
  beachten; die offiziellen Images und der Upstream-Quellcode sind öffentlich verfügbar.
- Marks/Logos Dritter (u. a. Rybbit) werden nur beschreibend genannt; es besteht keine Zugehörigkeit
  zum Upstream-Projekt.
- Alle Angaben ohne Gewähr; dies ist keine Rechtsberatung.
