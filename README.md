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

`bootstrap.sh` runs as a guided interactive wizard (`-n` / `--dry-run` previews planned actions without modifying the system; `-h` / `--help` prints usage). It reads directly from `/dev/tty`, so piping via `curl -fsSL ... | bash` (or `curl -fsSL ... | bash -s -- --dry-run`) works cleanly.

Every prompt provides a sensible default shown in `[brackets]` — pressing `Enter` through the prompts performs a standard full setup:

1. **OpenSSH Server:** Enable `sshd` (`[Y/n]`), optionally add one or more SSH public keys or `.pub` file paths to `~/.ssh/authorized_keys` (`[y/N]`), and—when authorized keys are configured or present—optionally disable password authentication for key-only login (`/etc/ssh/sshd_config.d/90-steamos-bootstrap.conf`, verified via `sshd -t`).
2. **Wake-on-LAN:** Enable Magic Packet Wake-on-LAN (`[Y/n]`), choosing all physical wired NICs (recommended), a specific detected NIC, or a manually entered interface name.
3. **SteamOS-Chromoting:** Install Chrome Remote Desktop (`[Y/n]`, automatically skipped on non-`x86_64` hosts) and choose how to pair: launch the GUI pairing wizard after install (warns immediately if no graphical session is active), pair via headless auth code and 6+ digit PIN (supports pasting the auth code right after install so short-lived OAuth codes don't expire, with automatic retry on failure), or skip pairing for later.
4. **SteamOS-MCE:** Install the MCE Controller TCP server (`[Y/n]`), prompting for `STEAMOS_MCE_ALLOW` client IP/CIDR allowlisting (validated IPv4/IPv6 addresses or CIDRs; defaults to detected local LAN IPv4 subnets when found, and warns clearly if left unrestricted), plus an optional advanced customization prompt (`[y/N]`) for listen port (default `5151`), a local precompiled `steamos-mce` binary path, or a Go toolchain version override.

Before making any changes, the wizard displays a summary of your selections and lets you **Proceed**, **Reconfigure** (choose section `1`–`4`, `All`, or `Back` without losing unrelated choices), or **Quit**.

## How `SteamOS-MCE` Is Installed on Immutable SteamOS

`bootstrap.sh` obtains the `steamos-mce` binary in order without writing to `/usr`:

1. Uses a local `steamos-mce` binary path if you provided one during the SteamOS-MCE customization prompt.
2. Checks for a prebuilt ELF binary on `georgesak/SteamOS-MCE` GitHub Releases.
3. Uses a system `go` compiler if already installed.
4. Otherwise downloads an official Go Linux tarball into a temporary `/tmp` directory, verifies its official SHA256 checksum, compiles the pure-stdlib static `steamos-mce` binary, installs it to `~/.local/bin/steamos-mce` (with systemd unit & Polkit rule in `/etc`), and deletes the temporary Go toolchain on exit.

## Security & Supply-Chain Hardening

- **Strict HTTPS transport:** All downloads enforce `--proto '=https' --proto-redir '=https' --tlsv1.2` with connect and max transfer timeouts.
- **Release alignment & checksum verification:** `SteamOS-MCE` resolves the latest GitHub release tag so the source archive and prebuilt binary come from the same release (falling back to `main` only if no tagged release exists). Ephemeral Go downloads require a matching official `.sha256`, and release assets automatically verify published `.sha256` or `SHA256SUMS` manifests when available.
- **Optional version & SHA256 pins:** You can pin releases or hashes via environment variables before running `bootstrap.sh`: `CHROMOTING_VERSION`, `CHROMOTING_SHA256`, `MCE_VERSION`, `MCE_REPO_SHA256`, and `MCE_BIN_SHA256`.
- **Tarball path-traversal checks:** Downloaded `.tar.gz` archives are inspected with `tar -tzf` to reject absolute (`/`) or `..` traversal paths before extraction.
- **Safer CRD PIN passing:** Uses `steamos-crd setup --pin-stdin` when supported by the installed `steamos-crd` CLI so the PIN stays out of process arguments.

## Post-Install Notes

- **SSH:** Connect via `ssh deck@<steamos-ip>`. If you enabled key-only login, `/etc/ssh/sshd_config.d/90-steamos-bootstrap.conf` disables password and keyboard-interactive authentication after checking `sshd_config` includes drop-ins and validating with `sshd -t`.
- **Wake-on-LAN:** Writes `/etc/NetworkManager/conf.d/90-steamos-wol.conf`, updates existing NetworkManager Ethernet profiles (`802-3-ethernet.wake-on-lan=magic`), and installs `/etc/udev/rules.d/90-steamos-wol.rules` when `ethtool` is available. The summary prints detected wired interface MAC addresses. Make sure **Wake-on-LAN** / **Power On by PCI-E** is enabled and **ErP** is disabled in your BIOS/UEFI.
- **Chrome Remote Desktop:** If you chose to skip pairing during interactive setup, pair anytime via the **SteamOS Chromoting** entry in the KDE Application Launcher (`~/.local/share/steamos-chromoting/bin/steamos-crd gui install-wizard`) or by running:
  ```bash
  ~/.local/share/steamos-chromoting/bin/steamos-crd setup --code="<AUTH_CODE>" --pin="<6_DIGIT_PIN>"
  ```
- **SteamOS-MCE & Hibernation:** `SteamOS-MCE` listens on TCP `5151` by default. You can restrict clients anytime in `/etc/default/steamos-mce` (`STEAMOS_MCE_ALLOW=192.168.1.0/24`) followed by `sudo systemctl restart steamos-mce.service`. Note that SteamOS does not configure swap-based hibernation (`S4`) out of the box; `shutdown` works immediately, while `hibernate` requires a Btrfs swapfile and kernel `resume=`/`resume_offset=` boot parameters.
