import 'dart:io';

import 'commands.dart';
import 'frostnova.dart';
import 'flavor.dart' show Binhost, applyOverlay;
import 'gentoo_binhosts.dart';
import 'gentoo_packages.dart';
import 'git_package.dart';
import 'guest_config.dart';
import 'image.dart' show systemdBootBinary;
import 'log.dart';
import 'stage3.dart' show gentooProfile;

export 'packages.dart' show readPackages;
export 'stage3.dart' show stageArchive;

/// A Gentoo root filesystem being turned into a Civilight image.
///
/// This file holds the shared helpers and the order of the build. The steps
/// themselves are extensions in gentoo_binhosts.dart, gentoo_packages.dart,
/// and guest_config.dart.
class Gentoo {
  Gentoo(this.root, this.jobs, this.portageConfig, {this.cache});

  final Directory root;
  final int jobs;

  /// config/portage in the checkout.
  final Directory portageConfig;

  /// A trusted distfile and binpkg cache shared between builds, if any.
  final Directory? cache;

  static const cacheMount = '/var/cache/civilight';

  /// Package sets built from the ekuOS binhosts only, never from source.
  static const binaryOnlyPackages = '$glibcName $kernelName $microvisorName';

  /// Environment for emerge runs that may use and fill the shared cache.
  List<String> get cacheEnvironment => [
    if (cache != null) ...[
      'DISTDIR=$cacheMount/distfiles',
      'PKGDIR=$cacheMount/binpkgs',
      'FEATURES=buildpkg -pkgdir-index-trusted',
      'BINPKG_FORMAT=gpkg',
    ],
  ];

  /// emerge options to reuse compatible locally built packages.
  List<String> get localBinpkgs => [
    if (cache == null)
      '--usepkg=n'
    else ...[
      '--usepkg',
      '--binpkg-respect-use=y',
      '--binpkg-changed-deps=y',
    ],
  ];

  /// The host path of a guest [path].
  String at(String path) => '${root.path}$path';

