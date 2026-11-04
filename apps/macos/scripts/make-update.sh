#!/usr/bin/env bash
# Packs the app in dist/ into a signed update: <name>-<version>-macos.zip and appcast.xml, which installed apps read.
# Needs the private key in SPARKLE_PRIVATE_KEY. See "Automatic updates" in apps/macos/README.md.
set -euo pipefail
. "$(dirname "$0")/env.sh"
[[ -d "$bundle" ]] || { echo "build the app first: scripts/build-app.sh" >&2; exit 1; }
[[ -s "$update_key_file" ]] || { echo "no public key: run scripts/setup-update-key.sh" >&2; exit 1; }
[[ -n "${SPARKLE_PRIVATE_KEY:-}" ]] || { echo "SPARKLE_PRIVATE_KEY is not set" >&2; exit 1; }

base_url="${UPDATE_BASE_URL:-https://github.com/j-tap/meta-edit/releases/download/v$version}"
notes_url="${UPDATE_NOTES_URL:-https://github.com/j-tap/meta-edit/releases/tag/v$version}"
name="$app_name-$version-macos.zip"
zip="$dist/$name"
rm -f "$zip"
ditto -c -k --keepParent "$bundle" "$zip"

# Prints the attributes the enclosure needs: sparkle:edSignature and length.
attributes="$(printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sparkle_artifact/bin/sign_update" --ed-key-file - "$zip")"

cat > "$dist/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$app_name</title>
    <item>
      <title>$version</title>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(min_macos)</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>$notes_url</sparkle:fullReleaseNotesLink>
      <enclosure url="$base_url/$name" type="application/octet-stream" $attributes/>
    </item>
  </channel>
</rss>
XML
echo "Created $zip and appcast.xml"
