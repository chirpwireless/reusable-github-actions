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

gate 1 "the stop names the address" fwdelete && grep -q '^::error title=Not applied::.*fwdelete: delete hcloud_firewall.r0' "$T/log" && ok "log names it" || bad "log names it"
grep -qF 'Not applied: delete or replace outside random_id terraform_data needs the owner' "$T/summary" && ok "summary says who decides" || bad "summary says who decides"
gate 0 "addresses in the log" update && grep -qF 'update: update kubectl_manifest.r0' "$T/log" && ok "log lists the change" || bad "log lists the change"

# weaker.py: updates of admission policies, on plans shaped as the kubectl provider writes them
W=.github/actions/terragrunt-gate/weaker.py
cat > "$T/plan.py" <<'PY'
# plan.py <out> <case>: one update of a policy or binding, before and after
import copy, json, sys
P = {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy", "metadata": {"name": "p"},
     "spec": {"failurePolicy": "Fail", "matchConstraints": {"resourceRules": [{"resources": ["pods"]}]},
              "variables": [{"name": "t", "expression": "{'a': '${x} %{y}'}"}],
              "validations": [{"expression": "a\\d"}, {"expression": "b"}]}}
B = {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding", "metadata": {"name": "p"},
     "spec": {"policyName": "p", "validationActions": ["Deny", "Audit"], "paramRef": {"name": "t"},
              "matchResources": {"namespaceSelector": {"matchExpressions": [{"operator": "NotIn", "values": ["kube-system"]}]}}}}
C = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "eso-path-table"}, "data": {"ns.prod": "a", "ns.idp": "b", "crown-paths": "k/zitadel,k/x", "claimed-paths": "k/x,k/y"}}
out, case = sys.argv[1:]
b = copy.deepcopy(B if case.startswith("b-") else C if case.startswith("c-") else P)
s = b.get("spec")
if case == "c-claimed-first": b["data"]["claimed-paths"] = ""
if case in ("b-stronger",): s["validationActions"] = ["Warn", "Audit"]
if case == "ignore-default": del s["failurePolicy"]
if case == "ignore-null": s["failurePolicy"] = None
if case == "b-evidence": s["validationActions"] = ["Warn", "Audit"]
a = copy.deepcopy(b); s = a.get("spec")
live, extra = "f1", {}
if case == "text": s["validations"][0]["expression"] = "c"
if case == "table": s["variables"][0]["expression"] = "{'a': 'z'}"
if case == "more": s["validations"].append({"expression": "c"})
if case == "fewer": s["validations"].pop()
if case in ("ignore", "ignore-default", "ignore-null"): s["failurePolicy"] = "Ignore"
if case == "constraints": s["matchConstraints"]["resourceRules"][0]["resources"] = ["pods/exec"]
if case == "conditions": s["matchConditions"] = [{"name": "x", "expression": "false"}]
if case == "paramkind": s["paramKind"] = {"kind": "ConfigMap"}
if case == "b-warn": s["validationActions"] = ["Warn", "Audit"]
if case == "b-stronger": s["validationActions"] = ["Deny", "Audit"]
if case == "b-exempt": s["matchResources"]["namespaceSelector"]["matchExpressions"][0]["values"].append("prod")
if case == "b-noaudit": s["validationActions"] = ["Deny"]
if case == "b-evidence": s["validationActions"] = ["Warn"]
if case == "b-label": a["metadata"]["labels"] = {"x": "y"}
if case == "b-param": s["paramRef"]["name"] = "u"
if case == "b-policy": s["policyName"] = "q"
if case == "c-row": a["data"]["ns.prod"] = "a,z"
if case == "c-new-row": a["data"]["ns.new"] = "a"
if case == "c-crown": a["data"]["crown-paths"] = "k/x"
if case == "c-reader": a["data"]["crown-readers"] = "prod/x:k/zitadel"
if case == "c-no-crown": del a["data"]["crown-paths"]
if case == "c-claimed-more": a["data"].update({"ns.prod": "a,k/z", "claimed-paths": "k/x,k/y,k/z"})
if case == "c-claimed-first": a["data"].update({"ns.prod": "k/", "claimed-paths": "k/x"})
if case == "c-claimed-less": a["data"]["claimed-paths"] = "k/x"
if case == "c-no-data": del a["data"]
if case == "c-immutable": a["immutable"] = True
if case == "drift": s["validations"][0]["expression"] = "c"; live = "f2"
if case == "drift-only": live = "f2"
if case == "other-kind": a["kind"] = b["kind"] = "ClusterRole"; a["rules"] = []
if case == "renamed": a["metadata"]["name"] = "q"
actions = ["create"] if case == "create" else ["no-op"] if case == "noop" else ["update"]
before = {"yaml_body": json.dumps(b), "yaml_incluster": "f1", "live_manifest_incluster": live}
after = {"yaml_body": json.dumps(a)}
if case == "unknown": del after["yaml_body"]
if case == "ignored-field": after["ignore_fields"] = ["spec"]
if case == "no-fingerprint": del before["yaml_incluster"], before["live_manifest_incluster"]
if case == "broken": after["yaml_body"] = "a: [b"
json.dump({"resource_changes": [{"address": 'kubectl_manifest.r["p"]', "type": "kubectl_manifest", "change": {"actions": actions, "before": before, "after": after}}]}, open(out, "w"))
PY
# weaker <expected rc> <case> <text in the log>
weaker() { mkdir -p "$T/w-$2"; python3 -I "$T/plan.py" "$T/w-$2/plan.json" "$2"; : > "$T/summary"
  (cd "$T" && GITHUB_STEP_SUMMARY="$T/summary" python3 -I "$OLDPWD/$W" "w-$2" > "$T/log" 2>&1); local rc=$?
  if [ "$rc" = "$1" ] && { [ -n "$3" ] || [ ! -s "$T/log" ]; } && grep -qF -- "$3" <<<"$(cat "$T/log")"; then ok "weaker: $2"; else bad "weaker: $2: rc $rc, want $1 with '$3'"; sed 's/^/     /' "$T/log"; fi; }
