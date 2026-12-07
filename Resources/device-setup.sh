#!/bin/bash
# =============================================================================
#
#
# =============================================================================
set -u
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

NMCLI="${DGS_NMCLI:-nmcli}"
IPBIN="${DGS_IP:-ip}"
SYSTEMD_RUN="${DGS_SYSTEMD_RUN:-systemd-run}"
SYSTEMCTL="${DGS_SYSTEMCTL:-systemctl}"
BACKUP_DIR="${DGS_BACKUP_DIR:-/var/backups/waygate}"
HOSTS_FILE="${DGS_HOSTS_FILE:-/etc/hosts}"
SELF="${DGS_SELF:-/usr/local/sbin/waygate-setup}"
NM_DIR="${DGS_NM_DIR:-/etc/NetworkManager/system-connections}"
NETPLAN_DIR="${DGS_NETPLAN_DIR:-/etc/netplan}"
GW_HINT=""
UNIT="waygate-autorollback"
PROPS="ipv4.gateway ipv4.never-default ipv4.ignore-auto-routes ipv4.routes ipv4.ignore-auto-dns ipv4.dns ipv6.method"

gw_valid() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
say() { echo "[dg] $*"; }
die() { echo "[dg] ERROR: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || [ "${DGS_ALLOW_NONROOT:-0}" = 1 ] || die "root privileges (sudo) required"; }

nm_running() { "$NMCLI" -t -f RUNNING general 2>/dev/null | grep -q '^running'; }
nm_get() { "$NMCLI" -g "$2" connection show uuid "$1" 2>/dev/null; }
lan_dev() {
  if [ -n "$GW_HINT" ]; then
    "$IPBIN" -4 route get "$GW_HINT" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
  else
    "$IPBIN" -4 route show default 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
  fi
}
dev_has_lan_ip() { [ -n "$1" ] && [ "$1" = "$(lan_dev)" ]; }

select_profiles() {
  local uuid type dev name reason
  while IFS=: read -r uuid type dev; do
    [ -n "$uuid" ] || continue
    case "$type" in 802-3-ethernet|ethernet|802-11-wireless|wifi) ;; *) continue ;; esac
    [ -n "$(nm_get "$uuid" connection.slave-type)" ] && continue
    reason=""
    if [ -n "$dev" ] && dev_has_lan_ip "$dev"; then reason="active LAN profile"
    else case "$type" in 802-3-ethernet|ethernet) reason="wired profile" ;; esac
    fi
    [ -n "$reason" ] || continue
    name="$(nm_get "$uuid" connection.id)"
    echo "$uuid|$name|$type|$dev|$reason"
  done < <("$NMCLI" -t -f UUID,TYPE,DEVICE connection show 2>/dev/null)
}

route_via() { "$IPBIN" -4 route show "$@" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}'; }
default_via() {
  local d a b
  d="$(route_via default)"
  [ -n "$d" ] && { echo "$d"; return; }
  a="$(route_via 0.0.0.0/1)"; b="$(route_via 128.0.0.0/1)"
  [ -n "$a" ] && [ "$a" = "$b" ] && { echo "$a"; return; }
  a="$(route_via 1.0.0.0/8)"; b="$(route_via 128.0.0.0/1)"
  [ -n "$a" ] && [ "$a" = "$b" ] && echo "$a"
}
first_lan_ip() { local d; d="$(lan_dev)"; [ -n "$d" ] && "$IPBIN" -4 -o addr show dev "$d" 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}'; }

