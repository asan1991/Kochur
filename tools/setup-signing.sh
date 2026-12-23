#!/bin/zsh
# Один раз создаёт сертификат для подписи программы и ключ обновлений в отдельной связке ключей.
# Настройки доверия системы не меняются. Повторный запуск ничего не перезаписывает.
set -euo pipefail
cd "${0:a:h}"
source ./signing.zsh
[[ -e "$keychain" ]] && { echo "Ключи уже есть"; exit 0; }
umask 077
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
password=$(/usr/bin/openssl rand -hex 24)
cat > "$work/c.cnf" <<'C'
[req]
distinguished_name=d
x509_extensions=v
prompt=no
[d]
CN=Kochur (self-signed)
[v]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
C
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -days 7300 -config "$work/c.cnf" -keyout "$work/k.pem" -out "$work/c.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/k.pem" -in "$work/c.pem" -out "$work/c.p12" -passout "pass:$password"
security create-keychain -p "$password" "$keychain"
security add-generic-password -a kochur -s 'Kochur signing keychain' -w "$password" -T /usr/bin/security
security unlock-keychain -p "$password" "$keychain"
security import "$work/c.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
security add-generic-password -a kochur -s 'Kochur update key' -w "$(swift sign.swift new)" -T /usr/bin/security "$keychain"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null 2>&1
echo "Ключи созданы"
