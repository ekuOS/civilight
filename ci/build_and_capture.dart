import 'dart:async';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/log.dart';
import '../lib/portage_cache.dart';
import '../lib/workspace.dart' show publishImage;
import 'builder_image.dart' show builderDockerfile;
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

/// The image build failed; its last output is kept for the job log.
class BuildLogFailure extends BuildFailure {
  BuildLogFailure(this.exitCode, this.errors, this.tail)
    : super('The image build exited with status $exitCode.');

  final int exitCode;
  final List<String> errors;
  final List<String> tail;
}

/// Run the image build with its full output in build.log.gz. The job log
/// shows the build steps, packages being merged, and a heartbeat; on failure
/// the caller prints the last lines.
Future<void> buildWithLog(
  String dart,
  List<String> args,
  String artifacts,
) async {
  final log_ = File('$artifacts/build.log');
  final sink = log_.openWrite();
  final tail = <String>[];
  final errors = <String>[];
  final compilerError = RegExp(
    r'\b(?:fatal )?error:|^FAILED:|\bError 139\b|\bKilled\b',
  );
  // Lines from lib/log.dart: step headings, durations, and errors.
  final progress = RegExp(
    r'^\s*(?:==> |done in |failed after |ERROR: |while: )',
  );
  final elapsed = Stopwatch()..start();
  var latestPackage = '';
  final heartbeat = Timer.periodic(const Duration(minutes: 1), (_) {
    log.info(
      '... still building after ${formatDuration(elapsed.elapsed)}'
      '${latestPackage.isEmpty ? '' : ': $latestPackage'}',
    );
  });
  try {
    await run(
      dart,
      args,
      onOutput: (line) {
        sink.writeln(line);
        if (tail.length == 60) tail.removeAt(0);
        tail.add(line);
        if (compilerError.hasMatch(line)) {
          if (errors.length == 20) errors.removeAt(0);
          errors.add(line);
        }
        // Indent the build's own steps under "Build the image".
        if (progress.hasMatch(line)) {
          stdout.writeln('    $line');
        } else if (line.startsWith('>>> Emerging ')) {
          latestPackage = line.substring(4);
          stdout.writeln('        $latestPackage');
        }
      },
    );
  } on CommandFailure catch (failure) {
    throw BuildLogFailure(failure.exitCode, errors, tail);
  } finally {
    heartbeat.cancel();
    await sink.close();
    await run('gzip', ['-f', '--', log_.path]);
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
  final name = flavor ?? 'minimal';
  log.info('Building the $name image with $jobs compile job(s).');
  final timings = <(String, Duration)>[];
  Future<void> timed(
    String title,
    Future<void> Function() action, {
    bool collapsed = false,
  }) async {
    final timer = Stopwatch()..start();
    try {
      await log.step(title, action, section: true, collapsed: collapsed);
    } finally {
      timings.add((title, timer.elapsed));
    }
  }

  try {
    final keyring = '$work/gentoo-release.gpg';
    await timed(
      'Fetch the Gentoo release key',
      () => fetchReleaseKey(work, keyring),
    );
    final image = File('$work/civilight.raw');
    final buildArgs = [
      'run',
      '$source/build.dart',
      if (flavor != null) ...['--src', flavor, '--root-size-gib', '16'],
      '--gentoo-keyring',
      keyring,
      '--jobs',
      '$jobs',
      if (portageCache != null) ...['--portage-cache', portageCache],
      '--output',
      image.path,
    ];
    try {
      // The package list is long; failures are printed after the section.
      await timed('Build the image', collapsed: true, () async {
        if (imageArtifact != null) {
          await buildWithLog(dart, buildArgs, artifacts);
        } else {
          await run(dart, buildArgs);
        }
      });
    } on BuildLogFailure catch (failure) {
      if (failure.errors.isNotEmpty) {
        log.info('Compiler errors in the build log:');
        for (final line in failure.errors) {
          log.info('  | $line');
        }
      }
      log.info('Last lines of the build log (full log in build.log.gz):');
      for (final line in failure.tail) {
        log.info('  | $line');
      }
      rethrow;
    }
    await timed(
      'Boot the image and verify it',
      () => captureLogin(
        image,
        File('/usr/share/ovmf/OVMF.fd'),
        Directory(artifacts),
        loginScreen: loginScreen,
        captureSetup: true,
        checkDocker: flavor != null,
      ),
    );
    if (imageArtifact != null) {
      await timed(
        'Stage the image artifact',
        () => publishImage(image, imageArtifact),
      );
    }
  } finally {
    log.info('');
    log.info('Summary for the $name image:');
    for (final (title, duration) in timings) {
      log.info(
        '  ${title.padRight(32)} ${formatDuration(duration).padLeft(8)}',
      );
    }
  }
}

/// Export the pinned Gentoo release signing key into [keyring].
Future<void> fetchReleaseKey(String work, String keyring) async {
  final gnupg = await Directory('$work/gnupg').create();
  await run('chmod', ['0700', gnupg.path]);
  final gpg = ['--batch', '--homedir', gnupg.path];
  final publicKey = '$work/gentoo.asc';
  await download(
    'https://keys.gentoo.org/pks/lookup?op=get&search=0x$weeklyKey',
    publicKey,
  );
  await run('gpg', [...gpg, '--import', publicKey]);
  await run('gpg', [...gpg, '--output', keyring, '--export', weeklyKey]);
  if (!await File(keyring).exists() || await File(keyring).length() == 0) {
    throw const BuildFailure('The pinned Gentoo release key was not found.');
  }
}

Future<void> inDocker(String? flavor) async {
  final jobs = buildJobs();
  final repo = repository;
  final artifacts = await artifactDirectory(flavor);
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
    final recipe = await Directory.systemTemp.createTemp('civilight-builder-');
    final String builder;
    try {
      final iid = '${recipe.path}/image-id';
      await run('docker', [
        'build',
        '--network=host',
        '--iidfile',
        iid,
        '-',
      ], input: builderDockerfile());
      builder = (await File(iid).readAsString()).trim();
    } finally {
      await recipe.delete(recursive: true);
    }
    await run('docker', [
      'run',
      '--rm',
      '--privileged',
      '--network=host',
      '--env',
      '$jobsVariable=$jobs',
      '--env',
      'CIVILIGHT_GITLAB_API_URL',
      '--mount',
      'type=bind,src=${repo.path},dst=/src,readonly',
      '--mount',
      'type=bind,src=$work,dst=/work',
      '--mount',
      'type=bind,src=${artifacts.path},dst=/artifacts',
      '--workdir',
      '/work',
      builder,
      '/opt/dart/bin/dart',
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
      '(run the Ubuntu build container in privileged mode). $error',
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

Future<void> main(List<String> args) => runScript(() async {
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
});
