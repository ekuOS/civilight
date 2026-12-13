import 'dart:convert';
import 'dart:io';

import 'commands.dart';
import 'ebuild.dart' show renderEbuild;
import 'log.dart';

/// Files listed here are left out of a Git package. See docs/GIT_PACKAGES.md.
const ignoreFile = '.civilightignore';

/// Top-level guest directories a Git package may install into.
const installableRoots = {'etc', 'usr'};

String gitVersion(DateTime committed, String commit) {
  final time = committed.toUtc();
  String two(int value) => value.toString().padLeft(2, '0');
  return '0_p${time.year}${two(time.month)}${two(time.day)}'
      '${two(time.hour)}${two(time.minute)}${two(time.second)}'
      '_p${int.parse(commit.substring(0, 7), radix: 16)}';
}

/// A Git repository whose tree, at the head of one branch, becomes a package
/// in the local `civilight` Portage repository. The repository mirrors the
/// guest filesystem, so `etc/foo.conf` is installed as `/etc/foo.conf`.
class GitPackage {
  GitPackage({
    required this.package,
    required this.url,
    required this.branch,
    required this.description,
    required this.license,
    this.dependencies = const [],
  });

  final String package;
  final String url;
  final String branch;
  final String description;
  final String license;
  final List<String> dependencies;

  String get category => package.split('/').first;
  String get name => package.split('/').last;
  String get homepage =>
      url.endsWith('.git') ? url.substring(0, url.length - 4) : url;

  /// Load `[{"package", "url", "branch"?, "description", "license",
  /// "dependencies"?}, ...]`. A missing file declares no packages.
  static Future<List<GitPackage>> load(File file) async {
    if (!await file.exists()) return const [];
    final Object? entries;
    try {
      entries = jsonDecode(await file.readAsString());
    } on FormatException catch (error) {
      throw BuildFailure('${file.path}: $error');
    }
    if (entries is! List) {
      throw BuildFailure('${file.path}: expected a list of Git packages.');
    }
    final packageName = RegExp(
      r'^[a-z0-9][a-z0-9+_.-]*/[A-Za-z0-9+_][A-Za-z0-9+_-]*$',
    );
    final atom = RegExp(r'^(?:[<>=~!]+)?[\w+.-]+/[\w+.*:\[\],=-]+$');
    final text = RegExp(r'^[^\r\n\x00"$`\\]+$');
    final packages = <GitPackage>[];
    for (final entry in entries) {
      if (entry
          case {
            'package': final String package,
            'url': final String url,
            'description': final String description,
            'license': final String license,
          }
          when packageName.hasMatch(package) &&
              !RegExp(r'-[0-9]').hasMatch(package.split('/').last) &&
              RegExp(r'^https://[^\s"]+$').hasMatch(url) &&
              text.hasMatch(description) &&
              RegExp(r'^[\w+.-]+(?: [\w+.-]+)*$').hasMatch(license) &&
              entry.keys.every(
                (key) => const {
                  'package',
                  'url',
                  'branch',
                  'description',
                  'license',
                  'dependencies',
                }.contains(key),
              )) {
        final branch = entry['branch'] ?? 'main';
        if (branch is! String ||
            !RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_./-]*$').hasMatch(branch) ||
            branch.contains('..') ||
            branch.endsWith('/') ||
            branch.endsWith('.lock')) {
          throw BuildFailure('${file.path}: invalid branch for $package.');
        }
        final dependencies = entry['dependencies'] ?? const <Object?>[];
        if (dependencies is! List ||
            dependencies.any(
              (item) => item is! String || !atom.hasMatch(item),
            )) {
          throw BuildFailure(
            '${file.path}: invalid dependencies for $package.',
          );
        }
        if (packages.any((other) => other.package == package)) {
          throw BuildFailure('${file.path}: $package is declared twice.');
        }
        packages.add(
          GitPackage(
            package: package,
            url: url,
            branch: branch,
            description: description,
            license: license,
            dependencies: dependencies.cast<String>(),
          ),
        );
      } else {
        throw BuildFailure(
          '${file.path}: each Git package needs package (category/name), an '
          'https url, description, and license, and may set branch and '
          'dependencies.',
        );
      }
    }
    return packages;
  }

  /// Clone the head of [branch] into [scratch], remove ignored files, and
  /// write `CATEGORY/NAME/NAME-VERSION.ebuild` and `files/root/` into
  /// [repository]. Returns the exact atom to install.
  Future<String> stage(Directory repository, Directory scratch) async {
    final clone = '${scratch.path}/clone';
    final archive = '${scratch.path}/tree.tar';
    await run('git', [
      'clone',
      '--quiet',
      '--no-checkout',
      '--single-branch',
      '--branch',
      branch,
      '--filter=blob:none',
      '--',
      url,
      clone,
    ]);
    final commit = await capture('git', [
      '-C',
      clone,
      'rev-parse',
      '--verify',
      '--end-of-options',
      'refs/remotes/origin/$branch^{commit}',
    ]);
    if (!RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$').hasMatch(commit)) {
      throw BuildFailure('Could not resolve $branch in $url: $commit');
    }
    log.info('$package from $url $branch at $commit');
    final timestamp = int.parse(
      await capture('git', ['-C', clone, 'show', '-s', '--format=%ct', commit]),
    );
    await run('git', [
      '-C',
      clone,
      'archive',
      '--format=tar',
      '--output',
      archive,
      commit,
    ]);

    final directory = await Directory('${repository.path}/$package')
        .create(recursive: true);
    final tree = await Directory('${directory.path}/files/root')
        .create(recursive: true);
    await run('tar', [
      '--extract',
      '--no-same-owner',
      '--file',
      archive,
      '--directory',
      tree.path,
    ]);
    final patterns = await _readIgnore(File('${tree.path}/$ignoreFile'));
    await _prune(tree, '', patterns);
    await _validate(tree);

    final time = DateTime.fromMillisecondsSinceEpoch(
      timestamp * 1000,
      isUtc: true,
    );
    // Portage versions cannot contain hexadecimal digits. The commit time
    // orders versions; the second patch level is the first seven hex digits
    // of the commit hash in decimal (recover them with `printf %x`).
    final version = gitVersion(time, commit);
    final ebuild = renderEbuild({
      'description': description,
      'homepage': homepage,
      'license': license,
      'slot': '0',
      'keywords': ['amd64'],
      if (dependencies.isNotEmpty) 'dependencies': dependencies,
      'install': {'tree': 'root'},
    });
    await File('${directory.path}/$name-$version.ebuild').writeAsString(
      '# Generated from $url branch $branch at commit $commit.\n$ebuild',
    );
    return '=$package-$version::civilight';
  }
}

