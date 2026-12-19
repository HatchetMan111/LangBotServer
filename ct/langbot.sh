#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# LangBot fuer Proxmox VE - LXC-Host-Installer (Community-Scripts-Muster)
#
#   Einzeiler (als root in der Proxmox-Shell):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main/ct/langbot.sh)"
#
#   Alternativ lokal aus einem Clone:
#   bash LangBotServer/ct/langbot.sh
#
# Was das Script tut:
#   1. Prueft Root-Rechte, Proxmox-Kommandos und fragt (interaktiv, /dev/tty)
#      CT-ID, RAM, CPU, Disk, Storage, Bridge, IP-Modus ab.
#      Alle Werte sind auch per Umgebungsvariable setzbar (s. u.) - dann
#      braucht es kein TTY und der Lauf ist voll nicht-interaktiv.
#   2. Laedt/aktualisiert das Debian-LXC-Template (pveam) und erstellt einen
#      UNPRIVILEGIERTEN Container (pct create), startet ihn.
#   3. Schiebt install/langbot-install.sh in den Container (pct push) und
#      fuehrt ihn dort aus. Der innere Installer laedt das offizielle
#      LangBot-Release-ZIP von GitHub (langbot-app/LangBot), installiert die
#      Abhaengigkeiten per uv und richtet einen systemd-Dienst ein.
#      Es wird KEIN unbekanntes Remote-Script ausgefuehrt: Der Download ist
#      ein Release-Artefakt des Upstreams, Integritaet wird ueber die
#      Strukturpruefung (main.py + pyproject.toml) abgesichert.
#   4. Existiert schon ein Container mit Hostname "langbot", bietet das
#      Script ein Menue: [1] Update (Default) [2] Neuinstallation (loescht
#      den CT inkl. Daten!) [3] Abbrechen.
#
#   VORHER: Backup/Snapshot des Proxmox-Hosts bzw. der betroffenen VMs/CTs
#   machen. pct create/destroy ist nicht rueckgaengig zu machen.
#
# Umgebungsvariablen (alle optional):
#   LANGBOT_CTID=120          Container-ID (Default: naechste freie ab 100)
#   LANGBOT_MEMORY=4096       RAM in MB (2048-65536, Default 4096)
#   LANGBOT_CORES=2           vCPU (1-32, Default 2)
#   LANGBOT_DISK=12           Disk in GB (8-500, Default 12)
#   LANGBOT_STORAGE=local-lvm Storage fuer rootdir (Default: local-lvm,
#                             sonst erster Wert aus pvesm)
#   LANGBOT_BRIDGE=vmbr0      Linux-Bridge (Default vmbr0)
#   LANGBOT_IP=dhcp           "dhcp" oder statisch als CIDR, z. B. 10.120.1.150/24
#   LANGBOT_GW=10.120.1.100   Gateway (nur bei statischer IP, Default leer)
#   LANGBOT_DNS="1.1.1.1 9.9.9.9"  Nameserver (Default wie angegeben)
#   LANGBOT_UNPRIVILEGED=1    1 = unprivileged (Default, empfohlen)
#                             0 = privileged (nur mit Bestaetigung, s. u.)
#   LANGBOT_PORT=5300         WebUI-Port (Default 5300 = Upstream-Default)
#   LANGBOT_VERSION=""        LangBot-Version pinnen, z. B. v4.12.2
#                             (Default: leer = neueste stabile Version)
#   FORCE=1                   Existierenden langbot-CT zerstoeren + neu
# ---------------------------------------------------------------------------
set -euo pipefail

APP_NAME="langbot"
APP_PORT="${LANGBOT_PORT:-5300}"
REPO_RAW="https://raw.githubusercontent.com/HatchetMan111/LangBotServer/main"
INNER_URL="${REPO_RAW}/install/langbot-install.sh"

