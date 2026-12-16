#!/usr/bin/env python3
"""Build the Pages site from site/ plus the evidence artifacts of one CI run.

    python3 tools/build_site.py --artifacts DIR --out _site --run-url URL --sha SHA

DIR holds the downloaded artifacts: vm-test-evidence/ and molecule-evidence/.
Every number on the page is read from those files; the script refuses to build
if an expected file is missing, if the VM test did not pass, or if a published
file still contains a runner path, a private address or a home directory.
"""
import argparse
import html
import json
import pathlib
import re
import shutil
import sys
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[1]
REPO = "https://github.com/iammehedi1/wordpress-vps-blueprint"

# Published evidence: (artifact file, description). Logs are sanitized before publishing.
VM_FILES = [
    ("results.json", "Every check, recap, version and the cache matrix as JSON"),
    ("ci-evidence.txt", "The VM test's own log of checks"),
    ("capacity-plan.json", "The plan the host recorded (/etc/wp-blueprint/capacity-plan.json)"),
    ("site-run1.log", "site.yml run 1 on the fresh VM"),
    ("site-run2.log", "site.yml run 2 (idempotence)"),
    ("site-run3.log", "site.yml run 3 after the restore drill"),
    ("nginx-t.txt", "nginx -t"),
    ("ufw-status.txt", "ufw status verbose"),
    ("sshd-T.txt", "sshd -T (effective sshd configuration)"),
    ("fail2ban-status.txt", "fail2ban-client status"),
    ("fail2ban-regex-wpb-wordpress-login.txt", "fail2ban-regex: wp-login filter against the fixture log"),
    ("fail2ban-regex-wpb-xmlrpc.txt", "fail2ban-regex: xmlrpc filter against the fixture log"),
    ("unattended-upgrade-dry-run.txt", "unattended-upgrade --dry-run"),
    ("fpm-status-shop.json", "PHP-FPM status of the shop pool"),
    ("restore.log", "restore.yml run that restored blog into blogrestore"),
    ("restore-tampered.log", "restore.yml run refused on a tampered set"),
]
MOLECULE_FILES = [
    ("molecule.log", "molecule test, full output"),
    ("junit.xml", "testinfra results (JUnit XML)"),
]
FORBIDDEN = re.compile(
    r"(/Users/|fv-az\d|\brunnervm|\b10\.\d{1,3}\.\d{1,3}\.\d{1,3}\b|\b172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b"
    r"|\b192\.168\.\d{1,3}\.\d{1,3}\b|/home/)"
)


def esc(value):
    return html.escape(str(value), quote=True)


def sanitize(text):
    text = re.sub(r"/home/runner/work/[^/\s]+/[^/\s]+", "<repo>", text)
    text = re.sub(r"/home/runner/\.ansible", "~/.ansible", text)
    text = re.sub(r"/home/runner", "~", text)
    text = re.sub(r'hostname="[^"]*"', 'hostname="runner"', text)
    text = re.sub(r"\brunnervm\w+", "<runner>", text)
    text = re.sub(r"/opt/hostedtoolcache/Python/[^/\s]+/x64", "<python>", text)
    return text


def check_clean(name, text):
    hit = FORBIDDEN.search(text)
    if hit:
        sys.exit(f"build_site: {name} still contains {hit.group(0)!r}; extend sanitize() or drop the file")


def table(headers, rows, caption=None, num_cols=()):
    out = ['<div class="table-scroll" tabindex="0" role="region" aria-label="%s">' % esc(caption or headers[0]), "<table>"]
    if caption:
        out.append(f"<caption>{esc(caption)}</caption>")
    out.append("<thead><tr>" + "".join(
        f'<th scope="col"{" class=num" if i in num_cols else ""}>{esc(h)}</th>' for i, h in enumerate(headers)) + "</tr></thead><tbody>")
    for row in rows:
        cells = []
        for i, c in enumerate(row):
            cls = ' class="num"' if i in num_cols else ""
            cells.append(f"<td{cls}>{c}</td>")
        out.append("<tr>" + "".join(cells) + "</tr>")
    out.append("</tbody></table></div>")
    return "\n".join(out)


def pre(text, label):
    return f'<pre tabindex="0" aria-label="{esc(label)}"><code>{esc(text.rstrip())}</code></pre>'