cmd_preflight() {
  local gw="" line n=0
  while [ $# -gt 0 ]; do case "$1" in --gw) gw="$2"; shift 2 ;; *) shift ;; esac; done
  gw_valid "$gw" && GW_HINT="$gw"
  echo "hostname=$(hostname 2>/dev/null)"
  echo "os=$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
  echo "user=$(id -un)"
  echo "lan_ip=$(first_lan_ip)"
  echo "default_via=$(default_via)"
  if nm_running; then echo "nm_active=1"; else echo "nm_active=0"; fi
  echo "sudo_nopasswd=$(sudo -n true 2>/dev/null && echo 1 || echo 0)"
  if [ -n "$gw" ]; then
    echo "gw_ping=$(ping -c1 -W2 "$gw" >/dev/null 2>&1 && echo 1 || echo 0)"
    [ "$(default_via)" = "$gw" ] && echo "via_gw=1" || echo "via_gw=0"
  fi
  [ -f "$BACKUP_DIR/original.ok" ] && echo "backup=1" || echo "backup=0"
  [ -x "$SELF" ] && echo "installed=1" || echo "installed=0"
  if nm_running; then
    while IFS= read -r line; do echo "profile=$line"; n=$((n+1)); done < <(select_profiles)
  fi
  echo "profiles_n=$n"
}

# Arm auto-rollback via systemd transient timer, falling back to detached sleep.
timer_arm() {
  local sec="$1"
  timer_disarm
  if command -v "$SYSTEMD_RUN" >/dev/null 2>&1 && "$SYSTEMD_RUN" --unit="$UNIT" --on-active="${sec}s" --timer-property=AccuracySec=1s "$SELF" rollback --auto >/dev/null 2>&1; then
    echo "systemd" > "$BACKUP_DIR/timer.kind"
  else
    ( setsid nohup bash -c "sleep $sec; exec '$SELF' rollback --auto" >/dev/null 2>&1 < /dev/null & echo $! > "$BACKUP_DIR/timer.pid" )
    echo "sleep" > "$BACKUP_DIR/timer.kind"
  fi
  date +%s > "$BACKUP_DIR/timer.armed"
  say "auto-rollback armed: ${sec}s"
}
timer_disarm() {
  "$SYSTEMCTL" stop "$UNIT.timer" "$UNIT.service" >/dev/null 2>&1
  if [ -f "$BACKUP_DIR/timer.pid" ]; then kill "$(cat "$BACKUP_DIR/timer.pid")" >/dev/null 2>&1; rm -f "$BACKUP_DIR/timer.pid"; fi
  rm -f "$BACKUP_DIR/timer.armed" "$BACKUP_DIR/timer.kind"
}

cmd_backup() {
  need_root
  while [ $# -gt 0 ]; do case "$1" in --gw) gw_valid "$2" && GW_HINT="$2"; shift 2 ;; *) shift ;; esac; done
  nm_running || die "NetworkManager is not running — automatic setup is not supported on this device"
  mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || die "failed to create $BACKUP_DIR"
  if [ -f "$BACKUP_DIR/original.ok" ]; then say "backup already exists — keeping original configuration"; return 0; fi
  : > "$BACKUP_DIR/profiles.list"
  local row uuid name p v rows
  rows=(); while IFS= read -r _r; do rows+=("$_r"); done < <(select_profiles)
  for row in "${rows[@]}"; do
    [ -n "$row" ] || continue
    uuid="${row%%|*}"; name="$(echo "$row" | cut -d'|' -f2)"
    : > "$BACKUP_DIR/$uuid.orig"
    for p in $PROPS; do
      v="$(nm_get "$uuid" "$p")"
      printf '%s\t%s\n' "$p" "$v" >> "$BACKUP_DIR/$uuid.orig"
    done
    printf '%s\t%s\n' "$uuid" "$name" >> "$BACKUP_DIR/profiles.list"
    say "saved profile '$name'"
  done
  [ -s "$BACKUP_DIR/profiles.list" ] || die "no profiles to configure"
  cp -p "$HOSTS_FILE" "$BACKUP_DIR/hosts.orig" 2>/dev/null
  "$IPBIN" route > "$BACKUP_DIR/routes.txt" 2>/dev/null
  cp -p /etc/resolv.conf "$BACKUP_DIR/resolv.conf.orig" 2>/dev/null
  tar -C / -cpf "$BACKUP_DIR/network-config.tar" "${NM_DIR#/}" "${NETPLAN_DIR#/}" 2>/dev/null
  chmod 600 "$BACKUP_DIR"/* 2>/dev/null
  date '+%F %T' > "$BACKUP_DIR/original.ok"
  say "backup: $BACKUP_DIR"
}

routes_simple() { sed -E 's/\{ *ip = ([^,]+), nh = ([^,]+), mt = ([0-9]+) *\}/\1 \2 \3/g; s/\{ *ip = ([^,]+), nh = ([^ ,}]+) *\}/\1 \2/g'; }

reapply_profile() { # uuid
  local uuid="$1" dev
  dev="$("$NMCLI" -t -f UUID,DEVICE connection show --active 2>/dev/null | awk -F: -v u="$uuid" '$1==u{print $2; exit}')"
  if [ -n "$dev" ]; then
    "$NMCLI" device reapply "$dev" >/dev/null 2>&1 || "$NMCLI" connection up uuid "$uuid" >/dev/null 2>&1
  fi
}

nm_modify() { # uuid args...
  local uuid="$1" err rc
  shift
  err="$("$NMCLI" connection modify uuid "$uuid" "$@" < /dev/null 2>&1)"
  rc=$?
  [ $rc -eq 0 ] || printf '%s' "$err"
  return $rc
}

routes_cover_ipv4() { # gw
  local g="$1" m=100
  printf '%s' "1.0.0.0/8 $g $m,2.0.0.0/7 $g $m,4.0.0.0/6 $g $m,8.0.0.0/5 $g $m,16.0.0.0/4 $g $m,32.0.0.0/3 $g $m,64.0.0.0/2 $g $m,128.0.0.0/1 $g $m"
}

apply_profile() { # uuid name gw dns
  local uuid="$1" name="$2" gw="$3" dns="$4" err="" ipv6 how all_err=""
  try_mod() {
    how="$1"; ipv6="$2"; shift 2
    if err="$(nm_modify "$uuid" "$@")"; then
      reapply_profile "$uuid"
      say "profile '$name': gateway $gw ($how), DNS $dns, IPv6 $ipv6"
      return 0
    fi
    all_err="${all_err:+$all_err; }${how}: $err"
    return 1
  }
  # Try 0.0.0.0/0, split /1 pair, non-zero routes (needed by nmcli 1.10), then ipv4.gateway.
  for ipv6 in disabled ignore; do
    try_mod "route 0.0.0.0/0" "$ipv6" \
      ipv4.never-default no ipv4.ignore-auto-routes yes \
      ipv4.routes "0.0.0.0/0 $gw 100" \
      ipv4.ignore-auto-dns yes ipv4.dns "$dns" ipv6.method "$ipv6" && return 0
    try_mod "routes 0.0.0.0/1 and 128.0.0.0/1" "$ipv6" \
      ipv4.never-default yes ipv4.ignore-auto-routes yes \
      ipv4.routes "0.0.0.0/1 $gw 100,128.0.0.0/1 $gw 100" \
      ipv4.ignore-auto-dns yes ipv4.dns "$dns" ipv6.method "$ipv6" && return 0
    try_mod "routes without dest 0.0.0.0" "$ipv6" \
      ipv4.never-default yes ipv4.ignore-auto-routes yes \
      ipv4.routes "$(routes_cover_ipv4 "$gw")" \
      ipv4.ignore-auto-dns yes ipv4.dns "$dns" ipv6.method "$ipv6" && return 0
    try_mod "via ipv4.gateway" "$ipv6" \
      ipv4.gateway "$gw" ipv4.never-default no ipv4.ignore-auto-routes yes \
      ipv4.ignore-auto-dns yes ipv4.dns "$dns" ipv6.method "$ipv6" && return 0
  done
  say "profile '$name': failed to modify: $all_err"
  printf '%s\n' "«$name»: $all_err" >> "$BACKUP_DIR/apply.error"
  return 1
}

apply_worker() { # gw dns
  local gw="$1" dns="$2" row uuid name dev rc=0 rows
  [ -f "$BACKUP_DIR/profiles.list" ] || { say "no backup found"; return 1; }
  : > "$BACKUP_DIR/apply.error"
  rows=(); while IFS= read -r _r; do rows+=("$_r"); done < <(select_profiles)
  for row in "${rows[@]}"; do
    [ -n "$row" ] || continue
    uuid="${row%%|*}"; name="$(echo "$row" | cut -d'|' -f2)"; dev="$(echo "$row" | cut -d'|' -f4)"
    if apply_profile "$uuid" "$name" "$gw" "$dns"; then
      continue
    fi
    if dev_has_lan_ip "$dev"; then
      rc=1
    else
      say "profile '$name' is not active on LAN — ignoring non-fatal error"
    fi
  done
  return $rc
}

cmd_apply() {
  need_root
  local gw="" dns="1.1.1.1 9.9.9.9" timer=0 fg="${DGS_FOREGROUND:-0}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --gw) gw="$2"; shift 2 ;; --dns) dns="$2"; shift 2 ;;
      --timer) timer="$2"; shift 2 ;; --worker) fg=worker; shift ;; *) shift ;;
    esac
  done
  gw_valid "$gw" || die "--gw <Mac IPv4> is required"
  case "$timer" in ''|*[!0-9]*) die "--timer: seconds expected" ;; esac
  GW_HINT="$gw"
  [ -f "$BACKUP_DIR/original.ok" ] || die "run backup first"
  if [ "$fg" != worker ] && [ "$fg" != 1 ]; then
    echo running > "$BACKUP_DIR/apply.state"
    : > "$BACKUP_DIR/apply.error"; : > "$BACKUP_DIR/apply.log"
    [ "$timer" -gt 0 ] && timer_arm "$timer"
    ( setsid nohup "$SELF" apply --worker --gw "$gw" --dns "$dns" > "$BACKUP_DIR/apply.log" 2>&1 < /dev/null & )
    say "apply started in background"
    return 0
  fi
  [ "$fg" = 1 ] && { echo running > "$BACKUP_DIR/apply.state"; [ "$timer" -gt 0 ] && timer_arm "$timer"; }
  if apply_worker "$gw" "$dns"; then echo done > "$BACKUP_DIR/apply.state"; say "done"; else echo failed > "$BACKUP_DIR/apply.state"; say "finished with errors"; return 1; fi
}

status_oneline() { # file
  [ -f "$1" ] || return 0
  tr '\n' ';' < "$1" | tr -d '\r' | tr '=' ':' | head -c 400
}

cmd_status() {
  local st="none" armed=0
  [ -f "$BACKUP_DIR/apply.state" ] && st="$(cat "$BACKUP_DIR/apply.state")"
  [ -f "$BACKUP_DIR/timer.armed" ] && armed=1
  echo "apply_state=$st"
  echo "timer_armed=$armed"
  echo "default_via=$(default_via)"
  echo "backup=$([ -f "$BACKUP_DIR/original.ok" ] && echo 1 || echo 0)"
  echo "rolled_back=$([ -f "$BACKUP_DIR/rolled_back" ] && echo 1 || echo 0)"
  echo "confirmed=$([ -f "$BACKUP_DIR/confirmed" ] && echo 1 || echo 0)"
  echo "apply_error=$(status_oneline "$BACKUP_DIR/apply.error")"
  echo "apply_log=$(status_oneline "$BACKUP_DIR/apply.log")"
}

cmd_confirm() {
  need_root
  timer_disarm
  date '+%F %T' > "$BACKUP_DIR/confirmed"; rm -f "$BACKUP_DIR/rolled_back"
  say "confirmed, auto-rollback disarmed"
}

cmd_rollback() {
  need_root
  local auto=0 row uuid name p v line rc=0
  [ "${1:-}" = "--auto" ] && auto=1
  [ -f "$BACKUP_DIR/profiles.list" ] || die "no backup found — nothing to roll back"
  [ "$auto" = 1 ] && say "AUTO-ROLLBACK: connectivity to Mac not confirmed"
  timer_disarm
  while IFS=$'\t' read -r uuid name; do
    [ -n "$uuid" ] || continue
    if ! "$NMCLI" -g connection.id connection show uuid "$uuid" >/dev/null 2>&1; then say "profile '$name' deleted — skipping"; continue; fi
    local args=()
    while IFS=$'\t' read -r p v; do
      [ -n "$p" ] || continue
      [ "$p" = "ipv4.routes" ] && v="$(printf '%s' "$v" | routes_simple)"
      args+=("$p" "$v")
    done < "$BACKUP_DIR/$uuid.orig"
    if "$NMCLI" connection modify uuid "$uuid" "${args[@]}" < /dev/null; then reapply_profile "$uuid"; say "profile '$name' restored"; else say "profile '$name': failed to restore"; rc=1; fi
  done < "$BACKUP_DIR/profiles.list"
  echo rolled_back > "$BACKUP_DIR/apply.state"
  date '+%F %T' > "$BACKUP_DIR/rolled_back"; rm -f "$BACKUP_DIR/confirmed"
  say "network restored"
  return $rc
}

cmd="${1:-help}"; [ $# -gt 0 ] && shift
case "$cmd" in
  preflight) cmd_preflight "$@" ;;
  backup)    cmd_backup "$@" ;;
  apply)     cmd_apply "$@" ;;
  status)    cmd_status ;;
  confirm)   cmd_confirm ;;
  rollback)  cmd_rollback "$@" ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; [ "$cmd" = help ] ;;
esac
