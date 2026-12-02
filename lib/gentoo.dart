import 'dart:io';

import 'commands.dart';
import 'ebuild.dart';
import 'flavor.dart' show Binhost, applyOverlay;
import 'git_package.dart';
import 'image.dart' show systemdBootBinary;

const autobuilds = 'https://distfiles.gentoo.org/releases/amd64/autobuilds';
const stageFlavor = 'stage3-amd64-llvm-systemd';
const gentooProfile = 'default/linux/amd64/23.0/llvm/systemd';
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
const binaryOnlyPackages = '$glibcName $kernelName $microvisorName';

Future<void> download(String url, String path) => run('curl', [
  '--fail',
  '--location',
  '--silent',
  '--show-error',
  '--retry',
  '3',
  '--output',
  path,
  url,
]);

Future<File> stageArchive(Directory work, String keyring, String? local) async {
  final archive = File(local ?? '${work.path}/stage3.tar.xz');
  final signature = '${archive.path}.asc';
  if (local == null) {
    final index = '${work.path}/latest.txt';
    final verified = '${work.path}/latest.verified';
    await download('$autobuilds/latest-$stageFlavor.txt', index);
    final gnupg = await Directory('${work.path}/stage3-gnupg').create();
    await run('chmod', ['0700', gnupg.path]);
    final verification = await capture('gpg', [
      '--batch',
      '--no-options',
      '--homedir',
      gnupg.path,
      '--no-default-keyring',
      '--keyring',
      keyring,
      '--trust-model',
      'always',
      '--status-fd',
      '1',
      '--output',
      verified,
      '--decrypt',
      index,
    ]);
    if (!verification
        .split('\n')
        .any((line) => line.startsWith('[GNUPG:] VALIDSIG '))) {
      throw const BuildFailure(
        'The Gentoo download index has no valid signature.',
      );
    }
    final path = RegExp(
      '^([0-9]{8}T[0-9]{6}Z/$stageFlavor-[0-9]{8}T[0-9]{6}Z[.]tar[.]xz) [0-9]+\$',
      multiLine: true,
    ).firstMatch(await File(verified).readAsString())?[1];
    if (path == null)
      throw const BuildFailure(
        'No matching Gentoo stage3 in the signed index.',
      );
    await download('$autobuilds/$path', archive.path);
    await download('$autobuilds/$path.asc', signature);
  }
  await run('gpgv', ['--keyring', keyring, signature, archive.path]);
  return archive;
}

Future<List<String>> readPackages(File file) async {
  final packages = <String>{};
  final lines = await file.readAsLines();
  // Portage validates the atom itself. Require a category and disallow options
  // or whitespace so each line can be passed as one argument.
  final atom = RegExp(r'^(?:[<>=~]+)?[\w+.-]+/[\w+.*:-]+$');
  for (var i = 0; i < lines.length; i++) {
    final value = lines[i].split('#').first.trim();
    if (value.isEmpty) continue;
    if (!atom.hasMatch(value)) {
      throw BuildFailure('${file.path}:${i + 1}: expected one Portage atom.');
    }
    packages.add(value);
  }
  return packages.toList();
}

class Gentoo {
  Gentoo(this.root, this.jobs, this.portageConfig, {this.cache});
  final Directory root;
  final int jobs;
  final Directory portageConfig;
  final Directory? cache;
  static const cacheMount = '/var/cache/civilight';

  List<String> get cacheEnvironment => [
    if (cache != null) ...[
      'DISTDIR=$cacheMount/distfiles',
      'PKGDIR=$cacheMount/binpkgs',
      'FEATURES=buildpkg -pkgdir-index-trusted',
      'BINPKG_FORMAT=gpkg',
    ],
  ];

  List<String> get localBinpkgs => [
    if (cache == null)
      '--usepkg=n'
    else ...[
      '--usepkg',
      '--binpkg-respect-use=y',
      '--binpkg-changed-deps=y',
    ],
  ];
  String at(String path) => '${root.path}$path';

