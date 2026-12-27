#!/usr/bin/env bash
# Makes the key set CI signs the Android APKs with. Run once, on your own computer; needs JDK 24 or later (ML-DSA).
#
#   .github/scripts/make-signing-keys.sh <new folder outside the repository>
#
# The folder gets develop-ci.p12 (the keys) and one file per GitHub secret, named after it.
#
# These keys belong to CI alone. Never link them to the key set that signed the releases up to 1.2.0 (no `apksigner
# rotate` from old to new): that set also signs other apps, a link holds for every one of them, and it travels inside
# each APK. A leaked CI key could then sign updates to all of those apps.
set -euo pipefail

dir=${1:?usage: make-signing-keys.sh <new folder outside the repository>}
[ ! -e "$dir" ] || { echo "$dir already exists; not touching it"; exit 1; }
if git -C "$(dirname "$dir")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "$dir is inside a git repository; choose a folder outside it"; exit 1
fi
command -v keytool >/dev/null || { echo "keytool (a JDK, 24 or later) is not on PATH"; exit 1; }

umask 077
mkdir "$dir"
export ANDROID_SIGNING_PASSWORD
ANDROID_SIGNING_PASSWORD=$(openssl rand -hex 32)

make() {
    local alias=$1; shift
    keytool -genkeypair -keystore "$dir/develop-ci.p12" -storetype PKCS12 -storepass:env ANDROID_SIGNING_PASSWORD \
        -alias "$alias" -dname "CN=Develop CI" -validity 10950 "$@"
}
make base -keyalg EC -groupname secp256r1            # Android 16 and older
make classical -keyalg EC -groupname secp384r1       # Android 17, hybrid: the classical half
make pqc -keyalg ML-DSA-87                           # Android 17, hybrid: the post-quantum half

base64 -w0 "$dir/develop-ci.p12" > "$dir/ANDROID_SIGNING_KEYS"
printf %s "$ANDROID_SIGNING_PASSWORD" > "$dir/ANDROID_SIGNING_PASSWORD"

cat <<EOF

Made $dir. Add two repository secrets (GitHub: Settings, Secrets and variables, Actions), each with the
contents of the file of the same name:

  ANDROID_SIGNING_KEYS
  ANDROID_SIGNING_PASSWORD

Then move the folder to offline storage. GitHub never shows a secret again, and without these keys no later APK can
update an installed one.
EOF
