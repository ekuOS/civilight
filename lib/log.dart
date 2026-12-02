import 'dart:async';
import 'dart:io';

import 'commands.dart';

/// Console output shared by the build, CI, and launcher scripts.
///
/// Steps print `==> Title` when they start and `    done in 2m05s` when they
/// finish, so long logs can be scanned by their headings. Inside GitLab CI,
/// top-level steps also become collapsible sections in the job log.
final log = Log._();

class Log {
  Log._();

  final _steps = <String>[];
  var _sections = 0;

  /// The steps that were running when an error was first thrown.
  final _failedIn = Expando<List<String>>('failed steps');

  /// GitLab sets GITLAB_CI; .gitlab/image.yml passes it into the builder.
  bool get _gitlab => Platform.environment['GITLAB_CI'] == 'true';

  String get _indent => '    ' * _steps.length;

  /// The titles of the steps currently running, outermost first.
  List<String> get currentSteps => List.unmodifiable(_steps);

  void info(String message) => stdout.writeln('$_indent$message');

  void warn(String message) => stderr.writeln('${_indent}WARNING: $message');

  /// Print an error that ends the program. A failed step is named so that the
  /// message makes sense without the rest of the log.
  void error(Object error) {
    final message = error is BuildFailure ? error.message : '$error';
    stderr.writeln('ERROR: $message');
    final steps = _failedIn[error];
    if (steps != null && steps.isNotEmpty) {
      stderr.writeln('       while: ${steps.join(' > ')}');
    }
  }

  /// Run [action] as a named step and report its duration.
  ///
  /// Set [section] for top-level CI steps; in GitLab they become sections
  /// of the job log, folded away when [collapsed].
  Future<T> step<T>(
    String title,
    Future<T> Function() action, {
    bool section = false,
    bool collapsed = false,
  }) async {
    final id = 'civilight_${++_sections}';
    final collapsible = section && _gitlab;
    if (collapsible) {
      stdout.write(
        '\x1b[0Ksection_start:${_now()}:$id[collapsed=$collapsed]\r\x1b[0K',
      );
    }
    stdout.writeln('$_indent==> $title');
    _steps.add(title);
    final timer = Stopwatch()..start();
    try {
      final result = await action();
      _steps.removeLast();
      stdout.writeln('$_indent    done in ${formatDuration(timer.elapsed)}');
      return result;
    } catch (error) {
      _failedIn[error] ??= List.of(_steps);
      _steps.removeLast();
      stdout.writeln(
        '$_indent    failed after ${formatDuration(timer.elapsed)}',
      );
      rethrow;
    } finally {
      if (collapsible) {
        stdout.write('\x1b[0Ksection_end:${_now()}:$id\r\x1b[0K');
      }
    }
  }

  int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
}

/// Format a duration as `1h02m03s`, `2m05s`, or `7s`.
String formatDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes % 60;
  final seconds = duration.inSeconds % 60;
  String two(int value) => value.toString().padLeft(2, '0');
  if (hours > 0) return '${hours}h${two(minutes)}m${two(seconds)}s';
  if (minutes > 0) return '${minutes}m${two(seconds)}s';
  return '${seconds}s';
}

/// Run a script's [body], print any failure once, and set the exit code.
///
/// A [ReportedFailure] means a child process already printed its own error,
/// so only the exit code is propagated.
Future<void> runScript(Future<void> Function() body) async {
  try {
    await body();
  } on ReportedFailure catch (failure) {
    exitCode = failure.exitCode;
  } on Exception catch (error) {
    // Dart's own I/O errors do not say that the disk is full.
    if (error is! BuildFailure && diskError.hasMatch('$error')) {
      stderr.writeln('ERROR: Disk space exhausted.');
    }
    log.error(error);
    exitCode = 1;
  }
}
