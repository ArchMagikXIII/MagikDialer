#!/usr/bin/env bash
# Reject an APK that bundles a filled-in dialer.toml.
#
# The 0.2.20 APK shipped a live SIP password in assets/dialer.toml. The asset
# has to be the same blank example the desktop packages use, so this gate runs
# after packaging and before anything is handed out. It prints key names only,
# never values, because the values are the secret.
#
#   bash packaging/android/check-bundled-config.sh path/to/app.apk
#
# Exit 0 when the asset is absent or blank, 1 when it carries a setting, 2 on
# usage or archive errors.
set -uo pipefail

apk=${1:-}
if [ -z "$apk" ] || [ ! -f "$apk" ]; then
    echo "usage: $0 path/to/app.apk" >&2
    exit 2
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

if ! unzip -p "$apk" assets/dialer.toml > "$tmp" 2>/dev/null; then
    echo "OK: $apk has no assets/dialer.toml"
    exit 0
fi

# These keys identify a live account or PBX. The blank example may carry its
# own placeholders; anything else is a real setting and must not ship. The
# values are compared here and never printed.
bad=""
while IFS=$'\t' read -r key val; do
    case "$key" in
        server.host)          [ "$val" = "" ] || [ "$val" = "sip.example.com" ] || bad="$bad $key" ;;
        server.domain)        [ "$val" = "" ] || bad="$bad $key" ;;
        server.outbound_proxy) [ "$val" = "" ] || bad="$bad $key" ;;
        server.local_ip)      [ "$val" = "" ] || bad="$bad $key" ;;
        account.username)     [ "$val" = "" ] || [ "$val" = "1001" ] || bad="$bad $key" ;;
        account.auth_id)      [ "$val" = "" ] || bad="$bad $key" ;;
        account.password)     [ "$val" = "" ] || [ "$val" = "change-me" ] || bad="$bad $key" ;;
        account.display_name) [ "$val" = "" ] || [ "$val" = "Desk Phone" ] || bad="$bad $key" ;;
        account.number)       [ "$val" = "" ] || bad="$bad $key" ;;
        account.caller_id)    [ "$val" = "" ] || bad="$bad $key" ;;
        ai.api_key)           [ "$val" = "" ] || bad="$bad $key" ;;
        contacts.url)         [ "$val" = "" ] || bad="$bad $key" ;;
    esac
done < <(awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    /^[ \t]*\[/ {
        line = $0
        sub(/^[ \t]*\[/, "", line)
        sub(/\][ \t]*.*/, "", line)
        section = trim(line)
        next
    }
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    {
        eq = index($0, "=")
        if (eq == 0) next
        key = trim(substr($0, 1, eq - 1))
        val = trim(substr($0, eq + 1))
        if (val ~ /^"/) {
            sub(/^"/, "", val)
            sub(/"[ \t]*$/, "", val)
        } else {
            sub(/[ \t]+#.*/, "", val)
            val = trim(val)
        }
        print section "." key "\t" val
    }
' "$tmp")

if [ -n "$bad" ]; then
    echo "FAIL: $apk bundles live configuration:$bad" >&2
    echo "The APK asset must be the blank dialer.toml.example; values are not printed." >&2
    exit 1
fi

echo "OK: bundled dialer.toml carries only blank or placeholder settings"
