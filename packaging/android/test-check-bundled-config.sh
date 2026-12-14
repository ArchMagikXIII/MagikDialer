#!/usr/bin/env bash
# Self-test for check-bundled-config.sh.
#
# The gate only has to be trusted if it passes the blank example and fails a
# filled-in one, so build both as synthetic APKs (an APK is a zip with an
# assets/ entry) and run the gate against them. The live values here are
# invented, and one check asserts they never reach the output, because a gate
# that echo the password on failure would leak it into a CI log.
#
#   bash packaging/android/test-check-bundled-config.sh
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/../.." && pwd)
gate="$here/check-bundled-config.sh"
example="$repo/dialer.toml.example"

pass=0
fail=0
check() {
    local what=$1 rc=$2
    if [ "$rc" -eq 0 ]; then
        pass=$((pass + 1))
        printf 'ok   %s\n' "$what"
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n' "$what"
    fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# zipfile is in the standard library, so the test needs no `zip` binary; an
# APK is only a zip whose entries are stored at fixed names.
make_apk() {
    local out=$1 asset=${2:-}
    python3 - "$out" "${asset:-}" "$example" <<'PY'
import sys, zipfile

out, asset, example = sys.argv[1], sys.argv[2], sys.argv[3]
with zipfile.ZipFile(out, "w") as z:
    z.writestr("AndroidManifest.xml", b"\x03\x00\x08\x00")  # placeholder
    if asset == "example":
        z.write(example, "assets/dialer.toml")
    elif asset == "live":
        text = open(example, encoding="utf-8").read()
        text = text.replace('host = "sip.example.com"', 'host = "10.1.2.3"')
        text = text.replace('password = "change-me"', 'password = "s3cret-value"')
        text = text.replace('caller_id = ""', 'caller_id = "3527821543"')
        text = text.replace('url = ""', 'url = "http://10.1.2.3:8089/book.json"', 1)
        z.writestr("assets/dialer.toml", text)
    elif asset == "one-key":
        text = open(example, encoding="utf-8").read()
        text = text.replace('host = "sip.example.com"', 'host = "pbx.internal"')
        z.writestr("assets/dialer.toml", text)
PY
}

echo "== gate on a blank example =="
make_apk "$tmp/blank.apk" example
out=$(bash "$gate" "$tmp/blank.apk" 2>&1)
check "the blank example passes" "$?"
case "$out" in
    OK:*) check "the pass is reported as OK" 0 ;;
    *) check "the pass is reported as OK" 1 ;;
esac

echo "== gate on an APK with no asset =="
make_apk "$tmp/none.apk"
out=$(bash "$gate" "$tmp/none.apk" 2>&1)
check "a missing asset passes" "$?"
case "$out" in
    *"has no assets/dialer.toml"*) check "the missing asset is named" 0 ;;
    *) check "the missing asset is named" 1 ;;
esac

echo "== gate on live settings =="
make_apk "$tmp/live.apk" live
out=$(bash "$gate" "$tmp/live.apk" 2>&1)
rc=$?
[ "$rc" -eq 1 ]; check "a filled-in config fails with exit 1" "$?"
case "$out" in
    *"server.host"*) check "the failure names the host key" 0 ;;
    *) check "the failure names the host key" 1 ;;
esac
case "$out" in
    *"account.password"*) check "the failure names the password key" 0 ;;
    *) check "the failure names the password key" 1 ;;
esac
case "$out" in
    *"account.caller_id"*) check "the failure names the caller ID key" 0 ;;
    *) check "the failure names the caller ID key" 1 ;;
esac
case "$out" in
    *"contacts.url"*) check "the failure names the contacts URL key" 0 ;;
    *) check "the failure names the contacts URL key" 1 ;;
esac
case "$out" in
    *s3cret-value* | *10.1.2.3* | *3527821543*)
        check "no configured value reaches the output" 1 ;;
    *) check "no configured value reaches the output" 0 ;;
esac

echo "== gate on one live key among blank ones =="
make_apk "$tmp/one.apk" one-key
out=$(bash "$gate" "$tmp/one.apk" 2>&1)
[ $? -eq 1 ]; check "a single live setting is enough to fail" "$?"
case "$out" in
    *"server.host"*"server.domain"*) check "only the filled key is listed" 1 ;;
    *"server.host"*) check "only the filled key is listed" 0 ;;
    *) check "only the filled key is listed" 1 ;;
esac

echo "== gate usage =="
bash "$gate" >/dev/null 2>&1
[ $? -eq 2 ]; check "no argument is a usage error" "$?"
bash "$gate" "$tmp/missing.apk" >/dev/null 2>&1
[ $? -eq 2 ]; check "a missing APK is a usage error" "$?"

echo
echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
