#!/usr/bin/env bash
set -Eeuo pipefail

# Bootstrap a fresh SteamOS installation with:
#   1. OpenSSH server enabled (+ optional authorized_keys)
#   2. Wake-on-LAN (Magic Packet) enabled persistently
#   3. georgesak/SteamOS-Chromoting (rootless Chrome Remote Desktop)
#   4. georgesak/SteamOS-MCE (MCE Controller TCP server on port 5151)
#
# Safe for immutable SteamOS: never modifies /usr and never disables steamos-readonly.

CHROMOTING_TARBALL_URL="https://github.com/georgesak/SteamOS-Chromoting/releases/latest/download/steamos-chromoting-linux-x86_64.tar.gz"
MCE_REPO_TARBALL_URL="https://github.com/georgesak/SteamOS-MCE/archive/refs/heads/main.tar.gz"
MCE_RELEASE_BASE_URL="https://github.com/georgesak/SteamOS-MCE/releases/latest/download"
MCE_ENV_FILE="/etc/default/steamos-mce"
GO_VERSION_URL="https://go.dev/VERSION?m=text"
GO_FALLBACK_VERSION="go1.24.0"

CURL_CONNECT_TIMEOUT=15
CURL_MAX_TIME=300
CHROMOTING_VERSION="${CHROMOTING_VERSION:-}"
CHROMOTING_SHA256="${CHROMOTING_SHA256:-}"
MCE_VERSION="${MCE_VERSION:-}"
MCE_REPO_SHA256="${MCE_REPO_SHA256:-}"
MCE_BIN_SHA256="${MCE_BIN_SHA256:-}"
SSHD_CONFIG_FILE="/etc/ssh/sshd_config"
SSHD_DROPIN_FILE="/etc/ssh/sshd_config.d/90-steamos-bootstrap.conf"
OS_RELEASE_FILE="/etc/os-release"
SYS_CLASS_NET="/sys/class/net"
MIN_WORKDIR_KB_DEFAULT=131072
MIN_WORKDIR_KB_GO=524288
CRD_BIN_DISPLAY="~/.local/share/steamos-chromoting/bin/steamos-crd"

DRY_RUN=0
HOST_NAME=""
ARCH=""
CHROMOTING_SUPPORTED=1
STEP_CURRENT=0
STEP_TOTAL=0
CURRENT_USER=""
CURRENT_STEP_NAME=""
COMPLETED_STEPS=()
IN_DIE=0

C_BOLD=""
C_DIM=""
C_CYAN=""
C_GREEN=""
C_YELLOW=""
C_RESET=""

DO_SSH=1
DO_WOL=1
DO_CHROMOTING=1
DO_MCE=1

SSH_KEYS=()
SSH_DISABLE_PASSWORD_AUTH=0
SSH_PASSWORD_AUTH_DISABLED=0
WOL_IFACE=""
WOL_INTERFACES=()
WOL_NM_CONFIGURED=0
WOL_UDEV_CONFIGURED=0
CRD_CODE=""
CRD_PIN=""
CRD_NAME=""
CRD_PAIR_MODE="none" # "none", "gui", "headless"

MCE_BIN=""
MCE_ALLOW=""
MCE_PORT=""
GO_VERSION_OVERRIDE=""
MCE_EXISTING_PORT=""
MCE_EXISTING_ALLOW=""
MCE_PORT_ACTION="keep"  # "keep", "set", "clear"
MCE_ALLOW_ACTION="keep" # "keep", "set", "clear"
MCE_RESOLVED_RELEASE_BASE=""

TMP_WORK_DIR=""
SUDO_KEEPALIVE_PID=""
SSH_UNIT="sshd.service"
GO_ARCH=""

reset_ssh_config() {
    DO_SSH=1
    SSH_KEYS=()
    SSH_DISABLE_PASSWORD_AUTH=0
    SSH_PASSWORD_AUTH_DISABLED=0
}

reset_wol_config() {
    DO_WOL=1
    WOL_IFACE=""
    WOL_INTERFACES=()
    WOL_NM_CONFIGURED=0
    WOL_UDEV_CONFIGURED=0
}

reset_chromoting_config() {
    DO_CHROMOTING=1
    CRD_CODE=""
    CRD_PIN=""
    CRD_NAME=""
    CRD_PAIR_MODE="none"
}

reset_mce_config() {
    DO_MCE=1
    MCE_BIN=""
    MCE_ALLOW=""
    MCE_PORT=""
    GO_VERSION_OVERRIDE=""
    MCE_EXISTING_PORT=""
    MCE_EXISTING_ALLOW=""
    MCE_PORT_ACTION="keep"
    MCE_ALLOW_ACTION="keep"
    MCE_RESOLVED_RELEASE_BASE=""
}

reset_config() {
    reset_ssh_config
    reset_wol_config
    reset_chromoting_config
    reset_mce_config
    CURRENT_STEP_NAME=""
    COMPLETED_STEPS=()
}

log() {
    printf '[steamos-bootstrap] %s\n' "$*"
}

warn() {
    printf '[steamos-bootstrap] WARNING: %s\n' "$*" >&2
}

report_partial_progress() {
    if [[ "${#COMPLETED_STEPS[@]}" -gt 0 ]]; then
        local joined="" step
        for step in "${COMPLETED_STEPS[@]}"; do
            if [[ -z "$joined" ]]; then
                joined="$step"
            else
                joined="${joined}, ${step}"
            fi
        done
        printf '[steamos-bootstrap] Completed before error: %s\n' "$joined" >&2
    fi
}

die() {
    IN_DIE=1
    printf '[steamos-bootstrap] ERROR: %s\n' "$*" >&2
    report_partial_progress
    exit 1
}

next_step() {
    CURRENT_STEP_NAME="$*"
    STEP_CURRENT=$((STEP_CURRENT + 1))
    log "Step ${STEP_CURRENT}/${STEP_TOTAL}: $*"
}

on_err() {
    local line="$1"
    local cmd="$2"
    local code="$3"
    [[ "$IN_DIE" -eq 1 ]] && return 0
    printf '[steamos-bootstrap] ERROR: Command failed (exit %s) at line %s' "$code" "$line" >&2
    if [[ -n "${CURRENT_STEP_NAME:-}" ]]; then
        printf ' during "%s"' "$CURRENT_STEP_NAME" >&2
    fi
    printf ': %s\n' "$cmd" >&2
    report_partial_progress
}

stop_sudo_keepalive() {
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        SUDO_KEEPALIVE_PID=""
    fi
}

cleanup_work_dir() {
    if [[ -n "${TMP_WORK_DIR:-}" && -d "$TMP_WORK_DIR" ]]; then
        rm -rf "$TMP_WORK_DIR"
    fi
    TMP_WORK_DIR=""
}

