#!/usr/bin/env python3
"""Compare YON's pinned versions with the newest releases and published advisories.

Covers what Dependabot can't see: Helm charts, images in manifests, the ArgoCD
chart in kind-up.sh, COPY --from images and mise.toml. Prints a table.

  scripts/check-versions.py                      # GH_TOKEN raises GitHub's rate limit
  scripts/check-versions.py --issue owner/repo   # also keep that repo's one issue current

A source that can't be read makes a row "unknown", never "current".
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
API = "https://api.github.com"
MARKER = "<!-- yon check-versions -->"
TITLE = "Pinned versions: updates and security advisories"

# Pin -> the repo whose releases it ships and whose advisories apply. A pin
# missing here still gets its newest version; its advisories say "unknown".
PROJECTS = {
    "alloy": "grafana/alloy",
    "argo-cd": "argoproj/argo-cd",
    "cert-manager": "cert-manager/cert-manager",
    "cloudnative-pg": "cloudnative-pg/cloudnative-pg",
    "crossplane": "crossplane/crossplane",
    "external-secrets": "external-secrets/external-secrets",
    "ingress-nginx": "kubernetes/ingress-nginx",
    "kube-prometheus-stack": "prometheus-operator/prometheus-operator",
    "loki": "grafana/loki",
    "plugin-barman-cloud": "cloudnative-pg/plugin-barman-cloud",
    "reloader": "stakater/Reloader",
    "tempo": "grafana/tempo",
    "traefik": "traefik/traefik",
    "docker": "docker/cli",
    "docker/buildx-bin": "docker/buildx",
    "moby/buildkit": "moby/buildkit",
    "quay.io/keycloak/keycloak": "keycloak/keycloak",
    "quay.io/oauth2-proxy/oauth2-proxy": "oauth2-proxy/oauth2-proxy",
    "registry.k8s.io/kubectl": "kubernetes/kubernetes",
    "xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform": "crossplane-contrib/function-patch-and-transform",
    "xpkg.crossplane.io/crossplane-contrib/provider-sql": "crossplane-contrib/provider-sql",
}
# Charts that ship other projects too, whose advisories aren't looked up
PARTIAL = {"kube-prometheus-stack": "operator only, not its Grafana or Prometheus"}
# Names in GitHub's advisory database beyond github.com/<repo>[/vN]
PACKAGES = {
    "keycloak/keycloak": ["org.keycloak:keycloak-services", "org.keycloak:keycloak-quarkus-server"],
    "kubernetes/ingress-nginx": ["k8s.io/ingress-nginx"],
    "kubernetes/kubernetes": ["k8s.io/kubernetes", "k8s.io/kubectl"],
}
# mise.toml's short names
MISE = {"kuttl": "kudobuilder/kuttl"}


@dataclass
class Pin:
    kind: str  # chart, image or tool
    name: str
    version: str  # "" for a digest-only pin
    source: str  # Helm repo URL, or the tool's owner/repo
    files: list[str] = field(default_factory=list)
    newest: str = ""
    app: str = ""  # the version advisories speak of
    advisories: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    failed: bool = False  # a source couldn't be read
    unsure: bool = False  # something can't be known from here
    abandoned: bool = False  # nobody publishes fixes there any more

    @property
    def project(self) -> str | None:
        return self.source if self.kind == "tool" else PROJECTS.get(self.name)

    @property
    def status(self) -> str:
        if self.advisories:
            return "advisory"
        if self.abandoned:
            return "abandoned"
        if self.newest and key(self.newest) > key(self.version):
            return "behind"
        return "unknown" if self.failed or self.unsure else "current"


# --- reading the pins ---

def chart_pins(text: str) -> list[tuple[str, str, str]]:
    """(repo URL, chart, version) of every Argo CD Helm source in a file."""
    found, src = [], {}
    for m in re.finditer(r"^[ \t-]*(repoURL|chart|targetRevision):\s*['\"]?([^'\"\s,]+)", text, re.M):
        if m[1] == "repoURL":
            src = {}
        src[m[1]] = m[2]
        if len(src) == 3:
            found.append((src["repoURL"], src["chart"], src["targetRevision"]))
            src = {}
    return found


def image_pins(text: str) -> list[tuple[str, str]]:
    """(image, tag) in YAML or jsonnet; the tag is "" when only a digest is given."""
    text = re.sub(r"^\s*(#|//).*", "", text, flags=re.M)
    refs = re.findall(
        r"\b(?:image|ref|package):\s*(?:&\w+\s+)?['\"]?([a-z0-9][\w./-]*)(?::([\w.-]+))?(@sha256:[0-9a-f]{64})?(?=['\"\s,}]|$)", text)
    return [(name, tag) for name, tag, digest in refs if tag or digest]


def read_pins(root: Path) -> list[Pin]:
    pins: dict[tuple[str, str], Pin] = {}

    def add(kind: str, name: str, version: str, source: str, file: Path) -> None:
        pin = pins.setdefault((name, version), Pin(kind, name, version, source))
        if (rel := str(file.relative_to(root))) not in pin.files:
            pin.files.append(rel)

    for file in sorted(f for d in ("addons", "clusters") for f in (root / d).rglob("*")):
        if file.suffix not in (".yaml", ".jsonnet", ".libsonnet"):
            continue
        text = file.read_text()
        for repo, chart, version in chart_pins(text):
            add("chart", chart, version, repo, file)
        for name, tag in image_pins(text):
            add("image", name, tag, "", file)
    kind_up = root / "scripts/kind-up.sh"
    if m := re.search(r"^ARGOCD_VERSION=(\S+)", kind_up.read_text(), re.M):
        add("chart", "argo-cd", m[1], "https://argoproj.github.io/argo-helm", kind_up)
    dockerfile = root / "Dockerfile"
    for name, tag in re.findall(r"^COPY --from=([\w./-]+):(\S+)", dockerfile.read_text(), re.M):
        add("image", name, tag, "", dockerfile)
    mise = root / "mise.toml"
    for name, version in re.findall(r'^"?([\w:./-]+)"?\s*=\s*"([^"]+)"', mise.read_text(), re.M):
        repo = MISE.get(name, name.partition(":")[2])
        add("tool", repo or name, version, repo, mise)
    return list(pins.values())


# --- comparing versions ---

VERSION = r"v?(\d+)\.(\d+)(?:\.(\d+))?(?:[-+]([0-9A-Za-z.+-]+))?"


def key(version: str) -> tuple | None:
    """Sort key; a suffix (-rc1) sorts before the plain release."""
    m = re.fullmatch(VERSION, version.strip())
    return m and (int(m[1]), int(m[2]), int(m[3] or 0), not m[4], m[4] or "")


def newest(pinned: str, versions: list[str]) -> str:
    """The highest version of the pin's own form: plain, or with its -suffix."""
    form = re.fullmatch(VERSION, pinned)
    if not form:
        return ""
    same = [v for v in versions if (m := re.fullmatch(VERSION, v)) and m[3] and m[4] == form[4]]
    return max(same, key=key, default="")


