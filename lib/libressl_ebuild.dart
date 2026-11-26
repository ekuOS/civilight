import 'dart:io';

import 'commands.dart';

/// Reuse Gentoo's packaging and keep LibreSSL private to each package.
Future<String> renderLibreSslEbuild(
  File source,
  Directory gentoo,
  Map<String, dynamic> metadata,
  Object? tls,
) async {
  final upstreamVersion = metadata['upstream'];
  if (metadata.length != 1 ||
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
    throw const FormatException('Invalid LibreSSL source metadata.');
  }
  final package = source.parent.uri.pathSegments
      .where((s) => s.isNotEmpty)
      .last;
  final category = switch (package) {
    'curl' || 'openssh' || 'wget' => 'net-misc',
    'libssh2' => 'net-libs',
    _ => throw FormatException('No LibreSSL build configuration for $package.'),
  };
  final upstream = Directory('${gentoo.path}/$category/$package');
  final name = source.uri.pathSegments.last.replaceFirst(
    RegExp(r'\.json$'),
    '',
  );
  final version = RegExp(
    '^$package-(\\d+\\.\\d+(?:\\.\\d+)?(?:_p\\d+)?)(?:-r\\d+)?\\.ebuild\$',
  ).firstMatch(name)?.group(1);
  if (version == null ||
      !RegExp('^$package-${RegExp.escape(version)}(?:-r[0-9]+)?\$')
          .hasMatch(upstreamVersion)) {
    throw FormatException(
      'Expected a Gentoo $package ebuild of the same version.',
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
  final license = switch (package) {
    'curl' => 'BSD curl ISC test? ( BSD-4 )',
    'openssh' => 'BSD GPL-2',
    'wget' => 'GPL-3+',
    _ => 'BSD',
  };
  replace(
    'LICENSE="$license"',
    'SRC_URI+=" ${tls['mirror']}/$archive.tar.gz"\n'
        'LICENSE="$license openssl${package == 'curl' ? '' : ' ISC'}"',
  );
  rendered +=
      '''

civilight_build_libressl() (
	local build="\${WORKDIR}/libressl-build-\${ABI:-native}"
	mkdir -p "\${build}" || die
	cd "\${build}" || die
	ECONF_SOURCE="\${WORKDIR}/$archive" econf \\
		--prefix="\${1}" --libdir="\${1}/lib" \\
		--sysconfdir="\${EPREFIX}/etc/libressl" \\
		--disable-shared --enable-static --with-pic --disable-tests
	emake -C include install
	emake -C crypto install
	emake -C ssl install
	install -Dm644 -t "\${1}/lib/pkgconfig" \\
		openssl.pc libssl.pc libcrypto.pc || die
)
''';
  rendered += r'''

civilight_check_crypto_linkage() {
	local dynamic
	dynamic="$("$(tc-getREADELF)" -d "${1}")" || die
	! grep -E 'NEEDED.*lib(curl|ssl|crypto)\.so' <<< "${dynamic}" ||
		die "${1} requires a shared libcurl or crypto library"
}
''';
  if (package == 'curl') {
    replace('REQUIRED_USE="', 'REQUIRED_USE="ssl openssl curl_ssl_openssl');
    replace('DOCS=( README', 'DOCS=( "\${WORKDIR}/$archive/COPYING" README');
    replace('multilib_src_configure() {', '''
multilib_src_configure() {
	civilight_curl_configure
	multilib_is_native_abi || return 0

	local libressl="\${T}/libressl"
	local private_curl="\${WORKDIR}/curl-cli-build"
	civilight_build_libressl "\${libressl}" || die "Building LibreSSL failed"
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
	local cli="${WORKDIR}/curl-cli-build/src/curl"
	civilight_check_crypto_linkage "${cli}"
	newbin "${cli}" curl
''');
  } else if (package == 'openssh') {
    replace('REQUIRED_USE="', 'REQUIRED_USE="ssl');
    replace('\tssl? ( >=dev-libs/openssl-1.1.1l-r1:0=[static-libs(+)] )\n', '');
    replace('\t\t-e "s:-lcrypto:\$(\${PKG_CONFIG} --libs openssl):"\n', '');
    replace(r'$(use_with ssl openssl)', '--with-openssl');
    replace(
      '\tif has_version "<dev-libs/openssl-4" ; then\n'
          '\t\t# bug #973058\n'
          '\t\tmyconf+=( \$(use_with ssl ssl-engine) )\n\tfi\n',
      '',
    );
    replace('src_configure() {\n', r'''
src_configure() {
	local libressl="${T}/libressl"
	civilight_build_libressl "${libressl}" || die "Building LibreSSL failed"
	append-cppflags "-I${libressl}/include"
	append-ldflags "-L${libressl}/lib" -Wl,--exclude-libs,libcrypto.a:libssl.a
''');
    replace('src_install() {\n', '''
src_install() {
	civilight_check_crypto_linkage ssh
	civilight_check_crypto_linkage sshd
	dodoc "\${WORKDIR}/$archive/COPYING"
''');
  } else if (package == 'wget') {
    replace('REQUIRED_USE="', 'REQUIRED_USE="ssl !gnutls');
    replace(
      '\t\t!gnutls? ( dev-libs/openssl:=[static-libs(-)] )\n',
      '\t\t!gnutls? ( app-misc/ca-certificates )\n',
    );
    replace(
      r'unpacker ${P}.tar.lz',
      'unpacker \${P}.tar.lz\n\tunpack $archive.tar.gz',
    );
    replace('DOCS=( AUTHORS', 'DOCS=( "\${WORKDIR}/$archive/COPYING" AUTHORS');
    replace('src_configure() {\n', r'''
src_configure() {
	local libressl="${T}/libressl"
	civilight_build_libressl "${libressl}" || die "Building LibreSSL failed"
	export OPENSSL_CFLAGS="-I${libressl}/include -DOPENSSL_NO_SSL3_METHOD"
	export OPENSSL_LIBS="${libressl}/lib/libssl.a ${libressl}/lib/libcrypto.a"
	append-ldflags -Wl,--exclude-libs,libcrypto.a:libssl.a
''');
    rendered += r'''

src_install() {
	civilight_check_crypto_linkage src/wget
	default
	dosym -r /etc/ssl/certs/ca-certificates.crt /etc/libressl/ssl/cert.pem
	dosym -r /etc/ssl/certs /etc/libressl/ssl/certs
}
''';
  } else if (package == 'libssh2') {
    replace(
      'REQUIRED_USE="?? ( gcrypt mbedtls )"',
      'REQUIRED_USE="!gcrypt !mbedtls"',
    );
    replace(
      '\t\t!mbedtls? (\n'
          '\t\t\t>=dev-libs/openssl-1.0.1h-r2:0=[\${MULTILIB_USEDEP}]\n'
          '\t\t)\n',
      '',
    );
    replace(
      'inherit cmake-multilib verify-sig',
      'inherit cmake-multilib flag-o-matic toolchain-funcs verify-sig',
    );
    rendered += r'''

src_prepare() {
	sed -i '/find_dependency(OpenSSL)/d' cmake/libssh2-config.cmake.in || die
	cmake_src_prepare
}
''';
    replace('multilib_src_configure() {\n', r'''
multilib_src_configure() {
	local libressl="${T}/libressl-${ABI}"
	civilight_build_libressl "${libressl}" || die "Building LibreSSL failed"
	append-ldflags -Wl,--exclude-libs,libcrypto.a:libssl.a
''');
    replace(
      '-DBUILD_SHARED_LIBS=ON',
      r'''
		-DOPENSSL_INCLUDE_DIR="${libressl}/include"
		-DOPENSSL_CRYPTO_LIBRARY="${libressl}/lib/libcrypto.a"
		-DOPENSSL_SSL_LIBRARY="${libressl}/lib/libssl.a"
		-DBUILD_SHARED_LIBS=ON'''
          .trimLeft(),
    );
    replace('multilib_src_install_all() {\n', '''
multilib_src_install() {
	civilight_check_crypto_linkage src/libssh2.so
	sed -i -e "s|[[:space:]]*-L\${T}/libressl-\${ABI}/lib||g" \\
		-e 's/[[:space:]]*-lcrypto\\b//g; s/[[:space:]]*-lssl\\b//g' \\
		-e '/^Requires.private:/s/\\b\\(openssl\\|libcrypto\\|libssl\\)\\b,\\?//g' \\
		-e '/^Requires.private:/s/,\$//' \\
		src/libssh2.pc || die
	cmake_src_install
}

multilib_src_install_all() {
	dodoc "\${WORKDIR}/$archive/COPYING"
''');
  }
  await run('cp', ['-a', '${upstream.path}/files', source.parent.path]);
  final distPrefix = 'DIST $package-${version.replaceFirst('_', '')}.tar.';
  final dist = (await File(
    '${upstream.path}/Manifest',
  ).readAsLines()).where((line) => line.startsWith(distPrefix)).toList();
  if (dist.length < 2) {
    throw BuildFailure('Missing Gentoo distfile hashes for $name.');
  }
  await File('${source.parent.path}/Manifest').writeAsString(
    '${dist.join('\n')}\nDIST $archive.tar.gz ${tls['size']} '
    'BLAKE2B ${tls['blake2b']} SHA512 ${tls['sha512']}\n',
  );
  return rendered;
}
