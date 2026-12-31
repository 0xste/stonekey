#!/usr/bin/env python3
"""Make this repository's own GitHub App (docs/platform/github-delivery.md), from a list of its settings:
https://docs.github.com/en/apps/sharing-github-apps/registering-a-github-app-from-a-manifest

GitHub asks you to confirm it in the browser, then gives its key to this script, which puts it in the repository's
Actions secrets. The key is never shown and never in a file.
"""
import html
import http.server
import json
import re
import secrets
import subprocess
import sys
import urllib.parse
import webbrowser


def gh(*args, stdin=None):
    run = subprocess.run(["gh", *args], input=stdin, capture_output=True, text=True)
    if run.returncode:
        raise RuntimeError(f"gh {args[0]} {args[1]}: {run.stderr.strip()}")
    return run.stdout


def manifest(repo, back):
    return {
        "name": f"stonekey-{repo['owner']['login']}"[:34],  # GitHub's limit. It can be changed on the page
        "url": repo["url"],
        "description": "Checks services before Stonekey deploys them, and puts the answer on the commit",
        "redirect_url": back,
        "public": False,  # only for the account that owns it
        "default_permissions": {"contents": "read", "checks": "write", "issues": "write"},
        "default_events": [],
    }


def keep(code, name):
    """Trade the code for the App and keep its key. Returns the App's page."""
    app = json.loads(gh("api", "-X", "POST", f"app-manifests/{code}/conversions"))
    try:
        gh("secret", "set", "STONEKEY_APP_KEY", "--repo", name, stdin=app["pem"])
        gh("variable", "set", "STONEKEY_APP_CLIENT_ID", "--repo", name, "--body", app["client_id"])
    except RuntimeError as error:
        # GitHub gives the key once, so this one is lost.
        raise RuntimeError(f"{error}\nThe App exists, but {name} doesn't have its key. Delete it at {app['html_url']} and try again") from None
    return app["html_url"]


def main():
    repo = json.loads(gh("repo", "view", "--json", "nameWithOwner,owner,isInOrganization,url"))
    name = repo["nameWithOwner"]
    # Before there is an App: this also fails for someone who may not set secrets here.
    if "STONEKEY_APP_KEY" in gh("secret", "list", "--repo", name, "--json", "name"):
        sys.exit(f"error: {name} already has an App. To replace it: gh secret delete STONEKEY_APP_KEY --repo {name}")

    state = secrets.token_urlsafe(32)
    account = f"organizations/{repo['owner']['login']}/" if repo["isInOrganization"] else ""
    result = {}

    class Page(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):  # the code would be in it
            pass

        def answer(self, status, body):
            self.send_response(status)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(f"<!doctype html><title>Stonekey</title><body style='font:1.1em sans-serif;margin:3em'>{body}".encode())

        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            query = dict(urllib.parse.parse_qsl(url.query))
            if self.headers.get("Host") != host:  # another site that points its name at this machine
                return self.answer(403, "Not from here.")
            if url.path == "/":
                settings = html.escape(json.dumps(manifest(repo, f"http://{host}/done")))
                return self.answer(200, f"<p>This makes a GitHub App for <b>{html.escape(name)}</b>. It may read code, and write checks and issues, "
                                        f"only where you install it.<form method=post action='https://github.com/{account}settings/apps/new?state={state}'>"
                                        f"<input type=hidden name=manifest value='{settings}'><button>Continue on GitHub</button></form>")
            if url.path != "/done" or not secrets.compare_digest(query.get("state", "").encode(), state.encode()) \
                    or not re.fullmatch(r"[A-Za-z0-9_-]+", query.get("code", "")):
                return self.answer(404, "Nothing here.")
            try:
                result["install"] = keep(query["code"], name) + "/installations/new"
                self.answer(200, f"<p>Done: {html.escape(name)} has its key.<p><a href='{html.escape(result['install'])}'>Now choose the repositories it may see</a>")
            except (RuntimeError, ValueError, KeyError) as error:
                result["error"] = str(error)
                self.answer(500, "<p>That didn't work. The terminal says why.")

    server = http.server.HTTPServer(("127.0.0.1", 0), Page)
    host = f"127.0.0.1:{server.server_port}"
    print(f"Open http://{host} in a browser that is signed in to GitHub, if it doesn't open by itself. Ctrl-C stops.", flush=True)
    webbrowser.open(f"http://{host}")
    while not result:
        server.handle_request()
    if "error" in result:
        sys.exit(f"error: {result['error']}")
    print(f"{name} has its App. Choose the repositories it may see: {result['install']}")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as failed:
        sys.exit(f"error: {failed}")
    except KeyboardInterrupt:
        sys.exit("\nstopped: no App was made")
