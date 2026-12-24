# Reads plan.json of each unit folder given: prints and summarises every planned change by address only, exits 1 on a delete or replace
# of a type outside ALLOWED, 0 when something changes, 3 when nothing does.
import json, os, sys

allowed = set(os.environ["ALLOWED"].split())
summary, hits, changed = [], [], []
for u in sys.argv[1:]:
    p = json.load(open(os.path.join(u, "plan.json")))
    rows = [rc for rc in p.get("resource_changes") or [] if (rc.get("change") or {}).get("actions") not in (["no-op"], ["read"])]
    if rows:
        changed.append(u)
    for rc in rows:
        a = "+".join(rc["change"]["actions"])
        summary.append("%s: %s %s" % (u, a, rc["address"]))
        if "delete" in rc["change"]["actions"] and rc.get("type") not in allowed:
            hits.append("%s: %s %s" % (u, a, rc["address"]))
# the same lines go to the job log: the security on-call reads the log, the step summary is not in the API
# so for_each/count keys of the units must come from committed values, never from secrets or nonsensitive()
print("Planned changes of %s (addresses only):\n%s" % (" ".join(sys.argv[1:]), "\n".join(summary) or "none"))
with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
    f.write("Planned changes of %s (addresses only):\n%s\n" % (" ".join(sys.argv[1:]), "\n".join(summary) or "none"))
    if hits:
        f.write("Not applied: delete or replace outside %s needs the owner:\n%s\n" % (" ".join(sorted(allowed)), "\n".join(hits)))
if hits:
    print("::error title=Not applied::delete or replace outside the allowed types: " + "; ".join(hits[:20]))
    sys.exit(1)
sys.exit(0 if changed else 3)