cleanup() {
    stop_sudo_keepalive
    cleanup_work_dir
    if has_tty; then
        stty echo </dev/tty 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'on_err "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap 'printf "\n[steamos-bootstrap] Interrupted by user.\n" >&2; exit 130' INT
trap 'printf "\n[steamos-bootstrap] Terminated.\n" >&2; exit 143' TERM
trap 'exit 129' HUP

dump_unit_failure_logs() {
    local unit="$1"
    command -v journalctl >/dev/null 2>&1 || return 0
    local logs=""
    logs="$(sudo -n journalctl -u "$unit" -n 15 --no-pager 2>/dev/null || journalctl -u "$unit" -n 15 --no-pager 2>/dev/null || true)"
    if [[ -n "$logs" ]]; then
        printf '[steamos-bootstrap] Recent %s logs:\n%s\n' "$unit" "$logs" >&2
    fi
}

usage() {
    cat <<'EOF'
Usage: bootstrap.sh [-n|--dry-run] [-h|--help]

Interactive bootstrap wizard for a fresh SteamOS installation. Guides you
through enabling OpenSSH and Wake-on-LAN and installing SteamOS-Chromoting
and SteamOS-MCE without touching /usr or disabling steamos-readonly.

Run directly or pipe via curl:
  curl -fsSL https://raw.githubusercontent.com/georgesak/steamos-bootstrap/main/bootstrap.sh | bash
  curl -fsSL https://raw.githubusercontent.com/georgesak/steamos-bootstrap/main/bootstrap.sh | bash -s -- --dry-run
  ./bootstrap.sh

Options:
  -n, --dry-run   Run the wizard and print planned actions without making changes
  -h, --help      Show this help message and exit
EOF
}

has_tty() {
    (: </dev/tty && : >/dev/tty) 2>/dev/null
}

init_colors() {
    C_BOLD=""
    C_DIM=""
    C_CYAN=""
    C_GREEN=""
    C_YELLOW=""
    C_RESET=""
    if [[ -z "${NO_COLOR:-}" && -n "${TERM:-}" && "${TERM:-}" != "dumb" ]]; then
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        C_CYAN=$'\033[36m'
        C_GREEN=$'\033[32m'
        C_YELLOW=$'\033[33m'
        C_RESET=$'\033[0m'
    fi
}

tty_printf() {
    local fmt="$1"
    shift
    printf -- "$fmt" "$@" >/dev/tty
}

trim_whitespace() {
    local _tw_val="$1"
    _tw_val="${_tw_val%$'\r'}"
    _tw_val="${_tw_val#"${_tw_val%%[![:space:]]*}"}"
    _tw_val="${_tw_val%"${_tw_val##*[![:space:]]}"}"
    printf '%s' "$_tw_val"
}

strip_matching_quotes() {
    local _smq_val="$1"
    if [[ ${#_smq_val} -ge 2 ]]; then
        if [[ ( "${_smq_val:0:1}" == "'" && "${_smq_val: -1}" == "'" ) || ( "${_smq_val:0:1}" == '"' && "${_smq_val: -1}" == '"' ) ]]; then
            _smq_val="${_smq_val:1:${#_smq_val}-2}"
        fi
    fi
    printf '%s' "$_smq_val"
}

normalize_path() {
    local _np_val
    _np_val="$(trim_whitespace "$1")"
    _np_val="$(strip_matching_quotes "$_np_val")"
    if [[ "$_np_val" == "~" ]]; then
        _np_val="$HOME"
    elif [[ "$_np_val" == "~/"* ]]; then
        _np_val="$HOME/${_np_val#"~/"}"
    fi
    printf '%s' "$_np_val"
}

prompt_input() {
    local _pi_var="$1"
    local _pi_prompt="$2"
    local _pi_val=""
    tty_printf '%s' "$_pi_prompt"
    if ! IFS= read -r _pi_val </dev/tty; then
        tty_printf '\n'
        die "Aborted (end of input)."
    fi
    _pi_val="${_pi_val%$'\r'}"
    printf -v "$_pi_var" '%s' "$_pi_val"
}

prompt_secret() {
    local _ps_var="$1"
    local _ps_prompt="$2"
    local _ps_val=""
    tty_printf '%s' "$_ps_prompt"
    if ! IFS= read -r -s _ps_val </dev/tty; then
        tty_printf '\n'
        die "Aborted (end of input)."
    fi
    tty_printf '\n'
    _ps_val="${_ps_val%$'\r'}"
    printf -v "$_ps_var" '%s' "$_ps_val"
}

prompt_yes_no() {
    local _pyn_prompt="$1"
    local _pyn_default="${2:-y}"
    local _pyn_hint="[Y/n]"
    if [[ "$_pyn_default" == "n" ]]; then
        _pyn_hint="[y/N]"
    fi
    local _pyn_ans=""
    while true; do
        prompt_input _pyn_ans "${_pyn_prompt} ${_pyn_hint}: "
        _pyn_ans="$(trim_whitespace "$_pyn_ans")"
        if [[ -z "$_pyn_ans" ]]; then
            if [[ "$_pyn_default" == "y" ]]; then
                return 0
            fi
            return 1
        fi
        case "${_pyn_ans,,}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) tty_printf '  Please answer y or n.\n' ;;
        esac
    done
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--dry-run)
                DRY_RUN=1
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1. Supported options: -n/--dry-run, -h/--help."
                ;;
        esac
        shift
    done
}

check_steamos_os() {
    [[ -r "$OS_RELEASE_FILE" ]] || return 0
    if grep -Eiq '^(ID=.*steamos|ID_LIKE=.*steamos|NAME=.*SteamOS)' "$OS_RELEASE_FILE"; then
        return 0
    fi
    local distro=""
    distro="$(awk '/^PRETTY_NAME=/ {sub(/^PRETTY_NAME=/, ""); print; exit}' "$OS_RELEASE_FILE" 2>/dev/null || true)"
    if [[ -z "$distro" ]]; then
        distro="$(awk '/^ID=/ {sub(/^ID=/, ""); print; exit}' "$OS_RELEASE_FILE" 2>/dev/null || true)"
    fi
    distro="$(trim_whitespace "$distro")"
    distro="$(strip_matching_quotes "$distro")"
    warn "Detected non-SteamOS distribution (${distro:-unknown}); continuing, though this script is designed for SteamOS."
}

preflight_early() {
    (( ${BASH_VERSINFO[0]:-0} >= 4 )) || die "Bash 4.0 or newer is required (detected ${BASH_VERSION:-unknown})."
    [[ "$(uname -s)" == "Linux" ]] || die "This script only supports Linux (SteamOS). Detected OS: $(uname -s)."

    if [[ "$(id -u)" -eq 0 ]]; then
        die "Do not run this script as root or with sudo. Run as your normal SteamOS user (e.g. 'deck')."
    fi

    CURRENT_USER="$(id -un)"
    HOST_NAME="$(uname -n)"

    if ! has_tty; then
        die "Interactive terminal (/dev/tty) required. Run this script in Konsole or an interactive SSH session."
    fi

    local missing=()
    local cmd
    for cmd in curl tar gzip awk grep find systemctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
        die "Missing required command(s): ${missing[*]}"
    fi

    check_steamos_os

    ARCH="$(uname -m)"
    case "$ARCH" in
        x86_64)
            GO_ARCH="amd64"
            CHROMOTING_SUPPORTED=1
            ;;
        aarch64|arm64)
            GO_ARCH="arm64"
            CHROMOTING_SUPPORTED=0
            ;;
        *)
            GO_ARCH=""
            CHROMOTING_SUPPORTED=0
            ;;
    esac
}

try_create_exec_workdir() {
    local base_dir="$1"
    local min_kb="$2"

    mkdir -p "$base_dir" 2>/dev/null || return 1

    if command -v df >/dev/null 2>&1; then
        local avail_kb=""
        avail_kb="$(df -Pk "$base_dir" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
        if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( 10#$avail_kb < min_kb )); then
            return 1
        fi
    fi

    local probe_dir=""
    probe_dir="$(mktemp -d "${base_dir%/}/steamos-bootstrap.XXXXXX" 2>/dev/null)" || return 1
    local probe_script="${probe_dir}/.exec-probe.sh"
    if ! printf '#!/usr/bin/env bash\nexit 0\n' > "$probe_script" 2>/dev/null; then
        rm -rf "$probe_dir" 2>/dev/null || true
        return 1
    fi
    if ! chmod +x "$probe_script" 2>/dev/null || ! "$probe_script" 2>/dev/null; then
        rm -rf "$probe_dir" 2>/dev/null || true
        return 1
    fi
    rm -f "$probe_script" 2>/dev/null || true
    TMP_WORK_DIR="$probe_dir"
    return 0
}

create_work_dir() {
    local min_kb="$MIN_WORKDIR_KB_DEFAULT"
    if [[ "$DO_MCE" -eq 1 && -z "$MCE_BIN" ]]; then
        min_kb="$MIN_WORKDIR_KB_GO"
    fi

    local primary="${TMPDIR:-/tmp}"
    if try_create_exec_workdir "$primary" "$min_kb"; then
        return 0
    fi

    local fallback="${XDG_CACHE_HOME:-$HOME/.cache}"
    if [[ "$fallback" != "$primary" ]]; then
        warn "Primary temp directory '${primary}' is not executable (noexec) or lacks ~$((min_kb / 1024)) MB free space; falling back to '${fallback}'."
        if try_create_exec_workdir "$fallback" "$min_kb"; then
            return 0
        fi
    fi

    die "Could not create an executable temporary working directory with at least $((min_kb / 1024)) MB free space."
}

preflight_post_wizard() {
    if [[ "$DO_SSH" -eq 1 || "$DO_WOL" -eq 1 || "$DO_MCE" -eq 1 ]]; then
        if ! command -v sudo >/dev/null 2>&1; then
            die "Missing required command(s): sudo"
        fi
    fi

    if [[ "$DO_MCE" -eq 1 && -z "$GO_ARCH" && -z "$MCE_BIN" ]]; then
        die "Unsupported CPU architecture for SteamOS-MCE automatic install: $ARCH"
    fi

    create_work_dir
}

curl_https() {
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout "$CURL_CONNECT_TIMEOUT" \
        --max-time "$CURL_MAX_TIME" \
        "$@"
}

curl_download() {
    if has_tty && [[ -z "${NO_PROGRESS:-}" ]]; then
        curl -fL --progress-bar --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout "$CURL_CONNECT_TIMEOUT" \
            --max-time "$CURL_MAX_TIME" \
            "$@"
    else
        curl_https "$@"
    fi
}

compute_sha256() {
    local file="$1"
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum "$file" 2>/dev/null | awk '{print tolower($1)}')"
    elif command -v shasum >/dev/null 2>&1; then
        out="$(shasum -a 256 "$file" 2>/dev/null | awk '{print tolower($1)}')"
    else
        die "Missing SHA256 verification tool (sha256sum or shasum)."
    fi
    [[ "$out" =~ ^[0-9a-f]{64}$ ]] || die "Failed to compute SHA256 checksum for $file."
    printf '%s' "$out"
}

verify_sha256() {
    local file="$1"
    local expected="${2,,}"
    local label="$3"
    expected="$(trim_whitespace "$expected")"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        die "Invalid expected SHA256 checksum for ${label}: '${expected}'"
    fi
    local actual
    actual="$(compute_sha256 "$file")"
    if [[ "$actual" != "$expected" ]]; then
        die "SHA256 checksum mismatch for ${label}: expected ${expected}, got ${actual}"
    fi
}

extract_sha256_from_manifest() {
    local content="$1"
    local asset_name="$2"
    local line trimmed hash fname
    local bsd_re='^SHA256[[:space:]]*\(([^)]+)\)[[:space:]]*=[[:space:]]*([0-9a-fA-F]{64})$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="$(trim_whitespace "$line")"
        [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue
        if [[ "$trimmed" =~ ^([0-9a-fA-F]{64})$ ]]; then
            printf '%s' "${BASH_REMATCH[1],,}"
            return 0
        elif [[ "$trimmed" =~ ^([0-9a-fA-F]{64})[[:space:]]+[*]?(.+)$ ]]; then
            hash="${BASH_REMATCH[1],,}"
            fname="$(trim_whitespace "${BASH_REMATCH[2]}")"
            fname="${fname#\*}"
            fname="${fname#./}"
            if [[ -z "$asset_name" || "$fname" == "$asset_name" || "${fname##*/}" == "$asset_name" ]]; then
                printf '%s' "$hash"
                return 0
            fi
        elif [[ "$trimmed" =~ $bsd_re ]]; then
            fname="$(trim_whitespace "${BASH_REMATCH[1]}")"
            fname="${fname#./}"
            hash="${BASH_REMATCH[2],,}"
            if [[ -z "$asset_name" || "$fname" == "$asset_name" || "${fname##*/}" == "$asset_name" ]]; then
                printf '%s' "$hash"
                return 0
            fi
        fi
    done <<< "$content"
    return 0
}

verify_release_asset_sha256() {
    local file="$1"
    local asset_url="$2"
    local release_base="$3"
    local pinned_sha256="$4"
    local label="$5"

    if [[ -n "$pinned_sha256" ]]; then
        verify_sha256 "$file" "$pinned_sha256" "$label"
        log "Verified pinned SHA256 checksum for ${label}."
        return 0
    fi

    local asset_name sha_content="" expected=""
    asset_name="${asset_url##*/}"

    sha_content="$(curl_https --max-time 30 --retry 2 "${asset_url}.sha256" 2>/dev/null || true)"
    if [[ -n "$sha_content" ]]; then
        expected="$(extract_sha256_from_manifest "$sha_content" "$asset_name")"
        if [[ -n "$expected" ]]; then
            verify_sha256 "$file" "$expected" "$label"
            log "Verified SHA256 checksum for ${label} (.sha256)."
            return 0
        fi
    fi

    sha_content="$(curl_https --max-time 30 --retry 2 "${release_base}/SHA256SUMS" 2>/dev/null || true)"
    if [[ -n "$sha_content" ]]; then
        expected="$(extract_sha256_from_manifest "$sha_content" "$asset_name")"
        if [[ -n "$expected" ]]; then
            verify_sha256 "$file" "$expected" "$label"
            log "Verified SHA256 checksum for ${label} (SHA256SUMS)."
            return 0
        fi
    fi

    warn "No published SHA256 checksum found for ${label}; proceeding with HTTPS-only verification."
    return 0
}

verify_tarball_paths() {
    local tarball="$1"
    local listing=""
    if ! listing="$(tar -tzf "$tarball" 2>/dev/null)"; then
        die "Failed to inspect archive contents: $tarball"
    fi
    local entry
    while IFS= read -r entry || [[ -n "$entry" ]]; do
        entry="${entry%$'\r'}"
        [[ -z "$entry" ]] && continue
        if [[ "$entry" == /* || "$entry" =~ (^|/)\.\.(/|$) ]]; then
            die "Refusing to extract archive with unsafe path '$entry': $tarball"
        fi
    done <<< "$listing"
}

resolve_github_latest_tag() {
    local repo="$1"
    local effective_url=""
    effective_url="$(curl_https --max-time 30 --retry 2 -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" 2>/dev/null || true)"
    if [[ "$effective_url" =~ /releases/tag/([^/?#]+)/?$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

is_private_key_file() {
    grep -Eq -- '-----BEGIN .*PRIVATE KEY-----|PuTTY-User-Key-File-' "$1" 2>/dev/null
}

is_private_key_string() {
    [[ "$1" =~ -----BEGIN[[:space:]].*PRIVATE[[:space:]]KEY-----|PuTTY-User-Key-File- ]]
}

is_valid_ssh_pubkey_string() {
    local key_str="$1"
    if command -v ssh-keygen >/dev/null 2>&1; then
        ssh-keygen -l -f - <<< "$key_str" >/dev/null 2>&1
        return $?
    fi
    [[ "$key_str" =~ ^(ssh-|ecdsa-sha2-|sk-ssh-|sk-ecdsa-) ]]
}

ensure_trailing_newline() {
    local file="$1"
    [[ -s "$file" ]] || return 0
    local last_byte=""
    if command -v od >/dev/null 2>&1; then
        last_byte="$(tail -c 1 "$file" 2>/dev/null | od -An -tx1 | tr -d ' \t\n\r' || true)"
        [[ "$last_byte" == "0a" ]] || printf '\n' >> "$file"
    else
        [[ -z "$(tail -c 1 "$file" 2>/dev/null)" ]] || printf '\n' >> "$file"
    fi
}

append_authorized_key_line() {
    local auth_file="$1"
    local candidate
    candidate="$(trim_whitespace "$2")"
    [[ -z "$candidate" || "$candidate" == \#* ]] && return 1
    if is_private_key_string "$candidate"; then
        die "Refusing to install private key data into $auth_file."
    fi
    if grep -qxF -- "$candidate" "$auth_file"; then
        return 1
    fi
    ensure_trailing_newline "$auth_file"
    printf '%s\n' "$candidate" >> "$auth_file"
    return 0
}

prompt_ssh_config() {
    tty_printf '\n%s[1/4] OpenSSH Server%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    if ! prompt_yes_no "Enable OpenSSH server (sshd)?" "y"; then
        DO_SSH=0
        return 0
    fi
    DO_SSH=1
    SSH_DISABLE_PASSWORD_AUTH=0

    if prompt_yes_no "Add SSH public key(s) to ~/.ssh/authorized_keys?" "n"; then
        local raw cand
        while true; do
            prompt_input raw "  SSH public key or .pub file path (Enter to finish): "
            raw="$(trim_whitespace "$raw")"
            [[ -z "$raw" ]] && break

            cand="$(normalize_path "$raw")"
            if [[ -d "$cand" ]]; then
                tty_printf '    Path is a directory, not a key file: %s\n' "$cand"
            elif [[ -f "$cand" ]]; then
                if [[ ! -r "$cand" ]]; then
                    tty_printf '    File is not readable: %s\n' "$cand"
                    continue
                fi
                if is_private_key_file "$cand"; then
                    tty_printf "    %sRefused: '%s' appears to be a private key. Provide a public key (.pub) instead.%s\n" "$C_YELLOW" "$cand" "$C_RESET"
                    continue
                fi
                if command -v ssh-keygen >/dev/null 2>&1 && ! ssh-keygen -l -f "$cand" >/dev/null 2>&1; then
                    tty_printf "    %sWarning: '%s' does not appear to contain valid SSH public key(s).%s\n" "$C_YELLOW" "$cand" "$C_RESET"
                    if ! prompt_yes_no "    Add it anyway?" "n"; then
                        continue
                    fi
                fi
                SSH_KEYS+=("file:$cand")
                tty_printf '    Added key file: %s\n' "$cand"
            elif is_private_key_string "$raw"; then
                tty_printf '    %sRefused: Input appears to be a private key. Provide a public key instead.%s\n' "$C_YELLOW" "$C_RESET"
            elif is_valid_ssh_pubkey_string "$raw"; then
                SSH_KEYS+=("key:$raw")
                tty_printf '    Added SSH public key.\n'
            elif [[ ( "$cand" == */* || "$cand" == *.pub ) && ! "$raw" =~ ^(ssh-|ecdsa-sha2-|sk-ssh-|sk-ecdsa-) ]]; then
                tty_printf '    File not found: %s\n' "$cand"
            else
                tty_printf '    %sWarning: Input does not look like a standard SSH public key.%s\n' "$C_YELLOW" "$C_RESET"
                if prompt_yes_no "    Add it anyway?" "n"; then
                    SSH_KEYS+=("key:$raw")
                fi
            fi
        done
    fi

    if [[ "${#SSH_KEYS[@]}" -gt 0 ]] || has_existing_ssh_authorized_keys; then
        if prompt_yes_no "Disable SSH password authentication (key-only login)?" "n"; then
            SSH_DISABLE_PASSWORD_AUTH=1
            if [[ -r "$SSHD_CONFIG_FILE" ]] && ! sshd_supports_config_dropin 0; then
                tty_printf '    %sNote: %s does not appear to include /etc/ssh/sshd_config.d/*.conf; hardening will be skipped safely.%s\n' \
                    "$C_YELLOW" "$SSHD_CONFIG_FILE" "$C_RESET"
            fi
        fi
    fi
}

prompt_wol_config() {
    tty_printf '\n%s[2/4] Wake-on-LAN%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    if ! prompt_yes_no "Enable Wake-on-LAN (Magic Packet)?" "y"; then
        DO_WOL=0
        return 0
    fi
    DO_WOL=1

    WOL_IFACE=""
    detect_ethernet_interfaces

    tty_printf '  Select target Ethernet interface:\n'
    tty_printf '    1) All physical wired NICs (recommended)\n'
    local idx=2 iface mac operstate
    if [[ "${#WOL_INTERFACES[@]}" -gt 0 ]]; then
        for iface in "${WOL_INTERFACES[@]}"; do
            mac="$(cat "${SYS_CLASS_NET}/${iface}/address" 2>/dev/null || printf 'unknown')"
            operstate="$(cat "${SYS_CLASS_NET}/${iface}/operstate" 2>/dev/null || printf 'unknown')"
            tty_printf '    %d) %s (MAC %s, state: %s)\n' "$idx" "$iface" "$mac" "$operstate"
            idx=$((idx + 1))
        done
    else
        tty_printf '    %s(No wired NICs currently attached; option 1 installs persistent rules for future attach.)%s\n' "$C_DIM" "$C_RESET"
    fi
    tty_printf '    M) Enter a specific interface name manually\n'

    local choice manual_iface
    while true; do
        prompt_input choice "  Choice [1]: "
        choice="$(trim_whitespace "$choice")"
        if [[ -z "$choice" || "$choice" == "1" ]]; then
            WOL_IFACE=""
            break
        elif [[ "${choice,,}" == "m" ]]; then
            while true; do
                prompt_input manual_iface "  Interface name (e.g. enp3s0): "
                manual_iface="$(trim_whitespace "$manual_iface")"
                if [[ -n "$manual_iface" && "$manual_iface" != "." && "$manual_iface" != ".." && ${#manual_iface} -le 15 && "$manual_iface" =~ ^[a-zA-Z0-9._:@-]+$ ]]; then
                    WOL_IFACE="$manual_iface"
                    break 2
                fi
                tty_printf '  Invalid interface name (1-15 chars; allowed: a-z, A-Z, 0-9, ., _, :, @, -; cannot be . or ..).\n'
            done
        elif [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && (( 10#$choice >= 2 && 10#$choice <= ${#WOL_INTERFACES[@]} + 1 )); then
            WOL_IFACE="${WOL_INTERFACES[$((10#$choice - 2))]}"
            break
        else
            tty_printf '  Invalid selection.\n'
        fi
    done
}

prompt_chromoting_config() {
    tty_printf '\n%s[3/4] SteamOS-Chromoting (Chrome Remote Desktop)%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    if [[ "$CHROMOTING_SUPPORTED" -eq 0 ]]; then
        tty_printf '  Skipping: SteamOS-Chromoting requires x86_64 (detected %s).\n' "$ARCH"
        DO_CHROMOTING=0
        return 0
    fi

    if ! prompt_yes_no "Install SteamOS-Chromoting (Chrome Remote Desktop)?" "y"; then
        DO_CHROMOTING=0
        return 0
    fi
    DO_CHROMOTING=1

    if has_crd_host_config; then
        tty_printf '  Existing Chrome Remote Desktop registration detected; will upgrade and restart services.\n'
        CRD_PAIR_MODE="none"
        return 0
    fi

    local has_gui=0 default_choice="3"
    if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        has_gui=1
        default_choice="1"
    fi

    tty_printf '  How would you like to pair Chrome Remote Desktop?\n'
    if [[ "$has_gui" -eq 1 ]]; then
        tty_printf '    1) Launch GUI pairing wizard after install\n'
    else
        tty_printf '    1) Launch GUI pairing wizard after install (requires Desktop Mode / GUI session)\n'
    fi
    tty_printf '    2) Pair now via headless auth code (https://remotedesktop.google.com/headless)\n'
    tty_printf '    3) Skip pairing for now (install only)\n'

    local choice raw_code extracted pin1 pin2
    while true; do
        prompt_input choice "  Choice [${default_choice}]: "
        choice="$(trim_whitespace "$choice")"
        [[ -z "$choice" ]] && choice="$default_choice"

        case "$choice" in
            1)
                if [[ "$has_gui" -eq 0 ]]; then
                    tty_printf '  %sWarning: No active graphical session (DISPLAY/WAYLAND_DISPLAY) detected; GUI wizard cannot launch over headless SSH.%s\n' "$C_YELLOW" "$C_RESET"
                    if ! prompt_yes_no "  Keep option 1 anyway?" "n"; then
                        continue
                    fi
                fi
                CRD_PAIR_MODE="gui"
                CRD_CODE=""
                CRD_PIN=""
                CRD_NAME=""
                break
                ;;
            2)
                CRD_PAIR_MODE="headless"
                while true; do
                    prompt_secret pin1 "  6+ digit numeric PIN: "
                    if [[ ! "$pin1" =~ ^[0-9]{6,}$ ]]; then
                        tty_printf '  PIN must be at least 6 numeric digits (0-9).\n'
                        continue
                    fi
                    prompt_secret pin2 "  Confirm PIN: "
                    if [[ "$pin1" != "$pin2" ]]; then
                        tty_printf '  PINs do not match. Try again.\n'
                        continue
                    fi
                    CRD_PIN="$pin1"
                    break
                done
                local default_crd_name="${HOST_NAME:-$(uname -n)}"
                prompt_input CRD_NAME "  Display name [${default_crd_name}]: "
                CRD_NAME="$(trim_whitespace "$CRD_NAME")"

                tty_printf '  %sNote: Google headless OAuth codes expire within a few minutes.%s\n' "$C_DIM" "$C_RESET"
                while true; do
                    prompt_input raw_code "  Auth code or headless command (Enter to paste right after install, recommended): "
                    raw_code="$(trim_whitespace "$raw_code")"
                    if [[ -z "$raw_code" ]]; then
                        CRD_CODE=""
                        break
                    fi
                    extracted="$(extract_crd_code_from_input "$raw_code")"
                    if [[ -n "$extracted" ]]; then
                        CRD_CODE="$extracted"
                        break
                    fi
                    tty_printf '  Invalid auth code. Paste the OAuth code or full headless command, or press Enter to paste after install.\n'
                done
                break
                ;;
            3)
                CRD_PAIR_MODE="none"
                CRD_CODE=""
                CRD_PIN=""
                CRD_NAME=""
                break
                ;;
            *)
                tty_printf '  Please choose 1, 2, or 3.\n'
                ;;
        esac
    done
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    local IFS='.'
    local -a octets
    read -r -a octets <<< "$ip"
    [[ "${#octets[@]}" -eq 4 ]] || return 1
    local o
    for o in "${octets[@]}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( 10#$o <= 255 )) || return 1
    done
    return 0
}

count_ipv6_side_groups() {
    local side="$1"
    local allow_v4_tail="$2"
    if [[ -z "$side" ]]; then
        printf '0'
        return 0
    fi
    [[ "$side" != :* && "$side" != *: ]] || return 1
    local IFS=':'
    local -a segs
    read -r -a segs <<< "$side"
    local i last_idx=$((${#segs[@]} - 1)) count=0 seg
    for (( i = 0; i <= last_idx; i++ )); do
        seg="${segs[$i]}"
        [[ -n "$seg" ]] || return 1
        if [[ "$seg" == *.* ]]; then
            [[ "$allow_v4_tail" -eq 1 && "$i" -eq "$last_idx" ]] || return 1
            is_valid_ipv4 "$seg" || return 1
            count=$((count + 2))
        else
            [[ "$seg" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
            count=$((count + 1))
        fi
    done
    printf '%s' "$count"
}

is_valid_ipv6() {
    local ip="$1"
    [[ -n "$ip" && "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    [[ ! "$ip" =~ ^:[^:] && ! "$ip" =~ [^:]:$ ]] || return 1

    if [[ "$ip" == *::* ]]; then
        local left="${ip%%::*}"
        local right="${ip#*::}"
        [[ "$right" != *::* ]] || return 1
        local left_allow_v4=0
        [[ -z "$right" ]] && left_allow_v4=1
        local lg rg
        lg="$(count_ipv6_side_groups "$left" "$left_allow_v4")" || return 1
        rg="$(count_ipv6_side_groups "$right" 1)" || return 1
        (( lg + rg <= 7 )) || return 1
        return 0
    fi

    local total
    total="$(count_ipv6_side_groups "$ip" 1)" || return 1
    (( total == 8 )) || return 1
    return 0
}

is_valid_ip_or_cidr() {
    local token="$1"
    [[ -n "$token" ]] || return 1
    [[ ! "$token" =~ [[:space:]\;\&\|\$\`\'\"\\] ]] || return 1

    local addr="$token" prefix="" has_prefix=0
    if [[ "$token" == */* ]]; then
        addr="${token%%/*}"
        prefix="${token#*/}"
        [[ "$prefix" != */* ]] || return 1
        has_prefix=1
    fi

    if is_valid_ipv4 "$addr"; then
        if [[ "$has_prefix" -eq 1 ]]; then
            [[ "$prefix" =~ ^(0|[1-9][0-9]?)$ ]] || return 1
            (( 10#$prefix <= 32 )) || return 1
        fi
        return 0
    elif is_valid_ipv6 "$addr"; then
        if [[ "$has_prefix" -eq 1 ]]; then
            [[ "$prefix" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
            (( 10#$prefix <= 128 )) || return 1
        fi
        return 0
    fi
    return 1
}

normalize_and_validate_mce_allow() {
    local raw
    raw="$(trim_whitespace "$1")"
    [[ -n "$raw" && "$raw" != ,* && "$raw" != *, ]] || return 1

    local IFS=','
    local -a parts normalized=()
    read -r -a parts <<< "$raw"
    [[ "${#parts[@]}" -gt 0 ]] || return 1

    local item
    for item in "${parts[@]}"; do
        item="$(trim_whitespace "$item")"
        is_valid_ip_or_cidr "$item" || return 1
        normalized+=("$item")
    done

    local joined=""
    for item in "${normalized[@]}"; do
        if [[ -z "$joined" ]]; then
            joined="$item"
        else
            joined="${joined},${item}"
        fi
    done
    printf '%s' "$joined"
}

is_virtual_net_iface() {
    case "$1" in
        lo|docker*|br-*|veth*|virbr*|cni*|podman*|tailscale*|wg*|tun*|tap*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

detect_local_ipv4_subnets() {
    command -v ip >/dev/null 2>&1 || return 0
    local line cidr dev seen="" out=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+)[[:space:]]+dev[[:space:]]+([^[:space:]]+) ]]; then
            cidr="${BASH_REMATCH[1]}"
            dev="${BASH_REMATCH[2]}"
        else
            continue
        fi
        is_virtual_net_iface "$dev" && continue
        is_valid_ip_or_cidr "$cidr" || continue
        if [[ ",${seen}," != *",${cidr},"* ]]; then
            seen="${seen},${cidr}"
            if [[ -z "$out" ]]; then
                out="$cidr"
            else
                out="${out},${cidr}"
            fi
        fi
    done < <(ip -4 route show scope link proto kernel 2>/dev/null || true)
    printf '%s' "$out"
}

detect_global_ipv4s() {
    command -v ip >/dev/null 2>&1 || return 0
    local dev cidr ip_addr non_virt="" all_ips=""
    while read -r dev cidr; do
        [[ -n "$dev" && -n "$cidr" ]] || continue
        ip_addr="${cidr%%/*}"
        is_valid_ipv4 "$ip_addr" || continue
        if [[ " ${all_ips} " != *" ${ip_addr} "* ]]; then
            all_ips="${all_ips:+${all_ips} }${ip_addr}"
        fi
        if ! is_virtual_net_iface "$dev"; then
            if [[ " ${non_virt} " != *" ${ip_addr} "* ]]; then
                non_virt="${non_virt:+${non_virt} }${ip_addr}"
            fi
        fi
    done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' || true)
    if [[ -n "$non_virt" ]]; then
        printf '%s' "$non_virt"
    else
        printf '%s' "$all_ips"
    fi
}

detect_primary_ipv4() {
    local route_out="" route_dev="" route_src=""
    if command -v ip >/dev/null 2>&1; then
        route_out="$(ip -4 route get 1.1.1.1 2>/dev/null || true)"
        if [[ "$route_out" =~ [[:space:]]dev[[:space:]]+([^[:space:]]+) ]]; then
            route_dev="${BASH_REMATCH[1]}"
        fi
        if [[ "$route_out" =~ [[:space:]]src[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
            route_src="${BASH_REMATCH[1]}"
        fi
        if [[ -n "$route_src" ]] && is_valid_ipv4 "$route_src" && [[ -n "$route_dev" ]] && ! is_virtual_net_iface "$route_dev"; then
            printf '%s' "$route_src"
            return 0
        fi
    fi

    local global_ips=""
    global_ips="$(detect_global_ipv4s)"
    if [[ -n "$global_ips" ]]; then
        printf '%s' "${global_ips%% *}"
        return 0
    fi

    if [[ -n "$route_src" ]] && is_valid_ipv4 "$route_src"; then
        printf '%s' "$route_src"
    fi
}

prompt_mce_config() {
    tty_printf '\n%s[4/4] SteamOS-MCE (MCE Controller TCP Server)%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    if ! prompt_yes_no "Install SteamOS-MCE (MCE Controller TCP server on port 5151)?" "y"; then
        DO_MCE=0
        return 0
    fi
    DO_MCE=1
    MCE_PORT_ACTION="keep"
    MCE_ALLOW_ACTION="keep"

    load_existing_mce_env "$MCE_ENV_FILE" 0
    if [[ -n "$MCE_EXISTING_PORT" || -n "$MCE_EXISTING_ALLOW" ]]; then
        tty_printf '  Existing config detected: port %s, allowlist %s\n' \
            "${MCE_EXISTING_PORT:-5151}" "${MCE_EXISTING_ALLOW:-unrestricted}"
    fi

    tty_printf '  Note: SteamOS-MCE accepts unauthenticated TCP shutdown/hibernate commands.\n'
    local detected_lan="" allow_prompt="" allow_in="" normalized_allow=""
    detected_lan="$(detect_local_ipv4_subnets)"
    if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
        allow_prompt="  Allowed client CIDRs for STEAMOS_MCE_ALLOW [${MCE_EXISTING_ALLOW}, or 'none' for unrestricted]: "
    elif [[ -n "$detected_lan" ]]; then
        allow_prompt="  Allowed client CIDRs for STEAMOS_MCE_ALLOW (comma-separated, 'none' for unrestricted) [${detected_lan}]: "
    else
        allow_prompt="  Allowed client CIDRs for STEAMOS_MCE_ALLOW (e.g. 192.168.1.0/24) [none (unrestricted)]: "
    fi

    while true; do
        prompt_input allow_in "$allow_prompt"
        allow_in="$(trim_whitespace "$allow_in")"
        if [[ -z "$allow_in" ]]; then
            if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
                MCE_ALLOW_ACTION="keep"
                MCE_ALLOW=""
            elif [[ -n "$detected_lan" ]]; then
                MCE_ALLOW_ACTION="set"
                MCE_ALLOW="$detected_lan"
            else
                MCE_ALLOW_ACTION="keep"
                MCE_ALLOW=""
                tty_printf '  %sWarning: SteamOS-MCE allowlist left unrestricted; any host on the network can send commands.%s\n' "$C_YELLOW" "$C_RESET"
            fi
            break
        elif [[ "${allow_in,,}" == "none" ]] || [[ -n "$MCE_EXISTING_ALLOW" && "$allow_in" == "-" ]]; then
            if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
                MCE_ALLOW_ACTION="clear"
            else
                MCE_ALLOW_ACTION="keep"
            fi
            MCE_ALLOW=""
            tty_printf '  %sWarning: SteamOS-MCE allowlist left unrestricted; any host on the network can send commands.%s\n' "$C_YELLOW" "$C_RESET"
            break
        elif normalized_allow="$(normalize_and_validate_mce_allow "$allow_in")"; then
            MCE_ALLOW_ACTION="set"
            MCE_ALLOW="$normalized_allow"
            break
        else
            tty_printf '  Invalid IP/CIDR allowlist. Enter comma-separated IPv4/IPv6 addresses or CIDRs (e.g. 192.168.1.0/24,10.0.0.5).\n'
        fi
    done

    if prompt_yes_no "Customize advanced SteamOS-MCE settings (port, local binary, Go version)?" "n"; then
        local port_in bin_in bin_norm go_in
        local port_prompt="  Listen port [${MCE_EXISTING_PORT:-5151}]: "
        while true; do
            prompt_input port_in "$port_prompt"
            port_in="$(trim_whitespace "$port_in")"
            if [[ -z "$port_in" ]]; then
                MCE_PORT_ACTION="keep"
                MCE_PORT=""
                break
            elif [[ "$port_in" == "5151" ]]; then
                if [[ -n "$MCE_EXISTING_PORT" ]]; then
                    MCE_PORT_ACTION="clear"
                else
                    MCE_PORT_ACTION="keep"
                fi
                MCE_PORT=""
                break
            elif [[ "$port_in" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port_in >= 1 && 10#$port_in <= 65535 )); then
                MCE_PORT_ACTION="set"
                MCE_PORT="$port_in"
                break
            else
                tty_printf '  Invalid port: must be an integer between 1 and 65535.\n'
            fi
        done

        while true; do
            prompt_input bin_in "  Path to precompiled local steamos-mce binary [auto-download/build]: "
            bin_in="$(trim_whitespace "$bin_in")"
            if [[ -z "$bin_in" ]]; then
                MCE_BIN=""
                break
            fi
            bin_norm="$(normalize_path "$bin_in")"
            if [[ ! -f "$bin_norm" ]]; then
                tty_printf '  File not found: %s\n' "$bin_norm"
            elif [[ ! -r "$bin_norm" ]]; then
                tty_printf '  File is not readable: %s\n' "$bin_norm"
            elif ! is_elf_binary "$bin_norm"; then
                tty_printf '  Not a valid Linux %s ELF binary: %s\n' "$ARCH" "$bin_norm"
            else
                MCE_BIN="$bin_norm"
                break
            fi
        done

        if [[ -z "$MCE_BIN" ]]; then
            while true; do
                prompt_input go_in "  Go version override if building from source (e.g. go1.24.0) [auto]: "
                go_in="$(trim_whitespace "$go_in")"
                if [[ -z "$go_in" ]]; then
                    GO_VERSION_OVERRIDE=""
                    break
                elif [[ "$go_in" =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
                    GO_VERSION_OVERRIDE="$go_in"
                    break
                else
                    tty_printf '  Invalid Go version: expected format like go1.24.0.\n'
                fi
            done
        fi
    fi
}

print_selected_plan() {
    tty_printf '\n%s=== Selected Configuration ===%s\n' "${C_BOLD}${C_GREEN}" "$C_RESET"

    if [[ "$DO_SSH" -eq 1 ]]; then
        local ssh_desc=""
        if [[ "${#SSH_KEYS[@]}" -gt 0 ]]; then
            ssh_desc="Enable (${#SSH_KEYS[@]} key entry/entries)"
        else
            ssh_desc="Enable (no extra keys)"
        fi
        if [[ "$SSH_DISABLE_PASSWORD_AUTH" -eq 1 ]]; then
            ssh_desc="${ssh_desc}, key-only login"
        fi
        tty_printf '  OpenSSH            : %s\n' "$ssh_desc"
    else
        tty_printf '  OpenSSH            : Skip\n'
    fi

    if [[ "$DO_WOL" -eq 1 ]]; then
        if [[ -n "$WOL_IFACE" ]]; then
            tty_printf '  Wake-on-LAN        : Enable (interface: %s)\n' "$WOL_IFACE"
        else
            tty_printf '  Wake-on-LAN        : Enable (all physical wired NICs)\n'
        fi
    else
        tty_printf '  Wake-on-LAN        : Skip\n'
    fi

    if [[ "$DO_CHROMOTING" -eq 1 ]]; then
        if has_crd_host_config; then
            tty_printf '  SteamOS-Chromoting : Upgrade & restart existing host\n'
        elif [[ "$CRD_PAIR_MODE" == "headless" || -n "$CRD_CODE" ]]; then
            local display_name="${CRD_NAME:-${HOST_NAME:-$(uname -n)}}"
            if [[ -n "$CRD_CODE" ]]; then
                tty_printf '  SteamOS-Chromoting : Install & pair via auth code (PIN: ******, name: %s)\n' "$display_name"
            else
                tty_printf '  SteamOS-Chromoting : Install & pair via headless auth code (code prompted after install, PIN: ******, name: %s)\n' "$display_name"
            fi
        elif [[ "$CRD_PAIR_MODE" == "gui" ]]; then
            tty_printf '  SteamOS-Chromoting : Install & launch GUI pairing wizard\n'
        else
            tty_printf '  SteamOS-Chromoting : Install only (pair later)\n'
        fi
    else
        tty_printf '  SteamOS-Chromoting : Skip\n'
    fi

    if [[ "$DO_MCE" -eq 1 ]]; then
        local planned_port="${MCE_EXISTING_PORT:-5151}"
        case "$MCE_PORT_ACTION" in
            set) planned_port="$MCE_PORT" ;;
            clear) planned_port="5151" ;;
        esac
        local planned_allow="$MCE_EXISTING_ALLOW"
        case "$MCE_ALLOW_ACTION" in
            set) planned_allow="$MCE_ALLOW" ;;
            clear) planned_allow="" ;;
        esac

        local mce_details="port ${planned_port}"
        if [[ -n "$planned_allow" ]]; then
            mce_details="${mce_details}, allow ${planned_allow}"
        else
            mce_details="${mce_details}, allowlist unrestricted (WARNING: any host on the network can trigger shutdown/hibernate)"
        fi
        if [[ -n "$MCE_BIN" ]]; then
            mce_details="${mce_details}, local binary ${MCE_BIN}"
        elif [[ -n "$GO_VERSION_OVERRIDE" ]]; then
            mce_details="${mce_details}, Go ${GO_VERSION_OVERRIDE}"
        fi
        tty_printf '  SteamOS-MCE        : Install (%s)\n' "$mce_details"
    else
        tty_printf '  SteamOS-MCE        : Skip\n'
    fi
    tty_printf '\n'
}

reconfigure_wizard_section() {
    tty_printf '\n  Reconfigure which section?\n'
    tty_printf '    1) OpenSSH Server\n'
    tty_printf '    2) Wake-on-LAN\n'
    tty_printf '    3) SteamOS-Chromoting\n'
    tty_printf '    4) SteamOS-MCE\n'
    tty_printf '    A) All sections (reset all)\n'
    tty_printf '    B) Back to summary\n'

    local sec=""
    while true; do
        prompt_input sec "  Section [A]: "
        sec="$(trim_whitespace "$sec")"
        case "${sec,,}" in
            1|ssh)
                reset_ssh_config
                prompt_ssh_config
                return 0
                ;;
            2|wol)
                reset_wol_config
                prompt_wol_config
                return 0
                ;;
            3|chromoting|crd)
                reset_chromoting_config
                prompt_chromoting_config
                return 0
                ;;
            4|mce)
                reset_mce_config
                prompt_mce_config
                return 0
                ;;
            ""|a|all)
                reset_config
                prompt_ssh_config
                prompt_wol_config
                prompt_chromoting_config
                prompt_mce_config
                return 0
                ;;
            b|back)
                return 0
                ;;
            *)
                tty_printf '  Please choose 1, 2, 3, 4, A, or B.\n'
                ;;
        esac
    done
}

run_interactive_wizard() {
    local host_name="${HOST_NAME:-$(uname -n)}"
    local action=""

    reset_config

    tty_printf '\n%s=== SteamOS Bootstrap Wizard ===%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    tty_printf 'User: %s | Host: %s | Arch: %s\n' "${CURRENT_USER:-$(id -un)}" "$host_name" "$ARCH"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        tty_printf '%s[DRY RUN — no system changes will be made]%s\n' "$C_YELLOW" "$C_RESET"
    fi
    tty_printf '%sSteamOS-safe: never modifies /usr or disables steamos-readonly.%s\n' "$C_DIM" "$C_RESET"
    tty_printf '%sPress Enter to accept defaults shown in [brackets].%s\n' "$C_DIM" "$C_RESET"

    prompt_ssh_config
    prompt_wol_config
    prompt_chromoting_config
    prompt_mce_config

    local proceed_prompt="Proceed with installation? [Y]es / [r]econfigure / [q]uit: "
    if [[ "$DRY_RUN" -eq 1 ]]; then
        proceed_prompt="Preview dry-run actions? [Y]es / [r]econfigure / [q]uit: "
    fi

    while true; do
        if [[ "$DO_SSH" -eq 0 && "$DO_WOL" -eq 0 && "$DO_CHROMOTING" -eq 0 && "$DO_MCE" -eq 0 ]]; then
            tty_printf '\nNo components selected.\n'
            prompt_input action "Reconfigure [r] or quit [Q]? "
            action="$(trim_whitespace "$action")"
            if [[ "${action,,}" == "r" || "${action,,}" == "reconfigure" ]]; then
                reconfigure_wizard_section
                continue
            fi
            log "No components selected. Exiting without changes."
            exit 0
        fi

        print_selected_plan

        while true; do
            prompt_input action "$proceed_prompt"
            action="$(trim_whitespace "$action")"
            case "${action,,}" in
                ""|y|yes)
                    return 0
                    ;;
                r|reconfigure)
                    reconfigure_wizard_section
                    break
                    ;;
                q|quit|n|no)
                    log "Cancelled by user. No changes were made."
                    exit 0
                    ;;
                *)
                    tty_printf '  Please enter y, r, or q.\n'
                    ;;
            esac
        done
    done
}

ensure_sudo_ready() {
    if [[ "$DO_SSH" -eq 0 && "$DO_WOL" -eq 0 && "$DO_MCE" -eq 0 ]]; then
        return 0
    fi

    local user_name="${CURRENT_USER:-$(id -un)}"
    local pw_status=""
    if command -v passwd >/dev/null 2>&1; then
        pw_status="$(passwd -S "$user_name" 2>/dev/null | awk '{print $2}' || true)"
    fi

    if [[ ( "$pw_status" == "NP" || "$pw_status" == "L" ) ]] && ! sudo -n true 2>/dev/null; then
        log "Fresh SteamOS account '${user_name}' has no password set yet."
        log "A password is required for sudo (system services) and SSH password login."
        if ! passwd </dev/tty; then
            die "Failed to set password for '${user_name}'."
        fi
    fi

    if ! sudo -n true 2>/dev/null; then
        log "Requesting sudo credentials for system service setup..."
        if ! sudo -v </dev/tty; then
            if [[ -z "$pw_status" ]]; then
                die "Failed to obtain sudo credentials. If your SteamOS account '${user_name}' has no password yet, run 'passwd' in Konsole first and re-run this script."
            else
                die "Failed to obtain sudo credentials for '${user_name}'."
            fi
        fi
    fi

    (
        sleep_pid=""
        trap '[[ -n "$sleep_pid" ]] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
        while kill -0 "$$" 2>/dev/null; do
            sudo -n true 2>/dev/null || break
            sleep 45 &
            sleep_pid=$!
            wait "$sleep_pid" 2>/dev/null || true
            sleep_pid=""
        done
    ) </dev/null >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
}

detect_ssh_unit() {
    local units
    units="$(systemctl list-unit-files --no-pager --no-legend sshd.service ssh.service 2>/dev/null || true)"
    if grep -q '^sshd\.service' <<< "$units"; then
        SSH_UNIT="sshd.service"
    elif grep -q '^ssh\.service' <<< "$units"; then
        SSH_UNIT="ssh.service"
    else
        SSH_UNIT="sshd.service"
    fi
}

install_ssh_keys() {
    if [[ "${#SSH_KEYS[@]}" -eq 0 ]]; then
        return 0
    fi

    local ssh_dir="$HOME/.ssh"
    local auth_file="$ssh_dir/authorized_keys"
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    local entry line path raw_key is_file added=0
    for entry in "${SSH_KEYS[@]}"; do
        is_file=0
        path=""
        raw_key=""
        case "$entry" in
            file:*)
                is_file=1
                path="${entry#file:}"
                ;;
            key:*)
                raw_key="${entry#key:}"
                ;;
            *)
                if [[ -f "$entry" ]]; then
                    is_file=1
                    path="$entry"
                else
                    raw_key="$entry"
                fi
                ;;
        esac

        if [[ "$is_file" -eq 1 ]]; then
            [[ -f "$path" && -r "$path" ]] || die "SSH key file is missing or not readable: $path"
            if is_private_key_file "$path"; then
                die "Refusing to install private key file into authorized_keys: $path"
            fi
            while IFS= read -r line || [[ -n "$line" ]]; do
                if append_authorized_key_line "$auth_file" "$line"; then
                    added=$((added + 1))
                fi
            done < "$path"
        elif append_authorized_key_line "$auth_file" "$raw_key"; then
            added=$((added + 1))
        fi
    done
    log "Added $added SSH public key(s) to $auth_file."
}

has_existing_ssh_authorized_keys() {
    local auth_file="$HOME/.ssh/authorized_keys"
    [[ -f "$auth_file" && -r "$auth_file" ]] || return 1
    grep -Eq '^[[:space:]]*[^#[:space:]]' "$auth_file" 2>/dev/null
}

sshd_supports_config_dropin() {
    local use_sudo="${1:-0}"
    local content=""
    if [[ -r "$SSHD_CONFIG_FILE" ]]; then
        content="$(cat "$SSHD_CONFIG_FILE" 2>/dev/null || true)"
    elif [[ "$use_sudo" -eq 1 ]]; then
        content="$(sudo cat "$SSHD_CONFIG_FILE" 2>/dev/null || true)"
    else
        return 1
    fi
    grep -Eq '^[[:space:]]*Include[[:space:]]+(/etc/ssh/)?sshd_config\.d/\*(\.conf)?([[:space:]]|$)' <<< "$content"
}

find_sshd_bin() {
    local candidate=""
    if candidate="$(command -v sshd 2>/dev/null)" && [[ -n "$candidate" ]]; then
        printf '%s' "$candidate"
        return 0
    fi
    for candidate in /usr/sbin/sshd /usr/bin/sshd; do
        if [[ -x "$candidate" ]]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
}

configure_ssh_hardening() {
    if [[ "$SSH_DISABLE_PASSWORD_AUTH" -ne 1 ]]; then
        return 0
    fi

    if ! has_existing_ssh_authorized_keys; then
        warn "Skipping SSH password-auth hardening: no authorized keys found in $HOME/.ssh/authorized_keys."
        return 0
    fi

    if ! sshd_supports_config_dropin 1; then
        warn "Skipping SSH password-auth hardening: $SSHD_CONFIG_FILE does not include /etc/ssh/sshd_config.d/*.conf."
        return 0
    fi

    local backup_file="$TMP_WORK_DIR/sshd-dropin.bak"
    local had_existing=0
    if sudo test -f "$SSHD_DROPIN_FILE" 2>/dev/null; then
        if sudo cat "$SSHD_DROPIN_FILE" > "$backup_file" 2>/dev/null; then
            had_existing=1
        fi
    fi

    local tmp_sshd="$TMP_WORK_DIR/90-steamos-bootstrap.conf"
    cat > "$tmp_sshd" <<'EOF'
# Managed by steamos-bootstrap
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

    sudo install -d -m 0755 "$(dirname "$SSHD_DROPIN_FILE")"
    sudo install -m 0644 "$tmp_sshd" "$SSHD_DROPIN_FILE"

    local sshd_bin=""
    sshd_bin="$(find_sshd_bin || true)"
    if [[ -n "$sshd_bin" ]]; then
        if ! sudo "$sshd_bin" -t 2>/dev/null; then
            if [[ "$had_existing" -eq 1 && -f "$backup_file" ]]; then
                sudo install -m 0644 "$backup_file" "$SSHD_DROPIN_FILE" || true
            else
                sudo rm -f "$SSHD_DROPIN_FILE" || true
            fi
            die "sshd configuration check failed after writing $SSHD_DROPIN_FILE; rolled back change."
        fi
    fi

    SSH_PASSWORD_AUTH_DISABLED=1
    log "Configured SSH key-only authentication in $SSHD_DROPIN_FILE."
}

enable_ssh() {
    next_step "Enabling SSH..."
    detect_ssh_unit
    install_ssh_keys
    configure_ssh_hardening

    local ssh_socket="${SSH_UNIT%.service}.socket"
    if systemctl is-active --quiet "$ssh_socket" 2>/dev/null || systemctl is-enabled --quiet "$ssh_socket" 2>/dev/null; then
        warn "Disabling ${ssh_socket} so ${SSH_UNIT} can manage port 22 directly."
        sudo systemctl disable --now "$ssh_socket" 2>/dev/null || warn "Could not disable ${ssh_socket}; ${SSH_UNIT} may conflict on port 22."
    fi

    sudo systemctl enable --now "$SSH_UNIT"
    if [[ "$SSH_PASSWORD_AUTH_DISABLED" -eq 1 ]]; then
        sudo systemctl reload-or-restart "$SSH_UNIT"
    fi

    if ! systemctl is-active --quiet "$SSH_UNIT"; then
        dump_unit_failure_logs "$SSH_UNIT"
        die "SSH service ($SSH_UNIT) failed to reach active state."
    fi
    log "SSH service ($SSH_UNIT) is enabled and active."
}

detect_ethernet_interfaces() {
    WOL_INTERFACES=()
    if [[ -n "$WOL_IFACE" ]]; then
        if [[ -d "${SYS_CLASS_NET}/${WOL_IFACE}" ]]; then
            WOL_INTERFACES+=("$WOL_IFACE")
        else
            warn "Interface '$WOL_IFACE' is not currently present under ${SYS_CLASS_NET}; persistent Wake-on-LAN rules will still be installed for it."
        fi
        return 0
    fi

    local net_path iface net_type
    for net_path in "${SYS_CLASS_NET}"/*; do
        [[ -e "$net_path" ]] || continue
        iface="${net_path##*/}"
        [[ "$iface" == "lo" ]] && continue
        [[ -e "$net_path/device" ]] || continue
        [[ -d "$net_path/wireless" || -d "$net_path/phy80211" ]] && continue
        net_type="$(cat "$net_path/type" 2>/dev/null || true)"
        [[ "$net_type" == "1" ]] || continue
        WOL_INTERFACES+=("$iface")
    done
}

enable_wol() {
    next_step "Enabling Wake-on-LAN..."
    detect_ethernet_interfaces

    local ethtool_bin=""
    ethtool_bin="$(command -v ethtool 2>/dev/null || true)"

    # Layer 1: NetworkManager persistent drop-in
    if [[ -d /etc/NetworkManager ]] || command -v nmcli >/dev/null 2>&1; then
        local tmp_nm="$TMP_WORK_DIR/90-steamos-wol.conf"
        if [[ -n "$WOL_IFACE" ]]; then
            cat > "$tmp_nm" <<EOF
[connection-steamos-wol]
match-device=interface-name:$WOL_IFACE
ethernet.wake-on-lan=magic
EOF
        else
            cat > "$tmp_nm" <<'EOF'
[connection]
ethernet.wake-on-lan=magic
EOF
        fi
        sudo install -d -m 0755 /etc/NetworkManager/conf.d
        sudo install -m 0644 "$tmp_nm" /etc/NetworkManager/conf.d/90-steamos-wol.conf
        WOL_NM_CONFIGURED=1
    fi

    # Layer 2: Update existing NetworkManager Ethernet profiles and reapply live
    if command -v nmcli >/dev/null 2>&1; then
        sudo nmcli general reload conf 2>/dev/null || true

        local uuid type dev bound_iface
        while IFS=':' read -r uuid type dev; do
            [[ "$type" == "802-3-ethernet" ]] || continue
            if [[ -n "$WOL_IFACE" ]]; then
                bound_iface="$(nmcli -g connection.interface-name connection show "$uuid" 2>/dev/null || true)"
                if [[ "$dev" != "$WOL_IFACE" && "$bound_iface" != "$WOL_IFACE" ]]; then
                    continue
                fi
            fi
            sudo nmcli connection modify "$uuid" 802-3-ethernet.wake-on-lan magic \
                || warn "Failed to update NetworkManager connection profile '$uuid'."
        done < <(nmcli -t -f UUID,TYPE,DEVICE connection show 2>/dev/null || true)

        local state
        while IFS=':' read -r type state dev; do
            [[ "$type" == "ethernet" && "$state" == "connected" ]] || continue
            if [[ -n "$WOL_IFACE" && "$dev" != "$WOL_IFACE" ]]; then
                continue
            fi
            if ! sudo nmcli device reapply "$dev" 2>/dev/null; then
                if [[ -z "$ethtool_bin" ]]; then
                    warn "Could not reapply Wake-on-LAN live on '$dev' via NetworkManager (and ethtool is not installed); reconnect the cable or reboot to activate."
                fi
            fi
        done < <(nmcli -t -f TYPE,STATE,DEVICE device status 2>/dev/null || true)
    fi

    # Layer 3: udev rule + immediate ethtool application (when ethtool is present)
    if [[ -n "$ethtool_bin" ]]; then
        local tmp_udev="$TMP_WORK_DIR/90-steamos-wol.rules"
        if [[ -n "$WOL_IFACE" ]]; then
            printf 'ACTION=="add|move", SUBSYSTEM=="net", KERNEL=="%s", RUN+="%s -s $name wol g"\n' \
                "$WOL_IFACE" "$ethtool_bin" > "$tmp_udev"
        else
            printf 'ACTION=="add", SUBSYSTEM=="net", DRIVERS=="?*", ATTR{type}=="1", ENV{DEVTYPE}!="wlan", RUN+="%s -s $name wol g"\n' \
                "$ethtool_bin" > "$tmp_udev"
        fi
        sudo install -d -m 0755 /etc/udev/rules.d
        sudo install -m 0644 "$tmp_udev" /etc/udev/rules.d/90-steamos-wol.rules
        sudo udevadm control --reload 2>/dev/null || true
        WOL_UDEV_CONFIGURED=1

        if [[ "${#WOL_INTERFACES[@]}" -gt 0 ]]; then
            local iface ethtool_out
            for iface in "${WOL_INTERFACES[@]}"; do
                ethtool_out="$(sudo "$ethtool_bin" "$iface" 2>/dev/null || true)"
                if printf '%s\n' "$ethtool_out" | grep -Eq 'Supports Wake-on:.*g'; then
                    sudo "$ethtool_bin" -s "$iface" wol g || warn "Failed to apply 'wol g' on $iface via ethtool."
                elif printf '%s\n' "$ethtool_out" | grep -q 'Supports Wake-on:'; then
                    warn "Interface '$iface' does not report MagicPacket ('g') Wake-on-LAN support."
                fi
            done
        fi
    fi

    if [[ "${#WOL_INTERFACES[@]}" -gt 0 ]]; then
        local iface wakeup_file wakeup_val
        for iface in "${WOL_INTERFACES[@]}"; do
            wakeup_file="${SYS_CLASS_NET}/${iface}/device/power/wakeup"
            if [[ -r "$wakeup_file" ]]; then
                wakeup_val="$(cat "$wakeup_file" 2>/dev/null || true)"
                if [[ "$wakeup_val" == "disabled" ]]; then
                    warn "Kernel wakeup (${wakeup_file}) is 'disabled' for '${iface}'; Wake-on-LAN may not wake this system until enabled or configured in BIOS/UEFI."
                fi
            fi
        done
    fi

    if [[ "$WOL_NM_CONFIGURED" -eq 0 && "$WOL_UDEV_CONFIGURED" -eq 0 ]]; then
        warn "Neither NetworkManager nor ethtool was found; Wake-on-LAN could not be configured automatically."
    else
        log "Wake-on-LAN (Magic Packet) configuration complete."
    fi
}

extract_crd_code_from_input() {
    local raw
    raw="$(trim_whitespace "$1")"
    [[ -z "$raw" ]] && return 0

    local candidate=""
    local re_dq='--code="([^"]*)"'
    local re_sq="--code='([^']*)'"
    local re_bare='--code=([^[:space:]"'"'"']+)'
    local re_sp_dq='--code[[:space:]]+"([^"]*)"'
    local re_sp_sq="--code[[:space:]]+'([^']*)'"
    local re_sp_bare='--code[[:space:]]+([^[:space:]"'"'"']+)'

    if [[ "$raw" =~ $re_dq ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ $re_sq ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ $re_bare ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ $re_sp_dq ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ $re_sp_sq ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ $re_sp_bare ]]; then
        candidate="${BASH_REMATCH[1]}"
    elif [[ "$raw" == *"--code"* ]]; then
        return 0
    else
        candidate="$(strip_matching_quotes "$raw")"
    fi

    candidate="$(trim_whitespace "$candidate")"
    if [[ -z "$candidate" || "$candidate" =~ [[:space:]] ]]; then
        return 0
    fi
    printf '%s' "$candidate"
}

has_crd_host_config() {
    compgen -G "$HOME/.config/chrome-remote-desktop/host#*.json" >/dev/null
}

install_chromoting() {
    next_step "Installing SteamOS-Chromoting..."
    local tarball="$TMP_WORK_DIR/steamos-chromoting.tar.gz"
    local extract_dir="$TMP_WORK_DIR/chromoting"

    local release_base="https://github.com/georgesak/SteamOS-Chromoting/releases/latest/download"
    local tarball_url="$CHROMOTING_TARBALL_URL"
    if [[ -n "$CHROMOTING_VERSION" ]]; then
        [[ "$CHROMOTING_VERSION" =~ ^[a-zA-Z0-9._+-]+$ ]] || die "Invalid CHROMOTING_VERSION tag: '$CHROMOTING_VERSION'"
        release_base="https://github.com/georgesak/SteamOS-Chromoting/releases/download/${CHROMOTING_VERSION}"
        tarball_url="${release_base}/steamos-chromoting-linux-x86_64.tar.gz"
    fi

    curl_download --retry 3 --retry-delay 2 -o "$tarball" "$tarball_url"
    verify_release_asset_sha256 "$tarball" "$tarball_url" "$release_base" "$CHROMOTING_SHA256" "SteamOS-Chromoting"
    verify_tarball_paths "$tarball"
    mkdir -p "$extract_dir"
    tar -xzf "$tarball" -C "$extract_dir"

    local pkg_dir="$extract_dir/steamos-chromoting"
    if [[ ! -f "$pkg_dir/cli/steamos-crd" ]]; then
        local found_cli
        found_cli="$(find "$extract_dir" -maxdepth 3 -path '*/cli/steamos-crd' -print -quit || true)"
        if [[ -z "$found_cli" ]]; then
            die "Could not locate cli/steamos-crd inside downloaded SteamOS-Chromoting archive."
        fi
        pkg_dir="$(cd "$(dirname "$found_cli")/.." && pwd)"
    fi

    chmod +x "$pkg_dir/cli/steamos-crd"
    local rt_sh
    for rt_sh in "$pkg_dir/runtime/"*.sh; do
        [[ -f "$rt_sh" ]] && chmod +x "$rt_sh"
    done
    if [[ -f "$pkg_dir/dist/steamos-crd-bridge" ]]; then
        chmod +x "$pkg_dir/dist/steamos-crd-bridge"
    fi

    "$pkg_dir/cli/steamos-crd" install

    local crd_bin="$HOME/.local/share/steamos-chromoting/bin/steamos-crd"
    [[ -x "$crd_bin" ]] || die "Expected SteamOS-Chromoting CLI not found or not executable: $crd_bin"
    if [[ "$CRD_PAIR_MODE" == "headless" || -n "$CRD_CODE" ]]; then
        local pair_code="$CRD_CODE"
        local raw_code="" parsed_code=""
        while true; do
            if [[ -z "$pair_code" ]]; then
                if ! has_tty; then
                    warn "No TTY available to enter Chrome Remote Desktop auth code; skipping pairing."
                    break
                fi
                tty_printf '\nChrome Remote Desktop headless pairing:\n'
                tty_printf '  Open https://remotedesktop.google.com/headless and copy the auth code or command.\n'
                prompt_input raw_code "  Auth code or headless command (Enter to skip pairing for now): "
                raw_code="$(trim_whitespace "$raw_code")"
                if [[ -z "$raw_code" ]]; then
                    warn "Skipped Chrome Remote Desktop pairing; run ${CRD_BIN_DISPLAY} gui install-wizard or setup later."
                    break
                fi
                parsed_code="$(extract_crd_code_from_input "$raw_code")"
                if [[ -z "$parsed_code" ]]; then
                    tty_printf '  Invalid auth code. Try again or press Enter to skip.\n'
                    continue
                fi
            else
                if [[ "$pair_code" == *"--code"* ]]; then
                    parsed_code="$(extract_crd_code_from_input "$pair_code")"
                else
                    parsed_code="$pair_code"
                fi
                if [[ -z "$parsed_code" ]]; then
                    warn "Provided Chrome Remote Desktop auth code is invalid."
                    pair_code=""
                    if has_tty && prompt_yes_no "  Enter a fresh auth code?" "y"; then
                        continue
                    fi
                    break
                fi
            fi

            local setup_args=("--code=$parsed_code")
            if [[ -n "$CRD_NAME" ]]; then
                setup_args+=("--name=$CRD_NAME")
            fi
            log "Registering host with Chrome Remote Desktop..."
            local setup_ok=0
            if [[ -n "$CRD_PIN" ]]; then
                local setup_help=""
                setup_help="$("$crd_bin" setup --help 2>&1 || true)"
                if grep -q -- '--pin-stdin' <<< "$setup_help"; then
                    setup_args+=("--pin-stdin")
                    if "$crd_bin" setup "${setup_args[@]}" <<< "$CRD_PIN"; then
                        setup_ok=1
                    fi
                else
                    setup_args+=("--pin=$CRD_PIN")
                    if "$crd_bin" setup "${setup_args[@]}"; then
                        setup_ok=1
                    fi
                fi
            else
                if "$crd_bin" setup "${setup_args[@]}"; then
                    setup_ok=1
                fi
            fi

            if [[ "$setup_ok" -eq 1 ]]; then
                break
            fi

            warn "Chrome Remote Desktop pairing failed (the auth code may have expired or been invalid)."
            pair_code=""
            CRD_CODE=""
            if has_tty && prompt_yes_no "  Try again with a fresh auth code?" "y"; then
                continue
            fi
            warn "Continuing without Chrome Remote Desktop pairing; pair later via: ${CRD_BIN_DISPLAY} gui install-wizard"
            break
        done
        CRD_PIN=""
        CRD_CODE=""
    elif has_crd_host_config; then
        log "Existing Chrome Remote Desktop registration detected; restarting services..."
        "$crd_bin" restart
    fi

    log "SteamOS-Chromoting installation complete."
}

is_elf_binary() {
    local file="$1"
    [[ -f "$file" && -r "$file" && -s "$file" ]] || return 1

    local hdr=""
    if command -v od >/dev/null 2>&1; then
        hdr="$(LC_ALL=C od -An -tx1 -N20 "$file" 2>/dev/null | tr -d ' \t\n\r' || true)"
    elif command -v hexdump >/dev/null 2>&1; then
        hdr="$(LC_ALL=C hexdump -vn20 -e '20/1 "%02x"' "$file" 2>/dev/null || true)"
    else
        return 1
    fi

    [[ "${#hdr}" -eq 40 && "${hdr:0:8}" == "7f454c46" ]] || return 1

    case "${GO_ARCH:-}" in
        amd64)
            [[ "${hdr:8:4}" == "0201" && "${hdr:36:4}" == "3e00" ]]
            ;;
        arm64)
            [[ "${hdr:8:4}" == "0201" && "${hdr:36:4}" == "b700" ]]
            ;;
        *)
            return 0
            ;;
    esac
}

resolve_go_version() {
    if [[ -n "$GO_VERSION_OVERRIDE" ]]; then
        printf '%s' "$GO_VERSION_OVERRIDE"
        return 0
    fi

    local detected=""
    detected="$(curl_https --max-time 30 --retry 2 "$GO_VERSION_URL" 2>/dev/null | head -n 1 | tr -d '\r\n' || true)"
    if [[ "$detected" =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        printf '%s' "$detected"
    else
        printf '%s' "$GO_FALLBACK_VERSION"
    fi
}

acquire_mce_binary() {
    local repo_dir="$1"
    local dest_bin="$2"

    # Tier 1: user-supplied binary
    if [[ -n "$MCE_BIN" ]]; then
        is_elf_binary "$MCE_BIN" || die "Supplied steamos-mce binary is not a valid Linux ${ARCH} ELF binary: $MCE_BIN"
        log "Using supplied steamos-mce binary: $MCE_BIN"
        cp -f "$MCE_BIN" "$dest_bin"
        chmod +x "$dest_bin"
        return 0
    fi

    # Tier 2: prebuilt GitHub Release binary (if available)
    local release_base="${MCE_RESOLVED_RELEASE_BASE:-$MCE_RELEASE_BASE_URL}"
    local release_urls=()
    if [[ -n "$GO_ARCH" ]]; then
        release_urls=(
            "${release_base}/steamos-mce-linux-${GO_ARCH}"
            "${release_base}/steamos-mce"
        )
    fi
    local url dl_tmp="$TMP_WORK_DIR/steamos-mce.dl"
    for url in "${release_urls[@]}"; do
        if curl_https --retry 2 -o "$dl_tmp" "$url" 2>/dev/null && is_elf_binary "$dl_tmp"; then
            verify_release_asset_sha256 "$dl_tmp" "$url" "$release_base" "$MCE_BIN_SHA256" "SteamOS-MCE binary"
            log "Downloaded prebuilt steamos-mce release binary."
            mv -f "$dl_tmp" "$dest_bin"
            chmod +x "$dest_bin"
            return 0
        fi
        rm -f "$dl_tmp"
    done

    # Tier 3: system Go toolchain (skipped if user explicitly requested a Go version override)
    if [[ -z "$GO_VERSION_OVERRIDE" ]] && command -v go >/dev/null 2>&1; then
        log "Building steamos-mce using system Go toolchain..."
        mkdir -p "$TMP_WORK_DIR/go-cache" "$TMP_WORK_DIR/gopath"
        if (
            cd "$repo_dir"
            CGO_ENABLED=0 GOOS=linux GOARCH="$GO_ARCH" GOTOOLCHAIN=local \
                GOCACHE="$TMP_WORK_DIR/go-cache" GOPATH="$TMP_WORK_DIR/gopath" \
                go build -trimpath -ldflags="-s -w" -o "$dest_bin" ./cmd/steamos-mce
        ); then
            chmod +x "$dest_bin"
            return 0
        fi
        rm -f "$dest_bin"
        warn "System Go build failed; falling back to ephemeral Go toolchain..."
    fi

    # Tier 4: ephemeral Go toolchain in TMP_WORK_DIR (deleted on exit)
    local go_ver go_url go_tar="$TMP_WORK_DIR/go.tar.gz" go_root="$TMP_WORK_DIR/go-toolchain"
    local go_sha_content="" go_sha256=""
    go_ver="$(resolve_go_version)"
    go_url="https://go.dev/dl/${go_ver}.linux-${GO_ARCH}.tar.gz"

    log "No prebuilt SteamOS-MCE release binary found; downloading ephemeral Go (${go_ver}) into ${TMP_WORK_DIR}..."
    curl_download --retry 3 --retry-delay 2 -o "$go_tar" "$go_url"

    go_sha_content="$(curl_https --max-time 30 --retry 2 "${go_url}.sha256" 2>/dev/null || true)"
    if [[ -z "$go_sha_content" ]]; then
        go_sha_content="$(curl_https --max-time 30 --retry 2 "https://dl.google.com/go/${go_ver}.linux-${GO_ARCH}.tar.gz.sha256" 2>/dev/null || true)"
    fi
    if [[ -n "$go_sha_content" ]]; then
        go_sha256="$(extract_sha256_from_manifest "$go_sha_content" "${go_ver}.linux-${GO_ARCH}.tar.gz")"
    fi
    if [[ -z "$go_sha256" ]]; then
        die "Could not retrieve official SHA256 checksum for Go (${go_ver})."
    fi
    verify_sha256 "$go_tar" "$go_sha256" "Go ${go_ver}"
    log "Verified SHA256 checksum for Go (${go_ver})."

    verify_tarball_paths "$go_tar"
    mkdir -p "$go_root" "$TMP_WORK_DIR/go-cache" "$TMP_WORK_DIR/gopath"
    tar -xzf "$go_tar" -C "$go_root"
    rm -f "$go_tar"

    log "Compiling steamos-mce (pure Go stdlib, static binary)..."
    (
        cd "$repo_dir"
        CGO_ENABLED=0 GOOS=linux GOARCH="$GO_ARCH" GOTOOLCHAIN=local \
            GOCACHE="$TMP_WORK_DIR/go-cache" GOPATH="$TMP_WORK_DIR/gopath" \
            "$go_root/go/bin/go" build -trimpath -ldflags="-s -w" -o "$dest_bin" ./cmd/steamos-mce
    )
    chmod +x "$dest_bin"
}

load_existing_mce_env() {
    local env_file="${1:-$MCE_ENV_FILE}"
    local use_sudo="${2:-0}"
    MCE_EXISTING_PORT=""
    MCE_EXISTING_ALLOW=""

    local content=""
    if [[ -r "$env_file" ]]; then
        content="$(cat "$env_file" 2>/dev/null || true)"
    elif [[ "$use_sudo" -eq 1 ]] && sudo -n test -r "$env_file" 2>/dev/null; then
        content="$(sudo -n cat "$env_file" 2>/dev/null || true)"
    else
        return 0
    fi

    local line trimmed val
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="$(trim_whitespace "$line")"
        [[ -z "$trimmed" || "$trimmed" == \#* ]] && continue
        if [[ "$trimmed" == STEAMOS_MCE_PORT=* ]]; then
            val="$(trim_whitespace "${trimmed#STEAMOS_MCE_PORT=}")"
            MCE_EXISTING_PORT="$(strip_matching_quotes "$val")"
        elif [[ "$trimmed" == STEAMOS_MCE_ALLOW=* ]]; then
            val="$(trim_whitespace "${trimmed#STEAMOS_MCE_ALLOW=}")"
            MCE_EXISTING_ALLOW="$(strip_matching_quotes "$val")"
        fi
    done <<< "$content"
}

configure_mce_env() {
    if [[ "$MCE_ALLOW_ACTION" == "keep" && "$MCE_PORT_ACTION" == "keep" ]]; then
        return 0
    fi

    local env_file="$MCE_ENV_FILE"
    local env_exists=0
    if sudo test -f "$env_file" 2>/dev/null; then
        env_exists=1
    fi
    if [[ "$env_exists" -eq 0 && "$MCE_ALLOW_ACTION" != "set" && "$MCE_PORT_ACTION" != "set" ]]; then
        return 0
    fi

    local tmp_env="$TMP_WORK_DIR/steamos-mce.env"
    : > "$tmp_env"

    if [[ "$env_exists" -eq 1 ]]; then
        local line trimmed
        while IFS= read -r line || [[ -n "$line" ]]; do
            trimmed="$(trim_whitespace "$line")"
            [[ "$MCE_ALLOW_ACTION" != "keep" && "$trimmed" == STEAMOS_MCE_ALLOW=* ]] && continue
            [[ "$MCE_PORT_ACTION" != "keep" && "$trimmed" == STEAMOS_MCE_PORT=* ]] && continue
            printf '%s\n' "$line" >> "$tmp_env"
        done < <(sudo cat "$env_file")
    fi

    if [[ "$MCE_ALLOW_ACTION" == "set" && -n "$MCE_ALLOW" ]]; then
        local validated_allow=""
        if ! validated_allow="$(normalize_and_validate_mce_allow "$MCE_ALLOW")"; then
            die "Invalid STEAMOS_MCE_ALLOW value: $MCE_ALLOW"
        fi
        MCE_ALLOW="$validated_allow"
        printf 'STEAMOS_MCE_ALLOW=%s\n' "$MCE_ALLOW" >> "$tmp_env"
    fi
    if [[ "$MCE_PORT_ACTION" == "set" && -n "$MCE_PORT" ]]; then
        printf 'STEAMOS_MCE_PORT=%s\n' "$MCE_PORT" >> "$tmp_env"
    fi

    sudo install -d -m 0755 "$(dirname "$env_file")"
    sudo install -m 0644 "$tmp_env" "$env_file"
    sudo systemctl restart steamos-mce.service
}

install_mce() {
    next_step "Installing SteamOS-MCE..."
    local tarball="$TMP_WORK_DIR/steamos-mce.tar.gz"
    local extract_dir="$TMP_WORK_DIR/mce-src"

    local mce_tag="" repo_url=""
    if [[ -n "$MCE_VERSION" ]]; then
        [[ "$MCE_VERSION" =~ ^[a-zA-Z0-9._+-]+$ ]] || die "Invalid MCE_VERSION tag: '$MCE_VERSION'"
        mce_tag="$MCE_VERSION"
    else
        mce_tag="$(resolve_github_latest_tag "georgesak/SteamOS-MCE")"
    fi

    if [[ -n "$mce_tag" ]]; then
        repo_url="https://github.com/georgesak/SteamOS-MCE/archive/refs/tags/${mce_tag}.tar.gz"
        MCE_RESOLVED_RELEASE_BASE="https://github.com/georgesak/SteamOS-MCE/releases/download/${mce_tag}"
        log "Resolved SteamOS-MCE release tag: ${mce_tag}"
    else
        repo_url="$MCE_REPO_TARBALL_URL"
        MCE_RESOLVED_RELEASE_BASE="$MCE_RELEASE_BASE_URL"
        warn "No tagged release found for SteamOS-MCE; falling back to 'main' branch archive."
    fi

    curl_download --retry 3 --retry-delay 2 -o "$tarball" "$repo_url"
    if [[ -n "$MCE_REPO_SHA256" ]]; then
        verify_sha256 "$tarball" "$MCE_REPO_SHA256" "SteamOS-MCE source archive"
        log "Verified pinned SHA256 checksum for SteamOS-MCE source archive."
    fi
    verify_tarball_paths "$tarball"
    mkdir -p "$extract_dir"
    tar -xzf "$tarball" -C "$extract_dir"

    local mce_repo
    mce_repo="$(find "$extract_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [[ -z "$mce_repo" || ! -f "$mce_repo/scripts/install.sh" ]]; then
        die "Could not locate SteamOS-MCE repository root inside downloaded archive."
    fi

    mkdir -p "$mce_repo/dist"
    local bin_dest="$mce_repo/dist/steamos-mce"
    acquire_mce_binary "$mce_repo" "$bin_dest"

    chmod +x "$mce_repo/scripts/install.sh"
    "$mce_repo/scripts/install.sh" --user "${CURRENT_USER:-$(id -un)}" --bin "$bin_dest"

    configure_mce_env

    if ! systemctl is-active --quiet steamos-mce.service; then
        dump_unit_failure_logs "steamos-mce.service"
        die "steamos-mce.service failed to reach active state."
    fi
    log "SteamOS-MCE installation complete."
}

print_dry_run_plan() {
    local user_name="${CURRENT_USER:-$(id -un)}"
    local host_name="${HOST_NAME:-$(uname -n)}"

    printf '\n=== Dry Run: Planned Actions (no changes made) ===\n'
    printf 'User / Host : %s@%s (%s)\n' "$user_name" "$host_name" "$ARCH"

    if [[ "$DO_SSH" -eq 1 ]]; then
        detect_ssh_unit
        printf '\n[OpenSSH]\n'
        printf '  Service   : Enable & start %s (disable conflicting socket if active)\n' "$SSH_UNIT"
        if [[ "${#SSH_KEYS[@]}" -gt 0 ]]; then
            printf '  Keys      : Append %d key entry/entries to %s/.ssh/authorized_keys\n' "${#SSH_KEYS[@]}" "$HOME"
        else
            printf '  Keys      : No extra keys to append\n'
        fi
        if [[ "$SSH_DISABLE_PASSWORD_AUTH" -eq 1 ]]; then
            printf '  Hardening : Write %s (key-only login, checked via sshd -t)\n' "$SSHD_DROPIN_FILE"
        fi
    else
        printf '\n[OpenSSH]\n  Action    : Skip\n'
    fi

    if [[ "$DO_WOL" -eq 1 ]]; then
        printf '\n[Wake-on-LAN]\n'
        printf '  Target    : %s\n' "${WOL_IFACE:-all physical wired NICs}"
        printf '  NM Config : /etc/NetworkManager/conf.d/90-steamos-wol.conf + Ethernet profiles\n'
        if command -v ethtool >/dev/null 2>&1; then
            printf '  Udev Rule : /etc/udev/rules.d/90-steamos-wol.rules + live ethtool wol g\n'
        else
            printf '  Udev Rule : Skip (ethtool not found)\n'
        fi
    else
        printf '\n[Wake-on-LAN]\n  Action    : Skip\n'
    fi

    if [[ "$DO_CHROMOTING" -eq 1 ]]; then
        local crd_url="$CHROMOTING_TARBALL_URL"
        if [[ -n "$CHROMOTING_VERSION" ]]; then
            crd_url="https://github.com/georgesak/SteamOS-Chromoting/releases/download/${CHROMOTING_VERSION}/steamos-chromoting-linux-x86_64.tar.gz"
        fi
        printf '\n[SteamOS-Chromoting]\n'
        printf '  Source    : %s\n' "$crd_url"
        printf '  Target    : %s/.local/share/steamos-chromoting\n' "$HOME"
        if has_crd_host_config; then
            printf '  Pairing   : Existing host config detected (upgrade & restart)\n'
        else
            case "$CRD_PAIR_MODE" in
                gui) printf '  Pairing   : Launch GUI wizard (%s gui install-wizard)\n' "$CRD_BIN_DISPLAY" ;;
                headless)
                    if [[ -n "$CRD_CODE" ]]; then
                        printf '  Pairing   : Headless setup with provided auth code & PIN (name: %s)\n' "${CRD_NAME:-$host_name}"
                    else
                        printf '  Pairing   : Headless setup (auth code prompted after install, name: %s)\n' "${CRD_NAME:-$host_name}"
                    fi
                    ;;
                *) printf '  Pairing   : Skip (install only)\n' ;;
            esac
        fi
    else
        printf '\n[SteamOS-Chromoting]\n  Action    : Skip\n'
    fi

    if [[ "$DO_MCE" -eq 1 ]]; then
        local planned_port="${MCE_EXISTING_PORT:-5151}"
        case "$MCE_PORT_ACTION" in
            set) planned_port="$MCE_PORT" ;;
            clear) planned_port="5151" ;;
        esac
        local planned_allow="$MCE_EXISTING_ALLOW"
        case "$MCE_ALLOW_ACTION" in
            set) planned_allow="$MCE_ALLOW" ;;
            clear) planned_allow="" ;;
        esac

        printf '\n[SteamOS-MCE]\n'
        if [[ -n "$MCE_VERSION" ]]; then
            printf '  Release   : Pinned tag %s\n' "$MCE_VERSION"
        else
            printf '  Release   : Latest GitHub release tag (fallback: main branch)\n'
        fi
        if [[ -n "$MCE_BIN" ]]; then
            printf '  Binary    : Local binary %s\n' "$MCE_BIN"
        elif [[ -n "$GO_VERSION_OVERRIDE" ]]; then
            printf '  Binary    : Release binary or build with Go %s\n' "$GO_VERSION_OVERRIDE"
        else
            printf '  Binary    : Prebuilt release binary, system Go, or ephemeral Go\n'
        fi
        printf '  Service   : Install steamos-mce.service (~/.local/bin/steamos-mce)\n'
        printf '  Env File  : %s (port: %s [%s], allowlist: %s [%s])\n' \
            "$MCE_ENV_FILE" "$planned_port" "$MCE_PORT_ACTION" "${planned_allow:-unrestricted}" "$MCE_ALLOW_ACTION"
    else
        printf '\n[SteamOS-MCE]\n  Action    : Skip\n'
    fi
    printf '\n'
    log "Dry run complete. No changes were made."
}

print_summary() {
    local user_name="${CURRENT_USER:-$(id -un)}"
    local host_name short_host
    host_name="${HOST_NAME:-$(uname -n)}"
    short_host="${host_name%%.*}"
    local ips="" primary_ip=""
    ips="$(detect_global_ipv4s)"
    primary_ip="$(detect_primary_ipv4)"

    printf '\n=== SteamOS Bootstrap Summary ===\n'
    printf 'User / Host : %s@%s\n' "$user_name" "$host_name"
    if [[ -n "$ips" ]]; then
        printf 'IPv4 Address: %s\n' "$ips"
    fi

    if [[ "$DO_SSH" -eq 1 ]]; then
        printf '\n[SSH]\n'
        printf '  Service   : %s (enabled & active)\n' "$SSH_UNIT"
        if [[ "$SSH_PASSWORD_AUTH_DISABLED" -eq 1 ]]; then
            printf '  Auth      : Public key only (%s)\n' "$SSHD_DROPIN_FILE"
        fi
        if [[ -n "$primary_ip" ]]; then
            printf '  Connect   : ssh %s@%s\n' "$user_name" "$primary_ip"
        else
            printf '  Connect   : ssh %s@%s.local\n' "$user_name" "$short_host"
        fi
    fi

    if [[ "$DO_WOL" -eq 1 ]]; then
        printf '\n[Wake-on-LAN]\n'
        local wol_layers=()
        [[ "$WOL_NM_CONFIGURED" -eq 1 ]] && wol_layers+=("/etc/NetworkManager/conf.d/90-steamos-wol.conf")
        [[ "$WOL_UDEV_CONFIGURED" -eq 1 ]] && wol_layers+=("/etc/udev/rules.d/90-steamos-wol.rules")
        if [[ "${#wol_layers[@]}" -gt 0 ]]; then
            printf '  Mode      : Magic Packet (g)\n'
            printf '  Config    : %s\n' "${wol_layers[*]}"
        else
            printf '  Status    : Not configured (NetworkManager and ethtool not found)\n'
        fi

        if [[ "${#WOL_INTERFACES[@]}" -gt 0 ]]; then
            local iface mac wol_state wakeup_file wakeup_val wol_notes
            for iface in "${WOL_INTERFACES[@]}"; do
                mac="$(cat "${SYS_CLASS_NET}/${iface}/address" 2>/dev/null || printf 'unknown')"
                wol_state=""
                if command -v ethtool >/dev/null 2>&1; then
                    wol_state="$(sudo -n ethtool "$iface" 2>/dev/null | awk -F':[[:space:]]+' '/^[[:space:]]*Wake-on:/ {print $2; exit}' || true)"
                fi
                wakeup_val=""
                wakeup_file="${SYS_CLASS_NET}/${iface}/device/power/wakeup"
                if [[ -r "$wakeup_file" ]]; then
                    wakeup_val="$(cat "$wakeup_file" 2>/dev/null || true)"
                fi
                wol_notes=""
                if [[ -n "$wol_state" ]]; then
                    wol_notes="Wake-on: ${wol_state}"
                fi
                if [[ "$wakeup_val" == "disabled" ]]; then
                    wol_notes="${wol_notes:+${wol_notes}, }power/wakeup: disabled"
                fi
                if [[ -n "$wol_notes" ]]; then
                    printf '  NIC       : %s (MAC %s, %s)\n' "$iface" "$mac" "$wol_notes"
                else
                    printf '  NIC       : %s (MAC %s)\n' "$iface" "$mac"
                fi
            done
        elif [[ -n "$WOL_IFACE" ]]; then
            printf '  NIC       : %s (not currently attached; rules active for future attach)\n' "$WOL_IFACE"
        else
            printf '  NIC       : None attached now (rules apply automatically when wired NIC connects)\n'
        fi
        printf '  BIOS Note : Ensure Wake-on-LAN / Power On by PCI-E is enabled and ErP is disabled.\n'
    fi

    if [[ "$DO_CHROMOTING" -eq 1 ]]; then
        printf '\n[SteamOS-Chromoting]\n'
        printf '  Installed : %s/.local/share/steamos-chromoting\n' "$HOME"
        if has_crd_host_config; then
            printf '  Status    : Registered and running\n'
            printf '  Access    : https://remotedesktop.google.com/access\n'
        else
            printf '  Status    : Installed (host registration pending)\n'
            printf '  Pair GUI  : %s gui install-wizard\n' "$CRD_BIN_DISPLAY"
            printf '  Pair CLI  : Open https://remotedesktop.google.com/headless then run:\n'
            printf '              %s setup --code="<AUTH_CODE>" --pin="<6_DIGIT_PIN>"\n' "$CRD_BIN_DISPLAY"
        fi
    fi

    if [[ "$DO_MCE" -eq 1 ]]; then
        load_existing_mce_env "$MCE_ENV_FILE" 1
        local port_display="${MCE_EXISTING_PORT:-5151}"
        printf '\n[SteamOS-MCE]\n'
        printf '  Service   : steamos-mce.service (enabled & active on port %s)\n' "$port_display"
        if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
            printf '  Allowlist : %s\n' "$MCE_EXISTING_ALLOW"
        else
            printf '  Allowlist : Unrestricted (WARNING: any host on the network can trigger shutdown/hibernate)\n'
            printf '              Restrict in %s (STEAMOS_MCE_ALLOW=192.168.1.0/24) then restart service.\n' "$MCE_ENV_FILE"
        fi
        printf '  Logs      : journalctl -u steamos-mce.service -f\n'
    fi
    printf '\n'
}

maybe_launch_crd_wizard() {
    if [[ "$DO_CHROMOTING" -ne 1 || -n "$CRD_CODE" ]] || has_crd_host_config; then
        return 0
    fi

    local crd_bin="$HOME/.local/share/steamos-chromoting/bin/steamos-crd"
    if [[ ! -x "$crd_bin" ]]; then
        return 0
    fi

    if [[ "$CRD_PAIR_MODE" == "gui" ]]; then
        if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
            log "Launching SteamOS-Chromoting pairing wizard..."
            "$crd_bin" gui install-wizard
        else
            warn "No active graphical session detected; run '${CRD_BIN_DISPLAY} gui install-wizard' from Desktop Mode to pair."
        fi
    fi
}

main() {
    parse_args "$@"
    init_colors
    preflight_early
    run_interactive_wizard

    if [[ "$DRY_RUN" -eq 1 ]]; then
        print_dry_run_plan
        return 0
    fi

    preflight_post_wizard
    ensure_sudo_ready

    STEP_TOTAL=$((DO_SSH + DO_WOL + DO_CHROMOTING + DO_MCE))
    STEP_CURRENT=0
    COMPLETED_STEPS=()

    if [[ "$DO_SSH" -eq 1 ]]; then
        enable_ssh
        COMPLETED_STEPS+=("SSH")
    fi
    if [[ "$DO_WOL" -eq 1 ]]; then
        enable_wol
        COMPLETED_STEPS+=("Wake-on-LAN")
    fi
    if [[ "$DO_CHROMOTING" -eq 1 ]]; then
        install_chromoting
        COMPLETED_STEPS+=("SteamOS-Chromoting")
    fi
    if [[ "$DO_MCE" -eq 1 ]]; then
        install_mce
        COMPLETED_STEPS+=("SteamOS-MCE")
    fi

    print_summary
    stop_sudo_keepalive
    cleanup_work_dir
    maybe_launch_crd_wizard
}

main "$@"
