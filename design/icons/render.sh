#!/bin/bash
# Renders the Portkey icon SVGs into the apps' asset catalogs. Needs rsvg-convert (brew install librsvg).
set -euo pipefail
cd "$(dirname "$0")"
MAC=../../mac/PortkeyHost/Assets.xcassets
IOS=../../ios/Portkey/Assets.xcassets
mkdir -p "$MAC/AppIcon.appiconset" "$MAC/MenuBarGlyph.imageset" "$IOS/AppIcon.appiconset"

# macOS: 16, 32, 128, 256, 512 at 1x and 2x
images=""
for s in 16 32 128 256 512; do
  for k in 1 2; do
    px=$((s * k)); suffix=""; if [ $k = 2 ]; then suffix="@2x"; fi; name="icon_${s}x${s}${suffix}.png"
    rsvg-convert -w $px -h $px portkey-mac.svg -o "$MAC/AppIcon.appiconset/$name"
    images="$images{\"idiom\":\"mac\",\"size\":\"${s}x${s}\",\"scale\":\"${k}x\",\"filename\":\"$name\"},"
  done
done
printf '{"images":[%s],"info":{"author":"xcode","version":1}}\n' "${images%,}" > "$MAC/AppIcon.appiconset/Contents.json"

# menu bar glyph: vector, template
cp menubar-glyph.svg "$MAC/MenuBarGlyph.imageset/menubar-glyph.svg"
cat > "$MAC/MenuBarGlyph.imageset/Contents.json" <<JSON
{"images":[{"idiom":"universal","filename":"menubar-glyph.svg"}],
 "info":{"author":"xcode","version":1},
 "properties":{"preserves-vector-representation":true,"template-rendering-intent":"template"}}
JSON

# iOS: single 1024 image (Xcode generates the rest)
rsvg-convert -w 1024 -h 1024 portkey-ios.svg -o "$IOS/AppIcon.appiconset/icon-1024.png"
cat > "$IOS/AppIcon.appiconset/Contents.json" <<JSON
{"images":[{"idiom":"universal","platform":"ios","size":"1024x1024","filename":"icon-1024.png"}],"info":{"author":"xcode","version":1}}
JSON

for d in "$MAC" "$IOS"; do echo '{"info":{"author":"xcode","version":1}}' > "$d/Contents.json"; done
echo "rendered into $MAC and $IOS"
