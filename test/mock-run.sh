#!/usr/bin/env bash
# Mock-Test fuer ct/langbot.sh OHNE echten Proxmox.
# Simuliert pct/pveam/pvesm/ip/curl zur Pruefung der Argumente von pct create
# und des Ablaufs (push -> exec -> healthz). Beruehrt kein echtes System.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
LOG="$TMP/calls.log"; : > "$LOG"

# --- Fake-Befehle ------------------------------------------------------------
cat > "$TMP/bin/pct" <<'EOF'
#!/usr/bin/env bash
echo "pct $*" >> "$MOCK_LOG"
STATE="$(dirname "$MOCK_LOG")/state"; mkdir -p "$STATE"
case "$1" in
  status)
    # CT 120 gilt als belegt; CT 104 ist ein bestehender langbot-Container
    # (abschaltbar mit MOCK_EXISTING=0 fuer den Frisch-Install-Test)
    if [[ "${MOCK_EXISTING:-1}" == "1" && "$2" == "104" && ! -f "$STATE/destroyed-104" ]]; then
      if [[ -f "$STATE/stopped-104" ]]; then echo "status: stopped"; else echo "status: running"; fi
      exit 0
    fi
    [[ "$2" == "120" ]] && exit 0 || exit 1 ;;
  list)
    printf 'VMID       Status     Lock         Name\n'
    [[ "${MOCK_EXISTING:-1}" == "1" && ! -f "$STATE/destroyed-104" ]] && printf '104        running                 langbot\n' ;;
  config)
    if [[ "${MOCK_EXISTING:-1}" == "1" && "$2" == "104" && ! -f "$STATE/destroyed-104" ]]; then echo "hostname: langbot"; else echo "hostname: somethingelse"; fi ;;
  stop|shutdown) touch "$STATE/stopped-$2"; exit 0 ;;
  start) rm -f "$STATE/stopped-$2"; exit 0 ;;
  destroy)
    # Wie echtes pct: laufenden Container nicht zerstoeren
    if [[ "$2" == "104" && ! -f "$STATE/stopped-104" ]]; then
      echo "unable to destroy CT $2 - container is running" >&2; exit 255
    fi
    touch "$STATE/destroyed-$2"; exit 0 ;;
  create|push) exit 0 ;;
  exec)
    shift; ctid="$1"; shift; [[ "$1" == "--" ]] && shift
    case "$*" in
      *"hostname -I"*) echo "10.120.1.150" ;;
      *"systemctl is-active"*) echo "active" ;;
      *"/healthz"*) echo "200" ;;
      *) : ;; # install/update-Lauf: nichts tun
    esac
    exit 0 ;;
esac
EOF

cat > "$TMP/bin/pveam" <<'EOF'
#!/usr/bin/env bash
echo "pveam $*" >> "$MOCK_LOG"
case "$1" in
  update) exit 0 ;;
  available) echo "  debian-12-standard  150MB" ;;
  list) printf 'NAME                                                         SIZE  \nlocal:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst        118.00MB\n' ;;
  download) exit 0 ;;
esac
EOF

cat > "$TMP/bin/pvesm" <<'EOF'
#!/usr/bin/env bash
echo "pvesm $*" >> "$MOCK_LOG"
cat <<'EOT'
Name    Type     Status   Total Used       Available        %
local   dir      active   1000  100        900              10%
local-lvm lvmthin active 1000  100        900              10%
data    dir      active   1000  100        900              10%
local-lvm:vm-131-disk-0 raw     images     4194304 100        900              10%
EOT
EOF

cat > "$TMP/bin/ip" <<'EOF'
#!/usr/bin/env bash
echo "ip $*" >> "$MOCK_LOG"
exit 0   # jede Bridge existiert im Mock
EOF

cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$MOCK_LOG"
exit 0
EOF
chmod +x "$TMP/bin/"*

export MOCK_LOG="$LOG" MOCK_ROOT=1
export PATH="$TMP/bin:$PATH"

run_case() {
  local name="$1"; shift
  : > "$LOG"
  echo "=== Fall: $name ==="
  env -i PATH="$PATH" HOME="$HOME" MOCK_LOG="$LOG" MOCK_ROOT=1 "$@" \
    bash "$ROOT/ct/langbot.sh" </dev/null > "$TMP/out.log" 2>&1 \
    && echo "exit=0" || { echo "exit=FEHLER"; tail -n 30 "$TMP/out.log"; return 1; }
}

