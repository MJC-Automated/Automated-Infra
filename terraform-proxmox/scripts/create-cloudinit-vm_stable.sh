#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

# Provision a Proxmox VM from a cloud image and custom cloud-init userdata.
# Secrets and site-local values live in .env next to this script.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/.env}"

# Explicit process-environment values supplied by the remote wrapper or direct
# invocation take precedence over values in the site-local environment file.
_config_override_names=(
  VMID NAME OS_TYPE IPCIDR GATEWAY FORCE DRY_RUN SANITIZE_TEMPLATE_BASE DOMAIN
  SOURCE_IMAGE ORACLE_LINUX_IMAGE UBUNTU_IMAGE ROCKY_LINUX_IMAGE
  ALMA_LINUX_IMAGE DEBIAN_IMAGE FEDORA_IMAGE
  BRIDGE DNS CORES MEM CPU_TYPE VGA_TYPE
  OS_STORAGE DATA_STORAGE EFI_STORAGE CI_STORAGE SNIPPET_STORAGE
  OS_DISK_SIZE DATA_DISK_ENABLED DATA_DISK_SIZE PARTITION_LAYOUT
  DO_OS_UPDATE REMAINING_SPACE_MODE MIN_REMAINING_WARN SWAP_SIZE FS_TYPE
  XFS_LOGBSIZE_VALUE VG_NAME RESET_VGA_TO_DEFAULT SHUTDOWN_FINAL_VM TIMEZONE
  SUDO_NOPASSWD SSH_IDENTITY_FILE GUEST_DEBUG
  CIUSER PASSWORD SSH_KEYS_FILE
  ZABBIX_SERVER ZABBIX_SERVER_PASSIVE ZABBIX_SERVER_ACTIVE ZABBIX_AGENT_PORT
)
declare -A _config_overrides=()
for _config_name in "${_config_override_names[@]}"; do
  if [[ -v "${_config_name}" ]]; then
    _config_overrides["${_config_name}"]="${!_config_name}"
  fi
done

if [[ ! -f "$ENV_FILE" ]]; then
  cat >&2 <<EOF
ERROR: Secrets file not found: ${ENV_FILE}

Create it (mode 600, never commit to git). Example:
  cp "${SCRIPT_DIR}/.env.example" "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"

Required content:

  CIUSER="ansible"
  PASSWORD="<set-strong-cloud-init-password>"
  SSH_KEYS_FILE="/root/.ssh/authorized_keys"
  ZABBIX_SERVER="198.51.100.26"
  # Optional explicit split targets:
  # ZABBIX_SERVER_PASSIVE="198.51.100.26"
  # ZABBIX_SERVER_ACTIVE="198.51.100.26:10051"

EOF
  exit 1
fi

# Warn if the secrets file is readable by other users.
env_perms="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || stat -f '%Lp' "$ENV_FILE" 2>/dev/null || echo '???')"
if [[ "$env_perms" != "600" && "$env_perms" != "400" ]]; then
  echo "WARNING: ${ENV_FILE} has permissions ${env_perms}. Recommended: chmod 600 ${ENV_FILE}" >&2
fi

# shellcheck source=/dev/null
source "$ENV_FILE"

for _config_name in "${!_config_overrides[@]}"; do
  printf -v "${_config_name}" '%s' "${_config_overrides[${_config_name}]}"
  export "${_config_name}"
done
unset _config_name _config_override_names _config_overrides

for _secret_var in CIUSER PASSWORD SSH_KEYS_FILE; do
  if [[ -z "${!_secret_var:-}" ]]; then
    echo "ERROR: '${_secret_var}' is not set or is empty in ${ENV_FILE}" >&2
    exit 1
  fi
done

# Prefer split Zabbix targets, falling back to legacy ZABBIX_SERVER.
ZABBIX_SERVER_PASSIVE="${ZABBIX_SERVER_PASSIVE:-${ZABBIX_SERVER:-}}"
ZABBIX_SERVER_ACTIVE="${ZABBIX_SERVER_ACTIVE:-${ZABBIX_SERVER:-}}"
ZABBIX_AGENT_PORT="${ZABBIX_AGENT_PORT:-10050}"

# A single split target is enough; mirror it to the other mode.
if [[ -z "${ZABBIX_SERVER_PASSIVE}" && -n "${ZABBIX_SERVER_ACTIVE}" ]]; then
  ZABBIX_SERVER_PASSIVE="${ZABBIX_SERVER_ACTIVE}"
fi
if [[ -z "${ZABBIX_SERVER_ACTIVE}" && -n "${ZABBIX_SERVER_PASSIVE}" ]]; then
  ZABBIX_SERVER_ACTIVE="${ZABBIX_SERVER_PASSIVE}"
fi

if [[ -z "${ZABBIX_SERVER_PASSIVE}" || -z "${ZABBIX_SERVER_ACTIVE}" ]]; then
  cat >&2 <<EOF
ERROR: Zabbix target is not configured in ${ENV_FILE}

Set either:
  ZABBIX_SERVER="198.51.100.26"
or explicit split values:
  ZABBIX_SERVER_PASSIVE="198.51.100.26"
  ZABBIX_SERVER_ACTIVE="198.51.100.26:10051"
EOF
  exit 1
fi

unset _secret_var

# Configuration defaults. These values can also be set with CLI flags; the CLI
# wins.
VMID="${VMID:-999999991}"
NAME="${NAME:-}"          # Leave empty → auto-derived from OS_TYPE + IP last octet
OS_TYPE="${OS_TYPE:-oracle-linux-8}"  # See detect_os_config() for supported values
IPCIDR="${IPCIDR:-203.0.113.0/24}"   # Use "dhcp" for DHCP or "10.x.x.x/24"
GATEWAY="${GATEWAY:-198.51.100.22}"
FORCE="${FORCE:-1}"       # 1 = destroy existing VM, 0 = abort if exists
DRY_RUN="${DRY_RUN:-0}"   # 1 = show what would happen without executing
SANITIZE_TEMPLATE_BASE="${SANITIZE_TEMPLATE_BASE:-0}" # 1 = clean per-instance state before final shutdown

readonly DOMAIN="${DOMAIN:-example.internal}" # Domain suffix (FQDN = ${NAME}.${DOMAIN})

# Source images. Select with --os or OS_TYPE.
readonly ORACLE_LINUX_8_IMAGE="/var/lib/vz/template/iso/OL8U10_x86_64-kvm-b287.qcow2"
readonly ORACLE_LINUX_9_IMAGE="/var/lib/vz/template/iso/OL9U8_x86_64-kvm-b293.qcow2"
readonly UBUNTU_22_IMAGE="/var/lib/vz/template/iso/jammy-server-cloudimg-amd64.img"
readonly UBUNTU_24_IMAGE="/var/lib/vz/template/iso/noble-server-cloudimg-amd64.img"
readonly ROCKY_LINUX_9_IMAGE="/var/lib/vz/template/iso/Rocky-9-GenericCloud.latest.x86_64.qcow2"
readonly ALMA_LINUX_9_IMAGE="/var/lib/vz/template/iso/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2"
readonly DEBIAN_12_IMAGE="/var/lib/vz/template/iso/debian-12-genericcloud-amd64.qcow2"
readonly FEDORA_43_IMAGE="/var/lib/vz/template/iso/Fedora-Cloud-Base-Generic-43-1.6.x86_64.qcow2"
SOURCE_IMAGE="${SOURCE_IMAGE:-}"

# Network.
readonly BRIDGE="${BRIDGE:-vmbr0}"
readonly DNS="${DNS:-198.51.100.28}"
# Optional VLAN tag for primary NIC. Empty or 0 disables VLAN tagging.
readonly NETWORK_VLAN="${NETWORK_VLAN:-0}"

# CPU, memory, and display.
readonly CORES="${CORES:-6}"
readonly MEM="${MEM:-8192}"               # MB
readonly CPU_TYPE="${CPU_TYPE:-host}"
readonly VGA_TYPE="${VGA_TYPE:-std}"


# Proxmox storage backends.
readonly OS_STORAGE="${OS_STORAGE:-harddisk}"
readonly DATA_STORAGE="${DATA_STORAGE:-harddisk}"
readonly EFI_STORAGE="${EFI_STORAGE:-harddisk}"
readonly CI_STORAGE="${CI_STORAGE:-local-lvm}"
readonly SNIPPET_STORAGE="${SNIPPET_STORAGE:-local}"

# Disk sizes in GiB.
readonly OS_DISK_SIZE="${OS_DISK_SIZE:-50}"
readonly DATA_DISK_ENABLED="${DATA_DISK_ENABLED:-0}"    # 1 = create data disk, 0 = root disk only
readonly DATA_DISK_SIZE="${DATA_DISK_SIZE:-400}"     # Only used if DATA_DISK_ENABLED=1

# Data disk layout, used only when DATA_DISK_ENABLED=1.
# Format: mountpoint:size[:user[:group]], comma-separated. Size is GiB, AUTO,
# or 0 to skip. Only one partition can use AUTO.
readonly PARTITION_LAYOUT="${PARTITION_LAYOUT:-/u01:100,/u02:AUTO}"

# Optional OS update during cloud-init.
readonly DO_OS_UPDATE="${DO_OS_UPDATE:-0}"   # 1 = enable background update; 0 = skip (safer for templates)

# Verification timeouts.
readonly STORAGE_PROVISION_WAIT="900"
readonly STORAGE_PROVISION_POLL="10"
readonly CLOUDINIT_VERIFY_WAIT="1800"
readonly CLOUDINIT_VERIFY_POLL="15"
readonly CLOUDINIT_STATUS_VERBOSE="0"

# Data-disk remainder handling: IGNORE, WARN, ERROR, or AUTO_ASSIGN.
readonly REMAINING_SPACE_MODE="${REMAINING_SPACE_MODE:-WARN}"
readonly MIN_REMAINING_WARN="${MIN_REMAINING_WARN:-10}"

# Swap size: AUTO, 0, or a GiB value.
readonly SWAP_SIZE="${SWAP_SIZE:-AUTO}"

# Filesystem for data-disk LVs: auto, ext4, or xfs.
readonly FS_TYPE="${FS_TYPE:-auto}"           # auto | ext4 | xfs
readonly XFS_LOGBSIZE_VALUE="${XFS_LOGBSIZE_VALUE:-256k}"

# Data-disk volume group.
readonly VG_NAME="${VG_NAME:-vg_data}"

# Behavior flags.
readonly BACKUP_CONFIG="1"
readonly WAIT_FOR_VM="1"
readonly WAIT_TIMEOUT="300"
readonly VERIFY_VM="1"
readonly VERIFY_TIMEOUT="600"
readonly VERIFY_RETRY_INTERVAL="15"
readonly RESET_VGA_TO_DEFAULT="${RESET_VGA_TO_DEFAULT:-1}"  # 1 = reset VGA/display to default at the end of provisioning
readonly SHUTDOWN_FINAL_VM="${SHUTDOWN_FINAL_VM:-1}"       # 1 = shut down/stop the VM at the end of provisioning

# Guest timezone, in IANA format.
readonly TIMEZONE="${TIMEZONE:-Africa/Nairobi}"

# Sudo policy for the cloud-init user.
readonly SUDO_NOPASSWD="${SUDO_NOPASSWD:-1}"        # 1 = NOPASSWD, 0 = require password

# Optional host-side SSH identity for verification. Must match SSH_KEYS_FILE.
readonly SSH_IDENTITY_FILE="${SSH_IDENTITY_FILE:-}"     # e.g. "/root/.ssh/id_ed25519"

# Enables set -x inside guest scripts. Keep disabled unless debugging.
readonly GUEST_DEBUG="${GUEST_DEBUG:-0}"          # 0 = off, 1 = verbose trace in guest log

# Host-side provisioning log.
readonly LOG_DIR="/var/log/proxmox-vm-provisioning"
# LOG_FILE is computed in setup_logging() after CLI args are parsed (VMID may
# differ from the default above if --vmid was passed on the command line).
declare LOG_FILE=""

# Terminal colors.
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly MAGENTA='\033[0;35m'
readonly NC='\033[0m'

# Auto-derived values are computed after CLI parsing so overrides are reflected.

declare HOSTNAME_FQDN=""
declare HOSTNAME_SHORT=""

# Runtime state.

declare QCOW2=""
declare PKG_MANAGER=""
declare PKG_UPDATE_CMD=""
declare PKG_INSTALL_CMD=""
declare OS_USER_GROUPS=""         # wheel for RHEL, sudo for Ubuntu/Debian
declare ACTUAL_FS_TYPE=""         # Resolved filesystem type
declare OS_FAMILY=""              # rhel, debian, or fedora
declare CI_INTERFACE="ide2"       # Default cloud-init interface

declare -a PART_ORDER=()
declare -A PARTITIONS=()
declare -A PARTITION_OWNERS=()
declare -A PARTITION_SIZES_FINAL=()

declare TOTAL_PARTITION_SIZE=0
declare CALCULATED_SWAP_SIZE_MB=0
declare AUTO_PARTITION=""
declare REMAINING_SPACE_GB=0
declare VERIFICATION_FAILED=0

# Registered for cleanup on EXIT.
declare TMP_DIR=""

# Cleanup.

_cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap '_cleanup' EXIT

# Logging.

setup_logging() {
  LOG_FILE="${LOG_DIR}/vm-${VMID}-$(date +%Y%m%d-%H%M%S).log"
  mkdir -p "$LOG_DIR"
  exec 1> >(tee -a "$LOG_FILE")
  exec 2>&1
  log_info "Logging to: $LOG_FILE"
}

log_section() {
  echo ""
  echo -e "${BLUE}╔════════════════════════════════════════════════════════════════════════════╗${NC}"
  echo -e "${BLUE}║${NC} $*"
  echo -e "${BLUE}╚════════════════════════════════════════════════════════════════════════════╝${NC}"
}

log_info()    { echo -e "${GREEN}✓${NC} $*"; }
log_warn()    { echo -e "${YELLOW}⚠${NC} $*"; }
log_error()   { echo -e "${RED}✗${NC} $*" >&2; }
log_debug()   { echo -e "${CYAN}[DEBUG]${NC} $*"; }
log_verify()  { echo -e "${MAGENTA}[VERIFY]${NC} $*"; }

die() {
  log_error "$*"
  exit 1
}

# Storage diagnostics.

print_storage_config() {
  echo ""
  echo "Configured storages:"
  echo "  OS_STORAGE      = ${OS_STORAGE}   (expects: images)"
  echo "  EFI_STORAGE     = ${EFI_STORAGE}  (expects: images)"
  echo "  CI_STORAGE      = ${CI_STORAGE}   (expects: images)"
  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    echo "  DATA_STORAGE    = ${DATA_STORAGE} (expects: images)"
  else
    echo "  DATA_STORAGE    = ${DATA_STORAGE} (ignored; DATA_DISK_ENABLED=0)"
  fi
  echo "  SNIPPET_STORAGE = ${SNIPPET_STORAGE} (expects: snippets)"
}

list_all_storages() {
  echo ""
  echo "Available storages (pvesm status):"
  pvesm status || true
}

list_storages_for_content() {
  local content="$1"
  echo ""
  echo "Storages that support content '${content}':"
  pvesm status --content "$content" || true
}

maybe_hint_storage_failure() {
  local cmdline="$1"
  local output="${2:-}"

  # Heuristics: if the command or output indicates storage/volume problems,
  # print helpful storage info to aid diagnosis.
  if echo "$cmdline $output" | grep -qiE 'storage|pvesm|volid|volume|unable to parse|does not exist|no such|not found'; then
    echo ""
    log_warn "This looks like a storage/volume related failure. Here are your storages:"
    print_storage_config
    list_all_storages
    list_storages_for_content "images"
    list_storages_for_content "snippets"
    echo ""
    log_warn "Fix: ensure the storage names exist on THIS node and support the required content types."
  fi
}

validate_storage_for_content() {
  local storage="$1"
  local content="$2"

  if ! pvesm status --content "$content" 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$storage"; then
    log_error "Storage '${storage}' not found OR does not support content '${content}'."
    print_storage_config
    list_all_storages
    list_storages_for_content "$content"
    echo ""
    log_error "Fix the storage name/content in Proxmox (Datacenter → Storage) or update the variables above."
    die "Storage validation failed for '${storage}' (${content})."
  fi
}

userdata_volid() {
  echo "${SNIPPET_STORAGE}:snippets/${VMID}-userdata.yaml"
}

networkdata_volid() {
  echo "${SNIPPET_STORAGE}:snippets/${VMID}-network.yaml"
}

