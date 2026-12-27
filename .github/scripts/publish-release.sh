#!/usr/bin/env bash
# Records a release in git and publishes it.
#
#   publish-release.sh <version> <folder with the files>
#
# Runs in a full checkout of the commit that was built. The builds wrote the version into their own checkouts
# (release_version.py set); here the same change becomes the commit "Develop <version>", tagged develop-v<version>, so
# the tag is exactly the source of the files. The tag and main are pushed together or not at all. If main has moved on
# meanwhile, the tag stays on the built commit and main gets a copy of the version change.
#
# Safe to run again after a failure: a tag that is already pushed is used as it is, and a published release is never
# touched. Needs GH_TOKEN with contents: write.
set -euo pipefail

version=${1:?usage: publish-release.sh <version> <files>}
dist=$(cd "${2:?usage: publish-release.sh <version> <files>}" && pwd)
cd "$(dirname "$0")/../.."
tag=develop-v$version

files=("DevelopAndroid-$version-PQC-signed.apk" "DevelopCamera-$version-PQC-signed.apk"
       "Develop_${version}_amd64.deb" "develop_${version}_amd64.snap")
for f in "${files[@]}" signing-certs.txt; do
    [ -s "$dist/$f" ] || { echo "::error::$f is missing from the build"; exit 1; }
done

case "$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null || echo none)" in
    false) echo "::error::$tag is already published; not touching it"; exit 1 ;;
    true) gh release delete "$tag" --yes ;;    # left by an attempt that failed while uploading
esac

previous=$(git ls-remote --tags --refs origin 'develop-v*' | sed 's|.*refs/tags/||' | { grep -vxF "$tag" || true; } | sort -V | tail -1)

if [ -z "$(git ls-remote --tags origin "refs/tags/$tag")" ]; then
    git config user.name 'github-actions[bot]'
    git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    built=$(git rev-parse HEAD)
    python3 .github/scripts/release_version.py set "$version"
    git diff --quiet || git commit -qam "Develop $version"
    git tag "$tag"
    release=$(git rev-parse HEAD)

    pushed=
    for _ in 1 2 3; do
        git fetch -q origin main
        if [ "$(git rev-parse FETCH_HEAD)" = "$built" ]; then
            git checkout -q --detach "$release"
        else
            git checkout -q --detach FETCH_HEAD
            if [ "$release" != "$built" ] && ! git cherry-pick "$release"; then
                git cherry-pick --abort
                echo "::error::main changed the version while this was building; nothing was published. Run the release again."
                exit 1
            fi
        fi
        if git push --atomic origin HEAD:refs/heads/main "refs/tags/$tag"; then pushed=1; break; fi
        sleep 5
    done
    [ -n "$pushed" ] || { echo "::error::could not push $tag and main; nothing was published"; exit 1; }
fi

(cd "$dist" && sha256sum "${files[@]}" > SHA256SUMS)

notes=$(mktemp)
cat > "$notes" <<EOF
| File | For |
|---|---|
| \`${files[0]}\` | Develop for Android (Android 17, arm64) |
| \`${files[1]}\` | Develop Camera (Android, arm64) |
| \`${files[2]}\` | Linux (Ubuntu, Debian), 64-bit |
| \`${files[3]}\` | Linux, as a snap: \`sudo snap install --dangerous ./${files[3]}\` |

**Updating an Android app from 1.2.0 or older:** those releases were signed with a different key, so Android will not
install this one over them. Uninstall the old app first. For the editor, export your photographs before you do:
uninstalling deletes the ones you imported and their edits.

<details><summary>Checksums and signing certificates (SHA-256)</summary>

\`\`\`
$(cat "$dist/SHA256SUMS")
\`\`\`

The APKs are signed by the release build with its own keys:

\`\`\`
$(cat "$dist/signing-certs.txt")
\`\`\`

</details>

EOF

since=()
[ -z "$previous" ] || since=(--notes-start-tag "$previous")
(cd "$dist" && gh release create "$tag" "${files[@]}" SHA256SUMS --verify-tag --latest \
    --title "Develop $version" --notes-file "$notes" --generate-notes "${since[@]}")
echo "Published $tag"
