import 'dart:io';

import 'commands.dart';
import 'flavor.dart' show Binhost;
import 'gentoo.dart';

const glibcName = 'sys-libs/glibc';
const glibcVersion = '2.44-r4';
const glibcSigningFingerprint = '63E58ABD12C94B1A1BBE2076B6F6212704F5903C';
const kernelName = 'sys-kernel/linux-eku-aa';
const kernelRepo = 'ekuos-kernel';
const kernelBinhost = 'https://ekuos.github.io/kernel/amd64/23.0/llvm/systemd';
const kernelSigningFingerprint = '9420B68C629FACA5C38D1858EB89C00F0857F247';
const microvisorName = 'app-admin/microvisor-rules';
const microvisorRepo = 'ekuos-microvisor';
const microvisorBinhost =
    'https://ekuos.github.io/microvisor-lsm/gentoo/amd64/23.0/llvm/systemd';
const microvisorSigningFingerprint = 'AD8AD34A8202C2CA1C954FE3F13E7C550245CF4F';

/// The guest directory holding a minimal tree for linux-info.eclass.
const kernelConfig = '/var/tmp/civilight-kernel-config';

/// Kernel options Civilight cannot boot or run without.
const _requiredKernelOptions = [
  'EXT4_FS',
  'FS_ENCRYPTION',
  'CRYPTO_AES',
  'CRYPTO_CTS',
  'CRYPTO_XTS',
  'BLK_DEV_NVME',
  'EFI_STUB',
  'DRM_EFIDRM',
  'DRM_FBDEV_EMULATION',
  'FRAMEBUFFER_CONSOLE',
  'BLK_DEV_INITRD',
  'IA32_EMULATION',
  'SECURITY_APPARMOR',
  'MODULE_SIG_FORCE',
];

/// Signed binary packages: the ekuOS glibc, kernel, and microvisor-rules,
/// and third-party binhosts declared by flavors.
extension BinhostSteps on Gentoo {
  static const gpg = ['gpg', '--batch', '--homedir', '/etc/portage/gnupg'];

  Future<void> installGlibc() async {
    const cpv = '$glibcName-$glibcVersion';
    final newer = await bestVersion('>$cpv');
    if (newer.isNotEmpty) {
      throw BuildFailure('Cannot replace $newer with the older ekuOS $cpv.');
    }
    for (final path in [
      'binrepos.conf/ekuos-glibc.conf',
      'package.accept_keywords/ekuos-glibc',
      'package.use/ekuos-glibc',
      'profile/package.use.mask',
    ]) {
      await copyPortageConfig(path);
    }
    await inside(['getuto']);
    await trustSigningKey('ekuos-glibc', glibcSigningFingerprint);
    await installBinpkg('=$cpv', ['--reinstall-atoms=$glibcName']);
    await inside(['/usr/lib64/libc.so.6']);
    await inside(['/usr/lib/libc.so.6']);
  }

  /// Install the kernel binpkg and return its release.
  Future<String> installKernel() async {
    await configureOverlayBinhost(
      kernelRepo,
      kernelBinhost,
      kernelSigningFingerprint,
    );
    await installBinpkg('$kernelName::$kernelRepo', [
      '--reinstall-atoms=$kernelName',
    ]);
    return installedKernelRelease();
  }

  /// linux-info.eclass checks the target kernel's configuration during
  /// emerge, but the kernel binpkg does not ship a build tree. Write a minimal
  /// one and return the environment setting that selects it.
  Future<String> prepareKernelConfig(String release) async {
    final numbers = release.split('-').first.split('.');
    await write('$kernelConfig/Makefile', '''
VERSION = ${numbers[0]}
PATCHLEVEL = ${numbers[1]}
SUBLEVEL = ${numbers.length == 3 ? numbers[2] : '0'}
EXTRAVERSION =
''');
    await write('$kernelConfig/include/config/kernel.release', '$release\n');
    await File(at('/boot/config-$release')).copy(at('$kernelConfig/.config'));
    return 'KERNEL_DIR=$kernelConfig';
  }

  Future<void> installMicrovisorRules() async {
    await configureOverlayBinhost(
      microvisorRepo,
      microvisorBinhost,
      microvisorSigningFingerprint,
    );
    await installBinpkg('$microvisorName::$microvisorRepo', [
      '--reinstall-atoms=$microvisorName',
    ]);
    await inside(['test', '-x', '/usr/bin/microvisor-rules']);
  }

  Future<String> installedKernelRelease() async {
    final cpv = await bestVersion('$kernelName::$kernelRepo');
    // Revised binpkgs keep the Portage revision in the release, e.g.
    // 7.3.6-r8-eku-aa; revision 0 has none.
    final version = RegExp(
      '^$kernelName-(\\d+\\.\\d+(?:\\.\\d+)?(?:-r\\d+)?)\$',
    ).firstMatch(cpv)?[1];
    if (version == null) {
      throw BuildFailure(
        'Could not identify the installed kernel from $kernelRepo: $cpv.',
      );
    }
    final release = '$version-eku-aa';
    final config = File(at('/boot/config-$release'));
    for (final path in [
      config.path,
      at('/boot/vmlinuz-$release'),
      at('/usr/lib/modules/$release/modules.dep.bin'),
    ]) {
      if (!await File(path).exists() || await File(path).length() == 0) {
        throw BuildFailure('The $release binpkg is missing $path.');
      }
    }
    final options = (await config.readAsLines()).toSet();
    for (final option in _requiredKernelOptions) {
      if (!options.contains('CONFIG_$option=y')) {
        throw BuildFailure(
          'The $release binpkg requires CONFIG_$option=y to build Civilight.',
        );
      }
    }
    // mkosi uses the versioned image in /boot and copies it to the module tree.
    return release;
  }

