import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'commands.dart';

const espType = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
const rootType = '4f68bce3-e8cd-4db1-96e7-fbcaf984b709'; // x86-64 root
const systemdBootBinary = '/usr/lib/systemd/boot/efi/systemd-bootx64.efi';

Future<void> verifyBootImage(File image, String release, Directory work) async {
  final report = jsonDecode(await capture('sfdisk', ['--json', image.path]));
  final table = report['partitiontable'];
  if (table['label'] != 'gpt' || table['sectorsize'] != 512) {
    throw const BuildFailure('Expected a GPT image with 512-byte sectors.');
  }
  final partitions = table['partitions'] as List;
  final esp = partitions.where((p) => p['type'].toLowerCase() == espType);
  final root = partitions.where((p) => p['type'].toLowerCase() == rootType);
  if (esp.length != 1 || root.length != 1) {
    throw const BuildFailure('Expected one EFI and one x86-64 root partition.');
  }
  final sectorSize = table['sectorsize'] as int;
  final rootOffset = (root.single['start'] as int) * sectorSize;
  final rootSize = (root.single['size'] as int) * sectorSize;
  final rootFs = await capture('blkid', [
    '--probe',
    '--offset',
    '$rootOffset',
    '--size',
    '$rootSize',
    '--match-tag',
    'TYPE',
    '--output',
    'value',
    image.path,
  ]);
  if (rootFs != 'ext4') {
    throw BuildFailure('Expected an ext4 root filesystem, found $rootFs.');
  }
  // ext4's s_feature_incompat field contains the encryption feature bit.
  final raw = await image.open();
  try {
    await raw.setPosition(rootOffset + 1024 + 0x60);
    final features = ByteData.sublistView(await raw.read(4));
    if (features.getUint32(0, Endian.little) & 0x10000 == 0) {
      throw const BuildFailure(
        'The ext4 root filesystem lacks fscrypt support.',
      );
    }
  } finally {
    await raw.close();
  }
  final offset = (esp.single['start'] as int) * sectorSize;
  final fat = '${image.path}@@$offset';
  final systemdBoot = await File('${work.path}/root$systemdBootBinary')
      .readAsBytes();
  for (final path in [
    'EFI/BOOT/BOOTX64.EFI',
    'EFI/systemd/systemd-bootx64.efi',
  ]) {
    final loader = '${work.path}/verify-${path.split('/').last}';
    await run('mcopy', ['-i', fat, '::/$path', loader]);
    final bytes = await File(loader).readAsBytes();
    if (systemdBoot.isEmpty ||
        bytes.length != systemdBoot.length ||
        !bytes.indexed.every((entry) => entry.$2 == systemdBoot[entry.$1])) {
      throw BuildFailure('$path does not match the installed systemd-boot.');
    }
  }
  final uki = '${work.path}/verify-uki.efi';
  await run('mcopy', ['-i', fat, '::/EFI/Linux/civilight-$release.efi', uki]);

  final ukify = await File('/usr/lib/systemd/ukify').exists()
      ? '/usr/lib/systemd/ukify'
      : 'ukify';
  final sections = jsonDecode(
    await capture(ukify, ['inspect', uki, '--json=short', '--all']),
  );
  final cmdline =
      (sections['.cmdline']?['text'] as String?)?.trim().split(
        RegExp(r'\s+'),
      ) ??
      const <String>[];
  final roots = cmdline.where((arg) => arg.startsWith('root=')).toList();
  final uuid = (root.single['uuid'] as String).toLowerCase();
  if (roots.length != 1 ||
      roots.single.toLowerCase() != 'root=partuuid=$uuid' ||
      !cmdline.contains('rootfstype=ext4') ||
      sections['.uname']?['text']?.trim() != release ||
      (sections['.linux']?['size'] ?? 0) <= 0 ||
      (sections['.initrd']?['size'] ?? 0) <= 0) {
    throw const BuildFailure(
      'The EFI image does not contain the expected kernel, initramfs, and root PARTUUID.',
    );
  }
}
