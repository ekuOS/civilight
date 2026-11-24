# Civilight

Civilight builds a raw, bootable ekuOS-civilight image for x86-64 UEFI systems
from Gentoo. The GPT image contains a FAT EFI System Partition with systemd-boot,
a unified kernel image, and a writable Btrfs root filesystem. After writing the image to
a whole drive, boot it and sign in as `root` with the password selected during
the build.

## Requirements

- An x86-64 Linux host, Dart SDK 3, mkosi 26, and the systemd host tools
  including `systemd-repart`, `systemd-firstboot`, `bootctl`, and `ukify`.
- GNU coreutils and tar, util-linux with `unshare --map-auto` and `sfdisk`, `curl`, `gpgv`,
  `btrfs-progs`, `dosfstools`, and `mtools`.
  The host's `iconv` must support CP850 for FAT image creation. On Fedora,
  install `glibc-gconv-extra` if this code page is missing.
- Network access for Gentoo and the ekuOS glibc and kernel binhosts.
  An unprivileged build requires subordinate UID and GID allocations and
  working `newuidmap` and `newgidmap` helpers. The script also accepts execution
  as root.
- At least 12 GiB free in the build workspace, with more space for large
  package selections. The output filesystem needs room for the raw image
  when it is on a separate volume.
  The script reports insufficient space and out-of-space tool failures on
  stderr. No local kernel or glibc checkout is needed.

## Build

