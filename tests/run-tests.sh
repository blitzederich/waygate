#!/bin/bash
set -u
cd "$(dirname "$0")/.."
CORE="$PWD/Resources/gateway-core.sh"
T="$(mktemp -d /tmp/dgapp-test.XXXXXX)"
export DG_TEST_DIR="$T" DG_TEST_APPNAME=sleep
F="$T/fake"; mkdir -p "$T/bin" "$F" "$T/ctl"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

cat > "$T/bin/route" <<EOF
#!/bin/bash
echo "route \$*" >> "$F/calls"
if [ "\$3" = "-ifscope" ]; then [ -f "$F/gw_\$4" ] && echo "    gateway: \$(cat "$F/gw_\$4")"; exit 0; fi
if [ "\$3" = "1.1.1.1" ]; then e=\$(cat "$F/egress"); [ -n "\$e" ] && echo "  interface: \$e"; fi
exit 0
EOF
cat > "$T/bin/ifconfig" <<EOF
#!/bin/bash
ALL="lo0 en0 en1 utun0 utun4 utun5"
blk() {
  local mtu=1500 flags="8863<UP,RUNNING>"
  [ -f "$F/mtu_\$1" ] && mtu="\$(cat "$F/mtu_\$1")"
  [ -f "$F/down_\$1" ] && flags="8862<RUNNING>"
  printf '%s: flags=%s mtu %s\n' "\$1" "\$flags" "\$mtu"
  case "\$1" in
    lo0) printf '\tinet 127.0.0.1 netmask 0xff000000\n' ;;
    en0) if [ -f "$F/lan_off" ]; then :; elif [ -f "$F/en0_inet" ]; then read -r a m b < "$F/en0_inet"; printf '\tinet %s netmask %s broadcast %s\n' "\$a" "\$m" "\$b"; else printf '\tinet 192.168.1.111 netmask 0xffffff00 broadcast 192.168.1.255\n'; fi ;;
    en1) [ -f "$F/en1_up" ] && printf '\tinet 100.64.5.7 netmask 0xffffff00 broadcast 100.64.5.255\n' ;;
    utun*)
      if [ -f "$F/linklocal_\$1" ]; then
        printf '\tinet 169.254.10.1 --> 169.254.10.2 netmask 0xffff0000\n'
      elif grep -qx "\$1" "$F/inet"; then
        printf '\tinet 10.0.0.1 --> 10.0.0.1 netmask 0xffffffff\n'
      fi ;;
  esac
  return 0
}
if [ "\$1" = "-l" ]; then echo "\$ALL"; exit 0; fi
if [ "\$1" = "-a" ]; then for i in \$ALL; do blk \$i; done; exit 0; fi
case " \$ALL " in *" \$1 "*) blk "\$1"; exit 0 ;; esac
exit 1
EOF
cat > "$T/bin/sysctl" <<EOF
#!/bin/bash
echo "sysctl \$*" >> "$F/calls"
[ "\$1" = "-w" ] && [ -f "$F/sysctl_fail" ] && exit 1
if [ "\$1" = "-n" ]; then cat "$F/\$2"; elif [ "\$1" = "-w" ]; then k="\${2%%=*}"; v="\${2#*=}"; echo "\$v" > "$F/\$k"; fi
EOF
cat > "$T/bin/pfctl" <<EOF
#!/bin/bash
echo "pfctl \$*" >> "$F/calls"
case "\$1" in
  -E) echo "pf enabled"; echo "Token : 4242" ;;
  -X) rm -f "$F/pf_token" ;;
  -si) echo "Status: Enabled" ;;
  -sn)
    [ ! -f "$F/no_apple_anchor" ] && echo 'nat-anchor "com.apple/*" all'
    [ -f "$F/main_loaded" ] && echo 'nat-anchor "waygate" all'
    ;;
  -sr)
    if [ ! -f "$F/no_apple_anchor" ]; then
      echo 'scrub-anchor "com.apple/*" all fragment reassemble'
      echo 'anchor "com.apple/*" all'
    fi
    [ -f "$F/main_loaded" ] && echo 'anchor "waygate" all'
    ;;
  -f) if [ "\$2" = "/etc/pf.conf" ]; then rm -f "$F/main_loaded"; else touch "$F/main_loaded"; fi ;;
  -a)
    if [ "\$3" = "-f" ]; then
      cp "\$4" "$F/anchor_loaded"
      echo "\$2" > "$F/anchor_name"
    elif [ "\$3" = "-sr" ]; then
      [ -f "$F/anchor_loaded" ] && [ "\$(cat "$F/anchor_name" 2>/dev/null)" = "\$2" ] && grep -E '^(pass|block) ' "$F/anchor_loaded"
    elif [ "\$3" = "-F" ]; then
      [ "\$(cat "$F/anchor_name" 2>/dev/null)" = "\$2" ] && rm -f "$F/anchor_loaded" "$F/anchor_name"
    fi
    ;;
esac
exit 0
EOF
chmod +x "$T/bin/"*

