import 'dart:io';

import '../lib/commands.dart';
import '../lib/stylesheet.dart';

void check(bool condition, String description) {
  if (!condition) throw StateError(description);
}

void rejects(String jsonc, String description) {
  try {
    renderStylesheet(jsonc, 'test.css.jsonc');
  } on BuildFailure {
    return;
  }
  throw StateError(description);
}

Future<void> main() async {
  final css = renderStylesheet('''
// Comment with "quotes" and a trailing comma,
{
  "rules": [
    /* block comment */
    {
      "selectors": ["a", "b > c"],
      "declarations": {"font-family": "\\"Noto // Sans\\"", "z-index": 2,},
    },
    {"selectors": ["*"], "declarations": {"--accent": "#fff"}},
  ],
}
''', 'test.css.jsonc');
  check(
    css ==
        'a, b > c {\n'
            '  font-family: "Noto // Sans";\n'
            '  z-index: 2;\n'
            '}\n'
            '\n'
            '* {\n'
            '  --accent: #fff;\n'
            '}\n',
    'Rendered stylesheet:\n$css',
  );
  rejects(
    '{"rules": [{"selectors": ["a"], "declarations": {"color": "red; x: y"}}]}',
    'Value injection',
  );
  rejects(
    '{"rules": [{"selectors": ["a {"], "declarations": {}}]}',
    'Selector injection',
  );
  rejects(
    '{"rules": [{"selectors": ["a, b"], "declarations": {}}]}',
    'Selector lists in one string',
  );
  rejects('{"rules": [{"selectors": [], "declarations": {}}]}', 'No selectors');
  rejects('{"rules": [], "extra": 1}', 'Unknown top-level keys');
  rejects('{"rules": [', 'Malformed JSONC');

  // Every checked-in stylesheet must render.
  await for (final entry in Directory('src').list(recursive: true)) {
    if (entry is File && entry.path.endsWith(stylesheetSuffix)) {
      renderStylesheet(await entry.readAsString(), entry.path);
    }
  }
}