Prepare a binary GPG keyring containing the trusted Gentoo weekly release
signing key. Verify the fingerprint before exporting it from your GPG
keyring. [Gentoo release signatures](https://www.gentoo.org/downloads/signatures/)

```sh
gpg --export 13EBBDBEDE7A12775DFDB1BABB572E0E2D182910 > gentoo-release.gpg
umask 077
openssl passwd -6 > root-password.hash

dart run build.dart \
  --gentoo-keyring gentoo-release.gpg \
  --root-password-file root-password.hash
```

`openssl` prompts for the password interactively. The image contains the
password hash. Keep the image and hash file private.

By default the script verifies Gentoo's signed download index, downloads the
AMD64 LLVM/systemd stage3 with multilib, and verifies its detached signature before
extraction. To reuse a specific archive, pass `--stage3 /path/to/stage3.tar.xz`
and place its detached signature at `/path/to/stage3.tar.xz.asc`.

Edit [packages.conf](packages.conf) or supply `--packages FILE`. Put one
category/package atom on each line. Blank lines and comments beginning with
`#` are ignored. Portage installs the listed packages and their dependencies.
The build always installs systemd with its EFI boot manager, Dracut, kmod,
Btrfs tools, and AppArmor userspace and profiles.

### Desktop flavors

With the keyring and password hash prepared as above, `dart run build.dart`
builds the minimal image. To add a desktop, pass its **name**:

```sh
dart run build.dart --src gnome --output out/gnome.raw
dart run build.dart --src plasma --output out/plasma.raw
dart run build.dart --src sway --output out/sway.raw
```

`src/NAME/packages.conf` adds packages to the common list (`--packages`
overrides that common list). `src/NAME/overlay/` mirrors the guest filesystem:
for example, `overlay/etc/lightdm/` configures the graphical greeter.
Portage settings under `overlay/etc/portage/` are applied before installing the
desktop packages. The full overlay is applied after package installation,
before generating the initramfs. Modes and symbolic links are preserved.
Desktop packages can use compatible signed Gentoo binaries or be built from
source; allow substantially more build time and disk space than for minimal.

Each flavor keeps its own display manager: GNOME uses GDM, Plasma uses SDDM,
and Sway uses greetd with the tuigreet terminal greeter. GDM, GNOME, and
Plasma use Wayland (SDDM runs its greeter through kwin). CI verifies the
matching login screen for each directory under `src/`; unknown flavor names
need a matching check in `ci/capture_login.dart`.
The Sway overlay selects tty2 in `overlay/etc/greetd/config.toml`, and
`overlay/etc/systemd/system/greetd.service.d/tty2.conf` resets the packaged
unit's tty1 conflict before adding tty2 conflicts. This keeps the boot console
visible on tty1; greetd switches to tty2 for the greeter. The kernel and
systemd console is pinned to tty1 so it does not overwrite the tty2 greeter.

Edit [config/portage](config/portage) to change the image's Portage settings.
After unpacking the signed stage3, Portage replaces its C library with
`sys-libs/glibc-2.44-r4` from the [ekuOS glibc binhost] for `23.0/llvm/systemd`.
It includes both x86-64 and i386. Portage verifies the GPKG signature using the
bundled ekuOS public key. The build does not fall back to a source build or Gentoo's binary package
if the ekuOS package is unavailable. If the stage3 already has a newer glibc,
use a compatible signed stage3 or update the ekuOS package version and Portage
settings together.

The stage3 already supplies Clang, LLD, LLVM, compiler-rt, and libc++.
Portage uses the LLVM profile's toolchain settings to build additional
packages from source, without replacing ekuOS glibc.

Every image build, including GitHub Actions and builds with a custom
`--packages` file, uses [uutils coreutils](https://github.com/uutils/coreutils)
at the standard `/usr/bin` paths. Before generating the initramfs, Portage replaces
the stage3's GNU implementation with `sys-apps/coreutils::civilight`, a package
of command links depending on `sys-apps/uutils-coreutils`. The GNU package
`sys-apps/coreutils::gentoo` is masked, including for future updates.
`sudo` and `visudo` come
from [sudo-rs](https://github.com/trifectatechfoundation/sudo-rs); `su` is
unchanged. The build host still uses its own tools.

[ekuOS glibc binhost]: https://github.com/ekuOS/glibc/blob/main/packaging/gentoo/README.md

The builder verifies the [ekuOS kernel binhost] overlay and installs the
signed AppArmor package `sys-kernel/linux-eku-aa::ekuos-kernel`, without falling
back to a source build. The published kernel must have Btrfs, NVMe, and the
UEFI framebuffer console built in.
If the binhost still serves an older build without them, Civilight stops until
the compatible package is published.
Civilight generates the initramfs and unified kernel image for the installed
kernel release. Before publishing the image, it checks the UEFI fallback
loader and verifies that the unified kernel image points to the GPT root
partition by PARTUUID. Both binpkgs and binhost settings remain in the image. The
glibc package keeps Gentoo's repository identity and slot, so a normal source
upgrade after boot may replace it.

[ekuOS kernel binhost]: https://github.com/ekuOS/kernel/blob/main/packaging/gentoo/README.md

The default output is `out/civilight.raw`. Temporary workspaces are created in
the output directory by default. Use `--temp-dir DIR` to put workspaces on a
separate filesystem and `--output FILE.raw` to choose the image destination.
The root partition starts at 8 GiB. Use `--root-size-gib N` to change its
minimum size. The build uses two parallel jobs by default. Use `--jobs N`
to change the job count. Run `dart run build.dart --help` for all options.

## Clean temporary files

Successful or failed builds normally remove their own workspaces. Use
`clean` to remove inactive Civilight workspaces left by interrupted builds.
Use `--temp-dir` to select the build workspace parent and `--output` to scan
the output directory for temporary image copies. The default is `out/`.
Use the same account that ran the build. Published raw images are kept.

```sh
dart run build.dart clean --temp-dir /path/to/work --dry-run
dart run build.dart clean --temp-dir /path/to/work
```

## Run in QEMU

Install QEMU with KVM, GTK, OpenGL, and OVMF. Fedora provides the GTK backend in
`qemu-ui-gtk` and the 3D device in `qemu-system-x86`. The launcher exposes a
`virtio-vga-gl` device through `gtk,gl=on` and opens a window with the guest
display and a separate serial console tab.
It uses temporary disk changes by default. Add `--persist` to write back to
the raw image and `--firmware FILE` to select a different OVMF firmware file.

```sh
dart run run.dart
dart run run.dart /path/to/civilight.raw
```

### GitLab CI images

The [GitLab pipeline](https://gitlab.nexryai.me/ekuOS/civilight/-/pipelines)
discovers the directories immediately under `src/` and builds each one plus
the minimal image. The `ubuntu` runner needs an x86-64 Linux shell executor
with access to Docker. Use a trusted runner: the Fedora build container
requires `docker run --privileged`. The build runs in a disposable
container with a temporary Dart SDK volume; the runner host does not need
Dart or build packages installed. The Docker storage filesystem needs at
least 18 GiB free. Allow up to 12 hours per image job in the runner settings.

The pipeline runs at most one image job at a time across this project. The
10-core, 16 GB runner uses six compile jobs per build
(`CIVILIGHT_BUILD_JOBS=6`). If the runner runs out of memory, lower the value
in `ci/flavor_matrix.dart` to `4`, `2`, or `1`. Each image boots with
UEFI and NVMe in QEMU. After the login screen passes verification, the
image job publishes `civilight.raw` alongside its login screenshot and
diagnostic logs. If verification fails, any diagnostic logs and last
screen collected are still uploaded, but the image is not. The root
password is randomly generated, and neither it nor its standalone hash
file is uploaded. Build, QEMU verification, and artifact staging times
appear in the job trace.

GitLab jobs on the same Docker host share the `civilight-portage-v1-<project-id>`
volume. It contains distfiles and locally compiled packages, not image
workspaces or credentials. Portage writes each completed binary directly to
the volume, so an interrupted or failed job does not discard packages it
already built. Later jobs reuse only packages with compatible USE flags and
dependencies. Between builds, the cache keeps the newest complete version
per package, repository, and primary SLOT; it keeps same-version variants
and lets Portage reindex after pruning. It also trims the oldest entries
when binpkgs exceed 64 GiB or distfiles exceed 128 GiB. These are between-job
budgets, not a filesystem quota. Keep the volume on a trusted runner. To reset
it, remove the volume when no image jobs are running; the next job recreates
it. Bump the cache version in `ci/flavor_matrix.dart` when changing the build
profile, toolchain ABI, or build flags in ways Portage cannot detect.

The [GitHub Actions configuration](.github/workflows/image.yml) remains in
the repository.

## Write and boot

Select the whole destination device carefully. The following command
overwrites its partition table and data. The drive needs at least the raw
file's apparent size and must present 512-byte logical sectors.

```sh
lsblk -o NAME,PATH,SIZE,MODEL,LOG-SEC,MOUNTPOINTS
sudo dd if=out/civilight.raw of=/dev/sdX bs=16M status=progress conv=fsync
```

Boot the device in x86-64 UEFI mode with Secure Boot disabled. The firmware
can use `EFI/BOOT/BOOTX64.EFI` without a preconfigured boot entry. Use a
directly attached NVMe or SATA drive, or a UEFI-bootable USB drive. On a
larger drive, the root partition and Btrfs filesystem grow at boot.
Ethernet DHCP is enabled. Include any hardware-specific firmware packages
in `packages.conf` before building for that hardware.

After signing in, check the running kernel, filesystem, and installed
packages.

```sh
uname -r
findmnt -no FSTYPE /
cat /sys/kernel/security/lsm
portageq match / sys-kernel/linux-eku-aa
portageq match / sys-libs/glibc
```