CTID="${LANGBOT_CTID:-}"
CT_MEMORY="${LANGBOT_MEMORY:-4096}"
CT_CORES="${LANGBOT_CORES:-2}"
CT_DISK="${LANGBOT_DISK:-12}"
STORAGE="${LANGBOT_STORAGE:-}"
BRIDGE="${LANGBOT_BRIDGE:-vmbr0}"
IP_MODE="${LANGBOT_IP:-dhcp}"
GW="${LANGBOT_GW:-}"
DNS="${LANGBOT_DNS:-1.1.1.1 9.9.9.9}"
UNPRIVILEGED="${LANGBOT_UNPRIVILEGED:-1}"
FORCE="${FORCE:-0}"

# --- Farben / Logging ------------------------------------------------------
C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_BOLD=$'\033[1m'
msg_info()  { printf '%s==>%s %s\n' "$C_BLUE"   "$C_RESET" "$*"; }
msg_ok()    { printf '%s OK %s%s\n' "$C_GREEN"  "$C_RESET" "$*"; }
msg_warn()  { printf '%sWARN%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
msg_error() { printf '%sERR %s%s\n' "$C_RED"    "$C_RESET" "$*" >&2; }

# --- Fehlerbehandlung: Kontext + journalctl ausgeben -----------------------
on_error() {
  local rc=$?
  msg_error "Installation fehlgeschlagen (Exit-Code $rc)."
  printf '%s--- Kontext ---%s\n' "$C_BOLD" "$C_RESET" >&2
  printf 'CTID=%s STORAGE=%s BRIDGE=%s IP=%s PORT=%s\n' \
    "${CTID:-<leer>}" "${STORAGE:-<leer>}" "${BRIDGE:-<leer>}" "${IP_MODE:-<leer>}" "$APP_PORT" >&2
  if [[ -n "${CTID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CTID" >/dev/null 2>&1; then
    printf '%s--- journalctl -u %s (letzte 40 Zeilen) ---%s\n' "$C_BOLD" "$APP_NAME" "$C_RESET" >&2
    pct exec "$CTID" -- journalctl -u "$APP_NAME" -n 40 --no-pager >&2 || true
  fi
  exit "$rc"
}
trap on_error ERR

# --- Eingabe: immer ueber /dev/tty, damit der One-Liner per Pipe laeuft ----
TTY_READY=""
have_tty() {
  [[ -n "$TTY_READY" ]] && return 0
  if [[ -r /dev/tty ]] && { exec 9</dev/tty; } 2>/dev/null; then
    TTY_READY=1
    return 0
  fi
  return 1
}
read_tty() {
  # $1=Prompt $2=Zielvariable $3=Default $4=Name der Env-Variable (Override)
  local prompt="$1" var="$2" default="${3:-}" envvar="${4:-}" reply=""
  # Nur ein EXPLIZIT gesetzter Env-Wert ueberspringt die Abfrage. (Frueher
  # wurde ${!var} geprueft - die Variable traegt aber schon den Default,
  # deshalb wurde fast nichts abgefragt.)
  if [[ -n "$envvar" && -n "${!envvar:-}" ]]; then return 0; fi
  if ! have_tty; then printf -v "$var" '%s' "$default"; return 0; fi
  if [[ -n "$default" ]]; then prompt="$prompt [$default]"; fi
  read -r -p "$prompt: " reply <&9 || reply=""
  printf -v "$var" '%s' "${reply:-$default}"
}
confirm_tty() {
  local prompt="$1" reply=""
  have_tty || return 1
  read -r -p "$prompt (JA/N): " reply <&9 || reply=""
  [[ "$reply" == "JA" || "$reply" == "ja" ]]
}

# --- Validierung ------------------------------------------------------------
die() { msg_error "$1"; exit 1; }

valid_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local p
  IFS=. read -r -a parts <<<"$1"
  for p in "${parts[@]}"; do (( 10#$p <= 255 )) || return 1; done
  return 0
}

valid_int_range() { # $1=wert $2=name $3=min $4=max
  [[ "$1" =~ ^[0-9]+$ ]] || die "$2 muss eine Ganzzahl sein: '$1'"
  (( 10#$1 >= $3 && 10#$1 <= $4 )) || die "$2=$1 ausserhalb des Bereichs $3-$4."
}

# Eine ID gilt als belegt, wenn ein CT oder eine VM existiert ODER verwaiste
# Volumes (vm-<id>-disk-*) auf dem Ziel-Storage liegen - pct create verweigert
# sonst mit "VM <id> already exists", obwohl pct status die ID nicht sieht.
ct_id_taken() { # $1=ID $2=Storage (optional)
  pct status "$1" >/dev/null 2>&1 && return 0
  command -v qm >/dev/null 2>&1 && qm status "$1" >/dev/null 2>&1 && return 0
  [[ -f "/etc/pve/nodes/$(hostname)/lxc/$1.conf" ]] && return 0
  if [[ -n "${2:-}" ]]; then
    pvesm list "$2" 2>/dev/null | grep -q ":vm-$1-disk-" && return 0
  fi
  return 1
}

next_free_ctid() {
  local id
  for id in $(seq 100 999); do
    if ! ct_id_taken "$id"; then echo "$id"; return 0; fi
  done
  die "Keine freie CT-ID im Bereich 100-999 gefunden."
}

existing_ctid_by_hostname() {
  local host="$1" id
  while read -r id _; do
    [[ -z "$id" ]] && continue
    if pct config "$id" 2>/dev/null | grep -q "^hostname: ${host}$"; then
      echo "$id"; return 0
    fi
  done < <(pct list 2>/dev/null | tail -n +2 | awk '{print $1}')
  return 1
}

ct_ip() { pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}'; }

# ===========================================================================
# 1) Voraussetzungen
# ===========================================================================
[[ $EUID -eq 0 || "${MOCK_ROOT:-0}" == "1" ]] || die "Bitte als root ausfuehren (sudo -i)."
for c in pct pveam pvesm ip curl; do
  command -v "$c" >/dev/null 2>&1 || die "Befehl '$c' fehlt. Bist du auf einem Proxmox-VE-Host?"
done

msg_info "LangBot-LXC-Installer (unprivileged, nativ per systemd - KEIN Docker im LXC)"
msg_warn "Vorher Backup/Snapshot des Hosts machen. Weiter mit Enter bestaetigen ..."
if have_tty; then read -r -p "Weiter? [Enter = ja, Ctrl-C = Abbruch] " _ <&9 || true; fi

# ===========================================================================
# 2) Existierender langbot-Container? -> Menue mit Update
# ===========================================================================
if [[ -n "$CTID" ]]; then
  # Explizit gewuenschte CT-ID: nur DIESE ID auf Hostname "langbot" pruefen,
  # damit ein bestehender Container mit anderer ID nicht ueberraschend
  # umgebogen wird (die ID wird unten ggf. automatisch hochgezaehlt).
  if pct config "$CTID" 2>/dev/null | grep -q "^hostname: ${APP_NAME}$"; then
    EXISTING="$CTID"
  else
    EXISTING=""
  fi
else
  EXISTING="$(existing_ctid_by_hostname "$APP_NAME" || true)"
fi
if [[ -n "$EXISTING" && "$FORCE" != "1" ]]; then
  msg_warn "Container '$APP_NAME' existiert bereits (CT $EXISTING)."
  if have_tty; then
    printf '%sWas moechtest du tun?%s\n' "$C_BOLD" "$C_RESET"
    printf '  [1] Update        LangBot im bestehenden CT auf die neueste Version bringen (Daten bleiben)\n'
    printf '  [2] Neuinstallation  CT %s zerstoeren (inkl. aller LangBot-Daten!) und frisch aufsetzen\n' "$EXISTING"
    printf '  [3] Abbrechen\n'
    read -r -p "Auswahl [1]: " choice <&9 || choice=""
    case "${choice:-1}" in
      2)
        msg_warn "Neuinstallation loescht CT $EXISTING unwiderruflich."
        if confirm_tty "Wirklich loeschen und neu aufsetzen?"; then
          FORCE=1
        else
          msg_info "Abgebrochen."; exit 0
        fi
        ;;
      3) msg_info "Abgebrochen."; exit 0 ;;
      *) : ;;  # 1 = Update (Default)
    esac
  else
    msg_info "Nicht-interaktiv -> bestehenden Container aktualisieren (Update, Daten bleiben)."
  fi
fi

if [[ "$FORCE" == "1" && -n "$EXISTING" ]]; then
  msg_warn "FORCE=1 -> zerstoere bestehenden Container $EXISTING (inkl. Daten)."
  # pct destroy verweigert bei laufendem Container -> vorher sauber stoppen
  if pct status "$EXISTING" 2>/dev/null | grep -q "status: running"; then
    msg_info "Stoppe Container $EXISTING vor dem Loeschen ..."
    pct stop "$EXISTING" >/dev/null 2>&1 || pct shutdown "$EXISTING" --timeout 30 >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
      pct status "$EXISTING" 2>/dev/null | grep -q "status: stopped" && break
      sleep 1
    done
  fi
  pct destroy "$EXISTING" --purge
  EXISTING=""
fi

# Update-Pfad: bestehenden CT wiederverwenden, nur inneren Installer updaten
if [[ -n "$EXISTING" ]]; then
  CTID="$EXISTING"
  msg_info "Update von LangBot in CT $CTID ..."
  if ! pct status "$CTID" 2>/dev/null | grep -q "status: running"; then
    msg_info "Starte gestoppten Container $CTID ..."
    pct start "$CTID"
    for _ in $(seq 1 30); do
      [[ -n "$(ct_ip "$CTID" || true)" ]] && break
      sleep 1
    done
  fi
  # Port aus der CT-Konfiguration uebernehmen, falls nicht per Env vorgegeben
  if [[ -z "${LANGBOT_PORT:-}" ]]; then
    DETECTED_PORT="$(pct exec "$CTID" -- awk '/^api:/{f=1;next} /^[^[:space:]]/{f=0} f && /^[[:space:]]+port:/{print $2; exit}' /opt/langbot/data/config.yaml 2>/dev/null || true)"
    if [[ "$DETECTED_PORT" =~ ^[0-9]+$ ]]; then APP_PORT="$DETECTED_PORT"; fi
  fi
  TMPF="$(mktemp)"; trap 'rm -f "$TMPF"' EXIT
  curl -fsSL "$INNER_URL" -o "$TMPF" \
    || die "Inneres Install-Script konnte nicht von $INNER_URL geladen werden."
  pct push "$CTID" "$TMPF" /root/langbot-install.sh
  pct exec "$CTID" -- env MODE=update "LANGBOT_PORT=$APP_PORT" \
    "LANGBOT_VERSION=${LANGBOT_VERSION:-}" bash /root/langbot-install.sh
  # Warte auf /healthz - der Dienst kann beim ersten Start einige Minuten brauchen
  msg_info "Warte auf /healthz (Port $APP_PORT) ..."
  HTTP=""
  for _ in $(seq 1 150); do
    HTTP="$(pct exec "$CTID" -- curl -fsS -o /dev/null -w '%{http_code}' "http://localhost:${APP_PORT}/healthz" 2>/dev/null || true)"
    [[ "$HTTP" == "200" ]] && break
    sleep 2
  done
  [[ "$HTTP" == "200" ]] || die "Update durch, aber /healthz antwortet nicht (HTTP ${HTTP:-keine}). Logs: pct exec $CTID -- journalctl -u $APP_NAME -n 60"
  IP="$(ct_ip "$CTID" || true)"
  msg_ok "Update fertig. Web-UI: http://${IP:-<CT-IP>}:${APP_PORT}"
  exit 0
fi

# ===========================================================================
# 3) Interaktive Abfragen (Env-Variablen haben Vorrang)
# ===========================================================================
if [[ -z "$CTID" ]]; then
  FREE_ID="$(next_free_ctid)"
  read_tty "Container-ID (naechste freie: $FREE_ID)" CTID "$FREE_ID" LANGBOT_CTID
fi
read_tty "RAM in MB (min. 2048, empfohlen 4096)" CT_MEMORY "$CT_MEMORY" LANGBOT_MEMORY
read_tty "CPU-Kerne (1-32)" CT_CORES "$CT_CORES" LANGBOT_CORES
read_tty "Disk in GB (min. 8, empfohlen 12-16)" CT_DISK "$CT_DISK" LANGBOT_DISK

if [[ -z "$STORAGE" ]]; then
  mapfile -t STORAGES < <(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 {print $1}')
  [[ ${#STORAGES[@]} -gt 0 ]] || STORAGES=(local-lvm)
  DEFAULT_STORAGE="local-lvm"
  for s in "${STORAGES[@]}"; do [[ "$s" == "local-lvm" ]] || continue; DEFAULT_STORAGE="$s"; break; done
  if [[ ${#STORAGES[@]} -gt 1 ]]; then
    printf '%sRootdir-Storages: %s%s\n' "$C_BOLD" "${STORAGES[*]}" "$C_RESET"
  fi
  read_tty "Storage fuer rootdir (z. B. local-lvm oder data)" STORAGE "$DEFAULT_STORAGE" LANGBOT_STORAGE
fi

read_tty "Linux-Bridge (z. B. vmbr0)" BRIDGE "$BRIDGE" LANGBOT_BRIDGE
read_tty "IP-Modus: dhcp ODER statisch als CIDR, z. B. 10.120.1.150/24" IP_MODE "$IP_MODE" LANGBOT_IP
if [[ "$IP_MODE" != "dhcp" ]]; then
  read_tty "Gateway (nur fuer statische IP)" GW "$GW" LANGBOT_GW
fi
read_tty "Nameserver (leer = Standard)" DNS "$DNS" LANGBOT_DNS
read_tty "Unprivileged? 1=ja (empfohlen) 0=nein" UNPRIVILEGED "$UNPRIVILEGED" LANGBOT_UNPRIVILEGED
read_tty "WebUI-Port" APP_PORT "$APP_PORT" LANGBOT_PORT

# --- Validierung aller Eingaben --------------------------------------------
valid_int_range "$CTID" "Container-ID" 100 9999
# Belegte ID ist kein Abbruchgrund (Default-Vorschlag kann durch parallel
# angelegte CTs veralten, und verwaiste Volumes auf dem Storage sind fuer
# pct status unsichtbar): einfach auf die naechste freie ID hochzaehlen.
if ct_id_taken "$CTID" "$STORAGE"; then
  ORIG_CTID="$CTID"
  while ct_id_taken "$CTID" "$STORAGE"; do
    CTID=$((CTID + 1))
    (( CTID <= 9999 )) || die "Keine freie CT-ID mehr (Grenze 9999 erreicht)."
  done
  msg_warn "CT-ID $ORIG_CTID war bereits belegt (CT oder verwaistes Volume) -> verwende naechste freie CT-ID: $CTID"
fi
valid_int_range "$CT_MEMORY" "RAM" 2048 65536
valid_int_range "$CT_CORES" "CPU-Kerne" 1 32
valid_int_range "$CT_DISK" "Disk" 8 500
valid_int_range "$APP_PORT" "Port" 1024 65535
[[ "$BRIDGE" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Bridge-Name ungueltig: '$BRIDGE'"
ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge '$BRIDGE' existiert nicht (ip link show pruefen)."
pvesm status 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$STORAGE" \
  || die "Storage '$STORAGE' nicht gefunden (pvesm status pruefen)."
[[ "$UNPRIVILEGED" == "0" || "$UNPRIVILEGED" == "1" ]] || die "LANGBOT_UNPRIVILEGED muss 0 oder 1 sein."
if [[ "$UNPRIVILEGED" == "0" ]]; then
  msg_warn "Privileged Container: Der Gast laeuft als echter root auf dem Host-Kernel."
  msg_warn "LangBot braucht das NICHT (kein Docker, keine Kernel-Module). Unprivilegiert ist der sichere Default."
  confirm_tty "Trotzdem privileged erstellen?" || die "Abgebrochen (privileged nicht bestaetigt)."
fi
if [[ "$IP_MODE" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${BRIDGE},ip=dhcp"
elif [[ "$IP_MODE" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]{1,2})$ ]]; then
  valid_ipv4 "${IP_MODE%/*}" || die "Statische IP ungueltig: '$IP_MODE'"
  [[ "$GW" != "" ]] || die "Fuer statische IP wird ein Gateway gebraucht (LANGBOT_GW)."
  valid_ipv4 "$GW" || die "Gateway ungueltig: '$GW'"
  NET0="name=eth0,bridge=${BRIDGE},ip=${IP_MODE},gw=${GW}"
else
  die "IP-Modus ungueltig: '$IP_MODE' (erwartet 'dhcp' oder CIDR wie 10.120.1.150/24)."
fi
for ns in $DNS; do valid_ipv4 "$ns" || die "Nameserver ungueltig: '$ns'"; done

msg_info "Konfiguration: CT $CTID | $CT_MEMORY MB RAM | $CT_CORES vCPU | ${CT_DISK} GB auf $STORAGE | $BRIDGE | $IP_MODE | unprivileged=$UNPRIVILEGED | Port $APP_PORT"

# ===========================================================================
# 4) Template sicherstellen (pveam) + Container erstellen
# ===========================================================================
msg_info "Aktualisiere Template-Liste (pveam update) ..."
pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen - nutze vorhandene Template-Liste."
TEMPLATE=""
AVAILABLE="$(pveam available 2>/dev/null || true)"
for cand in debian-12-standard debian-13-standard; do
  if grep -q " $cand" <<<"$AVAILABLE"; then TEMPLATE="$cand"; break; fi
done
if [[ -z "$TEMPLATE" ]]; then
  TEMPLATE="$(grep -oE 'debian-[0-9]+-standard' <<<"$AVAILABLE" | head -n1 || true)"
fi
[[ -n "$TEMPLATE" ]] || die "Kein Debian-Standard-Template verfuegbar (pveam available pruefen)."
if ! pveam list local 2>/dev/null | grep -q "$TEMPLATE"; then
  msg_info "Lade LXC-Template '$TEMPLATE' herunter (kann einige Minuten dauern) ..."
  pveam download local "$TEMPLATE"
fi
# PVE 9 verlangt den EXAKTEN Volumenamen inkl. Suffix, z. B.
# local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst - der Basisname
# allein ("vztmpl/debian-12-standard") wird nicht mehr geparst.
TEMPLATE_VOLUME="$(pveam list local 2>/dev/null | awk 'NR>1 {print $1}' | grep -F "$TEMPLATE" | head -n1 || true)"
[[ -n "$TEMPLATE_VOLUME" ]] || TEMPLATE_VOLUME="local:vztmpl/${TEMPLATE}"
msg_info "Template-Volume: $TEMPLATE_VOLUME"

# PVE 9 kennt kein --ostype l26 mehr: gueltig sind Distro-Namen (debian, ubuntu, ...).
# Aus dem Template-Namen ableiten (debian-12-standard -> debian).
OSTYPE="${TEMPLATE%%-*}"
case "$OSTYPE" in
  debian|ubuntu|devuan|centos|fedora|opensuse|archlinux|alpine|gentoo|nixos) ;;
  *) OSTYPE="unmanaged" ;;
esac

CREATE_ARGS=(
  --hostname "$APP_NAME"
  --cores "$CT_CORES"
  --memory "$CT_MEMORY"
  --swap 1024
  --rootfs "${STORAGE}:${CT_DISK}"
  --net0 "$NET0"
  --features "nesting=1"
  --onboot 1
  --unprivileged "$UNPRIVILEGED"
  --ostype "$OSTYPE"
  --description "LangBot (IM-Bot-Plattform, nativ/systemd, Port $APP_PORT)"
)
if [[ -n "$DNS" ]]; then CREATE_ARGS+=(--nameserver "$DNS"); fi

msg_info "Erstelle LXC-Container $CTID ..."
pct create "$CTID" "$TEMPLATE_VOLUME" "${CREATE_ARGS[@]}"

msg_info "Starte Container und warte auf Netzwerk ..."
pct start "$CTID"
IP=""
for _ in $(seq 1 60); do
  IP="$(ct_ip "$CTID" || true)"
  [[ -n "$IP" ]] && break
  sleep 2
done
if [[ -z "$IP" && "$IP_MODE" != "dhcp" ]]; then IP="${IP_MODE%/*}"; fi
[[ -n "$IP" ]] || msg_warn "Noch keine IP im CT gesehen - der innere Installer braucht Netz. Status pruefen: pct exec $CTID -- ip a"

# ===========================================================================
# 5) Inneres Install-Script in den CT schieben und ausfuehren
# ===========================================================================
INNER_LOCAL=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-/dev/null}")" 2>/dev/null && pwd || true)"
if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/../install/langbot-install.sh" ]]; then
  INNER_LOCAL="$SCRIPT_DIR/../install/langbot-install.sh"
fi

msg_info "Installiere LangBot im Container (dies dauert einige Minuten: Release-Download + uv sync) ..."
if [[ -n "$INNER_LOCAL" ]]; then
  pct push "$CTID" "$INNER_LOCAL" /root/langbot-install.sh
else
  msg_info "Kein lokales Inner-Script gefunden -> lade es von $INNER_URL"
  TMPF="$(mktemp)"; trap 'rm -f "$TMPF"' EXIT
  curl -fsSL "$INNER_URL" -o "$TMPF" || die "Inneres Install-Script konnte nicht geladen werden: $INNER_URL"
  pct push "$CTID" "$TMPF" /root/langbot-install.sh
fi
pct exec "$CTID" -- env MODE=install "LANGBOT_PORT=$APP_PORT" \
  "LANGBOT_VERSION=${LANGBOT_VERSION:-}" bash /root/langbot-install.sh

# ===========================================================================
# 6) Verifikation + Zusammenfassung
# ===========================================================================
msg_info "Verifiziere Service + Health-Endpunkt ..."
ACTIVE="$(pct exec "$CTID" -- systemctl is-active "$APP_NAME" 2>/dev/null || true)"
[[ "$ACTIVE" == "active" ]] || {
  msg_error "Service ist nicht aktiv (Status: ${ACTIVE:-unbekannt})."
  pct exec "$CTID" -- journalctl -u "$APP_NAME" -n 60 --no-pager || true
  exit 1
}
msg_ok "systemd-Service '$APP_NAME' ist aktiv."
HTTP="$(pct exec "$CTID" -- curl -fsS -o /dev/null -w '%{http_code}' "http://localhost:${APP_PORT}/healthz" 2>/dev/null || true)"
[[ "$HTTP" == "200" ]] || {
  msg_error "Health-Endpunkt antwortet nicht (HTTP ${HTTP:-keine})."
  pct exec "$CTID" -- journalctl -u "$APP_NAME" -n 60 --no-pager || true
  exit 1
}
msg_ok "/healthz antwortet (HTTP 200)."
IP="${IP:-$(ct_ip "$CTID" || true)}"

printf '\n%s============================================================%s\n' "$C_BOLD" "$C_RESET"
printf '  %sLangBot ist installiert.%s\n' "$C_GREEN" "$C_RESET"
printf '  Web-UI : %shttp://%s:%s%s\n' "$C_BOLD" "${IP:-<CT-IP>}" "$APP_PORT" "$C_RESET"
printf '  CT-ID  : %s (Hostname: %s, unprivileged=%s)\n' "$CTID" "$APP_NAME" "$UNPRIVILEGED"
printf '  Zugang : Kein Default-Passwort. Beim ersten Aufruf der Web-UI\n'
printf '           legst du den Admin-Account im Setup-Wizard an.\n'
printf '  Logs   : pct exec %s -- journalctl -u langbot -f\n' "$CTID"
printf '  Update : pct exec %s -- /usr/local/sbin/langbot-update\n' "$CTID"
printf '           (oder dieses Host-Script erneut ausfuehren -> Menue [1])\n'
printf '  Daten  : /opt/langbot/data im CT (Backups vor Updates in /opt/langbot/backups/)\n'
printf '============================================================\n'
printf 'Naechster Schritt in der Web-UI: Modell hinterlegen (Models), Chat erstellen,\n'
printf 'Bot anlegen (Telegram/Discord/Slack brauchen KEINE oeffentliche URL).\n'
