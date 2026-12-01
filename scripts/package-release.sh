#!/bin/bash
# Local preview packaging only. This script never publishes or changes visibility.
set -euo pipefail
cd "$(dirname "$0")/.."
if test "${1:-}" != --no-build; then bash scripts/build.sh; fi
app="$PWD/dist/MakerGlance.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
test "$version" = "$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
test "$build" = "$(plutil -extract CFBundleVersion raw Resources/Info.plist)"
arch=$(lipo -archs "$app/Contents/MacOS/MakerGlance")
test "$arch" = arm64
codesign --verify --deep --strict "$app"
output="$PWD/dist/release-$version-build$build"
if test -e "$output"; then echo 'Output already exists; choose a new build instead of mixing release assets.' >&2; exit 1; fi
work=$(mktemp -d "$PWD/dist/.makerglance-package.XXXXXX")
mountpoint="$work/mounted"
mounted=no
cleanup() {
    if [ "$mounted" = yes ]; then
        hdiutil detach "$mountpoint" >/dev/null || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
staging="$work/staging"
package="$work/package"
verify_dir="$work/extracted"
mkdir "$staging" "$package" "$verify_dir"
ditto --norsrc --noextattr "$app" "$staging/MakerGlance.app"
python3 scripts/verify_release_app.py "$staging/MakerGlance.app" "$version" "$build"
zip_name="MakerGlance-$version-macos-arm64.zip"
dmg_name="MakerGlance-$version-macos-arm64.dmg"
ditto -c -k --norsrc --keepParent "$staging/MakerGlance.app" "$package/$zip_name"
cp LICENSE "$staging/LICENSE.txt"
cp docs/DOWNLOADS.md "$staging/Read Me.txt"
ln -s /Applications "$staging/Applications"
# APFS avoids legacy HFS+ FinderInfo metadata that breaks strict signing
# on the mounted bundle and an ordinary copy.
LC_ALL=C hdiutil create -fs APFS -volname MakerGlance -srcfolder "$staging" -format UDZO "$package/$dmg_name" > /dev/null
hdiutil verify "$package/$dmg_name" > /dev/null
(
 cd "$package"
 shasum -a 256 "$zip_name" "$dmg_name" > SHA256SUMS.txt
)
ditto -x -k "$package/$zip_name" "$verify_dir"
python3 scripts/verify_release_app.py "$verify_dir/MakerGlance.app" "$version" "$build"
cmp "$verify_dir/MakerGlance.app/Contents/MacOS/MakerGlance" "$app/Contents/MacOS/MakerGlance"
mkdir "$mountpoint"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$package/$dmg_name" > /dev/null
mounted=yes
test "$(readlink "$mountpoint/Applications")" = /Applications
cmp LICENSE "$mountpoint/LICENSE.txt"
cmp docs/DOWNLOADS.md "$mountpoint/Read Me.txt"
python3 scripts/verify_release_app.py "$mountpoint/MakerGlance.app" "$version" "$build"
ditto "$mountpoint/MakerGlance.app" "$work/MakerGlance.app"
python3 scripts/verify_release_app.py "$work/MakerGlance.app" "$version" "$build"
diff -qr "$verify_dir/MakerGlance.app" "$work/MakerGlance.app"
hdiutil detach "$mountpoint" > /dev/null
mounted=no
python3 - "$package" "$output" "$app/Contents/MacOS/MakerGlance" "$version" "$build" <<'PY'
import hashlib,json,subprocess,sys
from pathlib import Path
folder,destination,executable=map(Path,sys.argv[1:4])
version,build=sys.argv[4:]
commit=subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip()
tree=subprocess.check_output(['git','rev-parse','HEAD^{tree}'],text=True).strip()
assets={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in folder.iterdir() if p.suffix in ['.zip','.dmg']}
(folder/'BUILD.json').write_text(json.dumps(dict(version=version,build=build,architecture='arm64',minimumMacOS='14.0',signing='local ad-hoc',notarized=False,sourceCommit=commit,sourceTree=tree,executableSHA256=hashlib.sha256(executable.read_bytes()).hexdigest(),assets=assets),indent=2)+'\n')
folder.rename(destination)
print(f'Prepared {version} build {build}: Apple Silicon ZIP/DMG, checksums and build manifest. Nothing published.')
PY