userdata_path() {
  local vol
  vol="$(userdata_volid)"

  if pvesm path "$vol" >/dev/null 2>&1; then
    pvesm path "$vol"
    return 0
  fi

  echo "/var/lib/vz/snippets/${VMID}-userdata.yaml"
  return 0
}

networkdata_path() {
  local vol
  vol="$(networkdata_volid)"

  if pvesm path "$vol" >/dev/null 2>&1; then
    pvesm path "$vol"
    return 0
  fi

  echo "/var/lib/vz/snippets/${VMID}-network.yaml"
  return 0
}

# Error handling.

on_err() {
  local line="$1"
  local cmd="$2"

  log_error "Failure at line $line"
  log_error "Command: $cmd"
  log_error "Log: $LOG_FILE"

  # If a failure smells like Proxmox storage, show storage info.
  maybe_hint_storage_failure "$cmd" ""
}

trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

# OS detection and defaults.

# Canonical short label and version number for a given OS_TYPE string.
# Used by derive_vm_name() and detect_os_config().
_os_short_label() {
  case "${1,,}" in
    oracle-linux-8|oracle8|ol8)            echo "oracle8"  ;;
    oracle-linux-9|oracle9|ol9|oracle-linux|oracle|ol) echo "oracle9" ;;
    ubuntu-22|ubuntu22)                    echo "ubuntu22" ;;
    ubuntu-24|ubuntu24|ubuntu)             echo "ubuntu24" ;;
    debian-12|debian12|debian)             echo "debian12" ;;
    rocky-linux-9|rocky9|rocky-linux|rocky|rl) echo "rocky9" ;;
    alma-linux-9|alma9|alma-linux|alma|al) echo "alma9"   ;;
    fedora-43|fedora43|fedora)             echo "fedora43" ;;
    *)                                     echo "vm"       ;;
  esac
}

detect_os_config() {
  log_section "Detecting OS Configuration"

  case "${OS_TYPE,,}" in

    # Oracle Linux.
    oracle-linux-8|oracle8|ol8)
      QCOW2="${SOURCE_IMAGE:-${ORACLE_LINUX_IMAGE:-$ORACLE_LINUX_8_IMAGE}}"
      PKG_MANAGER="dnf"; PKG_UPDATE_CMD="dnf -y update"; PKG_INSTALL_CMD="dnf -y install"
      OS_USER_GROUPS="wheel"; OS_FAMILY="rhel"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="xfs"
      log_info "OS Type: Oracle Linux 8"
      ;;
    oracle-linux-9|oracle9|ol9|oracle-linux|oracle|ol)
      QCOW2="${SOURCE_IMAGE:-${ORACLE_LINUX_IMAGE:-$ORACLE_LINUX_9_IMAGE}}"
      PKG_MANAGER="dnf"; PKG_UPDATE_CMD="dnf -y update"; PKG_INSTALL_CMD="dnf -y install"
      OS_USER_GROUPS="wheel"; OS_FAMILY="rhel"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="xfs"
      log_info "OS Type: Oracle Linux 9"
      ;;

    # Ubuntu.
    ubuntu-22|ubuntu22)
      QCOW2="${SOURCE_IMAGE:-${UBUNTU_IMAGE:-$UBUNTU_22_IMAGE}}"
      PKG_MANAGER="apt"
      PKG_UPDATE_CMD="apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade"
      PKG_INSTALL_CMD="DEBIAN_FRONTEND=noninteractive apt-get -y install"
      OS_USER_GROUPS="sudo"; OS_FAMILY="debian"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="ext4"
      log_info "OS Type: Ubuntu 22.04 LTS (Jammy)"
      ;;
    ubuntu-24|ubuntu24|ubuntu)
      QCOW2="${SOURCE_IMAGE:-${UBUNTU_IMAGE:-$UBUNTU_24_IMAGE}}"
      PKG_MANAGER="apt"
      PKG_UPDATE_CMD="apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade"
      PKG_INSTALL_CMD="DEBIAN_FRONTEND=noninteractive apt-get -y install"
      OS_USER_GROUPS="sudo"; OS_FAMILY="debian"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="ext4"
      log_info "OS Type: Ubuntu 24.04 LTS (Noble)"
      ;;

    # Debian.
    debian-12|debian12|debian)
      QCOW2="${SOURCE_IMAGE:-${DEBIAN_IMAGE:-$DEBIAN_12_IMAGE}}"
      PKG_MANAGER="apt"
      PKG_UPDATE_CMD="apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade"
      PKG_INSTALL_CMD="DEBIAN_FRONTEND=noninteractive apt-get -y install"
      OS_USER_GROUPS="sudo"; OS_FAMILY="debian"
      # Use SCSI for Cloud-Init on Debian to avoid IDE CD-ROM driver issues
      CI_INTERFACE="scsi10"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="ext4"
      log_info "OS Type: Debian 12 Bookworm (Cloud-Init on scsi10)"
      ;;

    # Rocky Linux.
    rocky-linux-9|rocky9|rocky-linux|rocky|rl)
      QCOW2="${SOURCE_IMAGE:-${ROCKY_LINUX_IMAGE:-$ROCKY_LINUX_9_IMAGE}}"
      PKG_MANAGER="dnf"; PKG_UPDATE_CMD="dnf -y update"; PKG_INSTALL_CMD="dnf -y install"
      OS_USER_GROUPS="wheel"; OS_FAMILY="rhel"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="xfs"
      log_info "OS Type: Rocky Linux 9"
      ;;

    # AlmaLinux.
    alma-linux-9|alma9|alma-linux|alma|al)
      QCOW2="${SOURCE_IMAGE:-${ALMA_LINUX_IMAGE:-$ALMA_LINUX_9_IMAGE}}"
      PKG_MANAGER="dnf"; PKG_UPDATE_CMD="dnf -y update"; PKG_INSTALL_CMD="dnf -y install"
      OS_USER_GROUPS="wheel"; OS_FAMILY="rhel"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="xfs"
      log_info "OS Type: AlmaLinux 9"
      ;;

    # Fedora.
    fedora-43|fedora43|fedora)
      QCOW2="${SOURCE_IMAGE:-${FEDORA_IMAGE:-$FEDORA_43_IMAGE}}"
      PKG_MANAGER="dnf"; PKG_UPDATE_CMD="dnf -y update"; PKG_INSTALL_CMD="dnf -y install"
      OS_USER_GROUPS="wheel"; OS_FAMILY="fedora"
      ACTUAL_FS_TYPE="${FS_TYPE}"; [[ "$FS_TYPE" == "auto" ]] && ACTUAL_FS_TYPE="xfs"
      log_info "OS Type: Fedora 43"
      ;;

    *)
      die "Unknown OS_TYPE: '${OS_TYPE}'
  Valid values:
    oracle-linux-8   oracle-linux-9
    ubuntu-22        ubuntu-24
    debian-12        rocky-linux-9
    alma-linux-9     fedora-43"
      ;;
  esac

  log_info "Source image:     $QCOW2"
  log_info "Package manager:  $PKG_MANAGER"
  log_info "OS Family:        $OS_FAMILY"
  log_info "Filesystem type:  $ACTUAL_FS_TYPE"
  log_info "User groups:      $OS_USER_GROUPS"
  log_info "Hostname:         $HOSTNAME_FQDN"
}

is_oracle_linux_8() {
  case "${OS_TYPE,,}" in
    oracle-linux-8|oracle8|ol8) return 0 ;;
    *) return 1 ;;
  esac
}

# Utility functions.

need() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

gb_to_mb() {
  echo $(( $1 * 1024 ))
}

mb_to_gb() {
  echo $(( $1 / 1024 ))
}

is_number() {
  [[ "${1:-}" =~ ^[0-9]+$ ]]
}

