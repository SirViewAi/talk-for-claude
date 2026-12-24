#!/bin/zsh
# Builds build/Jarvis.app. With --run it also starts it.
set -euo pipefail
cd "${0:a:h}/.."

# macOS ties the microphone, screen and accessibility permissions to the app's signature. An unsigned
# build would look like a new app every time and lose them, so this makes a certificate that never leaves
# this folder and signs every build with it. Deleting .signing only means granting the permissions again.
keychain="$PWD/.signing/jarvis.keychain-db"
identity="Jarvis Local Signing"
# The password is written last, so its absence means there is no finished certificate yet.
if [[ ! -f .signing/password ]]; then
  mkdir -p .signing
  chmod 700 .signing
  if [[ -f "$keychain" ]]; then security delete-keychain "$keychain"; fi
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  password=$(/usr/bin/openssl rand -hex 24)
  cat > "$work/certificate.cnf" <<CONFIG
[req]
distinguished_name = name
x509_extensions = usage
prompt = no
[name]
CN = $identity
[usage]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG
  # The system's own openssl: newer ones write a format that `security` can't read.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/certificate.cnf" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/certificate.pem" \
    -out "$work/identity.p12" -passout "pass:$password" -name "$identity"
  security create-keychain -p "$password" "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null 2>&1
  (umask 077; print -r -- "$password" > .signing/password)
fi

swift build -c release --product Jarvis

app="build/Jarvis.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Jarvis" "$app/Contents/MacOS/Jarvis"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

security unlock-keychain -p "$(<.signing/password)" "$keychain"
codesign --force --keychain "$keychain" --sign "$identity" --options runtime \
  --entitlements Resources/Jarvis.entitlements "$app"
codesign --verify --strict "$app"
print "Hazır: $app"

if [[ "${1:-}" == "--run" ]]; then open "$app"; fi
