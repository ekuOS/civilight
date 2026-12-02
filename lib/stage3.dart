import 'dart:io';

import 'commands.dart';

const autobuilds = 'https://distfiles.gentoo.org/releases/amd64/autobuilds';
const stageFlavor = 'stage3-amd64-llvm-systemd';
const gentooProfile = 'default/linux/amd64/23.0/llvm/systemd';

/// Return a verified stage3 archive: [local] if given, otherwise the latest
/// one listed in Gentoo's signed download index.
Future<File> stageArchive(Directory work, String keyring, String? local) async {
  final archive = File(local ?? '${work.path}/stage3.tar.xz');
  final signature = '${archive.path}.asc';
  if (local == null) {
    final path = await _latestStage3(work, keyring);
    await download('$autobuilds/$path', archive.path);
    await download('$autobuilds/$path.asc', signature);
  }
  await run('gpgv', ['--keyring', keyring, signature, archive.path]);
  return archive;
}

Future<String> _latestStage3(Directory work, String keyring) async {
  final index = '${work.path}/latest.txt';
  final verified = '${work.path}/latest.verified';
  await download('$autobuilds/latest-$stageFlavor.txt', index);
  final gnupg = await Directory('${work.path}/stage3-gnupg').create();
  await run('chmod', ['0700', gnupg.path]);
  final status = await capture('gpg', [
    '--batch',
    '--no-options',
    '--homedir',
    gnupg.path,
    '--no-default-keyring',
    '--keyring',
    keyring,
    '--trust-model',
    'always',
    '--status-fd',
    '1',
    '--output',
    verified,
    '--decrypt',
    index,
  ], label: 'gpg --decrypt ${index.split('/').last}');
  if (!status
      .split('\n')
      .any((line) => line.startsWith('[GNUPG:] VALIDSIG '))) {
    throw const BuildFailure(
      'The Gentoo download index has no valid signature.',
    );
  }
  final path = RegExp(
    '^([0-9]{8}T[0-9]{6}Z/$stageFlavor-[0-9]{8}T[0-9]{6}Z[.]tar[.]xz) [0-9]+\$',
    multiLine: true,
  ).firstMatch(await File(verified).readAsString())?[1];
  if (path == null) {
    throw const BuildFailure('No matching Gentoo stage3 in the signed index.');
  }
  return path;
}