reset_fake() {
  echo utun5 > "$F/egress"; rm -f "$F/lan_off" "$F/en1_up" "$F/en0_inet" "$F/no_apple_anchor" "$F"/gw_* "$F"/mtu_* "$F"/down_* "$F"/linklocal_*; printf 'utun4\nutun5\n' > "$F/inet"
  echo 0 > "$F/net.inet.ip.forwarding"; echo 1 > "$F/net.inet.ip.redirect"
  : > "$F/calls"; rm -f "$F/main_loaded" "$F/anchor_loaded" "$F/anchor_name" "$T/ctl/stop" "$T/ctl/killswitch-off"; touch "$T/ctl/vpn-expected"; echo 192.168.1.115 > "$T/ctl/clients"
}
st() { sed -n "s/^$1=//p" "$T/run/status" 2>/dev/null; }
wait_mode() { local i; for i in $(seq 1 30); do [ "$(st mode)" = "$1" ] && return 0; sleep 0.2; done; return 1; }
wait_gone() { local i; for i in $(seq 1 40); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; return 1; }
clean_after() {
  check "$1: forwarding restored to 0" '[ "$(cat $F/net.inet.ip.forwarding)" = 0 ]'
  check "$1: redirect restored to 1" '[ "$(cat $F/net.inet.ip.redirect)" = 1 ]'
  check "$1: anchor flushed (-F all)" 'grep -q "pfctl -a com.apple/waygate -F all" $F/calls && [ ! -f $F/anchor_loaded ]'
  if [ -f "$F/no_apple_anchor" ]; then
    check "$1: fallback system /etc/pf.conf reloaded" '[ ! -f $F/main_loaded ] && grep -q "pfctl -f /etc/pf.conf" $F/calls'
  else
    check "$1: main pf ruleset left untouched (no pfctl -f)" '! grep -q "pfctl -f " $F/calls && [ ! -f $F/main_loaded ]'
  fi
  check "$1: pf token released (-X 4242)" 'grep -q "pfctl -X 4242" $F/calls'
  check "$1: no state files left" '[ ! -e $T/run/state ] && [ ! -e $T/run/token ] && [ ! -e $T/run/pid ] && [ ! -e $T/run/pf.main.conf ]'
  check "$1: status mode=off" '[ "$(st mode)" = off ]'
}

echo "== A: full cycle, VPN/kill-switch transitions, stop file"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "A: mode is vpn" 'wait_mode vpn'
check "A: forwarding=1, redirect=0" '[ "$(cat $F/net.inet.ip.forwarding)" = 1 ] && [ "$(cat $F/net.inet.ip.redirect)" = 0 ]'
check "A: NAT on en0 utun4 utun5" '[ "$(st nat_ifs)" = "en0 utun4 utun5" ] && grep -q "nat on utun4" $F/anchor_loaded'
check "A: uses com.apple/waygate without touching main ruleset" '[ "$(cat $F/anchor_name)" = "com.apple/waygate" ] && ! grep -q "pfctl -f " $F/calls && [ ! -e $T/run/pf.main.conf ]'
echo en0 > "$F/egress"
check "A: VPN dropped -> blocked" 'wait_mode blocked'
check "A: block rule loaded (LAN-only inbound), no NAT, forwarding paused" 'grep -q "block drop in quick on en0" $F/anchor_loaded && grep -q "from <dg_lan> to { 192.168.1.115 }" $F/anchor_loaded && ! grep -q "from any to" $F/anchor_loaded && ! grep -q "^nat" $F/anchor_loaded && [ "$(cat $F/net.inet.ip.forwarding)" = 0 ]'
check "A: client states flushed bidirectionally (pfctl -k)" 'grep -q "pfctl -k 192.168.1.115" $F/calls && grep -q "pfctl -k 0.0.0.0/0 -k 192.168.1.115" $F/calls'
touch "$T/ctl/killswitch-off"
check "A: kill-switch off -> direct (forwarding re-enabled)" 'wait_mode direct && [ "$(cat $F/net.inet.ip.forwarding)" = 1 ]'
check "A: direct: NAT only on en0" 'grep -q "nat on en0" $F/anchor_loaded && ! grep -q utun $F/anchor_loaded'
rm -f "$T/ctl/killswitch-off"
check "A: kill-switch on -> blocked" 'wait_mode blocked'
: > "$F/egress"
check "A: no route to 1.1.1.1 -> stays blocked" 'sleep 1.5; [ "$(st mode)" = blocked ]'
echo utun5 > "$F/egress"
check "A: VPN returned -> vpn" 'wait_mode vpn'
printf 'utun5\n' > "$F/inet"
check "A: utun4 disappeared -> NAT recomputed" 'for i in $(seq 1 20); do [ "$(st nat_ifs)" = "en0 utun5" ] && break; sleep 0.2; done; [ "$(st nat_ifs)" = "en0 utun5" ]'
check "A: heartbeat is fresh" '[ $(( $(date +%s) - $(st heartbeat) )) -le 3 ]'
touch "$T/ctl/stop"
check "A: process exited on stop file" 'wait_gone $G'
clean_after A
kill $APP 2>/dev/null

echo "== B: app killed (kill -9) -> gateway stops itself"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "B: mode is vpn" 'wait_mode vpn'
kill -9 $APP
check "B: gateway process exited" 'wait_gone $G'
clean_after B
check "B: log contains exit reason" 'grep -q "app exited" $T/gateway.log'

echo "== C: SIGTERM to gateway process"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "C: mode is vpn" 'wait_mode vpn'
kill -TERM $G
check "C: exited" 'wait_gone $G'
clean_after C

echo "== D: gateway killed with kill -9 -> next start cleans leftovers"
reset_fake
"$CORE" run "$APP" "$T/ctl" & G=$!
check "D: mode is vpn" 'wait_mode vpn'
kill -9 $G; wait $G 2>/dev/null
check "D: leftovers exist (state)" '[ -f $T/run/state ]'
: > "$F/calls"; rm -f "$T/run/status"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "D: new start works" 'wait_mode vpn'
check "D: leftovers cleaned before start" 'grep -q "leftovers from previous run" $T/gateway.log'
check "D: saved prev forwarding = 0 (not 1 from crashed run)" 'grep -q "^PREV_FWD=0" $T/run/state'
touch "$T/ctl/stop"; check "D: stop" 'wait_gone $G'
clean_after D
echo "   (emergency cleanup command)"; reset_fake; "$CORE" run "$APP" "$T/ctl" & G=$!; wait_mode vpn; kill -9 $G; wait $G 2>/dev/null; "$CORE" cleanup >/dev/null; clean_after D-cleanup

