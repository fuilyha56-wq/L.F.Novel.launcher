#!/bin/bash
# bash scripts/sign_macos_release.sh '/path/to/Love for NAI.app'
# Run ONLY in a protected signing step on an isolated macOS runner. Finish
# bundle edits first. Archive the app for distribution only after this exits 0.
set +x +v +a
set -euo pipefail
umask 077
unset CDPATH
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C

die() { printf 'macOS release: %s\n' "$1" >&2; exit 1; }
[[ $# == 1 ]] || die 'Expected one application path.'
# Never pass signing secrets to subprocesses by default. Do not print values,
# identity lists or Apple responses (including errors).
for var in MACOS_CERTIFICATE_BASE64 MACOS_CERTIFICATE_PASSWORD \
           MACOS_NOTARIZATION_APPLE_ID MACOS_NOTARIZATION_TEAM_ID MACOS_NOTARIZATION_PASSWORD; do
  [[ -n ${!var:-} ]] || die "Missing $var."
  export -n "$var"
done
[[ $MACOS_NOTARIZATION_TEAM_ID =~ ^[A-Z0-9]{10}$ ]] || die 'Invalid Apple team ID.'
[[ $(uname -s) == Darwin ]] || die 'A macOS runner is required.'
[[ -d $1 && ! -L $1 ]] || die 'Expected a real application directory.'
app=$(cd -- "$1" && pwd -P)
root=$(cd "$(dirname "$0")/.." && pwd -P)
entitlements="$root/macos/Runner/Release.entitlements"
cli="$app/Contents/MacOS/nai_launcher_mcp"
[[ $app == *.app && -f $entitlements && -f $cli && -x $cli && ! -L $cli ]] || die 'Incomplete release bundle.'
main=$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")
[[ -n $main && $main != */* && $main != nai_launcher_mcp ]] || die 'Invalid launcher executable name.'
launcher="$app/Contents/MacOS/$main"
[[ -f $launcher && -x $launcher && ! -L $launcher ]] || die 'Missing launcher executable.'
for binary in "$launcher" "$cli"; do
  xcrun lipo "$binary" -verify_arch arm64 x86_64 || die 'Both launcher and MCP must be universal.'
done
xcrun --find notarytool >/dev/null
xcrun --find stapler >/dev/null

# Only the release application gets the checked-in permissions. Refuse debug
# entitlements and links that could direct signing outside the application.
python3 -I - "$app" "$entitlements" <<'PY'
import os, pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1])
with open(sys.argv[2], 'rb') as f:
    ent = plistlib.load(f)
if ent.get('com.apple.security.network.client') is not True or ent.get('com.apple.security.get-task-allow'):
    sys.exit('Unexpected release entitlements.')
for directory, dirs, files in os.walk(app):
    for name in dirs + files:
        path = pathlib.Path(directory) / name
        if path.is_symlink() and app not in path.resolve(strict=True).parents:
            sys.exit('External bundle symlink.')
PY

mkdir -p "$root/tool/.tmp"
work=$(mktemp -d "$root/tool/.tmp/macos-sign.XXXXXXXX")
keychain="$work/release.keychain-db"
cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  set +e
  if [[ -e $keychain ]]; then
    security delete-keychain "$keychain" >/dev/null 2>&1 || rc=1
  fi
  rm -rf "$work" || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# No default-keychain or search-list replacement. Always name this one
# explicitly. Only a fresh ephemeral unlock value is used by security(1).
unlock=$(openssl rand -hex 32)
security create-keychain -p "$unlock" "$keychain" >/dev/null 2>&1 || die 'Keychain creation failed.'
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$unlock" "$keychain" >/dev/null 2>&1 || die 'Keychain unlock failed.'

# Import the PKCS#12 in memory with Security.framework. Unlike `security
# import -P ...`, neither the certificate nor its password appears in argv.
cat > "$work/import.swift" <<'SWIFT'
import Foundation
import Security
let fields = [UInt8](FileHandle.standardInput.readDataToEndOfFile()).split(separator: 0, maxSplits: 1)
guard fields.count == 2, let password = String(data: Data(fields[0]), encoding: .utf8),
      let blob = Data(base64Encoded: Data(fields[1]), options: .ignoreUnknownCharacters), !blob.isEmpty else { exit(1) }
var keychain: SecKeychain?
var trusted: SecTrustedApplication?
var access: SecAccess?
guard SecKeychainOpen(CommandLine.arguments[1], &keychain) == errSecSuccess, let kc = keychain,
      SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &trusted) == errSecSuccess, let signer = trusted,
      SecAccessCreate("LFN release" as CFString, [signer] as CFArray, &access) == errSecSuccess, let acl = access else { exit(2) }
let options: [String: Any] = [kSecImportExportKeychain as String: kc,
                              kSecImportExportAccess as String: acl,
                              kSecImportExportPassphrase as String: password]
var imported: CFArray?
guard SecPKCS12Import(blob as CFData, options as CFDictionary, &imported) == errSecSuccess else { exit(3) }
SWIFT
printf '%s\0%s' "$MACOS_CERTIFICATE_PASSWORD" "$MACOS_CERTIFICATE_BASE64" |
  xcrun swift "$work/import.swift" "$keychain" >/dev/null 2>&1 || die 'Developer ID PKCS#12 import failed.'
unset MACOS_CERTIFICATE_PASSWORD MACOS_CERTIFICATE_BASE64
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$unlock" "$keychain" >/dev/null 2>&1 \
  || die 'Failed to authorize codesign.'
unset unlock
identity=$(security find-identity -v -p codesigning "$keychain" 2>/dev/null |
  awk -v team="$MACOS_NOTARIZATION_TEAM_ID" 'index($0,"\"Developer ID Application: ") && index($0,"(" team ")\"") {print $2}')
[[ $identity =~ ^[[:xdigit:]]{40}$ ]] || die 'Expected exactly one valid Developer ID Application identity matching the team.'

sign() {
  local metadata
  codesign --force --timestamp --options runtime --keychain "$keychain" --sign "$identity" "$@" >/dev/null 2>&1 \
    || die 'Developer ID signing failed.'
  metadata=$(codesign --display --verbose=4 "${!#}" 2>&1) || die 'Signature inspection failed.'
  [[ $metadata == *"TeamIdentifier=$MACOS_NOTARIZATION_TEAM_ID"* && $metadata == *'Timestamp='* &&
     $metadata == *'(runtime)'* ]] || die 'Expected a timestamped hardened signature from the selected team.'
}
# Sign inside-out; --deep is for verification, not for signing everything
# with the main process's entitlements. Never follow framework symlinks.
find "$app/Contents/Frameworks" -depth \( -type d -name '*.framework' -o \
  -type f \( -name '*.dylib' -o -name '*.so' \) \) -print0 > "$work/nested"
while IFS= read -r -d '' component; do
  sign "$component"
done < "$work/nested"
sign "$cli"
sign --entitlements "$entitlements" "$app"
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$MACOS_NOTARIZATION_TEAM_ID\""
verify() {
  codesign --verify --deep --strict --all-architectures --test-requirement "=$requirement" "$app" >/dev/null 2>&1 \
    || die 'Strict Developer ID verification failed.'
}
verify
codesign --display --entitlements - --xml "$app" > "$work/actual.plist" 2>/dev/null
python3 -I - "$entitlements" "$work/actual.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as expected, open(sys.argv[2], 'rb') as actual:
    if plistlib.load(expected) != plistlib.load(actual):
        sys.exit('Signed entitlements do not match release entitlements.')
PY

# Feed the app-specific password only to notarytool's hidden prompt. Do not
# put it in a CLI flag, a file or the environment of the notarization tools.
# Keep the profile and its password in the short-lived signing keychain.
printf '%s' "$MACOS_NOTARIZATION_PASSWORD" | python3 -I - "$keychain" \
  "$MACOS_NOTARIZATION_APPLE_ID" "$MACOS_NOTARIZATION_TEAM_ID" 3<&0 <<'PY'
import os, pty, re, select, signal, sys, time
with os.fdopen(3, 'rb') as pipe:
    password = pipe.read()
if not password or any(char in password for char in (b'\r', b'\n')):
    sys.exit('Invalid app-specific password format.')
pid, fd = pty.fork()
if pid == 0:
    os.execv('/usr/bin/xcrun', ['xcrun', 'notarytool', 'store-credentials', 'lfn-release',
                              '--keychain', sys.argv[1], '--apple-id', sys.argv[2], '--team-id', sys.argv[3]])
end = time.monotonic() + 120
output = b''
sent = False
try:
    while True:
        left = end - time.monotonic()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            os.kill(pid, signal.SIGKILL)
            break
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        output = (output + data)[-2048:]
        if not sent and re.search(rb'password[^\r\n]*:\s*$', output, re.I):
            os.write(fd, password + b'\n')
            sent = True
finally:
    os.close(fd)
    _, status = os.waitpid(pid, 0)
if not sent or status != 0:
    sys.exit('Notarization credential validation failed.')
PY
unset MACOS_NOTARIZATION_PASSWORD MACOS_NOTARIZATION_APPLE_ID MACOS_NOTARIZATION_TEAM_ID

ditto -c -k --sequesterRsrc --keepParent "$app" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" --keychain "$keychain" --keychain-profile lfn-release \
  --wait --timeout 30m --output-format json > "$work/result.json" 2>/dev/null || die 'Notary submission failed or timed out.'
status=$(plutil -extract status raw "$work/result.json")
[[ $status == Accepted ]] || die 'Apple did not accept the submission.'
xcrun stapler staple "$app" >/dev/null 2>&1 || die 'Stapling failed.'
xcrun stapler validate "$app" >/dev/null 2>&1 || die 'Ticket verification failed.'
verify
spctl --assess --type execute "$app" >/dev/null 2>&1 || die 'Gatekeeper assessment failed.'
printf '%s\n' 'Universal macOS application signed, notarized, stapled and verified.'
