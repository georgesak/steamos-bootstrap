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

## Interactive Setup

`bootstrap.sh` runs as a guided interactive wizard (interactive-only; `-h` / `--help` prints usage). It reads directly from `/dev/tty`, so piping via `curl -fsSL ... | bash` works cleanly without extra flags.

Every prompt provides a sensible default shown in `[brackets]` — pressing `Enter` through the prompts performs a standard full setup:

1. **OpenSSH Server:** Enable `sshd` (`[Y/n]`) and optionally add one or more SSH public keys or `.pub` file paths to `~/.ssh/authorized_keys` (`[y/N]`).
2. **Wake-on-LAN:** Enable Magic Packet Wake-on-LAN (`[Y/n]`), choosing all physical wired NICs (recommended), a specific detected NIC, or a manually entered interface name.
3. **SteamOS-Chromoting:** Install Chrome Remote Desktop (`[Y/n]`, automatically skipped on non-`x86_64` hosts) and choose how to pair: launch the GUI pairing wizard after install, enter a headless auth code and 6+ digit PIN immediately, or skip pairing for later.
4. **SteamOS-MCE:** Install the MCE Controller TCP server (`[Y/n]`), with an optional customization prompt (`[y/N]`) for listen port (default `5151`), `STEAMOS_MCE_ALLOW` client CIDRs, a local precompiled `steamos-mce` binary path, or a Go toolchain version override.

Before making any changes, the wizard displays a summary of your selections and lets you **Proceed**, **Reconfigure**, or **Quit**.

## How `SteamOS-MCE` Is Installed on Immutable SteamOS

`bootstrap.sh` obtains the `steamos-mce` binary in order without writing to `/usr`:

1. Uses a local `steamos-mce` binary path if you provided one during the SteamOS-MCE customization prompt.
2. Checks for a prebuilt ELF binary on `georgesak/SteamOS-MCE` GitHub Releases.
3. Uses a system `go` compiler if already installed.
4. Otherwise downloads an official Go Linux tarball into a temporary `/tmp` directory, compiles the pure-stdlib static `steamos-mce` binary, installs it to `~/.local/bin/steamos-mce` (with systemd unit & Polkit rule in `/etc`), and deletes the temporary Go toolchain on exit.

## Post-Install Notes

- **SSH:** Connect via `ssh deck@<steamos-ip>`.
- **Wake-on-LAN:** Writes `/etc/NetworkManager/conf.d/90-steamos-wol.conf`, updates existing NetworkManager Ethernet profiles (`802-3-ethernet.wake-on-lan=magic`), and installs `/etc/udev/rules.d/90-steamos-wol.rules` when `ethtool` is available. The summary prints detected wired interface MAC addresses. Make sure **Wake-on-LAN** / **Power On by PCI-E** is enabled and **ErP** is disabled in your BIOS/UEFI.
- **Chrome Remote Desktop:** If you chose to skip pairing during interactive setup, pair anytime via the **SteamOS Chromoting** entry in the KDE Application Launcher (`steamos-crd gui install-wizard`) or by running:
  ```bash
  ~/.local/share/steamos-chromoting/bin/steamos-crd setup --code="<AUTH_CODE>" --pin="<6_DIGIT_PIN>"
  ```
- **SteamOS-MCE & Hibernation:** `SteamOS-MCE` listens on TCP `5151` by default. You can restrict clients anytime in `/etc/default/steamos-mce` (`STEAMOS_MCE_ALLOW=192.168.1.0/24`) followed by `sudo systemctl restart steamos-mce.service`. Note that SteamOS does not configure swap-based hibernation (`S4`) out of the box; `shutdown` works immediately, while `hibernate` requires a Btrfs swapfile and kernel `resume=`/`resume_offset=` boot parameters.
