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
      'default': {
        'tags': ['ubuntu'],
      },
      for (final flavor in flavors)
        'image-${flavor['name']}': {
          'image': 'fedora:44',
          'resource_group': 'civilight-image-build',
          'timeout': '12 hours',
          'variables': {'CIVILIGHT_BUILD_JOBS': '2'},
          'before_script': [
            'dnf -y install curl unzip',
            'curl --fail --silent --show-error --location --retry 3 '
                'https://storage.googleapis.com/dart-archive/channels/stable/'
                'release/3.14.1/sdk/dartsdk-linux-x64-release.zip '
                '--output /tmp/dartsdk.zip',
            'unzip -q /tmp/dartsdk.zip -d /opt',
          ],
          'script': [
            '/opt/dart-sdk/bin/dart run ci/build_and_capture.dart --gitlab'
                '${flavor['src']!.isEmpty ? '' : ' --src ${flavor['src']}'}',
          ],
          'artifacts': {
            'name': '${flavor['name']}-login',
            'when': 'always',
            'expire_in': '14 days',
            'paths': [
              for (final file in [
                if (flavor['login'] == 'gdm' || flavor['login'] == 'sddm')
                  'gui.png'
                else
                  'login.png',
                'serial.log',
                'last-screen.png',
                'screen.txt',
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