echo "== F: foreign PID -> rejected"
reset_fake
DG_TEST_APPNAME=Waygate "$CORE" run "$APP" "$T/ctl"; rc=$?
check "F: rejected (rc=2, error=bad_app_pid)" '[ $rc = 2 ] && [ "$(st error)" = bad_app_pid ]'
check "F: nothing was modified" '! grep -qE "sysctl -w|pfctl" $F/calls'

echo "== G: stop file already present at start -> immediate exit"
reset_fake; touch "$T/ctl/stop"
"$CORE" run "$APP" "$T/ctl"; rc=$?
check "G: nothing was enabled" '! grep -q "sysctl -w net.inet.ip.forwarding=1" $F/calls && [ "$(cat $F/net.inet.ip.forwarding)" = 0 ]'

echo "== H: no route to LAN (Wi-Fi off) -> waits without enabling"
reset_fake; touch "$F/lan_off"
"$CORE" run "$APP" "$T/ctl" & G=$!
sleep 2
check "H: forwarding not enabled, error=no_lan" '[ "$(cat $F/net.inet.ip.forwarding)" = 0 ] && [ "$(st error)" = no_lan ]'
rm -f "$F/lan_off"
check "H: LAN appeared -> vpn" 'wait_mode vpn'
touch "$T/ctl/stop"; wait_gone $G; clean_after H

kill $APP 2>/dev/null

echo "== U: multiple clients, strict clients parsing, live add/remove"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
printf '%s\n' 192.168.1.115 '192.168.1.116; rm -rf /' 10.0.0.1 192.168.1.0 192.168.1.255 192.168.1.300 '192.168.1.7 extra' 192.168.1.116 192.168.1.116 'evil$(id)' ' 192.168.1.9' > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "U: mode is vpn, status has only valid clients (115, 116)" 'wait_mode vpn && [ "$(st clients)" = "192.168.1.115 192.168.1.116" ]'
check "U: nat rules contain both IPs and nothing extra" 'grep -q "from { 192.168.1.115, 192.168.1.116 } to" $F/anchor_loaded && ! grep -qE "rm -rf|10\.0\.0\.1|\\.300|extra|evil|192\.168\.1\.9" $F/anchor_loaded'
printf '192.168.1.115\n192.168.1.116\n192.168.1.120\n' > "$T/ctl/clients"
check "U: added 120 live — no restart, no password" 'for i in $(seq 1 30); do grep -q "192.168.1.120" $F/anchor_loaded && break; sleep 0.2; done; grep -q "192.168.1.120" $F/anchor_loaded && kill -0 $G 2>/dev/null'
: > "$F/calls"
printf '192.168.1.115\n' > "$T/ctl/clients"
check "U: removed 116 and 120 — rules updated" 'for i in $(seq 1 30); do grep -q "192.168.1.116" $F/anchor_loaded || break; sleep 0.2; done; ! grep -q "192.168.1.116" $F/anchor_loaded && ! grep -q "192.168.1.120" $F/anchor_loaded'
check "U: removed client states flushed (pfctl -k)" 'grep -q "pfctl -k 192.168.1.116" $F/calls && grep -q "pfctl -k 192.168.1.120" $F/calls'
check "U: kill-switch: remaining client has no NAT when blocked" 'echo en0 > $F/egress; wait_mode blocked && grep -q "block drop in quick on en0 inet from { 192.168.1.115 }" $F/anchor_loaded'
printf '192.168.1.115\n192.168.1.131\n' > "$T/ctl/clients"
check "U: in blocked mode new client is also blocked (fail-closed)" 'for i in $(seq 1 30); do grep -q "192.168.1.131" $F/anchor_loaded && break; sleep 0.2; done; grep -q "from { 192.168.1.115, 192.168.1.131 } to ! <dg_lan>" $F/anchor_loaded'
: > "$T/ctl/clients"
check "U: empty list — no rules, gateway stays alive" 'for i in $(seq 1 30); do [ -z "$(st clients)" ] && break; sleep 0.2; done; [ -z "$(st clients)" ] && ! grep -qE "^(nat|pass|block)" $F/anchor_loaded && kill -0 $G 2>/dev/null'
rm -f "$T/ctl/clients"; ln -s /etc/hosts "$T/ctl/clients"; echo utun5 > "$F/egress"
check "U: symlink clients file is ignored" 'sleep 1.5; [ -z "$(st clients)" ]'
rm -f "$T/ctl/clients"
touch "$T/ctl/stop"; check "U: stop" 'wait_gone $G'
clean_after U
rm -f "$T/ctl/stop"; kill $APP 2>/dev/null

