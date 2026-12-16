"""testinfra checks for the Molecule scenario (three sites in a clean Ubuntu 24.04 container)."""
import json
import os
import pathlib
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "roles/plan/filter_plugins"))
from wpb_plan import capacity_plan, normalize_sites  # noqa: E402

SECRETS = pathlib.Path(os.environ["MOLECULE_EPHEMERAL_DIRECTORY"]) / "secrets"
SITES = {"alpha": "https", "beta": "http", "gamma": "http"}
HTTP, HTTPS, REDIS = 80, 443, 6379


def secret(name):
    return (SECRETS / name).read_text().strip()


def curl(host, site, path, extra=""):
    scheme = SITES[site]
    port = HTTPS if scheme == "https" else HTTP
    name = site + ".example.test"
    return host.run(f"curl -sk --max-time 10 --resolve {name}:{port}:127.0.0.1 {extra} {scheme}://{name}:{port}{path}")


@pytest.mark.parametrize("svc", ["nginx", "php8.3-fpm", "mariadb", "redis-server", "fail2ban"])
def test_service_running_and_enabled(host, svc):
    s = host.service(svc)
    assert s.is_running and s.is_enabled


def test_nginx_config_valid(host):
    r = host.run("nginx -t")
    assert r.rc == 0 and "test is successful" in r.stderr


@pytest.mark.parametrize("site", SITES)
def test_site_user_pool_and_socket(host, site):
    u = host.user(site)
    assert u.shell == "/usr/sbin/nologin" and u.group == site
    pool = host.file(f"/etc/php/8.3/fpm/pool.d/{site}.conf")
    assert pool.user == "root" and pool.mode == 0o600
    sock = host.file(f"/run/php/php8.3-fpm-{site}.sock")
    assert sock.is_socket and sock.user == "www-data" and sock.mode == 0o660
    code = host.file(f"/srv/www/{site}/public/health.php")
    assert code.user == "root" and code.group == site and code.mode == 0o640


def test_capacity_plan_matches_filter_and_pools(host):
    plan = json.loads(host.file("/etc/wp-blueprint/capacity-plan.json").content_string)
    sites = [
        {"name": "alpha", "server_name": "alpha.example.test", "db_password": "x" * 16, "redis_password": "x" * 16},
        {"name": "beta", "server_name": "beta.example.test", "db_password": "x" * 16, "redis_password": "x" * 16,
         "weight": 2, "worker_mb": 96, "pm": "dynamic"},
        {"name": "gamma", "server_name": "gamma.example.test", "db_password": "x" * 16, "redis_password": "x" * 16,
         "pm": "static"},
    ]
    assert plan == capacity_plan(normalize_sites(sites), 3072)
    for pool in plan["php"]["pools"]:
        conf = host.file(f"/etc/php/8.3/fpm/pool.d/{pool['name']}.conf").content_string
        assert f"pm = {pool['pm']}\n" in conf
        assert f"pm.max_children = {pool['max_children']}\n" in conf
    cnf = host.file("/etc/mysql/mariadb.conf.d/60-blueprint.cnf").content_string
    assert f"innodb_buffer_pool_size = {plan['mariadb']['buffer_pool_mb']}M" in cnf
    live = host.run("mariadb -N -e 'SELECT @@max_connections'").stdout.strip()
    assert live == str(plan["mariadb"]["max_connections"])


@pytest.mark.parametrize("site", SITES)
def test_health_endpoint(host, site):
    r = curl(host, site, "/health.php")
    body = json.loads(r.stdout)
    assert body["status"] == "ok", body
    assert body["db"]["name"] == site
    assert body["redis"]["own_prefix_rw"] and body["redis"]["foreign_key_denied"]
    assert body["permissions"]["code_writable"] is False


@pytest.mark.parametrize("user,other", [("alpha", "beta"), ("beta", "gamma"), ("gamma", "alpha")])
def test_isolation(host, user, other):
    assert host.run(f"sudo -u {user} ls /srv/www/{other}/public").rc != 0
    r = host.run(f"MYSQL_PWD={secret(user + '-db')} mariadb -u {user} -e 'SELECT 1' {other}")
    assert r.rc != 0 and "denied" in r.stderr
    r = host.run(f"REDISCLI_AUTH={secret(user + '-redis')} redis-cli --no-auth-warning --user {user} GET {other}:probe")
    assert "NOPERM" in r.stdout + r.stderr


def test_cache_hit_and_woocommerce_bypass(host):
    first = curl(host, "beta", "/hello/", "-D - -o /dev/null").stdout.lower()
    second = curl(host, "beta", "/hello/", "-D - -o /dev/null").stdout.lower()
    assert "x-wpb-cache: miss" in first and "x-wpb-cache: hit" in second
    cart = curl(host, "beta", "/cart/", "-D - -o /dev/null").stdout.lower()
    assert "x-wpb-cache: bypass" in cart and "woo-page;" in cart
    cookie = curl(host, "beta", "/hello/", "-b woocommerce_cart_hash=1 -D - -o /dev/null").stdout.lower()
    assert "x-wpb-cache: bypass" in cookie and "cookie:woo-cart;" in cookie
    assert "x-wpb-cache" not in curl(host, "gamma", "/hello/", "-D - -o /dev/null").stdout.lower()


def test_tls_site_redirects_and_serves_https(host):
    r = host.run("curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve alpha.example.test:80:127.0.0.1 http://alpha.example.test/x")
    assert r.stdout == "301 https://alpha.example.test/x"
    assert host.run("curl -sk --tls-max 1.1 --resolve alpha.example.test:443:127.0.0.1 https://alpha.example.test/").rc != 0


def test_sshd_effective_config(host):
    eff = host.run("mkdir -p /run/sshd && sshd -T").stdout.splitlines()
    for kv in ("passwordauthentication no", "permitrootlogin no", "maxauthtries 3", "x11forwarding no"):
        assert kv in eff


def test_unattended_upgrades(host):
    assert 'APT::Periodic::Unattended-Upgrade "1";' in host.run("apt-config dump").stdout
    assert '-security";' in host.file("/etc/apt/apt.conf.d/52wpb-unattended-upgrades").content_string


def test_fail2ban_jails(host):
    out = host.run("fail2ban-client status").stdout
    for jail in ("sshd", "wpb-wordpress-login", "wpb-xmlrpc"):
        assert jail in out


def test_opcache_isolated_between_pools(host):
    ini = host.file("/etc/php/8.3/fpm/conf.d/99-wpb-opcache.ini").content_string
    assert "opcache.validate_permission=1" in ini
