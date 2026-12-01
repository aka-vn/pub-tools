#!/usr/bin/env bash
# One-command ZWA install/update for Linux and macOS: fetches the prebuilt
# zwa-deploy.zip GitHub Release asset, installs runtime deps, configures .env,
# starts one detached server after a bounded health check and writes a launcher
# shortcut — no build, no copy from another device and no autostart service.
# Operator syntax check: bash -n scripts/install.sh
set -euo pipefail
set +x

GITHUB_REPO_URL="${GITHUB_REPO_URL:-https://github.com/aka-vn/pub-tools}"
GITHUB_REPO="${GITHUB_REPO:-${GITHUB_REPO_URL#https://github.com/}}"
ASSET_NAME="${ASSET_NAME:-zwa-deploy.zip}"
VERSION="${1:-latest}"
INSTALL_DIR="${HOME}/zwa"
MAX_ENTRIES=1000
MAX_UNCOMPRESSED=209715200

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
TMP_DIR=''
cleanup() { [ -n "$TMP_DIR" ] && rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT

ensure_node() {
  if command -v node >/dev/null 2>&1; then return; fi
  case "$(uname -s)" in
    Darwin)
      if command -v brew >/dev/null 2>&1; then
        brew install node@22 || die 'brew install node@22 failed; install Node 22 LTS manually from https://nodejs.org/.'
      else
        die 'Node.js is missing and Homebrew is unavailable. Install Node 22 LTS from https://nodejs.org/ then rerun this installer.'
      fi
      ;;
    Linux)
      local manager='' install_cmd=''
      if command -v apt-get >/dev/null 2>&1; then manager='apt-get'; install_cmd='apt-get install -y nodejs npm'; fi
      if [ -z "$manager" ] && command -v dnf >/dev/null 2>&1; then manager='dnf'; install_cmd='dnf install -y nodejs npm'; fi
      if [ -z "$manager" ] && command -v pacman >/dev/null 2>&1; then manager='pacman'; install_cmd='pacman -S --noconfirm nodejs npm'; fi
      if [ -z "$manager" ] && command -v zypper >/dev/null 2>&1; then manager='zypper'; install_cmd='zypper install -y nodejs npm'; fi
      if [ -z "$manager" ]; then
        die 'Node.js is missing and no supported manager (apt-get/dnf/pacman/zypper) was found. Install Node 22 LTS from https://nodejs.org/.'
      fi
      if [ "$(id -u)" -ne 0 ]; then
        die "Node.js is missing. Install it with: ${install_cmd} (run that manager command with elevated privileges), or install Node 22 LTS from https://nodejs.org/. Do not use sudo npm."
      fi
      # shellcheck disable=SC2086
      ${install_cmd} || die "Node.js install via ${manager} failed; install Node 22 LTS manually from https://nodejs.org/."
      ;;
    *)
      die 'Unsupported OS for automatic Node installation. Install Node 22 LTS from https://nodejs.org/.'
      ;;
  esac
  command -v node >/dev/null 2>&1 || die 'Node.js still not found on PATH after installation.'
}

