# Civilight development policy

- Write project scripts in Dart and invoke external commands with explicit argument lists. Report progress with `log.step` and `log.info` from `lib/log.dart`, and wrap each script's `main` in `runScript` so errors are printed once with the failing step. Keep CI-only shell commands directly in CI YAML; do not add standalone shell scripts or generate CI shell commands from Dart.
- Do not commit Dockerfiles. Generate the CI builder recipe from the structured image and package definitions in `ci/builder_image.dart`.
- Do not commit `.ebuild` files to this repository. Store each local ebuild as structured `NAME.ebuild.json` metadata and install operations, not shell source or a list of source lines. During the image build, Dart generates `.ebuild` files in the staged Portage repository, not in the checkout.
- Make frequent, small, coherent signed commits (`git commit -S`). Keep unrelated changes in separate commits. Push each commit as part of the same task; do not leave it local unless the user asks you not to push.
- Keep scripts and ad hoc checks from writing scratch data beside or inside the checkout. Use `/var/tmp` (or `mktemp -d` under it) for temporary workspaces and remove them afterwards; only finished outputs belong in the ignored `out/` directory.
- `gitlab.nexryai.me` is protected by Cloudflare Access. Use `http://127.0.0.1:8081/api/v4/…` for GitLab API requests. The local proxy is a reverse proxy: replace the URL base instead of passing it to `curl --proxy`.
- Run one Gentoo image build per runner. GitHub Actions uses `MAKEOPTS=-j4` (`CIVILIGHT_BUILD_JOBS=4`) on standard Ubuntu runners. Lower compiler parallelism if memory pressure appears. Do not run multiple Portage package builds in parallel on the same runner.
- After every push, monitor the CI runs for the pushed commit until they finish. Report the results, link to the runs and relevant artifacts, and investigate any failures.

## Host setup

- Use an x86-64 Linux host with Dart SDK 3, mkosi 26, and the systemd host tools
  `systemd-repart`, `systemd-firstboot`, `bootctl`, and `ukify`.
- Install GNU coreutils and tar, util-linux with `unshare --map-auto` and
  `sfdisk`, `curl`, `git` (2.29 or later), `gpg`, `gpgv`, `e2fsprogs`,
  `dosfstools`, and `mtools`. FAT image creation requires `iconv` support
  for CP850; on Fedora, install `glibc-gconv-extra` if it is missing.
- Allow network access to Gentoo and the ekuOS glibc and kernel binhosts. No
  local kernel or glibc checkout is needed. Unprivileged builds need subordinate
  UID/GID allocations and working `newuidmap` and `newgidmap`; root also works.
- Allow at least 12 GiB free in the workspace, plus room for the raw image if
  writing to a separate volume. Larger package selections need more space.
  Insufficient space and out-of-space tool failures are reported on stderr.
- For local QEMU testing on Fedora, the GTK backend is in `qemu-ui-gtk` and
  the 3D device is in `qemu-system-x86`. The launcher uses `virtio-vga-gl`
  with `gtk,gl=on` and opens a separate serial console tab. Override OVMF with
  `--firmware FILE` when needed.

## Build internals

- The builder verifies Gentoo's signed download index, selects the AMD64
  LLVM/systemd stage3 with multilib, and verifies its detached signature before
  extraction. To reuse an archive, pass `--stage3 /path/to/stage3.tar.xz` and
  place its signature at `/path/to/stage3.tar.xz.asc`.
- [packages.conf](packages.conf) and `--packages FILE` take one category/package
  atom per line; blank lines and `#` comments are ignored. The default list
  installs redistributable `linux-firmware` and `intel-microcode` for every
  flavor. Include any firmware you need when replacing the default list.
  Device firmware is installed uncompressed for linux-eku, and mkosi adds
  AMD and Intel early microcode to the UKI without filtering by the build host.
  The build always installs systemd with its EFI
  boot manager, Dracut, kmod, ext4 tools, and AppArmor userspace and profiles.
