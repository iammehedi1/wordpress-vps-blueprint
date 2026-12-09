#!/usr/bin/env bash
# End-to-end test on a disposable Ubuntu 24.04 machine (in CI: the GitHub-hosted runner VM, connection: local).
# Provision -> second run must report changed=0 -> back up -> provision an isolated second instance ->
# refuse a tampered backup -> restore -> the seeded record and file checksum must match over HTTP.
# Needs: sudo, jq, curl, ansible-playbook, WPB_PRIMARY_DB_PASSWORD and WPB_RESTORE_DB_PASSWORD in the env.
# Never run this on a machine you care about: it installs and reconfigures nginx, PHP-FPM and MariaDB.
set -euo pipefail

cd "$(dirname "$0")/.."
export ANSIBLE_CONFIG=$PWD/ansible.cfg ANSIBLE_NOCOLOR=1 ANSIBLE_DEPRECATION_WARNINGS=0

: "${WPB_PRIMARY_DB_PASSWORD:?set WPB_PRIMARY_DB_PASSWORD}"
: "${WPB_RESTORE_DB_PASSWORD:?set WPB_RESTORE_DB_PASSWORD}"

EVID=.tmp/evidence
rm -rf "$EVID" backups
mkdir -p "$EVID"
OUT=$EVID/ci-evidence.txt
: > "$OUT"

PRIMARY_URL=http://127.0.0.1:10601/health.php
RESTORE_URL=http://127.0.0.1:10602/health.php
SEED_VALUE=$(awk '/^wp_site_seed_value:/ {print $2}' inventory/ci/host_vars/primary.yml)
FIXTURE_SHA=$(sha256sum roles/site/files/fixture/seed.txt | cut -d' ' -f1)
pass=0

log() { printf '%s\n' "$*" | tee -a "$OUT"; }
ok() { pass=$((pass + 1)); log "PASS  $*"; }
fail() { log "FAIL  $*"; diag; exit 1; }
# Diagnostics go to the console only, not to the evidence file.
diag() {
  echo "---- diagnostics" >&2
  for s in blog blogrestore; do
    sudo ls -la "/srv/www/$s" "/srv/www/$s/public" >&2 2>&1 || true
    id "$s" >&2 2>&1 || true
    sudo tail -n 20 "/var/log/nginx/$s.error.log" >&2 2>&1 || true
  done
  id www-data >&2 || true
  sudo ls -la /run/php /etc/php/8.3/fpm/pool.d >&2 2>&1 || true
  sudo journalctl -u php8.3-fpm --no-pager -n 40 >&2 2>&1 || true
}
play() { ansible-playbook -i inventory/ci "$@"; }

# recap <logfile> <host> [expected changed count]
recap() {
  local line changed
  line=$(grep -E "^$2 +: ok=" "$1" | tr -s ' ') || fail "no recap for $2 in $1"
  log "      recap: $line"
  [[ $line == *"failed=0"* && $line == *"unreachable=0"* ]] || fail "$2 run reported failures"
  if [[ -n ${3:-} ]]; then
    changed=$(sed -E 's/.*changed=([0-9]+).*/\1/' <<<"$line")
    [[ $changed == "$3" ]] || fail "$2 expected changed=$3, got changed=$changed"
  fi
}

# health <url> <name> -> writes body to $EVID/<name>.json, echoes HTTP status
health() {
  curl -s -o "$EVID/$2.json" -w '%{http_code}' "$1"
}

log "wordpress-vps-blueprint VM test"
log "where: ${WPB_WHERE:-local disposable machine}"
log "os: $(lsb_release -ds) / kernel $(uname -r)"
log "runner image: ${ImageOS:-n/a} ${ImageVersion:-}"
log "fixture sha256 (from repo): $FIXTURE_SHA"
log "seed value (from inventory): $SEED_VALUE"
log ""

