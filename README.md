# wordpress-vps-blueprint

An Ansible example that builds one isolated, WordPress-ready site on Ubuntu 24.04: nginx, a dedicated PHP-FPM pool running as its own Linux user, MariaDB, and code the web process cannot change. It ships with a scoped backup and a restore that is checked end to end on a disposable machine.

- Walkthrough: https://iammehedi1.github.io/wordpress-vps-blueprint/
- Playbooks zip: [latest release](https://github.com/iammehedi1/wordpress-vps-blueprint/releases/latest)
- Test record: [docs/release-notes.md](docs/release-notes.md)

All inventory values are synthetic: RFC 5737 addresses (`192.0.2.10`), `example.test` names, and passwords that come from ansible-vault or the environment. Nothing in this repo is a real server.

## What it builds

| Role | Does |
|---|---|
| `base` | Checks for Ubuntu 24.04, installs base packages, creates `/etc/wp-blueprint` (root, 0700) |
| `mariadb` | MariaDB bound to 127.0.0.1, `local-infile` off, anonymous users and `test` DB removed |
| `php_fpm` | PHP 8.3 FPM plus the extensions WordPress expects; removes the default `www` pool |
| `nginx` | nginx with `server_tokens off`; removes the default site |
| `backup` | Installs `wpb-backup` and `wpb-restore` to `/usr/local/sbin` (root, 0750) |
| `site` | Site user and group, directory ownership, PHP-FPM pool, DB and DB user, nginx server block, health-check page, optional seed data |

Ownership under `/srv/www/<site>`:

- `public/` and the PHP files: `root:<site>`, `0750`/`0640`. The pool can read, not write.
- `public/wp-content/uploads` and `cache`: `<site>:<site>`, `2750`. The only writable web paths.
- `tmp/`: `<site>:<site>`, `0700`. PHP temp files and sessions, inside `open_basedir`.
- Nothing is owned by `www-data`. nginx joins the site group to read static files.

nginx refuses PHP under `uploads/` and `cache/`, refuses dotfiles, and allows `/health.php` from loopback only.

## Setup

Requirements on the controller: Ansible (ansible-core 2.18 to 2.22) and the `ansible.mysql` collection.

```sh
ansible-galaxy collection install -r collections/requirements.yml
```

1. Edit `inventory/example/hosts.yml` (host address, SSH user) and `inventory/example/group_vars/wordpress/main.yml` (site name, server name, listen port).
2. Create the vault file. It is gitignored.

```sh
cp inventory/example/group_vars/wordpress/vault.yml.example inventory/example/group_vars/wordpress/vault.yml
openssl rand -hex 24   # use as vault_wp_site_db_password (letters and digits, 16+)
ansible-vault encrypt inventory/example/group_vars/wordpress/vault.yml
```

3. Provision. Run it a second time to confirm nothing changes.

```sh
ansible-playbook playbooks/site.yml --ask-vault-pass
```

## Backup and restore

Back up one site. The set (DB dump, uploads tarball, manifest, `SHA256SUMS`) is written to `/var/backups/wp-blueprint/<site>/<UTC stamp>/` on the host and fetched to `backups/<host>/<stamp>/` on the controller.

```sh
ansible-playbook playbooks/backup.yml --limit web1 --ask-vault-pass
```

Restore into a site. `restore_confirm` must equal the target's `wp_site_name`.

```sh
ansible-playbook playbooks/restore.yml --limit <host> \
  -e restore_from_local=backups/<host>/<stamp> \
  -e restore_confirm=<target site name> --ask-vault-pass
```

`wpb-restore` checks every checksum and refuses tarballs with paths outside `uploads/`, `..` components or links before it changes anything. It then saves the target's current DB and uploads to `pre-restore-<stamp>/`, imports the dump into the target's own database, and swaps in the uploads owned by the target site user.

## Tests

Local, read-only (needs Python 3 and Ansible):

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
.venv/bin/yamllint .
.venv/bin/ansible-lint
for pb in playbooks/*.yml; do ansible-playbook -i inventory/example "$pb" --syntax-check; done
.venv/bin/shellcheck roles/backup/files/wpb-backup roles/backup/files/wpb-restore tests/vm-test.sh
php -l roles/site/files/health.php
```

End to end, `tests/vm-test.sh`. It installs and reconfigures nginx, PHP-FPM and MariaDB, so it only runs on a throwaway Ubuntu 24.04 machine. CI runs it on the GitHub-hosted `ubuntu-24.04` runner VM with `connection: local`:

1. Provision the primary site, then run again and require `changed=0`.
2. Check `/health.php` returns 200 with the seeded record and the fixture checksum from the repo.
3. Check the permission model as the real users: the site user cannot write code, can write uploads and cache, nothing is owned by `www-data`, and a PHP file dropped in uploads gets HTTP 403.
4. Back up and fetch the set; verify its checksums.
5. Provision an isolated second instance (own user, pool, database, port 10602), require `changed=0` on its second run, and require HTTP 503 while it is empty.
6. Check the two site users cannot read each other's trees and the second DB user cannot open the first database.
7. Try to restore a tampered set; require refusal and an unchanged target.
8. Restore the real set; require HTTP 200, the same record and checksum, served from the target's own database.
9. Require the primary is still healthy, and that re-provisioning the restored target reports `changed=0`.

Evidence from each run is in the job summary and the `vm-test-evidence` artifact.

## Architecture decisions

- **Root owns code, the site user owns only writable paths.** A compromised PHP process cannot rewrite plugins or themes. Updates go through Ansible or a deploy step, not the WordPress dashboard.
- **One pool per site, one Linux user per site.** Sites cannot read each other's files, and process limits are per site.
- **DB password only in the pool file (0600 root).** PHP-FPM passes it to PHP as an environment variable. No `wp-config.php` with a password in the web root.
- **Backup scripts use MariaDB root over the unix socket.** No backup password to store or rotate.
- **Dumps carry no `CREATE DATABASE`.** The same set restores into a differently named database, which is what makes the isolated restore test possible.
- **Restore verifies first, snapshots second, changes last.** A bad set changes nothing; a wrong restore can be undone.
- **Flat site variables, not a list of sites.** The first scope is one site. A second site is a second host entry or a second run with other variables.
- **CI runner instead of a VM.** There is no local Docker or VM here. The GitHub-hosted runner is a fresh disposable VM per job, which is close enough to a fresh VPS for provisioning and restore checks.

## Known limits

- The site is a health-check page, not WordPress. The layout is WordPress-shaped; installing core is out of scope.
- No TLS, firewall or fail2ban. Add them before real traffic.
- nginx can read every site's code, since it joins each site group to serve static files.
- Tested only on a GitHub-hosted runner VM over `connection: local`. Not tested over SSH against a fresh cloud VPS.
- The runner image ships MySQL 8; CI purges it before the run. A plain Ubuntu 24.04 server does not need that step.
- Backups stay on the host and the controller: no off-site copy, retention policy or encryption at rest.
- A restore replaces the tables in the dump and leaves extra tables in the target alone.

## License

MIT. Fonts in `site/fonts` are under the SIL Open Font License (license files alongside).
