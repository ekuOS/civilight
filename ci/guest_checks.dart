import 'dart:math';

import '../lib/commands.dart';
import '../lib/log.dart';
import 'serial_console.dart';

/// The account CI creates in the first-boot wizard. QEMU's temporary disk
/// overlay discards it after the check.
const testUser = 'ciadmin';

/// A random password typed with QMP into the wizard's default US layout.
String testPassword() {
  const keys = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final random = Random.secure();
  return List.generate(24, (_) => keys[random.nextInt(keys.length)]).join();
}

/// Sign in as the first-boot administrator and check sudo and the locked
/// root account.
Future<void> verifyAdministrator(SerialConsole console, String password) =>
    log.step('Check the administrator account', () async {
      await console.expect(RegExp(r'civilight login:'), 'the login prompt');
      console.send(testUser);
      await console.expect(RegExp(r'Password:'), 'the login password prompt');
      console.send(password);
      await console.expect(
        RegExp(r'ciadmin@civilight[^\n]*\$ '),
        'the administrator shell',
      );
      log.info('ok  $testUser signed in on the serial console');
      await console.check(
        'id -Gn',
        RegExp(r'^ciadmin(?: [^\n]*)? wheel(?: [^\n]*)?$', multiLine: true),
        '$testUser is a member of wheel',
      );
      console.send('sudo -k');
      await console.check(
        'sudo -n /usr/bin/id -u',
        RegExp(
          r'(?:interactive authentication|a password) is required',
          caseSensitive: false,
        ),
        'sudo refuses to run without a password',
      );
      console.send(
        'sudo -p "Civilight sudo password: " /usr/bin/passwd --status root',
      );
      await console.expect(
        RegExp(
          r'^(?:\[sudo: Civilight sudo password: \] Password:|Civilight sudo password:)',
          multiLine: true,
        ),
        'the sudo password prompt',
      );
      console.send(password);
      await console.expect(
        RegExp(r'^root L(?: |$)', multiLine: true),
        'sudo authenticating the administrator and reporting root locked',
      );
      log.info('ok  sudo accepts the password and root is locked');
    });

/// Check that the root daemons are masked and that the signed-in user's
/// rootless Docker daemon runs containers. See docs/DOCKER.md.
Future<void> verifyRootlessDocker(SerialConsole console) =>
    log.step('Check rootless Docker', () async {
      await console.check(
        r'echo masks=$(systemctl is-enabled docker.service docker.socket '
            r"containerd.service | tr '\n' ' ')",
        RegExp(r'^masks=masked masked masked', multiLine: true),
        'the root Docker and containerd units are masked',
      );
      await console.check(
        r"echo root-daemons=$(pgrep -c -u root -x 'dockerd|containerd')",
        RegExp(r'^root-daemons=0$', multiLine: true),
        'no Docker or containerd process runs as root',
      );
      try {
        await console.checkStatus(
          "timeout 600 sh -c 'until docker info >/dev/null 2>&1; "
              "do sleep 3; done'",
          'docker-ready',
          'the rootless Docker daemon started',
          timeout: const Duration(minutes: 11),
        );
        final info = await console.check(
          "docker info --format 'driver={{.Driver}} "
              "security={{join .SecurityOptions \",\"}}'",
          RegExp(r'^driver=\S+ security=\S*rootless\S*$', multiLine: true),
          'docker info reports rootless mode',
        );
        log.info('    $info');
        // The image stays offline, so build a test image from the static
        // docker-init (tini) binary instead of pulling one.
        await console.checkStatus(
          'tar -C /usr/bin -ch docker-init | '
              'docker import - civilight-check >/dev/null',
          'import',
          'an image can be imported',
          timeout: const Duration(minutes: 3),
        );
        await console.checkStatus(
          r'out=$(docker run --rm civilight-check /docker-init --version) '
              r'&& echo "$out" | grep -q "^tini version"',
          'run',
          'a container runs on the default bridge network',
          timeout: const Duration(minutes: 5),
        );
      } on BuildFailure {
        await _printDockerDiagnostics(console);
        rethrow;
      }
    });

/// Leave the daemon's status and log in serial.log for diagnosis.
Future<void> _printDockerDiagnostics(SerialConsole console) async {
  // Drop dockerd-rootless.sh's shell trace so the error lines remain.
  console.send(
    'systemctl --user --no-pager -l status docker.service; '
    'journalctl --user --no-pager -b -o cat -u docker.service '
    "| grep -v '^+' | tail -n 80; "
    // The earlier sudo check leaves cached credentials on this console.
    'sudo -n journalctl --no-pager -b -o short-monotonic -k '
    "-g 'apparmor|audit|denied' | tail -n 20; "
    'echo diagnostics-done',
  );
  try {
    await console.expect(
      RegExp(r'^diagnostics-done$', multiLine: true),
      'Docker diagnostics',
    );
  } on BuildFailure {
    // Report the original failure.
  }
}
