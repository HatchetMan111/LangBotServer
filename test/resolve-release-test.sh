#!/usr/bin/env bash
# Unit-Test fuer resolve_release() aus install/langbot-install.sh (ohne Netz).
# Regressionsschutz fuer:
#  - Log-Zeilen duerfen nicht im stdout landen; TAG/URL werden aus zwei Zeilen gelesen
#  - GitHub-API-Rate-Limit (403): Version kommt primaer aus dem /releases/latest-
#    Redirect, Asset-Name aus der expanded_assets-Seite, API nur als Fallback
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

eval "$(sed -n '/^resolve_release() {/,/^}/p' "$INNER")"
sed -n '/^resolve_release/,/^}/p' "$INNER" | grep -q 'msg_info.*>&2' \
  || { echo "FAIL: Log in resolve_release muss auf stderr gehen" >&2; exit 1; }

# --- Szenario 1: Redirect + expanded_assets funktionieren (API 403) -----------
curl() {
  case "$*" in
    *api.github.com*) return 22 ;;   # API -> 403 simulieren
    *expanded_assets*) printf '%s' '<a href="https://github.com/langbot-app/LangBot/releases/download/v4.12.2/langbot-v4.12.2-all.zip">all.zip</a>' ;;
    *"releases/latest"*) printf '%s' "https://github.com/langbot-app/LangBot/releases/tag/v4.12.2" ;;
    *) return 22 ;;
  esac
}
{ read -r TAG; read -r ZIP_URL; } < <(resolve_release)
echo "Szenario 1: TAG=$TAG ZIP_URL=$ZIP_URL"
[[ "$TAG" == "v4.12.2" ]] || { echo "FAIL tag (Redirect)" >&2; exit 1; }
[[ "$ZIP_URL" == "https://github.com/langbot-app/LangBot/releases/download/v4.12.2/langbot-v4.12.2-all.zip" ]] \
  || { echo "FAIL url (expanded_assets)" >&2; exit 1; }

# --- Szenario 2: Redirect failt, API liefert Tag (Fallback) -------------------
curl() {
  case "$*" in
    *api.github.com*) printf '%s' '{"tag_name":"v4.12.2"}' ;;
    *expanded_assets*|*"releases/latest"*) return 22 ;;
    *) return 22 ;;
  esac
}
{ read -r TAG; read -r ZIP_URL; } < <(resolve_release)
echo "Szenario 2 (API-Fallback): TAG=$TAG ZIP_URL=$ZIP_URL"
[[ "$TAG" == "v4.12.2" ]] || { echo "FAIL tag (API-Fallback)" >&2; exit 1; }
[[ "$ZIP_URL" == "https://github.com/langbot-app/LangBot/releases/download/v4.12.2/langbot-v4.12.2-all.zip" ]] \
  || { echo "FAIL url (Standardname-Fallback)" >&2; exit 1; }

# --- Szenario 3: alles failt (API 403) -> sauberer Abbruch -------------------
curl() { return 22; }
if ( resolve_release >/dev/null ) 2>/dev/null; then
  echo "FAIL: haette fehlschlagen muessen" >&2; exit 1
fi

echo "resolve_release Unit-Test OK"