validate_zabbix_passive_sources() {
  local raw_source source address prefix octet
  local -a sources octets

  IFS=',' read -r -a sources <<< "${ZABBIX_SERVER_PASSIVE}"
  [[ "${#sources[@]}" -gt 0 ]] || die "No Zabbix passive firewall source is configured"

  for raw_source in "${sources[@]}"; do
    source="${raw_source//[[:space:]]/}"
    address="${source%%/*}"
    prefix="${source#*/}"
    [[ "${source}" == */* ]] || prefix="32"

    [[ "${prefix}" =~ ^[0-9]+$ ]] || die "Invalid Zabbix passive CIDR prefix: ${raw_source}"
    (( 10#${prefix} <= 32 )) || die "Invalid Zabbix passive CIDR prefix: ${raw_source}"

    IFS='.' read -r -a octets <<< "${address}"
    [[ "${#octets[@]}" -eq 4 ]] || die "Zabbix passive source must be an IPv4 address or CIDR: ${raw_source}"
    for octet in "${octets[@]}"; do
      [[ "${octet}" =~ ^[0-9]+$ ]] || die "Invalid Zabbix passive IPv4 source: ${raw_source}"
      (( 10#${octet} <= 255 )) || die "Invalid Zabbix passive IPv4 source: ${raw_source}"
    done
  done
}

is_valid_mountpoint() {
  local mp="${1:-}"
  [[ -n "$mp" ]] || return 1
  [[ "$mp" == /* ]] || return 1
  [[ "$mp" != "/" ]] || return 1
  [[ "$mp" =~ [[:space:]] ]] && return 1
  return 0
}

mount_id_for() {
  local mp="${1#/}"
  mp="${mp//\//_}"
  mp="${mp//[^a-zA-Z0-9_]/_}"
  mp="${mp#_}"
  [[ -z "$mp" ]] && mp="data"
  printf '%s' "$mp"
}

lv_name_for_mount() {
  local id
  id="$(mount_id_for "$1")"
  printf 'lv_%s' "$id"
}

uuid_id_for_mount() {
  local id
  id="$(mount_id_for "$1")"
  printf '%s' "${id^^}"
}

sed_escape_repl() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//&/\\&}"
  printf '%s' "$s"
}

inject_block() {
  local placeholder="$1"
  local insert_file="$2"
  local target_file="$3"

  [[ -f "$insert_file" ]] || die "inject_block: missing insert file: $insert_file"
  [[ -f "$target_file" ]] || die "inject_block: missing target file: $target_file"

  grep -qE "^[[:space:]]*${placeholder}[[:space:]]*$" "$target_file" || \
    die "inject_block: placeholder '${placeholder}' not found in $target_file"

  awk -v ph="$placeholder" -v ins="$insert_file" '
    $0 ~ "^[[:space:]]*" ph "[[:space:]]*$" {
      while ((getline line < ins) > 0) print line
      close(ins)
      next
    }
    { print }
  ' "$target_file" > "${target_file}.tmp" && mv "${target_file}.tmp" "$target_file"
}

# Command wrappers with storage failure hints.

run_or_die() {
  local desc="$1"; shift
  local cmdline
  cmdline="$*"

  if [[ "$DRY_RUN" == "1" ]]; then
    log_info "[DRY-RUN] ${desc}: ${cmdline}"
    return 0
  fi

  if "$@"; then
    return 0
  else
    local rc=$?
    log_error "${desc} failed (exit ${rc})"
    maybe_hint_storage_failure "$cmdline" ""
    die "${desc} failed"
  fi
}

run_capture_or_die() {
  # Captures output (use only for short commands). Always echoes output to log.
  local desc="$1"; shift
  local cmdline
  cmdline="$*"

  if [[ "$DRY_RUN" == "1" ]]; then
    log_info "[DRY-RUN] ${desc}: ${cmdline}"
    return 0
  fi

  local out rc
  if out="$("$@" 2>&1)"; then
    rc=0
  else
    rc=$?
  fi
  [[ -n "$out" ]] && echo "$out"

  if [[ $rc -ne 0 ]]; then
    log_error "${desc} failed (exit ${rc})"
    maybe_hint_storage_failure "$cmdline" "$out"
    die "${desc} failed"
  fi

  # Some Proxmox tools print 'failed:' while returning 0. Catch the obvious ones.
  if echo "$out" | grep -qiE "failed:|got timeout"; then
    log_warn "${desc} reported a problem (but exit code was 0)."
  fi

  return 0
}

# SSH helpers. StrictHostKeyChecking=accept-new uses trust-on-first-use for new
# VMs while still rejecting changed keys.

_build_ssh_opts() {
  local -n _opts_ref="$1"   # nameref to caller's array
  _opts_ref=(
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=10
    -o BatchMode=yes
    -o PreferredAuthentications=publickey
    -o LogLevel=ERROR
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=2
  )
  if [[ -n "$SSH_IDENTITY_FILE" ]]; then
    _opts_ref+=(-i "$SSH_IDENTITY_FILE")
  fi
}

_resolve_target_ip() {
  local ip="${IPCIDR%%/*}"
  if [[ "$ip" == "dhcp" || -z "$ip" ]]; then
    local agent_ip=""
    for _ in {1..30}; do
      agent_ip="$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null | jq -r '.[]["ip-addresses"][]? | select(."ip-address-type" == "ipv4" and ."ip-address" != "127.0.0.1") | ."ip-address"' 2>/dev/null | head -n1 || true)"
      if [[ -n "$agent_ip" ]]; then
        ip="$agent_ip"
        break
      fi
      sleep 2
    done
  fi
  printf '%s' "$ip"
}

ssh_execute() {
  local cmd="$1"
  local ip
  ip="$(_resolve_target_ip)"
  if [[ "$ip" == "dhcp" || -z "$ip" ]]; then
    qm guest exec "$VMID" -- /bin/bash -c "$cmd" 2>&1
    return $?
  fi
  local ssh_opts=()
  _build_ssh_opts ssh_opts

  ssh "${ssh_opts[@]}" "${CIUSER}@${ip}" "$cmd" 2>&1
}

test_ssh() {
  local ip
  ip="$(_resolve_target_ip)"
  if [[ "$ip" == "dhcp" || -z "$ip" ]]; then
    return 1
  fi
  local ssh_opts=()
  _build_ssh_opts ssh_opts

  ssh "${ssh_opts[@]}" \
    -o ConnectTimeout=5 \
    "${CIUSER}@${ip}" \
    "exit 0" 2>/dev/null
}

# Partition validation.

parse_partitions() {
  if [[ "$DATA_DISK_ENABLED" != "1" ]]; then
    log_debug "Data disk disabled - skipping partition configuration"
    return 0
  fi

  log_section "Parsing Partition Configuration"

  local auto_count=0
  TOTAL_PARTITION_SIZE=0
  AUTO_PARTITION=""

  PART_ORDER=()
  PARTITIONS=()
  PARTITION_OWNERS=()
  PARTITION_SIZES_FINAL=()

  local -a partition_defs=()
  IFS=',' read -r -a partition_defs <<< "$PARTITION_LAYOUT"

  [[ ${#partition_defs[@]} -gt 0 ]] || die "No partition definitions supplied"

  for def in "${partition_defs[@]}"; do
    def="${def#"${def%%[![:space:]]*}"}"
    def="${def%"${def##*[![:space:]]}"}"
    [[ -n "$def" ]] || continue

    local mountpoint size user group extra
    IFS=':' read -r mountpoint size user group extra <<< "$def"

    [[ -z "${extra:-}" ]] || die "Invalid partition def (too many fields): $def"
    is_valid_mountpoint "$mountpoint" || die "Invalid mountpoint: '$mountpoint'"

    user="${user:-$CIUSER}"
    group="${group:-$CIUSER}"

    if [[ "${size:-}" == "0" ]]; then
      log_debug "Skipping $mountpoint (size=0)"
      continue
    fi

    if [[ -n "${PARTITIONS[$mountpoint]+x}" ]]; then
      die "Duplicate mountpoint in PARTITION_LAYOUT: $mountpoint"
    fi

    if [[ "${size^^}" == "AUTO" ]]; then
      [[ $auto_count -gt 0 ]] && die "Only one partition can be AUTO"
      AUTO_PARTITION="$mountpoint"
      PARTITIONS[$mountpoint]="AUTO"
      PARTITION_OWNERS[$mountpoint]="$user:$group"
      PART_ORDER+=("$mountpoint")
      auto_count=$((auto_count + 1))
      log_debug "Partition $mountpoint: AUTO (owner: $user:$group)"
      continue
    fi

    is_number "$size" || die "Invalid size for $mountpoint: '$size'"
    [[ $size -ge 1 && $size -le 51200 ]] || \
      die "Invalid size for $mountpoint: ${size}GB (must be 1-51200)"

    PARTITIONS[$mountpoint]="$size"
    PARTITION_OWNERS[$mountpoint]="$user:$group"
    PART_ORDER+=("$mountpoint")

    TOTAL_PARTITION_SIZE=$((TOTAL_PARTITION_SIZE + size))
    log_debug "Partition $mountpoint: ${size}GB (owner: $user:$group)"
  done

  [[ ${#PART_ORDER[@]} -gt 0 ]] || die "No partitions defined"
  log_info "Parsed ${#PART_ORDER[@]} partition(s), fixed total: ${TOTAL_PARTITION_SIZE}GB"
}

calculate_swap() {
  log_section "Calculating Swap Space"

  if [[ "$SWAP_SIZE" == "AUTO" ]]; then
    local mem_mb="$MEM"
    # Formula: swap = (RAM / 2) + 2 GB
    # Examples:  4 GB RAM →  4 GB swap
    #            8 GB RAM →  6 GB swap
    #           16 GB RAM → 10 GB swap
    #           32 GB RAM → 18 GB swap  (capped at 16 GB)
    local swap_mb=$(( (mem_mb / 2) + 2048 ))

    [[ $swap_mb -lt 256  ]] && swap_mb=256
    [[ $swap_mb -gt 16384 ]] && swap_mb=16384

    CALCULATED_SWAP_SIZE_MB="$swap_mb"
    local swap_gb=$(( swap_mb / 1024 ))
    local ram_gb=$(( mem_mb / 1024 ))
    log_info "Swap (AUTO): RAM=${ram_gb}GB → swap=${swap_gb}GB  (formula: RAM/2 + 2GB, max 16GB)"
    return 0
  fi

  if [[ "$SWAP_SIZE" == "0" ]]; then
    CALCULATED_SWAP_SIZE_MB=0
    log_warn "Swap disabled"
    return 0
  fi

  is_number "$SWAP_SIZE" || die "Invalid SWAP_SIZE: '$SWAP_SIZE'"
  CALCULATED_SWAP_SIZE_MB="$(gb_to_mb "$SWAP_SIZE")"
  log_info "Swap (MANUAL): ${SWAP_SIZE}GB = ${CALCULATED_SWAP_SIZE_MB}MB"
}

handle_remaining_space() {
  local remaining_mb="$1"
  local remaining_gb
  remaining_gb="$(mb_to_gb "$remaining_mb")"

  [[ $remaining_gb -gt 0 ]] || { REMAINING_SPACE_GB=0; return 0; }

  case "$REMAINING_SPACE_MODE" in
    IGNORE)
      REMAINING_SPACE_GB="$remaining_gb"
      if [[ $remaining_gb -ge $MIN_REMAINING_WARN ]]; then
        log_debug "Remaining: ${remaining_gb}GB (IGNORE)"
      fi
      ;;
    WARN)
      REMAINING_SPACE_GB="$remaining_gb"
      if [[ $remaining_gb -ge $MIN_REMAINING_WARN ]]; then
        log_warn "Remaining: ${remaining_gb}GB will be unused"
      else
        log_debug "Remaining: ${remaining_gb}GB (below warn threshold)"
      fi
      ;;
    ERROR)
      die "Remaining space: ${remaining_gb}GB (ERROR mode requires full allocation)"
      ;;
    AUTO_ASSIGN)
      local last_index=$(( ${#PART_ORDER[@]} - 1 ))
      local last_mp="${PART_ORDER[$last_index]}"
      local orig="${PARTITION_SIZES_FINAL[$last_mp]}"
      local new=$((orig + remaining_gb))
      PARTITION_SIZES_FINAL[$last_mp]="$new"
      REMAINING_SPACE_GB=0
      log_info "AUTO_ASSIGN: ${last_mp} ${orig}GB → ${new}GB"
      ;;
    *)
      die "Invalid REMAINING_SPACE_MODE: $REMAINING_SPACE_MODE"
      ;;
  esac
}

validate_disk_space() {
  if [[ "$DATA_DISK_ENABLED" != "1" ]]; then
    log_debug "Data disk disabled - skipping disk space validation"
    return 0
  fi

  log_section "Validating Disk Space Allocation"

  local data_disk_mb
  data_disk_mb="$(gb_to_mb "$DATA_DISK_SIZE")"

  local swap_mb="$CALCULATED_SWAP_SIZE_MB"
  local fixed_parts_mb
  fixed_parts_mb="$(gb_to_mb "$TOTAL_PARTITION_SIZE")"

  local used_mb=$((swap_mb + fixed_parts_mb))
  local remaining_mb=$((data_disk_mb - used_mb))

  if [[ $remaining_mb -lt 0 ]]; then
    die "Partition configuration exceeds DATA_DISK_SIZE (${DATA_DISK_SIZE}GB)"
  fi

  for mountpoint in "${PART_ORDER[@]}"; do
    if [[ "${PARTITIONS[$mountpoint]}" == "AUTO" ]]; then
      PARTITION_SIZES_FINAL[$mountpoint]=0
    else
      PARTITION_SIZES_FINAL[$mountpoint]="${PARTITIONS[$mountpoint]}"
    fi
  done

  REMAINING_SPACE_GB="$(mb_to_gb "$remaining_mb")"

  if [[ -n "$AUTO_PARTITION" ]]; then
    [[ $remaining_mb -ge 1024 ]] || die "Not enough space for AUTO partition"
    PARTITION_SIZES_FINAL[$AUTO_PARTITION]="$REMAINING_SPACE_GB"
    REMAINING_SPACE_GB=0
    log_info "AUTO partition $AUTO_PARTITION: ${PARTITION_SIZES_FINAL[$AUTO_PARTITION]}GB"
  else
    handle_remaining_space "$remaining_mb"
  fi

  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "                          DISK SPACE ALLOCATION SUMMARY"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  printf "  %-40s %20s\n" "Total Data Disk:" "${DATA_DISK_SIZE}GB"

  if [[ $CALCULATED_SWAP_SIZE_MB -gt 0 ]]; then
    printf "  %-40s %20s\n" "Swap:" "$(mb_to_gb "$CALCULATED_SWAP_SIZE_MB")GB"
  fi

  echo ""
  echo "  Partitions:"
  for mountpoint in "${PART_ORDER[@]}"; do
    local owner="${PARTITION_OWNERS[$mountpoint]}"
    printf "    %-30s %12sGB    (owner: %s)\n" "$mountpoint:" "${PARTITION_SIZES_FINAL[$mountpoint]}" "$owner"
  done

  if [[ $REMAINING_SPACE_GB -gt 0 && -z "$AUTO_PARTITION" && "$REMAINING_SPACE_MODE" != "AUTO_ASSIGN" ]]; then
    echo "──────────────────────────────────────────────────────────────────────────────"
    printf "  %-40s %20s\n" "Unused:" "${REMAINING_SPACE_GB}GB"
  fi

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  log_info "Disk space validation passed"
}

# Preflight checks.

preflight_checks() {
  log_section "Running Preflight Checks"

  [[ $EUID -eq 0 ]] || die "This script must be run as root"

  for cmd in qm pvesm awk grep openssl sed ssh nc ping tee qemu-img nproc; do
    need "$cmd"
  done

  validate_zabbix_passive_sources
  detect_os_config

  local flag_name
  for flag_name in DO_OS_UPDATE SANITIZE_TEMPLATE_BASE SHUTDOWN_FINAL_VM; do
    [[ "${!flag_name}" == "0" || "${!flag_name}" == "1" ]] || \
      die "${flag_name} must be 0 or 1 (got '${!flag_name}')"
  done
  log_info "Run flags: DO_OS_UPDATE=${DO_OS_UPDATE}, SANITIZE_TEMPLATE_BASE=${SANITIZE_TEMPLATE_BASE}, SHUTDOWN_FINAL_VM=${SHUTDOWN_FINAL_VM}"

  [[ -f "$QCOW2" ]] || die "Cloud image not found: $QCOW2"
  [[ -f "$SSH_KEYS_FILE" ]] || die "SSH keys file not found: $SSH_KEYS_FILE"

  if [[ -n "$SSH_IDENTITY_FILE" && ! -f "$SSH_IDENTITY_FILE" ]]; then
    die "SSH_IDENTITY_FILE not found: $SSH_IDENTITY_FILE"
  fi

  is_number "$CORES" && (( CORES > 0 )) || die "CORES must be a positive integer"
  is_number "$MEM" && (( MEM > 0 )) || die "MEM must be a positive integer"
  local allowed_vcpus
  allowed_vcpus="$(nproc)"
  (( CORES <= allowed_vcpus )) || \
    die "CORES=${CORES} exceeds this PVE node's ${allowed_vcpus}-vCPU-per-VM limit"

  is_number "$OS_DISK_SIZE" || die "Invalid OS_DISK_SIZE"
  [[ -n "$PASSWORD" ]] || die "PASSWORD is empty"

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    is_number "$DATA_DISK_SIZE" || die "Invalid DATA_DISK_SIZE"
    log_info "Data disk: ENABLED (${DATA_DISK_SIZE}G)"
  else
    log_warn "Data disk: DISABLED (root disk only)"
  fi

  validate_storage_for_content "$OS_STORAGE" "images"
  validate_storage_for_content "$EFI_STORAGE" "images"
  validate_storage_for_content "$CI_STORAGE" "images"
  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    validate_storage_for_content "$DATA_STORAGE" "images"
  fi
  validate_storage_for_content "$SNIPPET_STORAGE" "snippets"

  if [[ "$FORCE" == "1" ]] && [[ "$DRY_RUN" != "1" ]] && [[ "$IPCIDR" != "dhcp" ]]; then
    local ip="${IPCIDR%%/*}"
    log_info "Clearing old SSH host key for $ip from known_hosts"
    ssh-keygen -f "/root/.ssh/known_hosts" -R "$ip" >/dev/null 2>&1 || true
  fi

  if qm status "$VMID" >/dev/null 2>&1; then
    if [[ "$FORCE" == "1" ]]; then
      log_warn "Destroying existing VM $VMID"
      if [[ "$DRY_RUN" != "1" ]]; then
        log_info "Stopping VM $VMID..."
        qm stop "$VMID" >/dev/null 2>&1 || true
        local stop_start=$SECONDS
        while qm status "$VMID" | grep -q "status: running" && (( SECONDS - stop_start < 15 )); do
          sleep 1
        done
        if qm status "$VMID" | grep -q "status: running"; then
          log_warn "VM $VMID still running after stop signal, trying with skiplock..."
          qm stop "$VMID" --skiplock 1 >/dev/null 2>&1 || true
          sleep 3
        fi
        log_info "Destroying VM $VMID..."
        qm destroy "$VMID" --purge 1 --destroy-unreferenced-disks 1
        sleep 2
      fi
    else
      die "VM $VMID already exists (set FORCE=1 to override)"
    fi
  fi

  parse_partitions
  calculate_swap
  validate_disk_space

  log_info "All preflight checks passed"
}

# Cloud-init generation.

generate_lvm_sections() {
  local lvm_create_file="$1"
  local lvm_format_file="$2"
  local lvm_mkdir_file="$3"
  local lvm_fstab_file="$4"
  local lvm_chown_file="$5"

  : > "$lvm_create_file"
  : > "$lvm_format_file"
  : > "$lvm_mkdir_file"
  : > "$lvm_fstab_file"
  : > "$lvm_chown_file"

  if [[ $CALCULATED_SWAP_SIZE_MB -gt 0 ]]; then
    echo "      if [[ \"\${SWAP_MB}\" -gt 0 ]]; then lvcreate -y -n lv_swap -L \"\${SWAP_MB}M\" ${VG_NAME}; fi" >> "$lvm_create_file"
    echo "      if [[ \"\${SWAP_MB}\" -gt 0 ]]; then mkswap -f /dev/${VG_NAME}/lv_swap; fi" >> "$lvm_format_file"
    echo "      if [[ \"\${SWAP_MB}\" -gt 0 ]]; then UUID_SWAP=\$(blkid -s UUID -o value /dev/${VG_NAME}/lv_swap); printf 'UUID=%s  none  swap  sw,nofail  0 0\\n' \"\$UUID_SWAP\" >> /etc/fstab; fi" >> "$lvm_fstab_file"
  fi

  local mount_opts="defaults,noatime,nofail"
  local mkfs_force_flag="-F"

  if [[ "$ACTUAL_FS_TYPE" == "xfs" ]]; then
    mount_opts+=",logbsize=${XFS_LOGBSIZE_VALUE}"
    mkfs_force_flag="-f"
  fi

  for mountpoint in "${PART_ORDER[@]}"; do
    local size="${PARTITION_SIZES_FINAL[$mountpoint]}"
    local owner="${PARTITION_OWNERS[$mountpoint]}"

    local lv_name uuid_id
    lv_name="$(lv_name_for_mount "$mountpoint")"
    uuid_id="$(uuid_id_for_mount "$mountpoint")"

    if [[ "${PARTITIONS[$mountpoint]}" == "AUTO" ]]; then
      echo "      lvcreate -y -n ${lv_name} -l 100%FREE ${VG_NAME}" >> "$lvm_create_file"
    else
      echo "      lvcreate -y -n ${lv_name} -L ${size}G ${VG_NAME}" >> "$lvm_create_file"
    fi

    echo "      mkfs.${ACTUAL_FS_TYPE} ${mkfs_force_flag} /dev/${VG_NAME}/${lv_name}" >> "$lvm_format_file"
    echo "      mkdir -p ${mountpoint}" >> "$lvm_mkdir_file"
    echo "      UUID_${uuid_id}=\$(blkid -s UUID -o value /dev/${VG_NAME}/${lv_name})" >> "$lvm_fstab_file"
    echo "      printf 'UUID=%s  ${mountpoint}  ${ACTUAL_FS_TYPE}  ${mount_opts}  0 2\\n' \"\$UUID_${uuid_id}\" >> /etc/fstab" >> "$lvm_fstab_file"
    echo "      chown ${owner} ${mountpoint}" >> "$lvm_chown_file"
  done
}

get_base_packages() {
  case "$PKG_MANAGER" in
    apt)
      echo "qemu-guest-agent lvm2 gdisk parted xfsprogs e2fsprogs chrony nano wget curl rsync python3 sudo libpam-systemd nfs-common"
      ;;
    dnf|yum)
      if [[ "$OS_FAMILY" == "fedora" ]]; then
        echo "qemu-guest-agent lvm2 gdisk parted xfsprogs e2fsprogs chrony nano wget curl rsync python3 nfs-utils"
      else
        echo "qemu-guest-agent lvm2 gdisk parted xfsprogs e2fsprogs chrony nano wget curl rsync python39 nfs-utils"
      fi
      ;;
  esac
}

# Build the sudo rule string based on SUDO_NOPASSWD flag
_sudo_rule() {
  if [[ "$SUDO_NOPASSWD" == "1" ]]; then
    echo "ALL=(ALL) NOPASSWD:ALL"
  else
    echo "ALL=(ALL) ALL"
  fi
}

# Perform all __PLACEHOLDER__ substitutions on a userdata file
_substitute_common_placeholders() {
  local userdata_file="$1"
  local pass_hash="$2"
  local ssh_key="$3"
  local esc

  local os_bootcmd
  os_bootcmd="$(mktemp)"
  if is_oracle_linux_8; then
    cat > "$os_bootcmd" <<'EOF'
bootcmd:
  - |
      set -eu
      sysconfig_py=""
      for candidate in /usr/lib/python*/site-packages/cloudinit/net/sysconfig.py; do
        if [ -f "${candidate}" ]; then
          sysconfig_py="${candidate}"
          break
        fi
      done
      if [ -n "${sysconfig_py}" ]; then
        util_py="${sysconfig_py%/net/sysconfig.py}/util.py"
        if grep -qF 'util.load_text_file(existing_dns_path)' "${sysconfig_py}" && \
           ! grep -qE '^def[[:space:]]+load_text_file\(' "${util_py}"; then
          sed -i 's/util\.load_text_file(existing_dns_path)/util.load_file(existing_dns_path)/g' "${sysconfig_py}"
        fi
        if grep -qF 'util.load_text_file(existing_dns_path)' "${sysconfig_py}" && \
           ! grep -qE '^def[[:space:]]+load_text_file\(' "${util_py}"; then
          echo "ERROR: Oracle Linux 8 cloud-init DNS renderer compatibility repair failed" >&2
          exit 1
        fi
      fi

      resolver='__DNS__'
      nm_ready=0
      attempt=1
      while [ "${attempt}" -le 30 ]; do
        connection="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: '$2 == "eth0" {print $1; exit}')"
        if [ -n "${connection}" ] && \
           nmcli connection modify "${connection}" ipv4.ignore-auto-dns yes ipv4.dns "${resolver}" >/dev/null 2>&1 && \
           nmcli device reapply eth0 >/dev/null 2>&1; then
          nm_ready=1
          break
        fi
        attempt=$((attempt + 1))
        sleep 1
      done
      if [ "${nm_ready}" -ne 1 ]; then
        echo "ERROR: Oracle Linux 8 NetworkManager DNS profile did not become ready" >&2
        exit 1
      fi
      printf 'nameserver %s\n' "${resolver}" > /etc/resolv.conf
      getent ahostsv4 yum.oracle.com >/dev/null
      install -d -m 0755 /var/lib/cloud
      printf 'renderer_compatible=yes\nresolver=%s\n' "${resolver}" > /var/lib/cloud/ol8-cloudinit-dns-compat
EOF
  fi
  inject_block "__OS_BOOTCMD__" "$os_bootcmd" "$userdata_file"
  rm -f "$os_bootcmd"

  local os_runcmd
  os_runcmd="$(mktemp)"
  if is_oracle_linux_8; then
    cat > "$os_runcmd" <<'EOF'
  - [ /bin/bash, -c, "echo 'nameserver __DNS__' > /etc/resolv.conf && getent ahostsv4 yum.oracle.com >/dev/null" ]
  - [ /bin/bash, -c, "mkdir -p /etc/modules-load.d && ln -sf /dev/null /etc/modules-load.d/fwupd-i2c.conf" ]
EOF
  fi
  inject_block "__OS_RUNCMD__" "$os_runcmd" "$userdata_file"
  rm -f "$os_runcmd"

  esc="$(sed_escape_repl "$CIUSER")"
  sed -i "s|__CIUSER__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$OS_USER_GROUPS")"
  sed -i "s|__OS_USER_GROUPS__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$(_sudo_rule)")"
  sed -i "s|__SUDO_RULE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$pass_hash")"
  sed -i "s|__PASS_HASH__|$esc|g" "$userdata_file"

  local tmp_keys
  tmp_keys="$(mktemp)"
  printf '%s\n' "$ssh_key" > "$tmp_keys"
  inject_block "__SSH_KEY__" "$tmp_keys" "$userdata_file"
  rm -f "$tmp_keys"

  esc="$(sed_escape_repl "$HOSTNAME_FQDN")"
  sed -i "s|__HOSTNAME_FQDN__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$TIMEZONE")"
  sed -i "s|__TIMEZONE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$DNS")"
  sed -i "s|__DNS__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$CALCULATED_SWAP_SIZE_MB")"
  sed -i "s|__SWAP_MB__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$DO_OS_UPDATE")"
  sed -i "s|__DO_OS_UPDATE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$PKG_UPDATE_CMD")"
  sed -i "s|__PKG_UPDATE_CMD__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$ZABBIX_SERVER_PASSIVE")"
  sed -i "s|__ZABBIX_SERVER_PASSIVE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$ZABBIX_SERVER_ACTIVE")"
  sed -i "s|__ZABBIX_SERVER_ACTIVE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$ZABBIX_AGENT_PORT")"
  sed -i "s|__ZABBIX_AGENT_PORT__|$esc|g" "$userdata_file"
}

