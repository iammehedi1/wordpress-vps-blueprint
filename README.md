# wordpress-vps-blueprint

Ansible roles that turn one Ubuntu 24.04 VPS into a host for several isolated WordPress sites, with PHP-FPM pools sized from RAM, UFW, fail2ban, a WooCommerce-safe page cache and a verified restore drill.

[![CI](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/workflows/ci.yml/badge.svg)](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/iammehedi1/wordpress-vps-blueprint)](https://github.com/iammehedi1/wordpress-vps-blueprint/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Walkthrough, built from the latest green CI run: https://iammehedi1.github.io/wordpress-vps-blueprint/

![Walkthrough: run record and capacity calculator](docs/screenshot.png)

## Why it exists

Shared WordPress hosts usually fail in the same few ways: every site runs PHP as `www-data`, so one compromised plugin can rewrite every other site; `pm.max_children` is a guess, so the box swaps at peak; the page cache serves one customer's cart to the next; and backups were never restored. This repo is a working answer to each of those, with CI that attacks the result instead of only applying it.

## Quick start

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
ansible-galaxy collection install -r collections/requirements.yml
cp inventory/example/group_vars/wordpress/vault.yml.example inventory/example/group_vars/wordpress/vault.yml
# set 16+ letter/digit secrets (openssl rand -hex 24), then:
ansible-vault encrypt inventory/example/group_vars/wordpress/vault.yml
ansible-playbook playbooks/render.yml --ask-vault-pass -e wpb_memory_mb=4096   # review rendered configs, no SSH
ansible-playbook playbooks/site.yml --ask-vault-pass                            # apply; run twice, expect changed=0
```

Back up and restore one site into another:

```sh
ansible-playbook playbooks/backup.yml -e backup_sites=blog
ansible-playbook playbooks/restore.yml -e restore_site=blogrestore \
  -e restore_from_local=backups/web1/blog/<stamp> -e restore_confirm=blogrestore
```

## Example output

From the VM test (`tests/vm-test.sh`), CI run linked on the walkthrough:

```text
== Capacity plan applied to MariaDB, Redis and every pool
PASS  plan on the host equals the golden case ci-4gb-four-sites (same as the JS calculator)
      pools: {"blog":"ondemand max_children=4","shop":"dynamic max_children=7","docs":"ondemand max_children=4","blogrestore":"ondemand max_children=4"}
PASS  every pool file carries the planned pm.max_children
PASS  MariaDB runs with the planned buffer pool and max_connections
PASS  Redis runs with the planned maxmemory
== Isolation between sites
PASS  no site user can list another site's tree (12 pairs)
PASS  no DB user can open another site's database (12 pairs)
PASS  no Redis user can read another site's prefix (12 pairs, NOPERM)
PASS  site users cannot FLUSHALL or KEYS; the default Redis user is off
== fastcgi cache: WooCommerce-safe bypass rules
      shop  GET /sample-page/ (first)                            MISS    
      shop  GET /sample-page/ (second)                           HIT     
      docs  GET /sample-page/ (first)                            MISS    
      docs  GET /sample-page/ (second)                           HIT     
PASS  anonymous GET is stored, then served from cache with the same body
      shop  GET /cart/                                           BYPASS  woo-page;
```

Rendered configs for the CI and example inventories are committed in [`docs/rendered/`](docs/rendered/); CI fails if a rendered template change is not reflected there.

## How it works

```mermaid
flowchart LR
  inv["wp_sites list + vault"] --> norm["wpb_normalize_sites<br/>validate, fill defaults"]
  norm --> plan["wpb_capacity_plan<br/>RAM -> OS, InnoDB, Redis, OPcache, PHP budget"]
  plan --> roles
  subgraph roles["roles (one play)"]
    direction TB
    fw["firewall / ssh_hardening / unattended_upgrades"] --> svc["mariadb / redis / php_fpm / nginx / tls"]
    svc --> sites["sites: per-site user, pool, DB user, Redis ACL user, server block, cache zone"]
    sites --> f2b["fail2ban jails on every access log"]
  end
  roles --> ci1["CI: runner VM test (4 sites, attacks, restore drill)"]
  roles --> ci2["CI: Molecule (container, idempotence, testinfra)"]
  ci1 --> pages["Pages built from that run's evidence"]
  ci2 --> pages
```

Decisions that are not obvious:

- **Root owns code, the site user owns only `uploads/`, `cache/`, `tmp/`.** A compromised PHP process cannot rewrite plugins. Updates go through a deploy, not the dashboard.
- **Pools are sized by integer arithmetic, then checked.** `max_children = clamp(floor(php_budget x weight / total_weight / worker_mb), min, cap)`; the play fails rather than overcommits. MariaDB `max_connections` = total workers + 20. The same code runs in the browser calculator; both are tested against the shared golden cases, and the Python filter also has property tests over 3,000 random hosts.
- **Cache bypass maps read `$request_uri`, not `$uri`.** After `try_files` the PHP location sees `$uri = /index.php`, so a `$uri` map would cache `/cart/`. Each map returns a reason, exposed as `X-WPB-Cache-Skip`.
- **One Redis, one ACL user per site** (`~prefix:*`, `-@dangerous`, default user off). `SCAN` stays allowed for the object-cache plugin's selective flush, so key names (not values) are visible across sites.
- **sshd drop-in is `10-wpb.conf`.** sshd keeps the first value; that beats cloud-init's `50-cloud-init.conf`. A lockout check refuses to disable passwords without an `authorized_keys`.
- **`opcache.validate_permission=1`**, because one FPM master shares one OPcache across pools.
- **Restore verifies, snapshots, then changes.** Checksums, then archive shape (no links, no `..`, nothing outside `uploads/`), then a `pre-restore` snapshot, then import.

## What it configures and checks

| Area | What | How CI checks it |
|---|---|---|
| Isolation | user, pool, DB user, Redis user per site | 12 site pairs each: file listing, DB login, Redis read, all denied |
| Capacity | pools, InnoDB, max_connections, Redis maxmemory | live values equal the golden plan |
| Cache | fastcgi cache, Woo/logged-in bypass | 21-request header matrix, HIT body equality |
| Brute force | `limit_req`, fail2ban wp-login/xmlrpc/sshd | 429 after the burst; `fail2ban-regex` exact counts; live ban |
| Firewall, SSH | UFW deny-in + SSH limit; sshd drop-in | `ufw status verbose`, `sshd -T` |
| TLS | 443 blocks, catch-all 444, ACME webroot | unknown SNI rejected, TLS 1.1 refused, HSTS only with a real cert |
| Updates | security-only unattended-upgrades | `unattended-upgrade --dry-run` |
| Recovery | backup, retention, restore | tampered and hostile archives refused; restore into another site |

## Compatibility and test matrix

| Where | What ran | Versions |
|---|---|---|
| Local (macOS controller) | yamllint, ansible-lint (production), actionlint, syntax-check, shellcheck, `php -l`, pytest (1097 tests), node parity tests, rendered-config diff | ansible-core 2.22.1 |
| CI `static` | same as local | Python 3.12, Node 24 |
| CI `molecule` | converge, idempotence, 22 testinfra tests in a clean Ubuntu 24.04 container (3 sites, UFW off) | docker driver |
| CI `vm-test` | full test on the GitHub-hosted Ubuntu 24.04 runner VM, `connection: local` | nginx 1.24, PHP 8.3, MariaDB 10.11, Redis 7.0, fail2ban 1.0.2 |

Not tested over SSH against a fresh cloud VPS.

## Alternatives

- **[geerlingguy](https://github.com/geerlingguy) roles** (nginx, php, mysql): broader, reusable building blocks; this repo is an opinionated whole-host layout with per-site isolation and tests that attack it.
- **WordOps / EasyEngine**: CLIs that manage many sites interactively and install WordPress itself. Better if you want a site manager; this is declarative Ansible you can review and diff.
- **Managed hosts / control panels**: less work. Use them unless you need to own the box.

## Limits and safety

- Changes the target host: installs and reconfigures nginx, PHP-FPM, MariaDB, Redis, UFW, fail2ban, sshd. Run `render.yml` first; never run `tests/vm-test.sh` on a machine you care about.
- Sites serve a health-check page, not WordPress core.
- In CI the fail2ban ban is proven at the jail; the UFW rule from the `ufw` ban action was not visible within 20 s, so it is recorded, not asserted.
- Removing a site from the list does not remove its user, pool or database. Backups have no off-site copy or encryption.
- Sends nothing anywhere. All addresses are RFC 5737 or loopback, names are `example.test`.

## Related tools

- [wp-incident-lab](https://github.com/iammehedi1/wp-incident-lab): Docker lab that reproduces five WordPress outages, including a 504 from a saturated PHP-FPM pool; use it to practice or verify the failure mode the blueprint's pool sizing prevents.
- [slowlog-lens](https://github.com/iammehedi1/slowlog-lens): WordPress-aware PHP-FPM slowlog analyzer; use it to read the per-pool slowlogs the blueprint configures.
- [nginx-wp-lint](https://github.com/iammehedi1/nginx-wp-lint): WordPress-aware nginx config linter; use it to check rendered nginx configs before or after applying the blueprint.
- [woo-cache-check](https://github.com/iammehedi1/woo-cache-check): GitHub Action and CLI that tests WooCommerce page-cache leaks; use it to verify the fastcgi cache bypass from outside after a deploy.
- [fpm-capacity-planner](https://github.com/iammehedi1/fpm-capacity-planner): PHP-FPM pool sizing from memory, traffic and service times; use it to refine per-site pool sizes beyond the blueprint's RAM split.

## License

MIT. Fonts in `site/fonts` are under the SIL Open Font License.