  Future<void> write(String path, String contents) async {
    final file = File(at(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(contents);
  }

  /// Copy config/portage/[path] to the guest's /etc/portage/[path].
  Future<void> copyPortageConfig(String path) async {
    final target = File(at('/etc/portage/$path'));
    await target.parent.create(recursive: true);
    await File('${portageConfig.path}/$path').copy(target.path);
  }

  /// Run [args] in the guest with a clean environment. Leading `NAME=value`
  /// arguments set environment variables.
  Future<void> inside(List<String> args, {String? input}) async {
    // Gentoo's env-update adds the active LLVM slot to ROOTPATH.
    final profile = File(at('/etc/profile.env'));
    final env = await profile.exists() ? await profile.readAsString() : '';
    final path = RegExp(
      r"^export ROOTPATH='([^']+)'$",
      multiLine: true,
    ).firstMatch(env)?[1];
    final command = args.skipWhile((arg) => arg.contains('=')).toList();
    await run(
      'chroot',
      [
        root.path,
        '/usr/bin/env',
        '-i',
        'PATH=${path ?? '/usr/bin:/usr/sbin:/bin:/sbin'}',
        'HOME=/root',
        'TERM=dumb',
        'LC_ALL=C.UTF-8',
        'MAKEOPTS=-j$jobs',
        ...args,
      ],
      label: describeCommand(command.first, command.skip(1).toList()),
      input: input,
    );
  }

  /// Run emerge in the guest. [environment] holds `NAME=value` settings.
  Future<void> emerge(
    List<String> arguments, {
    List<String> environment = const [],
  }) => inside([...environment, 'emerge', '--color=n', ...arguments]);

  /// Run a guest command and return its output.
  Future<String> guestOutput(List<String> args) => capture('chroot', [
    root.path,
    ...args,
  ], label: describeCommand(args.first, args.skip(1).toList()));

  /// The best installed version of [atom], or an empty string.
  Future<String> bestVersion(String atom) =>
      guestOutput(['/usr/bin/portageq', 'best_version', '/', atom]);

  /// Fail unless a package matching [atom] is installed.
  Future<void> requireVersion(String atom) =>
      inside(['portageq', 'has_version', '/', atom]);

  Future<bool> exists(String path) => File(at(path)).exists();

  Future<void> unpack(File archive) async {
    await root.create();
    await run('tar', [
      '--extract',
      '--numeric-owner',
      '--xattrs',
      '--xattrs-include=*',
      '--exclude=./dev/*',
      '--file',
      archive.path,
      '--directory',
      root.path,
    ], label: 'extract ${archive.path.split('/').last}');
    if (!await Link(at('/lib64')).exists() ||
        await Link(at('/lib64')).target() != 'usr/lib64' ||
        !await Link(at('/sbin')).exists() ||
        await Link(at('/sbin')).target() != 'usr/bin' ||
        !await Link(at('/etc/portage/make.profile')).exists() ||
        !(await Link(
          at('/etc/portage/make.profile'),
        ).target()).endsWith('/$gentooProfile')) {
      throw const BuildFailure(
        'Expected a usr-merged Gentoo amd64 23.0 LLVM/systemd stage3.',
      );
    }
  }

  /// Install the system and return the kernel release.
  Future<String> install(
    List<String> packages,
    File initrd, {
    Directory? overlay,
    List<Binhost> binhosts = const [],
    List<GitPackage> gitPackages = const [],
  }) async {
    final desktop = overlay != null;
    final localPackages = packages
        .where((atom) => atom.endsWith('::civilight'))
        .toList();
    final otherPackages = packages
        .where((atom) => !atom.endsWith('::civilight'))
        .toList();
    late String release;
    await withMounts(() async {
      await log.step('Configure Portage', () async {
        await File('/etc/resolv.conf').copy(at('/etc/resolv.conf'));
        for (final path in [
          'make.conf',
          'package.use/civilight',
          'package.use/clang',
          'package.license/civilight-firmware',
          'package.mask/civilight-llvm',
          'package.env/civilight',
          'env/apparmor-libstdcxx.conf',
          'env/civilight-pambase.conf',
          'patches/sys-auth/pambase/civilight-keyinit.patch',
          if (desktop) ...[
            'package.use/civilight-desktop',
            'package.accept_keywords/civilight-docker',
          ],
        ]) {
          await copyPortageConfig(path);
        }
        await inside(['emerge-webrsync', '--quiet']);
      });
      await log.step('Install the ekuOS glibc', installGlibc);
      release = await log.step('Install the ekuOS kernel', installKernel);
      final targetKernel = await prepareKernelConfig(release);
      await log.step('Install microvisor-rules', installMicrovisorRules);
      await log.step('Harden the clang defaults', () async {
        await checkToolchain();
        await hardenClangDefaults();
      });
      await log.step('Update the base system', () async {
        await emerge(
          environment: [targetKernel, ...cacheEnvironment],
          [
            '--getbinpkg=n',
            ...localBinpkgs,
            '--exclude=$binaryOnlyPackages',
            // Apply the pambase patch even if the installed version matches; cached
            // binpkgs may predate it. pambase builds in seconds.
            '--usepkg-exclude=sys-auth/pambase',
            '--reinstall-atoms=sys-auth/pambase',
            '--update',
            '--newuse',
            '--oneshot',
            'sys-apps/systemd',
            'sys-auth/pambase',
            'sys-kernel/dracut',
            'sys-apps/kmod',
            'sys-apps/apparmor',
            'sys-apps/apparmor-utils',
            'sec-policy/apparmor-profiles',
            'sys-fs/e2fsprogs',
          ],
        );
      });
      await log.step(
        'Install uutils coreutils and sudo-rs',
        () => installRustUtilities(targetKernel),
      );
      if (overlay != null) {
        await applyOverlay(
          Directory('${overlay.path}/etc/portage'),
          root,
          at: '/etc/portage',
        );
      }
      if (otherPackages.isNotEmpty || desktop) {
        await log.step(
          'Install ${otherPackages.length} listed packages',
          () => installListedPackages(
            otherPackages,
            targetKernel,
            desktop: desktop,
          ),
        );
      }
      if (binhosts.isNotEmpty) {
        await log.step(
          'Install packages from third-party binhosts',
          () => installFlavorBinhosts(binhosts),
        );
      }
      await log.step('Install Civilight packages', installCivilightPackages);
      if (localPackages.isNotEmpty) {
        await log.step('Install local flavor packages', () async {
          if (localPackages.contains('gui-wm/frostnova::civilight')) {
            await stageFrostnova(
              File(
                '${portageConfig.parent.parent.path}/src/frostnova/frostnova.ebuild.json',
              ),
              Directory(at('/var/db/repos/civilight/gui-wm/frostnova')),
              Directory(
                at(
                  cache == null
                      ? '/var/cache/distfiles'
                      : '$cacheMount/distfiles',
                ),
              ),
            );
          }
          await installListedPackages(
            localPackages,
            targetKernel,
            desktop: desktop,
          );
        });
      }
      await Directory(at(kernelConfig)).delete(recursive: true);
      if (gitPackages.isNotEmpty) {
        await log.step(
          'Install packages from Git repositories',
          () => installGitPackages(gitPackages),
        );
      }
      if (await exists('/usr/bin/dockerd-rootless.sh')) {
        await log.step('Select iptables-nft', selectNftablesIptables);
      }
      await log.step('Check the installed system', () async {
        await checkInstalledSystem();
        // Desktop distfiles and cached binpkgs are build inputs, not image
        // content.
        if (desktop) await removeBuildCaches();
      });
    });

    await log.step('Configure the guest system', () async {
      await configureSystem(release, desktop: desktop);
      if (overlay != null) await applyOverlay(overlay, root);
    });
    await withMounts(() async {
      await log.step('Lock the root account', lockRootAccount);
      await log.step(
        'Generate the initramfs',
        () => buildInitramfs(release, initrd),
      );
    });
    return release;
  }

  Future<void> checkInstalledSystem() async {
    final buildState = Directory(at('/var/tmp/portage'));
    if (await buildState.exists()) await buildState.delete(recursive: true);
    await requireVersion('sys-apps/systemd[homed,pam]');
    await requireVersion('sys-auth/pambase[homed,systemd]');
    if (!await exists(
      '/usr/lib/systemd/system/systemd-homed-firstboot.service',
    )) {
      throw const BuildFailure('The systemd-homed first boot unit is missing.');
    }
    await inside([
      'grep',
      '-q',
      'pam_systemd_home[.]so',
      '/etc/pam.d/system-auth',
    ]);
    // Without it, sessions cannot create files in an fscrypt home.
    await inside(['grep', '-q', 'pam_keyinit[.]so', '/etc/pam.d/system-login']);
    if (!await exists(systemdBootBinary) ||
        !await exists('/usr/lib/systemd/systemd')) {
      throw const BuildFailure(
        'Gentoo systemd or its x86-64 EFI boot manager is missing.',
      );
    }
  }

  Future<void> removeBuildCaches() async {
    for (final path in [
      '/var/cache/distfiles',
      '/var/cache/binhost',
      '/var/cache/binpkgs',
    ]) {
      final directory = Directory(at(path));
      if (await directory.exists()) await directory.delete(recursive: true);
    }
  }

  /// Mount /dev, /proc, /sys, and the shared cache for [action].
  Future<void> withMounts(Future<void> Function() action) async {
    final mounted = <String>[];
    try {
      await run('mount', [
        '-t',
        'tmpfs',
        '-o',
        'mode=0755',
        'tmpfs',
        at('/dev'),
      ]);
      mounted.add(at('/dev'));
      for (final device in [
        'null',
        'zero',
        'full',
        'random',
        'urandom',
        'tty',
      ]) {
        final target = at('/dev/$device');
        await File(target).create();
        await run('mount', ['--bind', '/dev/$device', target]);
      }
      await Directory(at('/dev/pts')).create();
      await run('mount', [
        '-t',
        'devpts',
        '-o',
        'newinstance,ptmxmode=0666,mode=0620,gid=5',
        'devpts',
        at('/dev/pts'),
      ]);
      for (final (name, target) in [
        ('ptmx', 'pts/ptmx'),
        ('fd', '/proc/self/fd'),
        ('stdin', 'fd/0'),
        ('stdout', 'fd/1'),
        ('stderr', 'fd/2'),
      ]) {
        await Link(at('/dev/$name')).create(target);
      }
      await Directory(at('/dev/shm')).create();
      await run('mount', [
        '-t',
        'tmpfs',
        '-o',
        'mode=1777',
        'tmpfs',
        at('/dev/shm'),
      ]);
      for (final (name, mode) in [('/sys', '--rbind'), ('/proc', '--bind')]) {
        await run('mount', [mode, name, at(name)]);
        mounted.add(at(name));
      }
      if (cache case final directory?) {
        for (final name in ['distfiles', 'binpkgs']) {
          final source = await Directory('${directory.path}/$name')
              .create(recursive: true);
          final target = at('$cacheMount/$name');
          await Directory(target).create(recursive: true);
          await run('mount', ['--bind', source.path, target]);
          mounted.add(target);
        }
      }
      await action();
    } finally {
      for (final mount in mounted.reversed) {
        await run('umount', ['--lazy', mount]);
      }
    }
  }
}
