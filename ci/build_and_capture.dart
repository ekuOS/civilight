import 'dart:async';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/flavor.dart' show defaultFlavor;
import '../lib/log.dart';
import '../lib/portage_cache.dart';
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

Future<Directory> artifactDirectory(String flavor) =>
    Directory('${repository.path}/out/ci/$flavor').create(recursive: true);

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
  String flavor, {
  String? portageCache,
  bool uploadImage = false,
}) async {
  const work = '/work';
  const source = '/src';
  const artifacts = '/artifacts';
  final dart = Platform.resolvedExecutable;
  final loginScreen = loginScreenFor(flavor);
  final jobs = buildJobs();
  log.info('Building the $flavor image with $jobs compile job(s).');
  final timings = <(String, Duration)>[];
  Future<void> timed(String title, Future<void> Function() action) async {
    final timer = Stopwatch()..start();
    try {
      await log.step(title, action, section: true);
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
      ...['--src', flavor],
      '--gentoo-keyring',
      keyring,
      '--jobs',
      '$jobs',
      '--temp-dir',
      work,
      if (portageCache != null) ...['--portage-cache', portageCache],
      '--output',
      image.path,
    ];
    try {
      await timed(
        'Build the image',
        () => buildWithLog(dart, buildArgs, artifacts),
      );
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
        checkDocker: true,
      ),
    );
    if (uploadImage) {
      await timed(
        'Compress the verified image',
        () => run('zstd', [
          '-T2',
          '-3',
          '--force',
          '-o',
          '$artifacts/civilight.raw.zst',
          '--',
          image.path,
        ]),
      );
    }
  } finally {
    log.info('');
    log.info('Summary for the $flavor image:');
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

Future<void> inDocker(String flavor) async {
  final jobs = buildJobs();
  final repo = repository;
  final artifacts = await artifactDirectory(flavor);
  final owner = '${await capture('id', ['-u'])}:${await capture('id', ['-g'])}';
  final cachePath = Platform.environment['CIVILIGHT_CI_PORTAGE_CACHE'];
  final cache = cachePath == null ? null : Directory(cachePath).absolute;
  await cache?.create(recursive: true);
  final workspace = Platform.environment['CIVILIGHT_CI_WORKSPACE'];
  final temp = Platform.environment['RUNNER_TEMP'] ?? '/var/tmp';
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
    final recipe = await Directory(temp).createTemp('civilight-builder-');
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
      'CIVILIGHT_CI_UPLOAD_IMAGE',
      '--env',
      'GITHUB_ACTIONS',
      if (cache != null) ...[
        '--mount',
        'type=bind,src=${cache.path},dst=/portage-cache',
      ],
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
      '--src',
      flavor,
    ]);
  } finally {
    try {
      await run('sudo', [
        'chown',
        '-R',
        owner,
        '--',
        artifacts.path,
        if (cache != null && await Directory('${cache.path}/binpkgs').exists())
          '${cache.path}/binpkgs',
        if (cache != null &&
            await Directory('${cache.path}/distfiles').exists())
          '${cache.path}/distfiles',
      ]);
    } finally {
      await run('sudo', ['rm', '-rf', '--', work]);
    }
  }
}

Future<void> inContainer(String flavor) async {
  final portageCache = Directory('/portage-cache');
  final hasCache = await portageCache.exists();
  Future<void> build() => inside(
    flavor,
    portageCache: hasCache ? portageCache.path : null,
    uploadImage: Platform.environment['CIVILIGHT_CI_UPLOAD_IMAGE'] == 'true',
  );
  if (hasCache) {
    await withPortageCache(portageCache, build, binpkgBudget: 2 * gib);
  } else {
    await build();
  }
}

Future<void> main(List<String> args) => runScript(() async {
  final container = args.isNotEmpty && args.first == '--inside';
  final options = container ? args.sublist(1) : args;
  if (options.isNotEmpty &&
      (options.length != 2 ||
          options.first != '--src' ||
          !RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(options.last))) {
    throw const BuildFailure(
      'Usage: dart run ci/build_and_capture.dart [--src NAME]',
    );
  }
  final flavor = options.isEmpty ? defaultFlavor : options.last;
  if (container) {
    await inContainer(flavor);
  } else {
    await inDocker(flavor);
  }
});
