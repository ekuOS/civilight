import 'dart:convert';
import 'dart:io';

import 'commands.dart';
import 'packages.dart';
import 'git_package.dart';

/// A signed Gentoo binhost with an overlay, declared in src/NAME/binhosts.json.
/// Its packages are installed only from the binhost, never from source.
class Binhost {
  Binhost(
    this.repo,
    this.url,
    this.fingerprint,
    this.packages,
    this.licenses,
    this.key,
  );
  final String repo;
  final String url;
  final String fingerprint;
  final List<String> packages;
  final List<String> licenses;
  final File key;

  static Future<List<Binhost>> load(Directory flavor) async {
    final file = File('${flavor.path}/binhosts.json');
    if (!await file.exists()) return const [];
    final Object? entries;
    try {
      entries = jsonDecode(await file.readAsString());
    } on FormatException catch (error) {
      throw BuildFailure('${file.path}: $error');
    }
    if (entries is! List) {
      throw BuildFailure('${file.path}: expected a list of binhosts.');
    }
    final name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');
    final package = RegExp(r'^[\w+.-]+/[\w+.-]+$');
    final license = RegExp(r'^[\w+.-]+$');
    final binhosts = <Binhost>[];
    for (final entry in entries) {
      List<String> strings(Object? value, RegExp pattern, String field) {
        if (value == null && field == 'licenses') return const [];
        if (value is! List ||
            (field == 'packages' && value.isEmpty) ||
            value.any((item) => item is! String || !pattern.hasMatch(item))) {
          throw BuildFailure('${file.path}: invalid $field in $entry.');
        }
        return value.cast<String>();
      }

      if (entry
          case {
            'repo': final String repo,
            'url': final String url,
            'fingerprint': final String fingerprint,
          }
          when name.hasMatch(repo) &&
              RegExp(r'^https://[^\s"]+[^/\s"]$').hasMatch(url) &&
              RegExp(r'^[0-9A-F]{40}$').hasMatch(fingerprint)) {
        final key = File('${flavor.path}/keys/$repo.asc');
        if (!await key.exists()) {
          throw BuildFailure('Signing key not found: ${key.path}');
        }
        binhosts.add(
          Binhost(
            repo,
            url,
            fingerprint,
            strings(entry['packages'], package, 'packages'),
            strings(entry['licenses'], license, 'licenses'),
            key,
          ),
        );
      } else {
        throw BuildFailure(
          '${file.path}: each binhost needs a repo name, an https url '
          'without a trailing slash, and a 40-digit uppercase fingerprint.',
        );
      }
    }
    return binhosts;
  }
}

/// The flavor built when `--src` is not given.
const defaultFlavor = 'frostnova';

class Flavor {
  Flavor(this.source, this.packages, this.binhosts, this.gitPackages);
  final Directory source;
  final List<String> packages;
  final List<Binhost> binhosts;
  final List<GitPackage> gitPackages;
  Directory get overlay => Directory('${source.path}/overlay');

  static Future<Flavor> load(String argument, Directory sources) async {
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(argument)) {
      throw BuildFailure(
        '--src expects a flavor name such as gnome: $argument',
      );
    }
    final directory = Directory('${sources.path}/$argument');
    final list = File('${directory.path}/packages.conf');
    if (!await list.exists()) {
      throw BuildFailure('Flavor package list not found: ${list.path}');
    }
    return Flavor(
      directory.absolute,
      await readPackages(list),
      await Binhost.load(directory.absolute),
      await GitPackage.load(File('${directory.path}/git-packages.json')),
    );
  }
}

// Extract inside the guest: absolute symlinks in either tree must resolve
// relative to the guest, not the build host. Preserve modes and symlinks,
// but never import the checkout user's uid/gid into the image.
Future<void> applyOverlay(
  Directory tree,
  Directory root, {
  String at = '/',
}) async {
  if (!await tree.exists()) return;
  final archive = await Process.start('tar', [
    '--create',
    '--file=-',
    '--owner=0',
    '--group=0',
    '-C',
    tree.path,
    '.',
  ]);
  final extract = await Process.start('chroot', [
    root.path,
    'tar',
    '--extract',
    '--file=-',
    '--no-overwrite-dir',
    '--same-permissions',
    '-C',
    at,
  ]);
  try {
    await Future.wait([
      archive.stdout.pipe(extract.stdin),
      archive.stderr.forEach(stderr.add),
      extract.stderr.forEach(stderr.add),
      extract.stdout.forEach(stdout.add),
    ]);
    if (await archive.exitCode != 0 || await extract.exitCode != 0) {
      throw BuildFailure('Could not apply overlay ${tree.path} to $at');
    }
  } finally {
    archive.kill();
    extract.kill();
  }
}
