#!/usr/bin/env bash
# Evidence files are written by this (non-root) user from root commands' output on purpose.
# shellcheck disable=SC2024
# End-to-end test on a disposable Ubuntu 24.04 machine (in CI: the GitHub-hosted runner VM, connection: local).
# Provisions four isolated sites, proves idempotence, the capacity plan, isolation (files, DB, Redis),
# nginx cache bypass rules, TLS, rate limiting, UFW, fail2ban, sshd and unattended-upgrades,
# then runs a backup and a verified restore drill.
# Needs: sudo, jq, curl, openssl, ansible-playbook. Writes evidence to .tmp/evidence/.
# Never run this on a machine you care about: it installs and reconfigures nginx, PHP-FPM, MariaDB,
# Redis, UFW, fail2ban and sshd.
set -euo pipefail

cd "$(dirname "$0")/.."
export ANSIBLE_CONFIG=$PWD/ansible.cfg ANSIBLE_NOCOLOR=1 ANSIBLE_DEPRECATION_WARNINGS=0

EVID=.tmp/evidence
SECRETS=.tmp/ci-secrets
rm -rf "$EVID" backups "$SECRETS"
mkdir -p "$EVID"
OUT=$EVID/ci-evidence.txt
CHECKS=$EVID/checks.jsonl
: > "$OUT"
: > "$CHECKS"

HTTP=10680
HTTPS=10643
REDIS_PORT=10679
FIXTURE_SHA=$(sha256sum roles/sites/files/fixture/seed.txt | cut -d' ' -f1)
SITES=(blog shop docs blogrestore)
declare -A HOST=([blog]=blog.example.test [shop]=shop.example.test [docs]=docs.example.test [blogrestore]=restore.example.test)
declare -A TLS=([blog]=1 [shop]=1 [docs]=0 [blogrestore]=0)
section=""
pass=0

log() { printf '%s\n' "$*" | tee -a "$OUT"; }
sec() { section=$1; log ""; log "== $1"; }
ok() {
  pass=$((pass + 1))
  log "PASS  $1"
  jq -nc --arg s "$section" --arg n "$1" --arg d "${2:-}" '{section: $s, check: $n, detail: $d, result: "pass"}' >> "$CHECKS"
}
fail() {
  log "FAIL  $*"
  jq -nc --arg s "$section" --arg n "$*" '{section: $s, check: $n, result: "fail"}' >> "$CHECKS"
  diag
  finish fail
  exit 1
}
# Diagnostics go to the console only, not to the evidence file.
diag() {
  echo "---- diagnostics" >&2
  for s in "${SITES[@]}"; do sudo tail -n 15 "/var/log/nginx/$s.error.log" >&2 2>&1 || true; done
  sudo nginx -t >&2 2>&1 || true
  sudo journalctl -u php8.3-fpm -u redis-server -u fail2ban -u mariadb --no-pager -n 60 >&2 2>&1 || true
  sudo tail -n 40 /var/log/fail2ban.log >&2 2>&1 || true
}
play() { ansible-playbook -i inventory/ci "$@"; }
secret() { cat "$SECRETS/$1"; }

# url <site> <path>: the site's canonical URL on loopback (HTTPS for TLS sites).
url() {
  if [[ ${TLS[$1]} == 1 ]]; then echo "https://${HOST[$1]}:$HTTPS$2"; else echo "http://${HOST[$1]}:$HTTP$2"; fi
}
# req <site> <path> [curl args...]: resolves the site name to 127.0.0.1; -k because CI serves the snakeoil cert.
req() {
  local site=$1 path=$2
  shift 2
  curl -sk --max-time 10 --resolve "${HOST[$site]}:$HTTP:127.0.0.1" --resolve "${HOST[$site]}:$HTTPS:127.0.0.1" \
    "$@" "$(url "$site" "$path")"
}
# Reads all input (no early exit) so the writer never gets SIGPIPE under pipefail.
hdr() { tr -d '\r' | awk -v h="$(tr '[:upper:]' '[:lower:]' <<<"$1"):" '!done && tolower($1) == h { $1 = ""; sub(/^ /, ""); print; done = 1 }'; }

# recap <logfile> [expected changed count]
recap() {
  local line changed
  line=$(grep -E "^ci +: ok=" "$1" | tr -s ' ') || fail "no recap in $1"
  log "      recap: $line"
  [[ $line == *"failed=0"* && $line == *"unreachable=0"* ]] || fail "run reported failures"
  if [[ -n ${2:-} ]]; then
    changed=$(sed -E 's/.*changed=([0-9]+).*/\1/' <<<"$line")
    [[ $changed == "$2" ]] || { grep -E '^changed:' "$1" | head -20 >&2; fail "expected changed=$2, got changed=$changed"; }
  fi
}

