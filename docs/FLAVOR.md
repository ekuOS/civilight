# Creating a Civilight flavor

A flavor adds packages and configuration to the common Civilight image. Each
directory directly under [`src/`](../src) is a flavor: build it with
`dart run build.dart --src NAME`, and CI discovers it automatically.

The quickest start is to copy the closest existing flavor and remove what you
do not need:

| Flavor | Session | Login screen |
|---|---|---|
| `gnome` | GNOME Shell | GDM |
| `plasma` | KDE Plasma | SDDM with a KWin greeter |
| `sway` | Sway | greetd with tuigreet on tty2 |
| `mangowm` | MangoWM with Waybar, swaync, and gtklock | greetd with tuigreet on tty2 |

Flavor names may use lowercase letters, digits, `_`, and `-`, and must start
with a letter or digit.

## Directory layout

```text
src/NAME/
├── packages.conf          # Required: Gentoo packages to add
├── binhosts.json          # Optional: signed third-party binhosts
├── keys/REPO.asc          # Public signing key for each binhost
└── overlay/               # Files copied into the guest filesystem
    └── etc/
        ├── portage/       # Portage settings applied before package installation
        └── ...
```

## Packages

`packages.conf` lists one Portage atom per line. Blank lines and `#` comments
are ignored. The atoms are added to the common
[`packages.conf`](../packages.conf), even when `--packages` replaces the
common list.

List every desktop package the flavor needs, including packages that other
desktop flavors also list, such as fonts, PipeWire, BlueZ, Flatpak, and
Firefox. Flavors do not share package lists.

```text
gui-wm/sway
gui-terms/foot
media-fonts/noto
```

### GURU packages

Packages from the [GURU](https://wiki.gentoo.org/wiki/Project:GURU) overlay
use the `::guru` suffix. The build imports only the listed packages from a
pinned GURU snapshot, so also list any GURU dependencies:

```text
gui-wm/mangowm::guru
gui-libs/scenefx::guru
```

The snapshot revision and checksum are set in `installGuruPackages` in
[`lib/gentoo.dart`](../lib/gentoo.dart).

### Portage settings

Files under `overlay/etc/portage/` are applied before the flavor's packages
are installed. Use them for USE flags, keywords, licenses, and patches:

```text
overlay/etc/portage/package.use/zz-civilight-desktop
overlay/etc/portage/package.accept_keywords/civilight-NAME
overlay/etc/portage/package.license/civilight-NAME
overlay/etc/portage/patches/CATEGORY/PACKAGE-VERSION/fix.patch
```

Testing (`~amd64`) packages, including most GURU packages, need an
`package.accept_keywords` entry. The build runs `emerge` with
`--autounmask=n`, so it stops instead of changing settings for you.

Desktop flavors stay on the stage3's LLVM 22 toolchain. Do not unmask
the LLVM 23 packages in
[`config/portage/package.mask/civilight-llvm`](../config/portage/package.mask/civilight-llvm).

## Guest files

The rest of `overlay/` mirrors the guest filesystem and is applied after the
packages are installed, before the initramfs is generated. The files are
owned by root, and their modes and symlinks are preserved. Symlink targets
resolve inside the guest.

A graphical flavor normally needs these systemd settings:

```text
overlay/etc/systemd/system/default.target -> /usr/lib/systemd/system/graphical.target
overlay/etc/systemd/system/display-manager.service -> greetd.service
overlay/etc/systemd/system-preset/00-civilight-desktop.preset
```

The preset file enables the display manager, for example
`enable greetd.service`.

### Login screen

The kernel and systemd status output stay on tty1. The first-boot account
wizard also runs on tty1 before the login screen. greetd-based flavors must
therefore use tty2. Copy these files from `src/sway` or `src/mangowm`:

- `overlay/etc/greetd/config.toml` selects `vt = 2` and the tuigreet command.
- `overlay/etc/systemd/system/greetd.service.d/tty2.conf` replaces the
  packaged tty1 conflict with tty2 conflicts.

Start the tuigreet greeting with `Civilight` (for example,
`--greeting 'Civilight NAME'`). The CI login check looks for this text.

### Structured stylesheets

Write CSS files in the overlay as structured JSONC files ending in
`.css.jsonc`. The build renders each one to a `.css` file at the same path
with the same mode and does not install the source file. For example,
`overlay/etc/xdg/civilight/waybar/style.css.jsonc` becomes
`/etc/xdg/civilight/waybar/style.css`.

```jsonc
// Comments and trailing commas are allowed.
{
  "rules": [
    {
      "selectors": ["window#waybar"],
      "declarations": {
        "background": "rgba(32, 27, 20, 0.85)",
        "color": "#ddca9e",
      },
    },
    {
      "selectors": ["#clock", "#tray"],
      "declarations": { "padding": "0 10px" },
    },
  ],
}
```

Rules and declarations keep their order. Put one selector in each
`selectors` entry. Values may be strings or numbers. Escape double quotes in
values, such as font family names, as `\"`. The build rejects values and
selectors containing `;`, `{`, `}`, comment markers, or line breaks. Nested
rules and at-rules such as `@media` are not supported.

## Signed third-party binhosts

Use `binhosts.json` for packages that must come from a signed Gentoo binhost
and never be built from source:

```json
[
  {
    "repo": "celer",
    "url": "https://nexryai.github.io/celer/gentoo/amd64/23.0/llvm/systemd",
    "fingerprint": "C56F05369EA434A905BE70A13BEB31C2C507FD64",
    "packages": ["gui-apps/celer"]
  }
]
```

| Field | Meaning |
|---|---|
| `repo` | Overlay repository name. It must match the binhost's `REPO`. |
| `url` | The amd64 23.0 LLVM/systemd binhost directory, without a trailing slash. |
| `fingerprint` | Full 40-digit uppercase fingerprint of the signing key. |
| `packages` | `category/name` atoms to install from this binhost. |
| `licenses` | Optional licenses to accept for these packages, if they are not free. |

Store the public key as `keys/REPO.asc`. Compare its full fingerprint with the
maintainer's fingerprint from a trusted channel before adding it.

The binhost must publish `SHA256SUMS`, a detached `SHA256SUMS.asc`
signature, `overlay.tar.gz`, and signed GPKGs. The build verifies the
signature and the overlay checksum, then installs each package with
`--getbinpkgonly` after the rest of the flavor. List each package's runtime
dependencies in `packages.conf` so they are already installed from Gentoo.

## Add the CI login check

Add the flavor's login screen to `loginScreenFor` in
[`ci/capture_login.dart`](../ci/capture_login.dart):

```dart
'NAME' => LoginScreen.tuigreet,
```

Use `gdm`, `sddm`, or `tuigreet` for an existing kind of login screen. A new
display manager needs a new `LoginScreen` value and a matching OCR check.

CI builds every flavor on the GitLab runner. It creates an administrator
in the first-boot wizard, captures `setup.png` and the login screen, and checks
the administrator login, sudo, and the root lock over a serial console.
Image builds run one at a time.

## Check the flavor

Before pushing, run:

```sh
dart analyze
dart run test/stylesheet_test.dart
dart run ci/flavor_matrix.dart
```

The flavor matrix should list `flavor-NAME`. Then build and boot the image:

```sh
dart run build.dart --src NAME --root-size-gib 16 --output out/NAME.raw
dart run run.dart out/NAME.raw
```

Desktop builds take substantially longer and need more space than the
minimal image. See [host setup](../AGENTS.md#host-setup).

Also document user-visible features of the new flavor in the
[README](../README.md).
