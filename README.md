# Civilight

Civilight builds bootable ekuOS images from Gentoo for x86-64 UEFI systems.
The raw image uses systemd-boot and a writable ext4 root filesystem.

## Build an image

Use an x86-64 Linux host with Dart SDK 3, mkosi 26, network access, and at
least 12 GiB of free workspace. See [host setup](AGENTS.md#host-setup) for
the full dependency list. Desktop builds need substantially more time and space.

Import the [Gentoo release signing key](https://www.gentoo.org/downloads/signatures/)
and verify its fingerprint before exporting it.

```sh
gpg --export 13EBBDBEDE7A12775DFDB1BABB572E0E2D182910 > gentoo-release.gpg
dart run build.dart
```

This builds the minimal image at `out/civilight.raw`. For a desktop, use
`--src gnome`, `--src plasma`, `--src sway`, or `--src mango`. Use `--output FILE.raw`
to choose a destination and `--packages FILE` to replace the common
[package list](packages.conf). Run `dart run build.dart --help` for all options.
To create your own desktop flavor, see [docs/FLAVOR.md](docs/FLAVOR.md).
The default list includes redistributable Linux device firmware and AMD/Intel
CPU microcode for every flavor. Include the firmware packages you need if you
replace the list with `--packages`.

The GNOME image includes Files, Text Editor, Console, Loupe, Showtime,
Decibels, Papers, Resources, Calculator, Clocks, and Logs. Showtime,
Decibels, and Resources come from a pinned GURU snapshot.

The Plasma image includes Dolphin, Konsole, Kate, Gwenview, Haruna, Elisa,
Okular, Plasma System Monitor, Ark, KCalc, and Spectacle. Its SDDM greeter
uses the Breeze theme.

All desktop flavors use PipeWire and WirePlumber by default, with ALSA,
Bluetooth audio, and PulseAudio client compatibility. They also include
Firefox with Wayland support, BlueZ, and Flatpak. The desktop images include
Noto fonts for multilingual text and symbols, Noto Sans CJK for Chinese,
Japanese, and Korean, Noto Color Emoji, Noto Sans Math and STIX fonts for
mathematical notation and styled letters such as 𝐀𝐫𝐜𝐚𝐝𝐢𝐚, and GNU Unifont
as a last-resort fallback for other Unicode characters.

The Sway image includes foot and the sway screen-share picker, installed from
its signed Gentoo binhost. Screen sharing uses xdg-desktop-portal-wlr, which
runs the picker to choose a window or display.

The MangoWM image uses the MangoWM compositor with Waybar,
SwayNotificationCenter, gtklock, and foot. It also includes the Celer
launcher and the sway screen-share picker, both installed from their signed
Gentoo binhosts. The default `/etc/mango/config.conf` binds Super+Space to
Celer, Super+Return to foot, Super+L to gtklock, and Super+N to the
notification center. Copy it to `~/.config/mango/config.conf` to customize
it. The MangoWM, Waybar, gtklock, and portal defaults come from
[eku-default-config-mango](https://github.com/ekuOS/eku-default-config-mango),
and the Sway image's appearance defaults come from
[eku-default-config-sway](https://github.com/ekuOS/eku-default-config-sway). Screen sharing uses
xdg-desktop-portal-wlr, which runs the picker to choose a window or display.

All desktop flavors include Docker in rootless mode. The root Docker and
containerd daemons are disabled; the account created by the first-boot wizard
runs its own Docker daemon, so `docker` works without `sudo`. See
[docs/DOCKER.md](docs/DOCKER.md).

Plasma also includes System Settings, Info Center, Bluedevil, and settings
modules for Flatpak permissions, GTK appearance, power management, and SDDM.

Packages built from source use hardened compiler defaults, including
`_FORTIFY_SOURCE=3`, libc++ hardening, zero-initialized stack variables, and
CET markings. See [docs/HARDENING.md](docs/HARDENING.md).

All images identify themselves as **ekuOS Civilight** in `/etc/os-release`,
which is installed by `sys-apps/civilight-release`.

## Boot the image

To try it without changing the image, install QEMU with KVM, GTK, OpenGL,
and OVMF, then run `dart run run.dart`. Pass an image path to use a different
file, or add `--persist` to save guest writes.

To boot on hardware, first identify the whole destination device. It must be
large enough for the raw image and use 512-byte logical sectors.
**The `dd` command below erases the selected drive.**

```sh
lsblk -o NAME,PATH,SIZE,MODEL,LOG-SEC,MOUNTPOINTS
sudo dd if=out/civilight.raw of=/dev/sdX bs=16M status=progress conv=fsync
```

Boot in UEFI mode with Secure Boot disabled. Kernel and systemd startup
messages appear on the screen (tty1). All images, including Minimal and
images downloaded from GitLab CI, start with a console wizard to create an
administrator with an fscrypt-encrypted home. Sign in with that account and
use its password for `sudo` (sudo-rs). The wizard adds it to the `wheel` group.
Direct root login is disabled. If setup is skipped or interrupted, complete
the wizard when it reappears. The root filesystem grows on larger drives,
and Ethernet uses DHCP by default.

See [AGENTS.md](AGENTS.md) for build internals, flavor development, and CI.
