#!/bin/sh
# /userdata/netbird/auto-update.sh - check for a newer NetBird release and
# apply it safely with checksum verification and health-gated rollback.
#
# Invoked weekly by crond (registered in S50netbird) or manually as root.

set -eu

INSTALL_DIR="/userdata/netbird"
STATE_FILE="$INSTALL_DIR/state/default.json"
BIN="$INSTALL_DIR/netbird"
INIT_SCRIPT="/userdata/init.d/S50netbird"
TMP_DIR="$INSTALL_DIR/.update-tmp"
LOCK_DIR="/tmp/netbird-update.lock"
LOG="$INSTALL_DIR/auto-update.log"
HEALTH_TIMEOUT=30

log() {
  echo "$(date -Iseconds) $1" >> "$LOG"
}

if [ ! -f "$STATE_FILE" ] || [ ! -x "$BIN" ]; then
  log "skipped: netbird not installed or not peered"
  exit 0
fi

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "skipped: update already in progress"
  exit 0
fi

cleanup() {
  rm -rf "$TMP_DIR"
  rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

export SSL_CERT_FILE="$INSTALL_DIR/ca-certificates.crt"

CURRENT_VERSION="$("$BIN" version 2>/dev/null | head -n 1 | sed 's/^v//' | tr -d '[:space:]')"
LATEST_VERSION="$(wget -qO- https://api.github.com/repos/netbirdio/netbird/releases/latest \
  | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -n 1)"

if [ -z "$LATEST_VERSION" ]; then
  log "ERROR: failed to resolve latest release from GitHub API"
  exit 1
fi

if [ "$CURRENT_VERSION" = "$LATEST_VERSION" ]; then
  log "up to date ($CURRENT_VERSION)"
  exit 0
fi

log "updating $CURRENT_VERSION -> $LATEST_VERSION"

rm -rf "$TMP_DIR"
mkdir -p "$TMP_DIR"

ASSET="netbird_${LATEST_VERSION}_linux_armv6.tar.gz"
CHECKSUMS="netbird_${LATEST_VERSION}_checksums.txt"
BASE_URL="https://github.com/netbirdio/netbird/releases/download/v${LATEST_VERSION}"

wget -qO "$TMP_DIR/$ASSET" "$BASE_URL/$ASSET"
wget -qO "$TMP_DIR/$CHECKSUMS" "$BASE_URL/$CHECKSUMS"

EXPECTED="$(grep "  $ASSET\$" "$TMP_DIR/$CHECKSUMS" | awk '{print $1}')"
if [ -z "$EXPECTED" ]; then
  log "ERROR: checksum not found for $ASSET"
  exit 1
fi

ACTUAL="$(sha256sum "$TMP_DIR/$ASSET" | awk '{print $1}')"
if [ "$EXPECTED" != "$ACTUAL" ]; then
  log "ERROR: checksum mismatch for $ASSET (expected $EXPECTED, got $ACTUAL)"
  exit 1
fi

tar xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR" netbird

"$INIT_SCRIPT" stop 2>/dev/null || true
sleep 1

cp "$BIN" "$BIN.prev"
mv "$TMP_DIR/netbird" "$BIN.new"
chmod +x "$BIN.new"
mv "$BIN.new" "$BIN"

"$INIT_SCRIPT" start

waited=0
connected=false
while [ "$waited" -lt "$HEALTH_TIMEOUT" ]; do
  if "$BIN" status 2>/dev/null | grep -q "Management: Connected"; then
    connected=true
    break
  fi
  sleep 2
  waited=$((waited + 2))
done

if [ "$connected" = "true" ]; then
  log "updated successfully to $("$BIN" version 2>/dev/null | head -n 1)"
  exit 0
fi

log "ERROR: $LATEST_VERSION failed management health check after ${HEALTH_TIMEOUT}s; rolling back to $CURRENT_VERSION"
"$INIT_SCRIPT" stop 2>/dev/null || true
sleep 1
mv "$BIN.prev" "$BIN"
"$INIT_SCRIPT" start
log "rollback complete ($("$BIN" version 2>/dev/null | head -n 1))"
exit 1