- Shared Portage settings live in [config/portage](config/portage). The LLVM
  profile uses the stage3's Clang, LLD, LLVM, compiler-rt, and libc++ when building
  additional packages from source. `config/portage/make.conf` replaces the
  stage3's file and adds `-ftrivial-auto-var-init=zero` and
  `-fzero-call-used-regs=used-gpr`; `package.use/clang` builds
  `clang-common` with `hardened cet`. CET is marked, not enforced. See
  [docs/HARDENING.md](docs/HARDENING.md).
- Portage replaces the stage3 C library with `sys-libs/glibc-2.44-r4` from the
  [ekuOS glibc binhost] for `23.0/llvm/systemd`, covering x86-64 and i386.
  It verifies the GPKG signature with the bundled ekuOS key and does not fall
  back to source or Gentoo's binary. If the stage3 has a newer glibc, choose
  a compatible signed stage3 or update the package version and Portage settings
  together. The package keeps Gentoo's repository identity and slot, so a normal
  source upgrade after boot may replace it.
- All images replace GNU coreutils before initramfs generation.
  `sys-apps/coreutils::civilight` provides the standard `/usr/bin` links and
  depends on `sys-apps/uutils-coreutils`; `sys-apps/coreutils::gentoo` is masked
  for future updates as well. `sudo` and `visudo` come from sudo-rs; `su` and
  the host's tools are unchanged.
- All images build the `curl` command, OpenSSH and Wget with private
  LibreSSL archives. Images that pull in libssh2 rebuild it with LibreSSL
  as well. The public libcurl retains Gentoo's OpenSSL ABI for applications
  that pass an OpenSSL `SSL_CTX` to libcurl. The LibreSSL curl command does
  not provide HTTP/3 or ECH. When updating these packages, check the Gentoo
  ebuilds against `lib/libressl_ebuild.dart`. For LibreSSL updates, change the
  archive and hashes in `config/repos/civilight/metadata/libressl.json` and
  bump each local package revision to rebuild the embedded library.
- The builder verifies the [ekuOS kernel binhost] overlay and installs the
  signed AppArmor package `sys-kernel/linux-eku-aa::ekuos-kernel` without a
  source fallback. The kernel must have ext4, fscrypt, NVMe, and the UEFI
  framebuffer console built in; the build stops if only an incompatible
  kernel is available.
- All images install `app-admin/microvisor-rules::ekuos-microvisor` from the
  [Microvisor Gentoo binhost], using the signed LLVM/systemd overlay and GPKG
  with no source fallback.
- The builder generates the initramfs and unified kernel image for the installed
  kernel and checks that both EFI loader paths (`EFI/BOOT/BOOTX64.EFI` and
  `EFI/systemd/systemd-bootx64.efi`) contain the installed systemd-boot binary
  and that the unified kernel image selects the GPT root partition by PARTUUID.
  Both binpkgs and binhost settings remain in the image.
- The default minimum root partition size is 16 GiB (`--root-size-gib N`).
  Local builds default to two parallel jobs (`--jobs N`). The workspace is
  created in `/var/tmp` unless `--temp-dir DIR` is set, so the output
  directory receives only the finished image.

[ekuOS glibc binhost]: https://github.com/ekuOS/glibc/blob/main/packaging/gentoo/README.md
[ekuOS kernel binhost]: https://github.com/ekuOS/kernel/blob/main/packaging/gentoo/README.md
[Microvisor Gentoo binhost]: https://ekuos.github.io/microvisor-lsm/en/installation

Builds normally remove their own workspaces, even on failure. For leftovers
after interruption, run `dart run build.dart clean --dry-run` with the same
account, then repeat without `--dry-run` once the candidates look right.
The clean command scans `/var/tmp` (or `--temp-dir DIR`) and the output
directory (`out/`, or the directory of `--output FILE.raw`), which may hold
temporary image copies or workspaces from older builds. Published images
are kept.

After boot, use `uname -r`, `findmnt -no FSTYPE /`, and
`cat /sys/kernel/security/lsm` to check the running kernel, root filesystem,
and active security modules. Use `portageq match / sys-kernel/linux-eku-aa`
and `portageq match / sys-libs/glibc` to check installed versions.

## Desktop flavors

