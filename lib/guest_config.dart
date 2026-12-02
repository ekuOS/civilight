import 'dart:io';

import 'commands.dart';
import 'gentoo.dart';

/// Guest configuration written after the packages are installed: services,
/// first-boot setup, rootless Docker, boot files, and the locked root account.
extension GuestConfig on Gentoo {
  /// Write the system configuration that does not depend on a flavor, plus
  /// the services shared by every desktop flavor.
  Future<void> configureSystem(String release, {required bool desktop}) async {
    await configureNetwork();
    await configureFirstBootAdministrator();
    if (desktop) {
      await configureDesktopServices();
      if (await exists('/usr/bin/dockerd-rootless.sh')) {
        await configureRootlessDocker(release);
      }
    }
    await configureBoot(release);
  }

  Future<void> configureNetwork() async {
    await File(at('/etc/resolv.conf')).delete();
    await Link(at('/etc/resolv.conf'))
        .create('/run/systemd/resolve/stub-resolv.conf');
    await write('/etc/systemd/network/80-civilight.network', '''
[Match]
Name=en* eth*

[Network]
DHCP=yes
''');
    await write('/etc/systemd/system-preset/00-civilight.preset', '''
enable apparmor.service
enable systemd-networkd.service
enable systemd-resolved.service
enable systemd-homed.service
enable systemd-homed-firstboot.service
''');
  }

  /// Run the systemd-homed account wizard on tty1 until it has created a
  /// member of wheel, the only group sudo-rs allows.
  Future<void> configureFirstBootAdministrator() async {
    await write(
      '/etc/systemd/system/systemd-homed-firstboot.service.d/tty1.conf',
      r'''
[Unit]
Before=display-manager.service greetd.service getty@tty1.service
# A skipped or interrupted setup must also run after the machine's first boot.
ConditionFirstBoot=
ConditionPathExists=!/var/lib/civilight-admin-configured
StartLimitIntervalSec=0

[Service]
TTYPath=/dev/tty1
Restart=on-failure
RestartMode=direct
RestartSec=2s
ExecStart=
ExecStart=homectl firstboot --prompt-new-user --prompt-shell=no --prompt-groups=no --mute-console=yes --member-of=wheel
# homectl also exits successfully when the username prompt is skipped.
ExecStartPost=/usr/bin/varlinkctl --quiet call /run/systemd/userdb/io.systemd.Home io.systemd.UserDatabase.GetMemberships '{"groupName":"wheel","service":"io.systemd.Home"}'
ExecStartPost=/usr/bin/touch /var/lib/civilight-admin-configured
''',
    );
    await write('/etc/systemd/homed.conf.d/10-civilight-storage.conf', '''
[Home]
DefaultStorage=fscrypt
''');
    // systemd-homed keeps the fscrypt key in the user keyring. Link it into
    // the user manager's session keyring so user services, which inherit
    // that keyring, can create files in the home directory. Login sessions
    // get the same link from pam_keyinit; see docs/HOMED.md.
    await write(
      '/etc/systemd/system/user@.service.d/civilight-keyring.conf',
      '''
[Service]
KeyringMode=shared
''',
    );
  }

  Future<void> configureDesktopServices() async {
    await write(
      '/etc/systemd/system-preset/00-civilight-bluetooth.preset',
      'enable bluetooth.service\n',
    );
    await write('/etc/systemd/user-preset/00-civilight-audio.preset', '''
enable pipewire.socket
enable pipewire-pulse.socket
enable wireplumber.service
disable pulseaudio.socket
disable pulseaudio.service
''');
  }

  /// The rootless daemon programs NAT for its bridge networks with iptables.
  /// The ekuOS kernel provides nf_tables with xtables compatibility but not
  /// the legacy iptables tables, so select the nf_tables variant.
  Future<void> selectNftablesIptables() async {
    // This also switches the ip6tables links.
    await inside(['eselect', 'iptables', 'set', 'xtables-nft-multi']);
    for (final command in ['iptables', 'ip6tables']) {
      final version = await guestOutput([command, '-V']);
      if (!version.contains('nf_tables')) {
        throw BuildFailure('$command does not use nf_tables: $version');
      }
    }
  }

