import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/log.dart';
import 'guest_checks.dart';
import 'qemu.dart';
import 'screen.dart';
import 'serial_console.dart';

enum LoginScreen { console, gdm, sddm, tuigreet }

/// Each desktop flavor is verified through its own display manager.
LoginScreen loginScreenFor(String? flavor) => switch (flavor) {
  null => LoginScreen.console,
  'gnome' => LoginScreen.gdm,
  'plasma' => LoginScreen.sddm,
  'frostnova' => LoginScreen.tuigreet,
  _ => throw BuildFailure('Add a login screen check for flavor $flavor.'),
};

/// The first-boot wizard prompts CI answers, in order.
enum _SetupPrompt {
  username(r'\buser\s*name\s+to\s+create\b'),
  password(r'\bnew\s+password\s+for\s+user\b'),
  repeatPassword(r'\brepeat\b');

  const _SetupPrompt(this.pattern);
  final String pattern;
}

/// Boot [image] in QEMU, capture the first-boot wizard and login screen, and
/// run the guest checks.
///
/// With [captureSetup], CI creates an administrator in the wizard and signs
/// in on the serial console; otherwise the wizard is disabled. With
/// [checkDocker], it also checks rootless Docker.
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
  final desktop = loginScreen != LoginScreen.console;
  final gl = desktop && await qemuGlAvailable();
  if (desktop) {
    log.info(
      gl
          ? 'Using virtio-gpu with OpenGL for Wayland.'
          : 'Host OpenGL is unavailable; using the guest software renderer.',
    );
  }
  final scratch = await Directory.systemTemp.createTemp('civilight-qemu-');
  final monitor = '${scratch.path}/qmp';
  final serialSocket = '${scratch.path}/serial';
  final serial = File('${artifacts.path}/serial.log');
  final password = captureSetup ? testPassword() : null;
  final qemu = await startQemu(
    image: image,
    firmware: firmware,
    monitor: monitor,
    gl: gl,
    virtio: desktop,
    kernelArguments: captureSetup
        ? 'systemd.wants=serial-getty@ttyS0.service'
        : 'systemd.firstboot=no systemd.mask=systemd-homed-firstboot.service',
    serial: captureSetup
        ? [
            '-chardev',
            'socket,id=ci-serial,path=$serialSocket,server=on,wait=off,'
                'logfile=${serial.absolute.path.replaceAll(',', ',,')}',
            '-serial',
            'chardev:ci-serial',
          ]
        : ['-serial', 'file:${serial.absolute.path}'],
  );
  int? stopped;
  unawaited(qemu.exitCode.then((code) => stopped = code));
  Qmp? qmp;
  try {
    final watcher = _ScreenWatcher(
      artifacts,
      scratch,
      loginScreen,
      graphical: graphical,
      password: password,
      stopped: () => stopped,
    );
    await log.step('Wait for the login screen', () async {
      qmp = await _connectMonitor(monitor, () => stopped);
      await watcher.run(qmp!);
    });
    if (password != null) {
      final console = await SerialConsole.connect(serialSocket, serial);
      try {
        await verifyAdministrator(console, password);
        if (loginScreen == LoginScreen.tuigreet) {
          await _verifyFrostnovaSession(
            qmp!,
            console,
            scratch,
            artifacts,
            password,
          );
        }
        if (checkDocker) await verifyRootlessDocker(console);
      } finally {
        await console.close();
      }
    }
  } on BuildFailure {
    await _printSerialTail(serial);
    rethrow;
  } finally {
    await qmp?.close();
    qemu.kill();
    await qemu.exitCode;
    await scratch.delete(recursive: true);
  }
}

