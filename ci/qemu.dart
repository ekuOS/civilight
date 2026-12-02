import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/commands.dart';

/// A QEMU Machine Protocol connection.
class Qmp {
  Qmp._(this._socket)
    : _messages = StreamIterator(
        _socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );

  final Socket _socket;
  final StreamIterator<String> _messages;

  /// Connect to the monitor socket at [path] and enable commands.
  static Future<Qmp> connect(String path) async {
    final qmp = Qmp._(
      await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      ),
    );
    if (!(await qmp._read()).containsKey('QMP')) {
      throw const BuildFailure('Invalid QEMU monitor greeting.');
    }
    await qmp.command('qmp_capabilities');
    return qmp;
  }

  Future<Map<String, dynamic>> _read() async {
    if (!await _messages.moveNext().timeout(const Duration(seconds: 10))) {
      throw const BuildFailure('QEMU closed its monitor.');
    }
    return jsonDecode(_messages.current) as Map<String, dynamic>;
  }

  Future<void> command(String name, [Map<String, Object>? arguments]) async {
    _socket.writeln(
      jsonEncode({
        'execute': name,
        if (arguments != null) 'arguments': arguments,
      }),
    );
    while (true) {
      final reply = await _read();
      if (reply.containsKey('event')) continue;
      if (reply.containsKey('return')) return;
      throw BuildFailure('QEMU $name failed: $reply');
    }
  }

  /// Save the screen as [file] in [format] (`png` or `ppm`).
  Future<void> screendump(File file, String format) =>
      command('screendump', {'filename': file.path, 'format': format});

  /// Type [text] followed by Enter on the guest keyboard.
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

  Future<void> close() async {
    _socket.destroy();
    await _messages.cancel();
  }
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

/// Start a UEFI QEMU guest booting [image] from NVMe with a temporary disk
/// overlay, so the image itself is never changed. [serial] holds the QEMU
/// options that connect the guest's serial port.
Future<Process> startQemu({
  required File image,
  required File firmware,
  required String monitor,
  required List<String> serial,
  required String kernelArguments,
  required bool gl,
  required bool virtio,
}) => Process.start('qemu-system-x86_64', [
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
    virtio ? 'virtio' : 'std',
  ],
  '-nic',
  'none',
  '-smbios',
  'type=11,value=io.systemd.stub.kernel-cmdline-extra=$kernelArguments',
  '-monitor',
  'none',
  ...serial,
  '-qmp',
  'unix:$monitor,server=on,wait=off',
  '-drive',
  'file=${image.absolute.path.replaceAll(',', ',,')},format=raw,if=none,id=os,snapshot=on',
  '-device',
  'nvme,drive=os,serial=civilight',
  '-no-reboot',
], mode: ProcessStartMode.inheritStdio);
