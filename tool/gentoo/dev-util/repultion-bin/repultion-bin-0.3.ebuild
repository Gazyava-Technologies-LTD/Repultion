EAPI=8

inherit desktop xdg

DESCRIPTION="Desktop client for Antigravity with an integrated editor and Git review"
HOMEPAGE="https://github.com/Gazyava-Technologies-LTD/Repultion"
SRC_URI="${HOMEPAGE}/releases/download/v${PV}/Repultion-linux-x64.tar.gz -> ${P}-linux-x64.tar.gz"
S="${WORKDIR}"

LICENSE="AGPL-3 Apache-2.0 BSD OFL-1.1"
SLOT="0"
KEYWORDS="-* ~amd64"
RESTRICT="mirror strip"

BDEPEND="dev-util/patchelf"
RDEPEND="
	app-accessibility/at-spi2-core:2
	app-arch/bzip2
	app-arch/tar
	dev-libs/glib:2
	dev-libs/wayland
	dev-vcs/git
	gui-apps/wl-clipboard
	media-libs/alsa-lib
	media-libs/fontconfig
	media-libs/harfbuzz
	media-libs/libepoxy
	media-libs/libglvnd
	media-libs/libpulse
	sys-libs/glibc
	virtual/zlib
	x11-libs/cairo[glib]
	x11-libs/gdk-pixbuf:2
	x11-libs/gtk+:3[X,wayland]
	x11-libs/libX11
	x11-libs/libXi
	x11-libs/pango
	x11-misc/xclip
	x11-misc/xdg-utils
"

QA_PREBUILT="opt/repultion/*"

src_prepare() {
	default

	# Flutter plugins in the release point to the CI runner's build tree.
	local plugin
	for plugin in lib/*_plugin.so ; do
		patchelf --set-rpath '$ORIGIN' "${plugin}" || die
	done
}

src_install() {
	insinto /opt/repultion
	doins -r data lib
	exeinto /opt/repultion
	doexe repultion
	dosym -r /opt/repultion/repultion /usr/bin/repultion

	newicon -s scalable "${FILESDIR}/repultion.svg" dev.gitveu.repultion.svg
	domenu "${FILESDIR}/dev.gitveu.repultion.desktop"
}