# slurp <jsonl>: a JSON array of the file's lines, [] when the file is missing or empty.
slurp() { if [[ -s $1 ]]; then jq -s . "$1"; else echo '[]'; fi; }

finish() {
  jq -s --arg result "$1" --arg where "${WPB_WHERE:-local disposable machine}" \
    --arg os "$(lsb_release -ds 2>/dev/null || true)" --arg kernel "$(uname -r)" \
    --arg image "${ImageOS:-n/a} ${ImageVersion:-}" --arg sha "${GITHUB_SHA:-local}" \
    --arg run "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
    --argjson versions "$(if [[ -s $EVID/versions.json ]]; then cat "$EVID/versions.json"; else echo '{}'; fi)" \
    --argjson recaps "$(slurp "$EVID/recaps.jsonl")" \
    --argjson cache "$(slurp "$EVID/cache-matrix.jsonl")" \
    '{result: $result, generated_utc: (now | todate), where: $where, os: $os, kernel: $kernel, runner_image: $image, commit: $sha, run_url: $run,
      versions: $versions, recaps: $recaps, cache_matrix: $cache,
      passed: (map(select(.result == "pass")) | length), checks: .}' "$CHECKS" > "$EVID/results.json"
}

record_recap() { # record_recap <label> <logfile>
  local line
  line=$(grep -E "^ci +: ok=" "$2" | tr -s ' ')
  jq -nc --arg label "$1" --arg line "$line" \
    '{label: $label, ok: ($line | capture("ok=(?<n>[0-9]+)").n | tonumber),
      changed: ($line | capture("changed=(?<n>[0-9]+)").n | tonumber),
      failed: ($line | capture("failed=(?<n>[0-9]+)").n | tonumber), line: $line}' >> "$EVID/recaps.jsonl"
}

log "wordpress-vps-blueprint VM test"
log "where: ${WPB_WHERE:-local disposable machine}"
log "os: $(lsb_release -ds) / kernel $(uname -r)"
log "runner image: ${ImageOS:-n/a} ${ImageVersion:-}"
log "fixture sha256 (from repo): $FIXTURE_SHA"

sec "Provision four sites (run 1)"
play playbooks/site.yml > "$EVID/site-run1.log" 2>&1 || { tail -60 "$EVID/site-run1.log"; fail "site.yml run 1"; }
recap "$EVID/site-run1.log"
record_recap "site.yml run 1 (fresh VM)" "$EVID/site-run1.log"
jq -n --arg nginx "$(nginx -v 2>&1 | sed 's/.*\///')" --arg php "$(php-fpm8.3 -v | head -1 | cut -d' ' -f2)" \
  --arg mariadb "$(mariadb --version | sed -E 's/.*(Distrib|from) ([^ ,-]+).*/\2/')" \
  --arg redis "$(redis-server --version | sed -E 's/.*v=([^ ]+).*/\1/')" \
  --arg fail2ban "$(fail2ban-client --version | head -1 | sed 's/^Fail2Ban v//')" \
  --arg openssh "$(ssh -V 2>&1 | cut -d, -f1)" --arg ansible "$(ansible --version | head -1 | sed -E 's/.*core ([0-9.]+).*/\1/')" \
  --arg phpredis "$(php -r 'echo phpversion("redis");')" \
  '{nginx: $nginx, php: $php, mariadb: $mariadb, redis: $redis, phpredis: $phpredis, fail2ban: $fail2ban, openssh: $openssh, ansible_core: $ansible}' \
  > "$EVID/versions.json"
log "      versions: $(jq -c . "$EVID/versions.json")"
ok "site.yml converges on a fresh VM" "$(jq -r .line "$EVID/recaps.jsonl" | tail -1)"
sudo nginx -t > "$EVID/nginx-t.txt" 2>&1 || fail "nginx -t"
sed 's/^/      /' "$EVID/nginx-t.txt" | tee -a "$OUT"
ok "nginx -t: syntax ok, test successful"

sec "Idempotence (run 2)"
play playbooks/site.yml > "$EVID/site-run2.log" 2>&1 || { tail -60 "$EVID/site-run2.log"; fail "site.yml run 2"; }
recap "$EVID/site-run2.log" 0
record_recap "site.yml run 2 (idempotence)" "$EVID/site-run2.log"
ok "second run reports changed=0"

sec "Capacity plan applied to MariaDB, Redis and every pool"
sudo cp /etc/wp-blueprint/capacity-plan.json "$EVID/capacity-plan.json"
sudo chown "$(id -u)" "$EVID/capacity-plan.json"
jq -e --slurpfile cases tests/capacity/cases.json '. == ($cases[0][] | select(.id == "ci-4gb-four-sites") | .expect)' \
  "$EVID/capacity-plan.json" > /dev/null || fail "host plan differs from tests/capacity/cases.json ci-4gb-four-sites"