echo "== U2: per-device toggle (off suffix in clients)"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
printf '192.168.1.115\n192.168.1.116\n' > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "U2: both enabled — NAT for both, blocked empty" 'wait_mode vpn && [ "$(st clients)" = "192.168.1.115 192.168.1.116" ] && [ -z "$(st blocked)" ] && grep -q "from { 192.168.1.115, 192.168.1.116 } to ! <dg_lan>" $F/anchor_loaded && ! grep -q "block drop" $F/anchor_loaded'
: > "$F/calls"
printf '192.168.1.115\n192.168.1.116 off\n' > "$T/ctl/clients"
check "U2: 116 disabled live — no password, NAT only for 115" 'for i in $(seq 1 30); do [ "$(st blocked)" = "192.168.1.116" ] && break; sleep 0.2; done; [ "$(st clients)" = "192.168.1.115" ] && [ "$(st blocked)" = "192.168.1.116" ] && grep -q "nat on .* from { 192.168.1.115 } to" $F/anchor_loaded && grep -q "block drop in quick on en0 inet from { 192.168.1.116 } to ! <dg_lan>" $F/anchor_loaded && ! grep -q "from { 192.168.1.116 } to any" $F/anchor_loaded'
check "U2: disabled client states flushed (pfctl -k)" 'grep -q "pfctl -k 192.168.1.116" $F/calls'
: > "$F/calls"
printf '192.168.1.115 off\n192.168.1.116 off\n' > "$T/ctl/clients"
check "U2: all disabled — no NAT, both blocked, gateway alive" 'for i in $(seq 1 30); do [ "$(st clients)" = "" ] && [ "$(st blocked)" = "192.168.1.115 192.168.1.116" ] && break; sleep 0.2; done; [ -z "$(st clients)" ] && [ "$(st blocked)" = "192.168.1.115 192.168.1.116" ] && ! grep -q "^nat " $F/anchor_loaded && grep -q "from { 192.168.1.115, 192.168.1.116 } to ! <dg_lan>" $F/anchor_loaded && kill -0 $G 2>/dev/null'
printf '%s\n' 192.168.1.115 '192.168.1.116 off; rm -rf /' '192.168.1.120 OFF' '192.168.1.121 off extra' 'off 192.168.1.122' 10.0.0.5 '192.168.1.123 off' '192.168.1.123' ' 192.168.1.124 off' > "$T/ctl/clients"
check "U2: junk and bad suffix dropped; conflict 123 on+off = disabled" 'for i in $(seq 1 30); do [ "$(st blocked)" = "192.168.1.123" ] && break; sleep 0.2; done; [ "$(st clients)" = "192.168.1.115" ] && [ "$(st blocked)" = "192.168.1.123" ] && ! grep -qE "rm -rf|192\.168\.1\.120|192\.168\.1\.121|192\.168\.1\.122|10\.0\.0\.5|192\.168\.1\.124" $F/anchor_loaded'
: > "$F/calls"
printf '192.168.1.115\n192.168.1.123\n' > "$T/ctl/clients"
check "U2: re-enabled 123 — NAT for both, states flushed" 'for i in $(seq 1 30); do [ "$(st clients)" = "192.168.1.115 192.168.1.123" ] && break; sleep 0.2; done; [ -z "$(st blocked)" ] && grep -q "from { 192.168.1.115, 192.168.1.123 } to" $F/anchor_loaded && grep -q "pfctl -k 192.168.1.123" $F/calls'
echo en0 > "$F/egress"
check "U2: kill-switch blocks both enabled and previously disabled (after 123 re-enabled)" 'wait_mode blocked && grep -q "block drop in quick on en0 inet from { 192.168.1.115, 192.168.1.123 }" $F/anchor_loaded && ! grep -q "^nat " $F/anchor_loaded'
echo utun5 > "$F/egress"; wait_mode vpn
printf '192.168.1.115 off\n192.168.1.123 off\n' > "$T/ctl/clients"
check "U2: after VPN returns all off — block, gateway stays running" 'for i in $(seq 1 30); do [ -z "$(st clients)" ] && [ "$(st blocked)" = "192.168.1.115 192.168.1.123" ] && break; sleep 0.2; done; kill -0 $G 2>/dev/null && grep -q "block drop" $F/anchor_loaded && ! grep -q "^nat " $F/anchor_loaded && [ "$(st mode)" = vpn ]'
touch "$T/ctl/stop"; check "U2: stop" 'wait_gone $G'
clean_after U2
rm -f "$T/ctl/stop"; kill $APP 2>/dev/null

echo "== V: generic LAN, per-device egress, kill-switch only when VPN expected"
reset_fake; rm -f "$T/ctl/vpn-expected"; echo en0 > "$F/egress"; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "V1: VPN not expected — direct mode, not blocked" 'wait_mode direct && [ "$(st vpn_expected)" = 0 ] && grep -q "nat on en0" $F/anchor_loaded && ! grep -q "block drop" $F/anchor_loaded'
echo utun5 > "$F/egress"
check "V1: VPN appeared -> vpn, and is now expected" 'wait_mode vpn && [ "$(st vpn_expected)" = 1 ]'
echo en0 > "$F/egress"
check "V1: VPN dropped after being seen -> kill-switch blocks" 'wait_mode blocked && grep -q "block drop in quick on en0" $F/anchor_loaded'
touch "$T/ctl/stop"; check "V1: stop" 'wait_gone $G'; rm -f "$T/ctl/stop"

reset_fake; echo "10.20.0.5 0xffff0000 10.20.255.255" > "$F/en0_inet"
printf '%s\n' 10.20.7.9 192.168.1.115 10.20.0.0 10.20.255.255 10.20.0.5 10.20.3.4 > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "V2: clients only from local subnet (no foreign, network/broadcast, or Mac IP)" 'wait_mode vpn && [ "$(st clients)" = "10.20.3.4 10.20.7.9" ] && [ "$(st lan_nets)" = "10.20.0.0/16" ]'
check "V2: LAN table in rules matches this Mac subnet" 'grep -q "^table <dg_lan> const { 10.20.0.0/16 }" $F/anchor_loaded && ! grep -q "192\.168" $F/anchor_loaded'
touch "$T/ctl/stop"; check "V2: stop" 'wait_gone $G'; rm -f "$T/ctl/stop" "$F/en0_inet"

