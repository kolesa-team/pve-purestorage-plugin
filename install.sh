#!/usr/bin/env bash
# vim: noai:ts=2:sw=2:expandtab
#
# Pure Storage plugin installer for Proxmox VE.
# Installs or upgrades the plugin, writes the FlashArray multipath settings,
# and walks through the first connection to the array.
#
# Interactive:
#   sudo bash install.sh
#
# One step, no questions:
#   sudo bash install.sh --non-interactive --latest --multipath
#
# The script talks to this node only. Run it on every node of a cluster.
# Add the storage once.

# Re-exec under bash when started as `sh install.sh`.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

set -euo pipefail

INSTALLER_VERSION="1.0.0"
GITHUB_REPO="kolesa-team/pve-purestorage-plugin"
PACKAGE="libpve-storage-purestorage-perl"
PLUGIN_FILE="/usr/share/perl5/PVE/Storage/Custom/PureStoragePlugin.pm"
MULTIPATH_FILE="/etc/multipath/conf.d/pure-storage.conf"
LOG_FILE="/var/log/purestorage-installer.log"
BACKUP_DIR="/var/lib/purestorage-plugin-backups"
CLONE_DIR="/usr/local/src/pve-purestorage-plugin"
STORAGE_CFG="/etc/pve/storage.cfg"

EXIT_OK=0
EXIT_ERROR=1
EXIT_CANCEL=2

NON_INTERACTIVE=false
DO_LATEST=false
DO_SOURCE=false
DO_MULTIPATH=false
DO_CHECK=false
RELEASE=""
SOURCE_DIR=""
MULTIPATH_MODE=""
ISCSI_PORTALS=""
PROTOCOL=""
STORAGE_ID=""
ADDRESS=""
TOKEN_FILE=""
VGNAME=""
PODNAME=""
HGSUFFIX=""
CONTENT=""
NODES=""
CHECK_SSL=false
NVME_ID=""
NVME_NQN=""
NVME_PORTALS=""

SCRIPT_DIR=""
LATEST_TAG=""
LATEST_TAG_CHECKED=false
APT_UPDATED=false
IN_SETUP=false
TMP_DIRS=()

if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fi

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  reset=$'\033[0m'
  red=$'\033[31m'
  green=$'\033[32m'
  yellow=$'\033[33m'
  blue=$'\033[34m'
  cyan=$'\033[36m'
  bold=$'\033[1m'
else
  reset="" red="" green="" yellow="" blue="" cyan="" bold=""
fi

cleanup_tmp() {
  local dir
  for dir in "${TMP_DIRS[@]+"${TMP_DIRS[@]}"}"; do
    rm -rf "$dir"
  done
  TMP_DIRS=()
}

trap cleanup_tmp EXIT
trap 'printf "\n"; exit '"$EXIT_CANCEL" INT

log() {
  local level="$1"
  shift
  [[ -n "${LOG_FILE:-}" ]] || return 0
  # Skip the write when the log cannot be created. A failed redirect would
  # print its own error on top of the message the user is reading.
  [[ -w "$LOG_FILE" || ( ! -e "$LOG_FILE" && -w "$(dirname "$LOG_FILE")" ) ]] || return 0
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

# Status lines go to stderr so command substitutions only capture values.
info() { printf '%b\n' "${blue}..${reset}  $*" >&2; log INFO "$*"; }
ok()   { printf '%b\n' "${green}ok${reset}  $*" >&2; log OK "$*"; }
warn() { printf '%b\n' "${yellow}!!${reset}  $*" >&2; log WARN "$*"; }
err()  { printf '%b\n' "${red}error${reset}  $*" >&2; log ERROR "$*"; }

die() {
  err "$*"
  exit "$EXIT_ERROR"
}

section() {
  printf '\n%b%s%b\n' "${bold}${cyan}" "$*" "$reset" >&2
}

# mktemp in the current shell. A command substitution would drop the directory
# from TMP_DIRS, and the exit trap would leave it behind.
make_tmp() {
  TMP_DIR=$(mktemp -d)
  TMP_DIRS+=("$TMP_DIR")
}

pause() {
  [[ "$NON_INTERACTIVE" == true ]] && return 0
  local _unused
  read -rp "Press Enter to continue... " _unused || true
}

confirm() {
  local text="$1"
  local default="${2:-y}"
  local reply hint
  if [[ "$NON_INTERACTIVE" == true ]]; then
    [[ "$default" == y ]]
    return
  fi
  if [[ "$default" == y ]]; then
    hint="[Y/n]"
  else
    hint="[y/N]"
  fi
  read -rp "$text $hint " reply || return 1
  reply=${reply:-$default}
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

prompt() {
  local text="$1"
  local default="${2-}"
  local reply
  if [[ "$NON_INTERACTIVE" == true ]]; then
    [[ -n "$default" ]] || die "Missing value: $text"
    printf '%s' "$default"
    return 0
  fi
  if [[ -n "$default" ]]; then
    read -rp "$text [$default]: " reply || return 1
    printf '%s' "${reply:-$default}"
    return 0
  fi
  while true; do
    read -rp "$text: " reply || return 1
    if [[ -n "$reply" ]]; then
      printf '%s' "$reply"
      return 0
    fi
    err "Enter a value."
  done
}

# Empty input is allowed. Non-interactive mode returns an empty value.
prompt_optional() {
  local text="$1"
  local reply
  if [[ "$NON_INTERACTIVE" == true ]]; then
    printf ''
    return 0
  fi
  read -rp "$text: " reply || return 1
  printf '%s' "$reply"
}

prompt_secret() {
  local text="$1"
  local reply
  if [[ "$NON_INTERACTIVE" == true ]]; then
    die "Missing value: $text"
  fi
  while true; do
    read -rsp "$text: " reply || return 1
    printf '\n' >&2
    if [[ -n "$reply" && "$reply" != *$'\n'* ]]; then
      printf '%s' "$reply"
      return 0
    fi
    err "Enter a value."
  done
}

show_choices() {
  local back_label="$1"
  local title="$2"
  shift 2
  local i=1 opt
  printf '\n%b%s%b\n\n' "$bold" "$title" "$reset" >&2
  for opt in "$@"; do
    printf '  %b%d)%b %s\n' "$cyan" "$i" "$reset" "$opt" >&2
    i=$((i + 1))
  done
  printf '  %b0)%b %s\n\n' "$yellow" "$reset" "$back_label" >&2
}

menu_read() {
  local max="$1"
  local choice
  while true; do
    read -rp "Enter choice [0-${max}]: " choice || return 1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 0 && choice <= max )); then
      printf '%s' "$choice"
      return 0
    fi
    err "Enter a number from 0 to ${max}."
  done
}

