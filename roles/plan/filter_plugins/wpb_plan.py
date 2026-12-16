"""Site validation and memory-based capacity plan for wordpress-vps-blueprint.

The same arithmetic is ported to site/js/capacity.js for the Pages calculator.
Both are checked against tests/capacity/cases.json, so keep them in step.
All arithmetic is integer (floor division) so Python and JavaScript agree exactly.
"""

import re

try:
    from ansible.errors import AnsibleFilterError
except ImportError:  # pragma: no cover - lets the module be imported without Ansible
    AnsibleFilterError = ValueError

NAME_RE = re.compile(r"^[a-z][a-z0-9]{2,15}$")
USER_RE = re.compile(r"^[a-z][a-z0-9_-]{1,30}[a-z0-9]$")
DB_RE = re.compile(r"^[a-z][a-z0-9_]{2,31}$")
DB_USER_RE = DB_RE
REDIS_PREFIX_RE = re.compile(r"^[a-z][a-z0-9_:-]*:$")
SECRET_RE = re.compile(r"^[A-Za-z0-9]{16,}$")
HOST_RE = re.compile(r"^(?=.{1,253}\Z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$")
PM_MODES = ("ondemand", "dynamic", "static")
RESERVED_NAMES = frozenset({
    "root", "daemon", "bin", "sys", "sync", "games", "man", "mail", "news", "uucp",
    "proxy", "backup", "list", "irc", "nobody", "www-data", "systemd-network",
    "systemd-resolve", "systemd-timesync", "messagebus", "syslog", "ufw", "mysql",
    "redis", "sshd", "pollinate", "landscape", "default", "ubuntu", "deploy", "admin",
})
RESERVED_DB_NAMES = frozenset({"mysql", "information_schema", "performance_schema", "sys"})
RESERVED_DB_USERS = frozenset({"root", "mysql", "mariadb"})

SITE_DEFAULTS = {
    "weight": 1,
    "worker_mb": 64,
    "pm": "ondemand",
    "min_children": 2,
    "max_children_cap": 64,
    "cache": True,
    "tls": False,
    "seed": False,
    "php_memory_limit_mb": 256,
    "request_terminate_timeout_s": 60,
    "slowlog_timeout_s": 5,
}

PLAN_DEFAULTS = {
    "reserved_os_pct": 10,
    "reserved_os_min_mb": 512,
    "mariadb_buffer_pool_pct": 25,
    "mariadb_buffer_pool_min_mb": 128,
    "mariadb_buffer_pool_max_mb": 16384,
    "mariadb_overhead_mb": 256,
    "mariadb_connection_headroom": 20,
    "redis_maxmemory_pct": 5,
    "redis_maxmemory_min_mb": 64,
    "redis_maxmemory_max_mb": 1024,
    "opcache_mb": 128,
    "fpm_master_mb": 32,
}


def _fail(msg):
    raise AnsibleFilterError("wpb: " + msg)


def _int(site, key, lo, hi):
    value = site[key]
    if isinstance(value, bool) or not isinstance(value, int) or not lo <= value <= hi:
        _fail("site %s: %s must be an integer in [%d, %d], got %r" % (site.get("name"), key, lo, hi, value))
    return value


def _bool(site, key):
    value = site[key]
    if not isinstance(value, bool):
        _fail("site %s: %s must be true or false, got %r" % (site.get("name"), key, value))
    return value


