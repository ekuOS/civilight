# Rootless Docker

Every desktop flavor (GNOME, Plasma, Sway, and Mango) includes Docker in
rootless mode. The minimal image does not include Docker.

The root Docker daemon and containerd are disabled. Each regular user runs a
Docker daemon in their own systemd user manager instead. Containers run with
that user's privileges inside a user namespace, so access to Docker no longer
grants root access to the machine.

## What the build sets up

When a flavor installs `app-containers/docker`, `configureRootlessDocker` in
[`lib/gentoo.dart`](../lib/gentoo.dart) does the following:

- **Masks the root daemons.** `docker.service`, `docker.socket`, and
  `containerd.service` are linked to `/dev/null` in `/etc/systemd/system`, so
  they cannot be started, even with `systemctl start`. Joining the `docker`
  group grants nothing, because no root daemon creates `/run/docker.sock`.
- **Allocates subordinate IDs.** systemd-homed assigns user IDs 60001–60513.
  `/etc/subuid` and `/etc/subgid` give each of these UIDs its own range of
  65536 IDs, starting at `0x70000000`, a range systemd leaves unused. The
  entries use numeric UIDs, which shadow's `newuidmap` and rootlesskit both
  accept, so the account created by the first-boot wizard can use user
  namespaces without any setup by root.
- **Adds a user service.** `/etc/systemd/user/docker.service` runs
  `dockerd-rootless.sh` for every user outside the system range
  (`ConditionUser=!@system`), so greeter and service accounts never start it.
  The user preset `00-civilight-docker.preset` enables it at login. Before
  starting the daemon, the service creates a `rootless` Docker CLI context
  for `$XDG_RUNTIME_DIR/docker.sock` and selects it, so `docker` works
  without setting `DOCKER_HOST`.
- **Keeps the encrypted home usable** (see also [HOMED.md](HOMED.md)).
  systemd-homed stores the fscrypt key for an encrypted home in the user
  keyring. Each user namespace has its own
  user keyring, so the daemon could not create files in `~/.local/share`
  from inside rootlesskit's namespace (`required key not available`). The
  service uses `KeyringMode=shared`, which gives it a session keyring linked
  to the original user keyring. The namespace inherits that session keyring,
  so Docker's data stays in the encrypted home.
- **Lets containers use bind mounts of the encrypted home.** runc normally
  gives every container a new, empty session keyring, so a container could
  not create files in a bind-mounted directory such as `-v ~/project:/src`.
  `/etc/docker/rootless-daemon.json`, which the service passes with
  `--config-file`, makes the `runc-keyring` runtime the default. It sets
  runc's `NoNewKeyring` option, so containers keep the daemon's session
  keyring. The file also selects the systemd cgroup driver for both the
  daemon and the runtime.
- **Selects iptables-nft.** The daemon programs NAT for its bridge networks
  with `iptables` inside its network namespace. The ekuOS kernel provides
  nf_tables with xtables compatibility, but not the legacy iptables tables or
  the nftables `fib` expression that Docker's nftables backend needs. The
  build installs `net-firewall/iptables[nftables]` and runs
  `eselect iptables set xtables-nft-multi`, which also switches `ip6tables`.
- **Loads kernel modules at boot.** An unprivileged daemon cannot load
  modules, so `/etc/modules-load.d/civilight-docker.conf` loads `overlay`,
  `bridge`, `veth`, `tun`, and `xt_mark`. The DNAT and MASQUERADE targets
  used for bridge NAT and published ports must be built into the kernel
  (`CONFIG_NETFILTER_XT_NAT=y`, `CONFIG_NETFILTER_XT_TARGET_MASQUERADE=y`,
  available from `linux-eku-aa-7.3.6-r10`); the build stops if they are not.

The daemon uses slirp4netns for outbound networking and overlayfs for image
storage.

The flavors list `app-containers/docker`, `docker-cli`, `docker-buildx`,
`sys-apps/rootlesskit`, `app-containers/slirp4netns`, and
`net-firewall/iptables` in their `packages.conf`. [`config/portage/package.accept_keywords/civilight-docker`](../config/portage/package.accept_keywords/civilight-docker)
accepts their testing keywords.

