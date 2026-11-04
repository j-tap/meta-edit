#!/usr/bin/env bash
# Once per project: creates the update signing keys in the login keychain and writes the public key for the app.
# The private key stays in the keychain until you export it below. It never goes into the repository.
set -euo pipefail
. "$(dirname "$0")/env.sh"
tools="$sparkle_artifact/bin"
[[ -x "$tools/generate_keys" ]] || { echo "run first, in apps/macos: swift package resolve" >&2; exit 1; }
"$tools/generate_keys"
"$tools/generate_keys" -p > "$update_key_file"
echo
echo "Wrote $update_key_file. Commit it."
echo
echo "Now give the private key to GitHub and back it up:"
echo "  $tools/generate_keys -x /tmp/metaedit-update-key"
echo "  gh secret set SPARKLE_PRIVATE_KEY --repo j-tap/meta-edit < /tmp/metaedit-update-key"
echo "  (save the file in your password manager, then delete it)"
