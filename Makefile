# Builds PrintGlance.app. `make install` copies it to ~/Applications.
# `make test` runs the Swift suite and the Python feed's suite; neither exercises Gatekeeper or
# the real menu bar. docs/TESTING.md has the manual checks.
#
# `make app` and `make zip` sign ad-hoc. Releases are signed and notarized on the owner's Mac, not in CI.
# release.yml builds an ad-hoc zip and leaves the release a draft. `make sign-release TAG=vX.Y.Z` signs
# that app with the Developer ID, notarizes it, checks Gatekeeper accepts it, signs the zip with the
# update key so the app will install it, uploads both, and publishes. `make notarize` signs, notarizes,
# and checks a local build the same way, and publishes nothing.
#
# One-time setup on that Mac, all kept in its login Keychain: the "Developer ID Application" certificate,
# `xcrun notarytool store-credentials PrintGlance` for the notary profile, and `make update-key` for the
# update key (its public key goes in AppUpdate.signingKey). If codesign finds more than one Developer ID,
# pass DEVELOPER_ID="Developer ID Application: …"; NOTARY_PROFILE=<name> picks another profile.

export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer

APP_NAME := PrintGlance
PREFIX   := $(HOME)/Applications
BUILD    := .build/release/$(APP_NAME)
APP      := dist/$(APP_NAME).app
ZIP      := dist/$(APP_NAME).zip
ICNS     := dist/AppIcon.icns
SIGN_ID  ?= -
# Releases only. codesign takes the certificate whose name contains it.
DEVELOPER_ID   ?= Developer ID Application
NOTARY_PROFILE ?= PrintGlance
# The feed's tests use the repo venv (paho-mqtt) when it exists; without paho two of them skip.
PYTHON   := $(if $(wildcard .venv/bin/python),.venv/bin/python,python3)

# Notarization needs the hardened runtime and a secure timestamp; ad-hoc builds get neither.
SIGN_FLAGS  := $(if $(filter-out -,$(SIGN_ID)),--options runtime --timestamp)

# The public key the app trusts, read from the source so a release can't be signed with another key.
UPDATE_KEY = $(shell sed -n 's/.*static let signingKey = "\(.*\)".*/\1/p' Sources/PrintGlance/AppUpdate.swift)

.PHONY: test release app zip notarize install clean icon update-key sign-release

test:
	swift test
	$(PYTHON) -m unittest discover -s Tests/Feed

release:
	swift build -c release

icon: $(ICNS)

$(ICNS): scripts/render-appicon.swift
	mkdir -p dist
	swift scripts/render-appicon.swift $(ICNS)
	test -f $(ICNS)

app: release $(ICNS)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BUILD) $(APP)/Contents/MacOS/$(APP_NAME)
	cp Info.plist $(APP)/Contents/Info.plist
	printf 'APPL????' > $(APP)/Contents/PkgInfo
	cp $(ICNS) $(APP)/Contents/Resources/AppIcon.icns
	test -f $(APP)/Contents/Resources/AppIcon.icns
	codesign --force -s "$(SIGN_ID)" $(SIGN_FLAGS) $(APP)

zip: app
	rm -f $(ZIP)
	ditto -c -k --keepParent $(APP) $(ZIP)

# $(call notarize-app,<app>,<dir>) signs the app with the Developer ID, notarizes and staples it,
# and leaves <dir>/PrintGlance.zip. notarytool can exit 0 for a rejected submission, so check its
# status and print Apple's log. Stapling can fail for a short while after acceptance, so it retries.
# Then zip again so the download carries the ticket, and prove Gatekeeper accepts a fresh copy
# from that zip as notarized.
# The zips leave out extended attributes: ditto would store this Mac's as ._ files, which break the
# app's signature for anyone who extracts the download with plain unzip.
define notarize-app
codesign --force --options runtime --timestamp -s "$(DEVELOPER_ID)" $(1)
rm -f $(2)/$(APP_NAME).zip
ditto -c -k --norsrc --noextattr --keepParent $(1) $(2)/$(APP_NAME).zip
xcrun notarytool submit $(2)/$(APP_NAME).zip --wait --timeout 1h --output-format json --keychain-profile "$(NOTARY_PROFILE)" > $(2)/notary.json
@status=$$(plutil -extract status raw -o - $(2)/notary.json); \
if [ "$$status" != Accepted ]; then \
  echo "Notarization: $$status" >&2; \
  xcrun notarytool log "$$(plutil -extract id raw -o - $(2)/notary.json)" --keychain-profile "$(NOTARY_PROFILE)" >&2; \
  exit 1; \