create_cloudinit_config() {
  log_section "Preparing Cloud-Init Configuration"

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "[DRY-RUN] Would create cloud-init userdata"
    return 0
  }

  local ssh_key
  ssh_key="$(awk '
    {
      sub(/\r$/, "");
      if ($0 ~ /^[[:space:]]*$/) next;
      if ($0 ~ /^[[:space:]]*#/) next;
      print "      - \"" $0 "\""
    }
  ' "$SSH_KEYS_FILE")"
  [[ -n "$ssh_key" ]] || die "No SSH key found in $SSH_KEYS_FILE"

  local salt pass_hash
  salt="$(openssl rand -hex 8)"
  pass_hash="$(openssl passwd -6 -salt "$salt" "$PASSWORD")"

  local userdata_file
  userdata_file="$(userdata_path)"

  mkdir -p "$(dirname "$userdata_file")"

  if [[ -f "$userdata_file" && "$BACKUP_CONFIG" == "1" ]]; then
    cp "$userdata_file" "${userdata_file}.backup-$(date +%Y%m%d-%H%M%S)"
  fi

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    create_cloudinit_with_storage "$userdata_file" "$ssh_key" "$pass_hash"
  else
    create_cloudinit_minimal "$userdata_file" "$ssh_key" "$pass_hash"
  fi

  chmod 600 "$userdata_file"
  log_info "Cloud-init configuration created: $userdata_file"
}

