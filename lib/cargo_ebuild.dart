import 'dart:io';

/// Render an offline Cargo workspace build from Portage's distfile manifest
/// and the package's structured build and install metadata.
Future<String> renderCargoEbuild(File recipe, Map<String, dynamic> data) async {
  final cargo = data['cargo'] as Map<String, dynamic>;
  final source = Uri.parse(cargo['source'] as String);
  final archive = cargo['archive'] as String;
  final directory = cargo['directory'] as String;
  final manifest = await File('${recipe.parent.path}/Manifest').readAsLines();
  // Crate names cannot contain dots or '+'; versions can contain another
  // version after '+', e.g. 1.1.3+spec-1.1.0.
  final crate = RegExp(r'^DIST ([A-Za-z0-9_-]+)-(\d+\.\d+\.\d+\S*)\.crate ');
  final crates = [
    for (final line in manifest)
      if (crate.firstMatch(line) case final match?) '${match[1]}@${match[2]}',
  ];
  if (crates.isEmpty ||
      !manifest.any((line) => line.startsWith('DIST $archive '))) {
    throw const FormatException(
      'Expected the source archive and crates in Manifest.',
    );
  }
  String quote(String value) => "'${value.replaceAll("'", "'\\''")}'";
  String list(String key) =>
      (data[key] as List<dynamic>).cast<String>().join(' ');
  final output = StringBuffer('EAPI=8\n\n')
    ..writeln('CRATES=${quote(crates.join('\n'))}')
    ..writeln('RUST_MIN_VER=${quote(cargo['rustMinVersion'] as String)}')
    ..writeln('inherit cargo xdg')
    ..writeln('DESCRIPTION=${quote(data['description'] as String)}')
    ..writeln('HOMEPAGE=${quote(data['homepage'] as String)}')
    ..writeln('SRC_URI=${quote('$source -> $archive')}')
    ..writeln(r'SRC_URI+=" ${CARGO_CRATE_URIS}"')
    ..writeln('S="\${WORKDIR}/"${quote(directory)}')
    ..writeln('LICENSE=${quote(list('license'))}')
    ..writeln('SLOT=${quote(data['slot'] as String)}')
    ..writeln('KEYWORDS=${quote(list('keywords'))}')
    ..writeln('RDEPEND=${quote(list('dependencies'))}')
    ..writeln(r'DEPEND="${RDEPEND}"')
    ..writeln('BDEPEND+=${quote(' ${list('buildDependencies')}')}')
    ..writeln(r'''
src_configure() {
	cargo_src_configure --locked --workspace
}

src_install() {''')
    ..writeln('\tlocal target_dir=\$(cargo_target_dir)');
  final install = data['install'] as Map<String, dynamic>;
  for (final binary in (install['binaries'] as List<dynamic>).cast<String>()) {
    output.writeln('\tdobin "\${target_dir}/"${quote(binary)}');
  }
  for (final entry in (install['files'] as Map<String, dynamic>).entries) {
    final destination = entry.key;
    final slash = destination.lastIndexOf('/');
    output.writeln('\tinsinto ${quote(destination.substring(0, slash))}');
    output.writeln(
      '\tnewins ${quote(entry.value as String)} '
      '${quote(destination.substring(slash + 1))}',
    );
  }
  return (output..writeln('}')).toString();
}