`src/NAME/packages.conf` adds to the common package list, even when the latter
is overridden with `--packages`. List desktop packages in each applicable
flavor's `packages.conf`, including packages shared by all desktops.
`src/NAME/overlay/` mirrors the guest
filesystem. Portage settings in `overlay/etc/portage/` are applied before
desktop package installation; the full overlay is applied afterwards, before
initramfs generation. File modes and symlinks are preserved. See
[docs/FLAVOR.md](docs/FLAVOR.md) for creating a flavor. Portage can use
compatible signed Gentoo binaries or build desktop packages from source.
An optional `src/NAME/binhosts.json` lists signed third-party binhosts.
Each entry gives `repo`, `url` (the profile directory, without a trailing
slash), the 40-digit signing `fingerprint`, the `packages` to install, and
optional non-free `licenses`. Store the matching public key as
`src/NAME/keys/REPO.asc`. The build verifies the signed `SHA256SUMS` and
overlay, then installs those packages from GPKGs only, after the rest of the
flavor. List their runtime dependencies in `packages.conf`.
Keep default desktop and theme settings in external Git repositories.
`src/NAME/git-packages.json` packages the head of each listed
branch, minus the files in its `.civilightignore`, into the staged
`civilight` repository. See [docs/GIT_PACKAGES.md](docs/GIT_PACKAGES.md).

Civilight has two flavors: FrostNova (the default, built without `--src`)
and GNOME (`--src gnome`). GNOME uses GDM. Both use Wayland.
FrostNova uses Mir and greetd with `frostnova --greeter`. Its `overlay/etc/greetd/config.toml`
selects tty2, and `overlay/etc/systemd/system/greetd.service.d/tty2.conf`
replaces the packaged tty1 conflict with tty2 conflicts. The kernel and systemd console
stay on tty1 so they do not overwrite the greeter.
All flavors install rootless Docker. The build masks the root
`docker.service`, `docker.socket`, and `containerd.service`, allocates
subordinate IDs for the systemd-homed UID range, and enables a per-user
`docker.service`. CI checks a container run by the first-boot user. See
[docs/DOCKER.md](docs/DOCKER.md).
All images run `systemd-homed-firstboot.service` on tty1 before the login
screen and default to fscrypt-backed homes. Sessions reach the fscrypt key
in the user keyring through `pam_keyinit` (a pambase patch) and user
services through `KeyringMode=shared` on `user@.service`; see
[docs/HOMED.md](docs/HOMED.md). The wizard adds the first user to `wheel`;
its sudo-rs policy requires that user's password. Root is locked at build
time. The wizard repeats until an administrator has been created.

When adding a flavor, also add its login-screen check to
[ci/capture_login.dart](ci/capture_login.dart).

## CI and runner maintenance

The [GitHub Actions workflow](.github/workflows/image.yml) runs on pushes to
`main` and on manual dispatch. It analyzes the Dart code, tests Portage cache
maintenance, and discovers flavors from directories directly under `src/`.
GNOME is temporarily excluded from Actions because it exceeds the six-hour
job limit; it remains available for local builds. Each selected flavor runs
on a separate standard `ubuntu-24.04` hosted runner, which
is free for this public repository. Each runner removes unused preinstalled
SDKs to make disk space and builds the Ubuntu 26.04 container recipe from
`ci/builder_image.dart`. The builder needs an 18 GiB workspace and runs in a
privileged container for mkosi and the private build namespaces. Hosted jobs
have a six-hour limit.

The FrostNova build clones the Git repository through its public reverse
proxy. Each image boots in QEMU with UEFI and NVMe. CI saves
`setup.png` before creating a disposable administrator, then captures the
login screen and verifies the administrator login, sudo, and root lock over
a serial console. QEMU uses a temporary disk overlay, so published images
still prompt for setup. Job traces include separate build, verification,
and optional image compression times. Screenshots and logs are kept for
three days. Manually dispatch with `upload_image` enabled to publish the
verified `civilight.raw.zst` for one day.

Actions caches up to 2 GiB of locally built Portage binary packages per
flavor and cache entry. A separate cache stores FrostNova's pinned
build-script archives, which are checked against the upstream SHA-256 on
every build. Other distfiles and build workspaces stay on the runner.
Portage checks USE flags and dependencies before reusing a package. The
cache key includes build inputs; see [docs/HARDENING.md](docs/HARDENING.md)
for changes that require a cache version bump.
