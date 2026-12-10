import 'dart:convert';
import 'dart:io';

import '../lib/flavor.dart';
import 'capture_login.dart' show loginScreenFor;

Future<void> main(List<String> args) async {
  final gitlab = args.length == 1 && args.single == '--gitlab';
  if (args.isNotEmpty && !gitlab) {
    stderr.writeln('Usage: dart run ci/flavor_matrix.dart [--gitlab]');
    exitCode = 64;
    return;
  }
  final src = Directory.fromUri(Platform.script.resolve('../src/'));
  final names = <String>[];
  await for (final dir in src.list(followLinks: false)) {
    if (dir is! Directory) continue;
    final name = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
    await Flavor.load(name, src);
    names.add(name);
  }
  names.sort();
  final flavors = [
    {'name': 'minimal', 'src': '', 'login': 'console'},
    for (final name in names)
      {'name': 'flavor-$name', 'src': name, 'login': loginScreenFor(name).name},
  ];
  if (gitlab) {
    final pipeline = {
      for (final flavor in flavors)
        'image-${flavor['name']}': {
          'extends': '.civilight-image',
          'variables': {'CIVILIGHT_FLAVOR': flavor['src']},
          'artifacts': {
            'name': 'civilight-${flavor['name']}',
            'when': 'always',
            'expire_in': '3 days',
            'paths': [
              for (final file in [
                'civilight.raw',
                'setup.png',
                if (flavor['login'] == 'gdm' || flavor['login'] == 'sddm')
                  'gui.png'
                else
                  'login.png',
                if (flavor['src'] == 'frostnova') 'desktop.png',
                'serial.log',
                'last-screen.png',
                'screen.txt',
                'build.log.gz',
              ])
                'out/ci/${flavor['name']}/$file',
            ],
          },
        },
    };
    print(const JsonEncoder.withIndent('  ').convert(pipeline));
    return;
  }
  final matrix = jsonEncode({'include': flavors});
  final output = Platform.environment['GITHUB_OUTPUT'];
  if (output == null) {
    print(matrix);
  } else {
    await File(output).writeAsString('matrix=$matrix\n', mode: FileMode.append);
  }
}
