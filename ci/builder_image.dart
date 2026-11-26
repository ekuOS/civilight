import 'dart:convert';
import 'dart:io';

const dartImage = 'docker.io/library/dart:3.14.1';

const alpinePackages = [
  'binutils',
  'blkid',
  'btrfs-progs',
  'coreutils',
  'cpio',
  'curl',
  'dosfstools',
  'eudev',
  'gcompat',
  'gnupg',
  'gnu-libiconv',
  'gpgv',
  'gzip',
  'libstdc++',
  'mesa-dri-gallium',
  'mesa-egl',
  'mkosi',
  'mtools',
  'openssl',
  'ovmf',
  'qemu-system-x86_64',
  'qemu-hw-display-virtio-vga',
  'qemu-hw-display-virtio-vga-gl',
  'qemu-ui-egl-headless',
  'sfdisk',
  'tar',
  'tesseract-ocr',
  'tesseract-ocr-data-eng',
  'ukify',
  'util-linux',
  'xz',
];

String builderDockerfile() {
  const systemdTools = [
    'bootctl',
    'systemctl',
    'systemd-firstboot',
    'systemd-hwdb',
    'systemd-repart',
    'systemd-sysusers',
    'systemd-tmpfiles',
  ];
  const runtime = '/usr/lib/civilight-systemd';
  final output = StringBuffer();
  void from(String image, {String? stage}) =>
      output.writeln('FROM $image${stage == null ? '' : ' AS $stage'}');
  void run(List<String> args) => output.writeln('RUN ${jsonEncode(args)}');
  void copy(String stage, String source, String destination) =>
      output.writeln('COPY --from=$stage $source $destination');

  from(dartImage, stage: 'sdk');
  // Alpine ships ukify and the EFI files, but not these three host tools.
  // Give them their own glibc loader/libraries without changing Alpine's libc.
  from('docker.io/library/debian:sid-slim', stage: 'systemd-tools');
  run(['apt-get', 'update']);
  run([
    'apt-get',
    'install',
    '-y',
    '--no-install-recommends',
    'patchelf',
    'systemd',
    'systemd-boot-tools',
    'systemd-repart',
    'udev',
  ]);
  run(['mkdir', '-p', '/export/bin', '/export$runtime']);
  run(['cp', '-a', '/usr/lib/x86_64-linux-gnu/.', '/export$runtime/']);
  run([
    'cp',
    '-L',
    '/lib64/ld-linux-x86-64.so.2',
    '/export$runtime/ld-linux-x86-64.so.2',
  ]);
  for (final tool in systemdTools) {
    run(['cp', '/usr/bin/$tool', '/export/bin/$tool']);
    run([
      'patchelf',
      '--set-interpreter',
      '$runtime/ld-linux-x86-64.so.2',
      '--force-rpath',
      '--set-rpath',
      '$runtime:$runtime/systemd',
      '/export/bin/$tool',
    ]);
  }

  from('docker.io/library/alpine:edge');
  run(['apk', 'add', '--no-cache', ...alpinePackages]);
  // mkosi's tool sandbox searches /usr/bin and /usr/sbin on the host.
  run(['cp', '/sbin/mkfs.btrfs', '/sbin/mkfs.fat', '/usr/sbin/']);
  copy('sdk', '/usr/lib/dart', '/opt/dart');
  copy('systemd-tools', '/export$runtime', runtime);
  copy('systemd-tools', '/export/bin/', '/usr/bin/');
  return output.toString();
}

void main() => stdout.write(builderDockerfile());
