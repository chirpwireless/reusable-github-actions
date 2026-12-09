#!/usr/bin/env bash
# Checks the version check name of build-docker.yml: default unchanged, a caller's name reaches version-publish; run from the repository root.
set -uo pipefail
python3 - <<'PY'
import sys, yaml
wf = yaml.safe_load(open(".github/workflows/build-docker.yml"))
inp = wf[True]["workflow_call"]["inputs"]["check_name"]
fails = 0
def check(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    fails += not cond
check(inp.get("default") == "chirp:version" and inp.get("required") is False, "check_name defaults to chirp:version and is optional")
steps = wf["jobs"]["publish-version"]["steps"]
pub = [s for s in steps if str(s.get("uses", "")).startswith("chirpwireless/reusable-github-actions/.github/actions/version-publish@")]
check(len(pub) == 1, "one version-publish step")
check(bool(pub) and pub[0]["with"].get("check-name") == "${{ inputs.check_name }}", "version-publish gets inputs.check_name")
sys.exit(1 if fails else 0)
PY
