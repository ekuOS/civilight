import 'dart:convert';

import 'commands.dart';

/// Overlay files with this suffix hold structured CSS. The build writes the
/// generated stylesheet without the `.jsonc` suffix and does not install the
/// source file.
const stylesheetSuffix = '.css.jsonc';

/// Remove `//` and `/* */` comments and trailing commas from JSONC, leaving
/// string contents untouched.
String stripJsonc(String source) {
  final output = StringBuffer();
  var index = 0;
  while (index < source.length) {
    final char = source[index];
    if (char == '"') {
      final start = index++;
      while (index < source.length && source[index] != '"') {
        if (source[index] == '\\') index++;
        index++;
      }
      if (index >= source.length) {
        throw const FormatException('Unterminated string.');
      }
      output.write(source.substring(start, ++index));
    } else if (source.startsWith('//', index)) {
      while (index < source.length && source[index] != '\n') {
        index++;
      }
    } else if (source.startsWith('/*', index)) {
      final end = source.indexOf('*/', index + 2);
      if (end < 0) throw const FormatException('Unterminated comment.');
      // Keep line numbers stable for error messages.
      output.write('\n' * '\n'.allMatches(source.substring(index, end)).length);
      index = end + 2;
    } else if (char == ',') {
      var next = index + 1;
      while (next < source.length && ' \t\r\n'.contains(source[next])) {
        next++;
      }
      final comment =
          source.startsWith('//', next) || source.startsWith('/*', next);
      final closes =
          next < source.length && (source[next] == '}' || source[next] == ']');
      if (!closes || comment) output.write(char);
      index++;
    } else {
      output.write(char);
      index++;
    }
  }
  return output.toString();
}

/// Render a structured stylesheet:
///
/// ```jsonc
/// {
///   "rules": [
///     {
///       "selectors": ["#clock", "#tray"],
///       "declarations": { "padding": "0 10px" }
///     }
///   ]
/// }
/// ```
///
/// Rules and declarations keep their order. Values may be strings or numbers.
String renderStylesheet(String jsonc, String name) {
  final Object? document;
  try {
    document = jsonDecode(stripJsonc(jsonc));
  } on FormatException catch (error) {
    throw BuildFailure('$name: ${error.message}');
  }
  if (document case {'rules': final List rules} when document.length == 1) {
    final property = RegExp(r'^-{0,2}[A-Za-z][A-Za-z0-9-]*$');
    // Reject characters that would end a value, declaration, or rule early.
    final unsafe = RegExp(r'[;{}\n\r]|/\*|\*/');
    final css = StringBuffer();
    for (final (index, rule) in rules.indexed) {
      final where = '$name: rule ${index + 1}';
      if (rule
          case {
            'selectors': final List selectors,
            'declarations': final Map declarations,
          }
          when rule.length == 2 && selectors.isNotEmpty) {
        for (final selector in selectors) {
          if (selector is! String ||
              selector.trim().isEmpty ||
              selector.contains(',') ||
              unsafe.hasMatch(selector)) {
            throw BuildFailure(
              '$where: each selector must be one non-empty CSS selector.',
            );
          }
        }
        if (css.isNotEmpty) css.writeln();
        css.writeln('${selectors.join(', ')} {');
        for (final MapEntry(:key, :value) in declarations.entries) {
          if (key is! String || !property.hasMatch(key)) {
            throw BuildFailure('$where: invalid property name $key.');
          }
          if ((value is! String && value is! num) ||
              '$value'.trim().isEmpty ||
              unsafe.hasMatch('$value')) {
            throw BuildFailure('$where: invalid value for $key.');
          }
          css.writeln('  $key: $value;');
        }
        css.writeln('}');
      } else {
        throw BuildFailure(
          '$where: expected non-empty "selectors" and a "declarations" object.',
        );
      }
    }
    return css.toString();
  }
  throw BuildFailure('$name: expected an object with only a "rules" list.');
}