def in_range(version: str, text: str) -> bool | None:
    """Is version in an advisory's range? None when the free text can't be read."""
    if not text.strip():
        return None
    return any_known([in_clause(key(version), c) for c in text.split("||")])


def any_known(answers: list[bool | None]) -> bool | None:
    return True if True in answers else None if None in answers else False


def in_clause(ver: tuple, clause: str) -> bool | None:
    hits, ops = [], []
    for part in re.split(r",|&&", clause):
        m = re.fullmatch(r"\s*(>=|<=|<|>|=|)\s*(v?\d\S*)\s*", part)
        other = key(m[2]) if m else None
        if not other:
            return None
        ops.append(m[1][:1] or "=")
        hits.append({">=": ver >= other, "<=": ver <= other, ">": ver > other, "<": ver < other}.get(m[1], ver == other))
    if len(set(ops)) == len(ops):
        return all(hits)
    # "<1.12.14, <1.15.4" lists release lines, "1.1.0, 1.1.1" lists versions
    if set(ops) == {"="}:
        return any(hits)
    return None if any(hits) else False


def is_patched(version: str, patched: str) -> bool:
    """At or past the fix on its own release line, or past every fix."""
    ver, fixes = key(version), []
    for m in re.finditer(rf"(?:(>)(?!=)\s*)?(?<![\w.])(?P<fix>{VERSION})", patched):
        fix = key(m["fix"])
        fixes.append((fix, ver > fix if m[1] else ver >= fix))
    return bool(fixes) and (all(ok for _, ok in fixes) or any(ok and f[:2] == ver[:2] for f, ok in fixes))


