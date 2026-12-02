# Packaging Git repositories

Civilight can turn a Git repository into a Gentoo package at build time.
Use it for configuration and data maintained outside this repository, such as
the ekuOS default desktop settings in
[eku-default-config-sway](https://github.com/ekuOS/eku-default-config-sway)
and [eku-default-config-mango](https://github.com/ekuOS/eku-default-config-mango).

Installing the files as a package rather than copying them into the overlay
lets Portage track and remove them, protect user edits under `/etc`, and
detect conflicts with files owned by other packages.

## How it works

For each declared repository, the build:

1. Clones the declared branch (`main` by default) on the build host with
   `git clone --single-branch --no-checkout`.
2. Resolves the branch head to its full commit hash and prints it in the build
   log. SHA-1 and SHA-256 repositories are supported.
3. Exports that commit's tracked files with `git archive`. Untracked files,
   submodules, and the `.git` directory are never included.
4. Removes `.civilightignore` and every file it lists.
5. Checks that the remaining tree installs only under `/etc` and `/usr` and
   contains at least one file.
6. Writes the tree to `files/root/` and generates
   `CATEGORY/NAME/NAME-VERSION.ebuild` in the staged `civilight` Portage
   repository under `/var/db/repos/civilight` in the guest. The checkout
   itself is not modified.
7. Installs the package from that ebuild after the flavor's other packages
   and binhost packages.

The generated ebuild copies the tree into the image root, preserving file
modes and symbolic links. The files are owned by root. Packages are always
built from the staged ebuild and never reused from the binary package cache.

### Package version

Gentoo versions cannot contain hexadecimal digits, so the commit hash is
stored in decimal:

```text
0_p<YYYYMMDDhhmmss>_p<decimal>
```

The first patch level is the commit time in UTC, so newer commits produce
newer versions. The second is the first seven hexadecimal digits of the
commit hash, converted to decimal. For example, commit `85211c9…` committed at
2026-12-02 02:33:20 UTC becomes `0_p20261202023320_p139596233`. Convert the
number back to the short hash with:

```sh
printf '%07x\n' 139596233   # 85211c9
```

The generated ebuild, kept in `/var/db/pkg/CATEGORY/NAME-VERSION/` on the
installed system, starts with a comment naming the URL, branch, and full
commit hash.

The implementation is in [`lib/git_package.dart`](../lib/git_package.dart).
`GitPackage.load` reads a declaration file, and `GitPackage.stage` produces
the ebuild. [`Gentoo.installGitPackages`](../lib/gentoo.dart) stages and
installs a list of packages, so other build steps can reuse it with their own
declaration file.

## Repository layout

The repository mirrors the installed filesystem. For example:

```text
etc/mango/config.conf           -> /etc/mango/config.conf
etc/xdg/gtklock/style.css       -> /etc/xdg/gtklock/style.css
usr/share/backgrounds/eku.png   -> /usr/share/backgrounds/eku.png
README.md                       (listed in .civilightignore)
.civilightignore                (never installed)
```

Every top-level entry that is installed must be the `etc` or `usr`
directory. List anything else, such as a README, license, or CI
configuration, in `.civilightignore`. Commit file modes in Git, for example
with `git update-index --chmod=+x`, if a file must be executable.

### `.civilightignore`

`.civilightignore` uses a subset of the `.gitignore` syntax:

| Pattern | Meaning |
|---|---|
| `# comment` | Ignored line. Blank lines are also ignored. |
| `README.md` | A pattern without `/` matches that name at any depth. |
| `/docs` | A leading `/` anchors the pattern at the repository root. |
| `etc/example/*.sample` | A pattern containing `/` matches the whole path from the root. |
| `tests/` | A trailing `/` matches only directories, with their contents. |
| `*`, `?` | Match any characters, or one character, within one path component. |
| `**` | Matches across directories, for example `**/*.orig`. |

Negation (`!`), character classes (`[...]`), and backslash escapes are not
supported; the build fails if a pattern uses them. Ignoring a directory
removes everything under it.

### Files owned by other packages

Portage refuses to install a file that another package already owns. To
replace a packaged default, such as `/etc/mango/config.conf` from
`gui-wm/mangowm`, mask that file in the owning package with `INSTALL_MASK`.
For a flavor, add the settings under `overlay/etc/portage/`:

```text
# overlay/etc/portage/package.env/civilight-mango
gui-wm/mangowm civilight-mango-config.conf

# overlay/etc/portage/env/civilight-mango-config.conf
INSTALL_MASK="/etc/mango/config.conf /etc/mango/config.toml"
```

Prefer a drop-in directory when the program supports one. For example, the
Sway package's `/etc/sway/config` includes `/etc/sway/config.d/*`, so
`eku-default-config-sway` adds `/etc/sway/config.d/50-eku-default.conf`
instead of replacing the packaged file.

## Declaring packages in a flavor

List the repositories in `src/NAME/git-packages.json`:

```json
[
  {
    "package": "app-misc/eku-default-config-mango",
    "url": "https://github.com/ekuOS/eku-default-config-mango.git",
    "branch": "main",
    "description": "ekuOS default MangoWM, Waybar, gtklock, and portal configuration",
    "license": "MIT"
  }
]
```

| Field | Meaning |
|---|---|
| `package` | Gentoo `category/name` for the generated package. The name must not end in a version-like suffix, and the category must exist in Gentoo. |
| `url` | `https://` clone URL. The build does not use SSH keys. |
| `branch` | Optional branch to package. Defaults to `main`. |
| `description` | One-line package description. |
| `license` | Gentoo license names for the files. The license must be accepted by `ACCEPT_LICENSE`. |
| `dependencies` | Optional runtime dependency atoms, such as `gui-wm/mangowm`. |

The `homepage` is the clone URL without `.git`.

## Updating the files

Push the change to the branch of the external repository. The next image build
packages the branch head; no change to this repository is needed. Every build
uses whatever the branch contains at that time, so protect the branch and
review changes before merging them. Check the build log line
`Packaging CATEGORY/NAME from URL BRANCH at COMMIT.` to see which commit an
image contains.

## Requirements

The build host needs `git` 2.29 or later for SHA-256 repositories, plus
network access to the repository URL. The CI builder image includes `git`.
