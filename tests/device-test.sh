#!/bin/bash
cd "$(dirname "$0")/.."
SCRIPT="$PWD/Resources/device-setup.sh"
if ! declare -f check >/dev/null 2>&1; then
  PASS=0; FAIL=0
  ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
  bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
  check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
  STANDALONE=1
fi
D="$(mktemp -d /tmp/dgdev-test.XXXXXX)"
S="$D/state"; mkdir -p "$S/p" "$D/bin" "$D/backup"
GW=192.168.1.111
HB64="$(printf '10.9.8.7 intranet.example  # team\n10.9.8.8 wiki.example wiki\n' | base64 | tr -d '\n')"

cat > "$D/bin/nmcli" <<'EOF'
#!/bin/bash
S="${FAKE_STATE}"
echo "nmcli $*" >> "$S/calls"
meta() { sed -n "s/^$2=//p" "$S/p/$1.meta" | head -1; }
prop() { sed -n "s/^$2=//p" "$S/p/$1.props" | head -1; }
setprop() { grep -v "^$2=" "$S/p/$1.props" > "$S/p/$1.tmp"; echo "$2=$3" >> "$S/p/$1.tmp"; mv "$S/p/$1.tmp" "$S/p/$1.props"; }
[ "${FAKE_NM_DOWN:-0}" = 1 ] && [ "$1 $2 $3" = "-t -f RUNNING" ] && exit 1
case "$*" in
  "-t -f RUNNING general") echo running ;;
  "-t -f UUID,TYPE,DEVICE connection show")
    for m in "$S"/p/*.meta; do u=$(basename "$m" .meta); echo "$u:$(meta $u type):$(meta $u dev)"; done ;;
  "-t -f UUID,DEVICE connection show --active")
    for m in "$S"/p/*.meta; do u=$(basename "$m" .meta); d=$(meta $u dev); [ -n "$d" ] && echo "$u:$d"; done ;;
  "device reapply "*) ;;
  "connection up uuid "*) ;;
  "-g "*" connection show uuid "*)
    pr="$2"; u="$6"
    if [ "$pr" = connection.id ]; then meta $u id; else prop $u "$pr"; fi ;;
  "connection modify uuid "*)
    [ "${FAKE_FAIL_MODIFY:-0}" = 1 ] && { echo "Error: fail" >&2; exit 1; }
    u="$4"; shift 4
    [ -n "${FAKE_FAIL_UUID:-}" ] && [ "$FAKE_FAIL_UUID" = "$u" ] && { echo "Error: cannot modify $u" >&2; exit 1; }
    args=("$@")
    i=0
    while [ $i -lt $# ]; do
      a="${args[$i]}"; v="${args[$((i+1))]:-}"
      if [ "${FAKE_REJECT_ROUTES:-0}" = 1 ] && [ "$a" = "ipv4.routes" ] && [[ "$v" == 0.0.0.0/0* ]]; then
        echo "Error: failed to modify ipv4.routes: invalid prefix '0'; <1-32> allowed" >&2; exit 1
      fi
      if [ "${FAKE_REJECT_ZERO_DEST:-0}" = 1 ] && [ "$a" = "ipv4.routes" ] && [[ "$v" == *0.0.0.0/* ]]; then
        echo "Error: failed to modify ipv4.routes: default route cannot be added (NetworkManager handles it by itself)" >&2; exit 1
      fi
      if [ "${FAKE_REJECT_SPLIT:-0}" = 1 ] && [ "$a" = "ipv4.routes" ] && { [[ "$v" == 0.0.0.0/1* ]] || [[ "$v" == 1.0.0.0/8* ]]; }; then
        echo "Error: invalid route (all split forms rejected)" >&2; exit 1
      fi
      if [ "$a" = "ipv4.gateway" ] && [ -n "$v" ]; then
        addrs="$(prop $u ipv4.addresses)"
        if [ -z "$addrs" ]; then
          echo "Error: Failed to modify connection: ipv4.gateway: gateway cannot be set if there are no addresses configured" >&2
          exit 1
        fi
      fi
      i=$((i+2))
    done
    while [ $# -gt 0 ]; do
      setprop $u "$1" "$2"
      if [ "$1" = ipv4.routes ]; then
        rm -f "$S/split_via" "$S/split8_via"
        case "$2" in
          "0.0.0.0/0 "*" 100") r="${2#0.0.0.0/0 }"; echo "${r% 100}" > "$S/default_via" ;;
          "0.0.0.0/1 "*" 100,128.0.0.0/1 "*" 100"|"0.0.0.0/1 "*" 100, 128.0.0.0/1 "*" 100")
            r="${2#0.0.0.0/1 }"; r="${r%% 100*}"; echo "$r" > "$S/split_via"; : > "$S/default_via" ;;
          "1.0.0.0/8 "*" 100,2.0.0.0/7 "*)
            r="${2#1.0.0.0/8 }"; r="${r%% 100*}"; echo "$r" > "$S/split8_via"; : > "$S/default_via" ;;
          *) cp "$S/router" "$S/default_via"; rm -f "$S/split_via" ;;
        esac
      fi
      if [ "$1" = ipv4.gateway ] && [ -n "$2" ]; then echo "$2" > "$S/default_via"; rm -f "$S/split_via"; fi
      shift 2
    done ;;
  *) echo "fake nmcli: unexpected: $*" >&2; exit 2 ;;
esac
EOF
cat > "$D/bin/ip" <<'EOF'
#!/bin/bash
S="${FAKE_STATE}"
case "$*" in
  "-4 -o addr show dev "*) d="$6"; grep -qx "$d" "$S/lan_devs" && echo "3: $d    inet 192.168.1.77/24 brd 192.168.1.255 scope global dynamic $d" ;;
  "-4 -o addr show") while read d; do echo "3: $d    inet 192.168.1.77/24 brd 192.168.1.255 scope global $d"; done < "$S/lan_devs" ;;
  "-4 route get "*) echo "$4 dev wlp4s0 src 192.168.1.77 uid 0" ;;
  "-4 route show default")
    [ -s "$S/default_via" ] && echo "default via $(cat $S/default_via) dev wlp4s0 proto static metric 100" ;;
  "-4 route show 0.0.0.0/1")
    [ -s "$S/split_via" ] && echo "0.0.0.0/1 via $(cat $S/split_via) dev wlp4s0 proto static metric 100" ;;
  "-4 route show 128.0.0.0/1")
    if [ -s "$S/split_via" ]; then echo "128.0.0.0/1 via $(cat $S/split_via) dev wlp4s0 proto static metric 100"
    elif [ -s "$S/split8_via" ]; then echo "128.0.0.0/1 via $(cat $S/split8_via) dev wlp4s0 proto static metric 100"; fi ;;
  "-4 route show 1.0.0.0/8")
    [ -s "$S/split8_via" ] && echo "1.0.0.0/8 via $(cat $S/split8_via) dev wlp4s0 proto static metric 100" ;;
  "route")
    [ -s "$S/default_via" ] && echo "default via $(cat $S/default_via)"
    if [ -s "$S/split_via" ]; then echo "0.0.0.0/1 via $(cat $S/split_via)"; echo "128.0.0.0/1 via $(cat $S/split_via)"; fi
    if [ -s "$S/split8_via" ]; then echo "1.0.0.0/8 via $(cat $S/split8_via)"; echo "128.0.0.0/1 via $(cat $S/split8_via)"; fi
    ;;
esac
EOF
cat > "$D/bin/systemd-run" <<'EOF'
#!/bin/bash
echo "systemd-run $*" >> "${FAKE_STATE}/calls"; [ "${FAKE_NO_SYSTEMD:-0}" = 1 ] && exit 1; exit 0
EOF
cat > "$D/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "${FAKE_STATE}/calls"; exit 0
EOF
chmod +x "$D/bin/"*

mkprofile() {
  printf 'id=%s\ntype=%s\ndev=%s\n' "$2" "$3" "$4" > "$S/p/$1.meta"
  printf 'connection.slave-type=\nipv4.gateway=\nipv4.never-default=no\nipv4.ignore-auto-routes=no\nipv4.routes=\nipv4.ignore-auto-dns=no\nipv4.dns=\nipv6.method=auto\n' > "$S/p/$1.props"
}
reset() {
  rm -rf "$S" "$D/backup"; mkdir -p "$S/p" "$D/backup"; : > "$S/calls"
  echo 192.168.1.1 > "$S/router"; echo 192.168.1.1 > "$S/default_via"; echo wlp4s0 > "$S/lan_devs"
  mkprofile uuid-wifi-lan  "HomeWiFi"       802-11-wireless wlp4s0
  mkprofile uuid-wifi-off  "OtherWiFi"      802-11-wireless ""
  mkprofile uuid-wired     "Wired 1"        802-3-ethernet  ""
  mkprofile uuid-docker    "docker0"        bridge          docker0
  printf '127.0.0.1 localhost\n127.0.1.1 testhost\n' > "$D/hosts"
}
run() {
  FAKE_STATE="$S" DGS_NMCLI="$D/bin/nmcli" DGS_IP="$D/bin/ip" DGS_SYSTEMD_RUN="$D/bin/systemd-run" DGS_SYSTEMCTL="$D/bin/systemctl" \
  DGS_BACKUP_DIR="$D/backup" DGS_HOSTS_FILE="$D/hosts" DGS_SELF="$SCRIPT" DGS_ALLOW_NONROOT=1 DGS_FOREGROUND=1 \
  DGS_NM_DIR="$D/nmdir" DGS_NETPLAN_DIR="$D/netplan" "$SCRIPT" "$@"
}
snapshot_props() { for f in "$S"/p/*.props; do echo "== $f"; sort "$f"; done; }

echo "== V: device-setup.sh (mocked nmcli/ip)"
reset; mkdir -p "$D/nmdir" "$D/netplan"
out="$(run preflight --gw $GW)"
check "V: preflight: NM active, 2 profiles (active LAN Wi-Fi + wired)" 'echo "$out" | grep -q "^nm_active=1" && [ "$(echo "$out" | grep -c "^profile=")" = 2 ] && echo "$out" | grep -q "profile=uuid-wifi-lan|HomeWiFi" && echo "$out" | grep -q "profile=uuid-wired|Wired 1"'
check "V: preflight ignores unrelated profiles (non-LAN Wi-Fi, docker bridge)" '! echo "$out" | grep -qE "OtherWiFi|docker0"'
check "V: preflight is read-only (no modify calls)" '! grep -q "connection modify" $S/calls'
check "V: preflight: via_gw=0, backup=0" 'echo "$out" | grep -q "^via_gw=0" && echo "$out" | grep -q "^backup=0"'
out2="$(FAKE_NM_DOWN=1 run preflight)"
check "V: without NetworkManager: nm_active=0, no profiles" 'echo "$out2" | grep -q "^nm_active=0" && echo "$out2" | grep -q "^profiles_n=0"'

printf 'id=%s\ntype=%s\ndev=%s\n' "HomeWiFi" 802-11-wireless wlp4s0 > "$S/p/uuid-wifi-lan.meta"
sed -i.bak 's|^ipv4.routes=.*|ipv4.routes={ ip = 10.1.0.0/16, nh = 192.168.1.1, mt = 50 }|; s|^ipv4.dns=.*|ipv4.dns=8.8.8.8|' "$S/p/uuid-wifi-lan.props"; rm -f "$S/p/uuid-wifi-lan.props.bak"
snapshot_props > "$D/orig.snap"; cp "$D/hosts" "$D/hosts.orig"

run apply --gw $GW >/dev/null 2>&1; rc=$?
check "V: apply without backup fails" '[ $rc != 0 ]'
run backup --gw $GW >/dev/null 2>&1
check "V: backup created original.ok and .orig for 2 profiles" '[ -f $D/backup/original.ok ] && [ -f $D/backup/uuid-wifi-lan.orig ] && [ -f $D/backup/uuid-wired.orig ] && [ ! -f $D/backup/uuid-wifi-off.orig ]'
check "V: backup only for target profiles, dir mode 700" '[ "$(stat -f %Lp $D/backup 2>/dev/null || stat -c %a $D/backup)" = 700 ]'

run apply --gw "x;rm" --timer 150 >/dev/null 2>&1; rc=$?
check "V: apply with invalid --gw rejected" '[ $rc != 0 ]'

run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 150 >"$D/apply.out" 2>&1; rc=$?
check "V: apply succeeded" '[ $rc = 0 ] && [ "$(cat $D/backup/apply.state)" = done ]'
check "V: active Wi-Fi: Mac gateway metric 100, ignore-auto, DNS, IPv6 disabled" 'grep -qx "ipv4.routes=0.0.0.0/0 $GW 100" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.ignore-auto-routes=yes" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.ignore-auto-dns=yes" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.dns=1.1.1.1 9.9.9.9" $S/p/uuid-wifi-lan.props && grep -qx "ipv6.method=disabled" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.never-default=no" $S/p/uuid-wifi-lan.props'
check "V: wired profile also configured, OtherWiFi and docker0 untouched" 'grep -qx "ipv4.routes=0.0.0.0/0 $GW 100" $S/p/uuid-wired.props && grep -qx "ipv6.method=auto" $S/p/uuid-wifi-off.props && grep -qx "ipv6.method=auto" $S/p/uuid-docker.props'
check "V: default route is now via Mac" '[ "$(cat $S/default_via)" = $GW ]'
check "V: auto-rollback armed for 150s" 'grep -q "systemd-run --unit=waygate-autorollback --on-active=150s" $S/calls && [ -f $D/backup/timer.armed ]'
check "V: apply does not modify /etc/hosts" 'cmp -s $D/hosts $D/hosts.orig'

snapshot_props > "$D/after1.snap"
run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --hosts-b64 "$HB64" --timer 150 >/dev/null 2>&1
snapshot_props > "$D/after2.snap"
check "V: repeated apply is idempotent; legacy --hosts-b64 ignored, hosts untouched" 'cmp -s $D/after1.snap $D/after2.snap && cmp -s $D/hosts $D/hosts.orig'
check "V: status: done, timer armed" 'run status | grep -q "apply_state=done" && run status | grep -q "timer_armed=1"'

run confirm >/dev/null 2>&1
check "V: confirm disarms auto-rollback (systemctl stop, timer.armed removed)" 'grep -q "systemctl stop waygate-autorollback.timer" $S/calls && [ ! -f $D/backup/timer.armed ] && run status | grep -q "confirmed=1"'

run rollback >"$D/rb.out" 2>&1; rc=$?
snapshot_props > "$D/rolled.snap"
check "V: rollback restored ALL properties (including extended route format)" '[ $rc = 0 ] && diff <(grep -v "ipv4.routes" $D/orig.snap) <(grep -v "ipv4.routes" $D/rolled.snap) >/dev/null && grep -q "nmcli connection modify uuid uuid-wifi-lan .*ipv4.routes 10.1.0.0/16 192.168.1.1 50" $S/calls'
check "V: rollback leaves /etc/hosts untouched" 'cmp -s $D/hosts $D/hosts.orig'
check "V: default gateway restored to router" '[ "$(cat $S/default_via)" = 192.168.1.1 ]'
run rollback >/dev/null 2>&1; rc=$?
check "V: repeated rollback is safe" '[ $rc = 0 ] && cmp -s $D/hosts $D/hosts.orig'
check "V: rollback disarmed auto-rollback" '[ ! -f $D/backup/timer.armed ] && run status | grep -q "rolled_back=1"'

reset; mkdir -p "$D/nmdir" "$D/netplan"; cp "$D/hosts" "$D/hosts.orig"; snapshot_props > "$D/orig.snap"
run backup --gw $GW >/dev/null 2>&1
FAKE_FAIL_MODIFY=1 run apply --gw $GW --timer 90 >/dev/null 2>&1; rc=$?
check "V: profile modify error — apply fails, state=failed" '[ $rc != 0 ] && [ "$(cat $D/backup/apply.state)" = failed ]'

reset
run backup --gw $GW >/dev/null
FAKE_REJECT_ROUTES=1 DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
SPLIT="0.0.0.0/1 $GW 100,128.0.0.0/1 $GW 100"
check "V: old NM rejects 0.0.0.0/0 on DHCP without addresses — falls back to /1 pair, not ipv4.gateway" '[ $rc = 0 ] && [ "$(cat $D/backup/apply.state)" = done ] && grep -qx "ipv4.routes=$SPLIT" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.routes=$SPLIT" $S/p/uuid-wired.props && grep -qx "ipv4.never-default=yes" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.ignore-auto-routes=yes" $S/p/uuid-wifi-lan.props && ! grep -q "ipv4.gateway=$GW" $S/p/uuid-wifi-lan.props && [ "$(cat $S/split_via)" = "$GW" ] && [ ! -s $S/default_via ] && [ "$(run status | grep ^default_via=)" = "default_via=$GW" ]'

reset
run backup --gw $GW >/dev/null
FAKE_REJECT_ROUTES=1 FAKE_REJECT_ZERO_DEST=1 DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
COVER="1.0.0.0/8 $GW 100,2.0.0.0/7 $GW 100,4.0.0.0/6 $GW 100,8.0.0.0/5 $GW 100,16.0.0.0/4 $GW 100,32.0.0.0/3 $GW 100,64.0.0.0/2 $GW 100,128.0.0.0/1 $GW 100"
check "V: nmcli 1.10 rejects dest 0.0.0.0 — uses non-zero routes, not ipv4.gateway" '[ $rc = 0 ] && [ "$(cat $D/backup/apply.state)" = done ] && grep -qx "ipv4.routes=$COVER" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.routes=$COVER" $S/p/uuid-wired.props && grep -qx "ipv4.never-default=yes" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.ignore-auto-routes=yes" $S/p/uuid-wifi-lan.props && ! grep -q "ipv4.gateway=$GW" $S/p/uuid-wifi-lan.props && [ "$(cat $S/split8_via)" = "$GW" ] && [ "$(run status | grep ^default_via=)" = "default_via=$GW" ]'

reset
run backup --gw $GW >/dev/null
for u in uuid-wifi-lan uuid-wired; do
  printf '\nipv4.addresses=192.168.1.77/24\n' >> "$S/p/$u.props"
done
FAKE_REJECT_ROUTES=1 FAKE_REJECT_SPLIT=1 DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
check "V: with manual addresses, if routes rejected — falls back to ipv4.gateway" '[ $rc = 0 ] && [ "$(cat $D/backup/apply.state)" = done ] && grep -qx "ipv4.gateway=$GW" $S/p/uuid-wifi-lan.props && grep -qx "ipv4.gateway=$GW" $S/p/uuid-wired.props && [ "$(cat $S/default_via)" = "$GW" ]'

reset
run backup --gw $GW >/dev/null
FAKE_REJECT_ROUTES=1 FAKE_REJECT_SPLIT=1 DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
check "V: DHCP without addresses or working routes — apply failed, ipv4.gateway not set" '[ $rc != 0 ] && [ "$(cat $D/backup/apply.state)" = failed ] && run status | grep -q "gateway cannot be set" && ! grep -q "ipv4.gateway=$GW" $S/p/uuid-wifi-lan.props'
check "V: error shows all failed attempts, not just the last one" 'run status | grep -q "route 0.0.0.0/0" && run status | grep -q "without dest 0.0.0.0"'

reset
run backup --gw $GW >/dev/null
FAKE_FAIL_UUID=uuid-wired DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
check "V: inactive wired profile failure does not break active Wi-Fi" '[ $rc = 0 ] && [ "$(cat $D/backup/apply.state)" = done ] && grep -qx "ipv4.routes=0.0.0.0/0 $GW 100" $S/p/uuid-wifi-lan.props'

reset
run backup --gw $GW >/dev/null
FAKE_FAIL_UUID=uuid-wifi-lan DGS_FOREGROUND=1 run apply --gw $GW --dns "1.1.1.1 9.9.9.9" --timer 90 >/dev/null 2>&1; rc=$?
check "V: active LAN profile failure — apply failed and apply_error in status" '[ $rc != 0 ] && [ "$(cat $D/backup/apply.state)" = failed ] && run status | grep -q "apply_error=" && run status | grep -q "HomeWiFi"'
run rollback --auto >"$D/rb.out" 2>&1
check "V: rollback --auto logs auto-rollback and restores everything" 'grep -q "AUTO-ROLLBACK" $D/rb.out && snapshot_props | diff - $D/orig.snap >/dev/null'
reset; mkdir -p "$D/nmdir" "$D/netplan"; run backup --gw $GW >/dev/null 2>&1
FAKE_NO_SYSTEMD=1 run apply --gw $GW --timer 2 >/dev/null 2>&1
check "V: without systemd-run — fallback sleep timer, pid saved" '[ "$(cat $D/backup/timer.kind)" = sleep ] && [ -f $D/backup/timer.pid ]'
run confirm >/dev/null 2>&1; sleep 0.3
check "V: confirm kills fallback timer" '[ ! -f $D/backup/timer.pid ]'

check "V: script has no disk ops, rm -rf, sudoers, ssh-keys, or ufw" '! grep -vE "^[[:space:]]*#" $SCRIPT | grep -nE "/dev/sd|/dev/nvme|mkfs|parted|fdisk|wipefs|\bdd +if|rm -rf|sudoers|authorized_keys|ufw|iptables"'
rm -rf "$D"
if [ "${STANDALONE:-0}" = 1 ]; then echo "SUMMARY: passed $PASS, failed $FAIL"; [ $FAIL = 0 ]; fi
