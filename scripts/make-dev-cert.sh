#!/bin/sh
# Creates a self-signed code-signing certificate named "Redframe Dev" in your login keychain.
#
# macOS ties the Screen Recording permission to an app's signature. With an ad-hoc signature,
# every rebuild looks like a new app, so macOS asks again. Signing each build with this one
# certificate keeps the permission. The certificate is only for this Mac; it cannot be used to
# distribute the app.
#
# Run it once. macOS can ask for your login password to add the certificate. Remove it later
# in Keychain Access (search for "Redframe Dev").
set -eu

name="Redframe Dev"
# The certificate made when the app was called Bloodshot works too.
if security find-identity -v -p codesigning | grep -q '"Bloodshot Dev"'; then
    echo "\"Bloodshot Dev\" already exists; scripts/bundle.sh uses it."
    exit 0
fi
if security find-identity -v -p codesigning | grep -q "\"$name\""; then
    echo "\"$name\" already exists."
    exit 0
fi

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

cat > "$dir/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $name
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$dir/cert.cnf" \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" >/dev/null 2>&1
# A random password protects the temporary bundle; macOS's importer needs one.
pass="$(openssl rand -hex 16)"
openssl pkcs12 -export -legacy -inkey "$dir/key.pem" -in "$dir/cert.pem" -name "$name" \
    -out "$dir/cert.p12" -passout "pass:$pass" >/dev/null 2>&1 \
    || openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -name "$name" \
        -out "$dir/cert.p12" -passout "pass:$pass"
security import "$dir/cert.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$pass" -T /usr/bin/codesign
# Trust the certificate for code signing only.
security add-trusted-cert -r trustRoot -p codeSign -k "$HOME/Library/Keychains/login.keychain-db" "$dir/cert.pem"

echo "Created \"$name\". Run scripts/bundle.sh to sign Redframe with it."
