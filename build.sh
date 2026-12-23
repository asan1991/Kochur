#!/bin/zsh
# Собирает и подписывает dist/Kochur.app. Для проверки обновлений: OUT, VERSION_OVERRIDE, UPDATE_KEY, EXTRA_FLAGS.
set -euo pipefail
cd "${0:a:h}"
source tools/signing.zsh
version=${VERSION_OVERRIDE:-$(<VERSION)}
out=${OUT:-dist}
flags=(-c release -Xswiftc -Osize -Xlinker -dead_strip ${=EXTRA_FLAGS:-})
[[ -n ${SCRATCH:-} ]] && flags+=(--scratch-path "$SCRATCH")
for product in Kochur KochurNet; do swift build $flags --product $product; done
bin=$(swift build $flags --show-bin-path)
app="$out/Kochur.app"; net="$app/Contents/XPCServices/io.github.asan1991.kochur.net.xpc"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/ru.lproj" "$net/Contents/MacOS"
cp "$bin/Kochur" "$app/Contents/MacOS/"
cp "$bin/KochurNet" "$net/Contents/MacOS/"
strip -x "$app/Contents/MacOS/Kochur" "$net/Contents/MacOS/KochurNet" 2>/dev/null
cp Packaging/Info.plist "$app/Contents/"
cp Packaging/AppIcon.icns "$app/Contents/Resources/"
# Файл, а не пустая папка: пустые папки не попадают в патч.
print -r -- '"CFBundleDisplayName" = "Kochur";' > "$app/Contents/Resources/ru.lproj/InfoPlist.strings"
cp Packaging/KochurNet-Info.plist "$net/Contents/Info.plist"
unlock_signing
key=${UPDATE_KEY:-$(update_key | swift tools/sign.swift public)}
for plist in "$app/Contents/Info.plist" "$net/Contents/Info.plist"; do
  plutil -replace CFBundleShortVersionString -string "$version" "$plist"
  plutil -replace CFBundleVersion -string "$version" "$plist"
done
plutil -replace KochurUpdateKey -string "$key" "$app/Contents/Info.plist"
# Проверочная сборка берёт обновления со своего Mac по http, обычной это запрещено.
[[ ${EXTRA_FLAGS:-} == *LOCAL_FEED* ]] && plutil -insert NSAppTransportSecurity -json '{"NSAllowsArbitraryLoads":true}' "$net/Contents/Info.plist"
sign() { codesign --force --sign "$(certificate_hash)" --keychain "$keychain" --options runtime --timestamp=none "$@"; }
sign --entitlements Packaging/KochurNet.entitlements "$net"
sign --entitlements Packaging/Kochur.entitlements "$app"
codesign --verify --strict --deep "$app"
echo "Готово: $app $version"
