import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../lib/commands.dart';

/// Count distinct colours in a binary PPM screenshot. The Linux text console
/// uses a tiny fixed palette, while a graphical greeter has antialiased text
/// and background shading. This is independent of OCR accuracy and locale.
Future<int> distinctColors(File ppm) async {
  final bytes = await ppm.readAsBytes();
  var offset = 0;
  String token() {
    while (offset < bytes.length &&
        const [32, 9, 10, 13].contains(bytes[offset])) {
      offset++;
    }
    if (bytes[offset] == 35) {
      while (offset < bytes.length && bytes[offset] != 10) {
        offset++;
      }
      return token();
    }
    final start = offset;
    while (offset < bytes.length &&
        !const [32, 9, 10, 13].contains(bytes[offset])) {
      offset++;
    }
    return ascii.decode(bytes.sublist(start, offset));
  }

  if (token() != 'P6') throw const BuildFailure('Unexpected PPM header.');
  final width = int.parse(token());
  final height = int.parse(token());
  if (int.parse(token()) != 255) {
    throw const BuildFailure('Unexpected PPM depth.');
  }
  // The raster starts immediately after the single header separator.
  if (offset >= bytes.length ||
      !const [32, 9, 10, 13].contains(bytes[offset])) {
    throw const BuildFailure('Missing PPM raster separator.');
  }
  offset++;
  final pixels = width * height;
  if (bytes.length - offset < pixels * 3) {
    throw const BuildFailure('Truncated PPM screenshot.');
  }
  final colors = <int>{};
  final step = pixels > 100000 ? pixels ~/ 100000 : 1;
  for (var pixel = 0; pixel < pixels; pixel += step) {
    final at = offset + pixel * 3;
    colors.add((bytes[at] << 16) | (bytes[at + 1] << 8) | bytes[at + 2]);
    if (colors.length > 4000) break;
  }
  return colors.length;
}

class Qmp {
  Qmp(this.socket)
    : messages = StreamIterator(
        socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );

  final Socket socket;
  final StreamIterator<String> messages;

  Future<Map<String, dynamic>> read() async {
    if (!await messages.moveNext().timeout(const Duration(seconds: 10))) {
      throw const BuildFailure('QEMU closed its monitor.');
    }
    return jsonDecode(messages.current) as Map<String, dynamic>;
  }

  Future<void> command(String name, [Map<String, Object>? arguments]) async {
    socket.writeln(
      jsonEncode({
        'execute': name,
        if (arguments != null) 'arguments': arguments,
      }),
    );
    while (true) {
      final reply = await read();
      if (reply.containsKey('event')) continue;
      if (reply.containsKey('return')) return;
      throw BuildFailure('QEMU $name failed: $reply');
    }
  }

  Future<void> close() async {
    socket.destroy();
    await messages.cancel();
  }

  Future<void> typeLine(String text) async {
    for (final key in [...text.split(''), 'ret']) {
      await command('send-key', {
        'keys': [
          {'type': 'qcode', 'data': key},
        ],
        'hold-time': 40,
      });
      await Future<void>.delayed(const Duration(milliseconds: 70));
    }
  }
}

enum LoginScreen { console, gdm, sddm, tuigreet }

enum SetupPrompt { username, password, repeatPassword, done }

const testUser = 'ciadmin';

String testPassword() {
  // QMP types these keys directly into the wizard's default US layout.
  const keys = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final random = Random.secure();
  return List.generate(24, (_) => keys[random.nextInt(keys.length)]).join();
}

