#!/bin/bash
[ -n "${BIN:-}" ] || return 0 2>/dev/null || exit 0
ROOT="$PWD"
W="$(mktemp -d /tmp/dgsetup-test.XXXXXX)"
export FAKE_PW='P@ss w0rd"$x'
export FAKE_DIR="$W/dev" DG_SSH_BIN="$ROOT/tests/fake-ssh.sh" DG_ASKPASS="$ROOT/Resources/askpass.sh" \
  DG_DEVICE_SCRIPT="$ROOT/Resources/device-setup.sh" DG_PUBKEY="$W/id.pub" DG_IDENTITY="$W/id" DG_POLL=0.05 DG_SETUP_PW="$FAKE_PW"
echo "ssh-ed25519 AAAATESTKEY tester@mac" > "$W/id.pub"
newdev() { rm -rf "$FAKE_DIR"; mkdir -p "$FAKE_DIR"
  cat > "$FAKE_DIR/preflight.txt" <<'PF'
hostname=lab2
os=Ubuntu 24.04.5 LTS
user=bob
lan_ip=192.168.1.120
default_via=192.168.1.1
nm_active=1
sudo_nopasswd=0
gw_ping=1
via_gw=0
hosts_added=0
backup=0
installed=0
profile=u1|HomeWiFi|802-11-wireless|wlp4s0|active profile in 192.168.1.x
profiles_n=1
PF
}
cli() { "$BIN" --setup-cli "$@"; }
echo "== W: Connect via this Mac using mocked ssh (no real devices)"
"$BIN" --self-test-devices >/dev/null 2>"$W/st1.txt"; rc1=$?
"$BIN" --self-test-setup >/dev/null 2>"$W/st2.txt"; rc2=$?
check "W: --self-test-devices (ARP, MAC, validation, devices.json, clients)" '[ $rc1 = 0 ]'
check "W: --self-test-setup (preflight parsing, params, dry-run)" '[ $rc2 = 0 ]'
unset DG_SSH_BIN_SAVE; SAVE="$DG_SSH_BIN"
out="$(env -u DG_SSH_BIN "$BIN" --setup-cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: without DG_SSH_BIN CLI refuses to run ssh" '[ $rc = 2 ] && echo "$out" | grep -q DG_SSH_BIN'
export DG_SSH_BIN="$SAVE"

out="$(env -u DG_SSH_BIN "$BIN" --setup-cli plan bob 192.168.1.120 192.168.1.111 2>&1)"
check "W: dry-run: plan without ssh or password" 'echo "$out" | grep -q "RESULT: ok" && ! echo "$out" | grep -qF "w0rd" && echo "$out" | grep -q "apply --gw 192.168.1.111"'

newdev
out="$(cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: full scenario finished with RESULT: ok" '[ $rc = 0 ] && echo "$out" | grep -q "RESULT: ok" && [ "$(echo "$out" | grep -c "^step ")" = 8 ]'
check "W: Mac key added to authorized_keys, key auth verified" 'grep -q AAAATESTKEY "$FAKE_DIR/authorized_keys"'
check "W: script uploaded and matched SHA-256" 'cmp -s "$FAKE_DIR/uploaded.sh" Resources/device-setup.sh && cmp -s "$FAKE_DIR/installed.sh" Resources/device-setup.sh'
newdev
out="$(DG_HOSTS=$'10.9.8.7 intranet.example' cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: hosts entries no longer passed (no --hosts-b64)" '[ $rc = 0 ] && ! grep -q "hosts-b64" "$FAKE_DIR/device.log"'
newdev
out="$(cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: device order: install -> backup -> apply -> confirm" '[ "$(grep -n "" "$FAKE_DIR/device.log" | sed "s/^[0-9]*://" | cut -d" " -f1 | tr "\n" " ")" = "install backup apply status confirm " ] || [ "$(cut -d" " -f1 "$FAKE_DIR/device.log" | grep -v status | tr "\n" " ")" = "install backup apply confirm " ]'
check "W: apply received Mac gateway, DNS, and timer" 'grep -q "apply --gw 192.168.1.111 --dns .1.1.1.1 9.9.9.9. --timer 180" "$FAKE_DIR/device.log"'
check "W: PASSWORD NOT IN ssh ARGS" '! grep -qF "w0rd" "$FAKE_DIR/argv.log" && ! grep -qF "P@ss" "$FAKE_DIR/argv.log"'
check "W: password not in CLI output or state files (except stdin sudo)" '! echo "$out" | grep -qF "w0rd" && ! grep -rlF "w0rd" "$FAKE_DIR" | grep -v "/stdin\." | grep -q .'
check "W: password via SSH_ASKPASS_REQUIRE=force" 'grep -q "SSH_ASKPASS_REQUIRE=force" "$FAKE_DIR/env.log" && grep -q "askpass.sh" "$FAKE_DIR/env.log"'
check "W: password auth disables pubkeys, key auth uses BatchMode" 'grep -q "PubkeyAuthentication=no" "$FAKE_DIR/argv.log" && grep -q "BatchMode=yes" "$FAKE_DIR/argv.log"'
check "W: ssh ignores user config (-F /dev/null), strict TOFU" 'grep -q -- "-F /dev/null" "$FAKE_DIR/argv.log" && grep -q "StrictHostKeyChecking=accept-new" "$FAKE_DIR/argv.log" && ! grep -q "StrictHostKeyChecking=no" "$FAKE_DIR/argv.log"'
check "W: no leading-dash login injections in args: user@host in every call" '[ "$(grep -c " bob@192.168.1.120 " "$FAKE_DIR/argv.log")" = "$(wc -l < "$FAKE_DIR/argv.log" | tr -d " ")" ]'

