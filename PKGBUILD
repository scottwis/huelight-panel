# Maintainer: Scott Wisniewski
# Built by `make package` in the source tree; the Makefile supplies the
# version (see VERSION there) through PKGVER and PKGREL in the environment.
pkgname=huelight-panel
pkgver="${PKGVER:-0.0.0}"
pkgrel="${PKGREL:-1}"
pkgdesc="Omarchy shell panel for Philips Hue rooms: the view half of huelight"
arch=('any')
url="https://github.com/scottwis/huelight-panel"
# The daemon the panel talks to.
depends=('huelight>=0.2') # the daemon with the pair command
source=("$pkgname-$pkgver.tar.gz")
sha256sums=('SKIP')

package() {
  cd "$pkgname-$pkgver"
  # Omarchy's own plugin directory: the shell loads what is here at start.
  local dest="$pkgdir/usr/share/omarchy/shell/plugins/scott.huelight"
  install -Dm644 manifest.json Panel.qml Model.js -t "$dest"
  install -Dm644 i18n/*.json -t "$dest/i18n"
}