ok "plan on the host equals the golden case ci-4gb-four-sites (same as the JS calculator)"
for s in "${SITES[@]}"; do
  want=$(jq -r --arg s "$s" '.php.pools[] | select(.name == $s) | .max_children' "$EVID/capacity-plan.json")
  got=$(sudo awk -F' = ' '$1 == "pm.max_children" {print $2}' "/etc/php/8.3/fpm/pool.d/$s.conf")
  [[ $want == "$got" ]] || fail "$s pool max_children $got, plan says $want"
done
log "      pools: $(jq -c '[.php.pools[] | {(.name): "\(.pm) max_children=\(.max_children)"}] | add' "$EVID/capacity-plan.json")"
ok "every pool file carries the planned pm.max_children"
read -r bp mc < <(sudo mariadb -N -e 'SELECT @@innodb_buffer_pool_size DIV 1048576, @@max_connections')
[[ $bp == "$(jq .mariadb.buffer_pool_mb "$EVID/capacity-plan.json")" && $mc == "$(jq .mariadb.max_connections "$EVID/capacity-plan.json")" ]] \
  || fail "MariaDB runs buffer_pool=${bp}M max_connections=$mc, not the plan"
ok "MariaDB runs with the planned buffer pool and max_connections" "innodb_buffer_pool_size=${bp}M max_connections=$mc"
rmax=$(REDISCLI_AUTH=$(secret redis-admin) redis-cli --user wpb-admin -p "$REDIS_PORT" --no-auth-warning CONFIG GET maxmemory | tail -1)
[[ $rmax == $(($(jq .redis.maxmemory_mb "$EVID/capacity-plan.json") * 1048576)) ]] || fail "Redis maxmemory $rmax"
ok "Redis runs with the planned maxmemory" "maxmemory=$rmax bytes"
req shop /fpm-status?json > "$EVID/fpm-status-shop.json"
jq -e '.pool == "shop" and ."process manager" == "dynamic" and ."max children reached" >= 0' "$EVID/fpm-status-shop.json" > /dev/null \
  || fail "shop FPM status"
ok "shop pool status endpoint answers on loopback (pm dynamic)" "$(jq -c '{pool, "process manager", "start since", "idle processes", "active processes"}' "$EVID/fpm-status-shop.json")"

sec "Health of every seeded site (DB record, upload fixture, Redis ACL, write access)"
for s in blog shop docs; do
  code=$(req "$s" /health.php -o "$EVID/health-$s.json" -w '%{http_code}')
  [[ $code == 200 ]] || { cat "$EVID/health-$s.json"; fail "$s health HTTP $code"; }
  jq -e --arg sha "$FIXTURE_SHA" '.status == "ok" and .fixture.sha256 == $sha and .redis.own_prefix_rw and .redis.foreign_key_denied
    and (.permissions.code_writable | not)' "$EVID/health-$s.json" > /dev/null || fail "$s health body"
  log "      $s: $(jq -c '{status, db: .db.name, record: .db.record.value, redis: .redis.prefix}' "$EVID/health-$s.json")"
done
ok "blog, shop and docs return 200 with their own record, fixture checksum and Redis prefix"

sec "Isolation between sites"
for a in "${SITES[@]}"; do for b in "${SITES[@]}"; do
  [[ $a == "$b" ]] && continue
  if sudo -u "$a" ls "/srv/www/$b/public" > /dev/null 2>&1; then fail "$a can list /srv/www/$b"; fi
done; done
ok "no site user can list another site's tree (12 pairs)"
for a in "${SITES[@]}"; do for b in "${SITES[@]}"; do
  [[ $a == "$b" ]] && continue
  if MYSQL_PWD=$(secret "$a-db") mariadb -u "$a" -e 'SELECT 1' "$b" > /dev/null 2>&1; then fail "DB user $a opened $b"; fi
done; done
ok "no DB user can open another site's database (12 pairs)"
for a in "${SITES[@]}"; do for b in "${SITES[@]}"; do
  [[ $a == "$b" ]] && continue
  r=$(REDISCLI_AUTH=$(secret "$a-redis") redis-cli --user "$a" -p "$REDIS_PORT" --no-auth-warning GET "$b:probe" 2>&1)
  [[ $r == *NOPERM* ]] || fail "Redis user $a read $b:probe ($r)"
