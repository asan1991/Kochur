#!/bin/zsh
# Готовит выпуск: программа, архив, патчи с прежних версий и подписанное описание update.json.
# ./release.sh           только собрать в dist/releases/<версия>
# ./release.sh --publish ещё и отправить выпуск на GitHub (код и update.json отправляются отдельно, git push)
set -euo pipefail
cd "${0:a:h}"
source tools/signing.zsh
version=${VERSION_OVERRIDE:-$(<VERSION)}
releases=${RELEASES:-dist/releases}
folder="$releases/$version"
[[ -e "$folder/update.json" && -z ${RELEASES:-} ]] && { echo "Версия $version уже собрана, поменяйте VERSION"; exit 1; }
rm -rf "$folder"; mkdir -p "$folder"
OUT="$folder" ./build.sh | tail -1
ditto -c -k --norsrc --noextattr --keepParent "$folder/Kochur.app" "$folder/Kochur-$version.zip"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
file() { # имя, прежняя версия
  local size=$(stat -f %z "$folder/$1") hash=$(shasum -a 256 "$folder/$1" | cut -d' ' -f1)
  print -rn -- "{\"name\":\"$1\",\"size\":$size,\"sha256\":\"$hash\"${2:+,\"from\":\"$2\"}}"
}
patches=()
# Патчи с пяти последних версий. Более старые программы скачают архив целиком.
for old in ${(f)"$(ls "$releases" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | grep -vx "$version" | sort -V | tail -5)"}; do
  [[ -d "$releases/$old/Kochur.app" ]] || continue
  mkdir -p "$work/$old/patch"
  python3 -I tools/make_patch.py "$releases/$old/Kochur.app" "$folder/Kochur.app" "$work/$old/patch"
  name="Kochur-$old-to-$version.patch.zip"
  ditto -c -k --norsrc --noextattr --keepParent "$work/$old/patch" "$folder/$name"
  patches+=("$(file "$name" "$old")")
done
print -rn -- "{\"version\":\"$version\",\"minimumSystem\":\"15.0.0\",\"archive\":$(file "Kochur-$version.zip"),\"patches\":[${(j:,:)patches}]}" > "$work/payload.json"
unlock_signing
if [[ -n ${PRIVATE_KEY_FILE:-} ]]; then secret=$(<"$PRIVATE_KEY_FILE"); else secret=$(update_key); fi
print -r -- "$secret" | swift tools/sign.swift sign "$work/payload.json" "$folder/update.json"
unset secret
ls -l "$folder" | awk 'NR>1{print $5, $9}'
if [[ ${1:-} == --publish ]]; then
  gh release create "v$version" "$folder"/*.zip "$folder/update.json" --repo asan1991/Kochur --title "Kochur $version" --notes-file "${NOTES:-/dev/null}" --verify-tag
fi