def normalize_sites(sites, defaults=None):
    """Fill per-site defaults and reject anything that would break isolation or the plan."""
    if not isinstance(sites, list) or not sites:
        _fail("wp_sites must be a non-empty list")
    base = dict(SITE_DEFAULTS)
    base.update(defaults or {})
    out, names, users, hosts, db_names, db_users, prefixes = [], set(), set(), set(), set(), set(), []
    for raw in sites:
        if not isinstance(raw, dict) or "name" not in raw:
            _fail("every wp_sites item needs a name")
        site = dict(base)
        site.update(raw)
        name = site["name"]
        if not isinstance(name, str) or not NAME_RE.fullmatch(name):
            _fail("site name %r must match %s (it becomes a Linux user)" % (name, NAME_RE.pattern))
        if name in RESERVED_NAMES:
            _fail("site name %r is reserved (it becomes a Linux user and Redis user)" % name)
        if name in names:
            _fail("duplicate site name %s" % name)
        names.add(name)
        site.setdefault("user", name)
        site.setdefault("db_name", name)
        site.setdefault("db_user", name)
        site.setdefault("redis_prefix", name + ":")
        user = site["user"]
        if not isinstance(user, str) or not USER_RE.fullmatch(user):
            _fail("site %s: user %r must match %s (it becomes a Linux user)" % (name, user, USER_RE.pattern))
        if user in RESERVED_NAMES:
            _fail("site %s: user %r is reserved" % (name, user))
        if user in users:
            _fail("user %s is shared by two sites" % user)
        users.add(user)
        for key, regex in (("db_name", DB_RE), ("db_user", DB_USER_RE)):
            value = site[key]
            if not isinstance(value, str) or not regex.fullmatch(value):
                _fail("site %s: %s %r must match %s" % (name, key, value, regex.pattern))
        if site["db_name"] in RESERVED_DB_NAMES:
            _fail("site %s: db_name %r is a reserved database" % (name, site["db_name"]))
        if site["db_name"] in db_names:
            _fail("db_name %s is shared by two sites" % site["db_name"])
        db_names.add(site["db_name"])
        if site["db_user"] in RESERVED_DB_USERS:
            _fail("site %s: db_user %r is reserved" % (name, site["db_user"]))
        if site["db_user"] in db_users:
            _fail("db_user %s is shared by two sites" % site["db_user"])
        db_users.add(site["db_user"])
        prefix = site["redis_prefix"]
        if not isinstance(prefix, str) or not REDIS_PREFIX_RE.fullmatch(prefix):
            _fail("site %s: redis_prefix %r must match %s (letters/digits/_/-/: ending in ':')"
                  % (name, prefix, REDIS_PREFIX_RE.pattern))
        for other in prefixes:
            if prefix.startswith(other) or other.startswith(prefix):
                _fail("redis_prefix %r overlaps %r; one site could read another's keys" % (prefix, other))
        prefixes.append(prefix)
        server = site.get("server_name")
        if not isinstance(server, str) or not HOST_RE.fullmatch(server):
            _fail("site %s: server_name %r is not a lowercase DNS name" % (name, server))
        if server in hosts:
            _fail("server_name %s is used by two sites" % server)
        hosts.add(server)
        for key in ("db_password", "redis_password"):
            if not isinstance(site.get(key), str) or not SECRET_RE.fullmatch(site[key]) or site[key].startswith("CHANGE"):
                _fail("site %s: %s must be 16+ letters/digits from vault or a lookup" % (name, key))
        if site["pm"] not in PM_MODES:
            _fail("site %s: pm must be one of %s" % (name, ", ".join(PM_MODES)))
        _int(site, "weight", 1, 100)
        _int(site, "worker_mb", 16, 2048)
        _int(site, "min_children", 1, 64)
        _int(site, "max_children_cap", site["min_children"], 1024)
        _int(site, "php_memory_limit_mb", 32, 4096)
        _int(site, "request_terminate_timeout_s", 1, 3600)
        _int(site, "slowlog_timeout_s", 0, 3600)
        for key in ("cache", "tls", "seed"):
            _bool(site, key)
        if site["php_memory_limit_mb"] > site["worker_mb"] * 4:
            _fail("site %s: php_memory_limit_mb %d is more than 4x worker_mb %d; size worker_mb to the real RSS"
                  % (name, site["php_memory_limit_mb"], site["worker_mb"]))
        out.append(site)
    return out


def _clamp(value, lo, hi):
    return max(lo, min(hi, value))


