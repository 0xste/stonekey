#!/usr/bin/env python3
"""Compares two rendered GitOps folders and says what changes, where, and how risky it is (docs/platform/change-review.md).

What no rule below knows is a high risk. So a gap here asks one time too often, and never hides anything."""
import json
import os
import re
import subprocess
import sys

NONE, LOW, HIGH = 0, 1, 2
NAMES = {LOW: "Low", HIGH: "**High**"}


def place(p):
    """(environment, where) of a file, from its path under clusters/"""
    if p[0] == "_hub":  # tenants/<tenant>/<service>/<env>/<cluster>.yaml, or the tenant's own objects on that hub
        return (p[5], p[6].removesuffix(".yaml")) if len(p) == 7 else ("all", p[1])
    return (p[1], f"{p[0]} in {p[2]}") if p[3] == "_buckets" else (p[1], p[3])


def objects(root):
    """{(environment, where): {(kind, group, namespace, name): object}}"""
    out = {}
    for folder, _, files in os.walk(os.path.join(root, "clusters")):
        for f in files:
            if not f.endswith(".yaml"): continue
            path = os.path.join(folder, f)
            p = os.path.relpath(path, os.path.join(root, "clusters")).split("/")
            where = place(p)
            text = subprocess.run(["yq", "-o", "json", "-I0", "select(.)", path], check=True, capture_output=True, text=True).stdout
            for line in text.splitlines():
                o = json.loads(line)
                group = o["apiVersion"].rpartition("/")[0]
                key = (o["kind"], group, o["metadata"].get("namespace", ""), o["metadata"]["name"])
                out.setdefault(where, {})[key] = o
    return out


def flat(value, path=""):
    """Every leaf with its path. Named list entries go by name, so one more variable isn't a change of all after it."""
    if isinstance(value, dict) and value:
        for k, v in value.items(): yield from flat(v, f"{path}.{k}")
    elif isinstance(value, list) and value:
        named = all(isinstance(v, dict) and "name" in v for v in value) and len({v["name"] for v in value}) == len(value)
        for i, v in enumerate(value): yield from flat(v, f"{path}[{v['name'] if named else i}]")
    else:
        yield path, value


def amount(v):
    """A Kubernetes quantity as a number, or None"""
    m = re.fullmatch(r"(\d+(?:\.\d+)?)(m|k|M|G|Ki|Mi|Gi)?", str(v))
    return None if m is None else float(m[1]) * {None: 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30}[m[2]]


def copies(old, new):
    if old is None or new is None: return HIGH
    return LOW if int(new) >= int(old) or int(new) >= 2 and int(new) * 2 >= int(old) else HIGH


def not_less(old, new):
    a, b = amount(old), amount(new)
    return LOW if a is not None and b is not None and b >= a else HIGH


POD = r"\.spec\.template"
C = POD + r"\.spec\.containers\[[^]]+\]"
# (kind, path, risk or a function of the old and the new value, what to call it)
RULES = [
    ("Deployment", r"\.spec\.replicas", copies, "copies"),
    ("Deployment", C + r"\.image", LOW, "image"),
    ("Deployment", C + r"\.env\[([^]]+)\]\..*", LOW, "variable"),
    ("Deployment", C + r"\.resources\.requests\.(cpu|memory)", LOW, "requested"),
    ("Deployment", C + r"\.resources\.limits\.memory", not_less, "memory limit"),
    ("HorizontalPodAutoscaler", r"\.spec\.(min|max)Replicas", copies, "autoscaling"),
    # Only what nothing acts on. Others can matter: a namespace's security level is a label too.
    ("*", r"(?:\.spec\.template)?\.metadata\.labels\.(?:helm\.sh/chart|app\.kubernetes\.io/version)", NONE, "version label"),
]


def judge(kind, path, old, new):
    for k, rule, risk, name in RULES:
        m = re.fullmatch(rule, path)
        if m and k in ("*", kind):
            return (risk(old, new) if callable(risk) else risk), " ".join([name, *(g for g in m.groups() if g)])
    return HIGH, None