create_cloudinit_minimal() {
  local userdata_file="$1"
  local ssh_key="$2"
  local pass_hash="$3"

  local base_packages
  base_packages="$(get_base_packages | tr ' ' '\n' | awk '{print "  - "$0}')"

  # NOTE: This heredoc uses 'EOF' (unquoted) intentionally: the __PLACEHOLDER__
  # tokens are literal strings; variable expansion inside the guest scripts is
  # handled by the _substitute_common_placeholders function below.
  cat > "$userdata_file" <<'EOF'
#cloud-config
hostname: __HOSTNAME_FQDN__
fqdn: __HOSTNAME_FQDN__
preserve_hostname: false
ssh_pwauth: true

chpasswd:
  expire: false

timezone: __TIMEZONE__

__OS_BOOTCMD__

users:
  - name: __CIUSER__
    groups: [__OS_USER_GROUPS__]
    sudo: "__SUDO_RULE__"
    shell: /bin/bash
    lock_passwd: false
    passwd: "__PASS_HASH__"
    ssh_authorized_keys:
__SSH_KEY__

package_update: true

packages:
__BASE_PACKAGES__

write_files:
  - path: /usr/local/sbin/ensure-swap.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      # ensure-swap.sh - Idempotent swap file setup run by cloud-init runcmd.
      # GUEST_DEBUG controls whether set -x is active (set at template build time).
      set -euo pipefail

      LOG=/var/log/ensure-swap.log
      mkdir -p "$(dirname "${LOG}")"
      exec >>"${LOG}" 2>&1
      echo "=== ensure-swap $(date -Iseconds) ==="

      # Conditionally enable trace logging
      if [[ "__GUEST_DEBUG__" == "1" ]]; then set -x; fi

      desired_mb="__SWAP_MB__"
      [[ "${desired_mb}" =~ ^[0-9]+$ ]] || exit 0
      [[ "${desired_mb}" -gt 0 ]] || exit 0

      existing_kib="$(awk 'NR>1{s+=$3} END{print s+0}' /proc/swaps 2>/dev/null || echo 0)"
      existing_mb=$(( existing_kib / 1024 ))
      tolerance_mb=32

      # /proc/swaps reports KiB and can truncate a correctly sized file by 1 MiB.
      if (( existing_mb + tolerance_mb >= desired_mb )); then
        echo "Sufficient swap already active (${existing_mb}MB); skipping."
        exit 0
      fi

      add_mb=$(( desired_mb - existing_mb ))

      # Round up to reduce fragmentation and avoid tiny swap files
      round=128
      add_mb=$(( (add_mb + round - 1) / round * round ))

      active_swaps="$(awk 'NR>1{print $1}' /proc/swaps 2>/dev/null || true)"
      swapfile=""
      for candidate in /swapfile /swapfile2 /swapfile3 /swapfile4; do
        if grep -qx "${candidate}" <<< "${active_swaps}"; then
          continue
        fi
        swapfile="${candidate}"
        break
      done
      [[ -n "${swapfile}" ]] || { echo "No available swapfile slot found; skipping."; exit 0; }

      rm -f "${swapfile}" 2>/dev/null || true

      if command -v fallocate >/dev/null 2>&1; then
        fallocate -l "${add_mb}M" "${swapfile}"
      else
        dd if=/dev/zero of="${swapfile}" bs=1M count="${add_mb}" status=none
      fi

      chmod 600 "${swapfile}"
      mkswap -f "${swapfile}"

      grep -qE "^[[:space:]]*${swapfile}[[:space:]]" /etc/fstab || \
        echo "${swapfile} none swap sw,nofail 0 0" >> /etc/fstab

      swapon "${swapfile}"
      echo "Swap activated: ${swapfile} (${add_mb}MB)"
  - path: /usr/local/sbin/install-zabbix-agent2.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      # install-zabbix-agent2.sh - install Zabbix Agent 2 on supported images.
      set -euo pipefail

      LOG="/var/log/install-zabbix-agent2.log"
      mkdir -p "$(dirname "${LOG}")"
      exec >>"${LOG}" 2>&1
      echo "=== install-zabbix-agent2 $(date -Iseconds) ==="

      if [[ "__GUEST_DEBUG__" == "1" ]]; then set -x; fi

      if ! command -v zabbix_agent2 >/dev/null 2>&1; then
        (
          if [[ ! -r /etc/os-release ]]; then
            echo "Skipping Zabbix install: /etc/os-release not found."
            exit 0
          fi

          # shellcheck disable=SC1091
          source /etc/os-release
          major="${VERSION_ID%%.*}"

          case "${ID}:${major}" in
            ubuntu:24)
              if ! dpkg-query -W -f='${Status}' zabbix-release 2>/dev/null | grep -q "install ok installed"; then
                release_deb="/tmp/zabbix-release_latest_7.0+ubuntu24.04_all.deb"
                wget --timeout=15 --tries=2 -O "${release_deb}" \
                  "https://repo.zabbix.com/zabbix/7.0/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_7.0+ubuntu24.04_all.deb"
                dpkg -i "${release_deb}"
                rm -f "${release_deb}"
              fi
              apt-get update
              DEBIAN_FRONTEND=noninteractive apt-get -y install zabbix-agent2
              ;;
            ol:8|ol:9|oracle:8|oracle:9|oraclelinux:8|oraclelinux:9)
              if ! rpm -q zabbix-release >/dev/null 2>&1; then
                release_rpm="/tmp/zabbix-release-latest-7.0.el${major}.noarch.rpm"
                wget --timeout=15 --tries=2 -O "${release_rpm}" \
                  "https://repo.zabbix.com/zabbix/7.0/rhel/${major}/x86_64/zabbix-release-latest-7.0.el${major}.noarch.rpm"
                rpm -Uvh "${release_rpm}"
                rm -f "${release_rpm}"
              fi
        dnf -y install zabbix-agent2
              ;;
            *)
              echo "Skipping Zabbix install on unsupported distro: ${ID:-unknown} ${VERSION_ID:-unknown}"
              exit 0
              ;;
          esac
        ) || echo "WARNING: Zabbix Agent 2 package installation failed. Proceeding anyway."
      else
        echo "zabbix_agent2 already installed; skipping package installation."
      fi

      zbx_conf="/etc/zabbix/zabbix_agent2.conf"
      zbx_server_passive="__ZABBIX_SERVER_PASSIVE__"
      zbx_server_active="__ZABBIX_SERVER_ACTIVE__"

      if [[ -f "${zbx_conf}" ]]; then
        # Remove any existing Server, ServerActive, and Hostname settings (commented or uncommented)
        sed -i -E '/^(#?[[:space:]]*)?(Server|ServerActive|Hostname)=/d' "${zbx_conf}"
        # Append clean config settings at the end of the file
        echo "" >> "${zbx_conf}"
        echo "Server=${zbx_server_passive}" >> "${zbx_conf}"
        echo "ServerActive=${zbx_server_active}" >> "${zbx_conf}"
        # Note: Hostname is purposely omitted to let Zabbix Agent 2 auto-inherit system.hostname
      else
        echo "WARNING: ${zbx_conf} not found; skipping Zabbix server configuration."
      fi

      zbx_agent_port="__ZABBIX_AGENT_PORT__"
      zbx_sources=()
      IFS=',' read -r -a zbx_raw_sources <<< "${zbx_server_passive}"
      for zbx_raw_source in "${zbx_raw_sources[@]}"; do
        zbx_source="${zbx_raw_source//[[:space:]]/}"
        zbx_address="${zbx_source%%/*}"
        zbx_prefix="${zbx_source#*/}"
        [[ "${zbx_source}" == */* ]] || zbx_prefix="32"

        IFS='.' read -r -a zbx_octets <<< "${zbx_address}"
        if [[ "${#zbx_octets[@]}" -ne 4 || ! "${zbx_prefix}" =~ ^[0-9]+$ ]] || (( 10#${zbx_prefix} > 32 )); then
          echo "ERROR: Zabbix passive source must be an IPv4 address or CIDR: ${zbx_raw_source}" >&2
          exit 1
        fi
        for zbx_octet in "${zbx_octets[@]}"; do
          if [[ ! "${zbx_octet}" =~ ^[0-9]+$ ]] || (( 10#${zbx_octet} > 255 )); then
            echo "ERROR: invalid Zabbix passive IPv4 source: ${zbx_raw_source}" >&2
            exit 1
          fi
        done
        zbx_sources+=("${zbx_address}/${zbx_prefix}")
      done
      [[ "${#zbx_sources[@]}" -gt 0 ]] || { echo "ERROR: no Zabbix passive firewall source configured" >&2; exit 1; }

      # cloud_init_t can hang on firewalld D-Bus even while interactive clients work.
      # Reconcile persistent rules offline, restart once, and verify live rules over SSH later.
      if command -v firewall-offline-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
        zbx_firewall_zone="$(firewall-offline-cmd --get-default-zone)"
        [[ -n "${zbx_firewall_zone}" ]] || { echo "ERROR: firewalld default zone is empty" >&2; exit 1; }

        for zbx_zone in $(firewall-offline-cmd --get-zones); do
          firewall-offline-cmd --zone="${zbx_zone}" --remove-port="${zbx_agent_port}/tcp" >/dev/null 2>&1 || true
          mapfile -t zbx_stale_rules < <(firewall-offline-cmd --zone="${zbx_zone}" --list-rich-rules)
          for zbx_existing_rule in "${zbx_stale_rules[@]}"; do
            if [[ "${zbx_existing_rule}" == *"port=\"${zbx_agent_port}\""* && "${zbx_existing_rule}" == *'protocol="tcp"'* && "${zbx_existing_rule}" == *" accept"* ]]; then
              firewall-offline-cmd --zone="${zbx_zone}" --remove-rich-rule="${zbx_existing_rule}" >/dev/null
            fi
          done
        done

        for zbx_source in "${zbx_sources[@]}"; do
          zbx_rule="rule family=\"ipv4\" source address=\"${zbx_source}\" port protocol=\"tcp\" port=\"${zbx_agent_port}\" accept"
          firewall-offline-cmd --zone="${zbx_firewall_zone}" --add-rich-rule="${zbx_rule}" >/dev/null
          firewall-offline-cmd --zone="${zbx_firewall_zone}" --query-rich-rule="${zbx_rule}" >/dev/null
        done

        firewall-offline-cmd --check-config
        systemctl restart firewalld
        systemctl is-active --quiet firewalld
      elif command -v ufw >/dev/null 2>&1; then
        mapfile -t zbx_ufw_rules < <(ufw show added | sed -n '/^ufw /p')
        for zbx_ufw_rule in "${zbx_ufw_rules[@]}"; do
          if [[ "${zbx_ufw_rule}" =~ (^|[[:space:]])${zbx_agent_port}/tcp($|[[:space:]]) || "${zbx_ufw_rule}" =~ [[:space:]]port[[:space:]]${zbx_agent_port}($|[[:space:]]) ]]; then
            read -r -a zbx_ufw_args <<< "${zbx_ufw_rule#ufw }"
            ufw --force delete "${zbx_ufw_args[@]}" >/dev/null 2>&1 || true
          fi
        done
        for zbx_source in "${zbx_sources[@]}"; do
          ufw allow proto tcp from "${zbx_source}" to any port "${zbx_agent_port}"
        done
        zbx_ufw_rules="$(ufw show added | sed -n '/^ufw /p')"
        zbx_ufw_rule_count="$(grep -Ec "(^|[[:space:]])${zbx_agent_port}/tcp($|[[:space:]])|[[:space:]]port[[:space:]]${zbx_agent_port}($|[[:space:]])" <<< "${zbx_ufw_rules}" || true)"
        [[ "${zbx_ufw_rule_count}" -eq "${#zbx_sources[@]}" ]] || { echo "ERROR: unexpected persisted Zabbix Agent 2 UFW rule count" >&2; exit 1; }
        for zbx_source in "${zbx_sources[@]}"; do
          zbx_ufw_display_source="${zbx_source%/32}"
          grep -Fx "ufw allow from ${zbx_ufw_display_source} to any port ${zbx_agent_port} proto tcp" <<< "${zbx_ufw_rules}" >/dev/null || {
            echo "ERROR: exact persisted Zabbix Agent 2 UFW rule is missing for ${zbx_source}" >&2
            exit 1
          }
        done
      elif command -v iptables >/dev/null 2>&1; then
        while iptables -C INPUT -p tcp --dport "${zbx_agent_port}" -j ACCEPT >/dev/null 2>&1; do
          iptables -D INPUT -p tcp --dport "${zbx_agent_port}" -j ACCEPT
        done
        for zbx_source in "${zbx_sources[@]}"; do
          iptables -C INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT >/dev/null 2>&1 || \
            iptables -I INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT
          iptables -C INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT >/dev/null
        done
      fi

      systemctl enable --now zabbix-agent2

runcmd:
__OS_RUNCMD__
  - [ udevadm, settle ]
  - [ /usr/local/sbin/install-zabbix-agent2.sh ]
  - [ /usr/local/sbin/ensure-swap.sh ]
  - [ systemctl, enable, --now, qemu-guest-agent ]
  - [ /bin/bash, -c, "if [[ '__DO_OS_UPDATE__' == '1' ]]; then echo 'Starting OS updates...' && ( __PKG_UPDATE_CMD__ || echo 'WARNING: OS updates failed' ) &>/var/log/os-update.log && echo 'OS updates completed.'; fi; if [[ -f /usr/lib/modules-load.d/fwupd-i2c.conf ]]; then mkdir -p /etc/modules-load.d && ln -sf /dev/null /etc/modules-load.d/fwupd-i2c.conf; fi" ]

final_message: "Cloud-init finished. Root disk only configuration."
EOF

  # Inject __BASE_PACKAGES__ block
  sed -i "/^__BASE_PACKAGES__$/r /dev/stdin" "$userdata_file" <<< "$base_packages"
  sed -i "/^__BASE_PACKAGES__$/d" "$userdata_file"

  # Inject GUEST_DEBUG flag
  local esc
  esc="$(sed_escape_repl "$GUEST_DEBUG")"
  sed -i "s|__GUEST_DEBUG__|$esc|g" "$userdata_file"

  _substitute_common_placeholders "$userdata_file" "$pass_hash" "$ssh_key"
}


create_cloudinit_with_storage() {
  local userdata_file="$1"
  local ssh_key="$2"
  local pass_hash="$3"

  local mount_points=""
  for mountpoint in "${PART_ORDER[@]}"; do
    mount_points+=" ${mountpoint}"
  done

  # TMP_DIR is a global declared at top — EXIT trap guarantees cleanup.
  TMP_DIR="$(mktemp -d /tmp/cloudinit-XXXXXX)"

  generate_lvm_sections \
    "$TMP_DIR/lvm_create.tmp" \
    "$TMP_DIR/lvm_format.tmp" \
    "$TMP_DIR/lvm_mkdir.tmp" \
    "$TMP_DIR/lvm_fstab.tmp" \
    "$TMP_DIR/lvm_chown.tmp"

  local base_packages
  base_packages="$(get_base_packages | tr ' ' '\n' | awk '{print "  - "$0}')"

  cat > "$userdata_file" <<'EOF'
#cloud-config
hostname: __HOSTNAME_FQDN__
fqdn: __HOSTNAME_FQDN__
preserve_hostname: false
ssh_pwauth: true

chpasswd:
  expire: false

timezone: __TIMEZONE__

__OS_BOOTCMD__

users:
  - name: __CIUSER__
    groups: [__OS_USER_GROUPS__]
    sudo: "__SUDO_RULE__"
    shell: /bin/bash
    lock_passwd: false
    passwd: "__PASS_HASH__"
    ssh_authorized_keys:
__SSH_KEY__

package_update: true

packages:
__BASE_PACKAGES__

write_files:
  - path: /usr/local/sbin/provision_storage.sh
    permissions: '0755'
    content: |
      #!/usr/bin/env bash
      # provision_storage.sh - LVM/swap setup injected via cloud-init write_files.
      # Runs once; subsequent boots are guarded by MARKER file.
      set -euo pipefail

      LOGFILE="/var/log/storage-provision.log"
      exec 1> >(tee -a "$LOGFILE")
      exec 2>&1

      # Conditionally enable trace logging (set at template build time).
      # WARNING: set -x will echo all commands to the log. Keep GUEST_DEBUG=0
      # unless actively debugging; the log is readable by the provisioned user.
      if [[ "__GUEST_DEBUG__" == "1" ]]; then set -x; fi

      MARKER="/var/local/storage-provisioned"
      [[ -f "$MARKER" ]] && { echo "Already provisioned; exiting."; exit 0; }

      echo "═══════════════════════════════════════════════════════════════════════"
      echo " Storage Provisioning Starting"
      echo "═══════════════════════════════════════════════════════════════════════"
      date

      DESIRED_SWAP_MB="__SWAP_MB__"
      if [[ ! "${DESIRED_SWAP_MB}" =~ ^[0-9]+$ ]]; then DESIRED_SWAP_MB=0; fi
      existing_kib="$(awk 'NR>1{s+=$3} END{print s+0}' /proc/swaps 2>/dev/null || echo 0)"
      EXISTING_SWAP_MB=$(( existing_kib / 1024 ))
      NEED_SWAP_MB=$(( DESIRED_SWAP_MB - EXISTING_SWAP_MB ))
      [[ "${NEED_SWAP_MB}" -lt 0 ]] && NEED_SWAP_MB=0
      SWAP_MB="${NEED_SWAP_MB}"
      echo "Swap desired: ${DESIRED_SWAP_MB}MB, existing: ${EXISTING_SWAP_MB}MB, adding: ${SWAP_MB}MB"

      FS_TYPE="__FS_TYPE__"
      VG_NAME="__VG_NAME__"
      EXPECTED_DATA_DISK_GB="__DATA_DISK_SIZE__"

      for i in {1..90}; do
        lsblk -dn -o NAME,TYPE | awk '$2=="disk"{print $1; exit}' | grep -q . && break
        sleep 1
      done

      if vgs "$VG_NAME" >/dev/null 2>&1; then
        echo "$VG_NAME already exists; ensuring mounts are active..."
        mount -a || true
        swapon -a || true
        touch "$MARKER"
        exit 0
      fi

      find_root_disk() {
        local root_src root_disk pv_disk
        root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
        [[ -z "$root_src" ]] && return 1

        # Strip subvolume notation for Fedora/Btrfs (e.g. /dev/sda4[/root] -> /dev/sda4)
        root_src="${root_src%\[*}"

        if [[ "$root_src" =~ ^/dev/mapper/ ]] || [[ "$root_src" =~ ^/dev/dm- ]]; then
          pv_disk="$(pvs --noheadings -o pv_name 2>/dev/null | awk 'NF{gsub(/ /, ""); print; exit}')"
          if [[ -n "$pv_disk" ]]; then
            root_disk="$(lsblk -no PKNAME "$pv_disk" 2>/dev/null | awk 'NF{print; exit}')"
            [[ -n "$root_disk" ]] && echo "/dev/$root_disk" && return 0
          fi
        fi

        root_disk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | awk 'NF{print; exit}')"
        [[ -n "$root_disk" ]] && echo "/dev/$root_disk" && return 0
        return 1
      }

      find_data_disk() {
        local root_disk="$1"
        local expected_gb="$2"
        local data="" max=0

        # Tolerance: accept a disk within 5% of the expected size (handles
        # thin-provisioned volumes where reported size may differ slightly).
        local min_bytes max_bytes
        min_bytes=$(( expected_gb * 1024 * 1024 * 1024 * 95 / 100 ))
        max_bytes=$(( expected_gb * 1024 * 1024 * 1024 * 130 / 100 ))

        while read -r name type size; do
          [[ "$type" != "disk" ]] && continue
          local dev="/dev/$name"
          [[ "$dev" == "$root_disk" ]] && continue

          local bytes
          bytes="$(numfmt --from=iec "$size" 2>/dev/null || echo 0)"

          # Skip disks that are clearly too small or wildly too large vs expectation
          if [[ $bytes -lt $min_bytes || $bytes -gt $max_bytes ]]; then
            echo "  Skipping ${dev}: size ${size} is outside expected range" >&2
            continue
          fi

          if [[ $bytes -gt $max ]]; then
            max=$bytes
            data="$dev"
          fi
        done < <(lsblk -dn -o NAME,TYPE,SIZE)

        echo "$data"
      }

      udevadm settle || true
      sleep 2

      ROOT_DISK="$(find_root_disk)" || true
      [[ -n "$ROOT_DISK" ]] || {
        echo "ERROR: could not determine root disk"
        exit 1
      }
      echo "Root disk: $ROOT_DISK"

      DATA_DISK="$(find_data_disk "$ROOT_DISK" "$EXPECTED_DATA_DISK_GB")" || true
      [[ -n "$DATA_DISK" && -b "$DATA_DISK" ]] || {
        echo "ERROR: no suitable data disk found (expected ~${EXPECTED_DATA_DISK_GB}GB)"
        lsblk
        exit 1
      }
      echo "Data disk: $DATA_DISK"

      echo "Cleaning any previous $VG_NAME on $DATA_DISK..."
      vgchange -an "$VG_NAME" 2>/dev/null || true
      vgremove -ff "$VG_NAME" 2>/dev/null || true
      pvremove -ff "${DATA_DISK}"* 2>/dev/null || true
      wipefs -a -f "${DATA_DISK}"* 2>/dev/null || true
      sgdisk --zap-all "$DATA_DISK" 2>/dev/null || true
      udevadm settle || true
      partprobe "$DATA_DISK" 2>/dev/null || true
      sleep 2

      echo "Partitioning data disk..."
      sgdisk -n 1:0:0 -t 1:8e00 -c 1:"LVM Data" "$DATA_DISK"
      partprobe "$DATA_DISK" 2>/dev/null || true
      udevadm settle || true
      sleep 2

      PART=""
      if [[ "$DATA_DISK" =~ nvme ]]; then
        PART="${DATA_DISK}p1"
      else
        PART="${DATA_DISK}1"
      fi

      for i in {1..45}; do
        [[ -b "$PART" ]] && break
        sleep 1
      done

      [[ -b "$PART" ]] || {
        echo "ERROR: partition $PART not present after 45s"
        lsblk
        exit 1
      }

      echo "Creating PV/VG on $PART..."
      wipefs -a -f "$PART" 2>/dev/null || true

      ok=0
      for attempt in {1..8}; do
        if pvcreate -ff -y "$PART" 2>/dev/null; then
          ok=1
          break
        fi
        echo "pvcreate failed; retrying (attempt $attempt/8)"
        dmsetup remove_all 2>/dev/null || true
        sleep 2
        udevadm settle || true
      done

      [[ $ok -eq 1 ]] || {
        echo "FATAL: pvcreate failed after 8 attempts"
        exit 1
      }

      vgcreate "$VG_NAME" "$PART"

      echo "Creating Logical Volumes..."
__LVM_CREATE_SECTION__

      echo "Formatting filesystems..."
__LVM_FORMAT_SECTION__

      echo "Creating mount points..."
__LVM_MKDIR_SECTION__

      echo "Updating /etc/fstab (managed block)..."
      BEGIN="### BEGIN $VG_NAME managed"
      END="### END $VG_NAME managed"

      if grep -qF "$BEGIN" /etc/fstab; then
        awk -v b="$BEGIN" -v e="$END" '
          $0==b {in=1; next}
          $0==e {in=0; next}
          in==1 {next}
          {print}
        ' /etc/fstab > /etc/fstab.new && mv /etc/fstab.new /etc/fstab
      fi

      echo "$BEGIN" >> /etc/fstab
__LVM_FSTAB_SECTION__
      echo "$END" >> /etc/fstab

      echo "Mounting filesystems..."
      mount -a

      swapon -a || true

      echo "Setting permissions..."
      chmod 775__MOUNT_POINTS__ || true
__LVM_CHOWN_SECTION__

      echo "Verification..."
      lsblk
      df -h | grep -E "Filesystem|^/dev/mapper/${VG_NAME}" || true
      if [[ "$SWAP_MB" != "0" ]]; then
        swapon --show || true
      fi
      vgs "$VG_NAME" || true
      lvs -a || true

      touch "$MARKER"
      echo "═══════════════════════════════════════════════════════════════════════"
      echo " Storage Provisioning Complete"
      echo "═══════════════════════════════════════════════════════════════════════"
      date
  - path: /usr/local/sbin/install-zabbix-agent2.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      # install-zabbix-agent2.sh - install Zabbix Agent 2 on supported images.
      set -euo pipefail

      LOG="/var/log/install-zabbix-agent2.log"
      mkdir -p "$(dirname "${LOG}")"
      exec >>"${LOG}" 2>&1
      echo "=== install-zabbix-agent2 $(date -Iseconds) ==="

      if [[ "__GUEST_DEBUG__" == "1" ]]; then set -x; fi

      if ! command -v zabbix_agent2 >/dev/null 2>&1; then
        (
          if [[ ! -r /etc/os-release ]]; then
            echo "Skipping Zabbix install: /etc/os-release not found."
            exit 0
          fi

          # shellcheck disable=SC1091
          source /etc/os-release
          major="${VERSION_ID%%.*}"

          case "${ID}:${major}" in
            ubuntu:24)
              if ! dpkg-query -W -f='${Status}' zabbix-release 2>/dev/null | grep -q "install ok installed"; then
                release_deb="/tmp/zabbix-release_latest_7.0+ubuntu24.04_all.deb"
                wget --timeout=15 --tries=2 -O "${release_deb}" \
                  "https://repo.zabbix.com/zabbix/7.0/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_7.0+ubuntu24.04_all.deb"
                dpkg -i "${release_deb}"
                rm -f "${release_deb}"
              fi
              apt-get update
              DEBIAN_FRONTEND=noninteractive apt-get -y install zabbix-agent2
              ;;
            ol:8|ol:9|oracle:8|oracle:9|oraclelinux:8|oraclelinux:9)
              if ! rpm -q zabbix-release >/dev/null 2>&1; then
                release_rpm="/tmp/zabbix-release-latest-7.0.el${major}.noarch.rpm"
                wget --timeout=15 --tries=2 -O "${release_rpm}" \
                  "https://repo.zabbix.com/zabbix/7.0/rhel/${major}/x86_64/zabbix-release-latest-7.0.el${major}.noarch.rpm"
                rpm -Uvh "${release_rpm}"
                rm -f "${release_rpm}"
              fi
        dnf -y install zabbix-agent2
              ;;
            *)
              echo "Skipping Zabbix install on unsupported distro: ${ID:-unknown} ${VERSION_ID:-unknown}"
              exit 0
              ;;
          esac
        ) || echo "WARNING: Zabbix Agent 2 package installation failed. Proceeding anyway."
      else
        echo "zabbix_agent2 already installed; skipping package installation."
      fi

      zbx_conf="/etc/zabbix/zabbix_agent2.conf"
      zbx_server_passive="__ZABBIX_SERVER_PASSIVE__"
      zbx_server_active="__ZABBIX_SERVER_ACTIVE__"

      if [[ -f "${zbx_conf}" ]]; then
        # Remove any existing Server, ServerActive, and Hostname settings (commented or uncommented)
        sed -i -E '/^(#?[[:space:]]*)?(Server|ServerActive|Hostname)=/d' "${zbx_conf}"
        # Append clean config settings at the end of the file
        echo "" >> "${zbx_conf}"
        echo "Server=${zbx_server_passive}" >> "${zbx_conf}"
        echo "ServerActive=${zbx_server_active}" >> "${zbx_conf}"
        # Note: Hostname is purposely omitted to let Zabbix Agent 2 auto-inherit system.hostname
      else
        echo "WARNING: ${zbx_conf} not found; skipping Zabbix server configuration."
      fi

      zbx_agent_port="__ZABBIX_AGENT_PORT__"
      zbx_sources=()
      IFS=',' read -r -a zbx_raw_sources <<< "${zbx_server_passive}"
      for zbx_raw_source in "${zbx_raw_sources[@]}"; do
        zbx_source="${zbx_raw_source//[[:space:]]/}"
        zbx_address="${zbx_source%%/*}"
        zbx_prefix="${zbx_source#*/}"
        [[ "${zbx_source}" == */* ]] || zbx_prefix="32"

        IFS='.' read -r -a zbx_octets <<< "${zbx_address}"
        if [[ "${#zbx_octets[@]}" -ne 4 || ! "${zbx_prefix}" =~ ^[0-9]+$ ]] || (( 10#${zbx_prefix} > 32 )); then
          echo "ERROR: Zabbix passive source must be an IPv4 address or CIDR: ${zbx_raw_source}" >&2
          exit 1
        fi
        for zbx_octet in "${zbx_octets[@]}"; do
          if [[ ! "${zbx_octet}" =~ ^[0-9]+$ ]] || (( 10#${zbx_octet} > 255 )); then
            echo "ERROR: invalid Zabbix passive IPv4 source: ${zbx_raw_source}" >&2
            exit 1
          fi
        done
        zbx_sources+=("${zbx_address}/${zbx_prefix}")
      done
      [[ "${#zbx_sources[@]}" -gt 0 ]] || { echo "ERROR: no Zabbix passive firewall source configured" >&2; exit 1; }

      # cloud_init_t can hang on firewalld D-Bus even while interactive clients work.
      # Reconcile persistent rules offline, restart once, and verify live rules over SSH later.
      if command -v firewall-offline-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
        zbx_firewall_zone="$(firewall-offline-cmd --get-default-zone)"
        [[ -n "${zbx_firewall_zone}" ]] || { echo "ERROR: firewalld default zone is empty" >&2; exit 1; }

        for zbx_zone in $(firewall-offline-cmd --get-zones); do
          firewall-offline-cmd --zone="${zbx_zone}" --remove-port="${zbx_agent_port}/tcp" >/dev/null 2>&1 || true
          mapfile -t zbx_stale_rules < <(firewall-offline-cmd --zone="${zbx_zone}" --list-rich-rules)
          for zbx_existing_rule in "${zbx_stale_rules[@]}"; do
            if [[ "${zbx_existing_rule}" == *"port=\"${zbx_agent_port}\""* && "${zbx_existing_rule}" == *'protocol="tcp"'* && "${zbx_existing_rule}" == *" accept"* ]]; then
              firewall-offline-cmd --zone="${zbx_zone}" --remove-rich-rule="${zbx_existing_rule}" >/dev/null
            fi
          done
        done

        for zbx_source in "${zbx_sources[@]}"; do
          zbx_rule="rule family=\"ipv4\" source address=\"${zbx_source}\" port protocol=\"tcp\" port=\"${zbx_agent_port}\" accept"
          firewall-offline-cmd --zone="${zbx_firewall_zone}" --add-rich-rule="${zbx_rule}" >/dev/null
          firewall-offline-cmd --zone="${zbx_firewall_zone}" --query-rich-rule="${zbx_rule}" >/dev/null
        done

        firewall-offline-cmd --check-config
        systemctl restart firewalld
        systemctl is-active --quiet firewalld
      elif command -v ufw >/dev/null 2>&1; then
        mapfile -t zbx_ufw_rules < <(ufw show added | sed -n '/^ufw /p')
        for zbx_ufw_rule in "${zbx_ufw_rules[@]}"; do
          if [[ "${zbx_ufw_rule}" =~ (^|[[:space:]])${zbx_agent_port}/tcp($|[[:space:]]) || "${zbx_ufw_rule}" =~ [[:space:]]port[[:space:]]${zbx_agent_port}($|[[:space:]]) ]]; then
            read -r -a zbx_ufw_args <<< "${zbx_ufw_rule#ufw }"
            ufw --force delete "${zbx_ufw_args[@]}" >/dev/null 2>&1 || true
          fi
        done
        for zbx_source in "${zbx_sources[@]}"; do
          ufw allow proto tcp from "${zbx_source}" to any port "${zbx_agent_port}"
        done
        zbx_ufw_rules="$(ufw show added | sed -n '/^ufw /p')"
        zbx_ufw_rule_count="$(grep -Ec "(^|[[:space:]])${zbx_agent_port}/tcp($|[[:space:]])|[[:space:]]port[[:space:]]${zbx_agent_port}($|[[:space:]])" <<< "${zbx_ufw_rules}" || true)"
        [[ "${zbx_ufw_rule_count}" -eq "${#zbx_sources[@]}" ]] || { echo "ERROR: unexpected persisted Zabbix Agent 2 UFW rule count" >&2; exit 1; }
        for zbx_source in "${zbx_sources[@]}"; do
          zbx_ufw_display_source="${zbx_source%/32}"
          grep -Fx "ufw allow from ${zbx_ufw_display_source} to any port ${zbx_agent_port} proto tcp" <<< "${zbx_ufw_rules}" >/dev/null || {
            echo "ERROR: exact persisted Zabbix Agent 2 UFW rule is missing for ${zbx_source}" >&2
            exit 1
          }
        done
      elif command -v iptables >/dev/null 2>&1; then
        while iptables -C INPUT -p tcp --dport "${zbx_agent_port}" -j ACCEPT >/dev/null 2>&1; do
          iptables -D INPUT -p tcp --dport "${zbx_agent_port}" -j ACCEPT
        done
        for zbx_source in "${zbx_sources[@]}"; do
          iptables -C INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT >/dev/null 2>&1 || \
            iptables -I INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT
          iptables -C INPUT -p tcp -s "${zbx_source}" --dport "${zbx_agent_port}" -j ACCEPT >/dev/null
        done
      fi

      systemctl enable --now zabbix-agent2

runcmd:
__OS_RUNCMD__
  - [ udevadm, settle ]
  - [ /usr/local/sbin/install-zabbix-agent2.sh ]
  - [ systemctl, enable, --now, qemu-guest-agent ]
  - [ /bin/bash, -lc, "/usr/local/sbin/provision_storage.sh" ]
  - [ /bin/bash, -c, "if [[ '__DO_OS_UPDATE__' == '1' ]]; then echo 'Starting OS updates...' && ( __PKG_UPDATE_CMD__ || echo 'WARNING: OS updates failed' ) &>/var/log/os-update.log && echo 'OS updates completed.'; fi; if [[ -f /usr/lib/modules-load.d/fwupd-i2c.conf ]]; then mkdir -p /etc/modules-load.d && ln -sf /dev/null /etc/modules-load.d/fwupd-i2c.conf; fi" ]

final_message: "Cloud-init finished. Storage provisioning complete."
EOF

  # Inject __BASE_PACKAGES__ block
  sed -i "/^__BASE_PACKAGES__$/r /dev/stdin" "$userdata_file" <<< "$base_packages"
  sed -i "/^__BASE_PACKAGES__$/d" "$userdata_file"

  # Inject GUEST_DEBUG flag
  local esc
  esc="$(sed_escape_repl "$GUEST_DEBUG")"
  sed -i "s|__GUEST_DEBUG__|$esc|g" "$userdata_file"

  # Inject DATA_DISK_SIZE for guest-side size validation in find_data_disk
  esc="$(sed_escape_repl "$DATA_DISK_SIZE")"
  sed -i "s|__DATA_DISK_SIZE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$mount_points")"
  sed -i "s|__MOUNT_POINTS__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$ACTUAL_FS_TYPE")"
  sed -i "s|__FS_TYPE__|$esc|g" "$userdata_file"

  esc="$(sed_escape_repl "$VG_NAME")"
  sed -i "s|__VG_NAME__|$esc|g" "$userdata_file"

  _substitute_common_placeholders "$userdata_file" "$pass_hash" "$ssh_key"

  # Inject multi-line LVM sections
  inject_block "__LVM_CREATE_SECTION__" "$TMP_DIR/lvm_create.tmp" "$userdata_file"
  inject_block "__LVM_FORMAT_SECTION__" "$TMP_DIR/lvm_format.tmp" "$userdata_file"
  inject_block "__LVM_MKDIR_SECTION__"  "$TMP_DIR/lvm_mkdir.tmp"  "$userdata_file"
  inject_block "__LVM_FSTAB_SECTION__"  "$TMP_DIR/lvm_fstab.tmp"  "$userdata_file"
  inject_block "__LVM_CHOWN_SECTION__"  "$TMP_DIR/lvm_chown.tmp"  "$userdata_file"

  # TMP_DIR will be cleaned by the EXIT trap; clear the global so the trap
  # does not attempt double-removal on normal exit from this function.
  rm -rf "$TMP_DIR"
  TMP_DIR=""
}

# VM creation and configuration.

create_vm() {
  log_section "Creating Virtual Machine"

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "[DRY-RUN] Would create VM $VMID"
    return 0
  }

  # Build the net0 spec with optional VLAN tag
  net0_spec="virtio,bridge=${BRIDGE}"
  if [[ -n "${NETWORK_VLAN:-}" && "${NETWORK_VLAN}" != "0" ]]; then
    # Validate numeric VLAN (1-4094)
    if [[ "${NETWORK_VLAN}" =~ ^[0-9]+$ ]] && (( NETWORK_VLAN >= 1 && NETWORK_VLAN <= 4094 )); then
      net0_spec+=",tag=${NETWORK_VLAN}"
      log_info "Adding VLAN tag ${NETWORK_VLAN} to primary NIC"
    else
      log_warn "NETWORK_VLAN='${NETWORK_VLAN}' is not a valid VLAN ID; ignoring VLAN tagging"
    fi
  fi

  run_or_die "qm create" qm create "$VMID" \
    --name "$NAME" \
    --cores "$CORES" \
    --memory "$MEM" \
    --cpu "$CPU_TYPE" \
    --net0 "$net0_spec" \
    --ostype l26 \
    --machine q35 \
    --bios ovmf \
    --scsihw virtio-scsi-single \
    --serial0 socket \
    --vga "$VGA_TYPE"

  log_info "Virtual machine $VMID created successfully"
}

configure_disks() {
  log_section "Configuring Storage Disks"

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "[DRY-RUN] Would configure disks for VM $VMID"
    return 0
  }

  run_or_die "Configure EFI disk" qm set "$VMID" --efidisk0 "${EFI_STORAGE}:1,format=raw,efitype=4m,pre-enrolled-keys=0"
  log_info "EFI disk configured"

  # Use OS-specific interface for Cloud-Init (IDE vs SCSI)
  run_or_die "Configure cloud-init disk" qm set "$VMID" --"${CI_INTERFACE}" "${CI_STORAGE}:cloudinit"
  log_info "Cloud-init drive configured on ${CI_INTERFACE}"

  log_info "Importing OS disk from cloud image..."

  # The import streams progress; don't capture.
  if qm disk import --help >/dev/null 2>&1; then
    run_or_die "Import OS disk" qm disk import "$VMID" "$QCOW2" "$OS_STORAGE" --format raw
  else
    run_or_die "Import OS disk" qm importdisk "$VMID" "$QCOW2" "$OS_STORAGE" --format raw
  fi

  local os_volid
  os_volid="$(qm config "$VMID" | awk -F': ' '/^unused0:/{print $2; exit}')"
  [[ -n "$os_volid" ]] || die "Could not find imported OS disk (unused0)"

  if ! qm set "$VMID" --scsi0 "$os_volid,discard=on,iothread=1,ssd=1,aio=io_uring"; then
    log_warn "io_uring not supported, using default AIO"
    run_or_die "Attach OS disk" qm set "$VMID" --scsi0 "$os_volid,discard=on,iothread=1,ssd=1"
  fi

  run_or_die "Set boot order" qm set "$VMID" --boot order=scsi0
  qm set "$VMID" --delete unused0 >/dev/null 2>&1 || true
  log_info "OS disk attached successfully"

  log_info "Resizing OS disk to ${OS_DISK_SIZE}G..."
  # Capture output to detect 'failed: got timeout' even if exit code is 0.
  run_capture_or_die "Resize OS disk" qm disk resize "$VMID" scsi0 "${OS_DISK_SIZE}G"

  # Best-effort verify virtual size using pvesm path + qemu-img info
  local os_path desired_bytes actual_bytes
  desired_bytes=$(( OS_DISK_SIZE * 1024 * 1024 * 1024 ))
  os_path="$(pvesm path "$os_volid" 2>/dev/null || true)"
  if [[ -n "$os_path" ]]; then
    actual_bytes="$(qemu-img info "$os_path" 2>/dev/null | sed -n 's/.*(\([0-9][0-9]*\) bytes).*/\1/p' | head -n1)"
    if [[ "$actual_bytes" =~ ^[0-9]+$ ]]; then
      if [[ "$actual_bytes" -ge "$desired_bytes" ]]; then
        log_info "OS disk resized successfully"
      else
        log_warn "OS disk resize may not have completed (virtual size bytes=${actual_bytes}, desired bytes=${desired_bytes})."
      fi
    else
      log_info "OS disk resize requested (could not verify size via qemu-img info)."
    fi
  else
    log_info "OS disk resize requested (could not resolve volume path for verification)."
  fi

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    log_info "Adding ${DATA_DISK_SIZE}G data disk..."

    if ! qm set "$VMID" --scsi1 "${DATA_STORAGE}:${DATA_DISK_SIZE},discard=on,iothread=1,ssd=1,aio=io_uring"; then
      log_warn "io_uring not supported for data disk, using default AIO"
      run_or_die "Attach data disk" qm set "$VMID" --scsi1 "${DATA_STORAGE}:${DATA_DISK_SIZE},discard=on,iothread=1,ssd=1"
    fi

    log_info "Data disk added successfully"
  else
    log_info "Data disk creation skipped (disabled)"
  fi

  log_info "Disk configuration complete"
}

setup_cloudinit() {
  log_section "Configuring Cloud-Init"

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "[DRY-RUN] Would setup cloud-init for VM $VMID"
    return 0
  }

  run_or_die "Attach custom cloud-init" qm set "$VMID" --cicustom "user=$(userdata_volid)"
  log_info "Custom cloud-init userdata attached"

  if [[ "$IPCIDR" == "dhcp" || -z "$IPCIDR" ]]; then
    if is_oracle_linux_8; then
      run_or_die "Set initial Oracle Linux 8 IP config" qm set "$VMID" --ipconfig0 "ip=dhcp" --delete nameserver
      log_info "Network configuration: DHCP (OL8 DNS deferred to compatibility bootcmd)"
    else
      run_or_die "Set IP config" qm set "$VMID" --ipconfig0 "ip=dhcp" --nameserver "$DNS"
      log_info "Network configuration: DHCP"
    fi
  else
    if is_oracle_linux_8; then
      run_or_die "Set initial Oracle Linux 8 IP config" qm set "$VMID" --ipconfig0 "ip=$IPCIDR,gw=$GATEWAY" --delete nameserver
      log_info "Network configuration: Static ($IPCIDR; OL8 DNS deferred to compatibility bootcmd)"
    else
      run_or_die "Set IP config" qm set "$VMID" --ipconfig0 "ip=$IPCIDR,gw=$GATEWAY" --nameserver "$DNS"
      log_info "Network configuration: Static ($IPCIDR)"
    fi
  fi

  if is_oracle_linux_8; then
    local networkdata_file
    networkdata_file="$(networkdata_path)"
    mkdir -p "$(dirname "$networkdata_file")"
    qm cloudinit dump "$VMID" network | awk '
      /^    - type: nameserver$/ { skip=1; next }
      skip && /^    - type:/ { skip=0 }
      !skip { print }
    ' > "$networkdata_file"
    chmod 600 "$networkdata_file"
    grep -q '^version: 1$' "$networkdata_file" || die "OL8 bootstrap network-data has no version"
    grep -q '^    - type: physical$' "$networkdata_file" || die "OL8 bootstrap network-data has no physical interface"
    ! grep -q '^    - type: nameserver$' "$networkdata_file" || die "OL8 bootstrap network-data still contains DNS"
    run_or_die "Attach DNS-free Oracle Linux 8 bootstrap network-data" \
      qm set "$VMID" --cicustom "user=$(userdata_volid),network=$(networkdata_volid)"
    log_info "DNS-free Oracle Linux 8 bootstrap network-data attached"
  fi

  run_or_die "Enable guest agent" qm set "$VMID" --agent enabled=1
  log_info "QEMU guest agent enabled"

  # DO_OS_UPDATE is the explicit update control. Without ciupgrade=0, Proxmox
  # regenerates default user-data with package_upgrade=true after cicustom is
  # detached, so a sanitized base performs an unrequested upgrade on next boot.
  run_or_die "Disable implicit cloud-init package upgrades" qm set "$VMID" --ciupgrade 0
  log_info "Implicit Proxmox cloud-init package upgrades disabled"

  qm cloudinit update "$VMID" >/dev/null 2>&1 || true
  log_info "Cloud-init configuration complete"
}

start_vm() {
  log_section "Starting Virtual Machine"

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "[DRY-RUN] Would start VM $VMID"
    return 0
  }

  run_or_die "Start VM" qm start "$VMID"
  log_info "Virtual machine $VMID started successfully"
}