Future<void> verifyAdministrator(
  String socketPath,
  File transcript,
  String password, {
  bool checkDocker = false,
}) async {
  final console = await Socket.connect(
    InternetAddress(socketPath, type: InternetAddressType.unix),
    0,
  );
  // QEMU logs guest output separately. Keep draining the live connection so
  // it can accept input without blocking guest output.
  final output = console.listen((_) {});
  var consumed = 0;
  Future<String> expect(
    RegExp pattern,
    String description, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < timeout) {
      if (await transcript.exists()) {
        final text = utf8
            .decode(await transcript.readAsBytes(), allowMalformed: true)
            .replaceAll('\r', '')
            .replaceAll(
              RegExp(
                r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))',
              ),
              '',
            );
        final match = pattern.allMatches(text, consumed).firstOrNull;
        if (match != null) {
          consumed = match.end;
          return match[0]!;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw BuildFailure('Serial login check did not see $description.');
  }

  try {
    await expect(RegExp(r'civilight login:'), 'the login prompt');
    console.write('$testUser\n');
    await expect(RegExp(r'Password:'), 'the login password prompt');
    console.write('$password\n');
    await expect(
      RegExp(r'ciadmin@civilight[^\n]*\$ '),
      'the administrator shell',
    );
    console.write('id -Gn\n');
    await expect(
      RegExp(r'^ciadmin(?: [^\n]*)? wheel(?: [^\n]*)?$', multiLine: true),
      'the wheel supplementary group',
    );
    console.write('sudo -k\n');
    console.write('sudo -n /usr/bin/id -u\n');
    await expect(
      RegExp(
        r'(?:interactive authentication|a password) is required',
        caseSensitive: false,
      ),
      'sudo rejecting passwordless execution',
    );
    console.write(
      'sudo -p "Civilight sudo password: " /usr/bin/passwd --status root\n',
    );
    await expect(
      RegExp(
        r'^(?:\[sudo: Civilight sudo password: \] Password:|Civilight sudo password:)',
        multiLine: true,
      ),
      'the sudo password prompt',
    );
    console.write('$password\n');
    await expect(
      RegExp(r'^root L(?: |$)', multiLine: true),
      'sudo authenticating the administrator and reporting root locked',
    );
    stdout.writeln(
      'Verified administrator login, password-authenticated sudo, and locked root.',
    );
    if (checkDocker) await verifyRootlessDocker(console, expect);
  } finally {
    console.destroy();
    await output.cancel();
  }
}

typedef Expect = Future<String> Function(
  RegExp pattern,
  String description, {
  Duration timeout,
});

/// Check that the root daemons are masked and that the logged-in user's
/// rootless Docker daemon runs a container on its default bridge network.
Future<void> verifyRootlessDocker(Socket console, Expect expect) async {
  console.write(
    r'echo masks=$(systemctl is-enabled docker.service docker.socket '
    r"containerd.service | tr '\n' ' ')"
    '\n',
  );
  await expect(
    RegExp(r'^masks=masked masked masked', multiLine: true),
    'masked root Docker and containerd units',
  );
  console.write(
    r"echo root-daemons=$(pgrep -c -u root -x 'dockerd|containerd')"
    '\n',
  );
  await expect(
    RegExp(r'^root-daemons=0$', multiLine: true),
    'no Docker or containerd process running as root',
  );
  console.write(
    r"timeout 600 sh -c 'until docker info >/dev/null 2>&1; do sleep 3; done'; "
    r'echo docker-ready=$?'
    '\n',
  );
  try {
    await expect(
      RegExp(r'^docker-ready=0$', multiLine: true),
      'the rootless Docker daemon',
      timeout: const Duration(minutes: 11),
    );
    console.write(
      "docker info --format 'driver={{.Driver}} "
      "security={{join .SecurityOptions \",\"}}'\n",
    );
    final info = await expect(
      RegExp(r'^driver=\S+ security=\S*rootless\S*$', multiLine: true),
      'Docker reporting rootless mode',
    );
    stdout.writeln('Rootless Docker: $info');
    console.write(
      'tar -C /usr/bin -ch docker-init | docker import - civilight-check '
      '>/dev/null && docker run --rm civilight-check /docker-init --version; '
      r'echo run=$?'
      '\n',
    );
    await expect(
      RegExp(r'^tini version', multiLine: true),
      'a container started by rootless Docker',
      timeout: const Duration(minutes: 5),
    );
    await expect(
      RegExp(r'^run=0$', multiLine: true),
      'the container exiting successfully',
    );
  } on BuildFailure {
    // Leave the daemon's status and log in serial.log for diagnosis.
    // Drop dockerd-rootless.sh's shell trace so the error lines remain.
    console.write(
      'systemctl --user --no-pager -l status docker.service; '
      'journalctl --user --no-pager -b -o cat -u docker.service '
      "| grep -v '^+' | tail -n 80; "
      // The earlier sudo check leaves cached credentials on this console.
      'sudo -n journalctl --no-pager -b -o short-monotonic -k '
      "-g 'apparmor|audit|denied' | tail -n 20; "
      'echo diagnostics-done\n',
    );
    try {
      await expect(
        RegExp(r'^diagnostics-done$', multiLine: true),
        'Docker diagnostics',
      );
    } on BuildFailure {
      // Report the original failure.
    }
    rethrow;
  }
  stdout.writeln(
    'Verified masked root daemons and a container run by rootless Docker.',
  );
}

/// Wayland greeters need a GL-capable virtio device. Probe a headless EGL
/// context so a host without GL falls back to the software frame buffer.
Future<bool> qemuGlAvailable() async {
  final process = await Process.start('qemu-system-x86_64', [
    '-nodefaults',
    '-machine',
    'q35,accel=tcg',
    '-display',
    'egl-headless,gl=on',
    '-device',
    'virtio-vga-gl',
    '-S',
    '-monitor',
    'none',
    '-serial',
    'none',
  ]);
  final exited = await Future.any([
    process.exitCode.then((_) => true),
    Future<bool>.delayed(const Duration(seconds: 4), () => false),
  ]);
  process.kill();
  await process.exitCode;
  return !exited;
}

