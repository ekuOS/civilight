import 'dart:io';

import 'commands.dart';
import 'log.dart';

const _versionPattern =
    r'(\d+(?:\.\d+)*)([a-z]?)((?:_(?:alpha|beta|pre|rc|p)\d*)*)(?:-r(\d+))?';
final _version = RegExp('^$_versionPattern\$');
final _suffix = RegExp(r'_(alpha|beta|pre|rc|p)(\d*)');
const _suffixOrder = {'alpha': 0, 'beta': 1, 'pre': 2, 'rc': 3, 'p': 4};
final _cpv = RegExp(
  r'^([\w+.-]+/[\w+.-]+?)-'
  '($_versionPattern)\$',
);

Future<void> withPortageCache(
  Directory cache,
  Future<void> Function() action, {
  int binpkgBudget = 64 * gib,
}) async {
  final lock = await File('${cache.path}/.lock').open(mode: FileMode.append);
  try {
    log.info('Waiting for exclusive access to the Portage cache.');
    await lock.lock(FileLock.blockingExclusive);
    await maintainPortageCache(cache, binpkgBudget: binpkgBudget);
    try {
      await action();
    } finally {
      await maintainPortageCache(cache, binpkgBudget: binpkgBudget);
    }
  } finally {
    await lock.close();
  }
}

/// Compare versions using the ordering used by Portage, not lexical sorting.
int comparePackageVersions(String a, String b) {
  final left = _version.firstMatch(a)!;
  final right = _version.firstMatch(b)!;
  final x = left[1]!.split('.');
  final y = right[1]!.split('.');
  for (var i = 0; i < x.length || i < y.length; i++) {
    if (i >= x.length) return -1;
    if (i >= y.length) return 1;
    final fractional = i > 0 && (x[i].startsWith('0') || y[i].startsWith('0'));
    final width = x[i].length > y[i].length ? x[i].length : y[i].length;
    final n = BigInt.parse(fractional ? x[i].padRight(width, '0') : x[i]);
    final m = BigInt.parse(fractional ? y[i].padRight(width, '0') : y[i]);
    final order = n.compareTo(m);
    if (order != 0) return order;
  }
  final letter = left[2]!.compareTo(right[2]!);
  if (letter != 0) return letter;
  final p = _suffix.allMatches(left[3]!).toList();
  final q = _suffix.allMatches(right[3]!).toList();
  for (var i = 0; i < p.length || i < q.length; i++) {
    final l = i < p.length ? p[i] : null;
    final r = i < q.length ? q[i] : null;
    final order = _suffixOrder[l?[1] ?? 'p']!.compareTo(
      _suffixOrder[r?[1] ?? 'p']!,
    );
    if (order != 0) return order;
    final number =
        (l == null ? -BigInt.one : BigInt.tryParse(l[2]!) ?? BigInt.zero)
            .compareTo(
              r == null ? -BigInt.one : BigInt.tryParse(r[2]!) ?? BigInt.zero,
            );
    if (number != 0) return number;
  }
  return BigInt.parse(left[4] ?? '0').compareTo(BigInt.parse(right[4] ?? '0'));
}

Future<void> maintainPortageCache(
  Directory cache, {
  int binpkgBudget = 64 * gib,
  int distfileBudget = 128 * gib,
}) async {
  final packages = Directory('${cache.path}/binpkgs');
  final index = File('${packages.path}/Packages');
  final files = <String, (File, FileStat)>{};
  if (await packages.exists()) {
    await for (final file in packages.list(
      recursive: true,
      followLinks: false,
    )) {
      if (file is! File || file.path == index.path) continue;
      final relative = file.path.substring(packages.path.length + 1);
      files[relative] = (file, await file.stat());
    }
  }
  final indexed = <String, ((String, String, String), String)>{};
  final latest = <(String, String, String), String>{};
  if (await index.exists()) {
    final records = (await index.readAsString()).split(RegExp(r'\n\s*\n'));
    for (final record in records.skip(1)) {
      final fields = <String, String>{};
      for (final line in record.split('\n')) {
        final separator = line.indexOf(': ');
        if (separator > 0) {
          fields[line.substring(0, separator)] = line.substring(separator + 2);
        }
      }
      final cpv = _cpv.firstMatch(fields['CPV'] ?? '');
      final path = fields['PATH'];
      // Portage omits SLOT for the default slot.
      final slot = (fields['SLOT'] ?? '0').split('/').first;
      final file = files[path];
      if (cpv == null ||
          path == null ||
          !path.endsWith('.gpkg.tar') ||
          file == null ||
          file.$2.size != int.tryParse(fields['SIZE'] ?? '') ||
          slot.isEmpty) {
        continue;
      }
      final key = (cpv[1]!, slot, fields['REPO'] ?? '');
      final version = cpv[2]!;
      indexed[path] = (key, version);
      final previous = latest[key];
      if (previous == null || comparePackageVersions(version, previous) > 0) {
        latest[key] = version;
      }
    }
  }
  var superseded = 0;
  for (final entry in indexed.entries) {
    final (key, version) = entry.value;
    if (comparePackageVersions(version, latest[key]!) < 0) {
      await files.remove(entry.key)!.$1.delete();
      superseded++;
    }
  }
  final binpkgs = await _trim(files.values.toList(), binpkgBudget);
  final distfiles = Directory('${cache.path}/distfiles');
  final sources = <(File, FileStat)>[];
  if (await distfiles.exists()) {
    await for (final file in distfiles.list(
      recursive: true,
      followLinks: false,
    )) {
      if (file is File) sources.add((file, await file.stat()));
    }
  }
  final dist = await _trim(sources, distfileBudget);
  log.info(
    'Portage cache: removed $superseded superseded binpkgs; '
    'size limit evicted $binpkgs binpkg and $dist distfile entries.',
  );
}

Future<int> _trim(List<(File, FileStat)> files, int budget) async {
  var size = files.fold(0, (sum, entry) => sum + entry.$2.size);
  if (size <= budget) return 0;
  DateTime lastUse(FileStat stat) =>
      stat.accessed.isAfter(stat.modified) ? stat.accessed : stat.modified;
  files.sort((a, b) => lastUse(a.$2).compareTo(lastUse(b.$2)));
  var evicted = 0;
  for (final (file, stat) in files) {
    if (size <= budget) break;
    await file.delete();
    size -= stat.size;
    evicted++;
  }
  return evicted;
}