out="$(FAKE_KEY_PRESENT=1 cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: repeated setup is idempotent (RESULT: ok)" '[ $rc = 0 ] && echo "$out" | grep -q "RESULT: ok"'

newdev
sed -i.bak 's/sudo_nopasswd=0/sudo_nopasswd=1/' "$FAKE_DIR/preflight.txt"
out="$(FAKE_KEY_PRESENT=1 FAKE_SUDO_NOPASS=1 DG_SETUP_PW= cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: passwordless (key + sudo -n) — RESULT: ok, confirm present" '[ $rc = 0 ] && echo "$out" | grep -q "RESULT: ok" && [ -f "$FAKE_DIR/confirmed" ]'
check "W: passwordless uses sudo -n, no sudo -S and no ASKPASS" 'grep -q "sudo -n " "$FAKE_DIR/argv.log" && ! grep -q "sudo -S" "$FAKE_DIR/argv.log" && ! grep -q "SSH_ASKPASS_REQUIRE=force" "$FAKE_DIR/env.log"'
newdev
sed -i.bak 's/sudo_nopasswd=0/sudo_nopasswd=1/' "$FAKE_DIR/preflight.txt"
out="$(FAKE_KEY_PRESENT=1 FAKE_SUDO_NOPASS=0 DG_SETUP_PW= cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: key present, but sudo -n denied — error, no apply" '[ $rc = 1 ] && [ ! -f "$FAKE_DIR/gw" ]'

newdev
out="$(DG_SETUP_PW=wrong cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: wrong SSH password — clear error, nothing applied" '[ $rc = 1 ] && echo "$out" | grep -q "Incorrect username or password" && [ ! -f "$FAKE_DIR/backup" ]'

newdev
out="$(FAKE_SUDO_PW=other cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: wrong sudo password — error before backup/apply" '[ $rc = 1 ] && echo "$out" | grep -q "sudo" && [ ! -f "$FAKE_DIR/backup" ] && [ ! -f "$FAKE_DIR/gw" ]'

newdev; sed -i.bak 's/nm_active=1/nm_active=0/; /^profile=/d' "$FAKE_DIR/preflight.txt"
out="$(cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: no matching network fails before any changes (key not installed)" '[ $rc = 1 ] && echo "$out" | grep -q "This computer cannot be configured automatically" && [ ! -f "$FAKE_DIR/key_installed" ] && [ ! -f "$FAKE_DIR/backup" ]'

newdev
out="$(FAKE_APPLY_FAIL=1 cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: apply failed — immediate rollback, RESULT: error" '[ $rc = 1 ] && [ -f "$FAKE_DIR/rolled_back" ] && echo "$out" | grep -q "Rolling back changes"'