/// Each desktop flavor is verified through its own display manager.
LoginScreen loginScreenFor(String? flavor) => switch (flavor) {
  null => LoginScreen.console,
  'gnome' => LoginScreen.gdm,
  'plasma' => LoginScreen.sddm,
  'sway' => LoginScreen.tuigreet,
  'mango' => LoginScreen.tuigreet,
  _ => throw BuildFailure('Add a login screen check for flavor $flavor.'),
};

Future<void> captureLogin(
  File image,
  File firmware,
  Directory artifacts, {
  LoginScreen loginScreen = LoginScreen.console,
  bool captureSetup = false,
  bool checkDocker = false,
}) async {
  await artifacts.create(recursive: true);
  final graphical =
      loginScreen == LoginScreen.gdm || loginScreen == LoginScreen.sddm;
  final gl = graphical && await qemuGlAvailable();
  if (graphical) {
    stdout.writeln(
      gl
          ? 'Using virtio-gpu with OpenGL for the Wayland greeter.'
          : 'Host OpenGL is unavailable; using the guest software renderer.',
    );
  }
  final scratch = await Directory.systemTemp.createTemp('civilight-qemu-');
  try {
    final monitor = '${scratch.path}/qmp';
    final serialSocket = '${scratch.path}/serial';
    final serial = File('${artifacts.path}/serial.log');
    final password = captureSetup ? testPassword() : null;
    final kernelArguments = captureSetup
        ? 'systemd.wants=serial-getty@ttyS0.service'
        : 'systemd.firstboot=no systemd.mask=systemd-homed-firstboot.service';
    final screen = File('${scratch.path}/screen.png');
    final ppm = File('${scratch.path}/screen.ppm');
    final qemu = await Process.start('qemu-system-x86_64', [
      if (Platform.environment['QEMU_FIRMWARE_DIR'] case final String path) ...[
        '-L',
        path,
      ],
      '-machine',
      'q35,accel=tcg',
      '-cpu',
      'max',
      '-smp',
      '2',
      '-m',
      '4096',
      '-bios',
      firmware.absolute.path,
      if (gl) ...[
        '-display',
        'egl-headless,gl=on',
        '-vga',
        'none',
        '-device',
        'virtio-vga-gl',
      ] else ...[
        '-display',
        'none',
        '-vga',
        graphical ? 'virtio' : 'std',
      ],
      '-nic',
      'none',
      '-smbios',
      'type=11,value=io.systemd.stub.kernel-cmdline-extra=$kernelArguments',
      '-monitor',
      'none',
      if (captureSetup) ...[
        '-chardev',
        'socket,id=ci-serial,path=$serialSocket,server=on,wait=off,'
            'logfile=${serial.absolute.path.replaceAll(',', ',,')}',
      ],
      '-serial',
      captureSetup ? 'chardev:ci-serial' : 'file:${serial.absolute.path}',
      '-qmp',
      'unix:$monitor,server=on,wait=off',
      '-drive',
      'file=${image.absolute.path.replaceAll(',', ',,')},format=raw,if=none,id=os,snapshot=on',
      '-device',
      'nvme,drive=os,serial=civilight',
      '-no-reboot',
    ], mode: ProcessStartMode.inheritStdio);
    int? stopped;
    unawaited(qemu.exitCode.then((code) => stopped = code));
    Qmp? qmp;
    var setup = captureSetup ? SetupPrompt.username : SetupPrompt.done;
    try {
      const greeterDelay = Duration(seconds: 20);
      Stopwatch? sinceGreeter;
      final deadline = DateTime.now().add(
        Duration(minutes: graphical ? 15 : 8),
      );
      while (DateTime.now().isBefore(deadline)) {
        if (stopped != null) throw BuildFailure('QEMU exited ($stopped).');
        if (qmp != null ||
            await FileSystemEntity.type(monitor) !=
                FileSystemEntityType.notFound) {
          if (qmp == null) {
            qmp = Qmp(
              await Socket.connect(
                InternetAddress(monitor, type: InternetAddressType.unix),
                0,
              ),
            );
            if (!(await qmp.read()).containsKey('QMP')) {
              throw const BuildFailure('Invalid QEMU monitor greeting.');
            }
            await qmp.command('qmp_capabilities');
          }
          await qmp.command('screendump', {
            'filename': screen.path,
            'format': 'png',
          });
          await qmp.command('screendump', {
            'filename': ppm.path,
            'format': 'ppm',
          });
          final colors = await distinctColors(ppm);
          stdout.writeln('Guest screen has $colors distinct colours.');
          final text = await capture('tesseract', [
            screen.path,
            'stdout',
            '--psm',
            '11',
          ]);
          await File('${artifacts.path}/screen.txt').writeAsString(text);
          if (setup != SetupPrompt.done) {
            final prompt = switch (setup) {
              SetupPrompt.username => r'\buser\s*name\s+to\s+create\b',
              SetupPrompt.password => r'\bnew\s+password\s+for\s+user\b',
              SetupPrompt.repeatPassword => r'\brepeat\b',
              SetupPrompt.done => throw StateError('Setup already finished'),
            };
            if (RegExp(prompt, caseSensitive: false).hasMatch(text)) {
              if (setup == SetupPrompt.username) {
                final screenshot = await screen.copy(
                  '${artifacts.path}/setup.png',
                );
                stdout.writeln('Captured first-boot setup: ${screenshot.path}');
              }
              await qmp.typeLine(
                setup == SetupPrompt.username ? testUser : password!,
              );
              setup = SetupPrompt.values[setup.index + 1];
            }
          } else {
            final prompt = RegExp(
              r'\bcivilight\s+login\b',
              caseSensitive: false,
            );
            // Require greeter labels so firmware and boot screens cannot pass
            // merely because they use a graphical palette.
            final ready = switch (loginScreen) {
              LoginScreen.console => prompt.hasMatch(text),
              LoginScreen.gdm =>
                !prompt.hasMatch(text) &&
                    colors > 32 &&
                    RegExp(
                      r'\b(?:username|not\s+listed|password)\b',
                      caseSensitive: false,
                    ).hasMatch(text),
              LoginScreen.sddm =>
                !prompt.hasMatch(text) &&
                    colors > 32 &&
                    RegExp(
                      r'\b(?:desktop\s+session|plasma\s*\(wayland\)|virtual\s+keyboard|password)\b',
                      caseSensitive: false,
                    ).hasMatch(text),
              LoginScreen.tuigreet =>
                !prompt.hasMatch(text) &&
                    RegExp(r'civilight', caseSensitive: false).hasMatch(text) &&
                    RegExp(
                      r'(?:username|authenticate)',
                      caseSensitive: false,
                    ).hasMatch(text),
            };
            if (!ready) {
              sinceGreeter = null;
            } else if (graphical && sinceGreeter == null) {
              sinceGreeter = Stopwatch()..start();
              stdout.writeln(
                '${loginScreen.name} detected; waiting ${greeterDelay.inSeconds}s '
                'before capture.',
              );
            }
            if (ready &&
                (!graphical || sinceGreeter!.elapsed >= greeterDelay)) {
              final screenshot = await screen.copy(
                '${artifacts.path}/${graphical ? 'gui' : 'login'}.png',
              );
              stdout.writeln(
                'Captured the guest login screen: ${screenshot.path}',
              );
              if (password != null) {
                await verifyAdministrator(
                  serialSocket,
                  serial,
                  password,
                  checkDocker: checkDocker,
                );
              }
              return;
            }
          }
        }
        await Future<void>.delayed(
          Duration(seconds: loginScreen == LoginScreen.console ? 2 : 5),
        );
      }
      if (await screen.exists()) {
        await screen.copy('${artifacts.path}/last-screen.png');
      }
      if (await serial.exists()) {
        final boot = utf8.decode(
          await serial.readAsBytes(),
          allowMalformed: true,
        );
        final lines = const LineSplitter().convert(boot);
        stdout.writeln('--- last serial output ---');
        stdout.writeln(
          lines.skip(lines.length > 40 ? lines.length - 40 : 0).join('\n'),
        );
      }
      final expected = setup != SetupPrompt.done
          ? 'the first-boot ${setup.name} prompt'
          : 'the ${loginScreen.name} login prompt';
      throw BuildFailure(
        'QEMU did not show $expected. See the boot artifacts.',
      );
    } finally {
      await qmp?.close();
      qemu.kill();
      await qemu.exitCode;
    }
  } finally {
    await scratch.delete(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  try {
    if (args.length < 3 || args.length > 4) {
      throw const BuildFailure(
        'Usage: dart run ci/capture_login.dart IMAGE.raw OVMF.fd ARTIFACTS '
        '[console|gdm|sddm|tuigreet]',
      );
    }
    final screen = args.length == 4
        ? LoginScreen.values.byName(args[3])
        : LoginScreen.console;
    await captureLogin(
      File(args[0]),
      File(args[1]),
      Directory(args[2]),
      loginScreen: screen,
    );
  } on Exception catch (error) {
    stderr.writeln('[ERROR] $error');
    exitCode = 1;
  }
}