log "== 1. Provision primary site (run 1)"
play playbooks/site.yml --limit primary > "$EVID/primary-run1.log" 2>&1 || { tail -50 "$EVID/primary-run1.log"; fail "primary run 1"; }
recap "$EVID/primary-run1.log" primary
log "      versions: nginx $(nginx -v 2>&1 | sed 's/.*\///') | PHP $(php-fpm8.3 -v | head -1 | cut -d' ' -f2) | $(mariadb --version | sed -E 's/.*(Distrib|from) ([^ ,]+).*/MariaDB \2/')"
ok "primary provisioned"

log "== 2. Provision primary site (run 2, idempotence)"
play playbooks/site.yml --limit primary > "$EVID/primary-run2.log" 2>&1 || { tail -50 "$EVID/primary-run2.log"; fail "primary run 2"; }
recap "$EVID/primary-run2.log" primary 0
ok "second run changed=0"

log "== 3. Primary health over HTTP"
code=$(health "$PRIMARY_URL" primary-health)
[[ $code == 200 ]] || { cat "$EVID/primary-health.json"; fail "primary health HTTP $code"; }
jq -c '{status, site, db: .db.name, record: .db.record.value, sha256: .fixture.sha256, permissions}' "$EVID/primary-health.json" | tee -a "$OUT"
[[ $(jq -r .db.record.value "$EVID/primary-health.json") == "$SEED_VALUE" ]] || fail "seed record mismatch"
[[ $(jq -r .fixture.sha256 "$EVID/primary-health.json") == "$FIXTURE_SHA" ]] || fail "fixture checksum mismatch"
ok "HTTP 200, seeded record and fixture checksum match"

log "== 4. Permission model (primary)"
if sudo -u blog test -w /srv/www/blog/public; then fail "site user can write code dir"; fi
if sudo -u blog test -w /srv/www/blog/public/health.php; then fail "site user can write code file"; fi
ok "site user cannot write code (public/, health.php)"
sudo -u blog touch /srv/www/blog/public/wp-content/uploads/.probe /srv/www/blog/public/wp-content/cache/.probe
sudo rm -f /srv/www/blog/public/wp-content/uploads/.probe /srv/www/blog/public/wp-content/cache/.probe
ok "site user can write uploads/ and cache/"
n=$(sudo find /srv/www -user www-data | wc -l)
[[ $n == 0 ]] || fail "$n paths owned by www-data"
ok "no path under /srv/www is owned by www-data"
log "      non-root-owned paths: $(sudo find /srv/www/blog ! -user root -printf '%P ' | tr -s ' ')"
log "      pool user: $(ps -o user= -C php-fpm8.3 | sort -u | tr '\n' ' ')"
echo '<?php echo "should never run";' | sudo -u blog tee /srv/www/blog/public/wp-content/uploads/probe.php > /dev/null
code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:10601/wp-content/uploads/probe.php)
sudo rm -f /srv/www/blog/public/wp-content/uploads/probe.php
[[ $code == 403 ]] || fail "PHP in uploads returned HTTP $code"
ok "PHP file dropped in uploads is refused (HTTP 403)"

log "== 5. Back up primary (DB dump + uploads tarball + SHA256SUMS)"
play playbooks/backup.yml --limit primary > "$EVID/backup.log" 2>&1 || { tail -50 "$EVID/backup.log"; fail "backup"; }
set_dir=$(find backups/primary -mindepth 1 -maxdepth 1 -type d | sort | tail -1)
[[ -n $set_dir ]] || fail "no fetched backup set"
(cd "$set_dir" && sha256sum -c SHA256SUMS) > /dev/null || fail "fetched set fails checksum"
log "      fetched set: backups/primary/$(basename "$set_dir")"
sed 's/^/      /' "$set_dir/SHA256SUMS" | tee -a "$OUT"
log "      uploads.tar.gz members: $(tar -tzf "$set_dir/uploads.tar.gz" | tr '\n' ' ')"
ok "backup fetched to controller and checksums verify"

