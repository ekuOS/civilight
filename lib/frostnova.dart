import 'dart:convert';
import 'dart:io';

import 'cargo_ebuild.dart';
import 'commands.dart';
import 'git_package.dart';
import 'log.dart';

const _archiveMirrors = {
  'https://www.scintilla.org/scintilla570.tgz': 'https://downloads.sourceforge.net/project/scintilla/scintilla/5.7.0/scintilla570.tgz',
  'https://www.scintilla.org/lexilla560.tgz': 'https://downloads.sourceforge.net/project/scintilla/lexilla/5.6.0/lexilla560.tgz',
};

/// Resolve the branch once, then use that exact tree for both Cargo and Portage.
Future<void> stageFrostnova(
  File recipe,
  Directory package,
  Directory distfiles,
) async {
  final data = jsonDecode(await recipe.readAsString()) as Map<String, dynamic>;
  final cargo = data['cargo'] as Map<String, dynamic>;
  final branch = cargo['branch'] as String;
  final url = cargo['repository'] as String;
  await distfiles.create(recursive: true);
  await package.create(recursive: true);
  final scratch = await distfiles.createTemp('.frostnova-');
  try {
    final clone = '${scratch.path}/clone';
    await log.step(
      'Clone FrostNova from $url',
      () => run('git', [
        'clone',
        '--quiet',
        '--no-checkout',
        '--single-branch',
        '--depth',
        '1',
        '--branch',
        branch,
        '--',
        url,
        clone,
      ]),
    );
    final commit = await capture('git', [
      '-C',
      clone,
      'rev-parse',
      '--verify',
      'HEAD^{commit}',
    ]);
    final timestamp = await capture('git', [
      '-C',
      clone,
      'show',
      '-s',
      '--format=%cI',
      commit,
    ]);
    final version = gitVersion(DateTime.parse(timestamp), commit);
    log.info('FrostNova $branch at $commit (version $version)');
    final directory = 'frostnova-$commit';
    final archive = '$directory.tar.gz';
    final source = File('${scratch.path}/$archive');
    await run('git', [
      '-C',
      clone,
      'archive',
      '--format=tar.gz',
      '--prefix=$directory/',
      '--output=${source.path}',
      commit,
    ]);
    final lock = await capture('tar', [
      '-xOf',
      source.path,
      '$directory/Cargo.lock',
    ]);
    final crates = lockedCrates(lock);
    final downloads = await buildScriptDownloads(source);
    final lines = <String>[];
    for (final (url, filename, checksum) in downloads) {
      log.info('Build-script download: $url');
      lines.add(
        await _fetchVerified(url, filename, checksum, distfiles, scratch),
      );
    }
    await log.step('Verify ${crates.length} locked FrostNova crates', () async {
      for (var i = 0; i < crates.length; i += 6) {
        lines.addAll(
          await Future.wait(
            crates.skip(i).take(6).map((crate) async {
              final (name, release, checksum) = crate;
              final filename = '$name-$release.crate';
              return _fetchVerified(
                'https://static.crates.io/crates/$name/$filename',
                filename,
                checksum,
                distfiles,
                scratch,
              );
            }),
          ),
        );
      }
    });
    await File('${package.path}/Manifest')
        .writeAsString('${lines.join('\n')}\n');
    final files = await Directory('${package.path}/files').create();
    // The Git proxy does not serve prebuilt archives. Store our archive
    // with the ebuild so it can also be unpacked after the distfile cache is gone.
    await source.copy('${files.path}/$archive');
    await File('${files.path}/offline-curl').writeAsString(
      offlineCurl({for (final (url, filename, _) in downloads) url: filename}),
    );
    final ebuild = renderCargoEbuild(
      data,
      archive,
      directory,
      [for (final (name, release, _) in crates) '$name@$release'],
      [
        for (final (url, filename, _) in downloads) ...[
          '$url -> $filename',
          if (_archiveMirrors[url] case final String mirror)
            '$mirror -> $filename',
        ],
      ],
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

/// Build scripts that fetch third-party sources pin each archive with its
/// SHA-256 next to the URL, e.g. FrostNova Text's Scintilla and Lexilla.
/// Collect them so Portage can supply the archives to the offline build.
Future<List<(String, String, String)>> buildScriptDownloads(
  File archive,
) async {
  final members = (await capture('tar', [
    '-tzf',
    archive.path,
  ])).split('\n').where((path) => path.endsWith('/build.rs'));
  final pin = RegExp(r'"(https://[^"\s]+)",\s*"([0-9a-f]{64})"');
  final downloads = <String, (String, String, String)>{};
  for (final member in members) {
    final script = await capture('tar', ['-xOzf', archive.path, member]);
    for (final match in pin.allMatches(script)) {
      final url = match[1]!;
      final filename = 'frostnova-${Uri.parse(url).pathSegments.last}';
      if (!RegExp(r'^[\w.+-]+$').hasMatch(filename)) {
        throw BuildFailure('Unsupported download in $member: $url');
      }
      downloads[url] = (url, filename, match[2]!);
    }
  }
  return downloads.values.toList();
}

/// A `curl` replacement for build scripts: it copies pinned archives from
/// DISTDIR and fails for anything else, so the build stays offline.
String offlineCurl(Map<String, String> downloads) {
  final cases = StringBuffer();
  for (final MapEntry(key: url, value: filename) in downloads.entries) {
    cases.writeln("  '$url') file=$filename ;;");
  }
  return '''#!/bin/sh
# Generated by Civilight: serve pinned build-script downloads from DISTDIR.
output= previous=
for argument; do
  [ "\$previous" = --output ] && output=\$argument
  previous=\$argument
done
case "\$previous" in
$cases  *) echo "offline build: no distfile for \$previous" >&2; exit 1 ;;
esac
[ -n "\$output" ] || { echo 'offline build: missing --output' >&2; exit 1; }
exec cp -- "@DISTDIR@/\$file" "\$output"
''';
}

Future<String> _fetchVerified(
  String url,
  String filename,
  String checksum,
  Directory distfiles,
  Directory scratch,
) async {
  final cached = File('${distfiles.path}/$filename');
  if (!await cached.exists() || await _hash('sha256sum', cached) != checksum) {
    final temp = File('${scratch.path}/$filename');
    try {
      await download(url, temp.path);
    } on CommandFailure catch (error) {
      final mirror = _archiveMirrors[url];
      if (mirror == null) rethrow;
      log.warn('${error.message} Trying $mirror');
      await download(mirror, temp.path);
    }
    if (await _hash('sha256sum', temp) != checksum) {
      throw BuildFailure('SHA-256 mismatch: $filename from $url');
    }
    await temp.rename(cached.path);
  }
  return _manifestLine(cached);
}

Future<String> _hash(String tool, File file) async =>
    (await capture(tool, ['--', file.path])).split(' ').first;

Future<String> _manifestLine(File file) async =>
    'DIST ${file.uri.pathSegments.last} ${await file.length()} '
    'BLAKE2B ${await _hash('b2sum', file)} SHA512 ${await _hash('sha512sum', file)}';
