# Encrypted home directories

Every Civilight image creates its first account with systemd-homed. The
first-boot wizard runs on tty1, adds the account to `wheel`, and stores its home
directory on the ext4 root filesystem with fscrypt encryption
(`DefaultStorage=fscrypt`). Root is locked; the wizard repeats until it has
created an administrator.

## How the key reaches the user's processes

systemd-homed unlocks the home directory when the user signs in. It uses an
fscrypt v1 policy and installs the key as a `logon` key in the user's **user
keyring** (`@u`). User space cannot read a `logon` key, but the kernel uses it
whenever a process creates or opens an encrypted file and the key is found in
one of that process's keyrings.

The kernel looks for the key in the thread, process, and session keyrings of
the process. The user keyring is searched only if it is linked into one of
them. Without that link, a process can read files whose keys are already
cached, but creating a file fails with `Required key not available`.

Civilight links the user keyring in two places:

| Processes | Link | Source |
|---|---|---|
| Login sessions: the console, greetd, GDM, and SDDM | `session optional pam_keyinit.so force revoke` in `/etc/pam.d/system-login` | [`config/portage/patches/sys-auth/pambase/civilight-keyinit.patch`](../config/portage/patches/sys-auth/pambase/civilight-keyinit.patch) |
| The user manager and every user service, such as PipeWire and the desktop's background services | `KeyringMode=shared` in `/etc/systemd/system/user@.service.d/civilight-keyring.conf` | `configureFirstBootAdministrator` in [`lib/guest_config.dart`](../lib/guest_config.dart) |

`pam_keyinit` creates a new session keyring for each login and links the user
keyring into it. `revoke` discards the session keyring when the session ends.
For the user manager, systemd creates the session keyring and links the user
keyring itself. User services inherit the user manager's keyring by default.

The pambase patch changes the template pambase uses to generate
`/etc/pam.d/system-login`, so the line survives pambase upgrades. The build
always compiles pambase instead of reusing a cached binary package, and stops
if `system-login` lacks `pam_keyinit`.

The rootless Docker service also sets `KeyringMode=shared` because its daemon
runs in a user namespace, and its default runtime keeps that keyring in
containers so they can write to bind mounts of the home directory; see
[DOCKER.md](DOCKER.md).

## What remains protected

The key never leaves the kernel, and systemd-homed removes it from the user
keyring when it locks the home directory at sign-out. A powered-off disk or a
locked home directory stays unreadable. Linking the keyrings only lets the
user's own processes, which run with the user's UID, use the key.

As with any fscrypt v1 policy, a file that has been opened while the key was
present stays readable to processes whose file permissions allow it until the
home directory is locked.

## CI verification

CI creates an administrator in the first-boot wizard, signs in on the serial
console, and checks that the login session and a user service started with
`systemd-run --user` can both create files in the encrypted home directory.
See [`ci/guest_checks.dart`](../ci/guest_checks.dart).
