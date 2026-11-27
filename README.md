# Civilight

Civilight builds bootable ekuOS images from Gentoo for x86-64 UEFI systems.
The raw image uses systemd-boot and a writable ext4 root filesystem.

## Build an image

Use an x86-64 Linux host with Dart SDK 3, mkosi 26, network access, and at
least 12 GiB of free workspace. See [host setup](AGENTS.md#host-setup) for
the full dependency list. Desktop builds need substantially more time and space.

Import the [Gentoo release signing key](https://www.gentoo.org/downloads/signatures/)
and verify its fingerprint before exporting it. OpenSSL prompts for the root
password; keep both the hash file and the resulting image private.

```sh
gpg --export 13EBBDBEDE7A12775DFDB1BABB572E0E2D182910 > gentoo-release.gpg
umask 077
openssl passwd -6 > root-password.hash
dart run build.dart
```

This builds the minimal image at `out/civilight.raw`. For a desktop, use
`--src gnome`, `--src plasma`, or `--src sway`. Use `--output FILE.raw`
to choose a destination and `--packages FILE` to replace the common
[package list](packages.conf). Run `dart run build.dart --help` for all options.

The GNOME image includes Files, Text Editor, Console, Loupe, Showtime,
Decibels, Papers, Resources, Calculator, Clocks, and Logs. Showtime,
Decibels, and Resources come from a pinned GURU snapshot.

The Plasma image includes Dolphin, Konsole, Kate, Gwenview, Haruna, Elisa,
Okular, Plasma System Monitor, Ark, KCalc, and Spectacle. Its SDDM greeter
uses the Breeze theme.

All desktop flavors use PipeWire and WirePlumber by default, with ALSA,
Bluetooth audio, and PulseAudio client compatibility. They also include
Firefox with Wayland support, BlueZ, Flatpak, and systemd-homed with Gentoo
PAM integration. The desktop images include Noto fonts for multilingual
text and symbols, Noto Sans CJK for Chinese, Japanese, and Korean, Noto
Color Emoji, and STIX fonts for mathematical notation.

Plasma also includes System Settings, Info Center, Bluedevil, and settings
modules for Flatpak permissions, GTK appearance, power management, and SDDM.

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
messages appear on the screen (tty1). On the first boot of a desktop image,
the console wizard lets you create a user with an fscrypt-encrypted home.
You can skip account creation and sign in as `root` with the password you set
during the build. The root filesystem grows on larger drives, and Ethernet
uses DHCP by default.

For images downloaded from GitLab CI, sign in as `root` with the initial
password `root`. Change it with `passwd` after the first login.

See [AGENTS.md](AGENTS.md) for build internals, flavor development, and CI.
