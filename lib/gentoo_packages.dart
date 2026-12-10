import 'dart:convert';
import 'dart:io';

import 'commands.dart';
import 'ebuild.dart';
import 'gentoo.dart';
import 'git_package.dart';
import 'log.dart';

const _guruRevision = 'c5684d88873b2aa8c71ac109da47b536934e1e68';
const _guruChecksum =
    'cae71b27df276ed803b16b7294532446559fdbb70834c17c330768901ba2943b';

/// Packages built from source: the hardened toolchain defaults, Rust
/// utilities, the package lists, and Civilight's own repository.
extension PackageSteps on Gentoo {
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
    final installed = await bestVersion('llvm-core/clang-common');
    if (!RegExp(r'^llvm-core/clang-common-[0-9][\w.-]*$').hasMatch(installed)) {
      throw BuildFailure('Unexpected installed clang-common: $installed');
    }
    const unmask = '/etc/portage/package.unmask/civilight-clang-common';
    await write(unmask, '=$installed\n');
    try {
      await emerge([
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
    for (final (pattern, file) in [
      ('_LIBCPP_HARDENING_MODE_EXTENSIVE', '/etc/clang/gentoo-hardened.cfg'),
      ('define _FORTIFY_SOURCE 3', '/usr/include/gentoo/fortify.h'),
    ]) {
      await inside(['grep', '-q', pattern, file]);
    }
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
    const source = ['--getbinpkg=n', '--exclude=${Gentoo.binaryOnlyPackages}'];
    // Avoid compiling a bootstrap Rust toolchain from source.
    await emerge(
      environment: [
        if (cache != null) 'DISTDIR=${Gentoo.cacheMount}/distfiles',
      ],
      [...source, '--usepkg=n', '--oneshot', 'dev-lang/rust-bin'],
    );
    await emerge(
      environment: [targetKernel, ...cacheEnvironment],
      [
        ...source,
        ...localBinpkgs,
        'sys-apps/uutils-coreutils',
        'app-admin/sudo-rs',
      ],
    );
    await inside(['/usr/bin/sudo', '--version']);
    // Gentoo's sudo-rs ebuild can install the file as 0644; visudo wants 0440.
    await run('chmod', ['0440', at('/etc/sudoers-rs')]);
    await inside(['/usr/bin/visudo', '--check']);
  }

  /// Install the common and flavor package lists. Desktop flavors may use
  /// compatible Gentoo binary packages; the minimal image builds from source.
  Future<void> installListedPackages(
    List<String> packages,
    String targetKernel, {
    required bool desktop,
  }) async {
    await installGuruPackages(packages);
    await emerge(
      environment: [targetKernel, ...cacheEnvironment],
      [
        if (!desktop) ...[
          '--getbinpkg=n',
          ...localBinpkgs,
        ] else ...[
          '--getbinpkg',
          '--binpkg-respect-use=y',
          if (cache != null) '--binpkg-changed-deps=y',
          '--autounmask=n',
          '--newuse',
        ],
        '--exclude=${Gentoo.binaryOnlyPackages}',
        ...packages,
      ],
    );
  }

  /// Import the packages selected as `category/name::guru` from a pinned GURU
  /// snapshot.
  Future<void> installGuruPackages(List<String> packages) async {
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
        'https://codeload.github.com/gentoo/guru/tar.gz/$_guruRevision',
        archive,
      );
      final digest = await capture('sha256sum', ['--', archive]);
      if (digest.split(' ').first != _guruChecksum) {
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
          'guru-$_guruRevision/$path',
      ], label: 'extract ${selections.length} GURU packages');
      await write('/etc/portage/repos.conf/civilight-guru.conf', '''
[guru]
location = $location
auto-sync = no
''');
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  /// Install the LibreSSL-linked network tools, uutils coreutils, and the
  /// Civilight release files from config/repos/civilight.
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
    final libssh2 = await bestVersion('net-libs/libssh2');
    final fromCache = [
      '--getbinpkg=n',
      ...localBinpkgs,
      '--exclude=${Gentoo.binaryOnlyPackages}',
    ];
    await emerge(environment: cacheEnvironment, [
      ...fromCache,
      'net-misc/curl::civilight',
      'net-misc/openssh::civilight',
      'net-misc/wget::civilight',
    ]);
    if (libssh2.isNotEmpty) {
      await emerge(environment: cacheEnvironment, [
        '--oneshot',
        ...fromCache,
        'net-libs/libssh2::civilight',
      ]);
    }
    final curl = await guestOutput(['/usr/bin/curl', '--version']);
    if (!curl.split('\n').first.contains('LibreSSL/')) {
      throw const BuildFailure('The installed curl does not use LibreSSL.');
    }

    await copyPortageConfig('package.mask/civilight-coreutils');
    await copyPortageConfig('package.env/civilight-release');
    await copyPortageConfig('env/civilight-release.conf');
    const fromSource = ['--getbinpkg=n', '--usepkg=n'];
    await emerge(['--oneshot', ...fromSource, 'sys-apps/coreutils::civilight']);
    await emerge([...fromSource, 'sys-apps/civilight-release::civilight']);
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
    final gnu = await bestVersion('sys-apps/coreutils::gentoo');
    if (gnu.isNotEmpty) {
      throw BuildFailure('GNU coreutils is still installed: $gnu');
    }
    await requireVersion('sys-apps/coreutils::civilight[xattr]');
    for (final utility in ['ls', 'cp', 'stat']) {
      final version = await guestOutput(['/usr/bin/$utility', '--version']);
      if (!version.contains('uutils coreutils')) {
        throw BuildFailure('/usr/bin/$utility is not provided by uutils.');
      }
    }
  }