def affects(advisory: dict, project: str, version: str) -> bool | None:
    """Does a GitHub advisory (a repo's own, or the database's) hit this version?"""
    ranges, patched = [], []
    for v in advisory.get("vulnerabilities") or []:
        name = ((v.get("package") or {}).get("name") or "").strip()
        module = re.fullmatch(r"github\.com/([^/]+/[^/]+?)(?:/v(\d+))?", name)
        if module and module[1].lower() != project.lower():
            continue  # another project's module, e.g. docker/compose in docker/cli
        if module and module[2] and int(module[2]) != key(version)[0]:
            continue  # /v2 is another major version
        ranges.append(v.get("vulnerable_version_range") or "")
        patched.append(v.get("patched_versions") or v.get("first_patched_version") or "")
    if not ranges:
        # Nothing listed at all says nothing; only others' packages means not ours
        return False if advisory.get("vulnerabilities") else None
    if is_patched(version, " , ".join(patched)):
        return False
    return any_known([in_range(version, r) for r in ranges])


# --- the network, read-only ---

class SourceError(Exception):
    pass


def fetch(url: str, token: str = "", method: str = "GET", body: dict | None = None):
    """(text, headers); every failure is a SourceError."""
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None)
    req.add_header("User-Agent", "check-versions")
    if token:
        req.add_unredirected_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.read().decode(), resp.headers
    except urllib.error.HTTPError as err:
        if err.code == 401 and not token and (challenge := err.headers.get("WWW-Authenticate")):
            return fetch(url, registry_token(challenge))
        raise SourceError(f"HTTP {err.code} from {urllib.parse.urlsplit(url).netloc}") from err
    except (OSError, ValueError) as err:
        raise SourceError(f"{urllib.parse.urlsplit(url).netloc} unreachable") from err


def registry_token(challenge: str) -> str:
    """An anonymous pull token, from the registry's 401."""
    ask = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    if "realm" not in ask:
        raise SourceError("registry wants a login")
    token = load(fetch(f"{ask.pop('realm')}?{urllib.parse.urlencode(ask)}")[0]).get("token")
    if not token:
        raise SourceError("registry gave no anonymous token")
    return token


def load(text: str):
    try:
        return json.loads(text)
    except ValueError as err:
        raise SourceError("unreadable answer") from err


def pages(url: str, token: str = ""):
    """Each JSON page, following Link: rel=next."""
    while url:
        text, headers = fetch(url, token)
        yield load(text)
        nxt = re.search(r'<([^>]+)>;\s*rel="next"', headers.get("Link") or "")
        url = urllib.parse.urljoin(url, nxt[1]) if nxt else ""


@cache
def helm_index(repo: str) -> str:
    return fetch(f"{repo.rstrip('/')}/index.yaml")[0]


def chart_versions(index: str, chart: str) -> dict[str, dict[str, str]]:
    """version -> its version, appVersion and deprecated, from an index.yaml as helm writes it."""
    entry = re.search(rf"^  {re.escape(chart)}:\n(.*?)(?=^  [^\s-]|^\S|\Z)", index, re.M | re.S)
    out = {}
    for item in re.split(r"^  - ", entry[1], flags=re.M)[1:] if entry else []:
        fields = dict(re.findall(r"^(?:    )?(version|appVersion|deprecated): ['\"]?([^'\"\s]+)", item, re.M))
        if "version" in fields:
            out[fields["version"]] = fields
    return out


def image_tags(image: str) -> list[str]:
    host, _, path = image.partition("/")
    if "." not in host:
        host, path = "registry-1.docker.io", image if "/" in image else f"library/{image}"
    return [t for page in pages(f"https://{host}/v2/{path}/tags/list?n=1000") for t in page.get("tags") or []]


