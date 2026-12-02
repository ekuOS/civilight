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
- **Keeps the encrypted home usable.** systemd-homed stores the fscrypt key
  for an encrypted home in the user keyring. Each user namespace has its own
  user keyring, so the daemon could not create files in `~/.local/share`
  from inside rootlesskit's namespace (`required key not available`). The
  service uses `KeyringMode=shared`, which gives it a session keyring linked
  to the original user keyring. The namespace inherits that session keyring,
  so Docker's data stays in the encrypted home.
- **Selects iptables-nft.** The daemon programs NAT for its bridge networks
  with `iptables` inside its network namespace. The ekuOS kernel provides
  nf_tables with xtables compatibility, but not the legacy iptables tables or
  the nftables `fib` expression that Docker's nftables backend needs. The
  build installs `net-firewall/iptables[nftables]` and runs
  `eselect iptables set xtables-nft-multi`, which also switches `ip6tables`.
- **Loads kernel modules at boot.** An unprivileged daemon cannot load
  modules, so `/etc/modules-load.d/civilight-docker.conf` loads `overlay`,
  `bridge`, `veth`, `tun`, `xt_MASQUERADE`, and `xt_mark`.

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
encrypted home directory. The daemon runs only while you are signed in; to keep
containers running after you sign out, enable lingering with
`sudo loginctl enable-linger $USER`.

Rootless mode has some limitations. Containers cannot bind host ports below
1024 unless `net.ipv4.ip_unprivileged_port_start` is lowered, and `--net=host`
uses the daemon's network namespace rather than the host's. See the
[Docker rootless mode documentation](https://docs.docker.com/engine/security/rootless/)
for details.

The service selects the `rootless` context each time it starts. To use another
daemon, pass `--context` or set `DOCKER_HOST` or `DOCKER_CONTEXT`.

Accounts outside the homed UID range, such as users added later with
`useradd`, need their own entries in `/etc/subuid` and `/etc/subgid`, for
example with `sudo usermod --add-subuids 100000-165535 --add-subgids
100000-165535 USER`.

## CI verification

For desktop flavors, CI signs in on the serial console as the account created
in the first-boot wizard and checks that:

- the root `docker.service`, `docker.socket`, and `containerd.service` are
  masked and no `dockerd` or `containerd` process runs as root;
- the user's rootless daemon starts and `docker info` reports `rootless`;
- a container imported from the static `docker-init` binary runs on the
  default bridge network and exits successfully.

The image stays offline during the check, so no image is pulled from a
registry.