done; done
ok "no Redis user can read another site's prefix (12 pairs, NOPERM)"
r=$(REDISCLI_AUTH=$(secret shop-redis) redis-cli --user shop -p "$REDIS_PORT" --no-auth-warning FLUSHALL 2>&1)
[[ $r == *NOPERM* ]] || fail "shop could FLUSHALL ($r)"
r2=$(REDISCLI_AUTH=$(secret shop-redis) redis-cli --user shop -p "$REDIS_PORT" --no-auth-warning KEYS '*' 2>&1)
[[ $r2 == *NOPERM* ]] || fail "shop could KEYS ($r2)"
r3=$(redis-cli -p "$REDIS_PORT" PING 2>&1)
[[ $r3 == *NOAUTH* || $r3 == *WRONGPASS* || $r3 == *NOPERM* ]] || fail "default Redis user answered ($r3)"
ok "site users cannot FLUSHALL or KEYS; the default Redis user is off" "$r | $r3"
# ondemand pools have no idle workers, so check every worker that exists: its user must be its pool's name.
workers=$(ps -o user:32=,args= -C php-fpm8.3 | awk '$2 == "php-fpm:" && $3 == "pool" {print $1 "=" $4}' | sort | uniq -c | tr -s ' ' | tr '\n' ',')
mism=$(ps -o user:32=,args= -C php-fpm8.3 | awk '$2 == "php-fpm:" && $3 == "pool" && $1 != $4' | wc -l)
[[ -n $workers && $mism == 0 ]] || fail "pool workers: $workers"
grep -q "shop=shop" <<<"$workers" || fail "no shop worker (pm dynamic should keep spares): $workers"
ok "every PHP-FPM worker runs as its own pool's user" "$workers"
n=$(sudo find /srv/www -user www-data | wc -l)
[[ $n == 0 ]] || fail "$n paths owned by www-data"
ok "nothing under /srv/www is owned by www-data"

sec "Permission model (blog)"
if sudo -u blog test -w /srv/www/blog/public; then fail "site user can write code dir"; fi
if sudo -u blog test -w /srv/www/blog/public/health.php; then fail "site user can write code file"; fi
ok "site user cannot write code (public/, health.php)"
sudo -u blog touch /srv/www/blog/public/wp-content/uploads/.probe /srv/www/blog/public/wp-content/cache/.probe
sudo rm -f /srv/www/blog/public/wp-content/uploads/.probe /srv/www/blog/public/wp-content/cache/.probe
ok "site user can write uploads/ and cache/"
echo '<?php echo "should never run";' | sudo -u blog tee /srv/www/blog/public/wp-content/uploads/probe.php > /dev/null
code=$(req blog /wp-content/uploads/probe.php -o /dev/null -w '%{http_code}')
sudo rm -f /srv/www/blog/public/wp-content/uploads/probe.php
[[ $code == 403 ]] || fail "PHP in uploads returned HTTP $code"
ok "PHP file dropped in uploads is refused (HTTP 403)"
code=$(req blog /wp-config.php -o /dev/null -w '%{http_code}')
[[ $code == 403 ]] || fail "wp-config.php returned HTTP $code"
ok "wp-config.php is refused (HTTP 403)"

sec "nginx: catch-all server, TLS and ACME webroot"
set +e
curl -s --max-time 5 -o /dev/null -H 'Host: unknown.example.test' "http://127.0.0.1:$HTTP/"; rc=$?
set -e
[[ $rc == 52 ]] || fail "unknown Host got a response (curl exit $rc, want 52 empty reply)"
ok "unknown Host header gets no response (444, curl exit 52)"
if echo | openssl s_client -connect "127.0.0.1:$HTTPS" -servername unknown.example.test > /dev/null 2>&1; then
  fail "TLS handshake for an unknown SNI name succeeded"
fi
ok "TLS handshake for an unknown SNI name is rejected (ssl_reject_handshake)"
loc=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "blog.example.test:$HTTP:127.0.0.1" "http://blog.example.test:$HTTP/a?b=1")
[[ $loc == "301 https://blog.example.test:$HTTPS/a?b=1" ]] || fail "HTTP->HTTPS redirect: $loc"
ok "HTTP redirects to HTTPS for TLS sites" "$loc"
echo "wpb-acme-probe" | sudo tee /var/www/acme/.well-known/acme-challenge/wpb-probe > /dev/null
body=$(curl -s --resolve "shop.example.test:$HTTP:127.0.0.1" "http://shop.example.test:$HTTP/.well-known/acme-challenge/wpb-probe")
sudo rm -f /var/www/acme/.well-known/acme-challenge/wpb-probe
[[ $body == wpb-acme-probe ]] || fail "ACME webroot not served on port 80 ($body)"
ok "ACME challenge path is served over plain HTTP from the shared webroot"
if curl -sk --max-time 5 --tls-max 1.1 --resolve "blog.example.test:$HTTPS:127.0.0.1" -o /dev/null "https://blog.example.test:$HTTPS/"; then
  fail "TLS 1.1 accepted"