def repo_tags(repo: str) -> list[str]:
    """git, not the API: no rate limit."""
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    try:
        out = subprocess.run(["git", "ls-remote", "--tags", "--refs", f"https://github.com/{repo}"],
                             capture_output=True, text=True, check=True, timeout=60, env=env).stdout
    except (OSError, subprocess.SubprocessError) as err:
        raise SourceError(f"github.com/{repo} unreachable") from err
    return re.findall(r"refs/tags/(\S+)", out)


def repo_advisories(repo: str, token: str) -> list[dict]:
    return [a for page in pages(f"{API}/repos/{repo}/security-advisories?state=published&per_page=100", token) for a in page]


def database_advisories(pins: list[Pin], token: str) -> list[dict]:
    """GitHub's reviewed database, one query for every pin."""
    asked = sorted({f"{name}@{p.app.lstrip('v')}" for p in pins for name in packages(p.project, p.app)})
    query = urllib.parse.urlencode({"affects": ",".join(asked), "per_page": 100})
    return [a for page in pages(f"{API}/advisories?{query}", token) for a in page] if asked else []


def packages(project: str, version: str) -> list[str]:
    module = f"github.com/{project}"
    return [module, f"{module}/v{key(version)[0]}", *PACKAGES.get(project, [])]


def archived_repos(repos: list[str], token: str) -> set[str]:
    """One search per few repos, not one call each: 60 an hour without a token."""
    found = set()
    for i in range(0, len(repos), 5):
        query = urllib.parse.urlencode({"q": " ".join(["archived:true", *(f"repo:{r}" for r in repos[i:i + 5])])})
        found |= {r["full_name"].lower() for r in load(fetch(f"{API}/search/repositories?{query}", token)[0])["items"]}
    return found


# --- putting it together ---

def check_newest(pin: Pin) -> None:
    if not pin.version:
        pin.unsure = True
        pin.notes.append("pinned by digest: no version to compare")
        return
    if pin.kind == "chart":
        charts = chart_versions(helm_index(pin.source), pin.name)
        versions, pin.app = list(charts), charts.get(pin.version, {}).get("appVersion", "")
    else:
        versions = image_tags(pin.name) if pin.kind == "image" else repo_tags(pin.source)
        # 29.9.2-cli is release 29.9.2
        pin.app = pin.version.partition("-")[0]
    pin.newest = newest(pin.version, versions)
    if not pin.newest:
        raise SourceError("no comparable release found")
    if pin.kind == "chart" and charts[pin.newest].get("deprecated") == "true":
        pin.abandoned = True
        pin.notes.append("chart deprecated here: look for its new repo")
    line = newest(pin.version, [v for v in versions if key(v) and key(v)[0] == key(pin.version)[0]])
    if line != pin.newest:
        pin.notes.append(f"newest {key(line)[0]}.x is {line}" if key(line) > key(pin.version) else f"newest {key(line)[0]}.x")


def reviewed(advisory: dict, token: str) -> dict:
    """The database's copy, whose ranges are always readable; the original if it has none."""
    try:
        return load(fetch(f"{API}/advisories/{advisory['ghsa_id']}", token)[0])
    except SourceError:
        return advisory


def check_advisories(pin: Pin, own: list[dict], database: list[dict], token: str) -> None:
    names = set(packages(pin.project, pin.app))
    mine = [{**a, "vulnerabilities": v} for a in database
            if (v := [v for v in a["vulnerabilities"] if v["package"]["name"] in names])]
    found = {}
    for adv in own + mine:
        if adv["severity"] not in ("high", "critical"):
            continue
        hit = affects(adv, pin.project, pin.app)
        if hit is None:
            hit = affects(reviewed(adv, token), pin.project, pin.app)
        if hit or (hit is None and adv["ghsa_id"] not in found):
            found[adv["ghsa_id"]] = adv["severity"] if hit else f"{adv['severity']}, range unclear"
    pin.advisories = [f"{i} ({s})" for i, s in sorted(found.items(), key=lambda f: ("unclear" in f[1], f[1], f[0]))]


