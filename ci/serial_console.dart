import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/commands.dart';
import '../lib/log.dart';

/// CSI and OSC sequences, such as colours and systemd's terminal metadata.
final terminalEscapes = RegExp(
  r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[78=>]|P[^\x1b]*\x1b\\)',
);

/// The guest's serial console, driven like a terminal.
///
/// QEMU writes everything the guest prints to [transcript] (serial.log).
/// [expect] searches that transcript for output after the previous match,
/// with terminal escape sequences removed.
class SerialConsole {
  SerialConsole._(this._socket, this.transcript)
    : _drain = _socket.listen((_) {});

  final Socket _socket;
  final File transcript;

  // QEMU logs guest output separately. Keep draining the live connection so
  // it can accept input without blocking guest output.
  final StreamSubscription<List<int>> _drain;
  var _consumed = 0;

  static Future<SerialConsole> connect(String socket, File transcript) async =>
      SerialConsole._(
        await Socket.connect(
          InternetAddress(socket, type: InternetAddressType.unix),
          0,
        ),
        transcript,
      );

  /// Type [line] followed by Enter.
  void send(String line) => _socket.write('$line\n');

  /// Wait for [pattern] in new console output and return the matched text.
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
            .replaceAll(terminalEscapes, '');
        final match = pattern.allMatches(text, _consumed).firstOrNull;
        if (match != null) {
          _consumed = match.end;
          return match[0]!;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw BuildFailure(
      'The serial console did not show $description within '
      '${formatDuration(timeout)}. See serial.log.',
    );
  }

  /// Run a shell [command], wait for [pattern], and log [description] as a
  /// passed check.
  Future<String> check(
    String command,
    RegExp pattern,
    String description, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    send(command);
    final match = await expect(pattern, description, timeout: timeout);
    log.info('ok  $description');
    return match;
  }

  /// Run a shell [command] that prints marker lines `NAME=STATUS`, and pass
  /// the check if it prints `NAME=0`.
  Future<void> checkStatus(
    String command,
    String name,
    String description, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    send('$command; echo $name=\$?');
    final result = await expect(
      RegExp('^$name=(\\d+)\$', multiLine: true),
      description,
      timeout: timeout,
    );
    if (result != '$name=0') {
      throw BuildFailure(
        'Check failed: $description ($result). See serial.log.',
      );
    }
    log.info('ok  $description');
  }

  Future<void> close() async {
    _socket.destroy();
    await _drain.cancel();
  }
}
