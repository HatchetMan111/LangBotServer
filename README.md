# LangBotServer

One-Liner-Installer, der [LangBot](https://github.com/langbot-app/LangBot)
(nativ, ohne Docker) als unprivilegierten LXC-Container auf Proxmox VE
einrichtet — im Muster der Community-Scripts, aber als eigenständiges
zweiteiliges Script (Host + In-Container), weil es zum Stand 2026-12-14
**keinen offiziellen Installer** bei `community-scripts/ProxmoxVE` gibt
(`ct/langbot.sh` existiert dort nicht; nur `langflow`, `langfuse`,
`languagetool` sind vorhanden).

## One-Liner

Als `root` in der Proxmox-Shell ausführen:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main/ct/langbot.sh)"
```

> Dieses Repo muss vorher auf GitHub existieren. Solange es nur lokal liegt,
> das Host-Script aus einem Clone ausführen: `bash LangBotServer/ct/langbot.sh`
> — dann wird das In-Container-Script aus dem lokalen `install/`-Ordner
> per `pct push` in den CT geschoben, kein Download nötig.

Was danach passiert: interaktive Abfragen (CT-ID, RAM, CPU, Disk, Storage,
Bridge, IP-Modus, unprivileged, Port) → Template per `pveam` laden →
`pct create` → CT starten → In-Container-Installer ausführen (apt-Pakete,
offizielles LangBot-Release-ZIP von GitHub laden, `uv sync`, systemd-Dienst
`langbot`) → Health-Check auf `:5300/healthz` → Zusammenfassung mit URL.

Alle Abfragen lassen sich per Umgebungsvariable überspringen (siehe Kopf
von `ct/langbot.sh`), z. B. für unbeaufsichtigte Läufe:

```bash
LANGBOT_CTID=120 LANGBOT_MEMORY=4096 LANGBOT_CORES=2 LANGBOT_DISK=12 \
LANGBOT_STORAGE=local-lvm LANGBOT_BRIDGE=vmbr0 LANGBOT_IP=dhcp \
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main/ct/langbot.sh)"
```

## Ressourcen-Empfehlung

| | Minimum | Empfohlen | Kommentar |
|---|---|---|---|
| CPU | 1 vCPU | **2 vCPU** | uv sync + Plugin-Runtime + KB-Embedding |
| RAM | 2 GB | **4 GB** (+1 GB Swap, setzt der Installer) | chromadb/Plugin-Prozesse spitzen |
| Disk | 8 GB | **12–16 GB** | Release-ZIP 91 MB → entpackt + `.venv` (uv-Deps ~1–2 GB) + Plugin-venvs unter `data/` wachsen |
| Port | 5300 | 5300 | WebUI **und** Webhook-Callback auf demselben Port (Upstream) |

Storage: Das rootdir des CT sollte auf einem Pool mit Platz liegen
(bei dir: **data-Pool statt `local`** — die Root-voll-Falle von CT 110).
Die Storage-Auswahl fragt interaktiv alle `rootdir`-Storages ab, Default
`local-lvm`, falls vorhanden.

## Nach der Installation

1. WebUI öffnen: `http://<CT-IP>:5300` — beim **ersten Aufruf legst du den
   Admin-Account im Setup-Wizard an** (es gibt kein Default-Passwort).
2. Unter *Models* ein LLM hinterlegen (OpenAI-kompatibler Endpunkt geht
   auch für OpenRouter, URL `https://openrouter.ai/api/v1` + Key + Modell-ID,
   oder lokales Ollama im LAN).
3. Unter *Chats* einen Agenten erstellen (Modell, Prompt, optional KB).
4. Unter *Bots* die Plattform anlegen (Telegram-Token von
   [@BotFather](https://t.me/BotFather), Discord Client-ID+Token, Slack
   Socket-Mode-App-Level-Token) und mit dem Chat verbinden.

Telegram (Long-Polling), Discord (Gateway) und Slack (Socket Mode)
verbinden sich **ausgehend** — keine öffentliche URL, keine Portfreigabe
nötig. Nur Webhook-Plattformen (LINE, WeChat Official, WeCom, QQ Official,
WhatsApp Business) brauchen eine öffentliche HTTPS-Adresse →
Cloudflare Tunnel oder Reverse-Proxy (Caddy/Nginx) auf `:5300`, Callback-
Prefix in `data/config.yaml` (`api.webhook_prefix`) setzen.

## Update

- Im CT: `/usr/local/sbin/langbot-update` (lädt neueste stabile Version,
  sichert `data/` nach `/opt/langbot/backups/`, ersetzt nur den Code,
  baut die venv neu, startet neu, prüft `/healthz`).
- Oder vom Host: dieses Script erneut ausführen → Menü **[1] Update**
  (Daten bleiben). **[2] Neuinstallation** löscht den CT inkl. Daten!
- Version pinnen: `LANGBOT_VERSION=v4.12.2` vor dem Aufruf setzen.

Logs: `pct exec <CTID> -- journalctl -u langbot -f`

## Bekannte Stolpersteine (LXC)

- **Kein Docker im LXC — beabsichtigt.** Die optionale Box-Sandbox aus dem
  Upstream-Compose mountet `/var/run/docker.sock`, um Sandbox-Container zu
  spawnen. Das ist in einem unprivilegierten LXC nicht sauber möglich.
  Der Core läuft ohne Box weiter (Code-Ausführungstools der Sandbox sind
  dann aus, Chat/Agent/Workflows/Plugins funktionieren). Wer die Sandbox
  unbedingt braucht: kleine QEMU-VM statt LXC.
- **Python-Version:** Debian 12 liefert Python 3.11.2, LangBot verlangt
  `>=3.11.5` → `uv` lädt beim `uv sync` automatisch einen Managed-Python
  herunter (sichtbar im Log, normal, braucht ausgehendes Netz).
  Debian-13-Template (Python 3.13) geht ebenfalls.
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
- **Abweichender Port** als 5300: wird best-effort über `api.port` in der
  nach dem ersten Start erzeugten `config.yaml` gesetzt; schlägt das fehl,
  bleibt es bei 5300 (Warnung im Log). Default 5300 ist upstream-getestet.
- **Wissensdatenbank-Extras** (SeekDB/Milvus/Valkey) sind im Standard-
  `uv sync` nicht enthalten (Upstream-Doku) — für den Normalbetrieb egal.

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

## Struktur

```
ct/langbot.sh                 Host-Installer: Abfragen, pveam, pct create, Menue/Update
install/langbot-install.sh    In-CT-Installer: Release, uv sync, systemd, /usr/local/sbin/langbot-update
test/mock-run.sh              Mock-Test ohne echten Proxmox (pct/pveam/pvesm/ip simuliert)
```
