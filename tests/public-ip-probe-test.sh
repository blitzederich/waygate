#!/bin/bash
cd "$(dirname "$0")/.."
SCRIPT="$PWD/Resources/public-ip-probe.sh"
if ! declare -f check >/dev/null 2>&1; then
  PASS=0; FAIL=0
  ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
  bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
  check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
  STANDALONE=1
fi
D="$(mktemp -d /tmp/dg-probe-XXXXXX)"
cleanup() { rm -rf "$D"; }
trap cleanup EXIT
mkdir -p "$D/empty" "$D/curl" "$D/wget" "$D/py" "$D/failhttp"

CORE="/bin:/usr/bin"
mkdir -p "$D/core"
for t in bash grep sed awk tr head env; do
  src="$(command -v "$t" || true)"
  [ -n "$src" ] && ln -sf "$src" "$D/core/$t"
done
# command is a builtin. good.

cat > "$D/curl/curl" <<'E'
#!/bin/bash
echo "93.184.216.34"
E
cat > "$D/wget/wget" <<'E'
#!/bin/bash
echo "1.2.3.4"
E
cat > "$D/py/python3" <<'E'
#!/bin/bash
echo "8.8.8.8"
E
cat > "$D/failhttp/curl" <<'E'
#!/bin/bash
exit 1
E
chmod +x "$D/curl/curl" "$D/wget/wget" "$D/py/python3" "$D/failhttp/curl"

runp() {
  local stubs="$1"
  shift
  DGS_PROBE_PATH="$stubs:$D/core" DGS_PROBE_TCP="${DGS_PROBE_TCP:-0}" DGS_PROBE_GETENT="${DGS_PROBE_GETENT:-0}" DGS_PROBE_PING="${DGS_PROBE_PING:-0}" \
    /bin/bash "$SCRIPT"
}

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/curl")"
check "P: curl without wget/python — ADDRESS" '[ "$out" = "ADDRESS 93.184.216.34" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/wget")"
check "P: without curl, with wget — ADDRESS" '[ "$out" = "ADDRESS 1.2.3.4" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/py")"
check "P: without curl and wget, with python3 — ADDRESS" '[ "$out" = "ADDRESS 8.8.8.8" ]'

out="$(DGS_PROBE_TCP=1 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/empty")"
check "P: without HTTP tools, /dev/tcp succeeds — REACHABLE" '[ "$out" = "REACHABLE" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=1 DGS_PROBE_PING=0 runp "$D/empty")"
check "P: without HTTP, getent succeeds — REACHABLE" '[ "$out" = "REACHABLE" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=1 runp "$D/empty")"
check "P: without HTTP, ping succeeds — REACHABLE" '[ "$out" = "REACHABLE" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/failhttp")"
check "P: curl present, no reply and no connectivity — UNREACHABLE" '[ "$out" = "UNREACHABLE" ]'

out="$(DGS_PROBE_TCP=0 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/empty")"
check "P: no tools available — NO_TOOLS (not unreachable)" '[ "$out" = "NO_TOOLS" ]'

out="$(DGS_PROBE_TCP=1 DGS_PROBE_GETENT=0 DGS_PROBE_PING=0 runp "$D/failhttp")"
check "P: curl returned no address, but connectivity exists — REACHABLE" '[ "$out" = "REACHABLE" ]'

if [ "${STANDALONE:-0}" = 1 ]; then echo "SUMMARY: passed $PASS, failed $FAIL"; [ $FAIL = 0 ]; fi