validate_config() {
  [[ "$GITHUB_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die 'GITHUB_REPO must be owner/name (letters, digits, dot, dash, underscore).'
  [[ "$ASSET_NAME" =~ ^[A-Za-z0-9._-]+\.zip$ && "$ASSET_NAME" != *..* && "$ASSET_NAME" != */* && "$ASSET_NAME" != *\\* ]] || die 'ASSET_NAME must be a plain *.zip filename with no slashes or dot-dot segments.'
  [[ "$VERSION" =~ ^[A-Za-z0-9._-]+$ ]] || die 'VERSION must be "latest" or a plain release tag.'
}

fetch_metadata() {
  local url headers status
  case "$VERSION" in
    latest) url="https://api.github.com/repos/${GITHUB_REPO}/releases/latest" ;;
    *)      url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${VERSION}" ;;
  esac
  headers="${TMP_DIR}/release.headers"
  status=''
  status=$(curl -L --proto '=https' --tlsv1.2 --proto-redir '=https' -sS \
    -H 'Accept: application/vnd.github+json' -H 'User-Agent: zwa-installer' \
    "${AUTH_ARGS[@]}" -D "$headers" -o "${TMP_DIR}/release.json" -w '%{http_code}' "$url") || status='000'
  case "$status" in
    2??) ;;
    404) die "Release not found (404) for ${GITHUB_REPO} version ${VERSION}. Check VERSION and GITHUB_REPO."
         ;;
    403) if grep -qiE 'X-RateLimit-Remaining: 0|rate limit' "$headers" 2>/dev/null; then
           die 'GitHub API rate limit reached (403). Provide GITHUB_TOKEN or retry later.'
         fi
         die "GitHub denied access (403) to ${GITHUB_REPO}. For a private repo set GITHUB_TOKEN to a token with release read access."
         ;;
    429) die 'GitHub API rate limit reached (429). Provide GITHUB_TOKEN or retry later.'
         ;;
    000) die 'Could not reach the GitHub API over HTTPS/TLS 1.2. Check network and proxy settings.'
         ;;
    *)   die "GitHub Releases metadata request failed (HTTP ${status}). Check VERSION and GITHUB_REPO."
         ;;
  esac
}

resolve_asset_url() {
  node - "${TMP_DIR}/release.json" "$ASSET_NAME" <<'NODE'
const fs = require('node:fs');
const [metaPath, expected] = process.argv.slice(2);
let data;
try { data = JSON.parse(fs.readFileSync(metaPath, 'utf8')); }
catch { process.stderr.write('Release metadata was not valid JSON.\n'); process.exit(2); }
const assets = Array.isArray(data.assets) ? data.assets : [];
const asset = assets.find((item) => item && item.name === expected);
if (!asset || typeof asset.browser_download_url !== 'string') {
  process.stderr.write(`Release has no asset named ${expected}; publish it with node scripts/package-deploy.mjs.\n`);
  process.exit(3);
}
let parsed;
try { parsed = new URL(asset.browser_download_url); }
catch { process.stderr.write('Release asset URL was invalid.\n'); process.exit(4); }
const hostOk = parsed.hostname === 'github.com' || parsed.hostname.endsWith('.githubusercontent.com');
if (parsed.protocol !== 'https:' || !hostOk || parsed.username || parsed.password || parsed.search || parsed.hash) {
  process.stderr.write('Release asset URL failed the HTTPS/host/token-free check.\n');
  process.exit(4);
}
process.stdout.write(asset.browser_download_url);
NODE
}

verify_archive() {
  local zip="$1"
  [[ -s "$zip" ]] || die 'Downloaded archive is empty.'
  [[ "$(head -c 2 "$zip" | od -An -tx1 | tr -d ' \n')" == '504b' ]] || die 'Downloaded file has no ZIP magic bytes.'
  if [ -n "${ZWA_DEPLOY_SHA256:-}" ]; then
    [[ "$ZWA_DEPLOY_SHA256" =~ ^[A-Fa-f0-9]{64}$ ]] || die 'ZWA_DEPLOY_SHA256 must be exactly 64 hex characters.'
    local actual
    if command -v sha256sum >/dev/null 2>&1; then
      actual="$(sha256sum "$zip" | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
      actual="$(shasum -a 256 "$zip" | awk '{print $1}')"
    else
      die 'No sha256sum/shasum available to verify ZWA_DEPLOY_SHA256.'
    fi
    [[ "$actual" == "$ZWA_DEPLOY_SHA256" ]] || die 'Checksum mismatch: the downloaded archive does not match ZWA_DEPLOY_SHA256.'
  fi
}

# Embedded validator/extractor: allowlisted entries only, no traversal or links.
extract_archive() {
  local zip="$1" stage="$2"
  node - "$zip" "$stage" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const [zipPath, outDir] = process.argv.slice(2);
const MAX_ENTRIES = 1000;
const MAX_UNCOMPRESSED = 200 * 1024 * 1024;
const REQUIRED = [
  'package.json',
  'package-lock.json',
  'vendor/node-sqlite-shim/package.json',
  'scripts/env-init.mjs',
  'scripts/installer-port.mjs',
  'dist/ui/index.html',
  'dist/server/index.js',
];
const fail = (message) => { process.stderr.write(`${message}\n`); process.exit(1); };
const allowed = (name) => name === 'package.json' || name === 'package-lock.json' ||
  name.startsWith('vendor/node-sqlite-shim/') || name.startsWith('scripts/') || name.startsWith('dist/');
const safeName = (name) => {
  if (!name || name.includes('\\') || name.startsWith('/') || /^[A-Za-z]:/.test(name)) return false;
  const segments = name.split('/');
  if (segments.includes('..') || segments.includes('.')) return false;
  return allowed(name);
};
const buf = fs.readFileSync(zipPath);
if (buf.length < 22) fail('Archive is too small to be a valid ZIP.');
let eocd = -1;
const minEocd = Math.max(0, buf.length - 22 - 65535);
for (let offset = buf.length - 22; offset >= minEocd; offset -= 1) {
  if (buf.readUInt32LE(offset) === 0x06054b50) { eocd = offset; break; }
}
if (eocd < 0) fail('Archive has no ZIP end-of-central-directory record.');
const count = buf.readUInt16LE(eocd + 10);
if (count === 0xffff || count > MAX_ENTRIES) fail('Archive entry count is unsupported or exceeds 1000.');
let cursor = buf.readUInt32LE(eocd + 16);
const entries = [];
const seen = new Set();
let uncompressed = 0;
for (let index = 0; index < count; index += 1) {
  if (cursor + 46 > buf.length || buf.readUInt32LE(cursor) !== 0x02014b50) fail('Archive central directory is malformed.');
  const flags = buf.readUInt16LE(cursor + 8);
  const method = buf.readUInt16LE(cursor + 10);
  const compressedSize = buf.readUInt32LE(cursor + 20);
  const naturalSize = buf.readUInt32LE(cursor + 24);
  const nameLength = buf.readUInt16LE(cursor + 28);
  const extraLength = buf.readUInt16LE(cursor + 30);
  const commentLength = buf.readUInt16LE(cursor + 32);
  const externalAttributes = buf.readUInt32LE(cursor + 38);
  const localOffset = buf.readUInt32LE(cursor + 42);
  const nameStart = cursor + 46;
  const name = buf.toString('utf8', nameStart, nameStart + nameLength);
  if (!safeName(name) || seen.has(name)) fail('Archive contains a traversal, link, duplicate or out-of-allowlist entry.');
  seen.add(name);
  if (flags & 1) fail('Archive contains an encrypted entry.');
  if (method !== 0 && method !== 8) fail('Archive contains an unsupported compression method.');
  if (compressedSize === 0xffffffff || naturalSize === 0xffffffff) fail('ZIP64 entries are not supported.');
  const fileType = ((externalAttributes >>> 16) & 0o170000);
  if (fileType !== 0 && fileType !== 0o100000 && fileType !== 0o040000) fail('Archive contains a symlink or unsupported entry type.');
  uncompressed += naturalSize;
  if (uncompressed > MAX_UNCOMPRESSED) fail('Archive uncompressed size exceeds 200 MiB.');
  entries.push({ name, method, compressedSize, naturalSize, localOffset, fileType });
  cursor = nameStart + nameLength + extraLength + commentLength;
}
for (const required of REQUIRED) if (!seen.has(required)) fail(`Archive is missing required file: ${required}`);
const root = path.resolve(outDir);
for (const entry of entries) {
  const local = entry.localOffset;
  if (local + 30 > buf.length || buf.readUInt32LE(local) !== 0x04034b50) fail('Archive local header is malformed.');
  const nameLength = buf.readUInt16LE(local + 26);
  const extraLength = buf.readUInt16LE(local + 28);
  const localName = buf.toString('utf8', local + 30, local + 30 + nameLength);
  if (localName !== entry.name) fail('Archive local and central entry names disagree.');
  const target = path.resolve(root, ...entry.name.split('/'));
  if (target !== root && !target.startsWith(root + path.sep)) fail('Archive entry escapes the staging directory.');
  if (entry.name.endsWith('/')) {
    fs.mkdirSync(target, { recursive: true });
    continue;
  }
  const dataStart = local + 30 + nameLength + extraLength;
  const packed = buf.subarray(dataStart, dataStart + entry.compressedSize);
  if (packed.length !== entry.compressedSize) fail('Archive entry data is truncated.');
  const content = entry.method === 8 ? zlib.inflateRawSync(packed) : Buffer.from(packed);
  if (content.length !== entry.naturalSize) fail('Archive entry size does not match its header.');
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, content, { mode: 0o644 });
}
process.stdout.write(`staged ${entries.length} entries\n`);
NODE
}

promote() {
  local stage="$1" name rel dest
  mkdir -p "$INSTALL_DIR"
  for path in dist vendor/node-sqlite-shim; do
    if [ -L "${INSTALL_DIR}/${path}" ]; then die "Refusing to replace symlinked ${path} in ${INSTALL_DIR}; fix it manually."
    fi
  done
  # Preserve: .env, data/ (backups/media), node_modules/, *.log and every
  # unknown top-level entry. Only dist/, the shim, manifests and known scripts move.
  # dist/ and the SQLite shim are authoritative and replaced wholesale.
  rm -rf -- "${INSTALL_DIR}/dist" "${INSTALL_DIR}/vendor/node-sqlite-shim"
  mkdir -p "${INSTALL_DIR}/vendor"
  cp -R "${stage}/dist" "${INSTALL_DIR}/dist"
  cp -R "${stage}/vendor/node-sqlite-shim" "${INSTALL_DIR}/vendor/node-sqlite-shim"
  for name in package.json package-lock.json; do
    cp "${stage}/${name}" "${INSTALL_DIR}/${name}"
  done
  # Only archive-provided scripts are overwritten; unknown scripts stay.
  while IFS= read -r -d '' file; do
    rel="${file#"$stage/"}"
    dest="${INSTALL_DIR}/${rel}"
    mkdir -p "$(dirname "$dest")"
    cp "$file" "$dest"
  done < <(find "${stage}/scripts" -type f -print0)
}

main() {
  validate_config
  ensure_node
  TMP_DIR="$(mktemp -d)"
  local stage="${TMP_DIR}/stage"
  mkdir -p "$stage"
  AUTH_ARGS=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then AUTH_ARGS=(-H "Authorization: Bearer ${GITHUB_TOKEN}"); fi

  fetch_metadata
  local asset_url="${TMP_DIR}/asset.url"
  resolve_asset_url > "$asset_url" || die 'Asset lookup failed: check the release name/visibility and publish zwa-deploy.zip.'
  local zip="${TMP_DIR}/${ASSET_NAME}"
  curl -fL --proto '=https' --tlsv1.2 --proto-redir '=https' -sS "${AUTH_ARGS[@]}" \
    -o "$zip" "$(cat "$asset_url")" || die 'Asset download failed over HTTPS; check VERSION, GITHUB_TOKEN and network.'
  verify_archive "$zip"
  extract_archive "$zip" "$stage" || die 'Archive validation or extraction failed; nothing was installed.'
  promote "$stage"

  cd "$INSTALL_DIR"
  npm ci --omit=dev --engine-strict=false
  if [ ! -f .env ]; then npm run env:init; fi
  if ! chmod 600 .env 2>/dev/null; then
    printf 'Could not set .env to mode 0600; restrict it manually.\n' >&2
  fi

  local port_json port
  port_json="$(node scripts/installer-port.mjs --env .env --json)"
  port="$(node -e 'const value=JSON.parse(process.argv[1]).port; if(!Number.isInteger(value)||value<1||value>65535) process.exit(1); process.stdout.write(String(value));' "$port_json")" \
    || die 'Port resolution failed; check .env PORT.'
  local launcher="${INSTALL_DIR}/scripts/launcher.sh"
  local desktop_dir="${HOME}/.local/share/applications"
  local shortcut="${desktop_dir}/Zalo Web Access.desktop"
  local log_file="${INSTALL_DIR}/zwa-server.log"
  local server_state='started'

  # If an existing server is running, stop it first so the installer can reuse the port.
  if [ -f "${INSTALL_DIR}/zwa-server.pid" ]; then
    local existing_pid
    existing_pid="$(cat "${INSTALL_DIR}/zwa-server.pid" 2>/dev/null || true)"
    case "$existing_pid" in
      ''|*[!0-9]*) ;;
      *)
        if kill -0 "$existing_pid" 2>/dev/null; then
          server_state='restarted'
          kill "$existing_pid" 2>/dev/null || true
          local wait_deadline=$(( $(date +%s) + 10 ))
          while kill -0 "$existing_pid" 2>/dev/null && [ "$(date +%s)" -lt "$wait_deadline" ]; do
            sleep 0.5
          done
          if kill -0 "$existing_pid" 2>/dev/null; then
            kill -9 "$existing_pid" 2>/dev/null || true
            sleep 1
          fi
        fi
        ;;
    esac
    rm -f -- "${INSTALL_DIR}/zwa-server.pid"
  fi

  local launcher_output app_url
  launcher_output="$(bash "$launcher" --ensure-running 2>/dev/null)" \
    || die "Server did not start or become healthy; see ${log_file}."
  app_url="$(printf '%s\n' "$launcher_output" | sed -n 's/^URL=//p' | head -n 1)"
  [ -n "$app_url" ] || die "Launcher did not report a URL; see ${log_file}."

  mkdir -p "$desktop_dir"
  cat > "$shortcut" <<EOF
[Desktop Entry]
Type=Application
Name=Zalo Web Access
Comment=Open Zalo Web Access in a browser
Exec=/usr/bin/env bash "${launcher}"
Terminal=false
Categories=Network;
EOF
  chmod +x "$shortcut" 2>/dev/null || true

  printf 'ZWA installed/updated in: %s\n' "$INSTALL_DIR"
  printf 'Version: %s\n' "$VERSION"
  printf 'Port: %s\n' "$port"
  printf 'Server: %s and healthy at %s\n' "$server_state" "$app_url"
  printf 'URL: %s\n' "$app_url"
  printf 'Desktop launcher: %s\n' "$shortcut"
}

main "$@"
