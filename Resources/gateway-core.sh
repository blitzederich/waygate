#!/bin/bash
# =============================================================================
#
#
#
#
#
#
# =============================================================================
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

MAX_CLIENTS=16
CLIENTS=""
BLOCKED=""
ANCHOR="waygate"
APPLE_ANCHOR="com.apple/waygate"
PF_ANCHOR="$APPLE_ANCHOR"
PF_MAIN_OWNED=0
APP_NAME="Waygate"
RUN_DIR="/var/run/waygate"
LOG_FILE="/var/log/waygate.log"
PFCTL_BIN=/sbin/pfctl
SYSCTL_BIN=/usr/sbin/sysctl
ROUTE_BIN=/sbin/route
IFCONFIG_BIN=/sbin/ifconfig
SYS_PF_CONF=/etc/pf.conf
TEST=0
JOB_LABEL="app.waygate.gateway"
JOB_DOMAIN="system"
SELF="$0"
case "$SELF" in /*) ;; *) SELF="$(cd "$(dirname "$SELF")" 2>/dev/null && pwd)/$(basename "$SELF")" ;; esac

if [ "$(id -u)" -ne 0 ] && [ -n "${DG_TEST_DIR:-}" ]; then
  TEST=1
  RUN_DIR="$DG_TEST_DIR/run"
  LOG_FILE="$DG_TEST_DIR/gateway.log"
  PFCTL_BIN="$DG_TEST_DIR/bin/pfctl"
  SYSCTL_BIN="$DG_TEST_DIR/bin/sysctl"
  ROUTE_BIN="$DG_TEST_DIR/bin/route"
  IFCONFIG_BIN="$DG_TEST_DIR/bin/ifconfig"
  APP_NAME="${DG_TEST_APPNAME:-sleep}"
  JOB_LABEL="app.waygate.gateway.test"
  JOB_DOMAIN="gui/$(id -u)"
fi

STATE_FILE="$RUN_DIR/state"
TOKEN_FILE="$RUN_DIR/token"
PID_FILE="$RUN_DIR/pid"
STATUS_FILE="$RUN_DIR/status"
MAIN_CONF="$RUN_DIR/pf.main.conf"
ANCHOR_FILE="$RUN_DIR/pf.anchor.conf"
JOB_PLIST="$RUN_DIR/job.plist"
CORE_OUT="$RUN_DIR/core.out"
LAUNCH_LOG="$RUN_DIR/launch.log"

pfctl()    { "$PFCTL_BIN" "$@"; }
sysctl_()  { "$SYSCTL_BIN" "$@"; }
route_()   { "$ROUTE_BIN" "$@"; }
ifconfig_(){ "$IFCONFIG_BIN" "$@"; }

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [$$] $*" >> "$LOG_FILE" 2>/dev/null; }

PROBE_IP="1.1.1.1"
LAN_REC=""
LAN_IFS=""
OWN_ADDRS=""
LAN_NETS=""
VPN_IFS=""
IF_MTUS=""
VPN_SEEN=0

egress_if() { route_ -n get "$PROBE_IP" 2>/dev/null | awk '/interface:/{print $2; exit}'; }
valid_if()  { [ -n "$1" ] && [ "$1" != "lo0" ] && ifconfig_ "$1" >/dev/null 2>&1; }
is_tunnel_if() { case "$1" in utun*|ipsec*|ppp*|tun*|tap*|wg*) return 0 ;; *) return 1 ;; esac; }
if_has_inet() {
  ifconfig_ "$1" 2>/dev/null | awk '
    NR==1 { if ($0 ~ /(<|,)UP(,|>)/) up=1 }
    up && /[[:space:]]inet / {
      for (i=1; i<=NF; i++) if ($i=="inet") {
        a=$(i+1)
        if (a !~ /^169\.254\./ && a !~ /^127\./) { ok=1; exit }
      }
    }
    END { exit ok ? 0 : 1 }'
}

if_mtu() {
  local i="$1" p
  for p in $IF_MTUS; do
    case "$p" in "$i="*) echo "${p#*=}"; return 0 ;; esac
  done
  ifconfig_ "$i" 2>/dev/null | awk 'NR==1{for(i=1;i<=NF;i++) if($i=="mtu" && $(i+1) ~ /^[0-9]+$/) { print $(i+1); exit }}'
}

vpn_ifs() {
  local i
  if [ -n "$IF_MTUS" ]; then
    for i in $VPN_IFS; do echo "$i"; done
    return 0
  fi
  for i in $(ifconfig_ -l 2>/dev/null); do
    is_tunnel_if "$i" && if_has_inet "$i" && echo "$i"
  done
}

ip2int() { local a b c d; IFS=. read -r a b c d <<< "$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
mask_bits() { local m="$1" n=0; while [ "$m" -gt 0 ]; do n=$((n + (m&1))); m=$((m>>1)); done; echo "$n"; }
ip_shape() { echo "$1" | grep -Eq '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$' \
  && [ "$(echo "$1" | tr '.' '\n' | sort -n | tail -1)" -le 255 ]; }
ip_private() { # RFC1918
  local a b; IFS=. read -r a b _ <<< "$1"
  [ "$a" = 10 ] || { [ "$a" = 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ]; } || { [ "$a" = 192 ] && [ "$b" = 168 ]; }
}

scan_lan() {
  local kind ifn a m up ai mi ni bits seen="" vseen=""
  LAN_REC=""; LAN_IFS=""; LAN_NETS=""; OWN_ADDRS=""; VPN_IFS=""; IF_MTUS=""
  while read -r kind ifn a m up; do
    if [ "$kind" = "MTU" ]; then
      [ -n "$ifn" ] && [ -n "$a" ] && IF_MTUS="$IF_MTUS $ifn=$a"
      continue
    fi
    [ "$kind" = "INET" ] && [ -n "$ifn" ] && [ -n "$a" ] || continue
    OWN_ADDRS="$OWN_ADDRS $a"
    [ "$up" = "1" ] || continue
    [ "$ifn" = lo0 ] && continue
    ip_shape "$a" || continue
    if is_tunnel_if "$ifn"; then
      case "$a" in 169.254.*|127.*) continue ;; esac
      case " $vseen " in *" $ifn "*) ;; *) vseen="$vseen $ifn" ;; esac
      continue
    fi
    [ -n "$m" ] && ip_private "$a" || continue
    case "$m" in 0x*) mi=$((m)) ;; *) continue ;; esac
    bits="$(mask_bits "$mi")"
    [ "$bits" -ge 8 ] && [ "$bits" -le 30 ] || continue
    ai="$(ip2int "$a")"; ni=$(( ai & mi ))
    LAN_REC="$LAN_REC $ni:$mi:$ifn:$ai:$(int2ip "$ni")/$bits"
    case " $seen " in *" $ifn "*) ;; *) seen="$seen $ifn" ;; esac
    LAN_NETS="$LAN_NETS,$(int2ip "$ni")/$bits"
  done < <(ifconfig_ -a 2>/dev/null | awk '
    /^[a-z][a-z0-9]*:/ {
      n=$1; sub(":","",n)
      up=($0 ~ /(<|,)UP(,|>)/) ? 1 : 0
      mtu=""
      for (i=1; i<=NF; i++) if ($i=="mtu" && $(i+1) ~ /^[0-9]+$/) mtu=$(i+1)
      if (mtu != "") print "MTU", n, mtu, "-", up
    }
    /[[:space:]]inet / {
      a=""; m="-"
      for (i=1; i<=NF; i++) {
        if ($i=="inet") a=$(i+1)
        if ($i=="netmask") m=$(i+1)
      }
      if (n != "" && a != "") print "INET", n, a, m, up
    }')
  OWN_ADDRS="${OWN_ADDRS# }"; LAN_REC="${LAN_REC# }"; LAN_IFS="${seen# }"; LAN_NETS="${LAN_NETS#,}"
  VPN_IFS="${vseen# }"; IF_MTUS="${IF_MTUS# }"
  LAN_NETS="$(echo "$LAN_NETS" | tr ',' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')"
}

narrow_lan() {
  local ip ii r net mask ifn cidr keep="" seen="" nets=""
  [ -n "$CLIENTS$BLOCKED" ] || return 0
  for ip in $CLIENTS $BLOCKED; do
    ii="$(ip2int "$ip")"
    for r in $LAN_REC; do
      IFS=: read -r net mask ifn _ cidr <<< "$r"
      [ $(( ii & mask )) = "$net" ] || continue
      case " $keep " in *" $r "*) ;; *) keep="$keep $r" ;; esac
      break
    done
  done
  LAN_REC="${keep# }"
  for r in $LAN_REC; do
    IFS=: read -r _ _ ifn _ cidr <<< "$r"
    case " $seen " in *" $ifn "*) ;; *) seen="$seen $ifn" ;; esac
    nets="$nets,$cidr"
  done
  LAN_IFS="${seen# }"
  LAN_NETS="$(echo "${nets#,}" | tr ',' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')"
}

client_ok() {
  local ip="$1" ii r net mask bc
  ip_shape "$ip" || return 1
  case " $OWN_ADDRS " in *" $ip "*) return 1 ;; esac
  ii="$(ip2int "$ip")"
  for r in $LAN_REC; do
    IFS=: read -r net mask _ <<< "$r"
    [ $(( ii & mask )) = "$net" ] || continue
    bc=$(( net | (~mask & 0xFFFFFFFF) ))
    [ "$ii" != "$net" ] && [ "$ii" != "$bc" ] && return 0
  done
  return 1
}

CTL_DIR=""
VIA=""
ALLOW=""
load_clients() {
  local line ip flag via al on="" off="" vias="" alws="" n=0 out_on="" out_off="" out_via="" out_alw=""
  CLIENTS=""; BLOCKED=""; VIA=""; ALLOW=""
  [ -n "$CTL_DIR" ] && [ -f "$CTL_DIR/clients" ] && [ ! -L "$CTL_DIR/clients" ] || return 0
  # shellcheck disable=SC2162
  while IFS= read -r line || [ -n "$line" ]; do
    flag=on; via=""
    case "$line" in
      *" off") ip="${line% off}"; flag=off ;;
      *" via="*)
        ip="${line%% via=*}"; via="${line##* via=}"
        if echo "$via" | grep -Eq '^[a-z]{2,8}[0-9]{1,4}$'; then flag=via; else flag=off; fi ;;
      *" allow="*)
        ip="${line%% allow=*}"; al="${line##* allow=}"
        if echo "$al" | grep -Eq '^[a-z]{2,8}[0-9]{1,4}(,[a-z]{2,8}[0-9]{1,4}){0,7}$'; then flag=allow; else flag=off; fi ;;
      *) ip="$line" ;;
    esac
    client_ok "$ip" || continue
    if [ "$flag" = off ]; then
      on="$(echo " $on " | sed "s/ $ip / /g;s/^ //;s/ $//")"
      vias="$(echo " $vias " | tr ' ' '\n' | grep -v "^$ip=" | tr '\n' ' ' | sed 's/ $//')"
      alws="$(echo " $alws " | tr ' ' '\n' | grep -v "^$ip=" | tr '\n' ' ' | sed 's/ $//')"
      case " $off " in *" $ip "*) ;; *) off="$off $ip" ;; esac
      continue
    fi
    case " $on $off " in *" $ip "*) continue ;; esac
    case " $vias $alws " in *" $ip="*) continue ;; esac
    if [ "$flag" = via ]; then vias="$vias $ip=$via"
    elif [ "$flag" = allow ]; then alws="$alws $ip=$al"
    else on="$on $ip"; fi
  # Strict 4KB cap and sorted output; "IP off" overrides any enabled entry for the same IP.
  done < <(head -c 4096 "$CTL_DIR/clients" 2>/dev/null | tr -d '\r')
  on="${on# }"; off="${off# }"; vias="${vias# }"; alws="${alws# }"
  for ip in $on; do n=$((n+1)); [ "$n" -le "$MAX_CLIENTS" ] || break; out_on="$out_on $ip"; done
  for ip in $vias; do n=$((n+1)); [ "$n" -le "$MAX_CLIENTS" ] || break; out_via="$out_via $ip"; done
  for ip in $alws; do n=$((n+1)); [ "$n" -le "$MAX_CLIENTS" ] || break; out_alw="$out_alw ${ip}"; done
  for ip in $off; do n=$((n+1)); [ "$n" -le "$MAX_CLIENTS" ] || break; out_off="$out_off $ip"; done
  out_on="$(echo "$out_on" | tr ' ' '\n' | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tr '\n' ' ' | sed 's/ $//')"
  out_off="$(echo "$out_off" | tr ' ' '\n' | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tr '\n' ' ' | sed 's/ $//')"
  out_via="${out_via# }"; out_alw="${out_alw# }"
  BLOCKED="$out_off"
  VIA="$out_via"
  ALLOW="$out_alw"
  CLIENTS="$(printf '%s\n' $out_on $(for t in $out_via $out_alw; do echo "${t%%=*}"; done) | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tr '\n' ' ' | sed 's/ $//')"
}
ks_enabled() { [ -z "$CTL_DIR" ] || [ ! -e "$CTL_DIR/killswitch-off" ]; }
vpn_expected() { [ "$VPN_SEEN" = 1 ] || { [ -n "$CTL_DIR" ] && [ -e "$CTL_DIR/vpn-expected" ]; }; }

compute_mode() { # egress
  if is_tunnel_if "$1"; then echo vpn
  elif ks_enabled && vpn_expected; then echo blocked
  else echo direct; fi
}

compute_nat_ifs() { # mode egress "lan_ifs"
  local i
  case "$1" in
    vpn)    for i in $(vpn_ifs) "$2" $3; do valid_if "$i" && echo "$i"; done ;;
    direct) for i in "$2" $3; do valid_if "$i" && echo "$i"; done ;;
    *)      return 0 ;;
  esac | sort -u | tr '\n' ' ' | sed 's/ $//'
}

via_gateway() { # if
  local i="$1" gw
  valid_if "$i" || return 0
  if_has_inet "$i" || return 0
  if is_tunnel_if "$i"; then echo "-"; return 0; fi
  gw="$(route_ -n get -ifscope "$i" default 2>/dev/null | awk '/gateway:/{print $2; exit}')"
  ip_shape "$gw" && echo "$gw"
}

VIA_OK=""; BAD_VIA=""; CL_DEF=""; BLOCKED_ALL=""; ALLOW_ST=""
in_list() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
resolve_via() { # egress mode
  local e="$1" m="$2" t ip i gw list cands pick follow tn vi
  VIA_OK=""; BAD_VIA=""; CL_DEF=""; ALLOW_ST=""
  local follow_ips=""
  for t in $VIA; do
    ip="${t%%=*}"; i="${t#*=}"
    gw="$(via_gateway "$i")"
    if [ -n "$gw" ]; then VIA_OK="$VIA_OK $ip=$i=$gw"; else BAD_VIA="$BAD_VIA $ip"; fi
  done
  vi=""; [ -n "$ALLOW" ] && vi="$(vpn_ifs | tr '\n' ' ')"
  for t in $ALLOW; do
    ip="${t%%=*}"; list="$(echo "${t#*=}" | tr ',' ' ')"
    follow=0
    if [ -n "$e" ] && [ "$m" != blocked ] && in_list "$e" "$list"; then
      follow=1
      for tn in $vi; do in_list "$tn" "$list" || follow=0; done
    fi
    if [ "$follow" = 1 ]; then
      follow_ips="$follow_ips $ip"; ALLOW_ST="$ALLOW_ST $ip=follow"; continue
    fi
    cands=""; in_list "$e" "$list" && cands="$e"
    for i in $list; do [ "$i" = "$e" ] || cands="$cands $i"; done
    pick=""
    for i in $cands; do
      gw="$(via_gateway "$i")"
      [ -n "$gw" ] && { pick="$i=$gw"; break; }
    done
    if [ -n "$pick" ]; then VIA_OK="$VIA_OK $ip=$pick"; ALLOW_ST="$ALLOW_ST $ip=${pick%%=*}"
    else BAD_VIA="$BAD_VIA $ip"; ALLOW_ST="$ALLOW_ST $ip=none"; fi
  done
  VIA_OK="${VIA_OK# }"; BAD_VIA="${BAD_VIA# }"; ALLOW_ST="${ALLOW_ST# }"
  for ip in $CLIENTS; do
    case " $VIA " in *" $ip="*) continue ;; esac
    case " $ALLOW " in *" $ip="*) in_list "$ip" "$follow_ips" || continue ;; esac
    CL_DEF="$CL_DEF $ip"
  done
  CL_DEF="${CL_DEF# }"
  BLOCKED_ALL="$(printf '%s\n' $BLOCKED $BAD_VIA | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tr '\n' ' ' | sed 's/ $//')"
}

state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -1; }
write_state() { # prev_fwd prev_redirect egress lan mode nat_ifs [clients [blocked [mss_sig]]]
  {
    echo "PREV_FWD=$1"
    echo "PREV_REDIRECT=$2"
    echo "EGRESS=$3"
    echo "LAN=$4"
    echo "MODE=$5"
    echo "NATIFS=$6"
    echo "CLIENTS=${7-$CLIENTS}"
    echo "BLOCKED=${8-$BLOCKED}"
    echo "VIAOK=$VIA_OK"
    echo "BADVIA=$BAD_VIA"
    echo "ALLOWST=$ALLOW_ST"
    echo "PF_ANCHOR=$PF_ANCHOR"
    echo "MAIN_OWNED=$PF_MAIN_OWNED"
    echo "MSSSIG=${9-}"
  } > "$STATE_FILE.tmp" && mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

APP_PID=""
CUR_E=""; CUR_L=""; CUR_IFS=""; CUR_MODE=""; CUR_ERR=""
write_status() { # mode
  local vpn=0 ks=1 ve=0
  is_tunnel_if "$CUR_E" && vpn=1
  ks_enabled || ks=0
  vpn_expected && ve=1
  {
    echo "pid=$$"
    echo "app_pid=$APP_PID"
    echo "heartbeat=$(date +%s)"
    echo "mode=$1"
    echo "egress=$CUR_E"
    echo "lan=$CUR_L"
    echo "lan_nets=$LAN_NETS"
    echo "nat_ifs=$CUR_IFS"
    echo "clients=$CLIENTS"
    echo "blocked=$BLOCKED"
    echo "via=$(for t in $VIA_OK; do o="${t#*=}"; echo -n "${t%%=*}=${o%%=*} "; done | sed 's/ $//')"
    echo "bad_via=$BAD_VIA"
    echo "allow=$ALLOW_ST"
    echo "killswitch=$ks"
    echo "vpn=$vpn"
    echo "vpn_expected=$ve"
    echo "error=$CUR_ERR"
  } > "$STATUS_FILE.tmp" 2>/dev/null && chmod 644 "$STATUS_FILE.tmp" && mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
}

apple_default_conf() {
  cat <<EOT
scrub-anchor "com.apple/*"
scrub-anchor "$ANCHOR"
nat-anchor "com.apple/*"
nat-anchor "$ANCHOR"
rdr-anchor "com.apple/*"
dummynet-anchor "com.apple/*"
anchor "com.apple/*"
anchor "$ANCHOR"
load anchor "com.apple" from "/etc/pf.anchors/com.apple"
EOT
}

gen_main_conf() {
  local out
  out="$(awk -v a="$ANCHOR" '
    /^scrub-anchor[ \t]+"com\.apple\/\*"/ { print; print "scrub-anchor \"" a "\""; s=1; next }
    /^nat-anchor[ \t]+"com\.apple\/\*"/   { print; print "nat-anchor \"" a "\""; n=1; next }
    /^anchor[ \t]+"com\.apple\/\*"/       { print; print "anchor \"" a "\""; x=1; next }
    { print }
    END { if (!s || !n || !x) exit 3 }' "$SYS_PF_CONF" 2>/dev/null)" && [ -n "$out" ] && { printf '%s\n' "$out"; return; }
  apple_default_conf
}

pf_set() {
  [ -n "$1" ] || return 1
  echo "{ $(printf '%s' "$1" | sed 's/ /, /g') }"
}
pf_list() {
  case "$1" in *" "*) echo "{ $(printf '%s' "$1" | sed 's/ /, /g') }" ;; *) echo "$1" ;; esac
}

min_mtu_for_ifs() { # "if1 if2 ..."
  local i m best=1500
  for i in $1; do
    m="$(if_mtu "$i")"
    case "$m" in ''|*[!0-9]*) continue ;; esac
    [ "$m" -ge 576 ] && [ "$m" -lt "$best" ] && best="$m"
  done
  echo "$best"
}

compute_mss_sig() { # mode "nat_ifs" "via_ok"
  local mode="$1" ifs="$2" via="$3" sig="" t i m
  if [ "$mode" != "blocked" ] && [ -n "$CL_DEF" ]; then
    sig="def=$(min_mtu_for_ifs "$ifs")"
  fi
  for t in $via; do
    i="${t#*=}"; i="${i%%=*}"
    m="$(if_mtu "$i")"
    sig="$sig $i=${m:-1500}"
  done
  echo "${sig# }"
}

emit_scrub_default() { # "lan_ifs" "nat_ifs" "default_clients"
  local lanl set mtu mss
  set="$(pf_set "$3")" || return 0
  mtu="$(min_mtu_for_ifs "$2")"
  [ "$mtu" -ge 576 ] && [ "$mtu" -lt 1500 ] || return 0
  mss=$((mtu - 40))
  lanl="$(pf_list "$1")"
  echo "scrub in on $lanl inet proto tcp from $set to ! <dg_lan> max-mss $mss"
}

emit_block_set() { # "lan_ifs" "ips"
  local set lanl
  set="$(pf_set "$2")" || return 0
  lanl="$(pf_list "$1")"
  echo "pass quick inet from $set to <dg_lan> keep state"
  echo "block drop in quick on $lanl inet from $set to ! <dg_lan>"
  echo "pass quick inet from <dg_lan> to $set keep state"
}

emit_via_rules() { # scrub|nat|filter "lan_ifs" "ip=if=gw ..."
  local kind="$1" lanl t t2 ip i gw rest ifs_seen="" set ips mtu mss
  [ -n "$3" ] || return 0
  lanl="$(pf_list "$2")"
  for t in $3; do
    i="${t#*=}"; i="${i%%=*}"
    case " $ifs_seen " in *" $i "*) continue ;; esac
    ifs_seen="$ifs_seen $i"
    ips=""; gw=""
    for t2 in $3; do
      ip="${t2%%=*}"; rest="${t2#*=}"
      [ "${rest%%=*}" = "$i" ] || continue
      ips="$ips $ip"; gw="${rest#*=}"
    done
    ips="${ips# }"
    set="$(pf_set "$ips")"
    if [ "$kind" = scrub ]; then
      mtu="$(if_mtu "$i")"
      case "$mtu" in ''|*[!0-9]*) continue ;; esac
      [ "$mtu" -ge 576 ] && [ "$mtu" -lt 1500 ] || continue
      mss=$((mtu - 40))
      echo "scrub in on $lanl inet proto tcp from $set to ! <dg_lan> max-mss $mss"
      continue
    fi
    if [ "$kind" = nat ]; then
      echo "# via interface $i: $ips"
      echo "nat on $i inet from $set to ! <dg_lan> -> ($i)"
      continue
    fi
    if [ "$gw" = "-" ]; then
      echo "pass in quick on $lanl route-to $i inet from $set to ! <dg_lan> keep state"
    else
      echo "pass in quick on $lanl route-to ($i $gw) inet from $set to ! <dg_lan> keep state"
    fi
    echo "pass quick inet from $set to <dg_lan> keep state"
    echo "pass quick inet from <dg_lan> to $set keep state"
  done
}

emit_anchor_rules() { # mode "lan_ifs" "nat_ifs" "default_clients" "blocked" "via"
  local mode="$1" l="$2" ifs="$3" cl="$4" bl="$5" via="$6" i set all
  echo "# $PF_ANCHOR: mode=$mode, follow-Mac: ${cl:-none}; disabled/unavailable: ${bl:-none}; custom: ${via:-none}"
  if [ -z "$cl$bl$via" ]; then
    return 0
  fi
  echo "table <dg_lan> const { ${LAN_NETS//,/, } }"
  if [ "$mode" = "blocked" ]; then
    all="${cl}${cl:+${bl:+ }}${bl}"
    emit_via_rules scrub "$l" "$via"
    emit_via_rules nat "$l" "$via"
    emit_block_set "$l" "$all"
    emit_via_rules filter "$l" "$via"
    return
  fi
  emit_scrub_default "$l" "$ifs" "$cl"
  emit_via_rules scrub "$l" "$via"
  set="$(pf_set "$cl")" && for i in $ifs; do
    echo "nat on $i inet from $set to ! <dg_lan> -> ($i)"
  done
  emit_via_rules nat "$l" "$via"
  if set="$(pf_set "$cl")"; then
    echo "pass quick inet from $set to any keep state"
    echo "pass quick inet from <dg_lan> to $set keep state"
  fi
  emit_via_rules filter "$l" "$via"
  emit_block_set "$l" "$bl"
}

load_main() {
  local out
  gen_main_conf > "$MAIN_CONF.tmp" && mv -f "$MAIN_CONF.tmp" "$MAIN_CONF" || { log "failed to write $MAIN_CONF"; return 1; }
  out="$(pfctl -f "$MAIN_CONF" 2>&1)" || { log "pfctl -f failed: $out"; return 1; }
  return 0
}

apply_anchor() {
  local out
  emit_anchor_rules "$1" "$2" "$3" "$CL_DEF" "$BLOCKED_ALL" "$VIA_OK" > "$ANCHOR_FILE" || { log "failed to write $ANCHOR_FILE"; return 1; }
  out="$(pfctl -a "$PF_ANCHOR" -f "$ANCHOR_FILE" 2>&1)" || { log "failed to load anchor $PF_ANCHOR: $out"; return 1; }
  return 0
}

kill_client_states() {
  local ip
  for ip in "$@"; do
    pfctl -k "$ip" >/dev/null 2>&1
    pfctl -k 0.0.0.0/0 -k "$ip" >/dev/null 2>&1
  done
}

enable_pf() {
  local out tok
  out="$(pfctl -E 2>&1)"
  tok="$(printf '%s\n' "$out" | awk '/Token/{print $NF}' | tail -1)"
  if [ -n "$tok" ]; then
    [ -f "$TOKEN_FILE" ] && pfctl -X "$(cat "$TOKEN_FILE")" >/dev/null 2>&1
    ( umask 077; echo "$tok" > "$TOKEN_FILE" )
  else
    log "pfctl -E did not return token: $out"
  fi
}

apple_anchors_present() {
  pfctl -sn 2>/dev/null | grep -q 'nat-anchor "com\.apple/\*"' \
    && pfctl -sr 2>/dev/null | grep -q 'anchor "com\.apple/\*"'
}
main_has_anchor()  { pfctl -sn 2>/dev/null | grep -q "nat-anchor \"$ANCHOR\""; }
anchor_has_rules() { [ -n "$(pfctl -a "$PF_ANCHOR" -sr 2>/dev/null)" ]; }
pf_enabled()       { pfctl -si 2>/dev/null | grep -q "Status: Enabled"; }

need_forwarding() { # mode
  [ -n "$VIA_OK" ] || { [ "$1" != "blocked" ] && [ -n "$CL_DEF" ]; }
}

sync_forwarding() { # mode prev_fwd prev_redirect [log_reset]
  local mode="$1" pf="${2:-0}" pr="${3:-}" log_reset="${4:-0}" cur cur_r
  cur="$(sysctl_ -n net.inet.ip.forwarding 2>/dev/null)"
  cur_r="$(sysctl_ -n net.inet.ip.redirect 2>/dev/null)"
  if need_forwarding "$mode"; then
    if [ "$cur" != "1" ]; then
      [ "$log_reset" = "1" ] && log "forwarding was reset, re-enabling"
      sysctl_ -w net.inet.ip.forwarding=1 >/dev/null 2>&1 || return 1
    fi
    [ "$cur_r" = "0" ] || sysctl_ -w net.inet.ip.redirect=0 >/dev/null 2>&1
  else
    [ "$cur" = "$pf" ] || sysctl_ -w net.inet.ip.forwarding="$pf" >/dev/null 2>&1
    [ -n "$pr" ] && [ "$cur_r" != "$pr" ] && sysctl_ -w net.inet.ip.redirect="$pr" >/dev/null 2>&1
  fi
  return 0
}

core_on() { # egress lan_ifs mode nat_ifs mss_sig
  local e="$1" l="$2" mode="$3" ifs="$4" mss_sig="$5" pf pr
  pf="$(sysctl_ -n net.inet.ip.forwarding 2>/dev/null)"; [ -n "$pf" ] || pf=0
  pr="$(sysctl_ -n net.inet.ip.redirect 2>/dev/null)"
  if apple_anchors_present; then
    PF_ANCHOR="$APPLE_ANCHOR"
    PF_MAIN_OWNED=0
  else
    PF_ANCHOR="$ANCHOR"
    PF_MAIN_OWNED=1
  fi
  write_state "$pf" "$pr" "" "$l" "" "" "" "" "$mss_sig"
  if need_forwarding "$mode"; then
    sysctl_ -w net.inet.ip.forwarding=1 >/dev/null 2>&1 || { log "failed to enable forwarding"; return 1; }
    sysctl_ -w net.inet.ip.redirect=0 >/dev/null 2>&1
  fi
  if [ "$PF_MAIN_OWNED" = "1" ]; then
    load_main || return 1
  fi
  enable_pf
  apply_anchor "$mode" "$l" "$ifs" || return 1
  [ "$mode" = "blocked" ] && kill_client_states $CL_DEF $BLOCKED_ALL
  write_state "$pf" "$pr" "$e" "$l" "$mode" "$ifs" "$CLIENTS" "$BLOCKED" "$mss_sig"
  log "gateway enabled: mode=$mode, anchor=$PF_ANCHOR (main_owned=$PF_MAIN_OWNED), egress='${e:-none}', NAT on: ${ifs:-—} (LAN: $l [$LAN_NETS], enabled: ${CLIENTS:-none}, disabled: ${BLOCKED:-none}, custom: ${VIA_OK:-none}, prev forwarding=$pf)"
  return 0
}

teardown() {
  local pf pr owned
  [ -f "$STATE_FILE" ] || [ -f "$TOKEN_FILE" ] || [ -f "$MAIN_CONF" ] || return 0
  pf="$(state_get PREV_FWD)"; pr="$(state_get PREV_REDIRECT)"; owned="$(state_get MAIN_OWNED)"
  pfctl -a "$APPLE_ANCHOR" -F all >/dev/null 2>&1
  pfctl -a "$ANCHOR" -F all >/dev/null 2>&1
  if [ "$owned" = "1" ] || [ -f "$MAIN_CONF" ]; then
    pfctl -f "$SYS_PF_CONF" >/dev/null 2>&1
  fi
  if [ -f "$TOKEN_FILE" ]; then
    pfctl -X "$(cat "$TOKEN_FILE")" >/dev/null 2>&1
    rm -f "$TOKEN_FILE"
  fi
  [ -n "$pf" ] || pf=0
  sysctl_ -w net.inet.ip.forwarding="$pf" >/dev/null 2>&1
  [ -n "$pr" ] && sysctl_ -w net.inet.ip.redirect="$pr" >/dev/null 2>&1
  rm -f "$STATE_FILE" "$STATE_FILE.tmp" "$ANCHOR_FILE" "$MAIN_CONF" "$MAIN_CONF.tmp"
  log "gateway disabled, pf rules removed, forwarding restored to $pf"
}

reconcile() {
  local e mode ifs mss_sig old olde oldifs oldcl oldbl removed ip t o n pf pr
  scan_lan
  load_clients
  narrow_lan
  e="$(egress_if)"
  valid_if "$e" || e=""
  CUR_E="$e"
  is_tunnel_if "$e" && VPN_SEEN=1
  if [ -z "$LAN_IFS" ]; then
    [ "$CUR_ERR" = "no_lan" ] || log "no local subnet (private IPv4 on Mac interface) found, waiting"
    CUR_ERR="no_lan"
    return 1
  fi
  [ "$CUR_ERR" = "no_lan" ] && CUR_ERR=""
  mode="$(compute_mode "$e")"
  resolve_via "$e" "$mode"
  ifs="$(compute_nat_ifs "$mode" "$e" "$LAN_IFS")"
  mss_sig="$(compute_mss_sig "$mode" "$ifs" "$VIA_OK")"
  if [ ! -f "$STATE_FILE" ]; then
    if core_on "$e" "$LAN_IFS" "$mode" "$ifs" "$mss_sig"; then
      CUR_L="$LAN_IFS"; CUR_IFS="$ifs"; CUR_MODE="$mode"; return 0
    fi
    return 2
  fi
  PF_ANCHOR="$(state_get PF_ANCHOR)"; [ -n "$PF_ANCHOR" ] || PF_ANCHOR="$APPLE_ANCHOR"
  PF_MAIN_OWNED="$(state_get MAIN_OWNED)"; [ -n "$PF_MAIN_OWNED" ] || PF_MAIN_OWNED=0
  pf="$(state_get PREV_FWD)"; pr="$(state_get PREV_REDIRECT)"
  old="$(state_get MODE)"
  olde="$(state_get EGRESS)"
  oldifs="$(state_get NATIFS)"
  oldcl="$(state_get CLIENTS)"
  oldbl="$(state_get BLOCKED)"
  if [ "$old" != "$mode" ] || [ "$olde" != "$e" ] || [ "$oldifs" != "$ifs" ] || [ "$(state_get LAN)" != "$LAN_IFS" ] || [ "$oldcl" != "$CLIENTS" ] || [ "$oldbl" != "$BLOCKED" ] \
     || [ "$(state_get VIAOK)" != "$VIA_OK" ] || [ "$(state_get BADVIA)" != "$BAD_VIA" ] || [ "$(state_get ALLOWST)" != "$ALLOW_ST" ] || [ "$(state_get MSSSIG)" != "$mss_sig" ]; then
    [ "$oldcl" = "$CLIENTS" ] && [ "$oldbl" = "$BLOCKED" ] || log "clients: [${oldcl:-none}] -> [${CLIENTS:-none}]; disabled: [${oldbl:-none}] -> [${BLOCKED:-none}]"
    [ "$(state_get VIAOK)" = "$VIA_OK" ] && [ "$(state_get BADVIA)" = "$BAD_VIA" ] || log "custom interfaces: [$(state_get VIAOK)] -> [${VIA_OK:-none}]; unavailable/blocked: [${BAD_VIA:-none}]; allowed: [${ALLOW_ST:-none}]"
    case "$old>$mode" in
      vpn\>blocked) log "VPN dropped (egress='${e:-none}') — kill-switch: client traffic blocked" ;;
      blocked\>vpn) log "VPN returned (egress='$e') — NAT on: $ifs" ;;
      vpn\>vpn)     log "VPN interfaces or egress changed (egress='${e:-none}') — NAT on: $ifs" ;;
      vpn\>direct)  log "VPN dropped (egress='${e:-none}'), kill-switch OFF — direct NAT via: $ifs" ;;
      direct\>vpn)  log "VPN appeared (egress='$e') — NAT on: $ifs" ;;
      *)            log "mode changed: ${old:-—} -> $mode, egress='${e:-none}', NAT on: ${ifs:-—}" ;;
    esac
    local oldvia="$(state_get VIAOK) $(state_get BADVIA)" newvia="$VIA_OK $BAD_VIA"
    if apply_anchor "$mode" "$LAN_IFS" "$ifs"; then
      sync_forwarding "$mode" "$pf" "$pr" 0
      [ "$mode" = "blocked" ] && kill_client_states $CL_DEF $BLOCKED_ALL
      removed=""
      if [ "$mode" != "blocked" ] && [ -n "$CL_DEF" ] \
         && { [ "$old" != "$mode" ] || [ "$olde" != "$e" ] || [ "$oldifs" != "$ifs" ]; }; then
        removed="$removed $CL_DEF"
      fi
      for ip in $oldcl $oldbl; do
        case " $CLIENTS $BLOCKED " in *" $ip "*) ;; *) removed="$removed $ip" ;; esac
      done
      for ip in $oldcl; do
        case " $BLOCKED " in *" $ip "*) removed="$removed $ip" ;; esac
      done
      for ip in $oldbl; do
        case " $CLIENTS " in *" $ip "*) removed="$removed $ip" ;; esac
      done
      for t in $(state_get VIAOK) $VIA_OK; do
        ip="${t%%=*}"
        o="$(echo " $(state_get VIAOK) " | tr ' ' '\n' | grep "^$ip=" | head -1)"
        n="$(echo " $VIA_OK " | tr ' ' '\n' | grep "^$ip=" | head -1)"
        [ "$o" = "$n" ] || removed="$removed $ip"
      done
      for ip in $(state_get BADVIA) $BAD_VIA; do
        case " $oldvia " in *" $ip "*) o=1 ;; *) o=0 ;; esac
        case " $newvia " in *" $ip "*) n=1 ;; *) n=0 ;; esac
        [ "$o" = "$n" ] || removed="$removed $ip"
      done
      for ip in $CLIENTS; do
        case " $(state_get VIAOK) " in *" $ip="*) o=1 ;; *) o=0 ;; esac
        case " $VIA_OK " in *" $ip="*) n=1 ;; *) n=0 ;; esac
        [ "$o" = "$n" ] || removed="$removed $ip"
      done
      removed="$(printf '%s\n' $removed | sed '/^$/d' | sort -u | tr '\n' ' ' | sed 's/ $//')"
      [ -n "$removed" ] && { kill_client_states $removed; log "flushed pf states for devices with changed egress or removed from management: $removed"; }
      write_state "$pf" "$pr" "$e" "$LAN_IFS" "$mode" "$ifs" "$CLIENTS" "$BLOCKED" "$mss_sig"
    fi
  fi
  CUR_L="$(state_get LAN)"; CUR_IFS="$(state_get NATIFS)"; CUR_MODE="$(state_get MODE)"
  if [ "${1:-0}" = "1" ]; then
    if [ "$PF_MAIN_OWNED" = "0" ]; then
      if ! apple_anchors_present; then
        log "com.apple/* anchor missing from main pf ruleset, switching to fallback anchor"
        PF_ANCHOR="$ANCHOR"
        PF_MAIN_OWNED=1
        load_main && apply_anchor "$CUR_MODE" "$CUR_L" "$CUR_IFS" && \
          write_state "$pf" "$pr" "$e" "$CUR_L" "$CUR_MODE" "$CUR_IFS" "$CLIENTS" "$BLOCKED" "$mss_sig"
      elif [ -n "$CL_DEF$BLOCKED_ALL$VIA_OK" ] && ! anchor_has_rules; then
        log "anchor $PF_ANCHOR rules missing, reloading"
        apply_anchor "$CUR_MODE" "$CUR_L" "$CUR_IFS"
      fi
    elif ! main_has_anchor; then
      log "anchor missing from main pf ruleset, reloading"
      load_main && apply_anchor "$CUR_MODE" "$CUR_L" "$CUR_IFS"
    fi
    sync_forwarding "$CUR_MODE" "$pf" "$pr" 1
    pf_enabled || { log "pf was disabled, re-enabling"; enable_pf; }
  fi
  return 0
}

APP_LSTART=""
proc_name() { basename "$(ps -p "$1" -o comm= 2>/dev/null)" 2>/dev/null; }
# Check both PID and start time so PID reuse cannot fool the watchdog.
app_alive() {
  ps -p "$APP_PID" >/dev/null 2>&1 || return 1
  [ "$(ps -p "$APP_PID" -o lstart= 2>/dev/null)" = "$APP_LSTART" ]
}

job_loaded() { launchctl print "$JOB_DOMAIN/$JOB_LABEL" >/dev/null 2>&1; }
remove_job() {
  launchctl bootout "$JOB_DOMAIN/$JOB_LABEL" >/dev/null 2>&1
  job_loaded && launchctl remove "$JOB_LABEL" >/dev/null 2>&1
  return 0
}
job_exit() {
  if [ "${DG_LAUNCHD:-0}" = 1 ]; then
    trap '' TERM INT HUP
    rm -f "$JOB_PLIST"
    remove_job
  fi
  exit "$1"
}
xml_esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

prepare_run_dir() {
  if [ -L "$RUN_DIR" ]; then rm -f "$RUN_DIR"; fi
  mkdir -p "$RUN_DIR" || return 1
  if [ "$TEST" = 0 ]; then chown root:wheel "$RUN_DIR"; fi
  chmod 755 "$RUN_DIR"
}

STOP=0
CLEANED=0
SLEEP_PID=""
finish() {
  [ "$CLEANED" = 1 ] && return
  CLEANED=1
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
  log "stopping gateway: $1"
  teardown
  CUR_IFS=""; CUR_MODE="off"
  write_status off
  rm -f "$PID_FILE"
}

cmd_run() {
  APP_PID="${1:-}"; CTL_DIR="${2:-}"
  [ "$TEST" = 1 ] || [ "$(id -u)" -eq 0 ] || { echo "Root privileges required" >&2; exit 1; }
  case "$APP_PID" in ''|*[!0-9]*) echo "Invalid PID" >&2; exit 2 ;; esac
  case "$CTL_DIR" in /*) ;; *) echo "Control directory path must be absolute" >&2; exit 2 ;; esac
  [ -d "$CTL_DIR" ] || { echo "Directory not found: $CTL_DIR" >&2; exit 2; }
  prepare_run_dir || job_exit 1
  exec >>"$LOG_FILE" 2>&1 </dev/null

  if [ "$(proc_name "$APP_PID")" != "$APP_NAME" ]; then
    CUR_ERR="bad_app_pid"; write_status off; log "PID $APP_PID is not $APP_NAME, rejecting"; job_exit 2
  fi
  APP_LSTART="$(ps -p "$APP_PID" -o lstart= 2>/dev/null)"


  local old n=0
  old="$(cat "$PID_FILE" 2>/dev/null)"
  case "$old" in ''|*[!0-9]*) old="" ;; esac
  if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null && ps -p "$old" -o command= 2>/dev/null | grep -q "gateway-core.sh"; then
    log "stopping previous instance $old"
    kill -TERM "$old" 2>/dev/null
    while kill -0 "$old" 2>/dev/null && [ $n -lt 15 ]; do sleep 1; n=$((n+1)); done
    kill -0 "$old" 2>/dev/null && kill -KILL "$old" 2>/dev/null
  fi
  if [ -f "$STATE_FILE" ] || [ -f "$TOKEN_FILE" ]; then
    log "found leftovers from previous run — cleaning up"
    teardown
  fi

  echo $$ > "$PID_FILE"
  trap 'STOP=1; [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null' TERM INT HUP
  trap 'finish "unexpected exit"' EXIT
  log "starting: app PID $APP_PID"
  CUR_MODE="starting"; write_status starting

  local tick=0 rc reason=""
  while [ "$STOP" = 0 ]; do
    if ! app_alive; then reason="app exited (PID $APP_PID)"; break; fi
    if [ -e "$CTL_DIR/stop" ]; then reason="stop requested"; break; fi
    if [ $((tick % 5)) -eq 0 ]; then reconcile 1; else reconcile 0; fi
    rc=$?
    if [ "$rc" = 2 ]; then CUR_ERR="start_failed"; reason="failed to enable (see log)"; break; fi
    write_status "${CUR_MODE:-starting}"
    sleep 1 &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null
    SLEEP_PID=""
    tick=$((tick + 1))
  done
  [ -n "$reason" ] || reason="signal"
  finish "$reason"
  trap - EXIT
  job_exit 0
}

cmd_launch() {
  local pid="${1:-}" ctl="${2:-}" t0 i st e
  [ "$TEST" = 1 ] || [ "$(id -u)" -eq 0 ] || { echo "Root privileges required" >&2; exit 1; }
  case "$pid" in ''|*[!0-9]*) echo "launch: invalid PID" >&2; exit 2 ;; esac
  case "$ctl" in /*) ;; *) echo "launch: control directory path must be absolute" >&2; exit 2 ;; esac
  [ -d "$ctl" ] || { echo "launch: directory not found: $ctl" >&2; exit 2; }
  echo "launch: $(date '+%F %T'), pid=$pid, ctl=$ctl, uid=$(id -u), script=$SELF"
  [ "$(proc_name "$pid")" = "$APP_NAME" ] || { echo "launch: PID $pid is not $APP_NAME (it is '$(proc_name "$pid")')"; exit 2; }
  prepare_run_dir || { echo "launch: missing $RUN_DIR"; exit 1; }

  if job_loaded; then
    echo "launch: removing previous job"
    remove_job
    for i in $(seq 1 30); do job_loaded || break; sleep 0.5; done
    sleep 0.2
  fi
  rm -f "$CORE_OUT" "$STATUS_FILE"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    echo "<key>Label</key><string>$(xml_esc "$JOB_LABEL")</string>"
    echo "<key>ProgramArguments</key><array><string>/bin/bash</string><string>$(xml_esc "$SELF")</string><string>run</string><string>$pid</string><string>$(xml_esc "$ctl")</string></array>"
    echo '<key>RunAtLoad</key><true/>'
    echo '<key>KeepAlive</key><false/>'
    echo '<key>ExitTimeOut</key><integer>20</integer>'
    echo "<key>StandardOutPath</key><string>$(xml_esc "$CORE_OUT")</string>"
    echo "<key>StandardErrorPath</key><string>$(xml_esc "$CORE_OUT")</string>"
    echo '<key>EnvironmentVariables</key><dict>'
    echo '<key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>'
    echo '<key>DG_LAUNCHD</key><string>1</string>'
    if [ "$TEST" = 1 ]; then
      echo "<key>DG_TEST_DIR</key><string>$(xml_esc "$DG_TEST_DIR")</string>"
      echo "<key>DG_TEST_APPNAME</key><string>$(xml_esc "$APP_NAME")</string>"
    fi
    echo '</dict>'
    echo '</dict></plist>'
  } > "$JOB_PLIST" || { echo "launch: failed to write $JOB_PLIST"; exit 1; }
  [ "$TEST" = 1 ] || { chown root:wheel "$JOB_PLIST"; chmod 644 "$JOB_PLIST"; }
  plutil -lint "$JOB_PLIST" || { echo "launch: invalid plist"; rm -f "$JOB_PLIST"; exit 1; }

  t0="$(date +%s)"
  echo "launch: launchctl bootstrap $JOB_DOMAIN $JOB_PLIST"
  if ! launchctl bootstrap "$JOB_DOMAIN" "$JOB_PLIST" 2>&1; then
    sleep 0.5
    if ! launchctl bootstrap "$JOB_DOMAIN" "$JOB_PLIST" 2>&1; then
      echo "launch: launchctl bootstrap failed"; rm -f "$JOB_PLIST"; exit 1
    fi
  fi
  for i in $(seq 1 60); do
    st="$(sed -n 's/^mode=//p' "$STATUS_FILE" 2>/dev/null)"
    e="$(sed -n 's/^error=//p' "$STATUS_FILE" 2>/dev/null)"
    hb="$(sed -n 's/^heartbeat=//p' "$STATUS_FILE" 2>/dev/null)"; hb="${hb:-0}"
    ap="$(sed -n 's/^app_pid=//p' "$STATUS_FILE" 2>/dev/null)"
    if [ "$hb" -ge "$t0" ] && [ "$ap" = "$pid" ]; then
      if [ "$st" != "off" ] && { [ "$st" != "starting" ] || [ "$e" = "no_lan" ]; }; then
        echo "launch: gateway started (mode=$st)"; return 0
      fi
      if [ "$st" = "off" ] && [ -n "$e" ]; then echo "launch: gateway refused to start: error=$e"; remove_job; rm -f "$JOB_PLIST"; exit 1; fi
    fi
    sleep 0.25
  done
  echo "launch: gateway did not report status within 15s"
  echo "--- launchctl print ---"; launchctl print "$JOB_DOMAIN/$JOB_LABEL" 2>&1 | head -25
  echo "--- core.out ---"; head -20 "$CORE_OUT" 2>&1
  remove_job; rm -f "$JOB_PLIST"
  exit 1
}

cmd_cleanup() {
  [ "$TEST" = 1 ] || [ "$(id -u)" -eq 0 ] || { echo "Root privileges required: sudo $0 cleanup" >&2; exit 1; }
  if job_loaded; then remove_job; sleep 2; fi
  rm -f "$JOB_PLIST"
  local p; p="$(cat "$PID_FILE" 2>/dev/null)"
  case "$p" in ''|*[!0-9]*) p="" ;; esac
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then kill -TERM "$p"; sleep 3; fi
  teardown
  rm -f "$PID_FILE"
  CUR_MODE=off; write_status off 2>/dev/null
  echo "Done: gateway pf rules removed, forwarding restored."
}

cmd_networks() {
  local e r
  scan_lan
  e="$(egress_if)"
  echo "local subnets: ${LAN_NETS:-none} (interfaces: ${LAN_IFS:-none})"
  echo "Mac own addresses: ${OWN_ADDRS:-none}"
  echo "Mac egress (route to $PROBE_IP): ${e:-none}$(is_tunnel_if "$e" && echo ' — tunnel')"
  echo "IPv4 tunnels: $(vpn_ifs | tr '\n' ' ')"
  for r in $(ifconfig_ -l 2>/dev/null); do
    [ "$r" = lo0 ] && continue
    if_has_inet "$r" && echo "  $r: mtu=$(if_mtu "$r"), gateway for route-to = '$(via_gateway "$r")'"
  done
}

cmd_rules() {
  local e ifs cl l a b c s ip1 ip2 ip3 ip4 vp
  scan_lan
  e="$(egress_if)"
  l="${LAN_IFS:-en0}"
  [ -n "$LAN_NETS" ] || LAN_NETS="192.168.1.0/24"
  if [ $# -gt 0 ]; then cl="$*"
  else
    s="${LAN_NETS%%,*}"; s="${s%/*}"; IFS=. read -r a b c _ <<< "$s"
    ip1="$a.$b.$c.20"; ip2="$a.$b.$c.21"; ip3="$a.$b.$c.22"; ip4="$a.$b.$c.23"
    cl="$ip1 $ip2"
  fi
  : "${ip3:=}"; : "${ip4:=}"
  CLIENTS="$cl"; BLOCKED=""
  vp="${ip3:+$ip3=utun4=-}"
  echo "### current: egress='${e:-none}', LAN='$l' [$LAN_NETS], anchor='$PF_ANCHOR', sample clients: $cl"
  echo "### fallback main pf ruleset (only used if com.apple/* anchor is missing)"
  gen_main_conf
  echo
  echo "### anchor $PF_ANCHOR — STATE 1: VPN active"
  emit_anchor_rules vpn "$l" "$(compute_nat_ifs vpn "$e" "$l")" "$cl" "" ""
  echo
  echo "### anchor $PF_ANCHOR — STATE 2: VPN down, kill-switch ON"
  emit_anchor_rules blocked "$l" "" "$cl" "" ""
  echo
  echo "### anchor $PF_ANCHOR — STATE 3: no VPN (or kill-switch OFF)"
  emit_anchor_rules direct "$l" "$(compute_nat_ifs direct "$l" "$l")" "$cl" "" ""
  echo
  echo "### anchor $PF_ANCHOR — no clients"
  emit_anchor_rules vpn "$l" "" "" "" ""
  echo
  echo "### anchor $PF_ANCHOR — STATE 4: one device disabled (${ip4:-—} blocked, fail-closed)"
  emit_anchor_rules vpn "$l" "$(compute_nat_ifs vpn "$e" "$l")" "$cl" "$ip4" ""
  echo
  echo "### anchor $PF_ANCHOR — STATE 5: custom tunnel utun4 (no gateway) and physical interface $l via ${ip1%.*}.1"
  emit_anchor_rules vpn "$l" "$(compute_nat_ifs vpn "$e" "$l")" "$ip1" "" "${vp:+$vp }${ip2:+$ip2=$l=${ip1%.*}.1}"
}

case "${1:-}" in
  run)      shift; cmd_run "$@" ;;
  launch)   shift; cmd_launch "$@" ;;
  cleanup)  cmd_cleanup ;;
  rules)    shift; cmd_rules "$@" ;;
  networks) cmd_networks ;;
  status)   cat "$STATUS_FILE" 2>/dev/null || echo "mode=off" ;;
  *) echo "Usage: gateway-core.sh run <pid> <ctl_dir> | launch <pid> <ctl_dir> | rules | networks | status | cleanup" >&2; exit 2 ;;
esac
