#!/usr/bin/env bash
set -euo pipefail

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

ARCH=""
CHROMOTING_SUPPORTED=1
STEP_CURRENT=0
STEP_TOTAL=0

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
WOL_IFACE=""
WOL_INTERFACES=()
WOL_NM_CONFIGURED=0
WOL_UDEV_CONFIGURED=0
CRD_CODE=""
CRD_PIN=""
CRD_NAME=""
CRD_GUI_MODE="" # "", "always", "never"

MCE_BIN=""
MCE_ALLOW=""
MCE_PORT=""
GO_VERSION_OVERRIDE=""
MCE_EXISTING_PORT=""
MCE_EXISTING_ALLOW=""
MCE_PORT_ACTION="keep"  # "keep", "set", "clear"
MCE_ALLOW_ACTION="keep" # "keep", "set", "clear"

TMP_WORK_DIR=""
SUDO_KEEPALIVE_PID=""
SSH_UNIT="sshd.service"
GO_ARCH=""

reset_config() {
    DO_SSH=1
    DO_WOL=1
    DO_CHROMOTING=1
    DO_MCE=1

    SSH_KEYS=()
    WOL_IFACE=""
    WOL_INTERFACES=()
    WOL_NM_CONFIGURED=0
    WOL_UDEV_CONFIGURED=0
    CRD_CODE=""
    CRD_PIN=""
    CRD_NAME=""
    CRD_GUI_MODE=""

    MCE_BIN=""
    MCE_ALLOW=""
    MCE_PORT=""
    GO_VERSION_OVERRIDE=""
    MCE_EXISTING_PORT=""
    MCE_EXISTING_ALLOW=""
    MCE_PORT_ACTION="keep"
    MCE_ALLOW_ACTION="keep"
}

log() {
    printf '[steamos-bootstrap] %s\n' "$*"
}

warn() {
    printf '[steamos-bootstrap] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[steamos-bootstrap] ERROR: %s\n' "$*" >&2
    exit 1
}

next_step() {
    STEP_CURRENT=$((STEP_CURRENT + 1))
    log "Step ${STEP_CURRENT}/${STEP_TOTAL}: $*"
}

cleanup() {
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ -n "${TMP_WORK_DIR:-}" && -d "$TMP_WORK_DIR" ]]; then
        rm -rf "$TMP_WORK_DIR"
    fi
}
trap cleanup EXIT
trap 'printf "\n[steamos-bootstrap] Interrupted by user.\n" >&2; exit 130' INT

