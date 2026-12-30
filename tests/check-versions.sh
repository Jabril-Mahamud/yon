#!/usr/bin/env bash
set -euo pipefail
# scripts/check-versions.py offline: reading this repo's pins, comparing versions,
# reading advisory ranges, and the one issue. Every network call is faked. Also
# the workflow's and Dependabot's limits. Needs yq (the jq wrapper).
cd "$(dirname "$0")/.."

FAILED=0
check() { # description jq-expr json
  if jq -e "$2" >/dev/null 2>&1 <<<"$3"; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}
WF=$(yq . .github/workflows/check-versions.yml)
DB=$(yq . .github/dependabot.yml)
check "workflow: reads the code, writes issues, nothing else" '.permissions == {"contents": "read", "issues": "write"} and ([.jobs[] | has("permissions")] | any | not)' "$WF"
check "workflow: never runs on a fork" '.jobs.check.if | startswith("github.repository == ")' "$WF"
check "workflow: actions pinned to commits" '[.jobs[].steps[].uses // empty] | length > 0 and all(test("@[0-9a-f]{40}$"))' "$WF"
check "dependabot: one weekly PR per ecosystem" \
  '([.updates[]."package-ecosystem"] | sort == ["docker", "github-actions", "gomod", "npm"]) and all(.updates[]; .schedule.interval == "weekly" and ."open-pull-requests-limit" == 1 and any(.groups[]; .patterns == ["*"]))' "$DB"

# Every chart line in the repo must be read, or a pin goes unwatched
CHARTS=$(grep -rhE '^\s*chart:' addons clusters --include='*.yaml' --include='*.jsonnet' | sed "s/.*chart: *//; s/[\"',]//g" | sort -u | tr '\n' ' ')
CHARTS=$CHARTS python3 - <<'PY' || FAILED=1
import importlib.util
import json
import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("cv", "scripts/check-versions.py")
cv = importlib.util.module_from_spec(spec)
sys.modules["cv"] = cv  # dataclasses look their module up
spec.loader.exec_module(cv)
failed = 0


def ok(name, good):
    global failed
    print(("ok   " if good else "FAIL ") + name)
    failed |= not good


# This repo's pins
pins = {p.name: p for p in cv.read_pins(Path("."))}
charts = {p.name for p in pins.values() if p.kind == "chart"}
ok("reads every chart in the manifests, and ArgoCD's from kind-up.sh", set(os.environ["CHARTS"].split()) | {"argo-cd"} == charts)
ok("... each with a version and a repo", all(cv.key(p.version) and p.source.startswith("https://") for p in pins.values() if p.kind == "chart"))
ok("reads images from YAML, jsonnet, the Dockerfile's COPY and mise.toml",
   {"quay.io/keycloak/keycloak", "moby/buildkit", "docker/buildx-bin", "xpkg.crossplane.io/crossplane-contrib/provider-sql", "kudobuilder/kuttl"} <= set(pins))
ok("skips images yon builds itself", not any("localhost" in n or "yon" == n for n in pins))

# Reading files
ok("chart pins: comments between the lines, git sources skipped", cv.chart_pins(
    "repoURL: https://git/x.git\ntargetRevision: main\npath: charts/x\nrepoURL: https://h/stable\n    chart: crossplane\n    # held\n    targetRevision: \"1.20.13\"\n")
   == [("https://h/stable", "crossplane", "1.20.13")])
digest = "@sha256:" + "a" * 64
ok("image pins: tag, digest, flow style, jsonnet; no comments, locals or anchors' uses", cv.image_pins(
    f"image: a/b:v1.2\nimage: &i reg{digest}\nimage: *i\n# image: no/no:1\nimage: {{ ref: q.io/c/d:2-cli }}\nimage: 'e/f:v3',\nimage: {{ ref: ref }}\nref: localhost:5001/own:1\n")
   == [("a/b", "v1.2"), ("reg", ""), ("q.io/c/d", "2-cli"), ("e/f", "v3")])