reset_fake; touch "$F/en1_up"; echo 100.64.5.1 > "$F/gw_en1"
printf '%s\n' 192.168.1.115 '192.168.1.130 via=en1' '192.168.1.131 via=utun4' '192.168.1.132 via=en9' '192.168.1.133 via=' > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "V3: mode vpn; via in status, missing en9 in bad_via" 'wait_mode vpn && [ "$(st via)" = "192.168.1.130=en1 192.168.1.131=utun4" ] && [ "$(st bad_via)" = "192.168.1.132" ]'
check "V3: route-to via physical network gateway + NAT on it" 'grep -q "route-to (en1 100.64.5.1) inet from { 192.168.1.130 } to ! <dg_lan>" $F/anchor_loaded && grep -q "nat on en1 inet from { 192.168.1.130 } to ! <dg_lan> -> (en1)" $F/anchor_loaded'
check "V3: tunnel — route-to without gateway" 'grep -q "route-to utun4 inet from { 192.168.1.131 }" $F/anchor_loaded && grep -q "nat on utun4 inet from { 192.168.1.131 }" $F/anchor_loaded'
check "V3: default device follows Mac, custom-routed excluded from its NAT" 'grep -q "nat on utun5 inet from { 192.168.1.115 } to" $F/anchor_loaded && ! grep -q "from { 192.168.1.115[^}]*192.168.1.130" $F/anchor_loaded'
check "V3: missing interface (en9) and junk -> blocked, do not follow Mac" 'grep -q "block drop in quick on en0 inet from { 192.168.1.132, 192.168.1.133 }" $F/anchor_loaded && ! grep -q "192.168.1.13[23].*to any" $F/anchor_loaded'
check "V3: rules pass real pfctl -nf (syntax only)" 'if [ -x /sbin/pfctl ]; then /sbin/pfctl -nf $F/anchor_loaded >/dev/null 2>$T/pfn.err; rc=$?; [ $rc = 0 ]; else true; fi'
: > "$F/calls"; rm -f "$F/en1_up"
check "V3: selected en1 disappeared -> device blocked (fail-closed), others unaffected" 'for i in $(seq 1 30); do grep -q "block drop in quick on en0 inet from { 192.168.1.130" $F/anchor_loaded && break; sleep 0.2; done; grep -q "block drop in quick on en0 inet from { 192.168.1.130" $F/anchor_loaded && ! grep -q "route-to (en1" $F/anchor_loaded && grep -q "nat on utun5 inet from { 192.168.1.115 }" $F/anchor_loaded && [ "$(st bad_via)" != "" ]'
check "V3: states flushed on change" 'for i in $(seq 1 20); do grep -q "pfctl -k 192.168.1.130" $F/calls && break; sleep 0.2; done; grep -q "pfctl -k 192.168.1.130" $F/calls'
touch "$F/en1_up"; echo en0 > "$F/egress"; : > "$F/inet"
check "V3: no VPN: follow-Mac blocked; physical-via works; tunnel-via blocked" 'for i in $(seq 1 40); do [ "$(st mode)" = blocked ] && break; sleep 0.2; done; sleep 1.5; grep -q "route-to (en1 100.64.5.1) inet from { 192.168.1.130 }" $F/anchor_loaded && grep -q "block drop in quick on en0 inet from { 192.168.1.115, 192.168.1.131" $F/anchor_loaded'
touch "$T/ctl/stop"; check "V3: stop" 'wait_gone $G'; clean_after V3; rm -f "$T/ctl/stop"
kill $APP 2>/dev/null

echo "== V5: allow= — follow Mac if allowed; else first live allowed; else block"
reset_fake; touch "$F/en1_up"; echo 100.64.5.1 > "$F/gw_en1"; echo 192.168.1.1 > "$F/gw_en0"; sleep 300 >/dev/null 2>&1 & APP=$!
printf '%s\n' '192.168.1.130 allow=utun5,utun4,en0' '192.168.1.131 allow=utun5' '192.168.1.132 allow=en1,en0' '192.168.1.133 allow=en9,utun4' '192.168.1.134 allow=en9' '192.168.1.135 allow=bad;rm' '192.168.1.136 allow=' > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "V5: allow status: follow / Mac tunnel / first live / fallback / none" 'wait_mode vpn && [ "$(st allow)" = "192.168.1.130=follow 192.168.1.131=utun5 192.168.1.132=en1 192.168.1.133=utun4 192.168.1.134=none" ]'
check "V5: all tunnels and Mac net allowed -> normal NAT like Mac" 'grep -q "nat on utun5 inet from { 192.168.1.130 } to" $F/anchor_loaded && ! grep -q "route-to.*192.168.1.130" $F/anchor_loaded'
check "V5: Mac tunnel allowed, second tunnel not -> strictly via utun5 (route-to)" 'grep -q "route-to utun5 inet from { 192.168.1.131 }" $F/anchor_loaded'
check "V5: Mac net not allowed -> first live allowed (en1 via gateway)" 'grep -q "route-to (en1 100.64.5.1) inet from { 192.168.1.132 }" $F/anchor_loaded && grep -q "route-to utun4 inet from { 192.168.1.133 }" $F/anchor_loaded'
check "V5: no live allowed iface, junk, and empty allow -> block" 'grep -q "block drop in quick on en0 inet from { 192.168.1.134, 192.168.1.135, 192.168.1.136 }" $F/anchor_loaded && [ "$(st bad_via)" = "192.168.1.134" ]'
check "V5: rules pass real pfctl -nf" 'if [ -x /sbin/pfctl ]; then /sbin/pfctl -nf $F/anchor_loaded >/dev/null 2>$T/pfn.err || { cat $T/pfn.err >&2; false; }; else true; fi'
echo en0 > "$F/egress"; : > "$F/inet"
check "V5: VPN dropped: en0-allowed routes via en0, others keep first live or block" 'for i in $(seq 1 40); do [ "$(st mode)" = blocked ] && break; sleep 0.2; done; sleep 1.5; [ "$(st allow)" = "192.168.1.130=en0 192.168.1.131=none 192.168.1.132=en0 192.168.1.133=none 192.168.1.134=none" ] && grep -q "route-to (en0 192.168.1.1) inet from { 192.168.1.130, 192.168.1.132 }" $F/anchor_loaded'
check "V5: pfctl -nf after change" 'if [ -x /sbin/pfctl ]; then /sbin/pfctl -nf $F/anchor_loaded >/dev/null 2>$T/pfn.err || { cat $T/pfn.err >&2; false; }; else true; fi'
echo utun5 > "$F/egress"; printf 'utun4\nutun5\n' > "$F/inet"
check "V5: VPN returned — restored" 'wait_mode vpn; for i in $(seq 1 40); do [ "$(st allow)" = "192.168.1.130=follow 192.168.1.131=utun5 192.168.1.132=en1 192.168.1.133=utun4 192.168.1.134=none" ] && break; sleep 0.2; done; [ "$(st allow)" = "192.168.1.130=follow 192.168.1.131=utun5 192.168.1.132=en1 192.168.1.133=utun4 192.168.1.134=none" ]'
touch "$T/ctl/stop"; check "V5: stop" 'wait_gone $G'; clean_after V5; rm -f "$T/ctl/stop"
kill $APP 2>/dev/null