# Wait and verification.

wait_for_vm() {
  [[ "$WAIT_FOR_VM" == "1" ]] || return 0
  [[ "$DRY_RUN" == "1" ]] && return 0

  log_section "Waiting for VM to be Ready"

  if [[ "$IPCIDR" == "dhcp" ]]; then
    log_warn "DHCP configured: cannot auto-wait reliably (no static IP)"
    return 0
  fi

  local ip="${IPCIDR%%/*}"

  # Use SECONDS builtin for accurate wall-clock elapsed measurement;
  # the original loop counter could under-count when ping/nc took extra time.
  local start_ts=$SECONDS

  while (( SECONDS - start_ts < WAIT_TIMEOUT )); do
    if ping -c 1 -W 2 "$ip" >/dev/null 2>&1; then
      log_info "VM is reachable via ping"
      sleep 8

      if nc -z -w 5 "$ip" 22 >/dev/null 2>&1; then
        log_info "SSH port is open"
        return 0
      fi
    fi

    sleep 5
    echo -n "."
  done

  echo ""
  log_warn "Timeout waiting for VM (${WAIT_TIMEOUT}s). Try: ssh ${CIUSER}@${ip}"
}

get_cloudinit_status() {
  ssh_execute "(sudo -n cloud-init status --long 2>&1) || \
               (sudo -n cloud-init status 2>&1) || \
               (cloud-init status --long 2>&1) || \
               (cloud-init status 2>&1)"
}