  /// Fetch through a GitLab API proxy when needed. Keep the canonical URL in
  /// the installed ebuild so it does not depend on the build host.
  Future<void> prepareFrostnovaSource() async {
    final api = Platform.environment['CIVILIGHT_GITLAB_API_URL'];
    if (api == null || api.isEmpty) return;
    await log.step('Fetch the pinned FrostNova archive', () async {
      final package = Directory(
        '${portageConfig.parent.path}/repos/civilight/gui-wm/frostnova',
      );
      final recipe = await package.list().singleWhere(
        (entry) => entry is File && entry.path.endsWith('.ebuild.json'),
      ) as File;
      final cargo = jsonDecode(await recipe.readAsString())['cargo'];
      final archive = cargo['archive'] as String;
      final source = Uri.parse(cargo['source'] as String);
      final uri = Uri.parse(
        '${api.replaceFirst(RegExp(r'/$'), '')}'
        '${source.path.substring('/api/v4'.length)}?${source.query}',
      );
      final path = cache == null
          ? '/var/cache/distfiles'
          : '${Gentoo.cacheMount}/distfiles';
      final distfiles = await Directory(at(path)).create(recursive: true);
      final manifest = await File('${package.path}/Manifest').readAsLines();
      final expected = manifest
          .singleWhere((line) => line.startsWith('DIST $archive '))
          .split(' ')[4];
      Future<bool> matches(File file) async =>
          await file.exists() &&
          (await capture('b2sum', ['--', file.path])).split(' ').first ==
              expected;
      final cached = File('${distfiles.path}/$archive');
      if (await matches(cached)) return;
      final scratch = await distfiles.createTemp('.frostnova-');
      try {
        final file = File('${scratch.path}/$archive');
        await download(uri.toString(), file.path);
        if (!await matches(file)) {
          throw const BuildFailure(
            'The FrostNova source archive checksum does not match.',
          );
        }
        await file.rename(cached.path);
      } finally {
        await scratch.delete(recursive: true);
      }
    });
  }

  /// Package each Git repository into the staged civilight repository and
  /// install it. See docs/GIT_PACKAGES.md.
  Future<void> installGitPackages(List<GitPackage> packages) async {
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
    await emerge(['--getbinpkg=n', '--usepkg=n', ...atoms]);
    for (final atom in atoms) {
      await requireVersion(atom);
    }
  }
}
