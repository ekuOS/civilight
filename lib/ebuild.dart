import 'dart:convert';
import 'dart:io';

import 'commands.dart';

/// Materialize ebuild sources in a staged copy of the local Portage repository.
Future<void> materializeEbuilds(Directory repository) async {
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
  for (final source in sources) {
    final Object? data;
    try {
      data = jsonDecode(await source.readAsString());
    } on FormatException catch (error) {
      throw BuildFailure('Invalid JSON in ${source.path}: ${error.message}');
    }
    if (data case {'lines': final List<dynamic> lines}
        when lines.isNotEmpty &&
            lines.every(
              (line) => line is String && !line.contains(RegExp(r'[\r\n\x00]')),
            )) {
      final target = File(source.path.substring(0, source.path.length - 5));
      await target.writeAsString('${lines.join('\n')}\n');
      await source.delete();
    } else {
      throw BuildFailure(
        '${source.path} must contain a nonempty "lines" array of source lines.',
      );
    }
  }
}
