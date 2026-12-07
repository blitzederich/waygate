#!/bin/bash
set -u
export LC_ALL=C
if [ -n "${DGS_PROBE_PATH:-}" ]; then
  export PATH="$DGS_PROBE_PATH"
else
  export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH+:$PATH}"
fi

URLS="https://ifconfig.me https://api.ipify.org https://icanhazip.com"
http_tool=0
conn_tool=0

is_ip() {
  local s="$1"
  if echo "$s" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
    echo "$s" | awk -F. '{for(i=1;i<=4;i++) if($i+0>255) exit 1; exit 0}'
    return
  fi
  echo "$s" | grep -Eq '^[0-9a-fA-F:]{2,}$' && echo "$s" | grep -q ':'
}

first_ip() {
  local raw="$1" line
  line="$(printf '%s' "$raw" | tr -d '\r' | sed -n '1p' | tr -d '[:space:]')"
  [ -n "$line" ] && is_ip "$line" && printf '%s\n' "$line"
}

try_http() {
  local out
  out="$("$@" 2>/dev/null)" || return 1
  first_ip "$out"
}

if command -v curl >/dev/null 2>&1; then
  http_tool=1
  for u in $URLS; do
    ip="$(try_http curl -4 -fsS -m 5 "$u")" && { echo "ADDRESS $ip"; exit 0; }
  done
fi
if command -v wget >/dev/null 2>&1; then
  http_tool=1
  for u in $URLS; do
    ip="$(try_http wget -qO- -T 5 --tries=1 "$u")" && { echo "ADDRESS $ip"; exit 0; }
  done
fi
if command -v python3 >/dev/null 2>&1; then
  http_tool=1
  ip="$(python3 - <<'PY' 2>/dev/null
import sys
try:
    import urllib.request
except Exception:
    sys.exit(1)
for u in ("https://ifconfig.me", "https://api.ipify.org", "https://icanhazip.com"):
    try:
        r = urllib.request.urlopen(u, timeout=5)
        t = r.read().decode("utf-8", "replace").splitlines()[0].strip()
        if t:
            print(t)
            sys.exit(0)
    except Exception:
        pass
sys.exit(1)
PY
)"
  ip="$(first_ip "${ip:-}")" && { echo "ADDRESS $ip"; exit 0; }
fi

connected=0
if [ "${DGS_PROBE_TCP+x}" = x ]; then
  [ "$DGS_PROBE_TCP" = 1 ] && { conn_tool=1; connected=1; }
else
  if [ -n "${BASH_VERSION:-}" ] || command -v bash >/dev/null 2>&1; then
    conn_tool=1
    if ( exec 3<>/dev/tcp/1.1.1.1/443 ) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; connected=1
    elif ( exec 3<>/dev/tcp/1.1.1.1/80 ) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; connected=1
    fi
  fi
fi

if [ "$connected" != 1 ]; then
  if [ "${DGS_PROBE_GETENT+x}" = x ]; then
    [ "$DGS_PROBE_GETENT" = 1 ] && { conn_tool=1; connected=1; }
  elif command -v getent >/dev/null 2>&1; then
    conn_tool=1
    if getent hosts one.one.one.one >/dev/null 2>&1 || getent hosts 1.1.1.1 >/dev/null 2>&1; then
      connected=1
    fi
  fi
fi

if [ "$connected" != 1 ]; then
  if [ "${DGS_PROBE_PING+x}" = x ]; then
    [ "$DGS_PROBE_PING" = 1 ] && { conn_tool=1; connected=1; }
  elif command -v ping >/dev/null 2>&1; then
    conn_tool=1
    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -c 1 -W 2 9.9.9.9 >/dev/null 2>&1; then
      connected=1
    fi
  fi
fi

if [ "$connected" = 1 ]; then
  echo REACHABLE
  exit 0
fi
if [ "$http_tool" = 0 ] && [ "$conn_tool" = 0 ]; then
  echo NO_TOOLS
  exit 0
fi
echo UNREACHABLE
exit 0
