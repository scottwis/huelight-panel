# Version: MAJOR and MINOR are set here; the rest comes from where the build
# runs. Bump them by editing these two lines.
MAJOR := 0
MINOR := 1

PKG  := huelight-panel
DIST := dist
SRC  := manifest.json Panel.qml Model.js README.md $(wildcard i18n/*.json)

# In GitHub Actions the version is MAJOR.MINOR.<run number>-<attempt>, and
# the package carries it as is: pkgver MAJOR.MINOR.<run>, pkgrel <attempt>.
# Locally it is <latest tag>-<user>-<short sha>, falling back to
# MAJOR.MINOR.0 before the first tag; pkgver may not hold hyphens, so there
# they become underscores and pkgrel is 1. Pass VERSION=... to override.
ifeq ($(GITHUB_ACTIONS),true)
  VERSION ?= $(MAJOR).$(MINOR).$(GITHUB_RUN_NUMBER)-$(GITHUB_RUN_ATTEMPT)
  PKGVER  := $(MAJOR).$(MINOR).$(GITHUB_RUN_NUMBER)
  PKGREL  := $(GITHUB_RUN_ATTEMPT)
else
  LATEST_TAG := $(patsubst v%,%,$(shell git describe --tags --abbrev=0 2>/dev/null))
  ifeq ($(LATEST_TAG),)
    LATEST_TAG := $(MAJOR).$(MINOR).0
  endif
  VERSION ?= $(LATEST_TAG)-$(shell id -un)-$(shell git rev-parse --short HEAD 2>/dev/null || echo nogit)
  PKGVER  := $(subst -,_,$(VERSION))
  PKGREL  := 1
endif
TARBALL := $(DIST)/src/$(PKG)-$(PKGVER).tar.gz

.PHONY: all test version clean package

all: test

# The JSON must parse; the QML is checked by the shell when it loads.
test:
	@for f in manifest.json i18n/*.json; do python3 -m json.tool "$$f" >/dev/null || exit 1; done
	@python3 -c 'import json; m=json.load(open("manifest.json")); assert m["id"]=="scott.huelight" and m["entryPoints"]["barWidget"]=="Panel.qml"'
	@grep -q 'moduleName: "scott.huelight"' Panel.qml
	@echo ok

version:
	@echo $(VERSION)

clean:
	rm -rf $(DIST)

# The Arch package: dist/huelight-panel-<pkgver>-<pkgrel>-any.pkg.tar.*.
# -d: the runtime dependency on huelight is not needed to build, and CI
# does not have it installed.
package: $(TARBALL) PKGBUILD
	mkdir -p $(DIST)/build
	cp PKGBUILD $(TARBALL) $(DIST)/build/
	cd $(DIST)/build && PKGVER=$(PKGVER) PKGREL=$(PKGREL) PKGDEST=$(abspath $(DIST)) makepkg -d -f --noconfirm --cleanbuild

$(TARBALL): $(SRC)
	mkdir -p $(dir $@)
	tar --transform 's,^,$(PKG)-$(PKGVER)/,' --sort=name --owner=0 --group=0 --mtime=@0 -czf $@ $(SRC)
