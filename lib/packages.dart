import 'dart:io';

import 'commands.dart';

/// Read a package list: one Portage atom per line, with `#` comments.
Future<List<String>> readPackages(File file) async {
  final packages = <String>{};
  final lines = await file.readAsLines();
  // Portage validates the atom itself. Require a category and disallow options
  // or whitespace so each line can be passed as one argument.
  final atom = RegExp(r'^(?:[<>=~]+)?[\w+.-]+/[\w+.*:-]+$');
  for (final (index, line) in lines.indexed) {
    final value = line.split('#').first.trim();
    if (value.isEmpty) continue;
    if (!atom.hasMatch(value)) {
      throw BuildFailure(
        '${file.path}:${index + 1}: expected one Portage atom.',
      );
    }
    packages.add(value);
  }
  return packages.toList();
}
