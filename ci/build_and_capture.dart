import 'dart:async';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/gentoo.dart' show download;
import '../lib/portage_cache.dart';
import '../lib/workspace.dart' show publishImage;
import 'capture_login.dart';

const weeklyKey = '13EBBDBEDE7A12775DFDB1BABB572E0E2D182910';
const jobsVariable = 'CIVILIGHT_BUILD_JOBS';

int buildJobs() {
  final value = Platform.environment[jobsVariable];
  if (value == null) return Platform.numberOfProcessors;
  final jobs = int.tryParse(value);
  if (jobs == null || jobs < 1) {
    throw const BuildFailure('$jobsVariable must be a positive integer.');
  }
  return jobs;
}

Directory get repository => File.fromUri(Platform.script).parent.parent;

Future<Directory> artifactDirectory(String? flavor) => Directory(
  '${repository.path}/out/ci/${flavor == null ? 'minimal' : 'flavor-$flavor'}',
).create(recursive: true);

Future<void> buildWithLog(
  String dart,
  List<String> args,
  String artifacts,
) async {
  final log = File('$artifacts/build.log');
  final sink = log.openWrite();
  final tail = <String>[];
  final errors = <String>[];
  final compilerError = RegExp(
    r'\b(?:fatal )?error:|^FAILED:|\bError 139\b|\bKilled\b',
  );
  final elapsed = Stopwatch()..start();
  var latestPackage = '';
  final heartbeat = Timer.periodic(const Duration(minutes: 1), (_) {
    stdout.writeln(
      'Build still running (${elapsed.elapsed.inMinutes} min) $latestPackage',
    );
  });
  try {
    await run(
      dart,
      args,
      onOutput: (line) {
        sink.writeln(line);
        if (tail.length == 40) tail.removeAt(0);
        tail.add(line);
        if (compilerError.hasMatch(line)) {
          if (errors.length == 20) errors.removeAt(0);
          errors.add(line);
        }
        if (line.startsWith('>>> Emerging ') ||
            line.startsWith('>>> Installing (')) {
          latestPackage = line;
          stdout.writeln(line);
        }
      },
    );
  } on BuildFailure {
    if (errors.isNotEmpty) stderr.writeln(errors.join('\n'));
    stderr.writeln(tail.join('\n'));
    rethrow;
  } finally {
    heartbeat.cancel();
    stdout.writeln('Image build elapsed: ${elapsed.elapsed}');
    await sink.close();
    await run('gzip', ['-f', '--', log.path]);
  }
}

Future<void> inside(
  String? flavor, {
  String work = '/work',
  String source = '/src',
  String artifacts = '/artifacts',
  File? imageArtifact,
  String? portageCache,
}) async {
  final dart = Platform.resolvedExecutable;
  final loginScreen = loginScreenFor(flavor);
  final jobs = buildJobs();
  stdout.writeln('Building with $jobs compile job(s).');
  if (imageArtifact == null)
    await run('dnf', [
      '-y',
      'install',
      'binutils',
      'btrfs-progs',
      'curl',
      'dosfstools',
      'edk2-ovmf',
      'glibc-gconv-extra',
      'gnupg2',
      'mkosi',
      'mtools',
      'openssl',
      if (loginScreen == LoginScreen.gdm ||
          loginScreen == LoginScreen.sddm) ...[
        'qemu-system-x86',
        'mesa-dri-drivers',
        'mesa-libEGL',
        'libglvnd-egl',
        'virglrenderer',
      ] else
        'qemu-system-x86-core',
      'systemd',
      'systemd-udev',
      'systemd-ukify',
      'tar',
      'tesseract',
      'tesseract-langpack-eng',
      'util-linux',
      'xz',
    ]);
  final gnupg = await Directory('$work/gnupg').create();
  await run('chmod', ['0700', gnupg.path]);
  final gpg = ['--batch', '--homedir', gnupg.path];
  final publicKey = '$work/gentoo.asc';
  await download(
    'https://keys.gentoo.org/pks/lookup?op=get&search=0x$weeklyKey',
    publicKey,
  );
  await run('gpg', [...gpg, '--import', publicKey]);
  final keyring = '$work/gentoo-release.gpg';
  await run('gpg', [...gpg, '--output', keyring, '--export', weeklyKey]);
  if (!await File(keyring).exists() || await File(keyring).length() == 0) {
    throw const BuildFailure('The pinned Gentoo release key was not found.');
  }

  // Downloadable GitLab images have a known initial login; other smoke tests
  // use a disposable password. Never publish the separate hash file.
  final initialPassword = imageArtifact != null
      ? 'root'
      : await capture('openssl', ['rand', '-base64', '32']);
  final password = '$work/root-password.hash';
  await run('install', ['-m', '0600', '/dev/null', password]);
  final hash = await Process.start('openssl', ['passwd', '-6', '-stdin']);
  final result = hash.stdout.pipe(File(password).openWrite());
  final errors = hash.stderr.transform(systemEncoding.decoder).join();
  hash.stdin.writeln(initialPassword);
  await hash.stdin.close();
  final status = await hash.exitCode;
  await result;
  final diagnostic = await errors;
  if (status != 0)
    throw BuildFailure('Could not hash the CI password: $diagnostic');
  final image = File('$work/civilight.raw');
  final buildArgs = [
    'run',
    '$source/build.dart',
    if (flavor != null) ...['--src', flavor, '--root-size-gib', '16'],
    '--gentoo-keyring',
    keyring,
    '--root-password-file',
    password,
    '--jobs',
    '$jobs',
    if (portageCache != null) ...['--portage-cache', portageCache],
    '--output',
    image.path,
  ];
  if (imageArtifact != null) {
    await buildWithLog(dart, buildArgs, artifacts);
  } else {
    await run(dart, buildArgs);
  }
  stdout.writeln('Starting QEMU login verification.');
  final boot = Stopwatch()..start();
  try {
    await captureLogin(
      image,
      File('/usr/share/edk2/ovmf/OVMF.stateless.fd'),
      Directory(artifacts),
      loginScreen: loginScreen,
    );
  } finally {
    stdout.writeln('QEMU login verification elapsed: ${boot.elapsed}');
  }
  if (imageArtifact != null) {
    final staging = Stopwatch()..start();
    await publishImage(image, imageArtifact);
    stdout.writeln('Image artifact staging elapsed: ${staging.elapsed}');
  }
}

