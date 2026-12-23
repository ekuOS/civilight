import 'dart:convert';
import 'dart:io';

/// An expected failure with a message for the user.
class BuildFailure implements Exception {
  const BuildFailure(this.message);
  final String message;

  @override
  String toString() => message;
}

/// An external command exited unsuccessfully.
class CommandFailure extends BuildFailure {
  CommandFailure(
    this.command,
    this.exitCode, {
    String? detail,
    bool outOfSpace = false,
  }) : super(
         '${outOfSpace ? 'Disk space exhausted. ' : ''}'
         '`$command` exited with status $exitCode.'
         '${detail == null || detail.isEmpty ? '' : '\n$detail'}',
       );

  final String command;
  final int exitCode;
}

/// A child script failed and has already printed its own error.
class ReportedFailure extends BuildFailure {
  const ReportedFailure(this.exitCode) : super('A child process failed.');
  final int exitCode;
}

const gib = 1024 * 1024 * 1024;

final diskError = RegExp(
  r'no space left|not enough (free )?space|disk quota exceeded|\bENOSPC\b',
  caseSensitive: false,
);

/// Shell-quote [args] for messages, shortened to stay readable.
String describeCommand(String command, List<String> args, {int limit = 160}) {
  String quote(String arg) => RegExp(r'^[\w@%+=:,./-]+$').hasMatch(arg)
      ? arg
      : "'${arg.replaceAll("'", r"'\''")}'";
  final text = [command, ...args].map(quote).join(' ');
  return text.length <= limit ? text : '${text.substring(0, limit - 3)}...';
}

/// Run a command and return its trimmed standard output.
Future<String> capture(
  String command,
  List<String> args, {
  String? label,
}) async {
  final result = await Process.run(command, args, environment: {'LC_ALL': 'C'});
  if (result.exitCode != 0) {
    throw CommandFailure(
      label ?? describeCommand(command, args),
      result.exitCode,
      detail: (result.stderr as String).trim(),
    );
  }
  return (result.stdout as String).trim();
}

/// Run a command, forwarding its output line by line.
///
/// [label] replaces the command line in error messages, for example to hide
/// the chroot wrapper around a guest command. [onOutput] receives every line
/// instead of the console.
Future<void> run(
  String command,
  List<String> args, {
  String? label,
  String? cwd,
  Map<String, String> environment = const {},
  String? input,
  void Function(String line)? onOutput,
}) async {
  final process = await Process.start(
    command,
    args,
    workingDirectory: cwd,
    environment: {'LC_ALL': 'C', ...environment},
  );
  var outOfSpace = false;
  Future<void> forward(Stream<List<int>> stream, IOSink output) async {
    await for (final line
        in stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())) {
      outOfSpace |= diskError.hasMatch(line);
      if (onOutput == null) {
        output.writeln(line);
      } else {
        onOutput(line);
      }
    }
  }

  final streams = Future.wait([
    forward(process.stdout, stdout),
    forward(process.stderr, stderr),
  ]);
  if (input != null) process.stdin.write(input);
  await process.stdin.close();
  final code = await process.exitCode;
  await streams;
  if (code != 0) {
    throw CommandFailure(
      label ?? describeCommand(command, args),
      code,
      outOfSpace: outOfSpace,
    );
  }
}

/// Download [url] to [path], retrying transient failures.
Future<void> download(String url, String path) => run('curl', [
  '--fail',
  '--location',
  '--silent',
  '--show-error',
  '--connect-timeout',
  '20',
  '--retry',
  '7',
  '--retry-connrefused',
  '--retry-max-time',
  '240',
  '--output',
  path,
  url,
], label: 'download $url');

Future<void> requireSpace(String path, int minimum) async {
  final data = await capture('df', ['-PB1', '--', path]);
  final available = int.parse(
    data.split('\n').last.trim().split(RegExp(r'\s+'))[3],
  );
  if (available < minimum) {
    throw BuildFailure(
      'Insufficient disk space at $path. '
      'Available ${(available / gib).toStringAsFixed(1)} GiB, '
      'need ${(minimum / gib).toStringAsFixed(1)} GiB.',
    );
  }
}
