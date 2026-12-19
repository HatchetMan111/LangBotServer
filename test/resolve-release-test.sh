#!/usr/bin/env bash
# Unit-Test fuer resolve_release() aus install/langbot-install.sh (ohne Netz).
# Regressionsschutz fuer den Capture-Bug: Log-Zeilen duerfen nicht im
# stdout der Funktion landen, und TAG/URL muessen aus zwei Zeilen gelesen
# werden (ein einzelnes `read TAG ZIP_URL` liest nur die erste Zeile).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INNER="$ROOT/install/langbot-install.sh"

UPSTREAM_REPO="langbot-app/LangBot"
# shellcheck disable=SC2034  # werden im per eval geladenen resolve_release verwendet
API_LATEST="https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest"
# shellcheck disable=SC2034
PINNED_VERSION=""
msg_error() { printf 'ERR %s\n' "$*" >&2; }
die() { msg_error "$1"; exit 1; }
msg_info() { printf '==> %s\n' "$*"; }

# Stub-curl: liefert GitHub-API-JSON wie das echte Upstream-Release
curl() { cat <<'JSON'
{"tag_name":"v4.12.2","assets":[
 {"name":"langbot-4.12.2-fnos.fpk","browser_download_url":"https://example.invalid/fnos.fpk"},
 {"name":"langbot-v4.12.2-all.zip","browser_download_url":"https://example.invalid/langbot-v4.12.2-all.zip"}]}
JSON
}

eval "$(sed -n '/^resolve_release() {/,/^}/p' "$INNER")"
sed -n '/^resolve_release/,/^}/p' "$INNER" | grep -q 'msg_info.*>&2' \
  || { echo "FAIL: Log in resolve_release muss auf stderr gehen" >&2; exit 1; }

# exakt die Capture-Zeile aus dem Script ausfuehren
eval "$(grep -E '^\{ read -r TAG; read -r ZIP_URL; \}' "$INNER")"

echo "TAG=$TAG"
echo "ZIP_URL=$ZIP_URL"
[[ "$TAG" == "v4.12.2" ]] || { echo "FAIL tag" >&2; exit 1; }
[[ "$ZIP_URL" == "https://example.invalid/langbot-v4.12.2-all.zip" ]] \
  || { echo "FAIL url (fnos.zip faelschlich gewaehlt oder leer)" >&2; exit 1; }

echo "resolve_release Unit-Test OK"
