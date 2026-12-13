import 'dart:convert';
import 'dart:io';

import 'cargo_ebuild.dart';
import 'commands.dart';
import 'git_package.dart';
import 'log.dart';

/// Resolve the branch once, then use that exact tree for both Cargo and Portage.
Future<void> stageFrostnova(
  File recipe,
  Directory package,
  Directory distfiles,
) async {
  final data = jsonDecode(await recipe.readAsString()) as Map<String, dynamic>;
  final cargo = data['cargo'] as Map<String, dynamic>;
  final branch = cargo['branch'] as String;
  final project = '/projects/${cargo['project']}/repository';
  final canonical = '${Uri.parse(data['homepage']).origin}/api/v4';
  final proxy = Platform.environment['CIVILIGHT_GITLAB_API_URL'];
  final api = proxy == null || proxy.isEmpty
      ? canonical
      : proxy.replaceFirst(RegExp(r'/$'), '');
  await distfiles.create(recursive: true);
  await package.create(recursive: true);
  final scratch = await distfiles.createTemp('.frostnova-');
  try {
    final ref = File('${scratch.path}/branch.json');
    await download(
      '$api$project/branches/${Uri.encodeComponent(branch)}',
      ref.path,
    );
    final head = jsonDecode(await ref.readAsString())['commit'];
    final commit = head['id'] as String;
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(commit)) {
      throw const BuildFailure('Invalid FrostNova Git commit.');
    }
    final version = gitVersion(DateTime.parse(head['committed_date']), commit);
    log.info('FrostNova $branch at $commit (version $version)');
    final endpoint = '$project/archive.tar.gz?sha=$commit';
    final archive = 'frostnova-$commit.tar.gz';
    final directory = 'frostnova-$commit-$commit';
    final source = File('${scratch.path}/$archive');
    await download('$api$endpoint', source.path);
    final lock = await capture('tar', [
      '-xOf',
      source.path,
      '$directory/Cargo.lock',
    ]);
    final crates = lockedCrates(lock);
    final lines = [await _manifestLine(source)];
    await source.rename('${distfiles.path}/$archive');
    await log.step('Verify ${crates.length} locked FrostNova crates', () async {
      for (var i = 0; i < crates.length; i += 6) {
        lines.addAll(
          await Future.wait(
            crates.skip(i).take(6).map((crate) async {
              final (name, release, checksum) = crate;
              final filename = '$name-$release.crate';
              final cached = File('${distfiles.path}/$filename');
              if (!await cached.exists() ||
                  await _hash('sha256sum', cached) != checksum) {
                final temp = File('${scratch.path}/$filename');
                await download(
                  'https://static.crates.io/crates/$name/$filename',
                  temp.path,
                );
                if (await _hash('sha256sum', temp) != checksum) {
                  throw BuildFailure('Cargo.lock checksum mismatch: $filename');
                }
                await temp.rename(cached.path);
              }
              return _manifestLine(cached);
            }),
          ),
        );
      }
    });
    await File('${package.path}/Manifest')
        .writeAsString('${lines.join('\n')}\n');
    final ebuild = renderCargoEbuild(
      data,
      '$canonical$endpoint',
      archive,
      directory,
      [for (final (name, release, _) in crates) '$name@$release'],
    );
    await File('${package.path}/frostnova-$version.ebuild')
        .writeAsString(ebuild);
  } finally {
    await scratch.delete(recursive: true);
  }
}

/// Cargo writes registry packages in a canonical format. Reject other sources
/// instead of silently leaving a dependency out of the offline build.
List<(String, String, String)> lockedCrates(String lock) {
  final crates = <(String, String, String)>[];
  for (final section in lock.split('[[package]]').skip(1)) {
    String? field(String key) =>
        RegExp('^$key = "([^"]+)"', multiLine: true).firstMatch(section)?[1];
    final source = field('source');
    if (source == null) continue;
    final name = field('name') ?? '';
    final release = field('version') ?? '';
    final checksum = field('checksum') ?? '';
    if (source != 'registry+https://github.com/rust-lang/crates.io-index' ||
        !RegExp(r'^[\w-]+$').hasMatch(name) ||
        !RegExp(r'^\d+\.\d+\.\d+[\w+.-]*$').hasMatch(release) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(checksum)) {
      throw BuildFailure('Unsupported Cargo.lock entry for $name ($source).');
    }
    crates.add((name, release, checksum));
  }
  if (crates.isEmpty)
    throw const BuildFailure('No crates in FrostNova Cargo.lock.');
  return crates;
}

Future<String> _hash(String tool, File file) async =>
    (await capture(tool, ['--', file.path])).split(' ').first;

Future<String> _manifestLine(File file) async =>
    'DIST ${file.uri.pathSegments.last} ${await file.length()} '
    'BLAKE2B ${await _hash('b2sum', file)} SHA512 ${await _hash('sha512sum', file)}';