newdev
out="$(FAKE_LOST_AFTER_APPLY=1 DG_POLL=0.01 cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: connectivity lost after apply — NO confirm, error with auto-rollback timeout" '[ $rc = 1 ] && [ ! -f "$FAKE_DIR/confirmed" ] && echo "$out" | grep -q "automatically revert its settings in 180 s"'

newdev
out="$(FAKE_APPLY_BAD=1 cli apply bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: apply_state=failed — rollback, no confirm" '[ $rc = 1 ] && [ -f "$FAKE_DIR/rolled_back" ] && [ ! -f "$FAKE_DIR/confirmed" ]'

newdev; touch "$FAKE_DIR/key_installed"
out="$(cli rollback bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: Restore direct internet (rollback) succeeded via key" '[ $rc = 0 ] && [ -f "$FAKE_DIR/rolled_back" ] && echo "$out" | grep -q "RESULT: ok"'
newdev
sed -i.bak 's/sudo_nopasswd=0/sudo_nopasswd=1/' "$FAKE_DIR/preflight.txt"
touch "$FAKE_DIR/key_installed"
out="$(FAKE_KEY_PRESENT=1 FAKE_SUDO_NOPASS=1 DG_SETUP_PW= cli rollback bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: passwordless rollback (key + sudo -n)" '[ $rc = 0 ] && [ -f "$FAKE_DIR/rolled_back" ] && echo "$out" | grep -q "RESULT: ok" && grep -q "sudo -n " "$FAKE_DIR/argv.log"'
newdev
out="$(cli rollback bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: rollback without key access — error, nothing broken" '[ $rc = 1 ] && [ ! -f "$FAKE_DIR/rolled_back" ]'
newdev
touch "$FAKE_DIR/key_installed"
out="$(FAKE_KEY_PRESENT=1 DG_SETUP_PW= cli rollback bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: rollback with key, no sudo -n and no password — asks password, skips sudo -n" '[ $rc = 1 ] && [ ! -f "$FAKE_DIR/rolled_back" ] && echo "$out" | grep -q "passwordless sudo is not configured" && ! grep -q "sudo -n " "$FAKE_DIR/argv.log"'
newdev
touch "$FAKE_DIR/key_installed"
out="$(DG_PUBKEY="$W/no-such-key.pub" cli rollback bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: rollback works without .pub file" '[ $rc = 0 ] && [ -f "$FAKE_DIR/rolled_back" ] && echo "$out" | grep -q "RESULT: ok"'

KEYS="$W/ssh-both"
mkdir -p "$KEYS"
: > "$KEYS/id_ed25519"
: > "$KEYS/id_rsa"
newdev
sed -i.bak 's/sudo_nopasswd=0/sudo_nopasswd=1/' "$FAKE_DIR/preflight.txt"
SAVE_ID="$DG_IDENTITY"
unset DG_IDENTITY
export DG_SSH_DIR="$KEYS"
out="$(FAKE_KEY_PRESENT=1 FAKE_SUDO_NOPASS=1 FAKE_REQUIRE_ID=id_rsa DG_SETUP_PW= cli preflight bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: key auth works when only id_rsa is accepted (not just id_ed25519)" '[ $rc = 0 ] && echo "$out" | grep -q "RESULT: ok" && grep -- "-i" "$FAKE_DIR/argv.log" | grep -q "id_rsa"'
ONLYED="$W/ssh-ed25519-only"
mkdir -p "$ONLYED"
: > "$ONLYED/id_ed25519"
newdev
export DG_SSH_DIR="$ONLYED"
out="$(FAKE_KEY_PRESENT=1 FAKE_REQUIRE_ID=id_rsa DG_SETUP_PW= cli preflight bob 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: if no matching key — Key not accepted, no empty password" '[ $rc = 1 ] && echo "$out" | grep -q "SSH key rejected"'
export DG_IDENTITY="$SAVE_ID"
unset DG_SSH_DIR

out="$(cli apply '-oProxyCommand=x' 192.168.1.120 192.168.1.111 2>&1)"; rc=$?
check "W: login injection rejected before ssh" '[ $rc = 2 ]'
out="$(cli apply bob 8.8.8.8 192.168.1.111 2>&1)"; rc=$?
check "W: external IP rejected" '[ $rc = 2 ]'
rm -rf "$W"
