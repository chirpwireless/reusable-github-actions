#!/usr/bin/env bash
# Tests the gate of apply-terragrunt and plan-terragrunt on hand-made plan.json files; run from the repository root.
set -uo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
G=.github/actions/terragrunt-gate/gate.py
# unit <name> <type:actions>...: writes <name>/plan.json with one resource change per argument
unit() { local n=$1; shift; mkdir -p "$T/$n"; python3 -I - "$T/$n/plan.json" "$@" <<'PY'
import json, sys
rows = []
for i, a in enumerate(sys.argv[2:]):
    t, acts = a.split(":")
    rows.append({"address": "%s.r%d" % (t, i), "type": t, "change": {"actions": acts.split("+")}})
json.dump({"resource_changes": rows}, open(sys.argv[1], "w"))
PY
}
# gate <expected rc> <name> <units...>
gate() { local want=$1 n=$2; shift 2; : > "$T/summary"
  (cd "$T" && ALLOWED="terraform_data random_id" GITHUB_STEP_SUMMARY="$T/summary" python3 -I "$OLDPWD/$G" "$@" > "$T/log" 2>&1); local rc=$?
  if [ "$rc" = "$want" ]; then ok "$n"; else bad "$n: rc $rc, want $want"; sed 's/^/     /' "$T/log"; fi; }

unit create kubectl_manifest:create
unit noop kubectl_manifest:no-op data_x:read
unit fwreplace hcloud_firewall:delete+create
unit fwdelete hcloud_firewall:delete
unit tfdata terraform_data:delete+create random_id:delete
unit update kubectl_manifest:update
unit empty

gate 0 "create changes" create
gate 3 "no-op and read change nothing" noop
gate 3 "no resource changes" empty
gate 1 "replace of a protected type stops" fwreplace
gate 1 "delete of a protected type stops" fwdelete
gate 0 "delete or replace of an allowed type passes" tfdata
gate 0 "update changes" update
gate 1 "one stopping unit stops the list" create noop fwdelete
gate 0 "a changing unit among empty ones" noop update empty

gate 1 "the stop names the address" fwdelete && grep -qF 'fwdelete: delete hcloud_firewall.r0' "$T/log" && ok "log names it" || bad "log names it"
grep -qF 'Not applied: delete or replace outside random_id terraform_data needs the owner' "$T/summary" && ok "summary says who decides" || bad "summary says who decides"
gate 0 "addresses in the log" update && grep -qF 'update: update kubectl_manifest.r0' "$T/log" && ok "log lists the change" || bad "log lists the change"

# both workflows take the gate by a full SHA (a tag named main would win over @main), and the pinned gate is the current one
for w in apply-terragrunt plan-terragrunt; do
  pins=$(grep -oE 'actions/terragrunt-gate@[^ ]+' ".github/workflows/$w.yml")
  if [ -n "$pins" ] && ! grep -qvE '@[0-9a-f]{40}$' <<<"$pins"; then ok "$w pins the gate by SHA"; else bad "$w pins the gate by SHA: $pins"; fi
  for sha in $(sed 's/.*@//' <<<"$pins" | sort -u); do
    if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then echo "skip $w: $sha not in this clone (shallow)"; continue; fi
    git diff --quiet "$sha" -- .github/actions/terragrunt-gate && ok "$w pin carries the current gate" || bad "$w pin carries an older gate: bump the SHA"
  done
done

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
