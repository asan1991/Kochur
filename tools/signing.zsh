# Общая часть: где лежат ключи. Сами ключи и пароль от их связки хранятся только в связках ключей этого Mac.
keychain="$HOME/Library/Keychains/kochur-signing.keychain-db"
unlock_signing() {
  security unlock-keychain -p "$(security find-generic-password -s 'Kochur signing keychain' -w)" "$keychain"
}
certificate_hash() {
  security find-certificate -c 'Kochur (self-signed)' -Z "$keychain" | awk '/SHA-1/{print $NF; exit}'
}
update_key() { security find-generic-password -s 'Kochur update key' -w "$keychain"; }
