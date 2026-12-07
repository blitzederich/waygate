#!/bin/bash
D="${FAKE_DIR:?}"
n=$(( $(cat "$D/n" 2>/dev/null || echo 0) + 1 )); echo $n > "$D/n"
printf '%s\n' "$*" >> "$D/argv.log"
args=("$@"); remote="${args[$((${#args[@]}-1))]}"
pwmode=0; for a in "$@"; do [ "$a" = "PubkeyAuthentication=no" ] && pwmode=1; done
env | grep -E '^(SSH_ASKPASS|SSH_ASKPASS_REQUIRE)=' | sed "s/^/call$n /" >> "$D/env.log"
if [ $pwmode = 1 ]; then
  got="$("$SSH_ASKPASS" "Password:" 2>/dev/null)"
  if [ "$got" != "$FAKE_PW" ]; then echo "bob@host: Permission denied (publickey,password)." >&2; exit 255; fi
else
  [ -f "$D/key_installed" ] || [ "${FAKE_KEY_PRESENT:-0}" = 1 ] || { echo "bob@host: Permission denied (publickey)." >&2; exit 255; }
  if [ -n "${FAKE_REQUIRE_ID:-}" ]; then
    ok=0; prev=""
    for a in "$@"; do
      if [ "$prev" = "-i" ]; then
        case "$a" in */"$FAKE_REQUIRE_ID"|"$FAKE_REQUIRE_ID") ok=1 ;; esac
      fi
      prev="$a"
    done
    [ $ok = 1 ] || { echo "bob@host: Permission denied (publickey)." >&2; exit 255; }
  fi
fi
cat > "$D/stdin.$n" 2>/dev/null
if [ "${FAKE_LOST_AFTER_APPLY:-0}" = 1 ] && [ -f "$D/gw" ] && [ ! -f "$D/rolled_back" ] && [[ "$remote" == *sudo* ]]; then
  echo "ssh: connect to host: Connection timed out" >&2; exit 255
fi
case "$remote" in
  "env LC_ALL=C "*) remote="${remote#env LC_ALL=C }" ;;
esac
sudo_n=0
case "$remote" in
  "sudo -n "*) sudo_n=1; remote="sudo -S -p '' ${remote#sudo -n }" ;;
esac
sudo_ok() {
  if [ $sudo_n = 1 ]; then
    [ "${FAKE_SUDO_NOPASS:-0}" = 1 ] || { echo "sudo: a password is required" >&2; return 1; }
    return 0
  fi
  [ "$(head -1 "$D/stdin.$n")" = "${FAKE_SUDO_PW:-$FAKE_PW}" ] || { echo "Sorry, try again."; echo "sudo: 1 incorrect password attempt"; return 1; }
}
case "$remote" in
  "bash -s -- preflight"*)
    cat "${FAKE_PREFLIGHT:-$D/preflight.txt}" ;;
  "umask 077; mkdir -p ~/.ssh"*)
    cat "$D/stdin.$n" >> "$D/authorized_keys"; touch "$D/key_installed" ;;
  true) ;;
  "umask 077; cat > "*)
    cp "$D/stdin.$n" "$D/uploaded.sh"; shasum -a 256 "$D/uploaded.sh" | cut -d' ' -f1 ;;
  "sudo -S -p '' install"*)
    sudo_ok || exit 1
    cp "$D/uploaded.sh" "$D/installed.sh"; echo "install" >> "$D/device.log"; shasum -a 256 "$D/installed.sh" | cut -d' ' -f1 ;;
  "sudo -S -p '' /usr/local/sbin/waygate-setup "*)
    sudo_ok || exit 1
    sub="${remote#sudo -S -p \'\' /usr/local/sbin/waygate-setup }"
    echo "$sub" >> "$D/device.log"
    case "$sub" in
      backup*) touch "$D/backup" ;;
      apply*)
        [ "${FAKE_APPLY_FAIL:-0}" = 1 ] && { echo "[dg] ERROR: nmcli" >&2; exit 1; }
        gw="$(echo "$sub" | sed -n 's/.*--gw \([0-9.]*\).*/\1/p')"; echo "$gw" > "$D/gw"
        if [ "${FAKE_APPLY_BAD:-0}" = 1 ]; then echo failed > "$D/state"; else echo done > "$D/state"; fi
        rm -f "$D/rolled_back" "$D/confirmed" ;;
      status)
        if [ "${FAKE_LOST_AFTER_APPLY:-0}" = 1 ] && [ -f "$D/gw" ] && [ ! -f "$D/rolled_back" ]; then echo "ssh: connect to host: Connection timed out" >&2; exit 255; fi
        echo "apply_state=$(cat "$D/state" 2>/dev/null || echo none)"; echo "default_via=$(cat "$D/gw" 2>/dev/null || echo 192.168.1.1)" ;;
      confirm) touch "$D/confirmed" ;;
      rollback) touch "$D/rolled_back"; rm -f "$D/gw" "$D/state" ;;
    esac ;;
  *) echo "fake ssh: unexpected command: $remote" >&2; exit 99 ;;
esac
exit 0