echo "== V6: flush pf states (pfctl -k) for follow-Mac clients on direct <-> vpn and tunnel switch"
reset_fake; rm -f "$T/ctl/vpn-expected"; echo en0 > "$F/egress"; echo 192.168.1.1 > "$F/gw_en0"; printf '192.168.1.115\n192.168.1.130 via=en0\n' > "$T/ctl/clients"
sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "V6: start in direct (no VPN)" 'wait_mode direct'
: > "$F/calls"
echo utun5 > "$F/egress"
check "V6: direct -> vpn: follow-Mac (115) states flushed, via=en0 (130) untouched" 'wait_mode vpn && grep -q "pfctl -k 192.168.1.115" $F/calls && ! grep -q "pfctl -k 192.168.1.130" $F/calls'
: > "$F/calls"
echo utun4 > "$F/egress"
check "V6: tunnel switch utun5 -> utun4: 115 states flushed, egress updated in status" 'for i in $(seq 1 30); do [ "$(st egress)" = utun4 ] && break; sleep 0.2; done; [ "$(st egress)" = utun4 ] && grep -q "pfctl -k 192.168.1.115" $F/calls && ! grep -q "pfctl -k 192.168.1.130" $F/calls'
touch "$T/ctl/stop"; check "V6: stop" 'wait_gone $G'; clean_after V6; rm -f "$T/ctl/stop"
kill $APP 2>/dev/null

echo "== V4: rules command: all states, syntax passes pfctl -nf"
rules_out="$("$CORE" rules 2>&1)"
check "V4: rules prints states 1-5 and LAN table" 'echo "$rules_out" | grep -q "STATE 5" && echo "$rules_out" | grep -q "table <dg_lan> const"'
check "V4: each state passes real pfctl -nf (syntax only)" 'if [ -x /sbin/pfctl ]; then bad=0; for n in 1 2 3 5 6; do echo "$rules_out" | awk -v n=$n "/^### anchor/{c++} c==n" | grep -v "^###" > $T/state.pf; /sbin/pfctl -nf $T/state.pf >/dev/null 2>$T/pfn.err || { bad=1; cat $T/pfn.err >&2; }; done; [ $bad = 0 ]; else true; fi'
check "V4: rules uses only preview LAN addresses (no external hostnames)" '! echo "$rules_out" | grep -qE "https?://|[a-z0-9-]+\.(com|net|org|io|local)"'

echo "== W: pf hardening (fallback anchor, scrub max-mss, UP/link-local filter, dynamic forwarding)"
reset_fake; touch "$F/no_apple_anchor"; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" run "$APP" "$T/ctl" & G=$!
check "W1: missing com.apple/* -> fallback main ruleset with scrub/nat/filter waygate anchor" 'wait_mode vpn && [ "$(cat $F/anchor_name)" = "waygate" ] && grep -q "scrub-anchor \"waygate\"" $T/run/pf.main.conf && grep -q "nat-anchor \"waygate\"" $T/run/pf.main.conf && grep -q "^anchor \"waygate\"" $T/run/pf.main.conf'
touch "$T/ctl/stop"; check "W1: stop" 'wait_gone $G'; clean_after W1; rm -f "$T/ctl/stop"

reset_fake; echo 1280 > "$F/mtu_utun5"; echo 1420 > "$F/mtu_utun4"; touch "$F/en1_up"; echo 100.64.5.1 > "$F/gw_en1"
printf '%s\n' 192.168.1.115 '192.168.1.130 via=utun4' '192.168.1.131 via=en1' > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "W2: scrub max-mss 1240 for follow-Mac (utun5 mtu 1280) and 1380 for via=utun4 (mtu 1420), none for en1 (1500)" 'wait_mode vpn && grep -q "scrub in on en0 inet proto tcp from { 192.168.1.115 } to ! <dg_lan> max-mss 1240" $F/anchor_loaded && grep -q "scrub in on en0 inet proto tcp from { 192.168.1.130 } to ! <dg_lan> max-mss 1380" $F/anchor_loaded && ! grep -q "scrub.*192\.168\.1\.131" $F/anchor_loaded'
check "W2: anchor with scrub + nat + route-to passes real pfctl -nf" 'if [ -x /sbin/pfctl ]; then /sbin/pfctl -nf $F/anchor_loaded >/dev/null 2>$T/pfn.err || { cat $T/pfn.err >&2; false; }; else true; fi'
echo 1380 > "$F/mtu_utun5"
check "W2: live MTU change (1280 -> 1380) updates max-mss to 1340" 'for i in $(seq 1 30); do grep -q "max-mss 1340" $F/anchor_loaded && break; sleep 0.2; done; grep -q "max-mss 1340" $F/anchor_loaded'
touch "$T/ctl/stop"; check "W2: stop" 'wait_gone $G'; clean_after W2; rm -f "$T/ctl/stop"

