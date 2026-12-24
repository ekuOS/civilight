import 'dart:convert';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/flavor.dart';
import '../lib/log.dart';
import 'capture_login.dart' show loginScreenFor;

Future<void> main(List<String> args) => runScript(() async {
  if (args.isNotEmpty && (args.length != 2 || args.first != '--exclude')) {
    throw const BuildFailure(
      'Usage: dart run ci/flavor_matrix.dart [--exclude NAME]',
    );
  }
  final excluded = args.isEmpty ? null : args.last;
  final src = Directory.fromUri(Platform.script.resolve('../src/'));
  final names = <String>[];
  await for (final dir in src.list(followLinks: false)) {
    if (dir is! Directory) continue;
    final name = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name == excluded) continue;
    await Flavor.load(name, src);
    loginScreenFor(name);
    names.add(name);
  }
  names.sort();
  final matrix = jsonEncode({
    'include': [
      for (final name in names) {'src': name},
    ],
  });
  final output = Platform.environment['GITHUB_OUTPUT'];
  if (output == null) {
    print(matrix);
  } else {
    await File(output).writeAsString('matrix=$matrix\n', mode: FileMode.append);
  }
});