def attempt(pins: list[Pin], work, *args):
    """Run one lookup; a dead source marks the pins it was for and the rest carries on."""
    try:
        return work(*args)
    except SourceError as err:
        for pin in pins:
            pin.failed = True
            if str(err) not in pin.notes:
                pin.notes.append(str(err))


def check_all(pins: list[Pin], token: str) -> None:
    for pin in pins:
        attempt([pin], check_newest, pin)
        if pin.name in PARTIAL:
            pin.notes.append(PARTIAL[pin.name])
    known = [p for p in pins if p.project and p.app and key(p.app)]
    for pin in pins:
        if pin not in known and pin.version:
            pin.unsure = True
            pin.notes.append("advisories unknown")
    database = attempt(known, database_advisories, known, token)
    archived = attempt(known, archived_repos, sorted({p.project for p in known}), token)
    for pin in known:
        own = attempt([pin], repo_advisories, pin.project, token)
        if own is None or database is None:
            pin.notes.append("advisories unknown")
        check_advisories(pin, own or [], database or [], token)
        if pin.project.lower() in (archived or ()):
            pin.abandoned = True
            pin.notes.append("project archived: no more fixes")


ORDER = ["advisory", "abandoned", "behind", "unknown", "current"]


def table(pins: list[Pin]) -> str:
    rows = [["Status", "Pin", "Pinned", "Newest", "High or critical advisories", "Notes", "Where"]]
    for p in sorted(pins, key=lambda p: (ORDER.index(p.status), p.name)):
        none = "unknown" if "advisories unknown" in p.notes or not p.app else "none published"
        notes = [n for n in p.notes if n != "advisories unknown"]
        rows.append([p.status, p.name, p.version or "digest", p.newest or "unknown",
                     ", ".join(p.advisories) or none, "; ".join(notes), ", ".join(p.files)])
    # Text from other servers: nothing that could end a cell or mention someone
    rows = [[re.sub(r"[|@<>`\n]", " ", c) for c in r] for r in rows]
    rows.insert(1, ["---"] * len(rows[0]))
    return "\n".join("| " + " | ".join(r) + " |" for r in rows)


def report(pins: list[Pin]) -> str:
    return f"""{MARKER}
Checked weekly by `scripts/check-versions.py`. This text is replaced on every run; the issue closes once nothing is behind.

{table(pins)}

"None published" means no advisory lists the pinned version, in the project's own list or GitHub's database. It isn't proof there is no hole.
"""


def update_issue(repo: str, pins: list[Pin], token: str) -> str:
    """Keep one issue current. Editing sends no email, so a new advisory also comments."""
    def call(method: str, path: str, **body):
        return load(fetch(f"{API}/repos/{repo}/{path}", token, method, body)[0])

    # Only the workflow's own: anyone can open an issue holding the marker
    mine = [i for page in pages(f"{API}/repos/{repo}/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100", token)
            for i in page if MARKER in (i["body"] or "")]
    act = [p for p in pins if p.status in ("advisory", "abandoned", "behind")]
    if not act:
        if any(p.failed for p in pins):
            return "some sources unreadable: issue left as it was"
        for issue in mine:
            call("PATCH", f"issues/{issue['number']}", state="closed", body=report(pins))
        return "nothing to update: issue closed" if mine else "nothing to update"
    if not mine:
        return f"opened #{call('POST', 'issues', title=TITLE, body=report(pins))['number']}"
    number, old = mine[0]["number"], mine[0]["body"]
    call("PATCH", f"issues/{number}", body=report(pins))
    fresh = [f"- `{p.name}` {p.version}: {a}" for p in pins for a in p.advisories if a.split()[0] not in old]
    if fresh:
        call("POST", f"issues/{number}/comments", body="New advisories for pinned versions:\n" + "\n".join(fresh))
    return f"updated #{number}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--issue", metavar="OWNER/REPO", help="keep that repo's issue current (needs GH_TOKEN)")
    args = parser.parse_args()
    token = os.getenv("GH_TOKEN", "")
    pins = read_pins(ROOT)
    check_all(pins, token)
    print(table(pins))
    if args.issue:
        print(update_issue(args.issue, pins, token))


if __name__ == "__main__":
    main()
