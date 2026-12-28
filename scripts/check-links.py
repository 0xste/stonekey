#!/usr/bin/env python3
"""Fail on relative Markdown links that point at a missing file or heading."""
import os
import re
import subprocess
import sys


def slug(heading):
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading).strip().lower()
    return re.sub(r"[^\w\- ]", "", text).replace(" ", "-")


def anchors(path):
    with open(path) as f:
        text = re.sub(r"(?ms)^```.*?^```", "", f.read())
    return {slug(h) for h in re.findall(r"(?m)^#{1,6} +(.*)$", text)}


bad = []
for doc in subprocess.check_output(["git", "ls-files", "*.md"], text=True).split():
    with open(doc) as f:
        for number, line in enumerate(f, 1):
            for url in re.findall(r"\]\(([^)\s]+)\)", line):
                if re.match(r"[a-z]+:", url):
                    continue  # web links are not checked: that would need the network
                path, _, anchor = url.partition("#")
                target = os.path.normpath(os.path.join(os.path.dirname(doc), path)) if path else doc
                if not os.path.exists(target):
                    bad.append(f"{doc}:{number}: no such file: {url}")
                elif anchor and target.endswith(".md") and anchor not in anchors(target):
                    bad.append(f"{doc}:{number}: no such heading: {url}")
print("\n".join(bad), end="\n" if bad else "")
sys.exit(bool(bad))