Future<void> _verifyFrostnovaSession(
  Qmp qmp,
  SerialConsole console,
  Directory scratch,
  Directory artifacts,
  String password,
) => log.step('Sign in to FrostNova with tuigreet', () async {
  await qmp.typeLine(testUser);
  final deadline = DateTime.now().add(const Duration(minutes: 1));
  while (true) {
    final screen = await Screen.take(qmp, scratch);
    await File('${artifacts.path}/screen.txt').writeAsString(screen.text);
    if (screen.matches(r'\bpassword\b')) break;
    if (DateTime.now().isAfter(deadline)) {
      await screen.png.copy('${artifacts.path}/last-screen.png');
      throw const BuildFailure('Tuigreet did not prompt for a password.');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  await qmp.typeLine(password);
  try {
    await console.checkStatus(
      r'''timeout 120 sh -c 'until pgrep -u "$(id -u)" -f '''
          r'''"^/usr/bin/frostnova --shell$" >/dev/null; do sleep 2; done' ''',
      'frostnova-session',
      'the authenticated session starts the FrostNova compositor and shell',
      timeout: const Duration(minutes: 3),
    );
    final desktopDeadline = DateTime.now().add(const Duration(minutes: 1));
    while (true) {
      final screen = await Screen.take(qmp, scratch);
      if (screen.colors > 32) {
        await screen.png.copy('${artifacts.path}/desktop.png');
        break;
      }
      if (DateTime.now().isAfter(desktopDeadline)) {
        throw const BuildFailure('FrostNova did not draw the desktop.');
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  } on BuildFailure {
    await qmp.screendump(File('${artifacts.path}/last-screen.png'), 'png');
    await console.check(
      'sudo -n journalctl --no-pager -b -u greetd.service -n 60; echo greetd-log',
      RegExp(r'^greetd-log$', multiLine: true),
      'capture the greetd log',
    );
    rethrow;
  }
});

Future<Qmp> _connectMonitor(String path, int? Function() stopped) async {
  final deadline = DateTime.now().add(const Duration(minutes: 1));
  while (DateTime.now().isBefore(deadline)) {
    if (stopped() case final code?) throw BuildFailure('QEMU exited ($code).');
    if (await FileSystemEntity.type(path) != FileSystemEntityType.notFound) {
      return Qmp.connect(path);
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  throw const BuildFailure('QEMU did not open its monitor socket.');
}

/// Polls the guest screen, answers the first-boot wizard, and captures the
/// setup and login screenshots. It logs a line only when the screen changes.
class _ScreenWatcher {
  _ScreenWatcher(
    this.artifacts,
    this.scratch,
    this.loginScreen, {
    required this.graphical,
    required this.password,
    required this.stopped,
  }) : _prompts = password == null ? [] : List.of(_SetupPrompt.values);

  final Directory artifacts;
  final Directory scratch;
  final LoginScreen loginScreen;
  final bool graphical;
  final String? password;
  final int? Function() stopped;
  final List<_SetupPrompt> _prompts;
  final _elapsed = Stopwatch()..start();
  String? _lastState;

  static const _greeterDelay = Duration(seconds: 20);

  Future<void> run(Qmp qmp) async {
    Stopwatch? sinceGreeter;
    Screen? screen;
    final deadline = Duration(minutes: graphical ? 15 : 8);
    while (_elapsed.elapsed < deadline) {
      if (stopped() case final code?)
        throw BuildFailure('QEMU exited ($code).');
      screen = await Screen.take(qmp, scratch);
      await File('${artifacts.path}/screen.txt').writeAsString(screen.text);
      if (_prompts.isNotEmpty) {
        final prompt = _prompts.first;
        _report(_prompts.length == 3 ? 'booting' : 'first-boot setup');
        if (screen.matches(prompt.pattern)) {
          if (prompt == _SetupPrompt.username) {
            await screen.png.copy('${artifacts.path}/setup.png');
            _report('first-boot setup', note: 'saved setup.png');
          }
          await qmp.typeLine(
            prompt == _SetupPrompt.username ? testUser : password!,
          );
          _prompts.removeAt(0);
        }
      } else if (!_isLoginScreen(screen)) {
        sinceGreeter = null;
        _report('waiting for the ${loginScreen.name} login screen');
      } else if (graphical && sinceGreeter == null) {
        // Let the greeter finish its start-up animation before capturing.
        sinceGreeter = Stopwatch()..start();
        _report(
          '${loginScreen.name} visible; capturing in '
          '${_greeterDelay.inSeconds}s',
        );
      } else if (!graphical || sinceGreeter!.elapsed >= _greeterDelay) {
        final name = graphical ? 'gui.png' : 'login.png';
        await screen.png.copy('${artifacts.path}/$name');
        _report('${loginScreen.name} login screen', note: 'saved $name');
        return;
      }
      await Future<void>.delayed(
        Duration(seconds: loginScreen == LoginScreen.console ? 2 : 5),
      );
    }
    if (screen != null) {
      await screen.png.copy('${artifacts.path}/last-screen.png');
    }
    final expected = _prompts.isNotEmpty
        ? 'the first-boot ${_prompts.first.name} prompt'
        : 'the ${loginScreen.name} login screen';
    throw BuildFailure(
      'QEMU did not show $expected within ${formatDuration(deadline)}. '
      'See last-screen.png and screen.txt.',
    );
  }

  /// Require greeter labels so firmware and boot screens cannot pass merely
  /// because they use a graphical palette.
  bool _isLoginScreen(Screen screen) {
    final consoleLogin = screen.matches(r'\bcivilight\s+login\b');
    return switch (loginScreen) {
      LoginScreen.console => consoleLogin,
      LoginScreen.gdm =>
        !consoleLogin &&
            screen.colors > 32 &&
            screen.matches(r'\b(?:username|not\s+listed|password)\b'),
      LoginScreen.sddm =>
        !consoleLogin &&
            screen.colors > 32 &&
            screen.matches(
              r'\b(?:desktop\s+session|plasma\s*\(wayland\)|virtual\s+keyboard|password)\b',
            ),
      LoginScreen.tuigreet =>
        !consoleLogin &&
            screen.matches('civilight') &&
            screen.matches('(?:username|authenticate)'),
    };
  }

  void _report(String state, {String? note}) {
    if (state == _lastState && note == null) return;
    _lastState = state;
    final time = formatDuration(_elapsed.elapsed).padLeft(7);
    log.info('[$time] $state${note == null ? '' : ' ($note)'}');
  }
}

Future<void> _printSerialTail(File serial) async {
  if (!await serial.exists()) return;
  final lines = const LineSplitter()
      .convert(
        utf8
            .decode(await serial.readAsBytes(), allowMalformed: true)
            .replaceAll(terminalEscapes, '')
            .replaceAll('\r', ''),
      )
      .where((line) => line.trim().isNotEmpty)
      .toList();
  log.info('Last serial console lines (full log in serial.log):');
  for (final line in lines.skip(lines.length > 60 ? lines.length - 60 : 0)) {
    log.info('  | $line');
  }
}

Future<void> main(List<String> args) => runScript(() async {
  if (args.length < 3 || args.length > 4) {
    throw const BuildFailure(
      'Usage: dart run ci/capture_login.dart IMAGE.raw OVMF.fd ARTIFACTS '
      '[console|gdm|sddm|tuigreet]',
    );
  }
  await captureLogin(
    File(args[0]),
    File(args[1]),
    Directory(args[2]),
    loginScreen: args.length == 4
        ? LoginScreen.values.byName(args[3])
        : LoginScreen.console,
  );
});