index = """entries:
  loki:
  - appVersion: 3.6.21
    dependencies:
    - name: minio
      version: 9.9.9
    version: 7.8.0
  - appVersion: 3.5.0
    version: "7.3.0"
  loki-stack:
  - version: 99.0.0
  tempo:
  - deprecated: true
    version: 1.24.4
generated: x
"""
ok("helm index: a chart's own versions, not its dependencies' or neighbours'",
   {v: f["appVersion"] for v, f in cv.chart_versions(index, "loki").items()} == {"7.8.0": "3.6.21", "7.3.0": "3.5.0"})
ok("... and none for a chart it doesn't have", cv.chart_versions(index, "nope") == {})

# Comparing
ok("newest: by number, never a prerelease or a floating tag",
   cv.newest("v1.9.0", ["v1.9.0", "v1.10.0", "v2.0.0-rc1", "latest", "v3", "3.0", "sha256-ab.sig"]) == "v1.10.0")
ok("newest: a -cli pin only moves to -cli", cv.newest("29.9.2-cli", ["29.9.2-cli", "29.10.0", "29.10.0-cli", "30.0.0-rc.1-cli"]) == "29.10.0-cli")

# Ranges, as projects really write them
for version, text, want in [
    ("1.20.13", "< 1.20.15", True), ("1.20.15", "< 1.20.15", False), ("v1.20.13", "<=v1.20.13", True),
    ("3.5.2", ">= 3.0.0, < 3.4.10 || >= 3.5.0, < 3.5.4", True), ("3.4.12", ">= 3.0.0, < 3.4.10 || >= 3.5.0, < 3.5.4", False),
    ("7.15.1", ">= 7.5.0 && < 7.15.2", True), ("7.0.1", "7.0.0, 7.0.1", True), ("7.0.2", "7.0.0, 7.0.1", False),
    ("1.21.4", "<v1.12.14,<v1.15.4,<v1.16.2", False), ("1.15.5", "<v1.12.14,<v1.15.4,<v1.16.2", None),
    ("3.6.0", "< 3.6.0-rc2", False), ("2.0.0", "All", None), ("2.0.0", "0.10.1 until 0.19.2", None), ("2.0.0", "", None),
]:
    ok(f"range: {version} in '{text}' is {want}", cv.in_range(version, text) is want)


def adv(*vulns, ghsa="GHSA-aaaa-bbbb-cccc", severity="high"):
    return {"ghsa_id": ghsa, "severity": severity, "vulnerabilities": [
        {"package": {"name": n}, "vulnerable_version_range": r, "patched_versions": p} for n, r, p in vulns]}


argo = adv(("github.com/argoproj/argo-cd/v2", ">= 2.0.0", ""), ("github.com/argoproj/argo-cd/v3", ">= 3.0.0, < 3.4.19 || >= 3.6.0, < 3.6.7", "3.4.19, 3.6.7"))
ok("advisory: /v2's open range doesn't hit a v3 pin", cv.affects(argo, "argoproj/argo-cd", "v3.6.7") is False)
ok("... but v3's own does", cv.affects(argo, "argoproj/argo-cd", "v3.6.6") is True)
lines = adv(("kc", "< 26.4.14", "26.4.14"), ("kc", "< 26.7.1", "26.7.1"))
ok("advisory: a fix on the pin's own release line counts", cv.affects(lines, "keycloak/keycloak", "26.4.15") is False)
ok("... a line without one doesn't", cv.affects(lines, "keycloak/keycloak", "26.5.0") is True)
ok("advisory: 'fixed after > 7.15.4' leaves 7.15.4 affected", cv.affects(adv(("", ">= 6.1.0", "> v7.15.4")), "o/o", "7.15.4") is True)
ok("advisory: another project's module is ignored", cv.affects(adv(("github.com/docker/compose/v2", ">= 2.0.0", "")), "docker/cli", "29.9.2") is False)
ok("advisory: unreadable is never 'not affected'", cv.affects(adv(("", "All", "")), "o/o", "1.0.0") is None and cv.affects({"vulnerabilities": []}, "o/o", "1.0.0") is None)


