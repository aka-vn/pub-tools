#!/bin/sh
# Launcher for an installed ZWA bundle. Reuses a healthy detached server or
# starts one, then opens the app page on a click. No port argument is accepted:
# the live port always comes from .env at run time. Never prints .env or secrets.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
INSTALL_DIR=$(dirname -- "$SCRIPT_DIR")
PID_FILE="$INSTALL_DIR/zwa-server.pid"
LOG_FILE="$INSTALL_DIR/zwa-server.log"

case "${1:-}" in
  --ensure-running) ENSURE_ONLY=1 ;;
  '')                ENSURE_ONLY=0 ;;
  *)
    printf 'ERROR: unsupported argument; this launcher takes no port.\n' >&2
    exit 2
    ;;
esac

cd "$INSTALL_DIR"

# Termux: hold a wake lock before any health check when available.
if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock >/dev/null 2>&1 || true
fi

# Read the persisted PORT line only; no other .env value is emitted.
read_persisted_port() {
  node -e '
    const fs = require("node:fs");
    let text;
    try { text = fs.readFileSync(".env", "utf8"); } catch { process.exit(1); }
    const match = text.match(/^PORT=([^\r\n]*)$/m);
    const value = match ? Number(match[1]) : NaN;
    if (!Number.isInteger(value) || value < 1 || value > 65535) process.exit(1);
    process.stdout.write(String(value));
  ' 2>/dev/null
}

parse_port_json() {
  node -e '
    const value = JSON.parse(process.argv[1]).port;
    if (!Number.isInteger(value) || value < 1 || value > 65535) process.exit(1);
    process.stdout.write(String(value));
  ' "$1" 2>/dev/null
}

pid_alive() {
  [ -f "$PID_FILE" ] || return 1
  pid=$(cat "$PID_FILE" 2>/dev/null) || return 1
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

health_ok() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 2 -o /dev/null "$HEALTH_URL" >/dev/null 2>&1
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O - -T 2 "$HEALTH_URL" >/dev/null 2>&1
  else
    node -e '
      fetch(process.argv[1]).then((r) => process.exit(r.status === 200 ? 0 : 1)).catch(() => process.exit(1));
    ' "$HEALTH_URL" >/dev/null 2>&1
  fi
}

APP_URL=''
PORT=''
PERSISTED_PORT=$(read_persisted_port || true)

# A live PID plus an HTTP 200 /health/live is the only reusable state. A PID
# without healthy HTTP is stale and falls through to a fresh start.
if [ -n "$PERSISTED_PORT" ] && pid_alive; then
  PORT="$PERSISTED_PORT"
  HEALTH_URL="http://127.0.0.1:${PORT}/health/live"
  if health_ok; then
    APP_URL="http://localhost:${PORT}/"
  fi
fi

if [ -z "$APP_URL" ]; then
  # Not healthy: resolve the live port from .env with the existing numeric
  # parser, then start exactly one detached server.
  PORT_JSON="$(node scripts/installer-port.mjs --env .env --json)" || {
    printf 'ERROR: port resolution failed; check .env PORT.\n' >&2
    exit 1
  }
  PORT="$(parse_port_json "$PORT_JSON")" || {
    printf 'ERROR: port resolution returned an invalid port.\n' >&2
    exit 1
  }
  HEALTH_URL="http://127.0.0.1:${PORT}/health/live"
  APP_URL="http://localhost:${PORT}/"

  : >> "$LOG_FILE"
  node dist/server/index.js </dev/null >>"$LOG_FILE" 2>&1 &
  spawned_pid=$!
  printf '%s\n' "$spawned_pid" > "$PID_FILE"

  deadline=$(( $(date +%s) + 15 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! kill -0 "$spawned_pid" 2>/dev/null; then
      break
    fi
    if health_ok; then
      break
    fi
    sleep 0.5
  done

  if ! kill -0 "$spawned_pid" 2>/dev/null || ! health_ok; then
    # Clear only the PID we just wrote, and only if it still belongs to us.
    current_pid=$(cat "$PID_FILE" 2>/dev/null || true)
    if [ "$current_pid" = "$spawned_pid" ]; then
      rm -f -- "$PID_FILE"
    fi
    printf 'ERROR: ZWA server did not become healthy; see %s\n' "$LOG_FILE" >&2
    exit 1
  fi
fi

printf 'URL=%s\n' "$APP_URL"

if [ "$ENSURE_ONLY" -eq 1 ]; then
  exit 0
fi

# Click path: open only after health succeeded.
if command -v termux-open-url >/dev/null 2>&1; then
  termux-open-url "$APP_URL" >/dev/null 2>&1 || true
elif command -v am >/dev/null 2>&1; then
  am start -a android.intent.action.VIEW -d "$APP_URL" >/dev/null 2>&1 || true
elif command -v xdg-open >/dev/null 2>&1; then
  xdg-open "$APP_URL" >/dev/null 2>&1 || true
else
  printf 'Open this URL in a browser: %s\n' "$APP_URL"
fi