fail() { echo "ASSERT FAIL: $1" >&2; echo "--- calls.log ---"; cat "$LOG" >&2; exit 1; }

# --- Fall 1: DHCP-Standardlauf, unprivileged, local-lvm ----------------------
run_case "DHCP Standard" \
  LANGBOT_CTID=121 LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp
grep -q "pct create 121 local:vztmpl/debian-12-standard" "$LOG" || fail "pct create mit 121 + debian-12 fehlt"
grep -qE "debian-12-standard[^ ]*\.tar\.zst" "$LOG" || fail "exakter Template-Volumenname (.tar.zst) fehlt - PVE 9 parst Basisnamen nicht mehr"
grep -q -- "--unprivileged 1" "$LOG" || fail "unprivileged=1 fehlt"
grep -q -- "--rootfs local-lvm:12" "$LOG" || fail "rootfs local-lvm:12 fehlt"
grep -q "ip=dhcp" "$LOG" || fail "net0 dhcp fehlt"
grep -q -- "--hostname langbot" "$LOG" || fail "hostname fehlt"
grep -q -- "--ostype debian" "$LOG" || fail "ostype debian fehlt (PVE 9 kennt kein l26 mehr)"
grep -q "pct push 121" "$LOG" || fail "pct push des In-Container-Scripts fehlt"
grep -q "MODE=install" "$LOG" || fail "MODE=install fehlt"
sed -E 's/\x1B\[[0-9;]*m//g' "$TMP/out.log" > "$TMP/out.clean.log"
grep -q "Web-UI : http://10.120.1.150:5300" "$TMP/out.clean.log" || fail "Zusammenfassung mit URL fehlt"
echo "OK: Fall 1"

# --- Fall 2: Statische IP + data-Storage -------------------------------------
run_case "Statische IP" \
  LANGBOT_CTID=122 LANGBOT_STORAGE=data LANGBOT_IP=10.120.1.151/24 LANGBOT_GW=10.120.1.100
grep -q "ip=10.120.1.151/24,gw=10.120.1.100" "$LOG" || fail "statisches net0 fehlt"
grep -q -- "--rootfs data:12" "$LOG" || fail "rootfs data:12 fehlt"
echo "OK: Fall 2"

# --- Fall 3: Belegte CT-ID -> automatisch naechste freie (120 belegt -> 121) --
run_case "Belegte CT-ID auto-bumpen" \
  LANGBOT_CTID=120 LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp
grep -q "pct create 121" "$LOG" || fail "Nach Bump auf 121 erstellt, stattdessen: $(grep 'pct create' "$LOG" || true)"
sed -E 's/\x1B\[[0-9;]*m//g' "$TMP/out.log" > "$TMP/out3.clean.log"
grep -q "bereits belegt.*naechste freie CT-ID: 121" "$TMP/out3.clean.log" || fail "Bump-Warnung fehlt"
echo "OK: Fall 3 (belegte ID 120 -> automatisch 121)"

# --- Fall 4: RAM unter Minimum muss fehlschlagen ------------------------------
set +e
env -i PATH="$PATH" HOME="$HOME" MOCK_LOG="$LOG" MOCK_ROOT=1 \
  LANGBOT_CTID=123 LANGBOT_MEMORY=512 LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp \
  bash "$ROOT/ct/langbot.sh" </dev/null > "$TMP/out4.log" 2>&1
rc=$?
set -e
[[ $rc -ne 0 ]] || fail "RAM=512 haette fehlschlagen muessen"
echo "OK: Fall 4 (RAM-Limit, exit=$rc)"

# --- Fall 5: Verwaistes Volume vm-131-disk-0 auf local-lvm -> Bump auf 132 ---
run_case "Verwaistes Volume ueberspringen" \
  LANGBOT_CTID=131 LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp
grep -q "pct create 132" "$LOG" || fail "Nach Volume-Bump auf 132 erstellt, stattdessen: $(grep 'pct create' "$LOG" || true)"
echo "OK: Fall 5 (verwaistes vm-131-disk-0 -> automatisch 132)"

# --- Fall 6: Nicht-interaktiv + bestehender langbot-CT 104 -> Update-Pfad -----
run_case "Update nicht-interaktiv" \
  LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp
grep -q "pct push 104" "$LOG" || fail "Update: pct push 104 fehlt"
grep -q "pct exec 104 -- env MODE=update" "$LOG" || fail "Update: MODE=update fehlt - nicht-interaktiver Update-Pfad kaputt"
grep -q "pct create" "$LOG" && fail "Update: es darf kein pct create laufen"
echo "OK: Fall 6 (nicht-interaktiv -> Update bestehender CT 104)"

# --- Fall 7: Interaktive Abfragen werden wirklich gestellt (pty) --------------
if command -v script >/dev/null 2>&1; then
  : > "$LOG"
  echo "=== Fall: Interaktive Prompts (pty) ==="
  printf '\n140\n2048\n4\n16\nlocal-lvm\nvmbr0\ndhcp\n\n1\n5300\n' | \
    script -qec "env -i PATH='$PATH' HOME='$HOME' MOCK_LOG='$LOG' MOCK_ROOT=1 MOCK_EXISTING=0 bash '$ROOT/ct/langbot.sh'" /dev/null \
    > "$TMP/out7.log" 2>&1 \
    || { tail -n 20 "$TMP/out7.log"; fail "interaktiver Lauf fehlgeschlagen"; }
  sed -E 's/\x1B\[[0-9;]*m//g' "$TMP/out7.log" > "$TMP/out7.clean.log"
  grep -q "RAM in MB" "$TMP/out7.clean.log" || fail "Prompt 'RAM in MB' fehlt - Defaults wurden nicht abgefragt"
  grep -q "CPU-Kerne" "$TMP/out7.clean.log" || fail "Prompt 'CPU-Kerne' fehlt"
  grep -q -- "--memory 2048" "$LOG" || fail "Eingabe RAM=2048 nicht uebernommen"
  grep -q -- "--cores 4" "$LOG" || fail "Eingabe CPU=4 nicht uebernommen"
  grep -q -- "--rootfs local-lvm:16" "$LOG" || fail "Eingabe Disk=16 nicht uebernommen"
  grep -q "pct create 140" "$LOG" || fail "CT 140 nicht erstellt"
  echo "OK: Fall 7 (Prompts erscheinen, Eingaben landen in pct create)"

  # --- Fall 8: Interaktives Menue auf bestehendem CT 104 -> [1] Update -------
  : > "$LOG"
  echo "=== Fall: Interaktives Menue Update (pty) ==="
  printf '\n1\n' | \
    script -qec "env -i PATH='$PATH' HOME='$HOME' MOCK_LOG='$LOG' MOCK_ROOT=1 bash '$ROOT/ct/langbot.sh'" /dev/null \
    > "$TMP/out8.log" 2>&1 \
    || { tail -n 20 "$TMP/out8.log"; fail "Menue-Lauf fehlgeschlagen"; }
  grep -q "pct exec 104 -- env MODE=update" "$LOG" || fail "Menue [1] hat Update nicht gestartet"
  grep -q "pct destroy" "$LOG" && fail "Menue [1] darf nicht destruieren"
  echo "OK: Fall 8 (Menue [1] -> Update CT 104)"
else
  echo "HINWEIS: 'script' fehlt - interaktive Prompt-/Menue-Tests uebersprungen"
fi

# --- Fall 9: FORCE=1 auf laufendem CT 104 -> erst stoppen, dann destroy ------
rm -rf "$TMP/state"
run_case "FORCE=1 mit laufendem CT" FORCE=1 LANGBOT_STORAGE=local-lvm LANGBOT_IP=dhcp
grep -q "pct stop 104" "$LOG" || fail "FORCE: pct stop vor destroy fehlt"
grep -q "pct destroy 104 --purge" "$LOG" || fail "FORCE: pct destroy fehlt"
STOPLINE="$(grep -n "pct stop 104" "$LOG" | head -n1 | cut -d: -f1)"
DESTLINE="$(grep -n "pct destroy 104 --purge" "$LOG" | head -n1 | cut -d: -f1)"
(( STOPLINE < DESTLINE )) || fail "pct stop muss VOR pct destroy laufen"
grep -q "pct create 100" "$LOG" || fail "FORCE: neuer CT 100 nicht erstellt"
echo "OK: Fall 9 (FORCE=1 stoppt laufenden CT 104 vor destroy)"

echo
echo "ALLE MOCK-TESTS GRUEN"