reset_fake; touch "$F/down_utun4" "$F/linklocal_utun0"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "W3: DOWN and 169.254.* tunnels excluded from NAT" 'wait_mode vpn && [ "$(st nat_ifs)" = "en0 utun5" ] && ! grep -qE "utun4|utun0" $F/anchor_loaded'
touch "$T/ctl/stop"; check "W3: stop" 'wait_gone $G'; clean_after W3; rm -f "$T/ctl/stop"

reset_fake; : > "$T/ctl/clients"
"$CORE" run "$APP" "$T/ctl" & G=$!
check "W4: empty clients -> gateway starts but forwarding stays 0" 'wait_mode vpn && [ "$(cat $F/net.inet.ip.forwarding)" = 0 ]'
echo 192.168.1.115 > "$T/ctl/clients"
check "W4: client added -> forwarding turns on to 1" 'for i in $(seq 1 30); do [ "$(cat $F/net.inet.ip.forwarding)" = 1 ] && break; sleep 0.2; done; [ "$(cat $F/net.inet.ip.forwarding)" = 1 ]'
echo "192.168.1.115 off" > "$T/ctl/clients"
check "W4: client disabled -> forwarding returns to 0" 'for i in $(seq 1 30); do [ "$(cat $F/net.inet.ip.forwarding)" = 0 ] && break; sleep 0.2; done; [ "$(cat $F/net.inet.ip.forwarding)" = 0 ]'
touch "$T/ctl/stop"; check "W4: stop" 'wait_gone $G'; clean_after W4; rm -f "$T/ctl/stop"
kill $APP 2>/dev/null

echo "== L: launch via temporary launchd job (gui/UID domain, mocked pfctl/sysctl)"
LBL=app.waygate.gateway.test
job_up()   { launchctl print "gui/$(id -u)/$LBL" >/dev/null 2>&1; }
job_gone() { local i; for i in $(seq 1 50); do job_up || return 0; sleep 0.2; done; return 1; }
launchctl bootout "gui/$(id -u)/$LBL" >/dev/null 2>&1
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" launch "$APP" "$T/ctl" > "$T/launch.out" 2>&1; rc=$?
check "L: launch returned 0" '[ $rc = 0 ]'
check "L: job loaded, gateway in vpn mode" 'job_up && [ "$(st mode)" = vpn ]'
check "L: plist: RunAtLoad, no KeepAlive, in run dir" 'grep -q "<key>RunAtLoad</key><true/>" $T/run/job.plist && grep -q "<key>KeepAlive</key><false/>" $T/run/job.plist'
check "L: forwarding=1 (rules applied from job)" '[ "$(cat $F/net.inet.ip.forwarding)" = 1 ]'
check "L: gateway process detached from this shell (ppid=1)" '[ "$(ps -o ppid= -p $(st pid) | tr -d " ")" = 1 ]'
touch "$T/ctl/stop"
check "L: stop disabled gateway and unloaded launchd job" 'job_gone'
check "L: plist removed" '[ ! -e $T/run/job.plist ]'
clean_after L
rm -f "$T/ctl/stop"

echo "== M: app killed -> job unloads itself, does not respawn"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" launch "$APP" "$T/ctl" >/dev/null 2>&1
check "M: started" 'job_up && [ "$(st mode)" = vpn ]'
kill -9 $APP
check "M: job unloaded" 'job_gone'
sleep 2
check "M: did not respawn (no process or state)" '! job_up && [ "$(st mode)" = off ] && [ ! -e $T/run/state ]'
clean_after M

echo "== N: gateway killed with kill -9 -> no respawn; cleanup clears leftovers"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" launch "$APP" "$T/ctl" >/dev/null 2>&1
GP="$(st pid)"; kill -9 "$GP"; sleep 3
check "N: no new gateway process (KeepAlive disabled)" '! kill -0 $GP 2>/dev/null && [ "$(sed -n s/^pid=//p $T/run/status)" = "$GP" ]'
"$CORE" cleanup >/dev/null 2>&1
check "N: cleanup unloaded job" 'job_gone'
clean_after N
kill $APP 2>/dev/null

echo "== O: repeated launch replaces previous job"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
"$CORE" launch "$APP" "$T/ctl" >/dev/null 2>&1; P1="$(st pid)"
"$CORE" launch "$APP" "$T/ctl" >/dev/null 2>&1; rc=$?
check "O: second launch ok, new pid, old process exited" '[ $rc = 0 ] && [ "$(st pid)" != "$P1" ] && ! kill -0 $P1 2>/dev/null && [ "$(st mode)" = vpn ]'
touch "$T/ctl/stop"; job_gone; clean_after O; rm -f "$T/ctl/stop"
kill $APP 2>/dev/null

echo "== P: launch with foreign PID -> error, no job"
reset_fake; sleep 300 >/dev/null 2>&1 & APP=$!
DG_TEST_APPNAME=NoSuchApp "$CORE" launch "$APP" "$T/ctl" > "$T/launch.out" 2>&1; rc=$?
check "P: foreign PID -> rc=2, no job" '[ $rc = 2 ] && ! job_up'
check "P: nothing was modified" '! grep -qE "sysctl -w|pfctl" $F/calls'
kill $APP 2>/dev/null

echo "== Q: core failed inside job -> launch reports reason and unloads job"
reset_fake; rm -f "$F/sysctl_fail"; sleep 300 >/dev/null 2>&1 & APP=$!
touch "$F/sysctl_fail"
"$CORE" launch "$APP" "$T/ctl" > "$T/launch.out" 2>&1; rc=$?
rm -f "$F/sysctl_fail"
check "Q: launch returned error (rc=1)" '[ $rc = 1 ]'
check "Q: launch output contains error=start_failed" 'grep -q "error=start_failed" $T/launch.out'
check "Q: job unloaded, plist removed" 'job_gone && [ ! -e $T/run/job.plist ]'
check "Q: pf not left loaded" '[ ! -f $F/main_loaded ] && [ ! -f $T/run/state ]'
kill $APP 2>/dev/null

