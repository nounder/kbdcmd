.PHONY: build build-cli install setup setup-regrant update clean reset-permissions signing-cert

build:
	./bundle.sh

signing-cert:
	./make-signing-cert.sh

build-cli:
	swift build -c release --product kbdcmd
	mkdir -p "$$HOME/bin"
	@set -eu; \
		staged=$$(mktemp "$$HOME/bin/.kbdcmd.XXXXXX"); \
		trap 'rm -f "$$staged"' EXIT; \
		install -m 755 .build/release/kbdcmd "$$staged"; \
		/usr/bin/codesign --force --sign - --identifier org.libred.kbdcmd.cli \
			--options runtime --timestamp=none --entitlements kbdcmd-cli.entitlements "$$staged"; \
		/usr/bin/codesign --verify --strict "$$staged"; \
		mv -f "$$staged" "$$HOME/bin/kbdcmd"

install: build
	./install.sh

setup: install
	open /Applications/Kbdcmd.app

# Register the replacement before tccutil looks it up by bundle ID.
setup-regrant: install
	@/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
		-f /Applications/Kbdcmd.app
	tccutil reset Accessibility org.libred.kbdcmd
	tccutil reset Microphone org.libred.kbdcmd
	tccutil reset ScreenCapture org.libred.kbdcmd
	open /Applications/Kbdcmd.app --args --request-accessibility

update:
	KBDCMD_REQUIRE_CERT=1 ./bundle.sh
	./install.sh --preserve-permissions
	open /Applications/Kbdcmd.app

clean:
	swift package clean
	rm -rf .build/

reset-permissions:
	tccutil reset Accessibility org.libred.kbdcmd

reset-mic-permission:
	tccutil reset Microphone org.libred.kbdcmd
