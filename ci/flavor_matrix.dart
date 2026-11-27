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
          'resource_group': 'civilight-image-build',
          'timeout': '12 hours',
          'variables': {
            'CIVILIGHT_BUILD_JOBS': '6',
            'DOCKER_CONFIG': '\$CI_PROJECT_DIR/.docker-\$CI_JOB_ID',
          },
          'before_script': [
            'mkdir -p out/ci',
            'printf \'%s\' "\$CI_REGISTRY_PASSWORD" | docker login '
                '--username "\$CI_REGISTRY_USER" --password-stdin "\$CI_REGISTRY"',
            'builder="\$CI_REGISTRY_IMAGE/builder:ubuntu26.04-'
                '\$(sha256sum ci/builder_image.dart | cut -d \' \' -f 1)"',
            'docker pull "\$builder"',
          ],
          'script': [
            'docker run --rm --name "civilight-build-\$CI_JOB_ID" --privileged '
                '--network=host --env CIVILIGHT_BUILD_JOBS '
                '--env "CIVILIGHT_ARTIFACT_OWNER=\$(id -u):\$(id -g)" '
                '--mount "type=volume,src=civilight-portage-v1-\$CI_PROJECT_ID,dst=/portage-cache" '
                '--mount "type=bind,src=\$CI_PROJECT_DIR,dst=/src,readonly" '
                '--mount "type=bind,src=\$CI_PROJECT_DIR/out/ci,dst=/artifacts" '
                '"\$builder" /opt/dart/bin/dart /src/ci/build_and_capture.dart --gitlab'
                '${flavor['src']!.isEmpty ? '' : ' --src ${flavor['src']}'}',
          ],
          'after_script': [
            'docker rm -f "civilight-build-\$CI_JOB_ID" '
                '>/dev/null 2>&1 || true',
            'rm -f -- "\$DOCKER_CONFIG/config.json"',
            'rmdir --ignore-fail-on-non-empty "\$DOCKER_CONFIG" 2>/dev/null || true',
          ],
          'artifacts': {
            'name': 'civilight-${flavor['name']}',
            'when': 'always',
            'expire_in': '3 days',
            'paths': [
              for (final file in [
                'civilight.raw',
                if (flavor['src']!.isNotEmpty) 'setup.png',
                if (flavor['login'] == 'gdm' || flavor['login'] == 'sddm')
                  'gui.png'
                else
                  'login.png',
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
