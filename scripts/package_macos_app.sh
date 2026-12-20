#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="PollyDB"
BUNDLE_ID="org.bullsoft.pollydb"
APP_VERSION="$(sed -n "s/^[[:space:]]*version:[[:space:]]*'\([^']*\)'.*/\1/p" v.mod | head -n 1)"
APP_VERSION="${APP_VERSION:-0.2.0}"

BUILD_DIR="$ROOT_DIR/build"
APP_DIR="$BUILD_DIR/${APP_NAME}.app"
STAGING_DIR="$BUILD_DIR/.${APP_NAME}.app.staging"
CONTENTS_DIR="$STAGING_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

ICON_SRC="$ROOT_DIR/cmd/pollyapp/assets/app_icon_1024.png"
ICON_ICNS="$ROOT_DIR/cmd/pollyapp/assets/${APP_NAME}.icns"
TRAY_ICON_SRC="$ROOT_DIR/cmd/pollyapp/assets/PollyTrayTemplate.png"

REBUILD_ALL=false
RELEASE_TAG=""
while (( $# )); do
	case "$1" in
		--rebuild-all) REBUILD_ALL=true; shift ;;
		--release-tag)
			RELEASE_TAG="${2:-}"
			if [[ ! "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
				echo 'Expected --release-tag vX.Y.Z' >&2; exit 1
			fi
			shift 2 ;;
		*) echo "Unknown argument: $1" >&2; exit 1 ;;
	esac
done

needs_rebuild() {
	local bin="$1"
	local src_dir="$2"
	if [[ "$REBUILD_ALL" == true || ! -x "$bin" ]]; then
		return 0
	fi
	if [[ -n "$(find "$src_dir" -type f -name '*.v' -newer "$bin" -print -quit)" ]]; then
		return 0
	fi
	return 1
}

echo "==> Building binaries (pollyapp, pollyd, polly)..."
if [[ -n "$RELEASE_TAG" ]]; then
	APP_VERSION="${RELEASE_TAG#v}"
	test -x "$BUILD_DIR/polly" && test -x "$BUILD_DIR/pollyd" || {
		echo 'Build the tagged polly and pollyd before packaging the desktop release.' >&2; exit 1;
	}
	v -cc cc run scripts/build.v pollyapp -cc cc -prod -d "pollyapp_version=$APP_VERSION" -cflags '-Wl,-headerpad_max_install_names'
else
	make pollyapp
	if needs_rebuild "$BUILD_DIR/pollyd" "$ROOT_DIR/cmd/pollyd"; then
		make pollyd
	fi
	if needs_rebuild "$BUILD_DIR/polly" "$ROOT_DIR/cmd/polly"; then
		make polly
	fi
fi

build_icns() {
	if [[ ! -f "$ICON_SRC" ]]; then
		echo "error: missing icon source $ICON_SRC" >&2
		exit 1
	fi
	if [[ -f "$ICON_ICNS" && "$ICON_ICNS" -nt "$ICON_SRC" ]]; then
		return
	fi
	echo "==> Generating ${APP_NAME}.icns from $ICON_SRC..."
	local tmp_iconset
	tmp_iconset="$(mktemp -d)/${APP_NAME}.iconset"
	mkdir -p "$tmp_iconset"
	trap 'rm -rf "$(dirname "$tmp_iconset")"' RETURN

	local specs=(
		"16 icon_16x16.png"
		"32 icon_16x16@2x.png"
		"32 icon_32x32.png"
		"64 icon_32x32@2x.png"
		"128 icon_128x128.png"
		"256 icon_128x128@2x.png"
		"256 icon_256x256.png"
		"512 icon_256x256@2x.png"
		"512 icon_512x512.png"
		"1024 icon_512x512@2x.png"
	)
	for spec in "${specs[@]}"; do
		local px="${spec%% *}"
		local name="${spec#* }"
		sips -z "$px" "$px" "$ICON_SRC" --out "$tmp_iconset/$name" >/dev/null
	done
	iconutil -c icns "$tmp_iconset" -o "$ICON_ICNS"
}

bundle_non_system_dylibs() {
	local target_bin="$1"
	local original="$2"
	local deps
	deps="$(otool -L -X "$original" | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//')"
	local own_id=""
	local dep
	if [[ "$target_bin" == *.dylib ]]; then
		own_id="$(otool -D -X "$original")"
	fi
	while IFS= read -r dep; do
		[[ -z "$dep" || "$dep" == "$own_id" ]] && continue
		local source="$dep"
		case "$dep" in
			/System/Library/*|/usr/lib/*) continue ;;
			@rpath/*) source="$ROOT_DIR/thirdparty/native/lib/${dep#@rpath/}" ;;
			@loader_path/*) source="$(dirname "$original")/${dep#@loader_path/}" ;;
			@executable_path/*) source="$BUILD_DIR/${dep#@executable_path/}" ;;
		esac
		if [[ ! -f "$source" ]]; then
			echo "Cannot bundle $dep (from $original)" >&2
			return 1
		fi
		local base
		base="$(basename "$dep")"
		local dest="$FRAMEWORKS_DIR/$base"
		if [[ ! -f "$dest" ]]; then
			cp -L "$source" "$dest"
			chmod 755 "$dest"
			install_name_tool -id "@loader_path/$base" "$dest"
			bundle_non_system_dylibs "$dest" "$source"
		fi
		local reference="@loader_path/../Frameworks/$base"
		if [[ "$target_bin" == *.dylib ]]; then reference="@loader_path/$base"; fi
		install_name_tool -change "$dep" "$reference" "$target_bin"
	done <<< "$deps"

	# All non-system dependencies now resolve through @loader_path.
	local rpaths rpath
	rpaths="$(otool -l "$target_bin" | awk '/cmd LC_RPATH$/ { pending=1; next } pending && /path / { sub(/^.*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print; pending=0 }')"
	while IFS= read -r rpath; do
		if [[ -n "$rpath" ]]; then install_name_tool -delete_rpath "$rpath" "$target_bin"; fi
	done <<< "$rpaths"
}

build_icns

echo "==> Assembling $APP_DIR (version $APP_VERSION)..."
rm -rf "$STAGING_DIR"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$BUILD_DIR/pollyapp" "$MACOS_DIR/$APP_NAME"
cp "$BUILD_DIR/pollyd" "$MACOS_DIR/pollyd"
cp "$BUILD_DIR/polly" "$MACOS_DIR/polly"
chmod 755 "$MACOS_DIR/$APP_NAME" "$MACOS_DIR/pollyd" "$MACOS_DIR/polly"

cp "$ICON_ICNS" "$RESOURCES_DIR/${APP_NAME}.icns"
if [[ -n "$RELEASE_TAG" && -d "$BUILD_DIR/release-notices" ]]; then
	cp -R "$BUILD_DIR/release-notices" "$RESOURCES_DIR/licenses"
fi
if [[ -f "$TRAY_ICON_SRC" ]]; then
	cp "$TRAY_ICON_SRC" "$RESOURCES_DIR/PollyTrayTemplate.png"
fi
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${APP_NAME}</string>
	<key>CFBundleIconFile</key>
	<string>${APP_NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${APP_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${APP_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${APP_VERSION}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>12.0</string>
	<key>NSAppleEventsUsageDescription</key>
	<string>PollyDB 需要调用 Terminal.app 以通过 psql 连接选中的数据库。</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Copyright © BullSoft. All rights reserved.</string>
</dict>
</plist>
EOF

echo "==> Bundling non-system dynamic libraries..."
bundle_non_system_dylibs "$MACOS_DIR/$APP_NAME" "$BUILD_DIR/pollyapp"
bundle_non_system_dylibs "$MACOS_DIR/pollyd" "$BUILD_DIR/pollyd"
bundle_non_system_dylibs "$MACOS_DIR/polly" "$BUILD_DIR/polly"

echo "==> Ad-hoc code signing (inside-out)..."
if compgen -G "$FRAMEWORKS_DIR/*.dylib" >/dev/null; then
	for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
		codesign --force --sign - --timestamp=none "$dylib"
	done
fi
codesign --force --sign - --timestamp=none --identifier "${BUNDLE_ID}.pollyd" "$MACOS_DIR/pollyd"
codesign --force --sign - --timestamp=none --identifier "${BUNDLE_ID}.polly" "$MACOS_DIR/polly"
codesign --force --sign - --timestamp=none --identifier "${BUNDLE_ID}" "$STAGING_DIR"

echo "==> Verifying bundled binaries & code signature..."
test -x "$MACOS_DIR/$APP_NAME"
test -x "$MACOS_DIR/pollyd"
test -x "$MACOS_DIR/polly"
test -f "$RESOURCES_DIR/PollyTrayTemplate.png"
codesign --verify --deep --strict --verbose=2 "$STAGING_DIR"
python3 scripts/verify_macos_app.py "$STAGING_DIR" --links-only

rm -rf "$APP_DIR"
mv "$STAGING_DIR" "$APP_DIR"

echo ""
echo "Done: $APP_DIR (bundled: PollyDB, pollyd, polly)"
echo "Open with: open \"$APP_DIR\""

if [[ -n "$RELEASE_TAG" ]]; then
	mkdir -p dist
	ZIP_PATH="$ROOT_DIR/dist/pollydb-desktop-${RELEASE_TAG}-macos-$(uname -m).zip"
	VERIFY_DIR="$(mktemp -d)"
	trap 'rm -rf "$VERIFY_DIR"' EXIT

	# ditto preserves the app bundle and its executable modes.
	ditto -c -k --keepParent "$APP_DIR" "$VERIFY_DIR/desktop.zip"
	ditto -x -k "$VERIFY_DIR/desktop.zip" "$VERIFY_DIR/extracted"
	EXTRACTED="$VERIFY_DIR/extracted/$APP_NAME.app"
	codesign --verify --deep --strict "$EXTRACTED"
	test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$EXTRACTED/Contents/Info.plist")" = "$APP_VERSION"
	DAEMON_VERSION="$(cd "$VERIFY_DIR" && "$EXTRACTED/Contents/MacOS/pollyd" --version)"
	test "$DAEMON_VERSION" = "pollyd $APP_VERSION" || {
		echo "Unexpected bundled daemon version: $DAEMON_VERSION" >&2
		exit 1
	}
	python3 scripts/verify_macos_app.py "$EXTRACTED"
	mv "$VERIFY_DIR/desktop.zip" "$ZIP_PATH"
	echo "Zip: $ZIP_PATH"
fi