usage() {
  cat <<EOF
Pure Storage plugin installer for Proxmox VE (v${INSTALLER_VERSION})

Usage:
  install.sh
  install.sh --non-interactive --latest [--multipath]
  install.sh --release 1.2.3
  install.sh --source [--source-dir PATH]

With no arguments the installer opens a menu. Run it as root on the
Proxmox node. On a cluster, run it on every node. Add the storage once.

Actions:
  --latest                 Install or upgrade from the latest GitHub release
  --release VERSION        Install or upgrade this release (1.2.3 or v1.2.3)
  --source                 Install or upgrade from a checkout
  --source-dir PATH        Checkout to use with --source
  --multipath              Write the FlashArray multipath settings
  --multipath-mode MODE    pure-only (default) or device-only
  --iscsi ADDRS            Discover and log in to these data addresses
  --protocol PROTO         iscsi (default), fc, or nvme-tcp
  --storage-id ID          Add this storage (needs --address and --token-file)
  --address URL            Management URL. A bare host gets https://
  --token-file PATH        File containing the API token. Not printed
  --vgname NAME            Volume group on the array
  --podname NAME           Pod on the array. Not together with --vgname
  --hgsuffix SUFFIX        Suffix on the host name the array sees
  --content LIST           images (default) or images,rootdir
  --nodes LIST             Limit the storage to these nodes
  --check-ssl              Verify the array TLS certificate
  --nvme-id ID             nvmeof storage id (default: <storage-id>-nvme)
  --nvme-nqn NQN           Array subsystem NQN for NVMe/TCP
  --nvme-portals ADDRS     NVMe/TCP data addresses
  --check                  Print the state of this node and exit
  --non-interactive        Accept defaults and fail instead of prompting
  --help                   Show this help

Multipath modes:
  pure-only     find_multipaths no, and only FlashArray disks are multipathed.
                This matches the installation guide.
  device-only   FlashArray device settings only. Other arrays are left alone.
                Use this when the node already multipaths another SAN.

Examples:
  sudo bash install.sh
  sudo bash install.sh --non-interactive --latest --multipath
  sudo bash install.sh --release 1.2.3
  sudo bash install.sh --non-interactive --latest --multipath \\
    --iscsi 10.0.0.1,10.0.0.2 \\
    --storage-id pure --address https://array.example.com \\
    --token-file /root/pure.token --vgname pure_vg

From another machine:
  bash <(curl -fsSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh)

Log: ${LOG_FILE}
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --non-interactive) NON_INTERACTIVE=true; shift ;;
      --latest) DO_LATEST=true; shift ;;
      --source) DO_SOURCE=true; shift ;;
      --multipath) DO_MULTIPATH=true; shift ;;
      --check) DO_CHECK=true; shift ;;
      --check-ssl) CHECK_SSL=true; shift ;;
      --help|-h) usage; exit "$EXIT_OK" ;;
      --version)
        if [[ $# -lt 2 || "$2" == --* ]]; then
          printf 'Pure Storage plugin installer %s\n' "$INSTALLER_VERSION"
          exit "$EXIT_OK"
        fi
        RELEASE="$2"
        shift 2
        ;;
      --release)
        [[ $# -ge 2 && "$2" != --* ]] || die "--release needs a version, for example 1.2.3"
        RELEASE="$2"
        shift 2
        ;;
      --source-dir|--multipath-mode|--iscsi|--protocol|--storage-id|--address|--token-file|--vgname|--podname|--hgsuffix|--content|--nodes|--nvme-id|--nvme-nqn|--nvme-portals)
        [[ $# -ge 2 && "$2" != --* ]] || die "$1 needs a value"
        case "$1" in
          --source-dir) SOURCE_DIR=$2 ;;
          --multipath-mode) MULTIPATH_MODE=$2 ;;
          --iscsi) ISCSI_PORTALS=$2 ;;
          --protocol) PROTOCOL=$2 ;;
          --storage-id) STORAGE_ID=$2 ;;
          --address) ADDRESS=$2 ;;
          --token-file) TOKEN_FILE=$2 ;;
          --vgname) VGNAME=$2 ;;
          --podname) PODNAME=$2 ;;
          --hgsuffix) HGSUFFIX=$2 ;;
          --content) CONTENT=$2 ;;
          --nodes) NODES=$2 ;;
          --nvme-id) NVME_ID=$2 ;;
          --nvme-nqn) NVME_NQN=$2 ;;
          --nvme-portals) NVME_PORTALS=$2 ;;
        esac
        shift 2
        ;;
      *)
        die "Unknown option: $1 (see --help)"
        ;;
    esac
  done

  local actions=0
  [[ "$DO_LATEST" == true ]] && actions=$((actions + 1))
  [[ -n "$RELEASE" ]] && actions=$((actions + 1))
  [[ "$DO_SOURCE" == true ]] && actions=$((actions + 1))
  if (( actions > 1 )); then
    die "Use only one of --latest, --release, or --source."
  fi
  case "${MULTIPATH_MODE}" in
    ""|pure-only|device-only) ;;
    *) die "--multipath-mode must be pure-only or device-only." ;;
  esac
  case "${PROTOCOL}" in
    ""|iscsi|fc|nvme-tcp) ;;
    *) die "--protocol must be iscsi, fc, or nvme-tcp." ;;
  esac
  if [[ -n "$VGNAME" && -n "$PODNAME" ]]; then
    die "Use --vgname or --podname, not both."
  fi
}

check_root() {
  [[ "$(uname -s)" == Linux ]] || die "This installer runs on a Proxmox VE node."
  [[ ${EUID} -eq 0 ]] || die "Run this installer as root: sudo bash install.sh"
}

init_log() {
  mkdir -p "$(dirname "$LOG_FILE")"
  touch "$LOG_FILE"
  chmod 640 "$LOG_FILE" || true
  log INFO "Installer ${INSTALLER_VERSION} started"
}

check_pve() {
  command -v pveversion >/dev/null 2>&1 || die "This installer runs on a Proxmox VE node."
  local ver
  ver=$(dpkg-query -W -f '${Version}' libpve-storage-perl 2>/dev/null || true)
  [[ -n "$ver" ]] || die "libpve-storage-perl is not installed. This does not look like Proxmox VE."
  dpkg --compare-versions "$ver" ge 8.3.5 \
    || die "libpve-storage-perl ${ver} is too old. Proxmox VE 8.4 or newer is required."
}

pve_version() {
  pveversion 2>/dev/null | awk -F/ 'NR == 1 { print $2; exit }'
}

node_name() {
  hostname -s 2>/dev/null || hostname
}

cluster_count() {
  local members="/etc/pve/.members" count=""
  if [[ -f "$members" ]] && command -v python3 >/dev/null 2>&1; then
    count=$(python3 - "$members" <<'PY' 2>/dev/null || true
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
count = data.get("cluster", {}).get("nodes")
if not isinstance(count, int):
    count = len(data.get("nodelist", {}))
print(count)
PY
)
  fi
  if [[ "$count" =~ ^[0-9]+$ ]]; then
    printf '%s' "$count"
    return 0
  fi
  if [[ -d /etc/pve/nodes ]]; then
    find /etc/pve/nodes -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '
    return 0
  fi
  printf '1'
}

package_version() {
  local ver
  ver=$(dpkg-query -W -f '${Version}' "$PACKAGE" 2>/dev/null) || return 1
  [[ -n "$ver" ]] || return 1
  printf '%s' "$ver"
}

