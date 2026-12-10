import 'dart:convert';
import 'dart:io';

import 'commands.dart';
import 'cargo_ebuild.dart';
import 'libressl_ebuild.dart';

String renderEbuild(Object? data) {
  const metadata = {
    'description': 'DESCRIPTION',
    'homepage': 'HOMEPAGE',
    'license': 'LICENSE',
    'slot': 'SLOT',
    'keywords': 'KEYWORDS',
    'use': 'IUSE',
    'requiredUse': 'REQUIRED_USE',
    'dependencies': 'RDEPEND',
  };
  if (data is! Map<String, dynamic> ||
      data.keys.any((key) => key != 'install' && !metadata.containsKey(key))) {
    throw const FormatException('Expected structured ebuild metadata.');
  }
  String field(Object? value, String name) {
    if (value is String &&
        value.isNotEmpty &&
        !value.contains(RegExp(r'[\r\n\x00]'))) {
      return value;
    }
    throw FormatException('Expected a nonempty single-line $name.');
  }

  List<String> fields(Object? value, String name) {
    if (value is! List || value.isEmpty) {
      throw FormatException('Expected a nonempty $name array.');
    }
    return [for (final item in value) field(item, name)];
  }

  String quote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  final output = StringBuffer('EAPI=8\n');
  for (final entry in metadata.entries) {
    final key = entry.key;
    if (const {'use', 'requiredUse', 'dependencies'}.contains(key) &&
        !data.containsKey(key)) {
      continue;
    }
    final value = switch (key) {
      'description' ||
      'homepage' ||
      'license' ||
      'slot' => field(data[key], key),
      _ => fields(data[key], key).join(' '),
    };
    output.writeln('${entry.value}=${quote(value)}');
  }
  if (data.containsKey('dependencies')) {
    output.writeln(r'DEPEND="${RDEPEND}"');
  }
  output.writeln(r'S="${WORKDIR}"');

  final install = data['install'];
  const installKeys = {
    'directory',
    'target',
    'appletPrefix',
    'applets',
    'aliases',
    'file',
    'tree',
  };
  if (install is! Map<String, dynamic> ||
      install.keys.any((key) => !installKeys.contains(key))) {
    throw const FormatException('Expected structured install options.');
  }
  String filename(Object? value, String key) {
    final name = field(value, key);
    if (!RegExp(r'^(?:\[|[A-Za-z0-9_][A-Za-z0-9_.+-]*)$').hasMatch(name)) {
      throw FormatException('Invalid filename in $key.');
    }
    return name;
  }

  if (install.containsKey('tree')) {
    // Install a staged files/NAME tree that mirrors the guest filesystem,
    // preserving modes and symlinks. Used by Git packages.
    if (install.length != 1) {
      throw const FormatException('A tree install only takes tree.');
    }
    final tree = filename(install['tree'], 'install.tree');
    output
      ..writeln()
      ..writeln('src_install() {')
      ..writeln(
        '\tcp -dR --preserve=mode "\${FILESDIR}/$tree/." "\${ED}/" || die',
      )
      ..writeln('}');
    return output.toString();
  }
  final directory = field(install['directory'], 'install.directory');
  if (!directory.startsWith('/') ||
      directory
          .substring(1)
          .split('/')
          .any(
            (component) =>
                !RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.+-]*$').hasMatch(component),
          )) {
    throw const FormatException('Expected an absolute install directory.');
  }
  if (install.containsKey('file')) {
    if (install.length != 2) {
      throw const FormatException(
        'A file install only takes file and directory.',
      );
    }
    final name = filename(install['file'], 'install.file');
    output
      ..writeln()
      ..writeln('src_install() {')
      ..writeln('\tinsinto ${quote(directory)}')
      ..writeln('\tdoins "\${FILESDIR}/$name"')
      ..writeln('}');
    return output.toString();
  }
  final target = filename(install['target'], 'install.target');
  final prefix = filename(install['appletPrefix'], 'install.appletPrefix');
  List<String> names(String key) => [
    for (final name in fields(install[key], 'install.$key'))
      filename(name, 'install.$key'),
  ];
  final applets = names('applets');
  final aliases = names('aliases');
  output.writeln(r'''
src_install() {
	local applet
	local applets=(''');
  for (final applet in applets) {
    output.writeln('\t\t${quote(applet)}');
  }
  output.writeln('\t)');
  output.writeln('\tfor applet in "\${applets[@]}"; do');
  output.writeln(
    '\t\t[[ -x "\${ESYSROOT}$directory/$prefix\${applet}" ]] || '
    'die "Missing applet \${applet}"',
  );
  output.writeln('\t\tdosym ${quote(target)} "$directory/\${applet}"');
  output.writeln('\tdone');
  for (final alias in aliases) {
    output.writeln('\tdosym ${quote(target)} ${quote('$directory/$alias')}');
  }
  output.writeln('}');
  return output.toString();
}

/// Materialize ebuild sources in a staged copy of the local Portage repository.
Future<void> materializeEbuilds(Directory repository, Directory gentoo) async {
  final sources = <File>[];
  await for (final entry in repository.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entry is Directory) continue;
    if (entry.path.endsWith('.ebuild')) {
      throw BuildFailure(
        'Use an .ebuild.json source instead of ${entry.path}.',
      );
    }
    if (!entry.path.endsWith('.ebuild.json')) continue;
    if (entry is! File) {
      throw BuildFailure('Expected a regular file at ${entry.path}.');
    }
    sources.add(entry);
  }
  final libressl = File('${repository.path}/metadata/libressl.json');
  for (final source in sources) {
    final String ebuild;
    try {
      final data = jsonDecode(await source.readAsString());
      ebuild = switch (data) {
        final Map<String, dynamic> recipe when recipe.containsKey('upstream') =>
          await renderLibreSslEbuild(
            source,
            gentoo,
            recipe,
            jsonDecode(await libressl.readAsString()),
          ),
        final Map<String, dynamic> recipe when recipe.containsKey('cargo') =>
          await renderCargoEbuild(source, recipe),
        _ => renderEbuild(data),
      };
    } on FormatException catch (error) {
      throw BuildFailure(
        'Invalid ebuild source ${source.path}: ${error.message}',
      );
    }
    final target = File(source.path.substring(0, source.path.length - 5));
    await target.writeAsString(ebuild);
    await source.delete();
  }
}