  Future<void> write(String path, String contents) async {
    final file = File(at(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(contents);
  }

  Future<void> copyPortageConfig(String path) async {
    final target = File(at('/etc/portage/$path'));
    await target.parent.create(recursive: true);
    await File('${portageConfig.path}/$path').copy(target.path);
  }

  Future<void> installGuruPackages(List<String> packages) async {
    const revision = 'c5684d88873b2aa8c71ac109da47b536934e1e68';
    const checksum =
        'cae71b27df276ed803b16b7294532446559fdbb70834c17c330768901ba2943b';
    // Import only the packages explicitly selected with category/name::guru.
    final guruAtom = RegExp(r'^([\w+.-]+/[\w+.-]+)::guru$');
    final selections = <String>{
      for (final atom in packages)
        if (guruAtom.firstMatch(atom) case final match?) match[1]!,
    };
    if (selections.isEmpty) return;

    final temporary = await root.parent.createTemp('guru-');
    try {
      final archive = '${temporary.path}/guru.tar.gz';
      await download(
        'https://codeload.github.com/gentoo/guru/tar.gz/$revision',
        archive,
      );
      final digest = await capture('sha256sum', ['--', archive]);
      if (digest.split(' ').first != checksum) {
        throw const BuildFailure('The GURU snapshot checksum does not match.');
      }
      const location = '/var/db/repos/guru';
      await Directory(at(location)).create(recursive: true);
      await run('tar', [
        '--extract',
        '--file',
        archive,
        '--directory',
        at(location),
        '--strip-components=1',
        for (final path in [
          'metadata/layout.conf',
          'profiles/repo_name',
          ...selections,
        ])
          'guru-$revision/$path',
      ]);
      await write('/etc/portage/repos.conf/civilight-guru.conf', '''
[guru]
location = $location
auto-sync = no
''');
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  Future<void> inside(List<String> args, {String? input}) async {
    // Gentoo's env-update adds the active LLVM slot to ROOTPATH.
    final profile = File(at('/etc/profile.env'));
    final env = await profile.exists() ? await profile.readAsString() : '';
    final path = RegExp(
      r"^export ROOTPATH='([^']+)'$",
      multiLine: true,
    ).firstMatch(env)?[1];
    await run('chroot', [
      root.path,
      '/usr/bin/env',
      '-i',
      'PATH=${path ?? '/usr/bin:/usr/sbin:/bin:/sbin'}',
      'HOME=/root',
      'TERM=dumb',
      'LC_ALL=C.UTF-8',
      'MAKEOPTS=-j$jobs',
      ...args,
    ], input: input);
  }

  Future<void> checkToolchain() async {
    await inside(['clang', '--version']);
    await inside(['ld.lld', '--version']);
  }

  /// Rebuild the stage3's own clang-common with package.use/clang. It only
  /// installs clang's configuration files, and its dependencies are the
  /// stage3 toolchain of the same LLVM version, so --nodeps cannot pull in
  /// a different LLVM. civilight-llvm may mask that version, so unmask the
  /// installed version only while rebuilding it. See docs/HARDENING.md.
  Future<void> hardenClangDefaults() async {
    final installed = await capture('chroot', [
      root.path,
      '/usr/bin/portageq',
      'best_version',
      '/',
      'llvm-core/clang-common',
    ]);
    if (!RegExp(r'^llvm-core/clang-common-[0-9][\w.-]*$').hasMatch(installed)) {
      throw BuildFailure('Unexpected installed clang-common: $installed');
    }
    const unmask = '/etc/portage/package.unmask/civilight-clang-common';
    await write(unmask, '=$installed\n');
    try {
      await inside([
        'emerge',
        '--color=n',
        '--oneshot',
        '--nodeps',
        '--getbinpkg=n',
        '--usepkg=n',
        '=$installed',
      ]);
    } finally {
      await File(at(unmask)).delete();
    }
    await checkHardening();
  }

  /// Confirm that clang-common installed the hardened defaults before any
  /// package is built from source with them.
  Future<void> checkHardening() async {
    await inside([
      'grep',
      '-q',
      '_LIBCPP_HARDENING_MODE_EXTENSIVE',
      '/etc/clang/gentoo-hardened.cfg',
    ]);
    await inside([
      'grep',
      '-q',
      'define _FORTIFY_SOURCE 3',
      '/usr/include/gentoo/fortify.h',
    ]);
    await inside([
      'grep',
      '-qxF',
      '-e',
      '-Xarch_host -fcf-protection=full',
      '/etc/clang/gentoo-cet.cfg',
    ]);
  }

  Future<void> installRustUtilities(String targetKernel) async {
    for (final path in [
      'package.accept_keywords/civilight-tools',
      'package.use/civilight-tools',
    ]) {
      await copyPortageConfig(path);
    }
    const source = [
      'emerge',
      '--color=n',
      '--getbinpkg=n',
      '--exclude=$binaryOnlyPackages',
    ];
    // Avoid compiling a bootstrap Rust toolchain from source.
    await inside([
      if (cache != null) 'DISTDIR=$cacheMount/distfiles',
      ...source,
      '--usepkg=n',
      '--oneshot',
      'dev-lang/rust-bin',
    ]);
    await inside([
      targetKernel,
      ...cacheEnvironment,
      ...source,
      ...localBinpkgs,
      'sys-apps/uutils-coreutils',
      'app-admin/sudo-rs',
    ]);
    await inside(['/usr/bin/sudo', '--version']);
    // Gentoo's sudo-rs ebuild can install the file as 0644; visudo wants 0440.
    await run('chmod', ['0440', at('/etc/sudoers-rs')]);
    await inside(['/usr/bin/visudo', '--check']);
  }

  /// Package each pinned Git repository into the staged civilight
  /// repository and install it. See docs/GIT_PACKAGES.md.
  Future<void> installGitPackages(List<GitPackage> packages) async {
    if (packages.isEmpty) return;
    final repository = Directory(at('/var/db/repos/civilight'));
    final atoms = <String>[];
    for (final package in packages) {
      // Clone outside the guest; only the filtered tree is staged.
      final scratch = await root.parent.createTemp('git-package-');
      try {
        atoms.add(await package.stage(repository, scratch));
      } finally {
        await scratch.delete(recursive: true);
      }
    }
    await inside([
      'emerge',
      '--color=n',
      '--getbinpkg=n',
      '--usepkg=n',
      ...atoms,
    ]);
    for (final atom in atoms) {
      await inside(['portageq', 'has_version', '/', atom]);
    }
  }

  Future<void> selectNftablesIptables() async {
    // The rootless daemon programs NAT for its bridge networks with iptables.
    // The ekuOS kernel provides nf_tables with xtables compatibility but not
    // the legacy iptables tables, so select the nf_tables variant.
    // This also switches the ip6tables links.
    await inside(['eselect', 'iptables', 'set', 'xtables-nft-multi']);
    for (final command in ['iptables', 'ip6tables']) {
      final version = await capture('chroot', [root.path, command, '-V']);
      if (!version.contains('nf_tables')) {
        throw BuildFailure('$command does not use nf_tables: $version');
      }
    }
  }

  /// Disable the root Docker and containerd daemons and give every regular
  /// user a rootless Docker daemon in their user manager. See docs/DOCKER.md.
  Future<void> configureRootlessDocker() async {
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
KeyringMode=shared
# Point the docker CLI at this daemon without relying on DOCKER_HOST.
ExecStartPre=-/usr/bin/docker context create rootless --description "Rootless Docker" --docker host=unix://%t/docker.sock
ExecStartPre=/usr/bin/docker context use rootless
ExecStart=/usr/bin/dockerd-rootless.sh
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
xt_MASQUERADE
xt_mark
''');
  }

  Future<void> installCivilightPackages() async {
    await run('cp', [
      '-a',
      '${portageConfig.parent.path}/repos/civilight',
      at('/var/db/repos/'),
    ]);
    await materializeEbuilds(
      Directory(at('/var/db/repos/civilight')),
      Directory(at('/var/db/repos/gentoo')),
    );
    await copyPortageConfig('repos.conf/civilight.conf');
    await copyPortageConfig('package.use/civilight-libressl');
    final libssh2 = await capture('chroot', [
      root.path,
      '/usr/bin/portageq',
      'best_version',
      '/',
      'net-libs/libssh2',
    ]);
    await inside([
      ...cacheEnvironment,
      'emerge',
      '--getbinpkg=n',
      ...localBinpkgs,
      '--exclude=$binaryOnlyPackages',
      'net-misc/curl::civilight',
      'net-misc/openssh::civilight',
      'net-misc/wget::civilight',
    ]);
    if (libssh2.isNotEmpty) {
      await inside([
        ...cacheEnvironment,
        'emerge',
        '--oneshot',
        '--getbinpkg=n',
        ...localBinpkgs,
        '--exclude=$binaryOnlyPackages',
        'net-libs/libssh2::civilight',
      ]);
    }
    if (!(await capture('chroot', [
      root.path,
      '/usr/bin/curl',
      '--version',
    ])).split('\n').first.contains('LibreSSL/')) {
      throw const BuildFailure('The installed curl does not use LibreSSL.');
    }
    await copyPortageConfig('package.mask/civilight-coreutils');
    await copyPortageConfig('package.env/civilight-release');
    await copyPortageConfig('env/civilight-release.conf');
    await inside([
      'emerge',
      '--oneshot',
      '--getbinpkg=n',
      '--usepkg=n',
      'sys-apps/coreutils::civilight',
    ]);
    await inside([
      'emerge',
      '--getbinpkg=n',
      '--usepkg=n',
      'sys-apps/civilight-release::civilight',
    ]);
    if (await FileSystemEntity.type(
              at('/etc/os-release'),
              followLinks: false,
            ) !=
            FileSystemEntityType.file ||
        !(await File(
          at('/etc/os-release'),
        ).readAsLines()).contains('PRETTY_NAME="ekuOS Civilight"')) {
      throw const BuildFailure('Civilight did not replace /etc/os-release.');
    }
    final gnu = await capture('chroot', [
      root.path,
      '/usr/bin/portageq',
      'best_version',
      '/',
      'sys-apps/coreutils::gentoo',
    ]);
    if (gnu.isNotEmpty)
      throw BuildFailure('GNU coreutils is still installed: $gnu');
    await inside([
      'portageq',
      'has_version',
      '/',
      'sys-apps/coreutils::civilight[xattr]',
    ]);
    for (final utility in ['ls', 'cp', 'stat']) {
      final version = await capture('chroot', [
        root.path,
        '/usr/bin/$utility',
        '--version',
      ]);
      if (!version.contains('uutils coreutils')) {
        throw BuildFailure('/usr/bin/$utility is not provided by uutils.');
      }
    }
  }

  Future<void> installGlibc() async {
    const cpv = '$glibcName-$glibcVersion';
    final newer = await capture('chroot', [
      root.path,
      '/usr/bin/portageq',
      'best_version',
      '/',
      '>$cpv',
    ]);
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

  static const gpg = ['gpg', '--batch', '--homedir', '/etc/portage/gnupg'];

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

  Future<void> installBinpkg(
    String atom, [
    List<String> options = const [],
  ]) async {
    await inside([
      'FEATURES=binpkg-request-signature',
      'emerge',
      '--color=n',
      '--getbinpkgonly',
      '--binpkg-respect-use=y',
      '--oneshot',
      ...options,
      atom,
    ]);
  }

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
      ]);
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
        await inside(['portageq', 'has_version', '/', '$package::$repo']);
      }
    }
  }

  Future<String> installedKernelRelease() async {
    final cpv = await capture('chroot', [
      root.path,
      '/usr/bin/portageq',
      'best_version',
      '/',
      '$kernelName::$kernelRepo',
    ]);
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
    final modules = '/usr/lib/modules/$release';
    final config = File(at('/boot/config-$release'));
    for (final path in [
      config.path,
      at('/boot/vmlinuz-$release'),
      at('$modules/modules.dep.bin'),
    ]) {
      if (!await File(path).exists() || await File(path).length() == 0) {
        throw BuildFailure('The $release binpkg is missing $path.');
      }
    }
    final options = (await config.readAsLines()).toSet();
    for (final option in [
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
    ]) {
      if (!options.contains('CONFIG_$option=y')) {
        throw BuildFailure(
          'The $release binpkg requires CONFIG_$option=y to build Civilight.',
        );
      }
    }
    // mkosi uses the versioned image in /boot and copies it to the module tree.
    return release;
  }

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
    ]);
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

  Future<String> install(
    List<String> packages,
    File initrd, {
    Directory? overlay,
    List<Binhost> binhosts = const [],
    List<GitPackage> gitPackages = const [],
  }) async {
    late String release;
    await withMounts(() async {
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
      ]) {
        await copyPortageConfig(path);
      }
      if (overlay != null) {
        await copyPortageConfig('package.use/civilight-desktop');
        await copyPortageConfig('package.accept_keywords/civilight-docker');
      }
      await inside(['emerge-webrsync', '--quiet']);
      await installGlibc();
      await configureOverlayBinhost(
        kernelRepo,
        kernelBinhost,
        kernelSigningFingerprint,
      );
      await installBinpkg('$kernelName::$kernelRepo', [
        '--reinstall-atoms=$kernelName',
      ]);
      release = await installedKernelRelease();
      // linux-info.eclass must check the target configuration during emerge,
      // but the kernel binpkg does not ship a build tree.
      const kernelConfig = '/var/tmp/civilight-kernel-config';
      final numbers = release.split('-').first.split('.');
      await write('$kernelConfig/Makefile', '''
VERSION = ${numbers[0]}
PATCHLEVEL = ${numbers[1]}
SUBLEVEL = ${numbers.length == 3 ? numbers[2] : '0'}
EXTRAVERSION =
''');
      await write('$kernelConfig/include/config/kernel.release', '$release\n');
      await File(at('/boot/config-$release')).copy(at('$kernelConfig/.config'));
      const targetKernel = 'KERNEL_DIR=$kernelConfig';
      await configureOverlayBinhost(
        microvisorRepo,
        microvisorBinhost,
        microvisorSigningFingerprint,
      );
      await installBinpkg('$microvisorName::$microvisorRepo', [
        '--reinstall-atoms=$microvisorName',
      ]);
      await inside(['test', '-x', '/usr/bin/microvisor-rules']);
      await checkToolchain();
      await hardenClangDefaults();
      await inside([
        targetKernel,
        ...cacheEnvironment,
        'emerge',
        '--color=n',
        '--getbinpkg=n',
        ...localBinpkgs,
        '--exclude=$binaryOnlyPackages',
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
      ]);
      await installRustUtilities(targetKernel);
      if (overlay != null) {
        await applyOverlay(
          Directory('${overlay.path}/etc/portage'),
          root,
          at: '/etc/portage',
        );
      }
      if (packages.isNotEmpty || overlay != null) {
        await installGuruPackages(packages);
        await inside([
          targetKernel,
          ...cacheEnvironment,
          'emerge',
          '--color=n',
          if (overlay == null) ...[
            '--getbinpkg=n',
            ...localBinpkgs,
          ] else ...[
            '--getbinpkg',
            '--binpkg-respect-use=y',
            if (cache != null) '--binpkg-changed-deps=y',
            '--autounmask=n',
            '--newuse',
          ],
          '--exclude=$binaryOnlyPackages',
          ...packages,
        ]);
      }
      await installFlavorBinhosts(binhosts);
      await Directory(at(kernelConfig)).delete(recursive: true);
      await installCivilightPackages();
      await installGitPackages(gitPackages);
      if (await File(at('/usr/bin/dockerd-rootless.sh')).exists()) {
        await selectNftablesIptables();
      }
      final buildState = Directory(at('/var/tmp/portage'));
      if (await buildState.exists()) await buildState.delete(recursive: true);
      await inside([
        'portageq',
        'has_version',
        '/',
        'sys-apps/systemd[homed,pam]',
      ]);
      await inside([
        'portageq',
        'has_version',
        '/',
        'sys-auth/pambase[homed,systemd]',
      ]);
      if (!await File(
        at('/usr/lib/systemd/system/systemd-homed-firstboot.service'),
      ).exists()) {
        throw const BuildFailure(
          'The systemd-homed first boot unit is missing.',
        );
      }
      await inside([
        'grep',
        '-q',
        'pam_systemd_home[.]so',
        '/etc/pam.d/system-auth',
      ]);
      // Desktop distfiles and cached binpkgs are build inputs, not image content.
      if (overlay != null) {
        for (final path in [
          '/var/cache/distfiles',
          '/var/cache/binhost',
          '/var/cache/binpkgs',
        ]) {
          final cache = Directory(at(path));
          if (await cache.exists()) await cache.delete(recursive: true);
        }
      }
      if (!await File(at(systemdBootBinary)).exists() ||
          !await File(at('/usr/lib/systemd/systemd')).exists()) {
        throw const BuildFailure(
          'Gentoo systemd or its x86-64 EFI boot manager is missing.',
        );
      }
    });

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
    if (overlay != null) {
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
      if (await File(at('/usr/bin/dockerd-rootless.sh')).exists()) {
        await configureRootlessDocker();
      }
    }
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
    if (overlay != null) await applyOverlay(overlay, root);
    await withMounts(() async {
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
      await write(
        '/etc/sudoers.d/civilight-wheel',
        '%wheel ALL=(ALL:ALL) ALL\n',
      );
      await run('chmod', ['0440', at('/etc/sudoers.d/civilight-wheel')]);
      await inside(['/usr/bin/visudo', '--check']);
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
    });
    return release;
  }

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