class _Pattern {
  _Pattern(this.regex, {required this.anchored, required this.directoryOnly});
  final RegExp regex;
  final bool anchored;
  final bool directoryOnly;

  bool matches(String path, {required bool directory}) {
    if (directoryOnly && !directory) return false;
    return regex.hasMatch(anchored ? path : path.split('/').last);
  }
}

/// Parse a gitignore-style subset: comments, `*`, `?`, `**`, a leading `/`
/// to anchor at the repository root, and a trailing `/` for directories.
Future<List<_Pattern>> _readIgnore(File file) async {
  if (!await file.exists()) return const [];
  final patterns = <_Pattern>[];
  for (final (index, raw) in (await file.readAsLines()).indexed) {
    var line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (line.startsWith('!') || line.contains('[') || line.contains(r'\')) {
      throw BuildFailure(
        '$ignoreFile:${index + 1}: negation, brackets, and escapes are not '
        'supported.',
      );
    }
    final directoryOnly = line.endsWith('/');
    if (directoryOnly) line = line.substring(0, line.length - 1);
    final anchored = line.contains('/');
    if (line.startsWith('/')) line = line.substring(1);
    if (line.isEmpty) {
      throw BuildFailure('$ignoreFile:${index + 1}: empty pattern.');
    }
    final expression = StringBuffer('^');
    for (var i = 0; i < line.length; i++) {
      if (line.startsWith('**/', i)) {
        expression.write('(?:.*/)?');
        i += 2;
      } else if (line.startsWith('/**', i) && i + 3 == line.length) {
        expression.write('(?:/.*)?');
        i += 2;
      } else if (line.startsWith('**', i)) {
        expression.write('.*');
        i += 1;
      } else if (line[i] == '*') {
        expression.write('[^/]*');
      } else if (line[i] == '?') {
        expression.write('[^/]');
      } else {
        expression.write(RegExp.escape(line[i]));
      }
    }
    expression.write(r'$');
    patterns.add(
      _Pattern(
        RegExp(expression.toString()),
        anchored: anchored,
        directoryOnly: directoryOnly,
      ),
    );
  }
  return patterns;
}

Future<void> _prune(
  Directory directory,
  String prefix,
  List<_Pattern> patterns,
) async {
  await for (final entry in directory.list(followLinks: false)) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    final path = prefix.isEmpty ? name : '$prefix/$name';
    final isDirectory = entry is Directory;
    if (path == ignoreFile ||
        patterns.any((p) => p.matches(path, directory: isDirectory))) {
      await entry.delete(recursive: true);
    } else if (entry is Directory) {
      await _prune(entry, path, patterns);
    }
  }
}

Future<void> _validate(Directory tree) async {
  var files = 0;
  await for (final entry in tree.list(followLinks: false)) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (entry is! Directory || !installableRoots.contains(name)) {
      throw BuildFailure(
        'A Git package may only install under '
        '${installableRoots.map((root) => '/$root').join(' and ')}; '
        'found /$name. List other files in $ignoreFile.',
      );
    }
  }
  await for (final entry in tree.list(recursive: true, followLinks: false)) {
    if (entry is File || entry is Link) {
      files++;
    } else if (entry is! Directory) {
      throw BuildFailure('Unsupported file type: ${entry.path}');
    }
  }
  if (files == 0) {
    throw const BuildFailure('A Git package must install at least one file.');
  }
}
