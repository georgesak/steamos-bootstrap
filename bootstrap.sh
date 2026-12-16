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
MCE_RELEASE_URLS=(
    "https://github.com/georgesak/SteamOS-MCE/releases/latest/download/steamos-mce-linux-amd64"
    "https://github.com/georgesak/SteamOS-MCE/releases/latest/download/steamos-mce"
)
GO_VERSION_URL="https://go.dev/VERSION?m=text"
GO_FALLBACK_VERSION="go1.24.0"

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

TMP_WORK_DIR=""
SUDO_KEEPALIVE_PID=""
SSH_UNIT="sshd.service"
GO_ARCH=""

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

cleanup() {
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ -n "${TMP_WORK_DIR:-}" && -d "$TMP_WORK_DIR" ]]; then
        rm -rf "$TMP_WORK_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: bootstrap.sh [options]

Bootstrap a fresh SteamOS installation by enabling SSH and Wake-on-LAN and
installing SteamOS-Chromoting and SteamOS-MCE without touching /usr or
disabling steamos-readonly.

Component selection:
  --skip-ssh              Skip enabling the SSH service
  --skip-wol              Skip enabling Wake-on-LAN
  --skip-chromoting       Skip installing SteamOS-Chromoting
  --skip-mce              Skip installing SteamOS-MCE

SSH options:
  --ssh-key <key|path>    Add an SSH public key string or .pub file to ~/.ssh/authorized_keys
                          (can be specified multiple times)

Wake-on-LAN options:
  --wol-iface <iface>     Target a specific Ethernet interface (default: all physical wired NICs)

SteamOS-Chromoting options:
  --crd-code <code|cmd>   OAuth code (or pasted snippet) from https://remotedesktop.google.com/headless
  --crd-pin <digits>      6+ digit PIN for Chrome Remote Desktop host registration
  --crd-name <name>       Display name for Chrome Remote Desktop
  --crd-gui               Launch the Chromoting GUI pairing wizard after install if unregistered
  --no-crd-gui            Do not prompt to launch the Chromoting GUI pairing wizard

SteamOS-MCE options:
  --mce-bin <path>        Use a precompiled local steamos-mce binary instead of downloading/building
  --mce-allow <cidrs>     Set STEAMOS_MCE_ALLOW in /etc/default/steamos-mce (e.g. 192.168.1.0/24)
  --mce-port <port>       Set STEAMOS_MCE_PORT in /etc/default/steamos-mce (1-65535, default 5151)
  --go-version <goX.Y.Z>  Override Go toolchain version if building SteamOS-MCE from source

General:
  -h, --help              Show this help message and exit
EOF
}

has_tty() {
    (: </dev/tty) 2>/dev/null
}

