# Compiler hardening

Civilight builds packages from source with clang from the LLVM/systemd
stage3. Two files in [`config/portage`](../config/portage) add hardening on top
of Gentoo's defaults. The build copies them into the guest before it builds
any package:

- [`make.conf`](../config/portage/make.conf) replaces the stage3's
  `/etc/portage/make.conf`.
- [`package.use/clang`](../config/portage/package.use/clang) sets USE flags
  for `llvm-core/clang-common`, which installs clang's default options in
  `/etc/clang`.

Before building any package from source, `hardenClangDefaults` in
[`lib/gentoo.dart`](../lib/gentoo.dart) rebuilds the `clang-common` version
already installed in the stage3 with these USE flags. The package contains
only clang's configuration files, and its dependencies are the stage3's
toolchain of the same LLVM version, so it is rebuilt with `--nodeps` and never
pulls in another LLVM. `civilight-llvm` may mask that version, so the build
unmasks exactly the installed version only while rebuilding it. Letting
Portage choose a visible version instead would downgrade `clang-common` and
build a second LLVM toolchain from source. `checkHardening` then stops the
build if the hardened defaults are missing.

## Flags

| Protection | Source | Effect |
|---|---|---|
| `-fstack-protector-strong` | clang-common | Stack canaries in functions with arrays or address-taken locals. |
| `-fstack-clash-protection` | clang-common | Probes large stack allocations so they cannot skip the guard page. |
| `-fPIE`, `-pie` | clang-common | Position-independent executables for full ASLR. |
| `-Wl,-z,relro -Wl,-z,now` | clang-common | Read-only relocations and immediate binding (full RELRO). |
| `_FORTIFY_SOURCE=3` | `clang-common[hardened]` | Bounds checks for libc string and memory functions, including dynamic object sizes. |
| `_LIBCPP_HARDENING_MODE_EXTENSIVE` | `clang-common[hardened]` | Bounds and precondition checks in libc++ containers and algorithms. |
| `_GLIBCXX_ASSERTIONS` | `clang-common[hardened]` | The equivalent checks when a package uses libstdc++. |
| `-fcf-protection=full` | `clang-common[cet]` | Emits `ENDBR64` landing pads and marks objects as IBT and shadow-stack compatible. |
| `-ftrivial-auto-var-init=zero` | `make.conf` | Zero-initializes automatic variables, so uninitialized reads cannot leak stale stack data. |
| `-fzero-call-used-regs=used-gpr` | `make.conf` | Clears the general-purpose registers a function used before returning, reducing ROP gadgets and register leaks. |

The flags work for both 64-bit and 32-bit (multilib) builds.

Without optimization, the `_FORTIFY_SOURCE` header leaves fortification off,
as do sanitizer builds, so debug builds are not affected.

## CET

Intel CET and AMD shadow stacks are supported by marking objects only.
`-fcf-protection=full` adds the instructions and the ELF property notes that
CET needs, and the stage3 glibc is built with `cet`. CET is not enforced:

- The ekuOS kernel leaves `CONFIG_X86_USER_SHADOW_STACK` disabled, so user
  programs cannot enable shadow stacks. Indirect branch tracking (IBT) is
  enforced only inside the kernel (`CONFIG_X86_KERNEL_IBT`).
- Binary packages, Rust and Go programs, and prebuilt applications such as
  Firefox may lack the markings. Enforcing CET globally would break them.

If a future kernel enables user-space shadow stacks, glibc enables them only
for programs whose executable and startup libraries are all marked. A marked
program that later loads an unmarked library fails `dlopen` by default. Set
`GLIBC_TUNABLES=glibc.cpu.x86_shstk=permissive` for such a program to turn off
its shadow stack instead, or `glibc.cpu.x86_shstk=off` to disable it entirely.

## Scope

The flags apply to packages Portage builds from source during the image build
and on the installed system. They do not change prebuilt packages:

- the ekuOS glibc and kernel binary packages;
- Gentoo binary packages that desktop builds fetch with `--getbinpkg`;
- third-party binhost packages, such as Celer and the screen-share picker;
- `-bin` packages such as `firefox-bin` and `rust-bin`.

Some ebuilds filter or replace flags they cannot build with. To build a single
package without a flag, add a `package.env` entry with adjusted `CFLAGS` and
`CXXFLAGS`.

## CI binary package cache

Portage does not detect `CFLAGS` changes when it reuses cached binary packages.
The [GitHub Actions cache key](../.github/workflows/image.yml) includes the
Portage configuration, flavor files, and build code, so edits to those files
invalidate the cache. Bump `portage-v1` if compatibility changes outside
those inputs, such as a toolchain ABI change in the upstream stage3.