debian_upstream() {
  local ver="$1"
  if [[ "$ver" =~ ^(.*)-[0-9]+$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$ver"
  fi
}

source_version() {
  local line
  [[ -f "$PLUGIN_FILE" ]] || return 1
  line=$(grep -m1 '^our $PLUGIN_VERSION = ' "$PLUGIN_FILE" || true)
  line=${line#*\'}
  line=${line%%\'*}
  printf '%s' "$line"
}

describe_plugin() {
  local ver stamped
  if ver=$(package_version); then
    printf '%s (package)' "$ver"
    return 0
  fi
  if [[ -f "$PLUGIN_FILE" ]]; then
    stamped=$(source_version || true)
    if [[ -n "$stamped" ]]; then
      printf '%s (source)' "$stamped"
    else
      printf '%s' "source checkout, no release version"
    fi
    return 0
  fi
  printf '%s' "not installed"
}

apt_update_once() {
  [[ "$APT_UPDATED" == true ]] && return 0
  info "Updating package lists"
  apt-get update -qq || return 1
  APT_UPDATED=true
}

apt_env() {
  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a
  export APT_LISTCHANGES_FRONTEND=none
}

ensure_packages() {
  local missing=() pkg
  for pkg in "$@"; do
    if ! dpkg-query -W -f '${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      missing+=("$pkg")
    fi
  done
  ((${#missing[@]} == 0)) && return 0
  apt_env
  apt_update_once
  info "Installing ${missing[*]}"
  apt-get install -y "${missing[@]}" || return 1
}

github_get() {
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 \
      -A "pve-purestorage-installer/${INSTALLER_VERSION}" \
      -o "$dest" "$url"
    return
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -q -O "$dest" "$url"
    return
  fi
  die "curl or wget is required."
}

ensure_fetch_tools() {
  local missing=()
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || missing+=(curl)
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  ((${#missing[@]} == 0)) && return 0
  ensure_packages "${missing[@]}"
}

# Prints the tag. Does not update the cache: callers run this inside a
# command substitution, which cannot write the parent shell's variables.
fetch_latest_tag() {
  ensure_fetch_tools
  local tmp tag
  tmp=$(mktemp)
  if ! github_get "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" "$tmp"; then
    rm -f "$tmp"
    warn "Could not reach GitHub to read the latest release."
    return 1
  fi
  if ! tag=$(python3 - "$tmp" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
if not isinstance(data, dict) or "tag_name" not in data:
    sys.stderr.write((data.get("message") if isinstance(data, dict) else "bad response") + "\n")
    sys.exit(1)
print(data["tag_name"])
PY
  ); then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  printf '%s' "$tag"
}

load_latest_tag() {
  [[ "$LATEST_TAG_CHECKED" == true ]] && return 0
  LATEST_TAG_CHECKED=true
  LATEST_TAG=$(fetch_latest_tag || true)
}

valid_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-(rc|beta)\.[0-9]+)?$ ]]
}

release_assets() {
  local tag="$1" tmp="$2"
  ensure_fetch_tools
  github_get "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${tag}" "$tmp" \
    || die "No GitHub release ${tag}."
  python3 - "$tmp" "$PACKAGE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
package = sys.argv[2]
if not isinstance(data, dict) or "tag_name" not in data:
    sys.stderr.write((data.get("message") if isinstance(data, dict) else "bad response") + "\n")
    sys.exit(1)
deb = sums = ""
for asset in data.get("assets", []):
    name = asset.get("name", "")
    if name.endswith("_all.deb") and name.startswith(package + "_"):
        deb = asset.get("browser_download_url", "")
    elif name == "sha256sums":
        sums = asset.get("browser_download_url", "")
if not deb:
    version = data["tag_name"][1:] if data["tag_name"].startswith("v") else data["tag_name"]
    deb = "https://github.com/{repo}/releases/download/{tag}/{pkg}_{ver}-1_all.deb".format(
        repo="kolesa-team/pve-purestorage-plugin",
        tag=data["tag_name"],
        pkg=package,
        ver=version,
    )
print(deb)
print(sums)
PY
}

warn_service_restart() {
  warn "Installing the package restarts Proxmox services."
  warn "The Proxmox web shell drops when pvedaemon restarts. SSH stays up."
}

install_deb_file() {
  local deb="$1"
  local target installed extra=()
  target=$(dpkg-deb -f "$deb" Version)
  [[ -n "$target" ]] || die "The downloaded file is not a Debian package."
  installed=$(package_version || true)
  if [[ -n "$installed" ]] && dpkg --compare-versions "$installed" eq "$target"; then
    ok "Package ${target} is already installed."
    return 0
  fi
  if [[ -n "$installed" ]] && dpkg --compare-versions "$installed" gt "$target"; then
    warn "Installed ${installed} is newer than ${target}."
    if [[ "$NON_INTERACTIVE" == true ]]; then
      info "Installing the requested older release."
    elif ! confirm "Install the older release?" n; then
      info "Left ${installed} in place."
      return 0
    fi
    extra+=(--allow-downgrades)
  fi
  warn_service_restart
  apt_env
  apt_update_once
  info "Installing ${PACKAGE} ${target}"
  if ((${#extra[@]} > 0)); then
    apt-get install -y "${extra[@]}" "$deb" || return 1
  else
    apt-get install -y "$deb" || return 1
  fi
  ok "Installed ${PACKAGE} $(package_version)"
  INSTALLED_CHANGED=true
}

install_release_tag() {
  local tag="$1"
  local version="${tag#v}"
  local dir deb sums
  valid_version "$version" || die "Version '${version}' is not a release (expected 1.2.3, 1.2.3-rc.1, or 1.2.3-beta.1)."
  section "Release ${tag}"
  if [[ "$NON_INTERACTIVE" != true ]]; then
    confirm "Install or upgrade to ${tag} on $(node_name)?" y || return 0
  fi
  info "Looking up ${tag}"
  make_tmp
  dir=$TMP_DIR
  {
    read -r deb
    read -r sums
  } < <(release_assets "$tag" "$dir/release.json")
  [[ -n "$deb" ]] || die "Release ${tag} has no Debian package."
  info "Downloading $(basename "$deb")"
  github_get "$deb" "$dir/$(basename "$deb")" || die "Download failed: $deb"
  if [[ -n "$sums" ]]; then
    github_get "$sums" "$dir/sha256sums" || die "Could not download checksums for ${tag}."
    info "Checking the package checksum"
    if ! (cd "$dir" && sha256sum -c --ignore-missing sha256sums); then
      die "Checksum mismatch. The package was not installed."
    fi
  else
    warn "This release has no sha256sums file. The package was not verified."
  fi
  INSTALLED_CHANGED=false
  install_deb_file "$dir/$(basename "$deb")"
  if [[ "$INSTALLED_CHANGED" == true ]]; then
    offer_setup
  fi
}

install_latest() {
  section "Latest release"
  LATEST_TAG_CHECKED=false
  load_latest_tag
  [[ -n "$LATEST_TAG" ]] || die "Could not read the latest release from GitHub."
  info "Latest release is ${LATEST_TAG}"
  install_release_tag "$LATEST_TAG"
}

checkout_root() {
  local dir="$1"
  [[ -f "$dir/PureStoragePlugin.pm" \
    && -f "$dir/udev/59-pure-storage-kpartx.rules" \
    && -f "$dir/udev/68-pure-storage.rules" ]]
}

clone_main() {
  ensure_packages git ca-certificates
  if [[ -d "${CLONE_DIR}/.git" ]]; then
    info "Updating ${CLONE_DIR}"
    git -C "$CLONE_DIR" pull --ff-only || return 1
  elif [[ -e "$CLONE_DIR" ]]; then
    die "${CLONE_DIR} exists and is not a git checkout."
  else
    info "Cloning ${GITHUB_REPO}"
    mkdir -p "$(dirname "$CLONE_DIR")"
    git clone --depth 1 "https://github.com/${GITHUB_REPO}.git" "$CLONE_DIR" || return 1
  fi
  printf '%s' "$CLONE_DIR"
}

backup_file() {
  local path="$1"
  [[ -f "$path" ]] || return 0
  mkdir -p "$BACKUP_DIR"
  local dest="${BACKUP_DIR}/$(basename "$path").$(date '+%Y%m%d_%H%M%S')"
  cp -a "$path" "$dest"
  info "Saved the previous file to ${dest}"
}

install_source_tree() {
  local dir="$1"
  local changed=false
  checkout_root "$dir" || die "${dir} does not contain the plugin and its udev rules."
  section "Install from ${dir}"
  if package_version >/dev/null; then
    warn "The Debian package is installed. These files replace the package copies until the next package upgrade."
    if [[ "$NON_INTERACTIVE" != true ]] && ! confirm "Continue with the checkout?" n; then
      return 0
    fi
  fi
  ensure_packages \
    libpve-common-perl libpve-storage-perl \
    libwww-perl libhttp-message-perl liburi-perl libjson-xs-perl \
    multipath-tools kpartx dmsetup udev
  if ! cmp -s "$dir/PureStoragePlugin.pm" "$PLUGIN_FILE"; then
    backup_file "$PLUGIN_FILE"
    install -D -m 644 "$dir/PureStoragePlugin.pm" "$PLUGIN_FILE"
    changed=true
  fi
  local rule
  for rule in 59-pure-storage-kpartx.rules 68-pure-storage.rules; do
    if ! cmp -s "$dir/udev/$rule" "/usr/lib/udev/rules.d/$rule"; then
      backup_file "/usr/lib/udev/rules.d/$rule"
      install -m 644 "$dir/udev/$rule" /usr/lib/udev/rules.d/
      changed=true
    fi
  done
  if [[ "$changed" == false ]]; then
    ok "This checkout is already installed."
    return 0
  fi
  udevadm control --reload-rules || true
  if command -v perl >/dev/null 2>&1; then
    local perl_err
    perl_err=$(mktemp)
    TMP_DIRS+=("$perl_err")
    if ! perl -I/usr/share/perl5 -c "$PLUGIN_FILE" >"$perl_err" 2>&1; then
      warn "perl -c reported a problem. The file is installed."
      cat "$perl_err" >&2 || true
      log WARN "perl -c failed for ${PLUGIN_FILE}"
    fi
  fi
  warn_service_restart
  if confirm "Restart Proxmox services now?" y; then
    local svc
    for svc in pve-cluster pvedaemon pvestatd pveproxy pvescheduler; do
      systemctl try-restart "${svc}.service" || true
    done
    ok "Services restarted"
  fi
  ok "Installed the plugin from ${dir}"
  offer_setup
}

install_from_source() {
  local dir="" choice
  section "Source"
  if [[ -n "$SOURCE_DIR" ]]; then
    dir=$SOURCE_DIR
  elif [[ -n "$SCRIPT_DIR" ]] && checkout_root "$SCRIPT_DIR"; then
    if [[ "$NON_INTERACTIVE" == true ]]; then
      dir=$SCRIPT_DIR
    else
      show_choices "Back" "Which source?" \
        "This checkout (${SCRIPT_DIR})" \
        "Clone the main branch from GitHub"
      choice=$(menu_read 2) || return 1
      case "$choice" in
        0) return 0 ;;
        1) dir=$SCRIPT_DIR ;;
        2) dir=$(clone_main) || return 1 ;;
      esac
    fi
  else
    info "No checkout was found next to this script."
    if [[ "$NON_INTERACTIVE" == true ]] || confirm "Clone the main branch and install it?" y; then
      dir=$(clone_main) || return 1
    else
      return 0
    fi
  fi
  install_source_tree "$dir"
}

pick_release() {
  section "Choose a release"
  info "Fetching releases from GitHub"
  ensure_fetch_tools
  local tmp installed_up="" ver
  make_tmp
  tmp="${TMP_DIR}/releases.json"
  github_get "https://api.github.com/repos/${GITHUB_REPO}/releases?per_page=20" "$tmp" \
    || die "Could not fetch the release list."
  if ver=$(package_version); then
    installed_up=$(debian_upstream "$ver")
  fi
  local parsed
  parsed=$(python3 - "$tmp" "$installed_up" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
installed = sys.argv[2]
if isinstance(data, dict):
    sys.stderr.write(data.get("message", "GitHub API error") + "\n")
    sys.exit(1)
for release in data[:20]:
    tag = release.get("tag_name") or ""
    if not tag:
        continue
    flags = []
    if release.get("prerelease"):
        flags.append("pre-release")
    if installed and tag.lstrip("v") == installed:
        flags.append("installed")
    label = tag
    if flags:
        label += "  (" + ", ".join(flags) + ")"
    print(tag + "\t" + label)
PY
  ) || die "Could not read the release list."
  local -a tags=() labels=()
  local line tag label
  while IFS=$'\t' read -r tag label; do
    [[ -n "$tag" ]] || continue
    tags+=("$tag")
    labels+=("$label")
  done <<< "$parsed"
  ((${#tags[@]} > 0)) || die "GitHub returned no releases."
  labels+=("Type a version")
  show_choices "Back" "Select a release" "${labels[@]}"
  local choice
  choice=$(menu_read ${#labels[@]}) || return 1
  [[ "$choice" == 0 ]] && return 0
  if (( choice == ${#labels[@]} )); then
    local typed
    typed=$(prompt "Version (for example 1.2.3)") || return 1
    typed=${typed#v}
    valid_version "$typed" || die "'${typed}' is not a release version."
    install_release_tag "v${typed}"
    return 0
  fi
  install_release_tag "${tags[$((choice - 1))]}"
}

# Multipath configuration from docs/install.md. The drop-in is merged with
# /etc/multipath.conf, which this installer does not replace.
write_multipath_file() {
  local dest="$1" mode="$2"
  if [[ "$mode" == pure-only ]]; then
    cat >"$dest" <<'EOF'
# Managed by the Pure Storage plugin installer (pure-only).
# multipathd reads this after /etc/multipath.conf. Removing this file and
# running `multipathd reconfigure` restores the previous behaviour.

defaults {
  polling_interval 5
  find_multipaths no
}

devices {
  device {
    vendor               "PURE"
    product              "FlashArray"
    path_selector        "queue-length 0"
    hardware_handler     "1 alua"
    path_grouping_policy group_by_prio
    prio                 alua
    failback             immediate
    path_checker         tur
    fast_io_fail_tmo     10
    user_friendly_names  no
    no_path_retry        60
    features             "0"
    dev_loss_tmo         60
    recheck_wwid         yes
    skip_kpartx          yes
  }
}

blacklist {
  device {
    vendor  ".*"
    product ".*"
  }
}

blacklist_exceptions {
  wwid "3624a9370.*"
  device {
    vendor "PURE"
  }
}
EOF
  else
    cat >"$dest" <<'EOF'
# Managed by the Pure Storage plugin installer (device-only).
# FlashArray path settings only. find_multipaths and the blacklist stay in
# /etc/multipath.conf, so other arrays on this node are left alone.

devices {
  device {
    vendor               "PURE"
    product              "FlashArray"
    path_selector        "queue-length 0"
    hardware_handler     "1 alua"
    path_grouping_policy group_by_prio
    prio                 alua
    failback             immediate
    path_checker         tur
    fast_io_fail_tmo     10
    user_friendly_names  no
    no_path_retry        60
    features             "0"
    dev_loss_tmo         60
    recheck_wwid         yes
    skip_kpartx          yes
  }
}
EOF
  fi
}

foreign_multipath_maps() {
  command -v multipath >/dev/null 2>&1 || return 0
  multipath -ll 2>/dev/null | awk '
    /^[[:alnum:]]/ {
      wwid = $1
      if (match($0, /\([0-9a-fA-F]+\)/)) {
        wwid = substr($0, RSTART + 1, RLENGTH - 2)
      }
      if (wwid !~ /^3624a937/) {
        print $0
      }
    }
  '
}

configure_multipath() {
  local mode="${1:-${MULTIPATH_MODE}}"
  local -a foreign=()
  section "Multipath"
  ensure_packages multipath-tools kpartx dmsetup
  mapfile -t foreign < <(foreign_multipath_maps || true)
  if [[ -z "$mode" ]]; then
    if ((${#foreign[@]} > 0)); then
      warn "This node has multipath maps that are not FlashArray volumes:"
      printf '    %s\n' "${foreign[@]}"
      warn "The recommended Pure-only settings stop multipath from managing those maps."
    else
      info "No multipath maps from other arrays were found."
    fi
    info "pure-only matches the installation guide: find_multipaths no, and only FlashArray disks are multipathed."
    info "device-only adds the FlashArray settings and leaves every other array alone."
    if [[ "$NON_INTERACTIVE" == true ]]; then
      if ((${#foreign[@]} > 0)); then
        die "Other multipath maps are present. Re-run with --multipath-mode pure-only or --multipath-mode device-only."
      fi
      mode=pure-only
    else
      show_choices "Back" "Multipath settings" \
        "Recommended Pure-only settings" \
        "FlashArray device settings only"
      local choice
      choice=$(menu_read 2) || return 1
      case "$choice" in
        0) return 0 ;;
        1) mode=pure-only ;;
        2) mode=device-only ;;
      esac
    fi
  fi
  [[ "$mode" == pure-only || "$mode" == device-only ]] || die "Unknown multipath mode: ${mode}"
  if [[ "$mode" == pure-only ]] && ((${#foreign[@]} > 0)) && [[ -n "$MULTIPATH_MODE" || "$NON_INTERACTIVE" == true ]]; then
    warn "Other multipath maps are present. pure-only will stop managing them:"
    printf '    %s\n' "${foreign[@]}" >&2
  fi
  if [[ -f "$MULTIPATH_FILE" ]] && ! grep -q 'Managed by the Pure Storage plugin installer' "$MULTIPATH_FILE"; then
    warn "${MULTIPATH_FILE} exists and was not written by this installer."
    if [[ "$NON_INTERACTIVE" == true ]]; then
      die "Move that file aside, or run without --non-interactive to replace it."
    fi
    confirm "Replace it?" n || return 0
  fi
  local dir rendered backup="" wrote=false
  dir=$(dirname "$MULTIPATH_FILE")
  mkdir -p "$dir"
  make_tmp
  rendered="${TMP_DIR}/pure-storage.conf"
  write_multipath_file "$rendered" "$mode"
  if [[ -f "$MULTIPATH_FILE" ]] && cmp -s "$rendered" "$MULTIPATH_FILE"; then
    ok "Multipath settings are already in place (${mode})."
  else
    if [[ -f "$MULTIPATH_FILE" ]]; then
      backup="${MULTIPATH_FILE}.bak.$(date '+%Y%m%d_%H%M%S')"
      cp -a "$MULTIPATH_FILE" "$backup"
      info "Previous settings saved to ${backup}"
    fi
    install -m 644 "$rendered" "$MULTIPATH_FILE"
    wrote=true
    ok "Wrote ${MULTIPATH_FILE}"
  fi
  systemctl enable --now multipathd || return 1
  if ! multipathd reconfigure; then
    err "multipathd rejected the configuration."
    if [[ "$wrote" == true ]]; then
      if [[ -n "$backup" ]]; then
        mv "$backup" "$MULTIPATH_FILE"
        multipathd reconfigure || true
        err "Restored the previous file."
      else
        rm -f "$MULTIPATH_FILE"
        err "Removed the new file."
      fi
    fi
    return 1
  fi
  udevadm control --reload-rules || true
  ok "multipathd reloaded the configuration"
}

split_list() {
  local raw="$1" part
  local -a parts=()
  IFS=', ' read -ra parts <<< "$raw"
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] && printf '%s\n' "$part"
  done
}

connect_iscsi() {
  local raw="$1"
  local -a portals=()
  local portal
  while IFS= read -r portal; do
    [[ -n "$portal" ]] && portals+=("$portal")
  done < <(split_list "$raw")
  ((${#portals[@]} > 0)) || die "No iSCSI addresses were given."
  section "iSCSI"
  ensure_packages open-iscsi
  systemctl enable --now iscsid >/dev/null 2>&1 || true
  systemctl enable --now open-iscsi >/dev/null 2>&1 || true
  local found=0 line target iqn portal_addr
  for portal in "${portals[@]}"; do
    info "Discovering targets on ${portal}"
    local output
    if ! output=$(iscsiadm -m discovery -t sendtargets -p "$portal" 2>&1); then
      err "Discovery failed for ${portal}"
      printf '%s\n' "$output" >&2
      continue
    fi
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      target=${line%% *}
      iqn=${line#* }
      portal_addr=${target%%,*}
      if [[ "$iqn" != *purestorage* ]]; then
        info "Skipping ${iqn} (not a Pure target)"
        continue
      fi
      iscsiadm -m node -T "$iqn" -p "$portal_addr" --op update -n node.startup -v automatic >/dev/null \
        || { err "Could not set automatic startup for ${iqn}"; continue; }
      local login_out
      if login_out=$(iscsiadm -m node -T "$iqn" -p "$portal_addr" --login 2>&1); then
        ok "Logged in to ${portal_addr} ${iqn}"
        found=$((found + 1))
      elif [[ "$login_out" == *[Aa]lready* || "$login_out" == *exists* || "$login_out" == *present* ]]; then
        ok "Session already open for ${portal_addr}"
        found=$((found + 1))
      else
        err "Login failed for ${portal_addr}"
        printf '%s\n' "$login_out" >&2
      fi
    done <<< "$output"
  done
  (( found > 0 )) || die "No Pure iSCSI targets were found."
  local hosts=0 entry
  for entry in /sys/class/iscsi_host/host*; do
    [[ -e "$entry" ]] || continue
    hosts=$((hosts + 1))
  done
  if (( hosts == 0 )); then
    warn "No iSCSI hosts are visible in /sys/class/iscsi_host yet. The plugin cannot scan until one appears."
  else
    ok "${hosts} iSCSI host(s) are visible"
  fi
  if command -v iscsiadm >/dev/null 2>&1; then
    echo
    iscsiadm -m session 2>/dev/null || true
  fi
}

check_fc() {
  section "Fibre Channel"
  local hosts=0 entry
  for entry in /sys/class/fc_host/host*; do
    [[ -e "$entry" ]] || continue
    hosts=$((hosts + 1))
  done
  if (( hosts == 0 )); then
    warn "No Fibre Channel adapters are visible in /sys/class/fc_host."
    warn "Zoning and the array host entry are outside this installer."
    return 0
  fi
  ok "${hosts} Fibre Channel adapter(s) are visible"
  info "The array host for this node must already be zoned. This installer does not log in to a fabric."
}

nvme_ready() {
  local ver
  ver=$(pve_version)
  if ! dpkg --compare-versions "$ver" ge 9.3; then
    err "NVMe/TCP needs Proxmox VE 9.3 or newer. This node is ${ver:-unknown}."
    return 1
  fi
  ensure_packages nvme-cli
  local mp=""
  if [[ -r /sys/module/nvme_core/parameters/multipath ]]; then
    mp=$(awk '{ print $1 }' /sys/module/nvme_core/parameters/multipath)
  fi
  if [[ "$mp" != Y ]]; then
    err "Native NVMe multipath is off (nvme_core.multipath=${mp:-unset})."
    info "Add nvme_core.multipath=Y to the kernel command line and reboot before using NVMe/TCP."
    if [[ -f /etc/kernel/cmdline ]]; then
      info "On this node that file is /etc/kernel/cmdline, then: proxmox-boot-tool refresh"
    else
      info "With GRUB, add it to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub, then: update-grub"
    fi
    return 1
  fi
  ok "Native NVMe multipath is on"
  if [[ -r /etc/nvme/hostnqn ]]; then
    info "Host NQN (the array host must use this value): $(cat /etc/nvme/hostnqn)"
  else
    warn "This node has no /etc/nvme/hostnqn. Create the host on the array only after this file exists."
  fi
}

normalize_address() {
  local raw="$1" part trimmed out=""
  local -a parts=()
  IFS=',' read -ra parts <<< "$raw"
  for part in "${parts[@]}"; do
    trimmed="${part#"${part%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    [[ -n "$trimmed" ]] || die "The address list has an empty entry."
    [[ "$trimmed" == *://* ]] || trimmed="https://${trimmed}"
    trimmed="${trimmed%/}"
    case "$trimmed" in
      https://*|http://*) ;;
      *) die "Address must start with http:// or https:// (${trimmed})." ;;
    esac
    out+="${out:+,}${trimmed}"
  done
  [[ -n "$out" ]] || die "Address is empty."
  printf '%s' "$out"
}

csv_count() {
  local raw="$1" part n=0
  local -a parts=()
  IFS=',' read -ra parts <<< "$raw"
  for part in "${parts[@]}"; do
    [[ -n "${part//[[:space:]]/}" ]] && n=$((n + 1))
  done
  printf '%s' "$n"
}

storage_exists() {
  local type="$1" id="$2"
  [[ -f "$STORAGE_CFG" ]] || return 1
  grep -q "^${type}: ${id}$" "$STORAGE_CFG"
}

commit_storage() {
  local id="$CFG_ID"
  local address="$CFG_ADDRESS"
  local token="$CFG_TOKEN"
  local protocol="${CFG_PROTOCOL:-iscsi}"
  local content="${CFG_CONTENT:-images}"
  unset CFG_TOKEN
  [[ "$id" =~ ^[A-Za-z][A-Za-z0-9_-]+$ ]] || die "Storage id '${id}' must start with a letter and use only letters, numbers, _ and -."
  [[ "$content" =~ ^(images|rootdir)(,(images|rootdir))?$ ]] || die "Content must be images, rootdir, or images,rootdir."
  local addresses tokens
  addresses=$(csv_count "$address")
  tokens=$(csv_count "$token")
  [[ "$addresses" == "$tokens" ]] || die "Give one API token for each address (${addresses} addresses, ${tokens} tokens)."
  if [[ -n "${CFG_VGNAME:-}" && -n "${CFG_PODNAME:-}" ]]; then
    die "Set a volume group or a pod, not both."
  fi
  if [[ -z "${CFG_VGNAME:-}" && -z "${CFG_PODNAME:-}" ]]; then
    warn "No volume group or pod. Volumes are created at the root of the array."
  fi
  if storage_exists purestorage "$id"; then
    ok "Storage '${id}' is already defined. Left it unchanged."
    return 0
  fi
  if [[ "$protocol" == nvme-tcp ]]; then
    nvme_ready || return 1
    local nvme_id="${CFG_NVME_ID:-${id}-nvme}"
    local nqn="${CFG_NVME_NQN:-}"
    local portals="${CFG_NVME_PORTALS:-}"
    [[ -n "$nqn" && -n "$portals" ]] || die "NVMe/TCP needs the subsystem NQN and the data addresses."
    if storage_exists nvmeof "$nvme_id"; then
      ok "NVMe connection '${nvme_id}' is already defined."
    else
      info "Adding NVMe connection ${nvme_id}"
      pvesm add nvmeof "$nvme_id" --content none --subsysnqn "$nqn" --portals "$portals" || return 1
      ok "Added nvmeof storage ${nvme_id}"
    fi
  fi
  local -a cmd=(pvesm add purestorage "$id" --address "$address" --token "$token" --content "$content" --protocol "$protocol")
  [[ -n "${CFG_VGNAME:-}" ]] && cmd+=(--vgname "$CFG_VGNAME")
  [[ -n "${CFG_PODNAME:-}" ]] && cmd+=(--podname "$CFG_PODNAME")
  [[ -n "${CFG_HGSUFFIX:-}" ]] && cmd+=(--hgsuffix "$CFG_HGSUFFIX")
  [[ -n "${CFG_NODES:-}" ]] && cmd+=(--nodes "$CFG_NODES")
  [[ "${CFG_CHECK_SSL:-false}" == true ]] && cmd+=(--check-ssl yes)
      info "Adding storage ${id}"
  # The token is an argument of pvesm. It is not written to the installer log.
  "${cmd[@]}" || return 1
  ok "Storage '${id}' added"
  echo
  pvesm status "$id" || true
}

wizard_tokens() {
  local address="$1" count part token joined=""
  local -a parts=()
  count=$(csv_count "$address")
  if [[ "$count" == 1 ]]; then
    prompt_secret "API token (not shown)"
    return
  fi
  info "Enter one token per address, in the same order. Tokens are not shown."
  IFS=',' read -ra parts <<< "$address"
  for part in "${parts[@]}"; do
    token=$(prompt_secret "API token for ${part}") || return 1
    joined+="${joined:+,}${token}"
  done
  printf '%s' "$joined"
}

wizard_add_storage() {
  local protocol="$1"
  section "Add storage"
  local nodes
  nodes=$(cluster_count)
  info "Do this on one node. Corosync copies the storage to the cluster."
  local default=y
  if [[ "${nodes:-1}" -gt 1 ]]; then
    default=n
    warn "This cluster has ${nodes} nodes. Add the storage once, not on every node."
  fi
  confirm "Add the Pure storage now?" "$default" || return 0
  local id address token vgname="" podname="" content hgsuffix="" check="false" place_choice
  id=$(prompt "Storage id" "pure") || return 1
  address=$(prompt "Management address (host or https URL)") || return 1
  address=$(normalize_address "$address") || return 1
  token=$(wizard_tokens "$address") || return 1
  show_choices "Back" "Where should new volumes be created?" \
    "A volume group on the array" \
    "A pod on the array" \
    "The root of the array"
  place_choice=$(menu_read 3) || return 1
  case "$place_choice" in
    0) info "Storage was not added."; return 0 ;;
    1) vgname=$(prompt "Volume group") || return 1 ;;
    2) podname=$(prompt "Pod name") || return 1 ;;
    3) warn "Volumes are created at the root of the array." ;;
  esac
  if confirm "Also allow LXC root volumes on this storage?" n; then
    content="images,rootdir"
  else
    content="images"
  fi
  if confirm "Append a suffix to the host name on the array?" n; then
    hgsuffix=$(prompt "Host suffix") || return 1
  fi
  if confirm "Verify the array TLS certificate?" n; then
    check=true
  fi
  local limit=""
  limit=$(prompt_optional "Limit to these nodes, comma-separated (empty means every node)") || return 1
  local nvme_id="" nvme_nqn="" nvme_portals=""
  if [[ "$protocol" == nvme-tcp ]]; then
    nvme_nqn=$(prompt "Subsystem NQN (nqn.2010-06.com.purestorage:flasharray....)") || return 1
    nvme_portals=$(prompt "NVMe/TCP data addresses, comma-separated") || return 1
    nvme_id=$(prompt "NVMe connection storage id" "${id}-nvme") || return 1
  fi
  echo
  printf '  %-16s %s\n' "Storage id" "$id"
  printf '  %-16s %s\n' "Address" "$address"
  printf '  %-16s %s\n' "Protocol" "$protocol"
  printf '  %-16s %s\n' "Content" "$content"
  [[ -n "$vgname" ]] && printf '  %-16s %s\n' "Volume group" "$vgname"
  [[ -n "$podname" ]] && printf '  %-16s %s\n' "Pod" "$podname"
  [[ -n "$hgsuffix" ]] && printf '  %-16s %s\n' "Host suffix" "$hgsuffix"
  [[ -n "$limit" ]] && printf '  %-16s %s\n' "Nodes" "$limit"
  [[ "$check" == true ]] && printf '  %-16s %s\n' "Verify TLS" "yes"
  printf '  %-16s %s\n' "API token" "entered ($(csv_count "$token"))"
  echo
  if ! confirm "Add this storage?" y; then
    info "Storage was not added."
    return 0
  fi
  CFG_ID=$id
  CFG_ADDRESS=$address
  CFG_TOKEN=$token
  CFG_PROTOCOL=$protocol
  CFG_CONTENT=$content
  CFG_VGNAME=$vgname
  CFG_PODNAME=$podname
  CFG_HGSUFFIX=$hgsuffix
  CFG_NODES=$limit
  CFG_CHECK_SSL=$check
  CFG_NVME_ID=$nvme_id
  CFG_NVME_NQN=$nvme_nqn
  CFG_NVME_PORTALS=$nvme_portals
  commit_storage
}

first_time_setup() {
  local previous="$IN_SETUP"
  IN_SETUP=true
  section "First-time setup"
  if [[ ! -f "$PLUGIN_FILE" ]]; then
    warn "The plugin is not installed on this node."
    if confirm "Install the latest release first?" y; then
      install_latest
    else
      IN_SETUP=$previous
      return 1
    fi
  fi
  info "Multipath and the array connection belong on every node."
  info "The storage itself is added once."
  if [[ ! -f "$MULTIPATH_FILE" ]]; then
    if confirm "Configure multipath now?" y; then
      configure_multipath
    fi
  else
    ok "Multipath settings are already installed"
  fi
  local protocol choice
  show_choices "Skip" "How does this node reach the array?" \
    "iSCSI" \
    "Fibre Channel" \
    "NVMe/TCP"
  choice=$(menu_read 3) || { IN_SETUP=$previous; return 1; }
  case "$choice" in
    0) protocol="" ;;
    1) protocol=iscsi ;;
    2) protocol=fc ;;
    3) protocol=nvme-tcp ;;
  esac
  case "$protocol" in
    iscsi)
      local portals
      portals=$(prompt "iSCSI data addresses on the array, separated by spaces or commas") || { IN_SETUP=$previous; return 1; }
      connect_iscsi "$portals"
      ;;
    fc)
      check_fc
      ;;
    nvme-tcp)
      nvme_ready
      ;;
    "")
      info "Skipped the array connection."
      ;;
  esac
  if [[ -n "$protocol" ]]; then
    wizard_add_storage "$protocol"
  fi
  IN_SETUP=$previous
  ok "First-time setup finished"
}

# Run a step in its own shell so a failure stops that step and the menu stays up.
# set -e does not apply inside a function that was itself called from if/||.
run_step() {
  (
    set -e
    "$@"
  )
}

offer_setup() {
  [[ "$NON_INTERACTIVE" == true ]] && return 0
  [[ "$IN_SETUP" == true ]] && return 0
  echo
  if confirm "Run first-time setup on this node now?" y; then
    run_step first_time_setup || true
  else
    info "First-time setup stays available from the menu."
  fi
}

check_row() {
  local label="$1" state="$2" detail="$3" color="$reset"
  case "$state" in
    OK) color=$green ;;
    WARN) color=$yellow ;;
    MISSING) color=$red ;;
  esac
  printf '  %-24s %b%-8s%b %s\n' "$label" "$color" "$state" "$reset" "$detail"
}

check_node() {
  section "This node"
  local ver
  if [[ -f "$PLUGIN_FILE" ]]; then
    check_row "Plugin file" OK "$PLUGIN_FILE"
  else
    check_row "Plugin file" MISSING "$PLUGIN_FILE"
  fi
  if ver=$(package_version); then
    check_row "Package" OK "$ver"
  elif [[ -f "$PLUGIN_FILE" ]]; then
    check_row "Package" WARN "installed from source, not as a package"
  else
    check_row "Package" MISSING "$PACKAGE is not installed"
  fi
  local rule missing_rules=0
  for rule in 59-pure-storage-kpartx.rules 68-pure-storage.rules; do
    if [[ ! -f "/usr/lib/udev/rules.d/$rule" ]]; then
      missing_rules=$((missing_rules + 1))
    fi
  done
  if (( missing_rules == 0 )); then
    check_row "udev rules" OK "kpartx skip and LVM filter"
  else
    check_row "udev rules" MISSING "${missing_rules} rule file(s) missing"
  fi
  if systemctl is-active --quiet multipathd; then
    check_row "multipathd" OK "running"
  else
    check_row "multipathd" WARN "not running"
  fi
  if [[ -f "$MULTIPATH_FILE" ]]; then
    check_row "Multipath settings" OK "$MULTIPATH_FILE"
  else
    check_row "Multipath settings" MISSING "not written yet"
  fi
  local iscsi=0 fc=0 entry
  for entry in /sys/class/iscsi_host/host*; do
    [[ -e "$entry" ]] && iscsi=$((iscsi + 1))
  done
  for entry in /sys/class/fc_host/host*; do
    [[ -e "$entry" ]] && fc=$((fc + 1))
  done
  if (( iscsi > 0 )); then
    check_row "iSCSI hosts" OK "$iscsi"
  else
    check_row "iSCSI hosts" WARN "none yet"
  fi
  if (( fc > 0 )); then
    check_row "Fibre Channel" OK "$fc adapter(s)"
  else
    check_row "Fibre Channel" WARN "no adapters"
  fi
  local mp="off"
  if [[ -r /sys/module/nvme_core/parameters/multipath ]]; then
    mp=$(awk '{ print $1 }' /sys/module/nvme_core/parameters/multipath)
  fi
  if [[ "$mp" == Y ]]; then
    check_row "NVMe multipath" OK "nvme_core.multipath=Y"
  else
    check_row "NVMe multipath" WARN "off (needed only for NVMe/TCP)"
  fi
  echo
  if command -v pvesm >/dev/null 2>&1; then
    pvesm status || true
  fi
}

cluster_label() {
  local count
  count=$(cluster_count)
  if [[ "${count:-1}" -gt 1 ]]; then
    printf '%s nodes. Install the plugin on each. Add storage once.' "$count"
  else
    printf '%s' "single node"
  fi
}

next_step() {
  if [[ ! -f "$PLUGIN_FILE" ]]; then
    printf '%s' "install the plugin (1, 2, or 3)"
  elif [[ ! -f "$MULTIPATH_FILE" ]]; then
    printf '%s' "configure multipath (4)"
  else
    printf '%s' "first-time setup, if this node is not connected yet (5)"
  fi
}

draw_banner() {
  local latest_line plugin_line
  load_latest_tag
  if [[ -t 1 ]]; then
    printf '\033[H\033[2J' >&2
  fi
  plugin_line=$(describe_plugin)
  if [[ -n "$LATEST_TAG" ]]; then
    latest_line=$LATEST_TAG
  else
    latest_line="unavailable (no route to GitHub, or the API limit)"
  fi
  {
    printf '\n%b%s%b\n' "$bold" "Pure Storage for Proxmox VE" "$reset"
    printf '%s\n\n' "Install, upgrade, multipath, and first-time setup"
    printf '  %-16s %s\n' "Node" "$(node_name)"
    printf '  %-16s %s\n' "Proxmox VE" "$(pve_version)"
    printf '  %-16s %s\n' "Plugin" "$plugin_line"
    printf '  %-16s %s\n' "Latest release" "$latest_line"
    printf '  %-16s %s\n' "Cluster" "$(cluster_label)"
    printf '  %-16s %s\n' "Next" "$(next_step)"
    printf '  %-16s %s\n' "Log" "$LOG_FILE"
  } >&2
}

main_menu() {
  while true; do
    draw_banner
    show_choices "Exit" "What do you want to do?" \
      "Install or upgrade from the latest release" \
      "Install or upgrade a specific release" \
      "Install or upgrade from source" \
      "Configure multipath" \
      "First-time setup" \
      "Check this node"
    local choice
    choice=$(menu_read 6) || return 0
    case "$choice" in
      0)
        info "Done"
        return 0
        ;;
      1) run_step install_latest || true ;;
      2) run_step pick_release || true ;;
      3) run_step install_from_source || true ;;
      4) run_step configure_multipath || true ;;
      5) run_step first_time_setup || true ;;
      6) run_step check_node || true ;;
    esac
    pause
  done
}

cli_storage() {
  [[ -n "$STORAGE_ID" ]] || return 0
  [[ -n "$ADDRESS" ]] || die "--address is required with --storage-id."
  [[ -n "$TOKEN_FILE" && -r "$TOKEN_FILE" ]] || die "--token-file must be a readable file. The token is not taken from the command line."
  local token protocol
  token=$(tr -d '\r\n' <"$TOKEN_FILE")
  [[ -n "$token" ]] || die "The token file is empty."
  protocol=${PROTOCOL:-iscsi}
  CFG_ID=$STORAGE_ID
  CFG_ADDRESS=$(normalize_address "$ADDRESS")
  CFG_TOKEN=$token
  CFG_PROTOCOL=$protocol
  CFG_CONTENT=${CONTENT:-images}
  CFG_VGNAME=$VGNAME
  CFG_PODNAME=$PODNAME
  CFG_HGSUFFIX=$HGSUFFIX
  CFG_NODES=$NODES
  CFG_CHECK_SSL=$CHECK_SSL
  CFG_NVME_ID=$NVME_ID
  CFG_NVME_NQN=$NVME_NQN
  CFG_NVME_PORTALS=$NVME_PORTALS
  commit_storage
}

run_cli() {
  local did=false protocol
  if [[ "$DO_LATEST" == true ]]; then
    install_latest
    did=true
  elif [[ -n "$RELEASE" ]]; then
    install_release_tag "v${RELEASE#v}"
    did=true
  elif [[ "$DO_SOURCE" == true ]]; then
    install_from_source
    did=true
  fi
  if [[ "$DO_MULTIPATH" == true ]]; then
    configure_multipath
    did=true
  fi
  protocol=${PROTOCOL:-}
  if [[ -z "$protocol" && -n "$ISCSI_PORTALS" ]]; then
    protocol=iscsi
  fi
  if [[ -n "$protocol" || -n "$ISCSI_PORTALS" || -n "$STORAGE_ID" ]]; then
    case "${protocol:-iscsi}" in
      iscsi)
        if [[ -n "$ISCSI_PORTALS" ]]; then
          connect_iscsi "$ISCSI_PORTALS"
        fi
        ;;
      fc)
        check_fc
        ;;
      nvme-tcp)
        nvme_ready
        ;;
    esac
    cli_storage
    did=true
  fi
  if [[ "$DO_CHECK" == true ]]; then
    check_node
    did=true
  fi
  [[ "$did" == true ]] || die "Nothing to do. Run without arguments for the menu, or see --help."
  ok "Finished"
}

main() {
  parse_args "$@"
  check_root
  init_log
  check_pve
  if [[ ! -t 0 && -r /dev/tty && "$NON_INTERACTIVE" != true ]]; then
    exec < /dev/tty
  fi
  local action=false
  [[ "$DO_LATEST" == true || "$DO_SOURCE" == true || "$DO_MULTIPATH" == true || "$DO_CHECK" == true ]] && action=true
  [[ -n "$RELEASE" || -n "$ISCSI_PORTALS" || -n "$STORAGE_ID" || -n "$PROTOCOL" ]] && action=true
  if [[ "$action" == true ]]; then
    run_cli
  elif [[ "$NON_INTERACTIVE" == true ]]; then
    die "Non-interactive mode needs an action. See --help."
  else
    main_menu
  fi
}

main "$@"