# The whole run, with the network faked
def world(repo_advisories=(), database=(), archived=(), dead=()):
    calls = []

    def fetch(url, token="", method="GET", body=None):
        calls.append((method, url, body))
        for part in dead:
            if part in url:
                raise cv.SourceError(f"{part} unreachable")
        if "index.yaml" in url:
            return index, {}
        if "/security-advisories" in url:
            return json.dumps(list(repo_advisories)), {}
        if "/advisories/GHSA" in url:
            raise cv.SourceError("HTTP 404")
        if "/advisories?" in url:
            return json.dumps(list(database)), {}
        if "/search/" in url:
            return json.dumps({"items": [{"full_name": r} for r in archived]}), {}
        if "/issues?" in url:
            return json.dumps(world.issues), {}
        return json.dumps({"number": 7}), {}

    cv.fetch = fetch
    cv.helm_index.cache_clear()
    return calls


def loki(version, name="loki", **kw):
    calls = world(**kw)
    pin = cv.Pin("chart", name, version, "https://h", ["addons/x.yaml"])
    cv.check_all([pin], "")
    return pin, calls


hit = adv(("github.com/grafana/loki", "< 3.6.0", "3.6.0"))
ok("status: newest and clean is current", loki("7.8.0")[0].status == "current")
ok("status: older is behind", loki("7.3.0")[0].status == "behind")
ok("status: the chart's app version is what advisories are checked against", loki("7.3.0", repo_advisories=[hit])[0].advisories == ["GHSA-aaaa-bbbb-cccc (high)"])
ok("... from the database too", loki("7.3.0", database=[hit])[0].status == "advisory")
ok("... medium and low are left out", loki("7.8.0", repo_advisories=[{**hit, "severity": "medium"}])[0].status == "current")
ok("... an unreadable range is flagged, not dropped", "range unclear" in loki("7.8.0", repo_advisories=[adv(("", "All", ""))])[0].advisories[0])
ok("status: an archived project isn't current", loki("7.8.0", archived=["grafana/loki"])[0].status == "abandoned")
ok("status: nor is a deprecated chart", loki("1.24.4", "tempo")[0].status == "abandoned")
for what in ("index.yaml", "/security-advisories", "/advisories?"):
    ok(f"status: {what} unreachable is unknown, never current", loki("7.8.0", dead=[what])[0].status == "unknown")
pin = loki("7.8.0", dead=["/advisories?"])[0]
ok("... and the table says so", "| unknown |" in cv.table([pin]) and "none published" not in cv.table([pin]))
pin = cv.Pin("chart", "nobody", "1.0.0", "https://h")
world()
cv.PROJECTS.pop("loki")
ok("status: a pin with no known project is unknown", loki("7.8.0")[0].status == "unknown")
cv.PROJECTS["loki"] = "grafana/loki"


# The one issue
def issue(version, issues, **kw):
    pin, _ = loki(version, **kw)
    calls = world(**kw)
    world.issues = issues
    cv.update_issue("o/r", [pin], "t")
    return [(m, u.split("/repos/o/r/")[1], b) for m, u, b in calls if m != "GET"]


mine = {"number": 7, "body": cv.MARKER}
did = issue("7.3.0", [])
ok("issue: opened when something is behind", [d[:2] for d in did] == [("POST", "issues")] and cv.MARKER in did[0][2]["body"])
ok("issue: edited, not opened again", [d[:2] for d in issue("7.3.0", [mine])] == [("PATCH", "issues/7")])
ok("issue: someone else's without the marker is left alone", [d[:2] for d in issue("7.3.0", [{"number": 3, "body": None}])] == [("POST", "issues")])
ok("issue: a new advisory also comments", [d[:2] for d in issue("7.3.0", [mine], repo_advisories=[hit])] == [("PATCH", "issues/7"), ("POST", "issues/7/comments")])
ok("... once", len(issue("7.3.0", [{"number": 7, "body": cv.MARKER + "GHSA-aaaa-bbbb-cccc"}], repo_advisories=[hit])) == 1)
ok("issue: closed when clean", issue("7.8.0", [mine])[0][2]["state"] == "closed")
ok("issue: a dead source never closes it", issue("7.8.0", [mine], dead=["/security-advisories"]) == [])
ok("issue: nothing to say opens nothing", issue("7.8.0", []) == [])
evil = cv.Pin("image", "x", "1.0.0", "", notes=["@someone | <img>"])
ok("table: another server's text can't mention anyone or break out of a cell", not set("@<>") & set(cv.table([evil])) and cv.table([evil]).splitlines()[2].count("|") == 8)
sys.exit(failed)
PY

exit $FAILED
