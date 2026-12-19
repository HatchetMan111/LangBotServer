#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# LangBot - In-Container-Installer (laeuft als root IM LXC).
# Wird vom Host-Script ct/langbot.sh per pct push + pct exec gestartet,
# kann aber auch direkt im CT ausgefuehrt werden.
#
#   Installieren:  MODE=install bash langbot-install.sh
#   Update:        MODE=update  bash langbot-install.sh
#                  (oder spaeter: /usr/local/sbin/langbot-update)
#
# Was das Script tut (nativ, KEIN Docker):
#   1. apt-Abhaengigkeiten installieren (python3, build-essential, jq, ...)
#   2. Offizielles LangBot-Release-ZIP vom Upstream GitHub-Repo
#      langbot-app/LangBot laden (neueste stabile Version, oder die in
#      LANGBOT_VERSION gepinnte) und nach /opt/langbot entpacken.
#      Es wird kein fremdes Script per Pipe ausgefuehrt - nur das
#      Release-Artefakt, dessen Struktur (main.py/pyproject.toml) geprueft
#      wird, bevor es uebernommen wird.
#   3. Abhaengigkeiten mit uv synchronisieren (als Dienst-User "langbot").
#      uv wird per pip installiert (Debian-Paket "uv" gibt es in bookworm
#      nicht zuverlaessig). Hinweis: Debian 12 bringt Python 3.11.2 mit,
#      LangBot verlangt >=3.11.5 - uv laedt dann selbststaendig einen
#      passenden Managed-Python-Interpreter herunter. Normal.
#   4. systemd-Dienst "langbot" einrichten (Autostart bei CT-Boot),
#      starten und /healthz pruefen.
#   5. Beim Update: vorher Backup von /opt/langbot/data nach
#      /opt/langbot/backups/data-<timestamp>.tar.gz, Daten werden behalten.
#
# Daten (Konfig, DB, Plugins, API-Keys!) liegen in /opt/langbot/data.
# ---------------------------------------------------------------------------
set -euo pipefail

# pct exec liefert einen PATH ohne /usr/local/bin - hier zuverlaessig nachziehen,
# sonst findet command -v spaeter uv/pip-Binaries in /usr/local/bin nicht.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

APP_NAME="langbot"
APP_DIR="/opt/langbot"
DATA_DIR="${APP_DIR}/data"
BACKUP_DIR="${APP_DIR}/backups"
SERVICE_USER="langbot"
SERVICE_HOME="/var/lib/langbot"
PORT="${LANGBOT_PORT:-5300}"
PINNED_VERSION="${LANGBOT_VERSION:-}"
MODE="${MODE:-install}"
if [[ "$(basename "$0")" == "langbot-update" ]]; then MODE="update"; fi
UPSTREAM_REPO="langbot-app/LangBot"
API_LATEST="https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest"