fi
@for i in 1 2 3 4 5; do xcrun stapler staple $(1) && exit 0; sleep 20; done; exit 1
rm -f $(2)/$(APP_NAME).zip
ditto -c -k --norsrc --noextattr --keepParent $(1) $(2)/$(APP_NAME).zip
rm -rf $(2)/check
ditto -x -k $(2)/$(APP_NAME).zip $(2)/check
xcrun stapler validate $(2)/check/$(APP_NAME).app
spctl -a -vv $(2)/check/$(APP_NAME).app 2>&1 | tee $(2)/spctl.txt
grep -q ": accepted" $(2)/spctl.txt
grep -q "source=Notarized Developer ID" $(2)/spctl.txt
endef

# A release's signing on a local build, as a dry run: leaves a notarized dist/PrintGlance.zip and
# publishes nothing.
notarize: app
	$(call notarize-app,$(APP),dist)

install: app
	-pkill -x $(APP_NAME)
	mkdir -p $(PREFIX)
	rm -rf $(PREFIX)/$(APP_NAME).app
	cp -R $(APP) $(PREFIX)/$(APP_NAME).app
	@if [ -f .env ]; then \
	  set -a; . ./.env; set +a; \
	  defaults delete local.PrintGlance printers >/dev/null 2>&1 || true; \
	  defaults delete local.PrintGlance printerFocusId >/dev/null 2>&1 || true; \
	  [ -n "$$BAMBU_IP" ] && defaults write local.PrintGlance printerIP "$$BAMBU_IP"; \
	  [ -n "$$BAMBU_SERIAL" ] && defaults write local.PrintGlance printerSerial "$$BAMBU_SERIAL"; \
	  [ -n "$$BAMBU_ACCESS_CODE" ] && defaults write local.PrintGlance printerAccessCode "$$BAMBU_ACCESS_CODE"; \
	  [ -n "$$BAMBU_NAME" ] && defaults write local.PrintGlance printerName "$$BAMBU_NAME"; \
	fi
	open $(PREFIX)/$(APP_NAME).app

update-key:
	swift scripts/release-signature.swift new

# Downloads the draft's ad-hoc zip and checks it holds the tagged version. Signs the app with the
# Developer ID, notarizes it, and checks Gatekeeper accepts the new zip. Signs that zip with the
# update key, replaces the draft's zip, attaches PrintGlance.zip.sig, and publishes. Any failure
# stops before the upload: there is no ad-hoc fallback.
sign-release:
	@test -n "$(TAG)" || { echo "Usage: make sign-release TAG=vX.Y.Z" >&2; exit 1; }
	rm -rf dist/sign-release
	mkdir -p dist/sign-release
	gh release download $(TAG) --pattern PrintGlance.zip --dir dist/sign-release
	ditto -x -k dist/sign-release/PrintGlance.zip dist/sign-release/unpacked
	@version=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' dist/sign-release/unpacked/PrintGlance.app/Contents/Info.plist); \
	if [ "v$$version" != "$(TAG)" ]; then echo "The zip is v$$version, not $(TAG)" >&2; exit 1; fi
	$(call notarize-app,dist/sign-release/unpacked/$(APP_NAME).app,dist/sign-release)
	swift scripts/release-signature.swift sign dist/sign-release/PrintGlance.zip "$(UPDATE_KEY)" > dist/sign-release/PrintGlance.zip.sig
	gh release upload $(TAG) dist/sign-release/PrintGlance.zip dist/sign-release/PrintGlance.zip.sig --clobber
	gh release edit $(TAG) --draft=false

clean:
	rm -rf .build dist