if command -v terraform > /dev/null; then
  weaker 0 noop ""
  weaker 0 same-text ""
  weaker 0 text "the text of the check changes"
  weaker 0 table "the text of the check changes"
  weaker 0 more "the text of the check changes"
  weaker 0 b-stronger "the binding changes, actions Warn+Audit -> Deny+Audit"
  weaker 0 b-label "the binding changes"
  weaker 0 c-row "rows change: ns.prod"
  weaker 0 c-new-row "rows change: ns.new"
  weaker 0 c-claimed-more "rows change: claimed-paths, ns.prod"
  weaker 0 c-claimed-first "rows change: claimed-paths, ns.prod"
  weaker 1 c-crown "row crown-paths changes"
  weaker 1 c-reader "row crown-readers changes"
  weaker 1 c-no-crown "row crown-paths changes"
  weaker 1 c-claimed-less "row claimed-paths loses a path"
  weaker 1 c-no-data "loses all its rows"
  weaker 1 c-immutable "changes outside the rows"
  weaker 1 fewer "has fewer validations"
  weaker 1 ignore "failurePolicy is no longer Fail"
  weaker 1 ignore-default "failurePolicy is no longer Fail"
  weaker 1 ignore-null "failurePolicy is no longer Fail"
  weaker 1 b-noaudit "is no longer in the audit log"
  weaker 1 b-evidence "is no longer in the audit log"
  weaker 1 ignored-field "ignore_fields changes"
  weaker 1 no-fingerprint "cannot be checked"
  weaker 1 constraints "matchConstraints changes"
  weaker 1 conditions "matchConditions changes"
  weaker 1 paramkind "paramKind changes"
  weaker 1 b-warn "no longer denies"
  weaker 1 b-exempt "matchResources changes"
  weaker 1 b-param "paramRef changes"
  weaker 1 b-policy "policyName changes"
  weaker 1 drift "was changed in the cluster by hand"
  weaker 1 drift-only "was changed in the cluster by hand"
  weaker 1 create "is not an update of a manifest"
  weaker 1 other-kind "ClusterRole is not a kind this check knows"
  weaker 1 renamed "it becomes another object"
  weaker 1 unknown "cannot be checked"
  weaker 1 broken "the manifest cannot be read"

else
  bad "weaker: terraform is not installed"
fi

python3 - <<'PY' && ok "the apply workflow checks both plans and refuses prod without the check" || bad "wiring of weaker.py"
import yaml
job = yaml.safe_load(open(".github/workflows/apply-terragrunt.yml"))["jobs"]["apply"]
assert job["if"] == """contains(fromJSON('["push", "workflow_dispatch", "workflow_run"]'), github.event_name) && github.ref == 'refs/heads/main'"""
assert job["concurrency"]["group"] == "apply-terragrunt-${{ github.repository }}-${{ inputs.runner_group }}"
steps = {s.get("name"): s for s in job["steps"]}
install = yaml.safe_load(open(".github/actions/terragrunt-gate/action.yaml"))["runs"]["steps"][0]["run"]
assert all(f in install for f in ('"$RUNNER_TEMP/gate.py"', '"$RUNNER_TEMP/weaker.py"'))
for name, unit in (("Stop on a delete or replace of anything but the allowed types, before anything is applied", "$UNITS"),
                   ("Apply in the listed order (dependencies first), each on a fresh plan through the same gate", '"$u"')):
    s = steps[name]
    assert '[ "$STOP_ON_WEAKER" != true ] || python3 -I "$RUNNER_TEMP/weaker.py" %s\n' % unit in s["run"], name
    assert s["env"]["STOP_ON_WEAKER"] == "${{ inputs.stop_on_weaker_policy }}"
