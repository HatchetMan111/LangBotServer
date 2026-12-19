# LangBotServer

One-Liner-Installer, der [LangBot](https://github.com/langbot-app/LangBot)
(nativ, ohne Docker) als unprivilegierten LXC-Container auf Proxmox VE
einrichtet — im Muster der Community-Scripts, aber als eigenständiges
zweiteiliges Script (Host + In-Container), weil es zum Stand 2026-12-14
**keinen offiziellen Installer** bei `community-scripts/ProxmoxVE` gibt
(`ct/langbot.sh` existiert dort nicht; nur `langflow`, `langfuse`,
`languagetool` sind vorhanden).

Getestet auf **Proxmox VE 9.1.1** (Debian-12-Template): Installation,
Health-Check, Reboot und Update-Lauf.

## One-Liner

Als `root` in der Proxmox-Shell ausführen (vorher Backup/Snapshot des Hosts):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main/ct/langbot.sh)"
```

Das Script begrüßt dich, wartet auf Enter (Backup-Hinweis) und fragt dann
interaktiv ab — jeder Wert mit sinnvollem Default, Enter übernimmt ihn:

| Abfrage | Default | Hinweis |
|---|---|---|
| Container-ID | nächste freie ab 100 | Belegte IDs (auch VMs oder verwaiste Volumes) werden automatisch übersprungen |
| RAM in MB | 4096 | min. 2048 |
| CPU-Kerne | 2 | 1–32 |
| Disk in GB | 12 | min. 8 |
| Storage für rootdir | `local-lvm` (falls vorhanden) | alle `rootdir`-Storages werden vorher gelistet |
| Linux-Bridge | `vmbr0` | muss existieren |
| IP-Modus | `dhcp` | oder statisch als CIDR, z. B. `10.120.1.150/24` → dann wird zusätzlich das Gateway gefragt |
| Nameserver | `1.1.1.1 9.9.9.9` | |
| Unprivileged? | `1` (ja) | `0` nur mit ausdrücklicher Warnung + JA-Bestätigung |
| WebUI-Port | 5300 | Upstream-Default |

### Nicht-interaktiv / unbeaufsichtigt

Jede Abfrage lässt sich per Umgebungsvariable vorbelegen; gesetzte Variablen
werden nicht mehr gefragt:

```bash
LANGBOT_CTID=104 LANGBOT_MEMORY=4096 LANGBOT_CORES=2 LANGBOT_DISK=12 \
LANGBOT_STORAGE=local-lvm LANGBOT_BRIDGE=vmbr0 LANGBOT_IP=dhcp \
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main/ct/langbot.sh)"
```

| Variable | Bedeutung |
|---|---|
| `LANGBOT_CTID` | Container-ID (Default: nächste freie) |
| `LANGBOT_MEMORY` | RAM in MB (2048–65536, Default 4096) |
| `LANGBOT_CORES` | vCPU (1–32, Default 2) |
| `LANGBOT_DISK` | Disk in GB (8–500, Default 12) |
| `LANGBOT_STORAGE` | Storage für rootdir (Default `local-lvm`) |
| `LANGBOT_BRIDGE` | Linux-Bridge (Default `vmbr0`) |
| `LANGBOT_IP` | `dhcp` oder CIDR (z. B. `10.120.1.150/24`) |
| `LANGBOT_GW` | Gateway (nur bei statischer IP) |
| `LANGBOT_DNS` | Nameserver (Default `1.1.1.1 9.9.9.9`) |
| `LANGBOT_UNPRIVILEGED` | `1` = unprivileged (Default), `0` = privileged (mit Warnung) |
| `LANGBOT_PORT` | WebUI-Port (Default 5300) |
| `LANGBOT_VERSION` | Version pinnen, z. B. `v4.12.2` (Default: neueste stabile) |
| `FORCE=1` | vorhandenen langbot-CT zerstören und neu aufsetzen |

## Was das Script macht

1. Prüft Root-Rechte und Proxmox-Befehle, fragt die Werte oben ab und
   validiert sie (Ganzzahlen, IP/CIDR, Bridge existiert, Storage existiert,
   freie CT-ID inkl. VM- und Volumen-Kollisionen).
2. Aktualisiert die Template-Liste (`pveam update`), lädt bei Bedarf
   `debian-12-standard` (Fallback: neuestes Debian-Standard-Template) und
   ermittelt den exakten Template-Volumenamen (PVE 9 verlangt den vollen
   Namen inkl. `.tar.zst`-Suffix).
3. Erstellt den Container mit `pct create` (unprivileged, `nesting=1`,
   `--onboot 1`, `--swap 1024`) und startet ihn.
4. Schiebt `install/langbot-install.sh` per `pct push` in den Container und
   führt es dort aus. Das In-Container-Script:
   - installiert System-Pakete (python3, curl, unzip, rsync, jq, build-tools),
     installiert `uv` per pip;
   - lädt das **offizielle Release-ZIP** `langbot-vX.Y.Z-all.zip` von
     `github.com/langbot-app/LangBot` (neueste stabile Version) und prüft die
     Struktur (`main.py` + `pyproject.toml`), bevor etwas übernommen wird;
   - synchronisiert die Abhängigkeiten mit `uv sync --python 3.12 --no-dev`
     als Dienst-User `langbot` (Python 3.12 hat die breiteste Wheel-Abdeckung;
     `--no-dev` lässt ruff/mypy/pytest & Co. weg; bis zu 3 Versuche bei
     Download-Timeouts);
   - legt den systemd-Dienst `langbot` an (`enable` + `restart`) mit
     Autostart bei CT-Boot;
   - wartet bis zu 15 Minuten auf `GET /healthz` (Erststart dauert je nach
     Maschine von ~30 Sekunden bis zu einigen Minuten: Importe,
     DB-Migrationen, Plugin-Runtime);
   - hinterlässt `/usr/local/sbin/langbot-update` für spätere Updates.
5. Verifiziert Service + `/healthz` vom Host aus und zeigt die Zusammenfassung
   mit Web-UI-URL, CT-ID, Log- und Update-Befehl.

Es wird **kein fremdes Script per Pipe ausgeführt**: geladen wird nur das
eigene In-Container-Script aus diesem Repo und das offizielle
LangBot-Release-Artefakt als Datei.

## Nach der Installation

1. **Web-UI öffnen:** `http://<CT-IP>:5300`
2. **Admin-Account anlegen:** Beim ersten Aufruf erscheint die Ersteinrichtung
   (solange kein Account existiert). Du gibst **E-Mail + Passwort** ein —
   die E-Mail ist gleichzeitig dein Login-Name (es gibt keinen separaten
   Benutzernamen). Es wird **keine Bestätigungsmail** verschickt und es gibt
   auf einer lokalen Instanz **keinen „Passwort vergessen“-Mailversand** —
   Passwort stark wählen und im Passwortmanager speichern. Nach dem ersten
   Account ist die offene Registrierung zu; weitere Nutzer lädst du aus dem
   Workspace per Einladung ein.