def _ceil_div(a, b):
    return -(-a // b)


def pm_spares(max_children):
    """pm=dynamic spare settings that always satisfy php-fpm's own checks."""
    start = max(1, _ceil_div(max_children, 4))
    min_spare = max(1, _ceil_div(max_children, 8))
    max_spare = min(max_children, max(start, _ceil_div(max_children, 2)))
    return {"start_servers": start, "min_spare_servers": min_spare, "max_spare_servers": max_spare}


def capacity_plan(sites, memory_mb, knobs=None):
    """Split host RAM into OS, MariaDB, Redis, OPcache and one PHP-FPM budget shared by weight.

    max_children = clamp(floor(budget * weight / total_weight / worker_mb), min_children, max_children_cap)
    Fails (instead of overcommitting) when the minimum pools do not fit.
    """
    if knobs is not None and not isinstance(knobs, dict):
        _fail("knobs must be a mapping")
    k = dict(PLAN_DEFAULTS)
    k.update(knobs or {})
    if not isinstance(sites, list) or not sites:
        _fail("sites must be a non-empty list")
    for key in PLAN_DEFAULTS:
        if key in k and (isinstance(k[key], bool) or not isinstance(k[key], int)):
            _fail("knob %s must be an integer, got %r" % (key, k[key]))
    if isinstance(memory_mb, bool) or not isinstance(memory_mb, int) or memory_mb < 512:
        _fail("memory_mb must be an integer >= 512, got %r" % (memory_mb,))
    for s in sites:
        if not isinstance(s, dict):
            _fail("every site must be a mapping")
        for key in ("name", "weight", "worker_mb", "pm", "min_children", "max_children_cap"):
            if key not in s:
                _fail("site %r: missing %s" % (s.get("name"), key))
        if not isinstance(s["name"], str) or not s["name"]:
            _fail("site %r: name must be a non-empty string" % (s["name"],))
        if s["pm"] not in PM_MODES:
            _fail("site %s: pm must be one of %s" % (s["name"], ", ".join(PM_MODES)))
        _int(s, "weight", 1, 100)
        _int(s, "worker_mb", 16, 2048)
        _int(s, "min_children", 1, 64)
        _int(s, "max_children_cap", s["min_children"], 1024)
    m = memory_mb
    reserved = max(k["reserved_os_min_mb"], m * k["reserved_os_pct"] // 100)
    pool = _clamp(m * k["mariadb_buffer_pool_pct"] // 100, k["mariadb_buffer_pool_min_mb"], k["mariadb_buffer_pool_max_mb"])
    pool = max(128, pool // 128 * 128)  # InnoDB rounds the buffer pool to 128 MB chunks
    redis_max = _clamp(m * k["redis_maxmemory_pct"] // 100, k["redis_maxmemory_min_mb"], k["redis_maxmemory_max_mb"])
    redis_budget = _ceil_div(redis_max * 5, 4)  # 25% allowance for fragmentation and replication buffers
    fixed = reserved + pool + k["mariadb_overhead_mb"] + redis_budget + k["opcache_mb"] + k["fpm_master_mb"]
    php_budget = m - fixed

    total_weight = sum(s["weight"] for s in sites)
    floor_mb = sum(s["min_children"] * s["worker_mb"] for s in sites)
    if php_budget < floor_mb:
        _fail("%d MB RAM leaves %d MB for PHP-FPM but the minimum pools need %d MB; add RAM, drop sites or lower worker_mb/min_children"
              % (m, php_budget, floor_mb))

    pools, children_total, php_worst = [], 0, 0
    for s in sites:
        share = php_budget * s["weight"] // total_weight
        raw = share // s["worker_mb"]
        children = _clamp(raw, s["min_children"], s["max_children_cap"])
        entry = {
            "name": s["name"],
            "weight": s["weight"],
            "worker_mb": s["worker_mb"],
            "share_mb": share,
            "pm": s["pm"],
            "max_children": children,
            "limited_by": "min_children" if raw < s["min_children"] else "max_children_cap" if raw > s["max_children_cap"] else "memory",
            "worst_case_mb": children * s["worker_mb"],
        }
        if s["pm"] == "dynamic":
            entry.update(pm_spares(children))
        pools.append(entry)
        children_total += children
        php_worst += entry["worst_case_mb"]

    # The minimum clamp can push one pool past its share; re-check the whole host.
    if php_worst > php_budget:
        _fail("pools need %d MB at full load but the PHP-FPM budget is %d MB; lower min_children or worker_mb"
              % (php_worst, php_budget))

    worst_total = fixed - reserved + php_worst
    return {
        "memory_mb": m,
        "reserved_os_mb": reserved,
        "mariadb": {
            "buffer_pool_mb": pool,
            "overhead_mb": k["mariadb_overhead_mb"],
            "max_connections": children_total + k["mariadb_connection_headroom"],
        },
        "redis": {"maxmemory_mb": redis_max, "budget_mb": redis_budget},
        "php": {
            "opcache_mb": k["opcache_mb"],
            "master_mb": k["fpm_master_mb"],
            "budget_mb": php_budget,
            "worst_case_mb": php_worst,
            "max_children_total": children_total,
            "pools": pools,
        },
        "worst_case_total_mb": worst_total,
        "headroom_mb": m - reserved - worst_total,
    }


class FilterModule(object):
    def filters(self):
        return {"wpb_normalize_sites": normalize_sites, "wpb_capacity_plan": capacity_plan}
