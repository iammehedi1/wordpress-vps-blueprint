# Changelog

All notable changes to this project. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [SemVer](https://semver.org/).

## [0.2.1] - 2026-12-17

### Fixed
- `wpb_normalize_sites` regex checks accepted a trailing newline, and DNS validation accepted labels ending in `-`. Patterns now require a full match and a valid final label.
- `wpb_capacity_plan` and the JS calculator now reject malformed site entries, non-mapping knobs and non-integer knobs instead of crashing or producing `NaN` (for example `weight: 0` raised `ZeroDivisionError` in Python).
- Site input validation now rejects reserved Linux/DB/Redis names, shared or overlapping Redis prefixes (including wildcards and injected newlines), duplicate `user`/`db_name` values, non-boolean `cache`/`tls`/`seed` values, out-of-range timeout fields, and `user` names with invalid start/end characters.
- `tools/build_site.py` now escapes artifact-derived table values before writing HTML, escapes `<` inside the embedded plan JSON, refuses to build if a generated page or `meta.json` leaks a runner/home path or private address, rejects skipped/empty/malformed testinfra JUnit results and failed Molecule recaps, and reports malformed artifacts cleanly.
- `wpb-restore` refuses an empty `uploads.tar.gz` with a clear message before changing anything.
- `wpb-backup` removes its partial backup directory when a dump, tar or checksum step fails, so retention does not count incomplete sets (VM test covers a failing `mysqldump`).

### Changed
- CI static runs the whole `tests/` directory with pytest, including the new site-builder tests (1,097 Python tests).

## [0.2.0] - 2026-12-16

### Added
- Multi-site inventory: `wp_sites` is a list; every site gets its own Linux user, PHP-FPM pool, MariaDB user, Redis ACL user, nginx server block and fastcgi cache zone. `wpb_normalize_sites` validates names, DNS names, secrets and duplicates before anything is changed.
- Capacity plan (`plan` role): host RAM is split into OS reserve, InnoDB buffer pool, MariaDB, Redis, OPcache and a PHP-FPM budget shared by weight. It sets `pm.max_children` (plus dynamic spares), `innodb_buffer_pool_size`, `max_connections` and Redis `maxmemory`, and fails instead of overcommitting. Integer-only arithmetic, ported to JavaScript for the Pages calculator; both are checked against the same golden cases, and the Python filter has property tests over 3,000 random hosts.
- Hardening roles: `firewall` (UFW, SSH rate limit), `fail2ban` (sshd, wp-login.php, xmlrpc.php jails banning through UFW), `ssh_hardening` (drop-in with a lockout check), `unattended_upgrades` (security origins only).
- nginx: fastcgi cache with WooCommerce-safe bypass maps and an `X-WPB-Cache-Skip` reason header, `limit_req` on wp-login.php, catch-all server (444 and `ssl_reject_handshake`), custom log format with timings and cache status.
- Redis role: one instance, `default` user off, one ACL user per site restricted to its key prefix, passwords stored as SHA-256 hashes.
- TLS: 443 server blocks with the Mozilla intermediate profile, shared ACME webroot, certbot command per site (staging CA by default). `wpb_tls_issue: false` skips issuance and uses the snakeoil certificate (CI).
- OPcache sized from the plan with `opcache.validate_permission=1` between pools; per-pool slowlog, status and ping endpoints.
- `wpb-backup <site> [keep]` retention; backup and restore playbooks work per site; restore can target a different site.
- `playbooks/render.yml` renders the generated host and per-site configs on the controller; `docs/rendered/` holds the reviewed output and CI fails if it drifts.
- Molecule scenario (docker driver, clean Ubuntu 24.04 container, three sites): converge, idempotence, 22 testinfra tests.
- VM test rewritten for four sites: capacity plan on the live services, 12-pair isolation matrices (files, DB, Redis), cache matrix, rate limit, fail2ban live ban through UFW, sshd -T, TLS, hostile backup archives, restore drill. Structured evidence (`results.json`).
- Pages walkthrough built from a successful CI run's artifacts (`tools/build_site.py`), with an interactive capacity calculator.

### Fixed
- `wpb-restore` could accept an archive with members outside `uploads/` or with links: `grep -q` at the end of a pipe under `pipefail` can SIGPIPE the writer and turn a match into a pass. Now checked without that pipe, and covered by hostile-archive tests.

### Changed
- Site variables moved from flat `wp_site_*` to `wp_sites` items. The `site` role is now `sites`. Restore takes `-e restore_site=`.

## [0.1.0] - 2026-12-09

### Added
- First release: one isolated site (nginx, PHP-FPM pool as its own user, MariaDB), scoped backup and a verified restore on the CI runner VM.