3. Unter **Models** ein LLM hinterlegen (OpenAI-kompatibler Endpunkt geht
   auch für OpenRouter, URL `https://openrouter.ai/api/v1` + Key + Modell-ID,
   oder lokales Ollama im LAN).
4. Unter **Chats** einen Agenten erstellen (Modell, Prompt, optional KB).
5. Unter **Bots** eine Plattform anlegen (Telegram-Token von
   [@BotFather](https://t.me/BotFather), Discord Client-ID+Token, Slack
   Socket-Mode-App-Level-Token) und mit dem Chat verbinden.

Telegram (Long-Polling), Discord (Gateway) und Slack (Socket Mode)
verbinden sich **ausgehend** — keine öffentliche URL, keine Portfreigabe
nötig. Nur Webhook-Plattformen (LINE, WeChat Official, WeCom, QQ Official,
WhatsApp Business) brauchen eine öffentliche HTTPS-Adresse →
Cloudflare Tunnel oder Reverse-Proxy (Caddy/Nginx) auf `:5300`, Callback-
Prefix in `data/config.yaml` (`api.webhook_prefix`) setzen.

**Tipp:** Bei DHCP kann die CT-IP sich nach einem Neustart ändern — für die
Web-UI eine statische IP (`LANGBOT_IP=…/24 LANGBOT_GW=…`) oder eine
DHCP-Reservierung in der FRITZ!Box einrichten.

## Update & Neuinstallation

- **Vom Host (empfohlen):** den One-Liner erneut ausführen. Existiert ein
  `langbot`-Container, erscheint ein Menü:
  `[1] Update` (Default, Daten bleiben) · `[2] Neuinstallation` (löscht den
  CT inkl. aller Daten, mit JA-Bestätigung) · `[3] Abbrechen`.
  Ohne TTY (z. B. per SSH-Script) wird automatisch das Update ausgeführt.
  Der Update-Pfad übernimmt den Port aus der CT-Konfiguration und wartet auf
  `/healthz`.
- **Im CT:** `pct exec <CTID> -- /usr/local/sbin/langbot-update`
  (sichert `data/` nach `/opt/langbot/backups/`, ersetzt nur den Code,
  baut die venv neu, startet neu, prüft `/healthz`). Ist die Version schon
  aktuell, wird nur sichergestellt, dass der Dienst läuft.
- **Version pinnen:** `LANGBOT_VERSION=v4.12.2` setzen.
- **Komplett neu:** `FORCE=1` oder Menüpunkt `[2]`.

Logs: `pct exec <CTID> -- journalctl -u langbot -f`

## Ressourcen-Empfehlung

| | Minimum | Empfohlen | Kommentar |
|---|---|---|---|
| CPU | 1 vCPU | **2 vCPU** | uv sync + Plugin-Runtime + KB-Embedding |
| RAM | 2 GB | **4 GB** (+1 GB Swap, setzt der Installer) | chromadb/Plugin-Prozesse spitzen |
| Disk | 8 GB | **12–16 GB** | Release-ZIP 91 MB → entpackt + `.venv` (uv-Deps ~1–2 GB) + Plugin-venvs unter `data/` wachsen |
| Port | 5300 | 5300 | WebUI **und** Webhook-Callback auf demselben Port (Upstream) |

Storage: Das rootdir des CT sollte auf einem Pool mit Platz liegen.
Die Storage-Auswahl listet alle `rootdir`-Storages und schlägt `local-lvm`
vor, falls vorhanden.

## Bekannte Stolpersteine (LXC)

- **Kein Docker im LXC — beabsichtigt.** Die optionale Box-Sandbox aus dem
  Upstream-Compose mountet `/var/run/docker.sock`, um Sandbox-Container zu
  spawnen. Das ist in einem unprivilegierten LXC nicht sauber möglich.
  Der Core läuft ohne Box weiter (Code-Ausführungstools der Sandbox sind
  dann aus, Chat/Agent/Workflows/Plugins funktionieren). Wer die Sandbox
  unbedingt braucht: kleine QEMU-VM statt LXC.
- **Erster Start dauert je nach Maschine ~30 Sekunden bis mehrere Minuten**
  (Importe, DB-Migrationen, Plugin-Runtime). Der Installer wartet bis zu
  15 Minuten auf `/healthz` — nicht abbrechen, solange der Dienst
  `active (running)` ist.
- **Python-Version:** Der Installer pinnt `uv sync --python 3.12` (uv lädt
  sich dafür selbstständig CPython 3.12 herunter, braucht ausgehendes Netz).
  Ohne Pin wählt uv das neueste erlaubte Python (3.15) — dafür haben manche
  Abhängigkeiten (`onnxruntime`) noch keine Wheels.
- **Unprivileged reicht:** Der Dienst läuft als System-User `langbot`
  (kein root im Gast nötig). `nesting=1` ist gesetzt (schadet nicht,
  hilft Plugin-Subprozessen). Privileged ginge nur mit ausdrücklicher
  Bestätigung im Installer — nicht nötig und nicht empfohlen.
- **Systemd im LXC:** Läuft als PID-1 im Debian-Template problemlos;
  Autostart per `systemctl enable` + CT `--onboot 1`.
- **`/opt/langbot/data` enthält API-Keys und die SQLite-DB** → CT-Backup/
  Snapshot bzw. die Update-Backups in `/opt/langbot/backups/` mitnehmen,
  nicht ins Git committen.
- **Nur eine Instanz pro Bot-Token pollen** (Telegram): Wenn dieselbe
  `langbot`-Instanz auf einem zweiten CT/Host aktiv ist, kommen keine
  Antworten an.
- **Abweichender Port** als 5300: wird beim Install best-effort über
  `api.port` in der erzeugten `config.yaml` gesetzt; schlägt das fehl,
  bleibt es bei 5300 (Warnung im Log). Default 5300 ist upstream-getestet.
  Beim Update wird der Port aus der `config.yaml` im CT gelesen.
- **Wissensdatenbank-Extras** (SeekDB/Milvus/Valkey) sind im Standard-
  `uv sync` nicht enthalten (Upstream-Doku) — für den Normalbetrieb egal.
- **PVE-9-Unterschiede** sind im Script bereits berücksichtigt:
  `--rootfs` statt `--disk`, `--ostype debian` statt `l26`, exakter
  Template-Volumenname, belegte IDs inkl. VMs/verwaister Volumes werden
  automatisch übersprungen.

## Sicherheit

- Container **unprivileged** per Default; privileged nur mit WARNUNG +
  Bestätigung.
- Kein `curl | bash` von fremden URLs im Ablauf: Das Host-Script lädt
  ausschließlich das eigene In-Container-Script aus diesem Repo (oder
  nutzt die lokale Datei), und dieses lädt nur das offizielle
  Release-Artefakt von `github.com/langbot-app/LangBot` als Datei —
  Struktur wird geprüft, nichts wird ungeprüft ausgeführt.
- Dashboard (5300) nur im LAN/VPN öffnen. Bei öffentlichem Webhook-Zugang
  (Tunnel/Reverse-Proxy) nur die Callback-Pfade veröffentlichen, nicht
  die WebUI.
- **Vor Ausführung Backup/Snapshot des Hosts machen.**

## Struktur & Tests

```
ct/langbot.sh                 Host-Installer: Abfragen, pveam, pct create, Menue/Update
install/langbot-install.sh    In-CT-Installer: Release, uv sync, systemd, /usr/local/sbin/langbot-update
test/mock-run.sh              Mock-Test ohne echten Proxmox (9 Faelle inkl. pty-Prompts, Update-Menue, FORCE-Stop)
test/resolve-release-test.sh  Unit-Test fuer die Release-Versions-/URL-Erkennung
```

Beide Testscripte laufen ohne Proxmox/Netz:

```bash
bash test/mock-run.sh && bash test/resolve-release-test.sh
```