fi
tls_out=$(echo | openssl s_client -brief -connect "127.0.0.1:$HTTPS" -servername blog.example.test 2>&1 || true)
proto=$(awk -F': ' '/^Protocol version/ {print $2}' <<<"$tls_out")
[[ $proto == TLSv1.3 || $proto == TLSv1.2 ]] || fail "TLS protocol $proto"
ok "TLS 1.1 is refused; TLS 1.2+ negotiates" "negotiated $proto"
sudo grep -q -- '--staging' /etc/wp-blueprint/certbot/blog.sh || fail "certbot command not staged"
[[ ! -e /etc/letsencrypt/live/blog.example.test ]] || fail "certbot ran in CI"
sudo sed -n '/^exec/,$p' /etc/wp-blueprint/certbot/blog.sh > "$EVID/certbot-blog.txt"
ok "certbot command written with --staging and not run (wpb_tls_issue=false)"
if grep -qi '^strict-transport-security' <<<"$(req shop / -D - -o /dev/null)"; then fail "HSTS sent with a snakeoil cert"; fi
ok "no HSTS header while the certificate is not a production one"

sec "fastcgi cache: WooCommerce-safe bypass rules"
: > "$EVID/cache-matrix.jsonl"
# probe <site> <label> <expected status> <expected skip substring> [curl args...]
probe() {
  local site=$1 label=$2 want=$3 skip=$4 hdrs st sk
  shift 4
  hdrs=$(req "$site" "$@" -D - -o /dev/null)
  st=$(hdr X-WPB-Cache <<<"$hdrs")
  sk=$(hdr X-WPB-Cache-Skip <<<"$hdrs")
  jq -nc --arg site "$site" --arg req "$label" --arg st "$st" --arg sk "$sk" '{site: $site, request: $req, cache: $st, skip: $sk}' \
    >> "$EVID/cache-matrix.jsonl"
  printf '      %-5s %-52s %-7s %s\n' "$site" "$label" "$st" "$sk" | tee -a "$OUT"
  [[ $st == "$want" ]] || fail "$site $label: X-WPB-Cache $st, want $want"
  [[ -z $skip || $sk == *"$skip"* ]] || fail "$site $label: skip '$sk', want '$skip'"
}
for site in shop docs; do
  probe "$site" "GET /sample-page/ (first)" MISS "" /sample-page/
  probe "$site" "GET /sample-page/ (second)" HIT "" /sample-page/
done
a=$(req docs /sample-page/); b=$(req docs /sample-page/)
[[ $a == "$b" ]] || fail "HIT returned a different body"
ok "anonymous GET is stored, then served from cache with the same body"
probe shop "GET /cart/" BYPASS "woo-page;" /cart/
probe shop "GET /checkout/" BYPASS "woo-page;" /checkout/
probe shop "GET /my-account/orders/" BYPASS "woo-page;" /my-account/orders/
probe shop "GET /?add-to-cart=12" BYPASS "query;" "/?add-to-cart=12"
probe shop "GET /?wc-ajax=get_refreshed_fragments" BYPASS "query;" "/?wc-ajax=get_refreshed_fragments"
probe shop "GET /wp-json/wc/store/v1/cart" BYPASS "rest;" /wp-json/wc/store/v1/cart
probe shop "GET /wc-api/v3/" BYPASS "woo-api;" /wc-api/v3/
# POST never consults the cache (fastcgi_cache_methods is GET HEAD), so the status is empty; the map still names why.
probe shop "POST /sample-page/" "" "method;" /sample-page/ -X POST -d x=1
probe shop "GET /sample-page/ cookie woocommerce_items_in_cart=1" BYPASS "cookie:woo-cart;" /sample-page/ -b woocommerce_items_in_cart=1
probe shop "GET /sample-page/ cookie wp_woocommerce_session_<hash>" BYPASS "cookie:woo-session;" /sample-page/ -b wp_woocommerce_session_0a1b=1
probe shop "GET /sample-page/ cookie wordpress_logged_in_<hash>" BYPASS "cookie:logged-in;" /sample-page/ -b wordpress_logged_in_0a1b=x
probe shop "GET /sample-page/ cookie wp-postpass_<hash>" BYPASS "cookie:postpass;" /sample-page/ -b wp-postpass_0a1b=x
probe docs "GET /wp-admin/" BYPASS "admin;" /wp-admin/
probe docs "GET /feed/" BYPASS "feed;" /feed/
probe docs "GET /wp-sitemap.xml" BYPASS "sitemap;" /wp-sitemap.xml
probe docs "GET /sample-page/?utm_source=news" BYPASS "query;" "/sample-page/?utm_source=news"
probe docs "GET /sample-page/ cookie unrelated=1" HIT "" /sample-page/ -b unrelated=1
c1=$(req shop /cart/); c2=$(req shop /cart/)
[[ $c1 != "$c2" ]] || fail "/cart/ served the same body twice"
ok "cart, checkout, account, add-to-cart, wc-ajax, Store API and WooCommerce cookies always reach PHP"
st=$(req blogrestore / -D - -o /dev/null | hdr X-WPB-Cache)
[[ -z $st ]] || fail "cache: false site sent X-WPB-Cache $st"
ok "a site with cache: false has no cache headers"

