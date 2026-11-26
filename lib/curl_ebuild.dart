import 'dart:io';

import 'commands.dart';

/// Preserve Gentoo's public libcurl ABIs and build the CLI with private
/// libcurl and LibreSSL archives.
Future<String> renderCurlEbuild(
  File source,
  Directory gentoo,
  Map<String, dynamic> metadata,
) async {
  final tls = metadata['libressl'];
  final upstreamVersion = metadata['upstream'];
  if (metadata.length != 2 ||
      upstreamVersion is! String ||
      tls is! Map<String, dynamic> ||
      tls.length != 5 ||
      tls['version'] is! String ||
      !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(tls['version'] as String) ||
      tls['mirror'] != 'https://ftp.openbsd.org/pub/OpenBSD/LibreSSL' ||
      tls['size'] is! int ||
      (tls['size'] as int) <= 0 ||
      !['blake2b', 'sha512'].every(
        (key) =>
            tls[key] is String &&
            RegExp(r'^[a-f0-9]{128}$').hasMatch(tls[key] as String),
      )) {
    throw const FormatException('Invalid curl LibreSSL source metadata.');
  }
  final upstream = Directory('${gentoo.path}/net-misc/curl');
  final name = source.uri.pathSegments.last.replaceFirst(
    RegExp(r'\.json$'),
    '',
  );
  final version = RegExp(r'^curl-(\d+\.\d+\.\d+)(?:-r\d+)?\.ebuild$')
      .firstMatch(name)
      ?.group(1);
  if (version == null ||
      !RegExp('^curl-${RegExp.escape(version)}(?:-r[0-9]+)?\$')
          .hasMatch(upstreamVersion)) {
    throw const FormatException(
      'Expected a Gentoo curl ebuild of the same version.',
    );
  }
  final ebuild = File('${upstream.path}/$upstreamVersion.ebuild');
  if (!await ebuild.exists()) {
    throw BuildFailure(
      'Gentoo no longer ships $upstreamVersion; update the LibreSSL override.',
    );
  }
  var rendered = await ebuild.readAsString();
  void replace(String original, String replacement) {
    final index = rendered.indexOf(original);
    if (index < 0 || rendered.indexOf(original, index + original.length) >= 0) {
      throw BuildFailure(
        'The LibreSSL override does not match $name: $original',
      );
    }
    rendered = rendered.replaceRange(
      index,
      index + original.length,
      replacement,
    );
  }

  final archive = 'libressl-${tls['version']}';
  replace(
    'LICENSE="BSD curl ISC test? ( BSD-4 )"',
    'SRC_URI+=" ${tls['mirror']}/$archive.tar.gz"\n'
        'LICENSE="BSD curl ISC openssl test? ( BSD-4 )"',
  );
  replace('REQUIRED_USE="', 'REQUIRED_USE="ssl openssl curl_ssl_openssl');
  replace('DOCS=( README', 'DOCS=( "\${WORKDIR}/$archive/COPYING" README');
  replace('multilib_src_configure() {', '''
multilib_src_configure() {
	civilight_curl_configure
	multilib_is_native_abi || return 0

	local libressl="\${T}/libressl"
	local libressl_build="\${WORKDIR}/libressl-build"
	local private_curl="\${WORKDIR}/curl-cli-build"
	mkdir -p "\${libressl_build}" || die
	(
		cd "\${libressl_build}" || die
		ECONF_SOURCE="\${WORKDIR}/$archive" econf \\
			--prefix="\${libressl}" --libdir="\${libressl}/lib" \\
			--sysconfdir="\${EPREFIX}/etc/libressl" \\
			--disable-shared --enable-static --with-pic --disable-tests
		emake -C include install
		emake -C crypto install
		emake -C ssl install
		install -Dm644 -t "\${libressl}/lib/pkgconfig" \\
			openssl.pc libssl.pc libcrypto.pc || die
	) || die "Building LibreSSL failed"
	mkdir -p "\${private_curl}" || die
	(
		cd "\${private_curl}" || die
		local LDFLAGS="\${LDFLAGS} -Wl,--exclude-libs,libcrypto.a:libssl.a"
		civilight_curl_configure \\
			--with-openssl="\${libressl}" --disable-shared --enable-static \\
			--without-gnutls --without-mbedtls --without-rustls \\
			--disable-ech --without-ngtcp2 --without-nghttp3
	) || die "Configuring the LibreSSL curl CLI failed"
}

civilight_curl_configure() {
''');
  replace(
    r'ECONF_SOURCE="${S}" econf "${myconf[@]}"',
    r'ECONF_SOURCE="${S}" econf "${myconf[@]}" "$@"',
  );
  replace('multilib_src_compile() {\n\tdefault', r'''
multilib_src_compile() {
	default
	if multilib_is_native_abi; then
		emake -C "${WORKDIR}/curl-cli-build"
	fi''');
  replace('multilib_src_install_all() {\n', r'''
multilib_src_install_all() {
	local cli="${WORKDIR}/curl-cli-build/src/curl" dynamic
	dynamic="$($(tc-getREADELF) -d "${cli}")" || die
	! grep -E 'NEEDED.*lib(curl|ssl|crypto)\.so' <<< "${dynamic}" ||
		die "curl requires a shared libcurl or crypto library"
	newbin "${cli}" curl
''');
  await run('cp', ['-a', '${upstream.path}/files', source.parent.path]);
  final distPrefix = 'DIST curl-$version.tar.xz';
  final dist = (await File('${upstream.path}/Manifest').readAsLines())
      .where(
        (line) =>
            line.startsWith('$distPrefix ') ||
            line.startsWith('$distPrefix.asc '),
      )
      .toList();
  if (dist.length != 2) {
    throw BuildFailure('Missing Gentoo distfile hashes for $name.');
  }
  await File('${source.parent.path}/Manifest').writeAsString(
    '${dist.join('\n')}\nDIST $archive.tar.gz ${tls['size']} '
    'BLAKE2B ${tls['blake2b']} SHA512 ${tls['sha512']}\n',
  );
  return rendered;
}