echo "== R: app quit path (sync stopAndWait + fallback thread)"
BIN=""
if [ -x "$PWD/Waygate.app/Contents/MacOS/Waygate" ]; then
  BIN="$PWD/Waygate.app/Contents/MacOS/Waygate"
elif [ -x "$PWD/.build/release/Waygate" ]; then
  BIN="$PWD/.build/release/Waygate"
fi
if [ -z "$BIN" ]; then
  echo "  (skipping R/S: build the app first with ./build.sh)"
else
  "$BIN" --self-test-quit; rc=$?
  check "R: --self-test-quit exited 0" '[ $rc = 0 ]'

  echo "== L10N: localization (en default, ru, formatting, fallback, generator check)"
  python3 tools/l10n.py --check >/dev/null; rc=$?
  check "L10N: tools/l10n.py --check (.strings and Strings.generated.swift)" '[ $rc = 0 ]'
  "$BIN" --self-test-l10n >/dev/null; rc=$?
  check "L10N: --self-test-l10n exited 0" '[ $rc = 0 ]'

  echo "== T: public IP parsing (no network, no ssh)"
  "$BIN" --self-test-public-ip; rc=$?
  check "T: --self-test-public-ip exited 0" '[ $rc = 0 ]'

  "$BIN" --self-test-updater; rc=$?
  check "T2: --self-test-updater exited 0" '[ $rc = 0 ]'

  echo "== X: window and sheets render without crashing (PNG, no gateway)"
  UID_DIR="$(mktemp -d /tmp/dgui-test.XXXXXX)"
  if command -v timeout >/dev/null 2>&1; then
    timeout 60 "$BIN" --self-test-ui "$UID_DIR" 2>/dev/null; rc=$?
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout 60 "$BIN" --self-test-ui "$UID_DIR" 2>/dev/null; rc=$?
  else
    "$BIN" --self-test-ui "$UID_DIR" 2>/dev/null; rc=$?
  fi
  check "X: --self-test-ui: main window, panels, 7 sheets, and bypass confirm rendered" '[ $rc = 0 ] && [ "$(ls "$UID_DIR" | wc -l | tr -d " ")" = 13 ]'
  FH=$(sips -g pixelHeight "$UID_DIR/sheet-failed-steps.png" 2>/dev/null | awk '/pixelHeight/{print $2}')
  check "X: error sheet not clipped: error text and all 8 steps visible (height ${FH:-?}px)" '[ "${FH:-0}" -ge 400 ]'
  rm -rf "$UID_DIR"

  echo "== S: real NSApp quit (Apple Event by PID and window close), no live gateway"
  wait_gone() { # pid timeout_s
    local p="$1" n="$2" i=0
    while [ "$i" -lt $((n*10)) ]; do
      kill -0 "$p" 2>/dev/null || return 0
      sleep 0.1; i=$((i+1))
    done
    return 1
  }
  is_e2e() { ps -p "$1" -o command= 2>/dev/null | grep -q -- "--quit-e2e"; }
  kill_e2e() { is_e2e "$1" && kill -9 "$1" 2>/dev/null; return 0; }

  SDIR=$(mktemp -d /tmp/dg-e2e.XXXXXX)
  rm -f "$SDIR/ready"
  "$BIN" --quit-e2e --ready-file "$SDIR/ready" --fake-dir "$SDIR/fake" >/dev/null 2>&1 &
  S1=$!
  for i in $(seq 1 50); do [ -s "$SDIR/ready" ] && break; sleep 0.1; done
  RPID=$(tr -d "[:space:]" < "$SDIR/ready" 2>/dev/null)
  if [ -z "$RPID" ] || ! is_e2e "$RPID"; then
    bad "S1: test process failed to start (skipping quit)"
    kill_e2e "$S1"
  else
    "$BIN" --send-quit "$RPID"; send=$?
    check "S1: Apple Event quit sent to PID $RPID" '[ $send = 0 ]'
    check "S1: process exited within 12s" 'wait_gone "$RPID" 12'
    if kill -0 "$RPID" 2>/dev/null; then kill_e2e "$RPID"; bad "S1: had to kill hung e2e PID $RPID"; fi
  fi

  rm -f "$SDIR/ready2"
  "$BIN" --quit-e2e --close-window --ready-file "$SDIR/ready2" --fake-dir "$SDIR/fake2" >/dev/null 2>&1 &
  S2=$!
  for i in $(seq 1 50); do [ -s "$SDIR/ready2" ] && break; sleep 0.1; done
  RPID=$(tr -d "[:space:]" < "$SDIR/ready2" 2>/dev/null)
  if [ -z "$RPID" ] || ! is_e2e "$RPID"; then
    bad "S2: test process failed to start"
    kill_e2e "$S2"
  else
    check "S2: closing window terminated process within 12s" 'wait_gone "$RPID" 12'
    if kill -0 "$RPID" 2>/dev/null; then kill_e2e "$RPID"; bad "S2: had to kill hung e2e PID $RPID"; fi
  fi
  rm -rf "$SDIR"
fi

echo
source "$(dirname "$0")/device-test.sh"
source "$(dirname "$0")/public-ip-probe-test.sh"
source "$(dirname "$0")/setup-test.sh"

echo
echo "SUMMARY: passed $PASS, failed $FAIL"
cp "$T/gateway.log" /tmp/dgapp-last.log; rm -rf "$T"
[ $FAIL = 0 ]