Future<void> inDocker(String? flavor) async {
  final jobs = buildJobs();
  final repo = repository;
  final artifacts = await artifactDirectory(flavor);
  final sdk = File(Platform.resolvedExecutable).parent.parent.path;
  final workspace = Platform.environment['CIVILIGHT_CI_WORKSPACE'];
  final temp = Platform.environment['RUNNER_TEMP'] ?? Directory.systemTemp.path;
  // Hosted runners may have a separate, larger temporary disk mounted on /mnt.
  String? parent;
  for (final path in {if (workspace != null) workspace, '/mnt', temp}) {
    if (!await Directory(path).exists()) continue;
    try {
      await requireSpace(path, 18 * gib);
      parent = path;
      break;
    } on BuildFailure {
      continue;
    }
  }
  if (parent == null) {
    throw const BuildFailure(
      'CI needs an 18 GiB build workspace. Set CIVILIGHT_CI_WORKSPACE '
      'to a directory on a larger disk.',
    );
  }
  final work = await capture('sudo', [
    'mktemp',
    '-d',
    '$parent/civilight-ci.XXXXXXXX',
  ]);
  try {
    // The image builder creates mount and PID namespaces and chroots into
    // Gentoo. The container also supplies mkosi 26 and recent systemd tooling.
    await run('docker', [
      'run',
      '--rm',
      '--privileged',
      '--network=host',
      '--env',
      '$jobsVariable=$jobs',
      '--mount',
      'type=bind,src=${repo.path},dst=/src,readonly',
      '--mount',
      'type=bind,src=$sdk,dst=/dart,readonly',
      '--mount',
      'type=bind,src=$work,dst=/work',
      '--mount',
      'type=bind,src=${artifacts.path},dst=/artifacts',
      '--workdir',
      '/work',
      'docker.io/library/fedora:45',
      '/dart/bin/dart',
      '/src/ci/build_and_capture.dart',
      '--inside',
      if (flavor != null) ...['--src', flavor],
    ]);
  } finally {
    await run('sudo', ['rm', '-rf', '--', work]);
  }
}

Future<void> inGitLabContainer(String? flavor) async {
  try {
    await capture('unshare', ['--mount', '--pid', '--fork', 'true']);
  } on BuildFailure catch (error) {
    throw BuildFailure(
      'The ubuntu Docker runner must allow mount and PID namespaces '
      '(run the Fedora build container in privileged mode). $error',
    );
  }
  final owner = Platform.environment['CIVILIGHT_ARTIFACT_OWNER'];
  if (owner == null || !RegExp(r'^\d+:\d+$').hasMatch(owner)) {
    throw const BuildFailure(
      'CIVILIGHT_ARTIFACT_OWNER must be a UID:GID pair.',
    );
  }
  final workspace = Directory('/var/tmp');
  final portageCache = Directory('/portage-cache');
  await withPortageCache(portageCache, () async {
    await requireSpace(workspace.path, 18 * gib);
    final artifacts = await Directory(
      '/artifacts/${flavor == null ? 'minimal' : 'flavor-$flavor'}',
    ).create();
    await run('chown', [owner, artifacts.path]);
    final work = await workspace.createTemp('civilight-ci.');
    try {
      await inside(
        flavor,
        work: work.path,
        source: repository.path,
        artifacts: artifacts.path,
        imageArtifact: File('${artifacts.path}/civilight.raw'),
        portageCache: portageCache.path,
      );
    } finally {
      await run('chown', ['-R', owner, artifacts.path]);
    }
  });
}

Future<void> main(List<String> args) async {
  try {
    final container = args.isNotEmpty && args.first == '--inside';
    final gitlab = args.isNotEmpty && args.first == '--gitlab';
    final options = container || gitlab ? args.sublist(1) : args;
    if (options.isNotEmpty &&
        (options.length != 2 ||
            options.first != '--src' ||
            !RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(options.last))) {
      throw const BuildFailure(
        'Usage: dart run ci/build_and_capture.dart [--gitlab] [--src NAME]',
      );
    }
    final flavor = options.isEmpty ? null : options.last;
    if (gitlab) {
      await inGitLabContainer(flavor);
    } else if (container) {
      await inside(flavor);
    } else {
      await inDocker(flavor);
    }
  } on Exception catch (error) {
    stderr.writeln('[ERROR] $error');
    exitCode = 1;
  }
}