## Using Docker

Sign in with the account created by the first-boot wizard and run `docker` as
usual:

```sh
docker run --rm -it alpine sh
systemctl --user status docker
```

Images and containers are stored in `~/.local/share/docker`, inside the
encrypted home directory. The daemon runs only while you are signed in.
When you sign out, systemd-homed locks the home directory and removes its key,
so the daemon and its containers stop and cannot run until you sign in again.
Do not enable lingering (`loginctl enable-linger`) for this purpose: the user
manager would keep running, but Docker could not use its data in the locked
home directory.

Rootless mode has some limitations. Containers cannot bind host ports below
1024 unless `net.ipv4.ip_unprivileged_port_start` is lowered, and `--net=host`
uses the daemon's network namespace rather than the host's. See the
[Docker rootless mode documentation](https://docs.docker.com/engine/security/rootless/)
for details.

To run a container without access to your keyring, use the stock runtime:
`docker run --runtime=runc ...`. It cannot create files in bind mounts of the
encrypted home.

To change daemon settings, copy `/etc/docker/rootless-daemon.json` to
`~/.config/docker/daemon.json`, edit it, and point the service at it with
`systemctl --user edit docker`:

```ini
[Service]
ExecStart=
ExecStart=/usr/bin/dockerd-rootless.sh --config-file=%h/.config/docker/daemon.json
```

The service selects the `rootless` context each time it starts. To use another
daemon, pass `--context` or set `DOCKER_HOST` or `DOCKER_CONTEXT`.

Accounts outside the homed UID range, such as users added later with
`useradd`, need their own entries in `/etc/subuid` and `/etc/subgid`, for
example with `sudo usermod --add-subuids 100000-165535 --add-subgids
100000-165535 USER`.

## Security of the encrypted home directory

The shared keyrings do not weaken the encryption of data at rest:

- The key never leaves the kernel. systemd-homed installs it as a `logon`
  key, which user space cannot read, and removes it from the user keyring when
  the home directory is locked at sign-out. A powered-off disk or a locked
  home directory stays unreadable.
- No other user or UID gains access. The daemon and containers run with the
  user's UID, mapped into a user namespace.

Sharing the keyring with containers does change what code inside a container
can do:

- Containers can use the fscrypt key, so they can create files in any
  bind-mounted directory of the encrypted home, like other processes of the
  user. They still see only the directories you mount.
- Containers can reach the other keys in the user's keyrings. Keys of the
  `logon` type, such as the fscrypt key, cannot be read, but keys of readable
  types, such as `user` keys that some programs store there, can be read and
  modified by code in a container. Run untrusted images with
  `--runtime=runc` if your keyring holds such keys.

The home directory uses an fscrypt v1 policy. Once a file has been opened
while the key is present, any process whose file permissions allow it can
read that file until the home directory is locked.

Keeping Docker's data in the encrypted home is preferable to the alternative
of a per-user data directory under `/var/lib`, which would store images,
containers, and volumes unencrypted.

## CI verification

For desktop flavors, CI signs in on the serial console as the account created
in the first-boot wizard and checks that:

- the root `docker.service`, `docker.socket`, and `containerd.service` are
  masked and no `dockerd` or `containerd` process runs as root;
- the user's rootless daemon starts and `docker info` reports `rootless`;
- a container runs on the default bridge network and exits successfully;
- `docker build` (BuildKit) builds an image from a context in the encrypted
  home directory, and the image runs;
- a port published with `-p 127.0.0.1:18080:8080` accepts TCP connections on
  the host;
- a container can create a file in a bind-mounted directory of the encrypted
  home directory, and a container started with `--runtime=runc` cannot.

The image stays offline during the check, so no image is pulled from a
registry. The test images are made from guest files: the static
`docker-init` (tini) binary, and uutils coreutils with its libraries. Image
pulls, outbound connections from containers, and accounts other than the
first-boot user are not checked.

The checks are in [`ci/guest_checks.dart`](../ci/guest_checks.dart). If one
fails, CI prints the daemon's status, its journal without the startup script's
trace, and kernel denials to `serial.log`.