C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_BOLD=$'\033[1m'
msg_info()  { printf '%s==>%s %s\n' "$C_BLUE"   "$C_RESET" "$*"; }
msg_ok()    { printf '%s OK %s%s\n' "$C_GREEN"  "$C_RESET" "$*"; }
msg_warn()  { printf '%sWARN%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
msg_error() { printf '%sERR %s%s\n' "$C_RED"    "$C_RESET" "$*" >&2; }
die() { msg_error "$1"; exit 1; }

[[ $EUID -eq 0 ]] || die "Bitte als root im Container ausfuehren."
[[ "$MODE" == "install" || "$MODE" == "update" ]] || die "MODE muss install oder update sein: '$MODE'"

EXISTING_VERSION=""
[[ -f "${APP_DIR}/.installed-version" ]] && EXISTING_VERSION="$(cat "${APP_DIR}/.installed-version" || true)"
HAS_DATA=0
[[ -f "${DATA_DIR}/config.yaml" ]] && HAS_DATA=1

if [[ "$MODE" == "update" && -z "$EXISTING_VERSION" && ! -f "${APP_DIR}/main.py" ]]; then
  # Z. B. nach einem abgebrochenen Erstinstallations-Lauf: nicht abbrechen,
  # sondern einfach als Erstinstallation durchlaufen (idempotent).
  msg_warn "Keine vorhandene LangBot-Installation unter $APP_DIR gefunden -> starte Erstinstallation."
  MODE="install"
fi
# Reine Wiederholung von MODE=install auf vorhandener Installation = Update (Daten behalten)
EFFECTIVE_MODE="$MODE"
if [[ "$MODE" == "install" && "$HAS_DATA" == 1 ]]; then
  msg_warn "Vorhandene Installation mit Daten gefunden -> laeuft als Update, Daten werden behalten."
  EFFECTIVE_MODE="update"
fi

# --- Version + Download-URL vom offiziellen Upstream ermitteln -------------
# WICHTIG: kein GitHub-API-Call als Hauptweg - die unauthentifizierte API ist
# auf 60 Anfragen/Stunde pro IP limitiert (auf dem Host schnell erreicht -> 403).
# /releases/latest leitet ohne API auf /releases/tag/<tag> um, die
# expanded_assets-Seite listet die Asset-Namen. API nur noch als Fallback.
resolve_release() {
  local tag asset_url
  if [[ -n "$PINNED_VERSION" ]]; then
    tag="$PINNED_VERSION"; [[ "$tag" == v* ]] || tag="v${tag}"
  else
    # Logs auf stderr: stdout dieser Funktion wird vom Aufrufer als
    # "TAG\nURL" geparst und darf nicht mit Log-Zeilen vermischt werden.
    msg_info "Ermittle neueste stabile LangBot-Version ..." >&2
    local redirect
    redirect="$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/${UPSTREAM_REPO}/releases/latest" 2>/dev/null || true)"
    tag="${redirect##*/}"
    if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
      local api_json
      api_json="$(curl -fsSL "$API_LATEST" 2>/dev/null || true)"
      if [[ "$api_json" == \{* ]]; then
        tag="$(jq -r '.tag_name // empty' <<<"$api_json" 2>/dev/null || true)"
      fi
    fi
  fi
  [[ -n "$tag" && "$tag" != "null" && "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+ ]] \
    || die "Konnte neueste Version nicht ermitteln (GitHub nicht erreichbar). Tipp: LANGBOT_VERSION=v4.12.3 setzen."

  # Asset-Namen ohne API bestimmen; Fallback: erwarteter Standardname
  local assets_page asset_name
  assets_page="$(curl -fsSL "https://github.com/${UPSTREAM_REPO}/releases/expanded_assets/${tag}" 2>/dev/null || true)"
  asset_name="$(grep -oE 'langbot-[^"/]+-all\.zip' <<<"$assets_page" | head -n1 || true)"
  if [[ -n "$asset_name" ]]; then
    asset_url="https://github.com/${UPSTREAM_REPO}/releases/download/${tag}/${asset_name}"
  else
    asset_url="https://github.com/${UPSTREAM_REPO}/releases/download/${tag}/langbot-${tag}-all.zip"
  fi
  printf '%s\n%s\n' "$tag" "$asset_url"
}

# --- Abhaengigkeiten ---------------------------------------------------------
msg_info "Installiere System-Abhaengigkeiten (apt) ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null
apt-get install -y --no-install-recommends \
  ca-certificates curl unzip tar rsync jq git \
  python3 python3-venv python3-pip \
  build-essential libffi-dev libssl-dev >/dev/null
msg_ok "apt-Pakete installiert."

UV_BIN="$(command -v uv || true)"
[[ -x /usr/local/bin/uv ]] && UV_BIN=/usr/local/bin/uv
if [[ -z "$UV_BIN" ]]; then
  msg_info "Installiere uv per pip (systemweit, fuer den Dienst-User nutzbar) ..."
  python3 -m pip install --no-cache-dir --break-system-packages -q uv \
    || python3 -m pip install --no-cache-dir uv
  UV_BIN="$(command -v uv || true)"
  [[ -x /usr/local/bin/uv ]] && UV_BIN=/usr/local/bin/uv
fi
[[ -n "$UV_BIN" && -x "$UV_BIN" ]] || die "uv nicht gefunden (weder im PATH noch /usr/local/bin/uv)."
msg_info "uv: $($UV_BIN --version) ($UV_BIN)"

# --- Dienst-User -------------------------------------------------------------
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  msg_info "Lege System-User '$SERVICE_USER' an ..."
  useradd --system --create-home --home-dir "$SERVICE_HOME" \
    --shell /usr/sbin/nologin "$SERVICE_USER"
fi
mkdir -p "$SERVICE_HOME"
chown "$SERVICE_USER:$SERVICE_USER" "$SERVICE_HOME"

# --- Release laden + Struktur pruefen ---------------------------------------
{ read -r TAG; read -r ZIP_URL; } < <(resolve_release)
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || die "Version konnte nicht ermittelt werden (TAG='$TAG')."
[[ "$ZIP_URL" == https://* ]] || die "Download-URL konnte nicht ermittelt werden (ZIP_URL='$ZIP_URL')."
msg_info "LangBot-Version: ${TAG} (bisher: ${EXISTING_VERSION:-keine})"
if [[ "$EFFECTIVE_MODE" == "update" && -n "$EXISTING_VERSION" && "$EXISTING_VERSION" == "$TAG" && -z "$PINNED_VERSION" ]]; then
  msg_ok "Bereits auf der neuesten Version ($TAG)."
  if ! systemctl is-active --quiet "$APP_NAME"; then
    msg_info "Dienst '$APP_NAME' ist nicht aktiv -> starte ihn ..."
    systemctl start "$APP_NAME"
  fi
  exit 0
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
STAGE="${WORKDIR}/stage"
mkdir -p "$STAGE"

msg_info "Lade Release-Artefakt herunter: $ZIP_URL"
curl -fSL --progress-bar "$ZIP_URL" -o "${WORKDIR}/langbot.zip"
msg_info "Entpacke nach Staging ..."
unzip -q "${WORKDIR}/langbot.zip" -d "$STAGE"
# Das "all.zip" entpackt flach (kein Top-Level-Ordner); falls es doch einen
# Top-Level-Ordner gibt, eine Ebene tiefer suchen.
[[ -f "${STAGE}/main.py" ]] || STAGE="$(dirname "$(find "$STAGE" -maxdepth 3 -name main.py | head -n1)")"
[[ -n "$STAGE" && -f "${STAGE}/main.py" && -f "${STAGE}/pyproject.toml" ]] \
  || die "Unerwartete Release-Struktur: main.py/pyproject.toml fehlen im Artefakt. Abbruch, nichts ueberschrieben."
msg_ok "Release-Struktur geprueft (main.py + pyproject.toml vorhanden)."

# --- Backup der Daten (nur Update) -------------------------------------------
if [[ "$EFFECTIVE_MODE" == "update" && "$HAS_DATA" == 1 ]]; then
  mkdir -p "$BACKUP_DIR"
  TS="$(date +%Y%m%d-%H%M%S)"
  BACKUP_FILE="${BACKUP_DIR}/data-${TS}.tar.gz"
  msg_info "Sichere Daten nach $BACKUP_FILE ..."
  tar -czf "$BACKUP_FILE" -C "$APP_DIR" data
  msg_ok "Backup erstellt."
fi

# --- Code uebernehmen (data/ und .venv/ bleiben unangetastet) ----------------
msg_info "Uebernehme Code nach $APP_DIR (data/ bleibt erhalten) ..."
mkdir -p "$APP_DIR"
systemctl stop "$APP_NAME" >/dev/null 2>&1 || true
rsync -a --delete \
  --exclude 'data/' --exclude '.venv/' --exclude 'backups/' --exclude '.installed-version' \
  "${STAGE}/" "${APP_DIR}/"
mkdir -p "$DATA_DIR" "$BACKUP_DIR"
# .venv wird von uv sync neu gebaut; alte Reste koennten brechen -> entfernen
rm -rf "${APP_DIR}/.venv"
chown -R "$SERVICE_USER:$SERVICE_USER" "$APP_DIR" "$SERVICE_HOME"

# --- Python-Abhaengigkeiten synchronisieren ----------------------------------
msg_info "Synchronisiere Python-Abhaengigkeiten mit uv (kann einige Minuten dauern) ..."
# WICHTIG: Python explizit pinnen. uv waehlt sonst das neueste erlaubte
# CPython (z. B. 3.15) - dafuer haben manche Deps (onnxruntime) noch keine
# Wheels. 3.12 hat die breiteste Wheel-Abdeckung und erfuellt >=3.11.5,<4.0.
# --no-dev: ruff/mypy/pytest/moto/hypothesis sind reine Entwickler-Tools und
# werden zur Laufzeit nicht gebraucht (spart ~50 MB Download + Zeit).
# Retry: downloads von files.pythonhosted.org koennen gelegentlich in
# Timeouts laufen -> bis zu 3 Versuche.
UV_SYNC_OK=0
for ATTEMPT in 1 2 3; do
  if su -s /bin/bash "$SERVICE_USER" -c \
       "cd '$APP_DIR' && HOME='$SERVICE_HOME' UV_NO_PROGRESS=1 UV_HTTP_TIMEOUT=60 $UV_BIN sync --python 3.12 --no-dev --no-progress"; then
    UV_SYNC_OK=1
    break
  fi
  msg_warn "uv sync fehlgeschlagen (Versuch $ATTEMPT/3) - neuer Versuch in 10s ..."
  sleep 10
done
[[ "$UV_SYNC_OK" == 1 ]] || die "uv sync fehlgeschlagen (nach 3 Versuchen)."
[[ -x "${APP_DIR}/.venv/bin/python" ]] || die ".venv/bin/python fehlt nach uv sync."
printf '%s\n' "$TAG" > "${APP_DIR}/.installed-version"
chown "$SERVICE_USER:$SERVICE_USER" "${APP_DIR}/.installed-version"

# --- systemd-Dienst ------------------------------------------------------------
msg_info "Richte systemd-Dienst '$APP_NAME' ein ..."
cat > "/etc/systemd/system/${APP_NAME}.service" <<EOF
[Unit]
Description=LangBot (IM-Bot-Plattform)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/.venv/bin/python main.py
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
# Bewusst keine harte Sandbox: LangBot spawnt Plugin-Subprozesse selbst.
# Die optionale Box-Code-Sandbox (Docker-Socket) ist im LXC deaktiviert
# bzw. wird vom Core verwaltet - gar nicht erst aktivieren (s. README).

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable "$APP_NAME" >/dev/null
systemctl restart "$APP_NAME"

# --- Optional: abweichender Port (nur Install, best-effort) -------------------
if [[ "$EFFECTIVE_MODE" == "install" && "$PORT" != "5300" ]]; then
  msg_info "Port $PORT gewuenscht (Upstream-Default 5300) - warte auf erste Config-Erzeugung ..."
  for _ in $(seq 1 60); do
    [[ -f "${DATA_DIR}/config.yaml" ]] && break
    curl -fsS "http://127.0.0.1:5300/healthz" >/dev/null 2>&1 || true
    sleep 2
  done
  if [[ -f "${DATA_DIR}/config.yaml" ]]; then
    systemctl stop "$APP_NAME" >/dev/null 2>&1 || true
    if "${APP_DIR}/.venv/bin/python" - "$DATA_DIR/config.yaml" "$PORT" <<'PYEOF'
import sys, yaml
path, port = sys.argv[1], int(sys.argv[2])
with open(path) as f:
    cfg = yaml.safe_load(f) or {}
api = cfg.get("api")
if isinstance(api, dict) and "port" in api:
    api["port"] = port
    with open(path, "w") as f:
        yaml.safe_dump(cfg, f, sort_keys=False, allow_unicode=True)
    sys.exit(0)
sys.exit(1)
PYEOF
    then
      msg_ok "api.port auf $PORT gesetzt."
    else
      msg_warn "api.port in config.yaml nicht gefunden - Port bleibt 5300. Manuell in $DATA_DIR/config.yaml anpassen."
      PORT=5300
    fi
    systemctl start "$APP_NAME"
  else
    msg_warn "config.yaml wurde nicht erzeugt - Port bleibt beim Default 5300. Gewuenscht war $PORT."
    PORT=5300
  fi
fi

# --- Health-Check (unauthentifizierter GET /healthz, vom Upstream so vorgesehen)
# Erststart dauert gemessen ~6 Min (Importe + DB-Migrationen + Plugin-Runtime):
# grosszuegig 15 Min warten, sonst meldet der Installer faelschlich einen Fehler,
# waehrend der Dienst in Wahrheit noch startet.
msg_info "Warte auf /healthz (Port $PORT, bis zu 15 Min beim Erststart) ..."
HEALTH_OK=0
ATTEMPT=0
for _ in $(seq 1 450); do
  ATTEMPT=$((ATTEMPT + 1))
  if curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/healthz" 2>/dev/null; then
    HEALTH_OK=1; break
  fi
  if (( ATTEMPT % 30 == 0 )); then
    msg_info "... noch nicht bereit (Wartezeit $((ATTEMPT * 2))s, Dienststatus: $(systemctl is-active "$APP_NAME" 2>/dev/null || echo unbekannt))"
  fi
  sleep 2
done
if [[ "$HEALTH_OK" != 1 ]]; then
  msg_error "LangBot antwortet nicht auf /healthz (Port $PORT)."
  msg_error "Logs: journalctl -u $APP_NAME -n 80 --no-pager"
  systemctl status "$APP_NAME" --no-pager || true
  exit 1
fi
msg_ok "LangBot laeuft (Version $TAG, /healthz OK)."

# --- Update-Skript im CT hinterlassen ----------------------------------------
# Nicht kopieren, wenn wir bereits als /usr/local/sbin/langbot-update laufen
# (install auf dieselbe Datei wuerde mit "same file" fehlschlagen).
if [[ -f "$0" && "$(readlink -f "$0")" != "/usr/local/sbin/langbot-update" ]]; then
  install -m 0755 "$0" /usr/local/sbin/langbot-update >/dev/null 2>&1 || true
fi

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
printf '\n%s============================================================%s\n' "$C_BOLD" "$C_RESET"
if [[ "$EFFECTIVE_MODE" == "update" ]]; then
  printf '  %sLangBot aktualisiert: %s -> %s%s\n' "$C_GREEN" "${EXISTING_VERSION:-?}" "$TAG" "$C_RESET"
else
  printf '  %sLangBot installiert (Version %s).%s\n' "$C_GREEN" "$TAG" "$C_RESET"
fi
printf '  Web-UI : http://%s:%s\n' "${IP:-<CT-IP>}" "$PORT"
printf '  Dienst : systemctl status langbot | journalctl -u langbot -f\n'
printf '  Update : /usr/local/sbin/langbot-update\n'
printf '  Daten  : %s (Backup vor diesem Update: %s)\n' "$DATA_DIR" "${BACKUP_FILE:-keins}"
printf '============================================================\n'
if [[ "$EFFECTIVE_MODE" == "install" ]]; then
  printf 'Beim ersten Aufruf der Web-UI legst du den Admin-Account an (kein Default-Passwort).\n'
fi
