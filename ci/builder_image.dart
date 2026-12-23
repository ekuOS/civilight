import 'dart:convert';
import 'dart:io';

import '../lib/log.dart';

const dartImage = 'docker.io/library/dart:3.14.1';
const builderBase = 'docker.io/library/ubuntu:26.04';

const ubuntuPackages = [
  'binutils',
  'ca-certificates',
  'coreutils',
  'cpio',
  'curl',
  'dosfstools',
  'e2fsprogs',
  'fdisk',
  'git',
  'gnupg',
  'gpgv',
  'gzip',
  'libegl-mesa0',
  'libgl1-mesa-dri',
  'mkosi',
  'mtools',
  'openssl',
  'ovmf-generic',
  'qemu-system-modules-opengl',
  'qemu-system-x86',
  'systemd',
  'systemd-boot-tools',
  'systemd-repart',
  'systemd-ukify',
  'tar',
  'tesseract-ocr',
  'tesseract-ocr-eng',
  'udev',
  'util-linux',
  'xz-utils',
  'zstd',
];

String builderDockerfile() {
  final apt = jsonEncode([
    'sh',
    '-ec',
    'apt-get update && apt-get install -y --no-install-recommends "\$@" '
        '&& apt-get clean && rm -rf /var/lib/apt/lists/*',
    'apt-install',
    ...ubuntuPackages,
  ]);
  return '''
FROM $dartImage AS sdk
FROM $builderBase
COPY --from=sdk /usr/lib/dart /opt/dart
RUN $apt
''';
}

Future<void> main() => runScript(() async => stdout.write(builderDockerfile()));
