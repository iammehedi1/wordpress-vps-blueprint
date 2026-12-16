# Release notes

## v0.2.1 (2026-12-17)

### Fixed

- `wpb_normalize_sites`: full-match validation (rejects trailing newlines in names, DNS names, DB names/users, secrets and Redis prefixes), rejects trailing-hyphen DNS labels, reserved Linux/DB/Redis names, shared or overlapping Redis prefixes, duplicate `user`/`db_name`, non-boolean flags and out-of-range timeouts; `user` names must begin lowercase and end alphanumeric. `wpb_capacity_plan` and the JS calculator reject empty site lists, malformed site entries and non-mapping/non-integer knobs.
- `tools/build_site.py`: escapes artifact-derived table values, escapes `<` in the embedded plan JSON, checks the generated page and `meta.json` for leaked paths/addresses, refuses malformed/skipped/empty JUnit results and failed Molecule recaps, and reports malformed JSON/artifact fields cleanly.
- `wpb-restore` refuses an empty `uploads.tar.gz` with an explicit message before taking a snapshot or importing; `wpb-backup` removes a partial backup directory if a step fails, so retention only counts complete sets (covered in the VM test).
- CI static now runs `pytest -q tests` (1,097 Python tests) and the new `tests/test_build_site.py`; node parity tests are 11.

## v0.2.0 (2026-12-16)

Several isolated sites per host, pools sized from RAM, hardening, WooCommerce-safe cache, per-site Redis ACL users, Molecule, and a restore drill that attacks the restore script.

### Tested commits

| Commit | What changed | CI run | Result |
|---|---|---|---|
| `19f183b4f468` | Last change to playbooks, roles, scripts, VM test and Molecule | [49844993505](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/runs/49844993505) | success: static, Molecule (idempotence changed=0, 22 testinfra), VM test (all checks pass) |
| `d145722ec578` | Walkthrough fixes (`site/`, `tools/build_site.py`), README, these notes | [49847367051](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/runs/49847367051) | success, all three jobs; Pages is built from this run's artifacts |

### Where the tests ran

- **CI `vm-test`:** GitHub-hosted `ubuntu-24.04` runner VM, `connection: local`, four sites on loopback ports 10680/10643. nginx 1.24.0, PHP 8.3.6, MariaDB 10.11.14, Redis 7.0.15, phpredis 5.3.7, fail2ban 1.0.2, OpenSSH 9.6p1. Run 1 changed=107, run 2 changed=0.
- **CI `molecule`:** docker driver, Ubuntu 24.04 container, three sites, UFW off (no netfilter in the container). Converge, idempotence (changed=0), 22 testinfra tests.
- **CI `static`:** the local checks below on Python 3.12 and Node 24.
- Not run over SSH against a real VPS.

### Checks run locally (macOS controller, no target)

ansible-core 2.22.1; tools from `.venv` (`requirements-dev.txt`).

```sh
.venv/bin/yamllint .                         # pass
.venv/bin/ansible-lint                       # pass, production profile
actionlint                                   # pass
ansible-playbook --syntax-check              # pass, 2 inventories x 4 playbooks
shellcheck (0.12) roles/backup/files/* tests/*.sh   # pass
php -l roles/sites/files/*.php               # pass
.venv/bin/pytest -q tests                    # 1052 passed
node --test tests/capacity/parity.test.mjs  # 9 passed (Python/JS plan parity)
tests/check-rendered.sh                      # rendered configs match docs/rendered/
```

### Pages verification

Built by `pages.yml` from the CI run on `main`, artifact `github-pages-${{ github.run_attempt }}`. Pages run 49849664659 (build, deploy) succeeded. At the live URL: HTTP 200, names commit d145722ec578 and run 49847367051; 1440x900 and 390x844 have no horizontal scroll and no console errors; calculator matches the CI plan; keyboard order starts at the skip link with visible outlines. `impeccable detect`: one advisory, white on `#257de0` in a bar segment is 4.1:1.

### Known gaps (next)

- fail2ban bans in CI, but the UFW rule from the `ufw` ban action did not appear within 20 s. Recorded, not asserted.
- Move the MariaDB tasks to a maintained collection role.
- Install WordPress core (WP-CLI) instead of the health-check page.
- Site removal (user, pool, database, Redis user).
- Option for one Redis instance per site.
- A test over SSH against a fresh VPS.
- Darken the blue capacity-bar segment so its label reaches 4.5:1.

## v0.1.0 (2026-12-09)

First public release: one site, one restore.

### Tested commits