def shown(v):
    if v is None: return "nothing"
    text = str(v)
    return "`" + (text if len(text) <= 60 else text[:28] + "…" + text[-28:]).replace("|", "\\|").replace("`", "'") + "`"


def called(o):
    """What the team calls it: a claim's name in Git, not the longer one it gets per cluster"""
    return (o["metadata"].get("labels") or {}).get("stonekey.xyz/logical-name") or o["metadata"]["name"].split("--")[-1]


def compare(old, new, details):
    """[(risk, text)] for one place. Every changed value goes to details"""
    out = []
    for key in sorted(old.keys() | new.keys()):
        kind = key[0]
        a, b = old.get(key), new.get(key)
        name = f"{kind} `{called(a or b)}`"
        if a is None:
            details.append(f"+ {name}")
            out.append((LOW if old else HIGH, f"new {name}"))
        elif b is None:
            details.append(f"- {name}")
            # The claim going from one cluster only disconnects it. The stored bucket is where the data is, and a full one stays (ADR 0023).
            out.append((HIGH, f"{name} is removed" + (", **but only if it is empty**" if kind == "StoredBucket" else "")))
        else:
            x, y = dict(flat(a)), dict(flat(b))
            for path in sorted(x.keys() | y.keys()):
                if x.get(path) == y.get(path): continue
                details.append(f"  {name}{path}: {x.get(path)} -> {y.get(path)}")
                risk, what = judge(kind, path, x.get(path), y.get(path))
                if what is None:  # no rule knows it: name the part, the values are in the details
                    part = re.sub(r"\[\d+\].*", "", path).removeprefix(".spec.template").removeprefix(".spec").strip(".")
                    out.append((risk, f"{kind}: `{part}` changes"))
                elif risk: out.append((risk, f"{what}: {shown(x.get(path))} → {shown(y.get(path))}"))
            if kind == "Deployment" and a["spec"]["template"] != b["spec"]["template"]:
                n = b["spec"].get("replicas")
                out.append((LOW, "pods restart, a new one before each old one goes" if b["spec"].get("strategy", {}).get("rollingUpdate", {}).get("maxUnavailable") == 0
                            else "pods restart") if n != 0 else (HIGH, "no copies run"))
    return out


def main():
    old, new = objects(sys.argv[1]), objects(sys.argv[2])
    groups, diffs = {}, {}  # the same change in many places is one row
    for env, where in sorted(old.keys() | new.keys()):
        details = []
        found = compare(old.get((env, where), {}), new.get((env, where), {}), details)
        if found: groups.setdefault((env, tuple(sorted(dict.fromkeys(found), key=lambda f: -f[0]))), []).append(where)
        if details: diffs.setdefault("\n".join(details), []).append(f"{env}: {where}")
    warning = sys.argv[3] if len(sys.argv) > 3 else ""
    if not groups:
        print("**Stonekey: nothing changes** " + ("⚠️\n\n" + warning if warning else "✅")); return
    high = bool(warning) or any(risk == HIGH for _, found in groups for risk, _ in found)
    print("**Stonekey: " + ("look before you merge** ⚠️" if high else "safe to merge** ✅"))
    if warning: print("\n" + warning)
    print("\n| Environment | Where | What changes | Risk |\n| --- | --- | --- | --- |")
    order = ["development", "beta", "acceptance", "production"]
    for (env, found), places in sorted(groups.items(), key=lambda g: (order.index(g[0][0]) if g[0][0] in order else 9, g[1])):
        mark = "⚠️ " if found[-1][0] != found[0][0] else ""
        text = "<br>".join((mark if risk == HIGH else "") + t for risk, t in found)
        print(f"| {env.capitalize()} | {', '.join(places)} | {text} | {NAMES[found[0][0]]} |")
    print("\n<details><summary>Every changed value</summary>\n\n~~~~diff")
    for text, places in diffs.items(): print(f"# {', '.join(places)}\n{text.replace('~~~~', '~~~')}")
    print("~~~~\n</details>")


main()
