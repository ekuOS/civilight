/// Render the offline FrostNova workspace build for the resolved Git tree.
String renderCargoEbuild(
  Map<String, dynamic> data,
  String archive,
  String directory,
  List<String> crates,
  List<String> downloads,
) {
  final cargo = data['cargo'] as Map<String, dynamic>;
  String quote(String value) => "'${value.replaceAll("'", "'\\''")}'";
  String list(String key) =>
      (data[key] as List<dynamic>).cast<String>().join(' ');
  final output = StringBuffer('EAPI=8\n\n')
    ..writeln('CRATES=${quote(crates.join('\n'))}')
    ..writeln('RUST_MIN_VER=${quote(cargo['rustMinVersion'] as String)}')
    ..writeln('inherit cargo xdg')
    ..writeln('DESCRIPTION=${quote(data['description'] as String)}')
    ..writeln('HOMEPAGE=${quote(data['homepage'] as String)}')
    ..writeln(r'SRC_URI="${CARGO_CRATE_URIS}"')
    ..writeln('SRC_URI+=${quote(downloads.map((uri) => ' $uri').join())}')
    ..writeln('S="\${WORKDIR}/"${quote(directory)}')
    ..writeln('LICENSE=${quote(list('license'))}')
    ..writeln('SLOT=${quote(data['slot'] as String)}')
    ..writeln('KEYWORDS=${quote(list('keywords'))}')
    ..writeln('RDEPEND=${quote(list('dependencies'))}')
    ..writeln(r'DEPEND="${RDEPEND}"')
    ..writeln('BDEPEND+=${quote(' ${list('buildDependencies')}')}')
    ..writeln('''
src_unpack() {
\tunpack "\${FILESDIR}/$archive"
\tcargo_src_unpack
}''')
    ..writeln(r'''
src_prepare() {
	default
	# Gentoo's Clang config already selects libc++ EXTENSIVE hardening.
	sed -i '/^[[:space:]]*-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST[[:space:]]*$/d' \
		workers/media/CMakeLists.txt || die

	# Build scripts fetch their pinned archives with curl; serve them from
	# DISTDIR instead (see files/offline-curl).
	mkdir -p "${T}/offline-bin" || die
	sed "s|@DISTDIR@|${DISTDIR}|" "${FILESDIR}/offline-curl" \
		> "${T}/offline-bin/curl" || die
	chmod +x "${T}/offline-bin/curl" || die
}

src_configure() {
	cargo_src_configure --locked --workspace
	cmake -S workers/media -B target/media -G Ninja -DCMAKE_CXX_COMPILER=clang++ || die
}

src_compile() {
	local -x PATH="${T}/offline-bin:${PATH}"
	cargo_src_compile
	cmake --build target/media --parallel "$(makeopts_jobs)" || die
	cp target/media/frostnova-media-worker "$(cargo_target_dir)/" || die
}

src_install() {''')
    ..writeln('\tlocal target_dir=\$(cargo_target_dir)');
  final install = data['install'] as Map<String, dynamic>;
  for (final binary in (install['binaries'] as List<dynamic>).cast<String>()) {
    output.writeln('\tdobin "\${target_dir}/"${quote(binary)}');
  }
  output.writeln('\texeinto /usr/libexec');
  for (final helper in (install['helpers'] as List<dynamic>).cast<String>()) {
    output.writeln('\tdoexe "\${target_dir}/"${quote(helper)}');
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