run = steps["Apply in the listed order (dependencies first), each on a fresh plan through the same gate"]["run"]
assert run.index("weaker.py") < run.index("terragrunt apply") < run.index("::notice title=Applied::")
PY
python3 -c '
import yaml
steps = yaml.safe_load(open(".github/workflows/apply-terragrunt.yml"))["jobs"]["apply"]["steps"]
print(next(s["run"] for s in steps if s.get("name") == "The listed units"), end="")
' > "$T/units.sh"
python3 -c '
import yaml
steps = yaml.safe_load(open(".github/workflows/apply-terragrunt.yml"))["jobs"]["apply"]["steps"]
print(next(s["run"] for s in steps if str(s.get("name")).startswith("Apply in the listed order")), end="")
' > "$T/apply.sh"
# the apply step on ready plans: terragrunt only copies the plan and notes the apply
mkdir -p "$T/bin"; printf '#!/bin/sh\ncase $1 in show) cat plan.src ;; apply) [ -z "$APPLY_FAILS" ] || exit 1; echo "$PWD" >> "$APPLIED" ;; esac\n' > "$T/bin/terragrunt"; chmod +x "$T/bin/terragrunt"
cp "$G" "$T/gate.py"; cp "$W" "$T/weaker.py"
apply() { local u; for u in "$@"; do python3 -I "$T/plan.py" "$T/plan.json" "$u"; mkdir -p "$T/a-$u"; mv "$T/plan.json" "$T/a-$u/plan.src"; done; : > "$T/applied"
  (cd "$T" && PATH="$T/bin:$PATH" APPLIED="$T/applied" RUNNER_TEMP="$T" UNITS="$(printf 'a-%s\n' "$@")" ALLOWED= STOP_ON_WEAKER=true GITHUB_SHA=abc GITHUB_STEP_SUMMARY=/dev/null bash "$T/apply.sh" > "$T/log" 2>&1); }
if apply noop text && grep -qxF '::notice title=Applied::abc a-text: kubectl_manifest.r["p"]' "$T/log" && [ "$(grep -c '::notice' "$T/log")" = 1 ] && [ "$(wc -l < "$T/applied")" = 1 ]; then ok "apply: only the changed unit is applied and named"; else bad "apply notice"; cat "$T/log"; fi
APPLY_FAILS=1 apply text && bad "a failed apply: green" || { ! grep -q 'title=Applied' "$T/log" && ok "apply: a failed apply is not called applied" || { bad "failed apply"; cat "$T/log"; }; }
python3 -c '
import yaml
steps = yaml.safe_load(open(".github/workflows/apply-terragrunt.yml"))["jobs"]["apply"]["steps"]
print(next(s["run"] for s in steps if s.get("id") == "changed"), end="")
' > "$T/changed.sh"
changed() { : > "$T/out"; (cd "$T" && RUNNER_TEMP="$T" UNITS="$1" ALLOWED= STOP_ON_WEAKER=true GITHUB_SHA=abc GITHUB_OUTPUT="$T/out" GITHUB_STEP_SUMMARY=/dev/null bash "$T/changed.sh" > "$T/log" 2>&1); }
changed "noop empty" && grep -qxF '::notice title=Nothing to apply::abc' "$T/log" && grep -qx 'any=false' "$T/out" && ok "an empty plan leaves its own mark" || { bad "empty plan mark"; cat "$T/log"; }
changed "noop w-text" && ! grep -q 'Nothing to apply' "$T/log" && grep -qx 'any=true' "$T/out" && ok "a plan with changes has no such mark" || { bad "changed plan"; cat "$T/log"; }
apply b-warn text && bad "apply went past a weaker binding" || { [ ! -s "$T/applied" ] && grep -q '^::error title=Not applied::.*a-b-warn: kubectl_manifest.r\["p"\] no longer denies' "$T/log" && ok "apply: a weaker binding stops it with the name" || { bad "apply stop"; cat "$T/log"; }; }
units() { (cd "$T" && mkdir -p u && touch u/terragrunt.hcl && UNITS=u KUBE_CONTEXT=$1 STOP_ON_WEAKER=$2 RUNNER_GROUP=$3 GITHUB_SHA=x GITHUB_OUTPUT=/dev/null GITHUB_STEP_SUMMARY=/dev/null bash "$T/units.sh" > "$T/log" 2>&1); }
units admin@hetzner-k3s-prod false hetzner-k8s-apply && bad "prod without the check" || ok "prod without the check is refused"
units admin@hetzner-k3s-prod-fsn1 false hetzner-k8s-apply && bad "a renamed prod context without the check" || ok "a renamed prod context without the check is refused"
units admin@anything false Hetzner-k8s-apply-PROD && bad "the prod runners without the check" || ok "the prod runners without the check are refused"
units admin@hetzner-k3s-prod true hetzner-k8s-apply-prod && units admin@hetzner-k3s-dev false hetzner-k8s-apply && ok "prod with the check and dev pass" || { bad "units step"; cat "$T/log"; }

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