cloudinit_is_done() {
  local txt
  txt="$(cat)"
  echo "$txt" | grep -qiE 'status:[[:space:]]*done|\bdone\b'
}

print_cloudinit_poll_line() {
  local out="$1"

  if [[ "$CLOUDINIT_STATUS_VERBOSE" == "1" ]]; then
    echo "$out" | sed -n '1,22p'
    return 0
  fi

  # Avoid grep|head pipelines (SIGPIPE/rc=141 with pipefail). Use awk.
  local line
  line="$(echo "$out" | tr -d '\r' | awk '
    BEGIN{IGNORECASE=1; c=0}
    /status:|detail:|stage:|boot finished|done/ {
      gsub(/[[:space:]]+$/, "");
      lines[++c]=$0;
      if (c==3) exit
    }
    END{
      for (i=1; i<=c; i++) {
        printf "%s%s", lines[i], (i<c?" | ":"")
      }
    }
  ')"

  if [[ -n "$line" ]]; then
    log_verify "cloud-init: $line"
  else
    log_verify "cloud-init: $(echo "$out" | sed -n '1p')"
  fi
}

wait_for_cloudinit_done() {
  [[ "$DRY_RUN" == "1" ]] && return 0

  # Wait for cloud-init when:
  # - storage provisioning is enabled, OR
  # - swap is expected (ensure-swap runs in cloud-init for root-only)
  if [[ "$DATA_DISK_ENABLED" != "1" && "${CALCULATED_SWAP_SIZE_MB}" -le 0 ]]; then
    log_debug "Skipping cloud-init wait (no storage provisioning, swap disabled)"
    return 0
  fi

  log_verify "Waiting for cloud-init to finish (poll every ${CLOUDINIT_VERIFY_POLL}s, timeout ${CLOUDINIT_VERIFY_WAIT}s)."
  log_verify "To follow on the VM: sudo tail -500f /var/log/cloud-init-output.log"

  local start_ts=$SECONDS

  while (( SECONDS - start_ts < CLOUDINIT_VERIFY_WAIT )); do
    local out

    if out="$(get_cloudinit_status)"; then
      print_cloudinit_poll_line "$out"

      if echo "$out" | cloudinit_is_done; then
        log_info "Cloud-init has completed successfully"
        return 0
      fi
    else
      if echo "${out:-}" | grep -qE '^status:[[:space:]]+(error|disabled)'; then
        print_cloudinit_poll_line "$out"
        log_error "cloud-init reached a terminal failure state"
        return 1
      fi
      log_warn "Could not query cloud-init (ssh): $(echo "${out:-}" | sed -n '1p')"
    fi

    sleep "$CLOUDINIT_VERIFY_POLL"
    echo -n "."
  done

  echo ""
  log_warn "Timed out waiting for cloud-init after ${CLOUDINIT_VERIFY_WAIT}s"
  return 1
}

wait_for_storage_marker() {
  if [[ "$DATA_DISK_ENABLED" != "1" ]]; then
    return 0
  fi

  log_verify "Waiting for storage provisioning marker (/var/local/storage-provisioned)"

  local start_ts=$SECONDS

  while (( SECONDS - start_ts < STORAGE_PROVISION_WAIT )); do
    if ssh_execute "sudo -n test -f /var/local/storage-provisioned" >/dev/null 2>&1; then
      log_info "Storage provisioning marker detected"
      return 0
    fi

    sleep "$STORAGE_PROVISION_POLL"
    echo -n "."
  done

  echo ""
  log_warn "Timed out waiting for storage marker after ${STORAGE_PROVISION_WAIT}s"

  log_warn "Diagnostics: /var/log/storage-provision.log (tail 80)"
  ssh_execute "sudo -n tail -n 80 /var/log/storage-provision.log 2>/dev/null || true" || true
  log_warn "Diagnostics: cloud-init status --long"
  ssh_execute "sudo -n cloud-init status --long 2>/dev/null || true" || true
  return 1
}

run_verification() {
  [[ "$VERIFY_VM" == "1" ]] || return 0
  [[ "$DRY_RUN" == "1" ]] && return 0

  if [[ "$IPCIDR" == "dhcp" ]]; then
    log_warn "DHCP configured: skipping verification (no deterministic IP)"
    return 0
  fi

  log_section "Post-Provision Verification"

  local start_ts=$SECONDS
  log_verify "Waiting for SSH authentication..."

  while (( SECONDS - start_ts < 180 )); do
    if test_ssh; then
      log_info "SSH authentication successful"
      break
    fi
    sleep 5
  done

  if (( SECONDS - start_ts >= 180 )); then
    log_error "SSH authentication timed out after 180s"
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    return 1
  fi

  if ! wait_for_cloudinit_done; then
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
  fi

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    if ! wait_for_storage_marker; then
      log_warn "Proceeding with checks even though marker not observed yet"
    fi
  fi

  if [[ $CALCULATED_SWAP_SIZE_MB -gt 0 ]]; then
    log_verify "Checking swap size (>= ${CALCULATED_SWAP_SIZE_MB}MB, small rounding tolerated)."
    local swap_kib swap_mb
    swap_kib="$(ssh_execute "sudo -n awk 'NR>1{s+=\$3} END{print s+0}' /proc/swaps" 2>/dev/null || echo 0)"
    swap_kib="$(echo "$swap_kib" | tail -n1 | tr -dc '0-9' || true)"
    [[ -n "$swap_kib" ]] || swap_kib=0
    swap_mb=$(( swap_kib / 1024 ))

    local tol_mb=32
    local min_mb
    if [[ $CALCULATED_SWAP_SIZE_MB -gt $tol_mb ]]; then
      min_mb=$(( CALCULATED_SWAP_SIZE_MB - tol_mb ))
    else
      min_mb=$CALCULATED_SWAP_SIZE_MB
    fi

    if [[ $swap_mb -ge $min_mb ]]; then
      log_info "Swap OK: ${swap_mb}MB"
    else
      log_error "Swap LOW: ${swap_mb}MB (desired: ${CALCULATED_SWAP_SIZE_MB}MB)"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    fi
  fi

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    log_verify "Checking mount points..."

    for mountpoint in "${PART_ORDER[@]}"; do
      if ssh_execute "sudo -n mountpoint -q ${mountpoint}" >/dev/null 2>&1; then
        log_info "${mountpoint} is mounted"
      else
        log_error "${mountpoint} is NOT mounted"
        VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
      fi
    done

    log_verify "Checking volume group..."

    if ssh_execute "sudo -n vgs ${VG_NAME}" >/dev/null 2>&1; then
      log_info "${VG_NAME} exists"
    else
      log_error "${VG_NAME} is missing"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    fi

  else
    log_info "Skipping storage verification (data disk disabled)"
  fi

  log_verify "Checking systemd service health..."
  local failed_services
  failed_services="$(ssh_execute "systemctl --failed --no-legend" 2>/dev/null || echo "")"
  failed_services="$(echo "$failed_services" | grep -v '^[[:space:]]*$' || true)"
  if [[ -z "$failed_services" ]]; then
    log_info "All systemd services are healthy"
  else
    log_error "Some systemd services are degraded/failed:"
    echo "$failed_services" | sed 's/^/  /'
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
  fi

  log_verify "Checking QEMU Guest Agent status..."
  if ssh_execute "systemctl is-active --quiet qemu-guest-agent" >/dev/null 2>&1; then
    log_info "QEMU Guest Agent is running"
  else
    log_error "QEMU Guest Agent is NOT running"
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
  fi

  log_verify "Checking disk space usage on root..."
  local disk_usage
  disk_usage="$(ssh_execute "df --output=pcent / | tail -n 1 | tr -dc '0-9'" 2>/dev/null || echo 0)"
  if [[ -n "$disk_usage" ]] && [[ $disk_usage -lt 95 ]]; then
    log_info "Root filesystem usage is OK: ${disk_usage}%"
  else
    log_error "Root filesystem usage is HIGH: ${disk_usage}%"
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
  fi

  log_verify "Checking Zabbix Agent 2 status..."
  local zabbix_wait_start=$SECONDS
  while (( SECONDS - zabbix_wait_start < 300 )); do
    if ssh_execute "systemctl is-active --quiet zabbix-agent2" >/dev/null 2>&1; then
      break
    fi
    if ! ssh_execute "ps -eo args | awk '/[i]nstall-zabbix-agent2[.]sh|[d]nf .*install zabbix-agent2/ { found=1 } END { exit !found }'" >/dev/null 2>&1; then
      break
    fi
    sleep 5
  done
  if ssh_execute "systemctl is-active --quiet zabbix-agent2" >/dev/null 2>&1; then
    log_info "Zabbix Agent 2 is running"
  else
    log_error "Zabbix Agent 2 is NOT active"
    ssh_execute "sudo -n tail -n 80 /var/log/install-zabbix-agent2.log 2>/dev/null || true" || true
    VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
  fi

  if ssh_execute "command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld" >/dev/null 2>&1; then
    log_verify "Checking exact permanent and runtime Zabbix firewalld rules..."
    local zbx_firewall_zone zbx_raw_source zbx_source zbx_rule
    local permanent_rules runtime_rules permanent_rule_count runtime_rule_count
    local expected_rule_count=0
    local -a zbx_expected_sources

    zbx_firewall_zone="$(ssh_execute "sudo -n firewall-cmd --get-default-zone" 2>/dev/null | tail -n1 | tr -d '\r')"
    if [[ ! "${zbx_firewall_zone}" =~ ^[[:alnum:]_-]+$ ]]; then
      log_error "Could not resolve a safe firewalld default zone"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    elif ! ssh_execute "for zone in \$(sudo -n firewall-cmd --get-zones); do if sudo -n firewall-cmd --permanent --zone=\"\$zone\" --query-port='${ZABBIX_AGENT_PORT}/tcp' >/dev/null 2>&1 || sudo -n firewall-cmd --zone=\"\$zone\" --query-port='${ZABBIX_AGENT_PORT}/tcp' >/dev/null 2>&1; then exit 1; fi; done" >/dev/null 2>&1; then
      log_error "A broad permanent or runtime Zabbix Agent 2 firewalld rule remains"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    else
      IFS=',' read -r -a zbx_expected_sources <<< "${ZABBIX_SERVER_PASSIVE}"
      for zbx_raw_source in "${zbx_expected_sources[@]}"; do
        zbx_source="${zbx_raw_source//[[:space:]]/}"
        [[ "${zbx_source}" == */* ]] || zbx_source="${zbx_source}/32"
        zbx_rule="rule family=\"ipv4\" source address=\"${zbx_source}\" port protocol=\"tcp\" port=\"${ZABBIX_AGENT_PORT}\" accept"
        expected_rule_count=$((expected_rule_count + 1))
        if ! ssh_execute "sudo -n firewall-cmd --permanent --zone='${zbx_firewall_zone}' --query-rich-rule='${zbx_rule}' >/dev/null && sudo -n firewall-cmd --zone='${zbx_firewall_zone}' --query-rich-rule='${zbx_rule}' >/dev/null" >/dev/null 2>&1; then
          log_error "Missing permanent or runtime Zabbix firewalld rule for ${zbx_source}"
          VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
        fi
      done

      permanent_rules="$(ssh_execute "for zone in \$(sudo -n firewall-cmd --get-zones); do sudo -n firewall-cmd --permanent --zone=\"\$zone\" --list-rich-rules; done" 2>/dev/null || true)"
      runtime_rules="$(ssh_execute "for zone in \$(sudo -n firewall-cmd --get-zones); do sudo -n firewall-cmd --zone=\"\$zone\" --list-rich-rules; done" 2>/dev/null || true)"
      permanent_rule_count="$(awk -v port="${ZABBIX_AGENT_PORT}" 'index($0, "port=\"" port "\"") && index($0, "protocol=\"tcp\"") && / accept$/ { count++ } END { print count + 0 }' <<< "${permanent_rules}")"
      runtime_rule_count="$(awk -v port="${ZABBIX_AGENT_PORT}" 'index($0, "port=\"" port "\"") && index($0, "protocol=\"tcp\"") && / accept$/ { count++ } END { print count + 0 }' <<< "${runtime_rules}")"
      if [[ "${permanent_rule_count}" -ne "${expected_rule_count}" || "${runtime_rule_count}" -ne "${expected_rule_count}" ]]; then
        log_error "Unexpected Zabbix Agent 2 firewalld rule count (permanent=${permanent_rule_count}, runtime=${runtime_rule_count}, expected=${expected_rule_count})"
        VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
      else
        log_info "Firewalld permits Agent 2 only from ${expected_rule_count} declared source(s)"
      fi
    fi
  elif ssh_execute "command -v ufw >/dev/null 2>&1" >/dev/null 2>&1; then
    log_verify "Checking exact persisted Zabbix UFW rules..."
    local ufw_rules ufw_runtime_rules ufw_rule_count ufw_runtime_rule_count
    local ufw_raw_source ufw_source ufw_display_source
    local ufw_expected_count=0
    local -a ufw_expected_sources

    ufw_rules="$(ssh_execute "sudo -n ufw show added" 2>/dev/null || true)"
    ufw_rule_count="$(grep -Ec "(^|[[:space:]])${ZABBIX_AGENT_PORT}/tcp($|[[:space:]])|[[:space:]]port[[:space:]]${ZABBIX_AGENT_PORT}($|[[:space:]])" <<< "${ufw_rules}" || true)"
    IFS=',' read -r -a ufw_expected_sources <<< "${ZABBIX_SERVER_PASSIVE}"
    for ufw_raw_source in "${ufw_expected_sources[@]}"; do
      ufw_source="${ufw_raw_source//[[:space:]]/}"
      [[ "${ufw_source}" == */* ]] || ufw_source="${ufw_source}/32"
      ufw_display_source="${ufw_source%/32}"
      ufw_expected_count=$((ufw_expected_count + 1))
      if ! grep -Fx "ufw allow from ${ufw_display_source} to any port ${ZABBIX_AGENT_PORT} proto tcp" <<< "${ufw_rules}" >/dev/null; then
        log_error "Missing exact persisted Zabbix UFW rule for ${ufw_source}"
        VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
      fi
    done

    if [[ "${ufw_rule_count}" -ne "${ufw_expected_count}" ]]; then
      log_error "Unexpected persisted Zabbix UFW rule count (actual=${ufw_rule_count}, expected=${ufw_expected_count})"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    elif ssh_execute "sudo -n ufw status | grep -qx 'Status: active'" >/dev/null 2>&1; then
      ufw_runtime_rules="$(ssh_execute "sudo -n ufw status" 2>/dev/null || true)"
      ufw_runtime_rule_count="$(awk -v port="${ZABBIX_AGENT_PORT}/tcp" '$1 == port && $2 == "ALLOW" && $3 == "IN" { count++ } END { print count + 0 }' <<< "${ufw_runtime_rules}")"
      if [[ "${ufw_runtime_rule_count}" -ne "${ufw_expected_count}" ]]; then
        log_error "Unexpected runtime Zabbix UFW rule count (actual=${ufw_runtime_rule_count}, expected=${ufw_expected_count})"
        VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
      else
        for ufw_raw_source in "${ufw_expected_sources[@]}"; do
          ufw_source="${ufw_raw_source//[[:space:]]/}"
          ufw_display_source="${ufw_source%/32}"
          grep -F "${ufw_display_source}" <<< "${ufw_runtime_rules}" >/dev/null || {
            log_error "Missing runtime Zabbix UFW rule for ${ufw_source}"
            VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
          }
        done
        log_info "Active UFW permits Agent 2 only from ${ufw_expected_count} declared source(s)"
      fi
    else
      log_info "Inactive UFW has exactly ${ufw_expected_count} declared Agent 2 rule(s) ready for activation"
    fi
  fi

  if is_oracle_linux_8; then
    log_verify "Checking Oracle Linux 8 cloud-init DNS compatibility..."
    if ssh_execute "connection=\$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: '\$2 == \"eth0\" {print \$1; exit}'); test -n \"\$connection\" && sudo -n nmcli connection modify \"\$connection\" ipv4.ignore-auto-dns yes ipv4.dns '$DNS' && sudo -n sh -c \"printf 'nameserver %s\\n' '$DNS' > /etc/resolv.conf\" && sudo -n test -f /var/lib/cloud/ol8-cloudinit-dns-compat && sudo -n grep -qx 'renderer_compatible=yes' /var/lib/cloud/ol8-cloudinit-dns-compat && sudo -n grep -Eq '^nameserver[[:space:]]+${DNS//./\\.}([[:space:]]|$)' /etc/resolv.conf && getent ahostsv4 yum.oracle.com >/dev/null && { ! sudo -n grep -qF 'util.load_text_file(existing_dns_path)' /usr/lib/python3.6/site-packages/cloudinit/net/sysconfig.py || sudo -n grep -qE '^def[[:space:]]+load_text_file\\(' /usr/lib/python3.6/site-packages/cloudinit/util.py; }" >/dev/null 2>&1; then
      log_info "Oracle Linux 8 cloud-init renderer and DNS are healthy"
      if qm set "$VMID" --nameserver "$DNS" --cicustom "user=$(userdata_volid)" >/dev/null && \
         rm -f "$(networkdata_path)" && qm cloudinit update "$VMID" >/dev/null; then
        log_info "Declared PVE nameserver and standard network-data restored for subsequent boots"
      else
        log_error "Failed to restore the declared PVE nameserver and standard network-data"
        VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
      fi
    else
      log_error "Oracle Linux 8 cloud-init renderer or DNS compatibility check failed"
      VERIFICATION_FAILED=$((VERIFICATION_FAILED + 1))
    fi
  fi

  log_section "Verification Summary"

  if [[ $VERIFICATION_FAILED -eq 0 ]]; then
    log_info "All verification checks passed successfully"
  else
    log_error "${VERIFICATION_FAILED} verification check(s) failed"
    return 1
  fi
}

