# -*- coding: utf-8 -*-
"""git push 到 github 经常被 reset；改走 gh api 的 Git Data 接口推。"""
import base64
import json
import os
import subprocess
import sys

GH = r"D:\ai\tools\gh\gh.exe"
REPO = "Dmawa/XCPad"
BASE_BRANCH = "main"
REPO_DIR = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


def gh(args, data=None):
    p = subprocess.run([GH, "api"] + args, input=data, capture_output=True, cwd=REPO_DIR)
    if p.returncode != 0:
        sys.stderr.write(p.stderr.decode("utf-8", "replace"))
        raise SystemExit("gh api failed: %s" % " ".join(args))
    out = p.stdout.decode("utf-8", "replace")
    return json.loads(out) if out.strip() else None


def git(*args):
    p = subprocess.run(["git"] + list(args), capture_output=True, cwd=REPO_DIR)
    if p.returncode != 0:
        sys.stderr.write(p.stderr.decode("utf-8", "replace"))
        raise SystemExit("git failed: %s" % " ".join(args))
    return p.stdout


def mode_of(path):
    return "100755" if path.endswith(".sh") else "100644"


def main():
    message = git("log", "-1", "--pretty=%B").decode("utf-8").strip()
    local_head = git("rev-parse", "HEAD").decode().strip()

    ref = gh(["repos/%s/git/ref/heads/%s" % (REPO, BASE_BRANCH)])
    base_sha = ref["object"]["sha"]
    base_tree = gh(["repos/%s/git/commits/%s" % (REPO, base_sha)])["tree"]["sha"]

    out = git("-c", "core.quotepath=false", "diff", "--name-only", "HEAD~1", local_head)
    files = [f for f in out.decode("utf-8").split("\n") if f.strip()]
    print("base %s, %d changed file(s)" % (base_sha[:10], len(files)))

    entries = []
    for path in files:
        full = os.path.join(REPO_DIR, path)
        with open(full, "rb") as fh:
            blob = fh.read()
        payload = json.dumps({
            "content": base64.b64encode(blob).decode("ascii"),
            "encoding": "base64",
        }).encode("utf-8")
        b = gh(["--method", "POST", "repos/%s/git/blobs" % REPO, "--input", "-"], payload)
        entries.append({"path": path, "mode": mode_of(path), "type": "blob", "sha": b["sha"]})
        print("  blob %s %s (%d B)" % (b["sha"][:10], path, len(blob)))

    tree = gh(["--method", "POST", "repos/%s/git/trees" % REPO, "--input", "-"],
              json.dumps({"base_tree": base_tree, "tree": entries}).encode("utf-8"))
    print("tree", tree["sha"][:10])

    commit = gh(["--method", "POST", "repos/%s/git/commits" % REPO, "--input", "-"],
                json.dumps({"message": message, "tree": tree["sha"], "parents": [base_sha]}).encode("utf-8"))
    print("commit", commit["sha"][:10])

    gh(["--method", "PATCH", "repos/%s/git/refs/heads/%s" % (REPO, BASE_BRANCH), "--input", "-"],
       json.dumps({"sha": commit["sha"], "force": False}).encode("utf-8"))
    print("pushed ->", commit["sha"])


if __name__ == "__main__":
    main()
