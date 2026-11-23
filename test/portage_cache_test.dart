import 'dart:io';

import '../lib/portage_cache.dart';

void check(bool condition, String description) {
  if (!condition) throw StateError(description);
}

Future<void> main() async {
  check(comparePackageVersions('1.9', '1.10') < 0, 'Numeric ordering');
  check(comparePackageVersions('1.4_rc2', '1.4') < 0, 'Prerelease ordering');
  check(comparePackageVersions('1.4', '1.4_p1') < 0, 'Patch suffix ordering');
  check(comparePackageVersions('1.4-r9', '1.4-r10') < 0, 'Revision ordering');

  final cache = await Directory.systemTemp.createTemp('civilight-cache-test.');
  try {
    final binpkgs = await Directory('${cache.path}/binpkgs').create();
    final distfiles = await Directory('${cache.path}/distfiles').create();
    final index = StringBuffer('VERSION: 0\n\n');
    Future<File> package(
      String version,
      int build, {
      String? slot,
      String use = '',
      int size = 4,
    }) async {
      final path = 'dev-test/test-2-tool/test-2-tool-$version-$build.gpkg.tar';
      final file = await File('${binpkgs.path}/$path').create(recursive: true);
      await file.writeAsBytes(List.filled(size, 0));
      index
        ..writeln('CPV: dev-test/test-2-tool-$version')
        ..writeln('PATH: $path')
        ..writeln('SIZE: 4')
        ..writeln('REPO: gentoo')
        ..writeln('USE: $use');
      if (slot != null) index.writeln('SLOT: $slot');
      index.writeln();
      return file;
    }

    final old = await package('1.9', 1);
    final current = await package('1.10', 1, slot: '0/1.10', use: 'X');
    final variant = await package('1.10', 2, slot: '0/1.10', use: 'wayland');
    final otherSlot = await package('0.8', 1, slot: '2');
    final broken = await package('1.11', 1, size: 1);
    await File('${binpkgs.path}/Packages').writeAsString(index.toString());
    const failure = 'simulate a failed build';
    try {
      await withPortageCache(cache, () async {
        check(!await old.exists(), 'Superseded package must be removed');
        throw const FormatException(failure);
      });
      throw StateError('The job failure must remain visible');
    } on FormatException catch (error) {
      check(error.message == failure, 'The original failure is preserved');
    }
    check(await current.exists(), 'Complete package survived a failure');
    check(await variant.exists(), 'Same-version USE variant survived');
    check(await otherSlot.exists(), 'Different SLOT survived');
    check(await broken.exists(), 'Invalid archive did not supersede anything');

    await File('${distfiles.path}/source.tar').writeAsString('test');
    await maintainPortageCache(cache, binpkgBudget: 4, distfileBudget: 0);
    final remaining = await binpkgs
        .list(recursive: true)
        .where((entry) => entry.path.endsWith('.gpkg.tar'))
        .cast<File>()
        .asyncMap((file) => file.length())
        .fold(0, (total, size) => total + size);
    check(remaining <= 4, 'Binary cache must meet its budget');
    check(await distfiles.list().isEmpty, 'Distfiles must meet their budget');
  } finally {
    await cache.delete(recursive: true);
  }
}