require_arg_value() {
    local flag="$1"
    local argc="$2"
    if [[ "$argc" -lt 2 ]]; then
        die "Missing value for $flag"
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-ssh)
                DO_SSH=0
                shift
                ;;
            --skip-wol)
                DO_WOL=0
                shift
                ;;
            --skip-chromoting)
                DO_CHROMOTING=0
                shift
                ;;
            --skip-mce)
                DO_MCE=0
                shift
                ;;
            --ssh-key)
                require_arg_value "$1" "$#"
                SSH_KEYS+=("$2")
                shift 2
                ;;
            --ssh-key=*)
                SSH_KEYS+=("${1#--ssh-key=}")
                shift
                ;;
            --wol-iface)
                require_arg_value "$1" "$#"
                WOL_IFACE="$2"
                shift 2
                ;;
            --wol-iface=*)
                WOL_IFACE="${1#--wol-iface=}"
                shift
                ;;
            --crd-code)
                require_arg_value "$1" "$#"
                CRD_CODE="$2"
                shift 2
                ;;
            --crd-code=*)
                CRD_CODE="${1#--crd-code=}"
                shift
                ;;
            --crd-pin)
                require_arg_value "$1" "$#"
                CRD_PIN="$2"
                shift 2
                ;;
            --crd-pin=*)
                CRD_PIN="${1#--crd-pin=}"
                shift
                ;;
            --crd-name)
                require_arg_value "$1" "$#"
                CRD_NAME="$2"
                shift 2
                ;;
            --crd-name=*)
                CRD_NAME="${1#--crd-name=}"
                shift
                ;;
            --crd-gui)
                CRD_GUI_MODE="always"
                shift
                ;;
            --no-crd-gui)
                CRD_GUI_MODE="never"
                shift
                ;;
            --mce-bin)
                require_arg_value "$1" "$#"
                MCE_BIN="$2"
                shift 2
                ;;
            --mce-bin=*)
                MCE_BIN="${1#--mce-bin=}"
                shift
                ;;
            --mce-allow)
                require_arg_value "$1" "$#"
                MCE_ALLOW="$2"
                shift 2
                ;;
            --mce-allow=*)
                MCE_ALLOW="${1#--mce-allow=}"
                shift
                ;;
            --mce-port)
                require_arg_value "$1" "$#"
                MCE_PORT="$2"
                shift 2
                ;;
            --mce-port=*)
                MCE_PORT="${1#--mce-port=}"
                shift
                ;;
            --go-version)
                require_arg_value "$1" "$#"
                GO_VERSION_OVERRIDE="$2"
                shift 2
                ;;
            --go-version=*)
                GO_VERSION_OVERRIDE="${1#--go-version=}"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown argument: $1 (use --help for usage)"
                ;;
        esac
    done

    if [[ -n "$WOL_IFACE" && ! "$WOL_IFACE" =~ ^[a-zA-Z0-9._:@-]+$ ]]; then
        die "Invalid --wol-iface '$WOL_IFACE': contains unsupported characters."
    fi

    if [[ -n "$CRD_PIN" && ! "$CRD_PIN" =~ ^[0-9]{6,}$ ]]; then
        die "Invalid --crd-pin: PIN must be at least 6 numeric digits (0-9)."
    fi

    if [[ -n "$MCE_PORT" ]]; then
        if [[ ! "$MCE_PORT" =~ ^[0-9]+$ ]] || (( MCE_PORT < 1 || MCE_PORT > 65535 )); then
            die "Invalid --mce-port '$MCE_PORT': must be an integer between 1 and 65535."
        fi
    fi

    if [[ -n "$MCE_ALLOW" && "$MCE_ALLOW" == *$'\n'* ]]; then
        die "Invalid --mce-allow: value must not contain newlines."
    fi

    if [[ -n "$GO_VERSION_OVERRIDE" && ! "$GO_VERSION_OVERRIDE" =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        die "Invalid --go-version '$GO_VERSION_OVERRIDE': expected format like go1.24.0."
    fi

    if [[ -n "$MCE_BIN" && ! -f "$MCE_BIN" ]]; then
        die "Specified --mce-bin file does not exist: $MCE_BIN"
    fi
}

preflight_checks() {
    if [[ "$(id -u)" -eq 0 ]]; then
        die "Do not run this script as root or with sudo. Run as your normal SteamOS user (e.g. 'deck')."
    fi

    if [[ "$DO_SSH" -eq 0 && "$DO_WOL" -eq 0 && "$DO_CHROMOTING" -eq 0 && "$DO_MCE" -eq 0 ]]; then
        log "All steps skipped (--skip-ssh, --skip-wol, --skip-chromoting, --skip-mce). Nothing to do."
        exit 0
    fi

    local missing=()
    local cmd
    for cmd in curl tar systemctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ "$DO_SSH" -eq 1 || "$DO_WOL" -eq 1 || "$DO_MCE" -eq 1 ]]; then
        if ! command -v sudo >/dev/null 2>&1; then
            missing+=("sudo")
        fi
    fi
    if [[ "${#missing[@]}" -gt 0 ]]; then
        die "Missing required command(s): ${missing[*]}"
    fi

    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64)
            GO_ARCH="amd64"
            ;;
        aarch64|arm64)
            GO_ARCH="arm64"
            if [[ "$DO_CHROMOTING" -eq 1 ]]; then
                die "SteamOS-Chromoting release tarball requires x86_64 (detected '$arch'). Use --skip-chromoting if unintended."
            fi
            ;;
        *)
            if [[ "$DO_CHROMOTING" -eq 1 || "$DO_MCE" -eq 1 ]]; then
                die "Unsupported CPU architecture: $arch"
            fi
            ;;
    esac

    TMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/steamos-bootstrap.XXXXXX")"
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
    if systemctl list-unit-files sshd.service 2>/dev/null | grep -q '^sshd\.service'; then
        SSH_UNIT="sshd.service"
    elif systemctl list-unit-files ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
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

    local entry line added=0
    for entry in "${SSH_KEYS[@]}"; do
        if [[ -f "$entry" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="${line%$'\r'}"
                [[ -z "$line" ]] && continue
                if ! grep -qxF -- "$line" "$auth_file"; then
                    printf '%s\n' "$line" >> "$auth_file"
                    added=$((added + 1))
                fi
            done < "$entry"
        else
            line="${entry%$'\r'}"
            if [[ -n "$line" ]] && ! grep -qxF -- "$line" "$auth_file"; then
                printf '%s\n' "$line" >> "$auth_file"
                added=$((added + 1))
            fi
        fi
    done
    log "Added $added SSH public key(s) to $auth_file."
}

enable_ssh() {
    log "Step 1/4: Enabling SSH..."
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
    log "Step 2/4: Enabling Wake-on-LAN..."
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
            printf 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="%s", RUN+="%s -s $name wol g"\n' \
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
    find "$HOME/.config/chrome-remote-desktop" -maxdepth 1 -name 'host#*.json' 2>/dev/null | grep -q .
}

install_chromoting() {
    log "Step 3/4: Installing SteamOS-Chromoting..."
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
    [[ -s "$file" ]] || return 1
    local magic=""
    if command -v od >/dev/null 2>&1; then
        magic="$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \t\n\r')"
        [[ "$magic" == "7f454c46" ]]
    else
        # Fallback: verify ELF header via head + tr
        magic="$(LC_ALL=C head -c 4 "$file" 2>/dev/null | tr -d '\177' || true)"
        [[ "$magic" == "ELF" ]]
    fi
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
        log "Using supplied steamos-mce binary: $MCE_BIN"
        cp -f "$MCE_BIN" "$dest_bin"
        chmod +x "$dest_bin"
        return 0
    fi

    # Tier 2: prebuilt GitHub Release binary (if available)
    local url dl_tmp="$TMP_WORK_DIR/steamos-mce.dl"
    for url in "${MCE_RELEASE_URLS[@]}"; do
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

configure_mce_env() {
    if [[ -z "$MCE_ALLOW" && -z "$MCE_PORT" ]]; then
        return 0
    fi

    local env_file="/etc/default/steamos-mce"
    local tmp_env="$TMP_WORK_DIR/steamos-mce.env"
    : > "$tmp_env"

    if sudo test -f "$env_file" 2>/dev/null; then
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -n "$MCE_ALLOW" && "$line" == STEAMOS_MCE_ALLOW=* ]] && continue
            [[ -n "$MCE_PORT" && "$line" == STEAMOS_MCE_PORT=* ]] && continue
            printf '%s\n' "$line" >> "$tmp_env"
        done < <(sudo cat "$env_file")
    fi

    if [[ -n "$MCE_ALLOW" ]]; then
        printf 'STEAMOS_MCE_ALLOW=%s\n' "$MCE_ALLOW" >> "$tmp_env"
    fi
    if [[ -n "$MCE_PORT" ]]; then
        printf 'STEAMOS_MCE_PORT=%s\n' "$MCE_PORT" >> "$tmp_env"
    fi

    sudo install -d -m 0755 /etc/default
    sudo install -m 0644 "$tmp_env" "$env_file"
    sudo systemctl restart steamos-mce.service
}

install_mce() {
    log "Step 4/4: Installing SteamOS-MCE..."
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
        local port_display="${MCE_PORT:-5151}"
        printf '\n[SteamOS-MCE]\n'
        printf '  Service   : steamos-mce.service (enabled & active on port %s)\n' "$port_display"
        if [[ -n "$MCE_ALLOW" ]]; then
            printf '  Allowlist : %s\n' "$MCE_ALLOW"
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

    if [[ "$CRD_GUI_MODE" == "never" ]]; then
        return 0
    fi

    if [[ "$CRD_GUI_MODE" == "always" ]]; then
        log "Launching SteamOS-Chromoting pairing wizard..."
        "$crd_bin" gui install-wizard
        return 0
    fi

    if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] && has_tty; then
        local ans=""
        read -r -p "Launch SteamOS-Chromoting pairing wizard now? [Y/n]: " ans </dev/tty || return 0
        if [[ -z "$ans" || "$ans" =~ ^[Yy]$ ]]; then
            "$crd_bin" gui install-wizard
        fi
    fi
}

main() {
    parse_args "$@"
    preflight_checks
    ensure_sudo_ready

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
