#!/usr/bin/env bash
# Builds the app bundle into apps/macos/dist. ARCHS=native builds only the host architecture (faster for development).
set -euo pipefail
. "$(dirname "$0")/env.sh"
archs="${ARCHS:-universal}"

"$scripts/build-taglib.sh"

cd "$app"
flags=(-c release)
if [[ "$archs" == "universal" ]]; then
  flags+=(--arch arm64 --arch x86_64)
fi
swift build "${flags[@]}"
bin="$(swift build "${flags[@]}" --show-bin-path)/$executable"

rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin" "$bundle/Contents/MacOS/$executable"
# Without a public key the app has no updates to offer. See "Automatic updates" in README.md.
update_key=""
[[ -f "$update_key_file" ]] && update_key="$(tr -d '[:space:]' < "$update_key_file")"
sed -e "s/__VERSION__/$version/g" -e "s/__MIN_MACOS__/$(min_macos)/g" -e "s|__UPDATE_PUBLIC_KEY__|$update_key|g" "$info_plist" > "$bundle/Contents/Info.plist"
printf 'APPL????' > "$bundle/Contents/PkgInfo"
# Interface strings live in the binary (Sources/MetaEdit/Localization); the .lproj folders tell macOS which
# languages the app speaks, so its own menus (Edit, Window, Services) follow the chosen language.
for lang in $(languages); do
  mkdir -p "$bundle/Contents/Resources/$lang.lproj"
  # The title of the file manager command is shown by macOS, so it is translated the way macOS expects.
  if [[ -f "$app/Resources/ServicesMenu/$lang.strings" ]]; then
    cp "$app/Resources/ServicesMenu/$lang.strings" "$bundle/Contents/Resources/$lang.lproj/ServicesMenu.strings"
  fi
done
if [[ -f "$app/Resources/$icon_file" ]]; then
  cp "$app/Resources/$icon_file" "$bundle/Contents/Resources/$icon_file"
fi
# Sparkle, the update library, is universal already. Nested code is signed first, the bundle last.
mkdir -p "$bundle/Contents/Frameworks"
ditto "$sparkle_artifact/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
cp "$sparkle_artifact/LICENSE" "$bundle/Contents/Resources/Sparkle-LICENSE"
codesign --force --deep --sign - "$bundle/Contents/Frameworks/Sparkle.framework"
codesign --force --sign - --identifier "$bundle_id" "$bundle"
echo "Built $bundle (version $version, $archs)"
