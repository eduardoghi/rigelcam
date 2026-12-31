#!/usr/bin/env bash
# Makes Rigelcam.app, which runs without Qt, GStreamer or Homebrew installed, and puts it in a dmg.
# The Qt and GStreamer are those of Homebrew, so the app needs the macOS they were built for or a
# newer one.
#
# Usage: packaging/macos/bundle.sh <executable> <notices of the crates> <output.dmg>
set -euo pipefail

executable=$1
crate_notices=$2
dmg=$3
root=$(cd "$(dirname "$0")/../.." && pwd)
brew=$(brew --prefix)
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$root/crates/rigelcam-app/Cargo.toml" | head -1)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/dmg/Rigelcam.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/PlugIns/gstreamer"
cp "$executable" "$contents/MacOS/rigelcam"

iconset="$work/rigelcam.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$root/assets/branding/png/rigelcam-512.png" \
        --out "$iconset/icon_${size}x$size.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) "$root/assets/branding/png/rigelcam-512.png" \
        --out "$iconset/icon_${size}x$size@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$contents/Resources/rigelcam.icns"

# A plugin that is missing here shows up as an element the app reports at startup.
plugins=(app applemedia coreelements isomp4 rtp rtpmanager rtsp tcp udp videoparsersbad)
extra=()
for plugin in "${plugins[@]}"; do
    cp "$brew/opt/gstreamer/lib/gstreamer-1.0/libgst$plugin.dylib" "$contents/PlugIns/gstreamer/"
    extra+=("-executable=$contents/PlugIns/gstreamer/libgst$plugin.dylib")
done
chmod -R u+w "$app"

# Copies Qt, its plugins and QML modules, and the libraries everything links to.
"$brew/opt/qtbase/bin/macdeployqt" "$app" -qmldir="$root/crates/rigelcam-app/qml" \
    -libpath="$brew/lib" -libpath="$brew/opt/qtsvg/lib" "${extra[@]}"

# The search paths of the build would find the libraries in Homebrew before those of the app.
while IFS= read -r -d '' file; do
    [[ $(file -b "$file") == *Mach-O* ]] || continue
    otool -l "$file" | awk '$1 == "path" { print $2 }' |
        { grep -E "^($brew|/usr/local)(/|$)" || true; } | sort -u |
        while read -r rpath; do install_name_tool -delete_rpath "$rpath" "$file"; done
done < <(find "$app" -type f -print0)

# A link left pointing into Homebrew, or to a library that wasn't copied, would only fail on a Mac
# without it.
outside=0
while IFS= read -r -d '' file; do
    [[ $(file -b "$file") == *Mach-O* ]] || continue
    links=$(otool -L "$file" | tail -n +2 | awk '{print $1}' | grep -E "^($brew|/usr/local)/" || true)
    # The first line of a library is its own name, which nothing loads it by.
    own=$(otool -D "$file" | tail -n +2)
    links=$(echo "$links" | grep -vxF "${own:-none}" || true)
    if [ -n "$links" ]; then
        echo "$file still links outside the app:" >&2
        echo "$links" >&2
        outside=1
    fi
    for link in $(otool -L "$file" | tail -n +2 | awk '{print $1}' | grep '^@rpath/' || true); do
        if [ ! -e "$contents/Frameworks/${link#@rpath/}" ]; then
            echo "$file needs $link, which isn't in the app" >&2
            outside=1
        fi
    done
done < <(find "$app" -type f -print0)
[ "$outside" = 0 ]

minimum=$(find "$app" -type f \( -name '*.dylib' -o -perm -u+x \) -exec otool -l {} + 2>/dev/null |
    awk '$1 == "minos" { print $2 }' | sort -V | tail -1)
sed -e "s/@VERSION@/$version/" -e "s/@MINIMUM@/$minimum/" "$root/packaging/macos/Info.plist" \
    >"$contents/Info.plist"

licenses="$contents/Resources/licenses"
mkdir -p "$licenses/homebrew"
cp "$root/LICENSE" "$root/packaging/macos/THIRD-PARTY.txt" "$contents/Resources/"
cp "$root"/packaging/windows/licenses/{GPL-3.0,LGPL-2.1,LGPL-3.0}.txt "$licenses/"
cp "$crate_notices" "$licenses/Rust-crates.txt"
# The notices of each Homebrew package a library of the app came from.
find "$app" -type f -name '*.dylib' -exec basename {} \; >"$work/libraries"
find "$contents/Frameworks" -maxdepth 1 -name '*.framework' -exec basename {} .framework \; >>"$work/libraries"
for package in "$brew"/opt/*; do
    folder=$(cd "$package" && pwd -P)
    if find "$folder/lib" \( -name '*.dylib' -o -name '*.framework' \) -exec basename {} \; 2>/dev/null |
        sed 's/\.framework$//' | grep -xFf "$work/libraries" >/dev/null; then
        target="$licenses/homebrew/$(basename "$(dirname "$folder")")-$(basename "$folder")"
        mkdir -p "$target"
        find "$folder" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) \
            -exec cp {} "$target/" \;
    fi
done

# Without an Apple developer account the signature is ad hoc, which lets the app run on Apple
# Silicon but not pass Gatekeeper.
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"

ln -s /Applications "$work/dmg/Applications"
rm -f "$dmg"
hdiutil create -volname Rigelcam -srcfolder "$work/dmg" -format UDZO -quiet "$dmg"