def load_json(path):
    try:
        return json.loads(path.read_text(errors="replace"))
    except json.JSONDecodeError as exc:
        sys.exit(f"build_site: {path.name} is not valid JSON: {exc}")


def molecule_summary(log, junit):
    log = log.replace("\r\n", "\n")
    recaps = re.findall(r"^wpb-molecule\s+:\s+(ok=\d+\s+changed=\d+.*)$", log, re.M)
    if len(recaps) < 2:
        sys.exit("build_site: molecule.log lacks the converge and idempotence recaps")
    for line in recaps[:2]:
        for key in ("failed", "unreachable"):
            values = re.findall(r"(?:^|\s)%s=(\d+)(?=\s|$)" % key, line)
            if not values or any(v != "0" for v in values):
                sys.exit("build_site: molecule recap reports failed or unreachable tasks")
    actions = re.findall(r"^default > (\w+): Executed: (\w+)", log, re.M)
    if not ("idempotence", "Successful") in actions or not ("verify", "Successful") in actions:
        sys.exit("build_site: molecule idempotence/verify did not succeed")
    try:
        suite = ET.fromstring(junit)
    except ET.ParseError as exc:
        sys.exit(f"build_site: junit.xml is not valid XML: {exc}")
    suites = [suite] if suite.tag == "testsuite" else list(suite)
    tests = sum(int(s.get("tests", 0)) for s in suites)
    bad = sum(int(s.get("failures", 0)) + int(s.get("errors", 0)) for s in suites)
    skipped = sum(int(s.get("skipped", 0)) for s in suites)
    if bad or skipped:
        sys.exit(f"build_site: testinfra reported {bad} failures/errors and {skipped} skipped")
    if tests == 0:
        sys.exit("build_site: junit.xml reports no tests")
    cases = []
    for s in suites:
        for c in s.iter("testcase"):
            cases.append(c.get("name"))
    return {"converge": recaps[0], "idempotence": recaps[1], "tests": tests, "cases": cases, "actions": actions}


def recap_parts(line):
    d = dict(re.findall(r"(\w+)=(\d+)", line))
    return int(d["ok"]), int(d["changed"]), int(d["failed"])


def build(args):
    try:
        _build(args)
    except (KeyError, TypeError, AttributeError, ValueError) as exc:
        sys.exit(f"build_site: malformed artifact: {exc}")