| Commit | What changed | CI run | Result |
|---|---|---|---|
| `0d5f24da50e5` | Last change to playbooks, roles, scripts and the VM test | [48337048130](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/runs/48337048130) | success, 16/16 VM checks; this run is the evidence on the Pages walkthrough |
| `ef2ff413341c` | Walkthrough evidence only | [48338030846](https://github.com/iammehedi1/wordpress-vps-blueprint/actions/runs/48338030846) | success, 16/16 VM checks |

Later commits change only `site/` CSS and docs. CI runs on every push to `main`. The final commit and its CI run are listed in the lead's report.

### Where the VM tests ran

On a **GitHub-hosted runner VM** (`ubuntu-24.04` image, Ubuntu 24.04.5 LTS, runner image `ubuntu24 20261129.29.1`), with Ansible using `connection: local` against that same machine. They did not run on a VPS. Both sites, both databases and both PHP-FPM pools were on that one runner, on loopback ports 10601 and 10602. Versions installed by the playbook: nginx 1.24.0, PHP 8.3.6, MariaDB 10.11.14.

The workflow purges the MySQL 8 that the runner image ships, before the run. That step is CI-only and is not part of the roles.

### Checks run locally (macOS controller, no target)

Ansible 15.1.0 / ansible-core 2.22.1 from Homebrew; ansible-lint 26.11.1, yamllint 1.38.0 and shellcheck (shellcheck-py) in `.venv`; PHP from Homebrew.

```sh
.venv/bin/yamllint .                                   # pass
.venv/bin/ansible-lint                                 # pass, production profile
ansible-playbook -i inventory/example playbooks/site.yml --syntax-check   # pass
ansible-playbook -i inventory/ci playbooks/backup.yml --syntax-check      # pass
ansible-playbook -i inventory/ci playbooks/restore.yml --syntax-check     # pass
.venv/bin/shellcheck roles/backup/files/wpb-backup roles/backup/files/wpb-restore tests/vm-test.sh   # pass
php -l roles/site/files/health.php roles/site/files/index.php                                        # pass
```

No playbook was run against a machine locally. There is no local Docker or VM.

### Checks run in CI (`.github/workflows/ci.yml`)

Job `lint`: yamllint, ansible-lint (production profile), `--syntax-check` of all three playbooks against both inventories, shellcheck, `php -l`.

Job `vm-test`: `tests/vm-test.sh` on the runner VM, 16 checks:

1. Primary site provisions (run 1: `changed=29`).
2. Second run on the primary reports `changed=0`.
3. `/health.php` returns 200; the seeded record matches the inventory and the fixture SHA-256 matches the file in the repo.
4. As the real users: the site user cannot write `public/` or `health.php`.
5. The site user can write `uploads/` and `cache/`.
6. No path under `/srv/www` is owned by `www-data`.
7. A PHP file dropped into `uploads/` returns HTTP 403.
8. Backup runs, the set is fetched to the controller, and `sha256sum -c` passes.
9. An isolated second instance (user, pool, DB, port 10602) provisions, and its second run reports `changed=0`.
10. The empty second instance returns 503 (`db` error 1146, fixture missing).
11. The two site users cannot read each other's trees.
12. The second DB user is denied on the primary database.
13. A tampered set (manifest changed) is refused with "checksum verification failed; nothing restored", and the target is unchanged.
14. The real set restores; the target returns 200 with the same record and checksum, read from its own database `blogrestore`.
15. The primary is still healthy after the restore.
16. Re-provisioning the restored target reports `changed=0`.

Evidence is in each run's job summary and in the `vm-test-evidence` artifact. A copy from run 48337048130 is at `site/evidence/ci-evidence.txt`. Only blank lines were removed. It contains no host names, runner paths or passwords.

Fixed during CI: on the second instance, `/health.php` first returned 404. The file module had given the implicitly created `/srv/www` the first site's group and mode `0750`, so the second site user could not traverse it. The site role now creates `/srv/www` explicitly as `root:root 0755`.

### Publication

- Repository: https://github.com/iammehedi1/wordpress-vps-blueprint (public, created with `gh repo create` after `gh api user` returned `iammehedi1`).
- Pages: https://iammehedi1.github.io/wordpress-vps-blueprint/ (deployed by `.github/workflows/pages.yml`).
- Release: https://github.com/iammehedi1/wordpress-vps-blueprint/releases/tag/v0.1.0 with `wordpress-vps-blueprint-v0.1.0.zip` and its `.sha256`. The zip holds `ansible.cfg`, `collections/`, `inventory/`, `playbooks/`, `roles/`, `tests/`, `requirements-dev.txt`, the lint configs, `README.md`, `LICENSE` and this file. Built with `git archive` from the tagged commit.

### Verification of the published site

Checked at the live URL after the Pages deploy for `ef2ff413341c`:

- `curl -sSfI` returned 200 for the page, `styles.css`, `evidence/ci-evidence.txt` and all three font files.
- Playwright Chromium at 1440x900 and 390x844: no horizontal scroll (`scrollWidth` equals the viewport width), all three webfonts loaded, no HTTP errors.
- Keyboard: Tab reaches 22 stops in reading order. Each one shows a 3px outline. The skip link moves focus to `main`. Code blocks and tables that scroll can be focused.
- Found and fixed afterwards: two inline links in the evidence block were 20px tall (now 44px), and the permission tables scrolled sideways at 390px (now they wrap and fit). The live page was checked again after this fix; see the lead's report.

### Known blockers

None. Not run: provisioning over SSH against a real cloud VPS.
