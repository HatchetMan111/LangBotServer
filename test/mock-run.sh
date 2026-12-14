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
case "$1" in
  status)
    # CT 120 gilt als belegt, alle anderen frei; Status fuer erstellte tut simulating
    [[ "$2" == "120" ]] && exit 0 || exit 1 ;;
  list) echo "VMID       Status     Lock         Name" ;;
  config) echo "hostname: somethingelse" ;;
  create|start|destroy|push) exit 0 ;;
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

echo
echo "ALLE MOCK-TESTS GRUEN"