def _build(args):
    art = pathlib.Path(args.artifacts)
    vm, mol = art / "vm-test-evidence", art / "molecule-evidence"
    for f, _ in VM_FILES:
        if not (vm / f).is_file():
            sys.exit(f"build_site: missing {vm / f}")
    for f, _ in MOLECULE_FILES:
        if not (mol / f).is_file():
            sys.exit(f"build_site: missing {mol / f}")

    results = load_json(vm / "results.json")
    if results["result"] != "pass":
        sys.exit("build_site: the VM test did not pass; refusing to publish its evidence")
    plan = load_json(vm / "capacity-plan.json")
    molecule = molecule_summary((mol / "molecule.log").read_text(errors="replace"),
                                (mol / "junit.xml").read_text(errors="replace"))

    out = pathlib.Path(args.out)
    if out.exists():
        shutil.rmtree(out)
    shutil.copytree(ROOT / "site", out)
    ev = out / "evidence"
    ev.mkdir(exist_ok=True)
    published = []
    for src_dir, files, sub in ((vm, VM_FILES, "vm"), (mol, MOLECULE_FILES, "molecule")):
        (ev / sub).mkdir(exist_ok=True)
        for name, desc in files:
            text = sanitize((src_dir / name).read_text(errors="replace"))
            check_clean(f"{sub}/{name}", text)
            (ev / sub / name).write_text(text)
            published.append((f"evidence/{sub}/{name}", desc, len(text.encode())))
    meta = {"run_url": args.run_url, "commit": args.sha, "generated_utc": results.get("generated_utc"),
            "vm_checks_passed": results["passed"], "molecule_tests": molecule["tests"]}
    meta_text = json.dumps(meta, indent=2) + "\n"
    check_clean("meta.json", meta_text)
    (ev / "meta.json").write_text(meta_text)

    checks = results["checks"]
    sha = args.sha
    run_id = args.run_url.rstrip("/").rsplit("/", 1)[-1]
    slots = {}

    v = results["versions"]
    slots["run"] = f"""<dl class="record">
  <div><dt>Commit</dt><dd><a href="{REPO}/commit/{esc(sha)}"><code>{esc(sha[:12])}</code></a></dd></div>
  <div><dt>CI run</dt><dd><a href="{esc(args.run_url)}">{esc(run_id)}</a>, {esc((results.get('generated_utc') or '')[:10])}</dd></div>
  <div><dt>Runner VM</dt><dd>{esc(results['passed'])} checks passed on {esc(results['os'])}, image {esc(str(results.get('runner_image') or '').strip())}</dd></div>
  <div><dt>Container</dt><dd>Molecule converge, idempotence and {esc(molecule['tests'])} testinfra tests on a clean Ubuntu 24.04 image</dd></div>
</dl>"""

    sections = []
    for c in checks:
        if not sections or sections[-1][0] != c["section"]:
            sections.append([c["section"], 0])
        sections[-1][1] += 1
    slots["sections"] = table(
        ["Runner VM test section", "Checks passed"],
        [[f'<a href="#check-{i}">{esc(s)}</a>', esc(n)] for i, (s, n) in enumerate(sections)],
        caption="tests/vm-test.sh, in run order", num_cols=(1,))

    rows = []
    for r in results["recaps"]:
        rows.append([esc(r["label"]), "runner VM", esc(r["ok"]), f'<strong>{esc(r["changed"])}</strong>', esc(r["failed"])])
    for label, line in (("molecule converge", molecule["converge"]), ("molecule idempotence", molecule["idempotence"])):
        ok, ch, fl = recap_parts(line)
        rows.append([label, "container", esc(ok), f"<strong>{esc(ch)}</strong>", esc(fl)])
    slots["recaps"] = table(["Run", "Where", "ok", "changed", "failed"], rows,
                            caption="Ansible PLAY RECAP lines, copied from the logs", num_cols=(2, 3, 4))

    slots["versions"] = table(["Component", "Version on the runner VM"],
                              [[esc(k.replace("_", "-")), f"<code>{esc(val)}</code>"] for k, val in v.items()],
                              caption="Installed by the playbook (ansible-core is the controller)")

    m, php = plan, plan["php"]
    slots["plan-ci"] = table(
        ["Pool", "Weight", "Worker MB", "Share MB", "pm", "max_children", "Limited by"],
        [[f"<code>{esc(p['name'])}</code>", esc(p["weight"]), esc(p["worker_mb"]), esc(p["share_mb"]), esc(p["pm"]),
          f"<strong>{esc(p['max_children'])}</strong>", esc(p["limited_by"].replace("_", " "))] for p in php["pools"]],
        caption=f"Plan recorded on the CI host: {m['memory_mb']} MB pinned, PHP-FPM budget {php['budget_mb']} MB, "
                f"InnoDB {m['mariadb']['buffer_pool_mb']} MB, max_connections {m['mariadb']['max_connections']}, "
                f"headroom {m['headroom_mb']} MB",
        num_cols=(1, 2, 3, 5))
    slots["plan-json"] = '<script type="application/json" id="ci-plan">' + json.dumps(plan).replace("<", "\\u003c") + "</script>"

    rows = []
    for c in results["cache_matrix"]:
        st = c["cache"] or "not looked up"
        cls = {"HIT": "st-hit", "MISS": "st-miss", "BYPASS": "st-bypass"}.get(c["cache"], "st-none")
        rows.append([f"<code>{esc(c['site'])}</code>", f"<code>{esc(c['request'])}</code>", f'<span class="st {cls}">{esc(st)}</span>',
                     f"<code>{esc(c['skip'])}</code>" if c["skip"] else '<span class="muted">none</span>'])
    slots["cache"] = table(["Site", "Request", "X-WPB-Cache", "X-WPB-Cache-Skip"], rows,
                           caption="Response headers recorded by the VM test, in request order")

    def excerpt(name, pattern=None, limit=None):
        text = (ev / "vm" / name).read_text()
        lines = text.splitlines()
        if pattern:
            lines = [ln for ln in lines if re.search(pattern, ln)]
        return "\n".join(lines[:limit] if limit else lines)

    slots["ufw"] = pre(excerpt("ufw-status.txt"), "ufw status verbose")
    slots["sshd"] = pre(excerpt("sshd-T.txt", r"^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|maxauthtries|x11forwarding|allowagentforwarding|pubkeyauthentication|logingracetime) "), "sshd -T excerpt")
    slots["f2b"] = pre(excerpt("fail2ban-status.txt") + "\n\n" + excerpt("fail2ban-regex-wpb-wordpress-login.txt", r"^(Failregex|Lines):")
                       + "\n" + excerpt("fail2ban-regex-wpb-xmlrpc.txt", r"^(Failregex|Lines):"), "fail2ban status and filter test")
    evidence_txt = (ev / "vm" / "ci-evidence.txt").read_text()
    slots["ban"] = pre("\n".join(ln.strip() for ln in evidence_txt.splitlines() if ln.strip().startswith(("banned:", "ufw:"))) or "(no ban lines)", "fail2ban ban and UFW rule")

    def by_section(prefix):
        return [c for c in checks if c["section"].startswith(prefix)]

    def check_list(items):
        lis = []
        for c in items:
            d = f'<code class="detail">{esc(c["detail"])}</code>' if c.get("detail") else ""
            lis.append(f'<li><span class="pass" aria-hidden="true"></span><span>{esc(c["check"])}{d}</span></li>')
        return '<ul class="checks">' + "".join(lis) + "</ul>"

    slots["tls-checks"] = check_list(by_section("nginx"))
    slots["isolation-checks"] = check_list(by_section("Isolation"))
    slots["restore-checks"] = check_list(by_section("Restore drill"))
    refusals = [ln.strip() for ln in evidence_txt.splitlines() if re.match(r"\s+(outside|dotdot|symlink|empty): refused", ln)]
    slots["refusals"] = pre("\n".join(refusals), "Hostile archive refusals")
    before = load_json(vm / "restore-before.json") if (vm / "restore-before.json").exists() else {}
    after = load_json(vm / "restore-after.json") if (vm / "restore-after.json").exists() else {}
    slots["restore-json"] = (
        '<div class="pair"><figure><figcaption><span class="st st-bypass">503</span> blogrestore before the restore</figcaption>'
        + pre(json.dumps({k: before.get(k) for k in ("status", "db", "fixture")}, indent=2), "Health before restore")
        + '</figure><figure><figcaption><span class="st st-hit">200</span> blogrestore after the restore</figcaption>'
        + pre(json.dumps({k: after.get(k) for k in ("status", "db", "fixture", "redis")}, indent=2), "Health after restore")
        + "</figure></div>")

    blocks = []
    for i, (sec, _) in enumerate(sections):
        items = [c for c in checks if c["section"] == sec]
        blocks.append(f'<h3 id="check-{i}">{esc(sec)}</h3>' + check_list(items))
    blocks.append('<h3 id="check-molecule">Molecule verify (testinfra, container)</h3><ul class="checks">'
                  + "".join(f'<li><span class="pass" aria-hidden="true"></span><span><code>{esc(n)}</code></span></li>'
                            for n in molecule["cases"]) + "</ul>")
    slots["all-checks"] = "\n".join(blocks)

    slots["files"] = table(["File", "What it is", "Size"],
                           [[f'<a href="{esc(p)}">{esc(p.split("/", 1)[1])}</a>', esc(d), esc(f"{s / 1024:.1f} KB")] for p, d, s in published],
                           caption="Published from the CI artifacts, runner paths replaced by <repo>", num_cols=(2,))
    slots["totals"] = f"{esc(results['passed'])} runner-VM checks and {esc(molecule['tests'])} container tests"

    page = (out / "index.html").read_text()
    for key, value in slots.items():
        marker = f"<!--slot:{key}-->"
        if marker not in page:
            sys.exit(f"build_site: index.html has no {marker}")
        page = page.replace(marker, value)
    left = re.findall(r"<!--slot:[\w-]+-->", page)
    if left:
        sys.exit(f"build_site: unfilled slots {left}")
    check_clean("index.html", page)
    (out / "index.html").write_text(page)
    print(f"build_site: {out} built from run {run_id} ({results['passed']} VM checks, {molecule['tests']} testinfra tests)")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--artifacts", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--run-url", required=True)
    ap.add_argument("--sha", required=True)
    build(ap.parse_args())
