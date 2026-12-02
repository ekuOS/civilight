import 'dart:convert';
import 'dart:io';

import '../lib/commands.dart';
import 'qemu.dart';

/// A screenshot of the guest with its OCR text and colour count.
class Screen {
  Screen(this.png, this.text, this.colors);

  final File png;
  final String text;

  /// Distinct colours: a text console uses a tiny palette, while graphical
  /// greeters have antialiased text and shading.
  final int colors;

  bool matches(String pattern) =>
      RegExp(pattern, caseSensitive: false).hasMatch(text);

  /// Take a screenshot into [scratch] and read its text with tesseract.
  static Future<Screen> take(Qmp qmp, Directory scratch) async {
    final png = File('${scratch.path}/screen.png');
    final ppm = File('${scratch.path}/screen.ppm');
    await qmp.screendump(png, 'png');
    await qmp.screendump(ppm, 'ppm');
    final text = await capture('tesseract', [
      png.path,
      'stdout',
      '--psm',
      '11',
    ]);
    return Screen(png, text, await distinctColors(ppm));
  }
}

/// Count distinct colours in a binary PPM screenshot. This is independent of
/// OCR accuracy and locale.
Future<int> distinctColors(File ppm) async {
  final bytes = await ppm.readAsBytes();
  const whitespace = [32, 9, 10, 13];
  var offset = 0;
  String token() {
    while (offset < bytes.length && whitespace.contains(bytes[offset])) {
      offset++;
    }
    if (bytes[offset] == 35) {
      while (offset < bytes.length && bytes[offset] != 10) {
        offset++;
      }
      return token();
    }
    final start = offset;
    while (offset < bytes.length && !whitespace.contains(bytes[offset])) {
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
  if (offset >= bytes.length || !whitespace.contains(bytes[offset])) {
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