  /// Import a signing key into Portage's keyring and trust it fully. The key
  /// comes from config/portage/keys/[name].asc unless [key] is given.
  Future<void> trustSigningKey(
    String name,
    String fingerprint, {
    File? key,
  }) async {
    final signingKey = 'keys/$name.asc';
    if (key == null) {
      await copyPortageConfig(signingKey);
    } else {
      await write('/etc/portage/$signingKey', await key.readAsString());
    }
    await inside([...gpg, '--import', '/etc/portage/$signingKey']);
    await inside([...gpg, '--import-ownertrust'], input: '$fingerprint:6:\n');
    await inside([...gpg, '--check-trustdb']);
  }

  /// Install [atom] from a signed binary package only.
  Future<void> installBinpkg(String atom, [List<String> options = const []]) =>
      emerge(
        environment: ['FEATURES=binpkg-request-signature'],
        [
          '--getbinpkgonly',
          '--binpkg-respect-use=y',
          '--oneshot',
          ...options,
          atom,
        ],
      );

  /// Set up an ekuOS binhost whose Portage settings live in config/portage.
  Future<void> configureOverlayBinhost(
    String repo,
    String binhost,
    String fingerprint,
  ) async {
    await trustSigningKey(repo, fingerprint);
    await fetchOverlay(repo, binhost, fingerprint);
    for (final path in [
      'binrepos.conf/$repo.conf',
      'repos.conf/$repo.conf',
      'package.accept_keywords/$repo',
    ]) {
      await copyPortageConfig(path);
    }
  }

  /// Verify the binhost's signed SHA256SUMS and extract its overlay.
  Future<void> fetchOverlay(
    String repo,
    String binhost,
    String fingerprint,
  ) async {
    final scratch = await Directory(at('/var/tmp')).createTemp('$repo-');
    try {
      const archive = 'overlay.tar.gz';
      const sums = 'SHA256SUMS';
      for (final name in [sums, '$sums.asc', archive]) {
        await download('$binhost/$name', '${scratch.path}/$name');
      }
      final insideScratch =
          '/var/tmp/${scratch.uri.pathSegments.where((s) => s.isNotEmpty).last}';
      await inside([
        ...gpg,
        '--assert-signer',
        fingerprint,
        '--verify',
        '$insideScratch/$sums.asc',
        '$insideScratch/$sums',
      ]);
      final expected = RegExp(
        r'^([0-9a-f]{64})  overlay\.tar\.gz$',
        multiLine: true,
      ).allMatches(await File('${scratch.path}/$sums').readAsString()).toList();
      final file = '${scratch.path}/$archive';
      final actual = (await capture('sha256sum', [file])).split(' ').first;
      if (expected.length != 1 || actual != expected.single[1]) {
        throw BuildFailure('The $repo overlay checksum does not match.');
      }
      final overlay = await Directory(at('/var/db/repos/$repo')).create();
      await run('tar', [
        '--extract',
        '--no-same-owner',
        '--file',
        file,
        '--directory',
        overlay.path,
      ], label: 'extract the $repo overlay');
    } finally {
      await scratch.delete(recursive: true);
    }
  }

  /// Install a flavor's binhost-only packages after their dependencies.
  /// getbinpkg-include and --getbinpkgonly keep Portage from building the
  /// overlay ebuilds from source.
  Future<void> installFlavorBinhosts(List<Binhost> binhosts) async {
    for (final binhost in binhosts) {
      final repo = binhost.repo;
      await trustSigningKey(repo, binhost.fingerprint, key: binhost.key);
      await fetchOverlay(repo, binhost.url, binhost.fingerprint);
      await write('/etc/portage/binrepos.conf/$repo.conf', '''
[$repo]
priority = 9999
sync-uri = ${binhost.url}/
location = /var/cache/binhost/$repo
verify-signature = true
getbinpkg-include = ${binhost.packages.join(' ')}
''');
      await write('/etc/portage/repos.conf/$repo.conf', '''
[$repo]
location = /var/db/repos/$repo
auto-sync = no
''');
      await write(
        '/etc/portage/package.accept_keywords/$repo',
        [for (final package in binhost.packages) '$package::$repo ~amd64\n']
            .join(),
      );
      if (binhost.licenses.isNotEmpty) {
        await write(
          '/etc/portage/package.license/$repo',
          [
            for (final package in binhost.packages)
              '$package::$repo ${binhost.licenses.join(' ')}\n',
          ].join(),
        );
      }
      for (final package in binhost.packages) {
        await installBinpkg('$package::$repo', ['--reinstall-atoms=$package']);
        await requireVersion('$package::$repo');
      }
    }
  }
}