sec "wp-login.php rate limit"
codes=$(for _ in $(seq 1 12); do req docs /wp-login.php -o /dev/null -w '%{http_code}\n' -X POST -d log=x; done | sort | uniq -c | tr -s ' ' | tr '\n' ',')
n429=$(grep -oE '[0-9]+ 429' <<<"$codes" | cut -d' ' -f1 || true)
[[ ${n429:-0} -ge 5 ]] || fail "rate limit: $codes"
ok "12 rapid POSTs to wp-login.php: the burst passes, the rest get 429" "$codes"

sec "fail2ban"
sudo fail2ban-client status > "$EVID/fail2ban-status.txt"
for j in sshd wpb-wordpress-login wpb-xmlrpc; do
  grep -q "$j" "$EVID/fail2ban-status.txt" || fail "jail $j missing: $(cat "$EVID/fail2ban-status.txt")"
done
ok "jails running: sshd, wpb-wordpress-login, wpb-xmlrpc" "$(grep 'Jail list' "$EVID/fail2ban-status.txt" | tr -s '\t ' ' ')"
for f in wpb-wordpress-login:5 wpb-xmlrpc:3; do
  name=${f%%:*}
  want=${f##*:}
  fail2ban-regex tests/fixtures/fail2ban/access.log "/etc/fail2ban/filter.d/$name.conf" > "$EVID/fail2ban-regex-$name.txt" 2>&1 || true
  got=$(grep -E '^Lines:' "$EVID/fail2ban-regex-$name.txt" | sed -E 's/.* ([0-9]+) matched.*/\1/')
  [[ $got == "$want" ]] || { cat "$EVID/fail2ban-regex-$name.txt"; fail "$name matched $got fixture lines, want $want"; }
done
ok "filters match the fixture exactly (wp-login 5/13 lines, xmlrpc 3/13; a 302 login, a GET and a search URL do not match)"
# Live ban: synthetic lines from a documentation address are appended to a real access log.
now=$(date '+%d/%b/%Y:%H:%M:%S %z')
for _ in $(seq 1 7); do
  echo "203.0.113.50 - - [$now] \"POST /wp-login.php HTTP/1.1\" 200 4123 \"-\" \"wpb-test\" rt=0.100 urt=0.100 cache=- host=docs.example.test" \
    | sudo tee -a /var/log/nginx/docs.access.log > /dev/null
done
banned=""
for _ in $(seq 1 30); do
  banned=$(sudo fail2ban-client get wpb-wordpress-login banned 2>/dev/null || true)
  [[ $banned == *203.0.113.50* ]] && break
  sleep 1
done
[[ $banned == *203.0.113.50* ]] || fail "203.0.113.50 not banned: $banned"
log "      banned: $(tr -s ' \n' ' ' <<<"$banned")"
# Not asserted: in CI the ufw ban action has not produced a visible rule within 20 s (open item in docs/release-notes.md).
for _ in $(seq 1 20); do
  sudo ufw status > "$EVID/ufw-status-during-ban.txt"
  grep -q 'DENY.*203.0.113.50' "$EVID/ufw-status-during-ban.txt" && break
  sleep 1
done
if grep -q 'DENY.*203.0.113.50' "$EVID/ufw-status-during-ban.txt"; then log "      ufw: DENY rule for 203.0.113.50 present"; else log "      ufw: no DENY rule seen for 203.0.113.50 within 20 s (not asserted)"; fi
sudo fail2ban-client set wpb-wordpress-login unbanip 203.0.113.50 > /dev/null
ok "7 failed logins from 203.0.113.50 (synthetic log lines) are banned by the wp-login jail, then unbanned"

sec "Firewall, SSH, unattended-upgrades"
sudo ufw status verbose > "$EVID/ufw-status.txt"
grep -q '^Status: active' "$EVID/ufw-status.txt" || fail "ufw inactive"
grep -q 'Default: deny (incoming), allow (outgoing)' "$EVID/ufw-status.txt" || fail "ufw defaults"
grep -qE '^22/tcp +LIMIT IN' "$EVID/ufw-status.txt" || fail "ufw ssh limit"
for port in "$HTTP" "$HTTPS"; do grep -qE "^$port/tcp +ALLOW IN" "$EVID/ufw-status.txt" || fail "ufw port $port"; done
ok "UFW active: deny incoming, SSH rate-limited, web ports open"
sudo sshd -T > "$EVID/sshd-T.txt" 2>&1 || fail "sshd -T"
for kv in "passwordauthentication no" "kbdinteractiveauthentication no" "permitrootlogin no" "maxauthtries 3" "x11forwarding no" "allowagentforwarding no"; do
  grep -qx "$kv" "$EVID/sshd-T.txt" || fail "sshd effective config lacks '$kv'"
done
grep -xE 'passwordauthentication .*|permitrootlogin .*|maxauthtries .*|x11forwarding .*' "$EVID/sshd-T.txt" > "$EVID/sshd-T-excerpt.txt"
ok "sshd effective config (sshd -T): no passwords, no root login, MaxAuthTries 3"
apt-config dump | grep -E 'APT::Periodic::Unattended-Upgrade "1"' > /dev/null || fail "unattended upgrades not enabled"
sudo timeout 300 unattended-upgrade --dry-run > "$EVID/unattended-upgrade-dry-run.txt" 2>&1 || fail "unattended-upgrade --dry-run"
ok "unattended-upgrades enabled (security origins) and its dry run exits 0"

sec "Backup every site, retention"
play playbooks/backup.yml > "$EVID/backup.log" 2>&1 || { tail -50 "$EVID/backup.log"; fail "backup"; }
for s in "${SITES[@]}"; do
  d=$(find "backups/ci/$s" -mindepth 1 -maxdepth 1 -type d | sort | tail -1)
  [[ -n $d ]] || fail "no fetched set for $s"
  (cd "$d" && sha256sum -c --quiet SHA256SUMS) || fail "$s set fails checksum"
done
set_dir=$(find backups/ci/blog -mindepth 1 -maxdepth 1 -type d | sort | tail -1)
sed 's/^/      /' "$set_dir/SHA256SUMS" | tee -a "$OUT"
ok "backup.yml backs up all four sites; every fetched set verifies (sha256sum -c)"
for _ in 1 2 3; do sleep 1.1; sudo /usr/local/sbin/wpb-backup docs 2 > /dev/null 2>&1; done
n=$(sudo find /var/backups/wp-blueprint/docs -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9]{8}T[0-9]{6}Z' | wc -l)
[[ $n == 2 ]] || fail "retention kept $n sets, want 2"
ok "retention: wpb-backup docs 2 keeps exactly the newest 2 sets"
# A failing dump must not leave a stamp directory that retention later counts as a set.
failbin=$(mktemp -d)
printf '#!/bin/sh\nexit 1\n' > "$failbin/mysqldump"
chmod 0755 "$failbin/mysqldump"
sudo tee /etc/wp-blueprint/failtest.env > /dev/null <<'EOF'
WPB_SITE=failtest
WPB_SITE_USER=nobody
WPB_SITE_GROUP=nogroup
WPB_SITE_ROOT=/tmp/wpb-failroot
WPB_DB_NAME=failtest
WPB_BACKUP_ROOT=/tmp/wpb-failroot/backups
EOF
if sudo env PATH="$failbin:$PATH" /usr/local/sbin/wpb-backup failtest > /dev/null 2>&1; then
  fail "wpb-backup succeeded while mysqldump failed"
fi
n=$(sudo find /tmp/wpb-failroot/backups/failtest -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
sudo rm -rf /tmp/wpb-failroot /etc/wp-blueprint/failtest.env
rm -rf "$failbin"
[[ $n == 0 ]] || fail "failed backup left $n partial set(s)"
ok "a failed backup removes its partial set before retention can count it"

sec "Restore drill: blog -> blogrestore"
code=$(req blogrestore /health.php -o "$EVID/restore-before.json" -w '%{http_code}')
[[ $code == 503 ]] || fail "empty restore target should report 503, got $code"
log "      before: HTTP $code $(jq -c '{status, db: .db, fixture: .fixture.status}' "$EVID/restore-before.json")"
ok "empty target reports degraded (HTTP 503) before restore"
tampered=backups/ci/blog/$(basename "$set_dir")-tampered
cp -R "$set_dir" "$tampered"
echo "tampered" >> "$tampered/manifest.txt"
if play playbooks/restore.yml -e restore_site=blogrestore -e "restore_from_local=$PWD/$tampered" -e restore_confirm=blogrestore \
  > "$EVID/restore-tampered.log" 2>&1; then
  fail "tampered set was restored"
fi
grep -q 'checksum verification failed; nothing restored' "$EVID/restore-tampered.log" || fail "tampered restore failed for an unexpected reason"
[[ $(req blogrestore /health.php -o /dev/null -w '%{http_code}') == 503 ]] || fail "target changed after refused restore"
ok "tampered set refused (checksum verification failed; nothing restored), target unchanged"
# Hostile archives with valid checksums: the archive checks, not the checksums, must stop them.
# evil <name> <expected refusal> <member spec>; spec "f:path" = file, "l:path>target" = symlink.
evil() {
  local name=$1 want=$2 d=backups/ci/blog/evil-$1 archive
  shift 2
  rm -rf "$d" && mkdir -p "$d"
  cp "$set_dir/db.sql.gz" "$set_dir/manifest.txt" "$d/"
  archive=$PWD/$d/uploads.tar.gz
  if [[ $# -eq 0 ]]; then
    local stage
    stage=$(mktemp -d)
    if ! tar -czf "$archive" -C "$stage" --files-from /dev/null 2>/dev/null; then
      python3 - "$archive" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], "w:gz"):
    pass
PY
    fi
    rmdir "$stage"
  else
    python3 - "$archive" "$@" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    for spec in sys.argv[2:]:
        kind, rest = spec.split(":", 1)
        if kind == "f":
            info = tarfile.TarInfo(rest); info.size = 2
            t.addfile(info, io.BytesIO(b"x\n"))
        else:
            name, target = rest.split(">")
            info = tarfile.TarInfo(name); info.type = tarfile.SYMTYPE; info.linkname = target
            t.addfile(info)
PY
  fi
  (cd "$d" && sha256sum db.sql.gz uploads.tar.gz manifest.txt > SHA256SUMS)
  if play playbooks/restore.yml -e restore_site=blogrestore -e "restore_from_local=$PWD/$d" -e restore_confirm=blogrestore \
    > "$EVID/restore-evil-$name.log" 2>&1; then fail "hostile archive ($name) was restored"; fi
  grep -q "$want" "$EVID/restore-evil-$name.log" || fail "hostile archive ($name) refused for the wrong reason"
  log "      $name: refused ($want)"
}
evil outside "members outside uploads/" f:uploads/a.txt f:etc/cron.d/x
evil dotdot ".. path components" f:uploads/a.txt f:uploads/../../../../etc/cron.d/x
evil symlink "links or special files" f:uploads/a.txt "l:uploads/passwd>/etc/passwd"
evil empty "archive is empty"
[[ $(req blogrestore /health.php -o /dev/null -w '%{http_code}') == 503 ]] || fail "target changed after a refused hostile archive"
ok "hostile archives with valid checksums are refused: file outside uploads/, ../ path, symlink, empty archive"
if play playbooks/restore.yml -e restore_site=blogrestore -e "restore_from_local=$PWD/$set_dir" -e restore_confirm=blog \
  > "$EVID/restore-wrong-confirm.log" 2>&1; then
  fail "restore ran with a mismatched confirmation"
fi
ok "restore refuses to run when restore_confirm does not name the target"
play playbooks/restore.yml -e restore_site=blogrestore -e "restore_from_local=$PWD/$set_dir" -e restore_confirm=blogrestore \
  > "$EVID/restore.log" 2>&1 || { tail -50 "$EVID/restore.log"; fail "restore"; }
msg=$(grep -oE 'restored [a-z0-9]+ backup created [0-9TZ]+ into [a-z0-9]+' "$EVID/restore.log" | head -1 || true)
[[ -n $msg ]] || fail "restore playbook did not report a restore"
log "      $msg"
code=$(req blogrestore /health.php -o "$EVID/restore-after.json" -w '%{http_code}')
[[ $code == 200 ]] || { cat "$EVID/restore-after.json"; fail "restored target HTTP $code"; }
jq -e --arg sha "$FIXTURE_SHA" --slurpfile p "$EVID/health-blog.json" \
  '.db.name == "blogrestore" and .db.record.value == $p[0].db.record.value and .fixture.sha256 == $sha and .redis.prefix == "blogrestore:"' \
  "$EVID/restore-after.json" > /dev/null || fail "restored content mismatch"
log "      after:  HTTP $code $(jq -c '{status, db: .db.name, record: .db.record.value, redis: .redis.prefix}' "$EVID/restore-after.json")"
ok "blog's record and fixture are served by blogrestore from its own DB, user and Redis prefix"
[[ $(req blog /health.php -o /dev/null -w '%{http_code}') == 200 ]] || fail "blog broke during restore"
ok "the source site is still healthy"
play playbooks/site.yml > "$EVID/site-run3.log" 2>&1 || fail "site.yml run 3"
recap "$EVID/site-run3.log" 0
record_recap "site.yml run 3 (after the restore drill)" "$EVID/site-run3.log"
ok "re-provisioning after the drill reports changed=0 (no config drift)"

log ""
log "RESULT: $pass checks passed"
finish pass