log "== 6. Provision isolated restore target (second user, pool, DB, port 10602)"
play playbooks/site.yml --limit restore_target > "$EVID/restore-target-run1.log" 2>&1 || { tail -50 "$EVID/restore-target-run1.log"; fail "restore target run 1"; }
recap "$EVID/restore-target-run1.log" restore_target
play playbooks/site.yml --limit restore_target > "$EVID/restore-target-run2.log" 2>&1 || fail "restore target run 2"
recap "$EVID/restore-target-run2.log" restore_target 0
ok "restore target provisioned, second run changed=0"
code=$(health "$RESTORE_URL" restore-before)
log "      before restore: HTTP $code $(jq -c '{status, db: .db, fixture: .fixture.status}' "$EVID/restore-before.json")"
[[ $code == 503 ]] || fail "empty restore target should report 503, got $code"
ok "empty target reports degraded (HTTP 503) before restore"

log "== 7. Isolation between the two sites"
if sudo -u blogrestore cat /srv/www/blog/public/health.php > /dev/null 2>&1; then fail "restore user can read primary code"; fi
if sudo -u blog ls /srv/www/blogrestore > /dev/null 2>&1; then fail "primary user can list restore target"; fi
ok "site users cannot read each other's trees"
if MYSQL_PWD=$WPB_RESTORE_DB_PASSWORD mariadb -u blogrestore -e 'SELECT 1' blog > /dev/null 2>&1; then fail "restore DB user can open primary DB"; fi
ok "restore DB user is denied on the primary database"

log "== 8. Tampered backup is refused"
tampered=backups/primary/$(basename "$set_dir")-tampered
cp -r "$set_dir" "$tampered"
echo "tampered" >> "$tampered/manifest.txt"
if play playbooks/restore.yml --limit restore_target -e "restore_from_local=$PWD/$tampered" -e restore_confirm=blogrestore > "$EVID/restore-tampered.log" 2>&1; then
  fail "tampered set was restored"
fi
grep -q 'checksum verification failed; nothing restored' "$EVID/restore-tampered.log" || fail "tampered restore failed for an unexpected reason"
log "      wpb-restore: checksum verification failed; nothing restored"
[[ $(health "$RESTORE_URL" restore-after-tamper) == 503 ]] || fail "target changed after refused restore"
ok "tampered set rejected, target unchanged"

log "== 9. Restore the fixture into the isolated target"
play playbooks/restore.yml --limit restore_target -e "restore_from_local=$PWD/$set_dir" -e restore_confirm=blogrestore > "$EVID/restore.log" 2>&1 || { tail -50 "$EVID/restore.log"; fail "restore"; }
msg=$(grep -oE 'restored [a-z0-9]+ backup created [0-9TZ]+ into [a-z0-9]+' "$EVID/restore.log" | head -1 || true)
[[ -n $msg ]] || fail "restore playbook did not report a restore"
log "      $msg"
code=$(health "$RESTORE_URL" restore-after)
jq -c '{status, site, db: .db.name, record: .db.record.value, sha256: .fixture.sha256, permissions}' "$EVID/restore-after.json" | tee -a "$OUT"
[[ $code == 200 ]] || fail "restored target HTTP $code"
[[ $(jq -r .db.name "$EVID/restore-after.json") == blogrestore ]] || fail "restored target reads the wrong DB"
[[ $(jq -r .db.record.value "$EVID/restore-after.json") == "$(jq -r .db.record.value "$EVID/primary-health.json")" ]] || fail "record did not survive"
[[ $(jq -r .fixture.sha256 "$EVID/restore-after.json") == "$FIXTURE_SHA" ]] || fail "checksum did not survive"
ok "seeded record and fixture checksum survived, served from its own DB (blogrestore)"

log "== 10. After restore"
[[ $(health "$PRIMARY_URL" primary-after) == 200 ]] || fail "primary broke during restore"
ok "primary still healthy (HTTP 200)"
play playbooks/site.yml --limit restore_target > "$EVID/restore-target-run3.log" 2>&1 || fail "restore target run 3"
recap "$EVID/restore-target-run3.log" restore_target 0
ok "re-provisioning the restored target reports changed=0 (restore left no config drift)"

log ""
log "RESULT: $pass checks passed"