usage() {
    cat <<'EOF'
Usage: bootstrap.sh [-h|--help]

Interactive bootstrap wizard for a fresh SteamOS installation. Guides you
through enabling OpenSSH and Wake-on-LAN and installing SteamOS-Chromoting
and SteamOS-MCE without touching /usr or disabling steamos-readonly.

Run directly or pipe via curl:
  curl -fsSL https://raw.githubusercontent.com/georgesak/steamos-bootstrap/main/bootstrap.sh | bash
  ./bootstrap.sh

Options:
  -h, --help    Show this help message and exit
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
    printf "$@" >/dev/tty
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
    if [[ $# -eq 0 ]]; then
        return 0
    fi
    if [[ $# -eq 1 && ( "$1" == "-h" || "$1" == "--help" ) ]]; then
        usage
        exit 0
    fi
    die "This script is interactive and does not accept CLI options (got: $1). Run without arguments, or use --help."
}

preflight_early() {
    if [[ "$(id -u)" -eq 0 ]]; then
        die "Do not run this script as root or with sudo. Run as your normal SteamOS user (e.g. 'deck')."
    fi

    if ! has_tty; then
        die "Interactive terminal (/dev/tty) required. Run this script in Konsole or an interactive SSH session."
    fi

    local missing=()
    local cmd
    for cmd in curl tar systemctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
        die "Missing required command(s): ${missing[*]}"
    fi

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

preflight_post_wizard() {
    if [[ "$DO_SSH" -eq 1 || "$DO_WOL" -eq 1 || "$DO_MCE" -eq 1 ]]; then
        if ! command -v sudo >/dev/null 2>&1; then
            die "Missing required command(s): sudo"
        fi
    fi

    if [[ "$DO_MCE" -eq 1 && -z "$GO_ARCH" && -z "$MCE_BIN" ]]; then
        die "Unsupported CPU architecture for SteamOS-MCE automatic install: $ARCH"
    fi

    TMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/steamos-bootstrap.XXXXXX")"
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
                    tty_printf "    Refused: '%s' appears to be a private key. Provide a public key (.pub) instead.\n" "$cand"
                    continue
                fi
                if command -v ssh-keygen >/dev/null 2>&1 && ! ssh-keygen -l -f "$cand" >/dev/null 2>&1; then
                    tty_printf "    Warning: '%s' does not appear to contain valid SSH public key(s).\n" "$cand"
                    if ! prompt_yes_no "    Add it anyway?" "n"; then
                        continue
                    fi
                fi
                SSH_KEYS+=("file:$cand")
                tty_printf '    Added key file: %s\n' "$cand"
            elif is_private_key_string "$raw"; then
                tty_printf '    Refused: Input appears to be a private key. Provide a public key instead.\n'
            elif is_valid_ssh_pubkey_string "$raw"; then
                SSH_KEYS+=("key:$raw")
                tty_printf '    Added SSH public key.\n'
            elif [[ ( "$cand" == */* || "$cand" == *.pub ) && ! "$raw" =~ ^(ssh-|ecdsa-sha2-|sk-ssh-|sk-ecdsa-) ]]; then
                tty_printf '    File not found: %s\n' "$cand"
            else
                tty_printf '    Warning: Input does not look like a standard SSH public key.\n'
                if prompt_yes_no "    Add it anyway?" "n"; then
                    SSH_KEYS+=("key:$raw")
                fi
            fi
        done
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
            mac="$(cat "/sys/class/net/$iface/address" 2>/dev/null || printf 'unknown')"
            operstate="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || printf 'unknown')"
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
        CRD_GUI_MODE="never"
        return 0
    fi

    local default_choice="3"
    if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        default_choice="1"
    fi

    tty_printf '  How would you like to pair Chrome Remote Desktop?\n'
    tty_printf '    1) Launch GUI pairing wizard after install\n'
    tty_printf '    2) Pair now via headless auth code (https://remotedesktop.google.com/headless)\n'
    tty_printf '    3) Skip pairing for now (install only)\n'

    local choice raw_code extracted pin1 pin2
    while true; do
        prompt_input choice "  Choice [${default_choice}]: "
        choice="$(trim_whitespace "$choice")"
        [[ -z "$choice" ]] && choice="$default_choice"

        case "$choice" in
            1)
                CRD_GUI_MODE="always"
                break
                ;;
            2)
                CRD_GUI_MODE="never"
                while true; do
                    prompt_input raw_code "  Auth code (or full headless command snippet): "
                    raw_code="$(trim_whitespace "$raw_code")"
                    extracted="$(extract_crd_code_from_input "$raw_code")"
                    if [[ -n "$extracted" ]]; then
                        CRD_CODE="$raw_code"
                        break
                    fi
                    tty_printf '  Auth code cannot be empty.\n'
                done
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
                prompt_input CRD_NAME "  Display name [$(uname -n)]: "
                CRD_NAME="$(trim_whitespace "$CRD_NAME")"
                break
                ;;
            3)
                CRD_GUI_MODE="never"
                break
                ;;
            *)
                tty_printf '  Please choose 1, 2, or 3.\n'
                ;;
        esac
    done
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

    if prompt_yes_no "Customize SteamOS-MCE settings (port, IP allowlist, local binary)?" "n"; then
        local port_in allow_in bin_in bin_norm go_in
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

        local allow_prompt="  Allowed client CIDRs for STEAMOS_MCE_ALLOW (e.g. 192.168.1.0/24) [none]: "
        if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
            allow_prompt="  Allowed client CIDRs for STEAMOS_MCE_ALLOW [${MCE_EXISTING_ALLOW}, or 'none' to clear]: "
        fi
        while true; do
            prompt_input allow_in "$allow_prompt"
            allow_in="$(trim_whitespace "$allow_in")"
            if [[ "$allow_in" == *$'\n'* ]]; then
                tty_printf '  Value must not contain newlines.\n'
            elif [[ -z "$allow_in" ]]; then
                MCE_ALLOW_ACTION="keep"
                MCE_ALLOW=""
                break
            elif [[ "${allow_in,,}" == "none" ]] || [[ -n "$MCE_EXISTING_ALLOW" && "$allow_in" == "-" ]]; then
                if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
                    MCE_ALLOW_ACTION="clear"
                else
                    MCE_ALLOW_ACTION="keep"
                fi
                MCE_ALLOW=""
                break
            else
                MCE_ALLOW_ACTION="set"
                MCE_ALLOW="$allow_in"
                break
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
        if [[ "${#SSH_KEYS[@]}" -gt 0 ]]; then
            tty_printf '  OpenSSH            : Enable (%d key entry/entries)\n' "${#SSH_KEYS[@]}"
        else
            tty_printf '  OpenSSH            : Enable (no extra keys)\n'
        fi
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
        elif [[ -n "$CRD_CODE" ]]; then
            tty_printf '  SteamOS-Chromoting : Install & pair via auth code (PIN: ******, name: %s)\n' "${CRD_NAME:-$(uname -n)}"
        elif [[ "$CRD_GUI_MODE" == "always" ]]; then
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
            mce_details="${mce_details}, allowlist unrestricted"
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

run_interactive_wizard() {
    local host_name
    host_name="$(uname -n)"
    local action=""

    while true; do
        reset_config

        tty_printf '\n%s=== SteamOS Bootstrap Wizard ===%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
        tty_printf 'User: %s | Host: %s | Arch: %s\n' "$USER" "$host_name" "$ARCH"
        tty_printf '%sSteamOS-safe: never modifies /usr or disables steamos-readonly.%s\n' "$C_DIM" "$C_RESET"
        tty_printf '%sPress Enter to accept defaults shown in [brackets].%s\n' "$C_DIM" "$C_RESET"

        prompt_ssh_config
        prompt_wol_config
        prompt_chromoting_config
        prompt_mce_config

        if [[ "$DO_SSH" -eq 0 && "$DO_WOL" -eq 0 && "$DO_CHROMOTING" -eq 0 && "$DO_MCE" -eq 0 ]]; then
            tty_printf '\nNo components selected.\n'
            prompt_input action "Reconfigure [r] or quit [Q]? "
            action="$(trim_whitespace "$action")"
            if [[ "${action,,}" == "r" || "${action,,}" == "reconfigure" ]]; then
                continue
            fi
            log "No components selected. Exiting without changes."
            exit 0
        fi

        print_selected_plan

        while true; do
            prompt_input action "Proceed with installation? [Y]es / [r]econfigure / [q]uit: "
            action="$(trim_whitespace "$action")"
            case "${action,,}" in
                ""|y|yes)
                    return 0
                    ;;
                r|reconfigure)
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

    local pw_status=""
    if command -v passwd >/dev/null 2>&1; then
        pw_status="$(passwd -S "$USER" 2>/dev/null | awk '{print $2}' || true)"
    fi

    if [[ ( "$pw_status" == "NP" || "$pw_status" == "L" ) ]] && ! sudo -n true 2>/dev/null; then
        log "Fresh SteamOS account '$USER' has no password set yet."
        log "A password is required for sudo (system services) and SSH password login."
        if has_tty; then
            passwd </dev/tty
        else
            die "No interactive TTY available to set a password. Run 'passwd' in Konsole first, then re-run this script."
        fi
    fi

    if ! sudo -n true 2>/dev/null; then
        log "Requesting sudo credentials for system service setup..."
        if has_tty; then
            sudo -v </dev/tty
        else
            sudo -v
        fi
    fi

    (
        while kill -0 "$$" 2>/dev/null; do
            sudo -n true 2>/dev/null || break
            sleep 45
        done
    ) &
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

enable_ssh() {
    next_step "Enabling SSH..."
    detect_ssh_unit
    sudo systemctl enable --now "$SSH_UNIT"
    install_ssh_keys

    if ! systemctl is-active --quiet "$SSH_UNIT"; then
        die "SSH service ($SSH_UNIT) failed to reach active state."
    fi
    log "SSH service ($SSH_UNIT) is enabled and active."
}

detect_ethernet_interfaces() {
    WOL_INTERFACES=()
    if [[ -n "$WOL_IFACE" ]]; then
        if [[ -d "/sys/class/net/$WOL_IFACE" ]]; then
            WOL_INTERFACES+=("$WOL_IFACE")
        else
            warn "Interface '$WOL_IFACE' is not currently present under /sys/class/net; persistent Wake-on-LAN rules will still be installed for it."
        fi
        return 0
    fi

    local net_path iface net_type
    for net_path in /sys/class/net/*; do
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
            sudo nmcli connection modify "$uuid" 802-3-ethernet.wake-on-lan magic
        done < <(nmcli -t -f UUID,TYPE,DEVICE connection show 2>/dev/null || true)

        local state
        while IFS=':' read -r dev type state; do
            [[ "$type" == "ethernet" && "$state" == "connected" ]] || continue
            if [[ -n "$WOL_IFACE" && "$dev" != "$WOL_IFACE" ]]; then
                continue
            fi
            sudo nmcli device reapply "$dev" 2>/dev/null || true
        done < <(nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null || true)
    fi

    # Layer 3: udev rule + immediate ethtool application (when ethtool is present)
    local ethtool_bin=""
    ethtool_bin="$(command -v ethtool 2>/dev/null || true)"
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

    if [[ "$WOL_NM_CONFIGURED" -eq 0 && "$WOL_UDEV_CONFIGURED" -eq 0 ]]; then
        warn "Neither NetworkManager nor ethtool was found; Wake-on-LAN could not be configured automatically."
    else
        log "Wake-on-LAN (Magic Packet) configuration complete."
    fi
}

extract_crd_code_from_input() {
    local raw="$1"
    # Accept either a raw OAuth code ("4/0A...") or the full Google headless command snippet.
    if [[ "$raw" =~ --code=[\"\']?([^\"\'\ ]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '%s' "$raw"
    fi
}

has_crd_host_config() {
    compgen -G "$HOME/.config/chrome-remote-desktop/host#*.json" >/dev/null
}

install_chromoting() {
    next_step "Installing SteamOS-Chromoting..."
    local tarball="$TMP_WORK_DIR/steamos-chromoting.tar.gz"
    local extract_dir="$TMP_WORK_DIR/chromoting"

    curl -fsSL --retry 3 --retry-delay 2 -o "$tarball" "$CHROMOTING_TARBALL_URL"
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

    chmod +x "$pkg_dir/cli/steamos-crd" "$pkg_dir/runtime/"*.sh
    if [[ -f "$pkg_dir/dist/steamos-crd-bridge" ]]; then
        chmod +x "$pkg_dir/dist/steamos-crd-bridge"
    fi

    "$pkg_dir/cli/steamos-crd" install

    local crd_bin="$HOME/.local/share/steamos-chromoting/bin/steamos-crd"
    if [[ -n "$CRD_CODE" ]]; then
        local parsed_code
        parsed_code="$(extract_crd_code_from_input "$CRD_CODE")"
        local setup_args=("--code=$parsed_code")
        if [[ -n "$CRD_PIN" ]]; then
            setup_args+=("--pin=$CRD_PIN")
        fi
        if [[ -n "$CRD_NAME" ]]; then
            setup_args+=("--name=$CRD_NAME")
        fi
        log "Registering host with Chrome Remote Desktop..."
        "$crd_bin" setup "${setup_args[@]}"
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
    detected="$(curl -fsSL --retry 2 "$GO_VERSION_URL" 2>/dev/null | head -n 1 | tr -d '\r\n' || true)"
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
    local release_urls=()
    if [[ -n "$GO_ARCH" ]]; then
        release_urls=(
            "${MCE_RELEASE_BASE_URL}/steamos-mce-linux-${GO_ARCH}"
            "${MCE_RELEASE_BASE_URL}/steamos-mce"
        )
    fi
    local url dl_tmp="$TMP_WORK_DIR/steamos-mce.dl"
    for url in "${release_urls[@]}"; do
        if curl -fsSL --retry 2 -o "$dl_tmp" "$url" 2>/dev/null && is_elf_binary "$dl_tmp"; then
            log "Downloaded prebuilt steamos-mce release binary."
            mv -f "$dl_tmp" "$dest_bin"
            chmod +x "$dest_bin"
            return 0
        fi
        rm -f "$dl_tmp"
    done

    # Tier 3: system Go toolchain
    if command -v go >/dev/null 2>&1; then
        log "Building steamos-mce using system Go toolchain..."
        (
            cd "$repo_dir"
            CGO_ENABLED=0 GOOS=linux GOARCH="$GO_ARCH" \
                go build -trimpath -ldflags="-s -w" -o "$dest_bin" ./cmd/steamos-mce
        )
        chmod +x "$dest_bin"
        return 0
    fi

    # Tier 4: ephemeral Go toolchain in TMP_WORK_DIR (deleted on exit)
    local go_ver go_url go_tar="$TMP_WORK_DIR/go.tar.gz" go_root="$TMP_WORK_DIR/go-toolchain"
    go_ver="$(resolve_go_version)"
    go_url="https://go.dev/dl/${go_ver}.linux-${GO_ARCH}.tar.gz"

    log "No prebuilt SteamOS-MCE release binary found; downloading ephemeral Go (${go_ver}) into /tmp..."
    curl -fsSL --retry 3 --retry-delay 2 -o "$go_tar" "$go_url"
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

    curl -fsSL --retry 3 --retry-delay 2 -o "$tarball" "$MCE_REPO_TARBALL_URL"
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
    "$mce_repo/scripts/install.sh" --user "$USER" --bin "$bin_dest"

    configure_mce_env

    if ! systemctl is-active --quiet steamos-mce.service; then
        die "steamos-mce.service failed to reach active state."
    fi
    log "SteamOS-MCE installation complete."
}

print_summary() {
    local host_name
    host_name="$(uname -n)"
    local ips=""
    if command -v ip >/dev/null 2>&1; then
        ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ' | sed 's/ *$//' || true)"
    fi

    printf '\n=== SteamOS Bootstrap Summary ===\n'
    printf 'User / Host : %s@%s\n' "$USER" "$host_name"
    if [[ -n "$ips" ]]; then
        printf 'IPv4 Address: %s\n' "$ips"
    fi

    if [[ "$DO_SSH" -eq 1 ]]; then
        printf '\n[SSH]\n'
        printf '  Service   : %s (enabled & active)\n' "$SSH_UNIT"
        if [[ -n "$ips" ]]; then
            local first_ip="${ips%% *}"
            printf '  Connect   : ssh %s@%s\n' "$USER" "$first_ip"
        else
            printf '  Connect   : ssh %s@%s.local\n' "$USER" "$host_name"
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
            local iface mac wol_state
            for iface in "${WOL_INTERFACES[@]}"; do
                mac="$(cat "/sys/class/net/$iface/address" 2>/dev/null || printf 'unknown')"
                wol_state=""
                if command -v ethtool >/dev/null 2>&1; then
                    wol_state="$(sudo ethtool "$iface" 2>/dev/null | awk -F': ' '/^[[:space:]]*Wake-on:/ {print $2; exit}' || true)"
                fi
                if [[ -n "$wol_state" ]]; then
                    printf '  NIC       : %s (MAC %s, Wake-on: %s)\n' "$iface" "$mac" "$wol_state"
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
            printf '  Pair GUI  : steamos-crd gui\n'
            printf '  Pair CLI  : Open https://remotedesktop.google.com/headless then run:\n'
            printf '              ~/.local/share/steamos-chromoting/bin/steamos-crd setup --code="<AUTH_CODE>" --pin="<6_DIGIT_PIN>"\n'
        fi
    fi

    if [[ "$DO_MCE" -eq 1 ]]; then
        load_existing_mce_env "$MCE_ENV_FILE" 1
        local port_display="${MCE_EXISTING_PORT:-5151}"
        printf '\n[SteamOS-MCE]\n'
        printf '  Service   : steamos-mce.service (enabled & active on port %s)\n' "$port_display"
        if [[ -n "$MCE_EXISTING_ALLOW" ]]; then
            printf '  Allowlist : %s\n' "$MCE_EXISTING_ALLOW"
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

    if [[ "$CRD_GUI_MODE" == "always" ]]; then
        if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
            log "Launching SteamOS-Chromoting pairing wizard..."
            "$crd_bin" gui install-wizard
        else
            warn "No active graphical session detected; run 'steamos-crd gui install-wizard' from Desktop Mode to pair."
        fi
    fi
}

main() {
    parse_args "$@"
    init_colors
    preflight_early
    run_interactive_wizard
    preflight_post_wizard
    ensure_sudo_ready

    STEP_TOTAL=$((DO_SSH + DO_WOL + DO_CHROMOTING + DO_MCE))
    STEP_CURRENT=0

    if [[ "$DO_SSH" -eq 1 ]]; then
        enable_ssh
    fi
    if [[ "$DO_WOL" -eq 1 ]]; then
        enable_wol
    fi
    if [[ "$DO_CHROMOTING" -eq 1 ]]; then
        install_chromoting
    fi
    if [[ "$DO_MCE" -eq 1 ]]; then
        install_mce
    fi

    print_summary
    maybe_launch_crd_wizard
}

main "$@"
