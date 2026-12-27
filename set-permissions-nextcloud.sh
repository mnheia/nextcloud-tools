#!/usr/bin/env bash
set -Eeuo pipefail

NCPATH="${NCPATH:-${NC_DIR:-/var/www/nextcloud}}"
HTUSER="${HTUSER:-www-data}"
HTGROUP="${HTGROUP:-www-data}"
ROOTUSER="${ROOTUSER:-root}"
LOCK="${LOCK:-/run/lock/set-permissions-nextcloud.lock}"

PHP_BIN="${PHP_BIN:-/usr/bin/php}"
NCPATH="${NCPATH%/}"
NCBASE="${NCPATH%/*}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

echo "===== $(date -Is) Starting Nextcloud permission reset ====="
echo "Application directory: $NCPATH"

[[ $EUID -eq 0 ]] || fail "Run this script as root."
exec 200>"$LOCK"
flock -n 200 || {
  echo "Another Nextcloud permission reset is already running. Exiting."
  exit 0
}

id "$HTUSER" >/dev/null 2>&1 || fail "Missing user: $HTUSER"
getent group "$HTGROUP" >/dev/null || fail "Missing group: $HTGROUP"

[[ -d "$NCPATH" && "$(realpath -e "$NCPATH")" == "$NCPATH" ]] ||
  fail "Missing or linked application directory: $NCPATH"

for dir in apps config themes updater; do
  [[ ! -L "$NCPATH/$dir" ]] || fail "Unexpected symlink: $NCPATH/$dir"
done

for file in config/config.php version.php occ; do
  [[ -f "$NCPATH/$file" && ! -L "$NCPATH/$file" ]] ||
    fail "Missing or linked file: $NCPATH/$file"
done

# Resolve the active directory before touching either data tree.
configured="$(sudo -u "$HTUSER" "$PHP_BIN" -d apc.enable_cli=1 "$NCPATH/occ" config:system:get datadirectory)" ||
  fail "Cannot read datadirectory via occ. Check www-data access to public_html and config/config.php."
NCDATA="${configured%/}"
case "$NCDATA" in
  "$NCPATH/data"|"$NCBASE/data") ;;
  *) fail "Unexpected configured data directory: $NCDATA" ;;
esac
[[ -d "$NCDATA" && ! -L "$NCDATA" ]] ||
  fail "Missing or linked data directory: $NCDATA"
if [[ ! -f "$NCDATA/.ncdata" || -L "$NCDATA/.ncdata" ]] &&
   [[ ! -f "$NCDATA/.ocdata" || -L "$NCDATA/.ocdata" ]]; then
  fail "No regular .ncdata or .ocdata marker in $NCDATA"
fi
echo "Data directory: $NCDATA"

# Always prune public_html/data. Only the configured data tree is processed below.
find_application() {
  find "$NCPATH" -xdev -path "$NCPATH/data" -prune -o "$@"
}

echo "Setting application file and directory permissions"
find_application -type f ! -perm 0640 -exec chmod 0640 {} +
find_application -type d ! -perm 0750 -exec chmod 0750 {} +

echo "Setting application ownership to $ROOTUSER:$HTGROUP"
find_application \( -type f -o -type d \) \
  \( ! -user "$ROOTUSER" -o ! -group "$HTGROUP" \) \
  -exec chown --no-dereference "$ROOTUSER:$HTGROUP" {} +

set_web_ownership() {
  find "$1" -xdev \( -type f -o -type d \) \
    \( ! -user "$HTUSER" -o ! -group "$HTGROUP" \) \
    -exec chown --no-dereference "$HTUSER:$HTGROUP" {} +
}

writable=("$NCPATH/apps" "$NCPATH/config" "$NCPATH/themes" "$NCPATH/updater")
for dir in "${writable[@]}"; do
  if [[ -d "$dir" ]]; then
    echo "Setting ownership to $HTUSER:$HTGROUP: $dir"
    set_web_ownership "$dir"
  else
    echo "WARN: Directory not found, skipping: $dir"
  fi
done

echo "Setting Nextcloud data ownership and permissions recursively"
set_web_ownership "$NCDATA"
find "$NCDATA" -xdev -type d ! -perm 0750 -exec chmod 0750 {} +
find "$NCDATA" -xdev -type f ! -perm 0640 -exec chmod 0640 {} +

echo "Setting occ permissions"
chmod 0750 "$NCPATH/occ"
chown "$ROOTUSER:$HTGROUP" "$NCPATH/occ"

for file in "$NCPATH/.htaccess" "$NCDATA/.htaccess"; do
  if [[ -f "$file" && ! -L "$file" ]]; then
    echo "Processing: $file"
    chmod 0644 "$file"
    chown "$ROOTUSER:$HTGROUP" "$file"
  else
    echo "WARN: File not found or symlink, skipping: $file"
  fi
done

echo "Verifying Nextcloud permissions"
for file in "$NCPATH/config/config.php" "$NCPATH/occ"; do
  sudo -u "$HTUSER" test -r "$file" || fail "$HTUSER cannot read $file"
done
for dir in "${writable[@]}" "$NCDATA"; do
  if [[ -d "$dir" ]]; then
    for access in -r -w -x; do
      sudo -u "$HTUSER" test "$access" "$dir" ||
        fail "Access check $access failed for $HTUSER on $dir"
    done
  fi
done

echo "===== $(date -Is) Nextcloud permission reset completed successfully ====="