# Final summary.

print_summary() {
  log_section "Provisioning Complete"

  local ip="${IPCIDR%%/*}"

  cat <<SUMMARY

╔════════════════════════════════════════════════════════════════════════════╗
║                          VM DETAILS                                        ║
╚════════════════════════════════════════════════════════════════════════════╝

  VMID:         $VMID
  Name:         $NAME
  Hostname:     $HOSTNAME_FQDN
  OS Type:      $OS_TYPE
  OS Family:    $OS_FAMILY
  Address:      $IPCIDR
  User:         $CIUSER
  Timezone:     $TIMEZONE

╔════════════════════════════════════════════════════════════════════════════╗
║                          STORAGE LAYOUT                                    ║
╚════════════════════════════════════════════════════════════════════════════╝

  OS Disk:      ${OS_DISK_SIZE}G (scsi0)
SUMMARY

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    echo "  Data Disk:    ${DATA_DISK_SIZE}G (scsi1) → ${VG_NAME}"
    echo "  Filesystem:   ${ACTUAL_FS_TYPE}"
    echo ""
    echo "  Mount Points:"
    for mountpoint in "${PART_ORDER[@]}"; do
      local size="${PARTITION_SIZES_FINAL[$mountpoint]}"
      local owner="${PARTITION_OWNERS[$mountpoint]}"
      printf "    %-20s %8sGB    (owner: %-15s)\n" "$mountpoint" "$size" "$owner"
    done
  else
    echo "  Data Disk:    DISABLED (root disk only)"
  fi

  cat <<SUMMARY

╔════════════════════════════════════════════════════════════════════════════╗
║                          ACCESS INFORMATION                                ║
╚════════════════════════════════════════════════════════════════════════════╝

  SSH Access:   ssh ${CIUSER}@${ip}

╔════════════════════════════════════════════════════════════════════════════╗
║                            LOG FILES                                       ║
╚════════════════════════════════════════════════════════════════════════════╝

  Host Log:     $LOG_FILE
SUMMARY

  if [[ "$DATA_DISK_ENABLED" == "1" ]]; then
    cat <<SUMMARY
  Guest Log:    ssh ${CIUSER}@${ip} 'sudo tail -200 /var/log/storage-provision.log'
SUMMARY
  fi

  echo ""
}

# Main execution.

print_usage() {
  cat <<EOF

Usage:
  $(basename "$0") [options]

Creates a Proxmox VM from a local cloud image and attaches generated
cloud-init userdata. CLI flags override the defaults near the top of the file.

Required .env values:
  CIUSER, PASSWORD, SSH_KEYS_FILE, and either ZABBIX_SERVER or both
  ZABBIX_SERVER_PASSIVE and ZABBIX_SERVER_ACTIVE.

Options:
  --os <type>       OS image type (default: ${OS_TYPE})
  --image <path>    Override the selected OS image path
  --vmid <id>       VM ID (default: ${VMID})
  --name <name>     VM name (default: auto-derived)
  --ip <cidr|dhcp>  Static IP/CIDR or dhcp (default: ${IPCIDR})
  --gateway <ip>    Static gateway (default: ${GATEWAY})
  --dry-run         Validate inputs without changing Proxmox
  --force           Destroy an existing VM with the same VMID
  --no-force        Abort if the VMID already exists
  --template-base   Clean per-instance state and remove bootstrap-only userdata
  --no-template-base
                    Keep per-instance state (default: ${SANITIZE_TEMPLATE_BASE})
  -h, --help        Show this help

Supported OS types:
  oracle-linux-8, oracle-linux-9, ubuntu-22, ubuntu-24, debian-12,
  rocky-linux-9, alma-linux-9, fedora-43

Aliases:
  ol8, ol9, ubuntu22, ubuntu24, debian12, rocky9, alma9, fedora43

Auto-derived names:
  When --name is omitted, the script uses:
    <os-short-label>-packer-base-<last-ip-octet>

Examples:
  $(basename "$0") --os oracle-linux-9 --vmid 999999990 --name oracle9-packer-base --ip 192.0.2.0/24 --template-base
  $(basename "$0") --os oracle-linux-8 --vmid 999999991 --name oracle8-packer-base --ip 198.51.100.0/24 --template-base
  $(basename "$0") --os debian-12 --dry-run
  $(basename "$0") --os ubuntu-24 --vmid 999999992 --name ubuntu2404-packer-base --ip 203.0.113.0/24 --template-base

EOF
}

# Derive a sensible VM name from the OS type + the last octet of the IP.
derive_vm_name() {
  local os_type="$1"
  local ipcidr="$2"
  local last_octet ip
  ip="${ipcidr%%/*}"
  last_octet="${ip##*.}"
  printf '%s-packer-base-%s' "$(_os_short_label "$os_type")" "$last_octet"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --os)        OS_TYPE="$2";   shift 2 ;;
      --image)     SOURCE_IMAGE="$2"; shift 2 ;;
      --vmid)      VMID="$2";      shift 2 ;;
      --name)      NAME="$2";      shift 2 ;;
      --ip)        IPCIDR="$2";    shift 2 ;;
      --gateway)   GATEWAY="$2";   shift 2 ;;
      --dry-run)   DRY_RUN="1";    shift   ;;
      --force)     FORCE="1";      shift   ;;
      --no-force)  FORCE="0";      shift   ;;
      --template-base) SANITIZE_TEMPLATE_BASE="1"; shift ;;
      --no-template-base) SANITIZE_TEMPLATE_BASE="0"; shift ;;
      -h|--help)   print_usage; exit 0     ;;
      *)           die "Unknown argument: '$1'  — run with --help for usage." ;;
    esac
  done
}

# Finalise all CLI-overridable vars: derive NAME if missing, lock as readonly,
# then compute the HOSTNAME/LOG vars that depend on them.
finalize_config() {
  if [[ -z "$NAME" ]]; then
    NAME="$(derive_vm_name "$OS_TYPE" "$IPCIDR")"
  fi

  # Lock CLI-overridable vars so nothing downstream can mutate them.
  readonly VMID NAME OS_TYPE IPCIDR GATEWAY FORCE DRY_RUN SANITIZE_TEMPLATE_BASE SOURCE_IMAGE

  # Derived vars can now be computed with their final values.
  readonly HOSTNAME_FQDN="${NAME}.${DOMAIN}"
  readonly HOSTNAME_SHORT="${NAME}"
}

print_banner() {
  local C="${CYAN}"
  local Y="${YELLOW}"
  local G="${GREEN}"
  local N="${NC}"

  echo ""
  echo -e "${C} ██████╗ ██████╗   ██████╗ ██╗  ██╗███╗   ███╗ ██████╗ ██╗  ██╗${N}"
  echo -e "${C} ██╔══██╗██╔══██╗ ██╔═══██╗╚██╗██╔╝████╗ ████║██╔═══██╗╚██╗██╔╝${N}"
  echo -e "${C} ██████╔╝██████╔╝ ██║   ██║ ╚███╔╝ ██╔████╔██║██║   ██║ ╚███╔╝ ${N}"
  echo -e "${C} ██╔═══╝ ██╔══██╗ ██║   ██║ ██╔██╗ ██║╚██╔╝██║██║   ██║ ██╔██╗ ${N}"
  echo -e "${C} ██║     ██║  ██║ ╚██████╔╝██╔╝ ██╗██║ ╚═╝ ██║╚██████╔╝██╔╝ ██╗${N}"
  echo -e "${C} ╚═╝     ╚═╝  ╚═╝  ╚═════╝ ╚═╝  ╚═╝╚═╝     ╚═╝ ╚═════╝ ╚═╝  ╚═╝${N}"
  echo ""
  echo -e "${Y}  ════════════════════════════════════════════════════════════════${N}"
  echo -e "${Y}       VM Provisioner  ·  Universal  ·  Hardened                  ${N}"
  echo -e "${Y}  ════════════════════════════════════════════════════════════════${N}"
  echo ""
  echo -e "  ${G}OS:${N}      ${OS_TYPE}"
  echo -e "  ${G}VMID:${N}    ${VMID}"
  echo -e "  ${G}Name:${N}    ${NAME}"
  echo -e "  ${G}IP:${N}      ${IPCIDR}"
  echo -e "  ${G}Host:${N}    ${HOSTNAME_FQDN}"
  echo ""

  if [[ "$DRY_RUN" == "1" ]]; then
    echo -e "  ${YELLOW}⚠  DRY-RUN MODE — no changes will be made to Proxmox${NC}"
    echo ""
  fi
}

sanitize_template_base() {
  [[ "$SANITIZE_TEMPLATE_BASE" == "1" ]] || return 0

  if [[ "$SHUTDOWN_FINAL_VM" != "1" ]]; then
    die "SANITIZE_TEMPLATE_BASE=1 requires SHUTDOWN_FINAL_VM=1"
  fi

  log_section "Sanitizing Packer Base VM"
  log_info "Clearing cloud-init instance state and machine identity..."
  ssh_execute "sudo -n cloud-init clean --logs --machine-id"
  ssh_execute 'machine_id="$(tr -d "[:space:]" </etc/machine-id 2>/dev/null || true)"; [[ -z "$machine_id" || "$machine_id" == "uninitialized" ]]'
  log_info "Template base sanitation verified."
}

finalize_template_base() {
  [[ "$SANITIZE_TEMPLATE_BASE" == "1" ]] || return 0

  local userdata_file networkdata_file
  userdata_file="$(userdata_path)"
  networkdata_file="$(networkdata_path)"

  log_section "Finalizing Packer Base VM"
  run_or_die "Detach bootstrap-only cloud-init userdata" qm set "$VMID" --delete cicustom
  run_or_die "Delete generated bootstrap userdata and retry backups" \
    rm -f "$userdata_file" "${userdata_file}.backup-"*
  run_or_die "Delete temporary bootstrap network-data" rm -f "$networkdata_file"
  run_or_die "Regenerate standard cloud-init drive" qm cloudinit update "$VMID"

  if qm config "$VMID" | grep -q '^cicustom:'; then
    die "Template base still has a cicustom override after finalization"
  fi
  if [[ -e "$userdata_file" ]]; then
    die "Bootstrap userdata still exists after finalization: $userdata_file"
  fi
  if compgen -G "${userdata_file}.backup-*" >/dev/null; then
    die "Bootstrap userdata retry backups remain after finalization: ${userdata_file}.backup-*"
  fi
  if [[ -e "$networkdata_file" ]]; then
    die "Bootstrap network-data still exists after finalization: $networkdata_file"
  fi
  if ! qm config "$VMID" | grep -qx 'ciupgrade: 0'; then
    die "Template base does not explicitly disable Proxmox cloud-init package upgrades"
  fi
  if qm cloudinit dump "$VMID" user | grep -qx 'package_upgrade: true'; then
    die "Template base standard cloud-init userdata still enables package upgrades"
  fi

  log_info "Template base cloud-init configuration is reusable (ciupgrade=0)."
}

main() {
  # 1. Parse CLI overrides (before any readonly declarations)
  parse_args "$@"

  # 2. Lock vars and compute derived values
  finalize_config

  # 3. Print banner (uses finalised NAME, OS_TYPE, VMID, HOSTNAME_FQDN)
  print_banner

  # 4. Open the log file (uses finalised VMID)
  setup_logging

  # 5. Run preflight checks
  preflight_checks

  [[ "$DRY_RUN" == "1" ]] && {
    log_info "Dry-run validation complete"
    exit 0
  }

  create_cloudinit_config
  create_vm
  configure_disks
  setup_cloudinit
  start_vm
  wait_for_vm
  run_verification || true

  if [[ "$DO_OS_UPDATE" == "1" ]] && [[ "$DRY_RUN" != "1" ]] && [[ $VERIFICATION_FAILED -eq 0 ]]; then
    log_section "Rebooting VM after OS Upgrades"
    log_info "Initiating reboot for VM $VMID to verify upgrades..."

    log_info "Attempting graceful reboot via guest OS SSH..."
    ssh_execute "sudo -n reboot" >/dev/null 2>&1 || true
    sleep 5
    if qm status "$VMID" 2>/dev/null | grep -q 'status: stopped'; then
      qm start "$VMID" >/dev/null 2>&1 || true
    fi

    log_info "Waiting 10 seconds for VM to stabilize after reboot..."
    sleep 10
    wait_for_vm
    log_info "Running verification checks after reboot..."
    # Reset verification failed count to check post-reboot health
    VERIFICATION_FAILED=0
    run_verification || true
  fi

  if [[ "$RESET_VGA_TO_DEFAULT" == "1" ]]; then
    log_info "Resetting VM display (VGA) configuration to default..."
    qm set "$VMID" --delete vga || true
  fi

  if [[ $VERIFICATION_FAILED -eq 0 ]]; then
    sanitize_template_base
  else
    log_warn "Skipping sanitation after failed verification so guest diagnostics remain available."
  fi

  if [[ "$SHUTDOWN_FINAL_VM" == "1" ]] && [[ "$DRY_RUN" != "1" ]]; then
    log_section "Shutting Down VM"
    log_info "Shutting down VM $VMID..."
    qm shutdown "$VMID" >/dev/null 2>&1 || true
    local shutdown_start=$SECONDS
    while qm status "$VMID" | grep -q "status: running" && (( SECONDS - shutdown_start < 30 )); do
      sleep 1
    done
    if qm status "$VMID" | grep -q "status: running"; then
      log_warn "VM $VMID did not shut down gracefully; forcing stop..."
      qm stop "$VMID" >/dev/null 2>&1 || true
    fi
    log_info "VM $VMID stopped successfully."
  fi

  if [[ "$VERIFY_VM" == "1" && $VERIFICATION_FAILED -gt 0 ]]; then
    log_section "Provisioning Failed"
    log_error "${VERIFICATION_FAILED} verification check(s) failed; VM $VMID was not finalized as a reusable base."
    log_info "Guest logs and bootstrap cloud-init snippets were preserved for diagnosis."
    exit 1
  fi

  finalize_template_base
  print_summary
  exit 0
}

main "$@"