  /// Disable the root Docker and containerd daemons and give every regular
  /// user a rootless Docker daemon in their user manager. See docs/DOCKER.md.
  Future<void> configureRootlessDocker(String release) async {
    // The daemon cannot load modules from its user namespace, and iptables
    // needs these targets for bridge NAT and published ports.
    final options = (await File(
      at('/boot/config-$release'),
    ).readAsLines()).toSet();
    for (final option in [
      'NETFILTER_XT_NAT',
      'NETFILTER_XT_TARGET_MASQUERADE',
      'NFT_COMPAT',
    ]) {
      if (!options.contains('CONFIG_$option=y')) {
        throw BuildFailure(
          'Rootless Docker requires CONFIG_$option=y in the $release kernel.',
        );
      }
    }
    for (final unit in [
      'docker.service',
      'docker.socket',
      'containerd.service',
    ]) {
      final mask = Link(at('/etc/systemd/system/$unit'));
      if (await FileSystemEntity.type(mask.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await File(mask.path).delete();
      }
      await mask.create('/dev/null');
    }
    // systemd-homed allocates UIDs 60001-60513. Give each a distinct
    // subordinate range in 0x70000000-0x7FFDFFFF, which systemd leaves
    // unused, so homed users need no per-user setup by root.
    const homedFirst = 60001;
    const homedLast = 60513;
    const firstSubordinate = 0x70000000;
    const count = 65536;
    final ranges = StringBuffer();
    for (var uid = homedFirst; uid <= homedLast; uid++) {
      ranges.writeln(
        '$uid:${firstSubordinate + (uid - homedFirst) * count}:$count',
      );
    }
    for (final path in ['/etc/subuid', '/etc/subgid']) {
      final file = File(at(path));
      final existing = await file.exists() ? await file.readAsString() : '';
      if (existing.trim().isNotEmpty) {
        throw BuildFailure('Unexpected subordinate ID entries in $path.');
      }
      await file.writeAsString(ranges.toString());
    }
    await write('/etc/systemd/user/docker.service', '''
[Unit]
Description=Docker Application Container Engine (Rootless)
Documentation=https://docs.docker.com/go/rootless/
# Root and system accounts never run Docker; the root daemon is masked.
ConditionUser=!@system
StartLimitBurst=3
StartLimitIntervalSec=60s

[Service]
Type=notify
NotifyAccess=all
# systemd-homed keeps the fscrypt key for the home directory in the user
# keyring, which a new user namespace cannot see. A session keyring linked to
# it is inherited by rootlesskit's namespace, so dockerd can write ~/.local.
# user@.service already provides one; keep it explicit for this service.
KeyringMode=shared
# Point the docker CLI at this daemon without relying on DOCKER_HOST.
ExecStartPre=-/usr/bin/docker context create rootless --description "Rootless Docker" --docker host=unix://%t/docker.sock
ExecStartPre=/usr/bin/docker context use rootless
ExecStart=/usr/bin/dockerd-rootless.sh --config-file=/etc/docker/rootless-daemon.json
ExecReload=/bin/kill -s HUP \$MAINPID
TimeoutSec=0
RestartSec=2
Restart=always
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
KillMode=mixed

[Install]
WantedBy=default.target
''');
    // runc normally gives each container an empty session keyring, so
    // containers could not create files in bind mounts of the encrypted
    // home. NoNewKeyring makes them inherit the daemon's keyring instead;
    // `docker run --runtime=runc` keeps the stock isolation. See
    // docs/DOCKER.md.
    await write('/etc/docker/rootless-daemon.json', '''
{
  "exec-opts": ["native.cgroupdriver=systemd"],
  "default-runtime": "runc-keyring",
  "runtimes": {
    "runc-keyring": {
      "runtimeType": "io.containerd.runc.v2",
      "options": {
        "SystemdCgroup": true,
        "NoNewKeyring": true
      }
    }
  }
}
''');
    await write('/etc/systemd/user-preset/00-civilight-docker.preset', '''
enable docker.service
''');
    // Unprivileged processes cannot load the modules the rootless daemon
    // needs inside its user namespace.
    await write('/etc/modules-load.d/civilight-docker.conf', '''
overlay
bridge
veth
tun
xt_mark
''');
  }

  /// Mount the ESP, grow the root partition on larger disks, and select the
  /// unified kernel image.
  Future<void> configureBoot(String release) async {
    await write('/etc/fstab', '''
PARTLABEL=civilight-esp /efi vfat umask=0077,nofail,x-systemd.automount 0 2
''');
    // On a larger target disk, enlarge the existing root GPT partition before
    // growing the mounted ext4 filesystem. Leave the ESP untouched.
    await write('/etc/repart.d/10-civilight-root.conf', '''
[Partition]
Type=root
''');
    await write(
      '/etc/systemd/system/local-fs.target.d/civilight-growfs.conf',
      '''
[Unit]
Wants=systemd-repart.service systemd-growfs-root.service
After=systemd-growfs-root.service
''',
    );
    await Directory(at('/efi')).create();
    await run('chmod', ['0700', at('/efi')]);
    await write('/efi/loader/loader.conf', 'default civilight-$release.efi\n');
    await write('/etc/machine-id', 'uninitialized\n');
  }

  /// Lock root and grant administration to wheel through sudo-rs.
  Future<void> lockRootAccount() async {
    await inside(['getent', 'group', 'wheel']);
    // An expired, locked root account still works as the target of sudo.
    await inside([
      'usermod',
      '--password',
      '!',
      '--expiredate',
      '1970-01-02',
      'root',
    ]);
    await write(
      '/etc/ssh/sshd_config.d/00-civilight-root.conf',
      'PermitRootLogin no\n',
    );
    await write('/etc/sudoers.d/civilight-wheel', '%wheel ALL=(ALL:ALL) ALL\n');
    await run('chmod', ['0440', at('/etc/sudoers.d/civilight-wheel')]);
    await inside(['/usr/bin/visudo', '--check']);
  }

  Future<void> buildInitramfs(String release, File initrd) async {
    await inside([
      'dracut',
      '--force',
      '--no-hostonly',
      '--no-hostonly-cmdline',
      // mkosi adds AMD and Intel early microcode separately to the UKI.
      '--no-early-microcode',
      '--kver',
      release,
      '/var/tmp/civilight.initrd',
    ]);
    await File(at('/var/tmp/civilight.initrd')).rename(initrd.path);
  }
}
