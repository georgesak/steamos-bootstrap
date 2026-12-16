# steamos-bootstrap

A single, SteamOS-safe bootstrap script for a fresh SteamOS installation that:

1. **Enables SSH** (`sshd.service`) and optionally adds your SSH public key(s) to `~/.ssh/authorized_keys`.
2. **Enables Wake-on-LAN (Magic Packet)** persistently via NetworkManager (`/etc/NetworkManager/conf.d/90-steamos-wol.conf` + wired connection profiles) and udev/ethtool (`/etc/udev/rules.d/90-steamos-wol.rules` when `ethtool` is available).
3. **Installs [`georgesak/SteamOS-Chromoting`](https://github.com/georgesak/SteamOS-Chromoting)** — rootless Chrome Remote Desktop host working across both Gaming Mode (Gamescope) and Desktop Mode (KDE Plasma).
4. **Installs [`georgesak/SteamOS-MCE`](https://github.com/georgesak/SteamOS-MCE)** — lightweight MCE Controller-compatible TCP server (`shutdown` / `hibernate` on port `5151`).

Designed for immutable SteamOS: it never modifies `/usr` and never disables `steamos-readonly`.

## Quick Start (on SteamOS)

Switch to **Desktop Mode**, open **Konsole**, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/georgesak/steamos-bootstrap/main/bootstrap.sh | bash
```

Or clone/copy this repo and run locally:

```bash
chmod +x bootstrap.sh
./bootstrap.sh
```

> **Note:** Run as your normal user (e.g. `deck`), **not** with `sudo`. If your fresh SteamOS user does not have a password yet, the script will prompt you to run `passwd` first so `sudo` and SSH password login work.

## CLI Options

| Option | Description |
| :--- | :--- |
| `--skip-ssh` | Skip enabling the SSH service |
| `--skip-wol` | Skip enabling Wake-on-LAN |
| `--skip-chromoting` | Skip installing SteamOS-Chromoting |
| `--skip-mce` | Skip installing SteamOS-MCE |
| `--ssh-key <key\|path>` | Add an SSH public key string or `.pub` file to `~/.ssh/authorized_keys` (repeatable) |
| `--wol-iface <iface>` | Target a specific Ethernet interface for Wake-on-LAN (default: all physical wired NICs) |
| `--crd-code <code\|cmd>` | OAuth code (or pasted snippet) from `https://remotedesktop.google.com/headless` |
| `--crd-pin <digits>` | 6+ digit PIN for Chrome Remote Desktop host registration |
| `--crd-name <name>` | Display name in Chrome Remote Desktop |
| `--crd-gui` | Launch the Chromoting GUI pairing wizard after install if unregistered |
| `--no-crd-gui` | Do not prompt to launch the Chromoting GUI pairing wizard |
| `--mce-bin <path>` | Use a precompiled local `steamos-mce` binary |
| `--mce-allow <cidrs>` | Set `STEAMOS_MCE_ALLOW` in `/etc/default/steamos-mce` (e.g. `192.168.1.0/24`) |
| `--mce-port <port>` | Set `STEAMOS_MCE_PORT` in `/etc/default/steamos-mce` (`1–65535`, default `5151`) |
| `--go-version <goX.Y.Z>` | Override Go version used when compiling `SteamOS-MCE` from source |
| `-h`, `--help` | Show help and exit |

### Unattended / Pre-Configured Example

```bash
curl -fsSL https://raw.githubusercontent.com/georgesak/steamos-bootstrap/main/bootstrap.sh | bash -s -- \
  --ssh-key "ssh-ed25519 AAAA... user@workstation" \
  --crd-code "4/0A..." \
  --crd-pin "123456" \
  --mce-allow "192.168.1.0/24"
```

## How `SteamOS-MCE` Is Installed on Immutable SteamOS

`bootstrap.sh` obtains the `steamos-mce` binary in order without writing to `/usr`:

1. Uses `--mce-bin <path>` if provided.
2. Checks for a prebuilt ELF binary on `georgesak/SteamOS-MCE` GitHub Releases.
3. Uses a system `go` compiler if already installed.
4. Otherwise downloads an official Go Linux tarball into a temporary `/tmp` directory, compiles the pure-stdlib static `steamos-mce` binary, installs it to `~/.local/bin/steamos-mce` (with systemd unit & Polkit rule in `/etc`), and deletes the temporary Go toolchain on exit.

## Post-Install Notes

- **SSH:** Connect via `ssh deck@<steamos-ip>`.
- **Wake-on-LAN:** Writes `/etc/NetworkManager/conf.d/90-steamos-wol.conf`, updates existing NetworkManager Ethernet profiles (`802-3-ethernet.wake-on-lan=magic`), and installs `/etc/udev/rules.d/90-steamos-wol.rules` when `ethtool` is available. The summary prints detected wired interface MAC addresses. Make sure **Wake-on-LAN** / **Power On by PCI-E** is enabled and **ErP** is disabled in your BIOS/UEFI.
- **Chrome Remote Desktop:** If you didn't pass `--crd-code`, complete pairing via the prompted GUI wizard, by launching **SteamOS Chromoting** from the KDE Application Launcher, or by running:
  ```bash
  ~/.local/share/steamos-chromoting/bin/steamos-crd setup --code="<AUTH_CODE>" --pin="<6_DIGIT_PIN>"
  ```
- **SteamOS-MCE & Hibernation:** `SteamOS-MCE` listens on TCP `5151` by default. You can restrict clients anytime in `/etc/default/steamos-mce` (`STEAMOS_MCE_ALLOW=192.168.1.0/24`) followed by `sudo systemctl restart steamos-mce.service`. Note that SteamOS does not configure swap-based hibernation (`S4`) out of the box; `shutdown` works immediately, while `hibernate` requires a Btrfs swapfile and kernel `resume=`/`resume_offset=` boot parameters.
