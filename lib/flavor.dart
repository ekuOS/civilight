import 'dart:convert';
import 'dart:io';

import 'commands.dart';
import 'gentoo.dart' show readPackages;
import 'stylesheet.dart';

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

class Flavor {
  Flavor(this.source, this.packages, this.binhosts);
  final Directory source;
  final List<String> packages;
  final List<Binhost> binhosts;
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
    );
  }
}

// Extract inside the guest: absolute symlinks in either tree must resolve
// relative to the guest, not the build host. Preserve modes and symlinks,
// but never import the checkout user's uid/gid into the image. Structured
// `*.css.jsonc` files are rendered to `*.css` and not installed themselves.
Future<void> applyOverlay(
  Directory tree,
  Directory root, {
  String at = '/',
}) async {
  if (!await tree.exists()) return;
  // Render every stylesheet before changing the guest, so an invalid file
  // cannot leave a partially applied overlay.
  // The guest root sits in the build workspace, outside the checkout.
  final generated = await root.parent.createTemp('css-');
  try {
    await for (final entry in tree.list(recursive: true, followLinks: false)) {
      if (entry is! File || !entry.path.endsWith(stylesheetSuffix)) continue;
      final relative = entry.path.substring(tree.path.length + 1);
      final css = File(
        '${generated.path}/'
        '${relative.substring(0, relative.length - '.jsonc'.length)}',
      );
      await css.parent.create(recursive: true);
      await css.writeAsString(
        renderStylesheet(await entry.readAsString(), relative),
      );
      final mode = (await entry.stat()).mode & 0x1ff;
      await run('chmod', [mode.toRadixString(8), css.path]);
    }
    await _extract(tree, root, at, exclude: '*$stylesheetSuffix');
    await _extract(generated, root, at);
  } finally {
    await generated.delete(recursive: true);
  }
}

Future<void> _extract(
  Directory tree,
  Directory root,
  String at, {
  String? exclude,
}) async {
  final archive = await Process.start('tar', [
    '--create',
    '--file=-',
    '--owner=0',
    '--group=0',
    if (exclude != null) '--exclude=$exclude',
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
