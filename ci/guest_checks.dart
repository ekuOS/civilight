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
      // Both need the fscrypt key that systemd-homed keeps in the user
      // keyring; see docs/HOMED.md.
      await console.checkStatus(
        'touch ~/civilight-login && rm ~/civilight-login',
        'login-write',
        'the login session can create files in the encrypted home',
      );
      await console.checkStatus(
        'systemd-run --user --wait --quiet touch ~/civilight-service && '
            'rm ~/civilight-service',
        'service-write',
        'user services can create files in the encrypted home',
      );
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
      // sudo-rs discards pending terminal input when it restores the
      // terminal, so wait for the shell before typing the next command.
      await console.expect(RegExp(r'ciadmin@civilight[^\n]*\$ '), 'the shell');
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
        await _checkBuild(console);
        await _checkPortsAndMounts(console);
        await _checkKeyringAccess(console);
      } on BuildFailure {
        await _printDockerDiagnostics(console);
        rethrow;
      }
    });

/// Build an image with BuildKit from a context in the encrypted home.
Future<void> _checkBuild(SerialConsole console) async {
  console.send(
    r'rm -rf ~/civilight-build && mkdir ~/civilight-build && '
    r'cp /usr/bin/docker-init ~/civilight-build/ && '
    r"printf 'FROM scratch\nCOPY docker-init /docker-init\n"
    r'ENTRYPOINT ["/docker-init", "--version"]\n'
    r"' > ~/civilight-build/Dockerfile",
  );
  await console.checkStatus(
    'docker build -q -t civilight-built ~/civilight-build >/dev/null && '
        r'out=$(docker run --rm civilight-built) && '
        r'echo "$out" | grep -q "^tini version"',
    'build',
    'docker build creates an image that runs',
    timeout: const Duration(minutes: 8),
  );
}

/// Publish a port and bind-mount a directory of the encrypted home.
Future<void> _checkPortsAndMounts(SerialConsole console) async {
  // uutils coreutils is one binary that acts by its name, so copies named
  // sleep and touch plus its libraries make a small offline image.
  await console.checkStatus(
    r'tar -C / -ch usr/bin/sleep usr/bin/touch '
        // ld.so.cache finds libgcc_s.so.1 in the GCC library directory.
        r'etc/ld.so.cache '
        r"$(ldd /usr/bin/sleep | grep -o '/[^ ]*' | sed 's|^/||' | sort -u) "
        '| docker import - civilight-tools >/dev/null',
    'tools',
    'an image with coreutils can be imported',
    timeout: const Duration(minutes: 3),
  );
  // rootlesskit accepts connections on the host side of a published port,
  // so a TCP handshake shows that the port is published.
  await console.checkStatus(
    'docker run -d --name civilight-port -p 127.0.0.1:18080:8080 '
        'civilight-tools /usr/bin/sleep 300 >/dev/null && '
        "timeout 60 bash -c 'until exec 3<>/dev/tcp/127.0.0.1/18080; "
        "do sleep 1; done' 2>/dev/null; "
        r's=$?; docker rm -f civilight-port >/dev/null; (exit $s)',
    'port',
    'a published port accepts connections on the host',
    timeout: const Duration(minutes: 6),
  );
  await console.checkStatus(
    'rm -rf ~/civilight-bind && mkdir ~/civilight-bind && '
        'docker run --rm -v ~/civilight-bind:/data civilight-tools '
        '/usr/bin/touch /data/from-container && '
        'test -e ~/civilight-bind/from-container',
    'bind',
    'a container writes to a bind-mounted directory in the encrypted home',
    timeout: const Duration(minutes: 3),
  );
  // Without the shared keyring, the stock runtime cannot use the key.
  await console.checkStatus(
    '! docker run --rm --runtime=runc -v ~/civilight-bind:/data '
        'civilight-tools /usr/bin/touch /data/isolated',
    'isolated',
    '--runtime=runc keeps containers away from the encrypted home key',
    timeout: const Duration(minutes: 3),
  );
}

/// Containers inherit the user's keyring (NoNewKeyring), but Docker's default
/// seccomp profile blocks the keyctl, add_key, and request_key system calls.
/// Check that boundary, and check with seccomp disabled that the homed key is
/// really reachable, so the first check cannot pass for the wrong reason.
/// See docs/DOCKER.md.
Future<void> _checkKeyringAccess(SerialConsole console) async {
  await console.checkStatus(
    r'k=$(command -v keyctl) && tar -C / -ch "${k#/}" etc/ld.so.cache '
        r'''$(ldd "$k" | grep -o '/[^ ]*' | sed 's|^/||' | sort -u) '''
        '| docker import - civilight-keyctl >/dev/null',
    'keyctl-image',
    'an image with keyctl can be imported',
    timeout: const Duration(minutes: 3),
  );
  await console.checkStatus(
    r'out=$(docker run --rm civilight-keyctl keyctl show @s 2>&1); s=$?; '
        r'[ $s -ne 0 ] && echo "$out" | grep -q "Operation not permitted"',
    'keyctl-denied',
    'seccomp stops containers from using the keyring API',
    timeout: const Duration(minutes: 3),
  );
  await console.checkStatus(
    'docker run --rm --security-opt seccomp=unconfined civilight-keyctl '
        "keyctl show @s | grep -q 'logon: fscrypt:'",
    'keyctl-unconfined',
    'without seccomp, a container can see the homed key',
    timeout: const Duration(minutes: 3),
  );
}

/// Leave the daemon's status and log in serial.log for diagnosis.
Future<void> _printDockerDiagnostics(SerialConsole console) async {
  // Drop dockerd-rootless.sh's shell trace so the error lines remain.
  console.send(
    'systemctl --user --no-pager -l status docker.service; '
    'journalctl --user --no-pager -b -o cat -u docker.service '
    "| grep -v '^+' | tail -n 80; "
    // The earlier sudo check leaves cached credentials on this console.
    'sudo -n journalctl --no-pager -b -o short-monotonic -k '
    "-g 'apparmor=\"DENIED\"|denied|oom|Killed process|segfault' "
    '| tail -n 20; '
    // Show who stopped the daemon if it was killed rather than failing.
    'sudo -n journalctl --no-pager -b -o short-monotonic '
    "-g 'docker|containerd|rootlesskit|oom' -p warning | tail -n 20; "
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
