#!/usr/bin/env bash
# Signs DevelopAndroid-<v>-unsigned.apk and DevelopCamera-<v>-unsigned.apk with CI's own key set, and checks the result.
#
#   sign-apks.sh <folder with the unsigned APKs> <output folder>
#
#   ANDROID_SIGNING_KEYS       the keystore, base64 (make-signing-keys.sh writes it)
#   ANDROID_SIGNING_PASSWORD   its password
#   APKSIGNER                  apksigner from build-tools 37.0.0 or later, on JDK 24 or later (ML-DSA)
#
# The signature is APK Signature Scheme v3.2, hybrid: ECDSA P-384 and ML-DSA-87 together on Android 17, and the v3.0
# signature of the `base` key for older versions (the camera runs from Android 14).
set -euo pipefail

in=${1:?usage: sign-apks.sh <in> <out>}
out=${2:?usage: sign-apks.sh <in> <out>}
apksigner=${APKSIGNER:-apksigner}
: "${ANDROID_SIGNING_KEYS:?is not set}" "${ANDROID_SIGNING_PASSWORD:?is not set}"
export ANDROID_SIGNING_PASSWORD

umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
keys=$work/keys.p12
printf %s "$ANDROID_SIGNING_KEYS" | base64 -d > "$keys" || { echo "ANDROID_SIGNING_KEYS is not valid base64"; exit 1; }
unset ANDROID_SIGNING_KEYS

key() { printf '%s\n' --ks "$keys" --ks-type PKCS12 --ks-key-alias "$1" --ks-pass env:ANDROID_SIGNING_PASSWORD; }
mapfile -t base < <(key base)
mapfile -t classical < <(key classical)
mapfile -t pqc < <(key pqc)

# Both hybrid keys descend from `base`, as the scheme requires. Made here from the keys: nothing more to store.
"$apksigner" rotate --out "$work/classical.lineage" --old-signer "${base[@]}" --new-signer "${classical[@]}"
"$apksigner" rotate --out "$work/pqc.lineage" --old-signer "${base[@]}" --new-signer "${pqc[@]}"

# The certificates every APK must end up with
for alias in base classical pqc; do
    keytool -exportcert -keystore "$keys" -storetype PKCS12 -storepass:env ANDROID_SIGNING_PASSWORD -alias "$alias" \
        2>/dev/null | sha256sum | cut -d' ' -f1
done > "$work/expected"

shopt -s nullglob
apks=("$in"/*-unsigned.apk)
[ ${#apks[@]} -eq 2 ] || { echo "expected the editor's and the camera's unsigned APK in $in, found ${#apks[@]}"; exit 1; }

mkdir -p "$out"
for apk in "${apks[@]}"; do
    name=$(basename "$apk" -unsigned.apk)-PQC-signed.apk
    signed=$work/$name
    "$apksigner" sign --hybrid-min-sdk-version 37 --v4-signing-enabled false \
        "${base[@]}" \
        --next-signer "${classical[@]}" --signer-lineage "$work/classical.lineage" --hybrid-signer-role classical \
        --next-signer "${pqc[@]}" --signer-lineage "$work/pqc.lineage" --hybrid-signer-role pqc \
        --in "$apk" --out "$signed"

    "$apksigner" verify -v --print-certs "$signed" > "$work/report"
    for scheme in v3 v3.2; do
        grep -q "^Verified using $scheme scheme .*: true$" "$work/report" || { cat "$work/report"; echo "$name: no $scheme signature"; exit 1; }
    done
    sed -n 's/.*certificate SHA-256 digest: //p' "$work/report" | sort > "$work/found"
    sort "$work/expected" | cmp -s - "$work/found" || { cat "$work/report"; echo "$name: not signed by exactly the three CI keys"; exit 1; }
    install -m 644 "$signed" "$out/$name"
    echo "$name: signed, v3 and v3.2 verified"
done

{
    echo "base       $(sed -n 1p "$work/expected")"
    echo "classical  $(sed -n 2p "$work/expected")"
    echo "pqc        $(sed -n 3p "$work/expected")"
} > "$out/signing-certs.txt"
chmod 644 "$out/signing-certs.txt"
cat "$out/signing-certs.txt"
