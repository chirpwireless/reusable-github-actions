#!/usr/bin/env bash
# Runs the "Export the additional versions" step of deploy-helmfile.yml on good and bad input; run from the repository root.
set -uo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
python3 -c '
import sys, yaml
steps = yaml.safe_load(open(".github/workflows/deploy-helmfile.yml"))["jobs"]["deploy"]["steps"]
print(next(s["run"] for s in steps if s.get("name") == "Export the additional versions"), end="")
' > "$T/step.sh" || { echo "FAIL the step is not found"; exit 1; }
step() { : > "$T/env"; EXTRA_ENV=$1 GITHUB_ENV=$T/env bash -e "$T/step.sh" > /dev/null 2>&1; }

step '' && [ ! -s "$T/env" ] && ok "empty: nothing exported" || bad "empty"
step $'VERSION_BRIDGE=c-0123456789abcdef\nVERSION_X=2026.1.1-abc1234' && [ "$(wc -l < "$T/env")" -eq 2 ] && ok "two lines exported" || bad "good lines"
for v in $'VERSION_A=x\nBASH_ENV=/tmp/x' $'VERSION_A=x\r' 'VERSION_A=$(id)' 'PATH=/tmp' 'VERSION_A=a b' 'VERSION_A<<EOF'; do
  step "$v" && bad "exported: $(printf '%q' "$v")" || { [ ! -s "$T/env" ] && ok "refused: $(printf '%q' "$v")" || bad "partly exported: $v"; }
done
# --- a re-run of the deploy job alone skips the gate: the job itself holds the push rules
WF=${WF:-.github/workflows/deploy-helmfile.yml}
python3 - "$WF" > "$T/ifs" <<'PY'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
print(jobs["deploy"]["if"]); print(jobs["starter"]["if"])
PY
{ read -r dif; read -r sif; } < "$T/ifs"
case "$dif" in *"github.event_name != 'push' || github.actor == github.triggering_actor"*) ok "deploy job: a merge runs only for the merger's own run" ;; *) bad "deploy job if: $dif" ;; esac
case "$sif" in *"github.event_name == 'push' && github.actor != github.triggering_actor"*) ok "starter: someone else's run of a merge is red" ;; *) bad "starter if: $sif" ;; esac
python3 - "$WF" > "$T/prodstep.sh" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["deploy"]["steps"]
print(next(s["run"] for s in steps if s.get("name") == "Production deploys only commits and images from the main branch"), end="")
PY
G=$T/git; git init -q "$G" && git -C "$G" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one \
  && git -C "$G" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
old=$(git -C "$G" rev-parse HEAD~1); tip=$(git -C "$G" rev-parse HEAD)
git -C "$G" update-ref refs/remotes/origin/main "$tip"
pstep() { local at=$1; shift; git -C "$G" checkout -q --detach "$at"; (cd "$G" && env "$@" sh "$T/prodstep.sh") > "$T/plog" 2>&1; }
pstep "$tip" EVENT=push VERSION="1.2.3-${tip:0:7}" && ok "a merge at the tip of main deploys" || { bad "merge at tip"; cat "$T/plog"; }
pstep "$old" EVENT=push VERSION="1.2.3-${old:0:7}" && { bad "a re-run of an older merge deployed"; cat "$T/plog"; } || ok "refused: a re-run of a merge main has moved past"
pstep "$old" EVENT=workflow_dispatch VERSION="1.2.3-${old:0:7}" && ok "a manual deploy of an older commit (rollback) still deploys" || { bad "rollback"; cat "$T/plog"; }
# --- an older build of a branch that ended last does not replace a newer one on dev: the newer one is deployed
python3 - "$WF" > "$T/newest.sh" <<'PY'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
fetch, deploy = jobs["fetch_version"], jobs["deploy"]
step = next(s for s in fetch["steps"] if s.get("id") == "newest")
assert step["if"] == "${{ needs.gate.outputs.prod != 'true' && github.event_name == 'workflow_run' }}", step["if"]
assert fetch["outputs"]["ref"] == "${{steps.newest.outputs.ref}}"
# the found commit goes to the version, the digests and the checkout, and never on prod
found = "${{ needs.gate.outputs.prod != 'true' && steps.newest.outputs.ref || inputs.version }}"
assert [s["with"]["git-ref"] for s in fetch["steps"] if "git-ref" in s.get("with", {})] == [found, found]
assert deploy["steps"][0]["with"]["ref"] == "${{ needs.gate.outputs.prod != 'true' && needs.fetch_version.outputs.ref || inputs.version }}"
print(step["run"], end="")
PY
[ -s "$T/newest.sh" ] && ok "newest: wired to the version, the digests and the checkout" || bad "newest: wiring"
mkdir -p "$T/ghbin" "$T/api"
# gh prints the answer after -q: "compare", "suite" and one file per commit; a missing file is a failed call
cat > "$T/ghbin/gh" <<'SH'
#!/bin/sh
for a in "$@"; do case $a in
  */compare/*) exec cat "$API/compare" ;;
  */check-suites/7/check-runs*) exec cat "$API/suite" ;;
  */commits/*/check-runs*) c=${a#*/commits/}; echo "$c" >> "$API/asked"; exec cat "$API/${c%%/*}" ;;
esac; done; exit 1
SH
chmod +x "$T/ghbin/gh"
# run <id> <name> <conclusion or null> <suite>
run() { local c=null; [ "$3" = null ] || c="\"$3\""; printf '{"id":%s,"name":"%s","conclusion":%s,"suite":%s}\n' "$1" "$2" "$c" "$4"; }
built() { run 1 chirp:version success "${2:-20}"; run 2 "build / build" "$1" 20; run 3 "build / publish-release" skipped 20; run 4 "deploy / x" failure 30; }
newest() { : > "$T/out"; (cd "$T" && PATH="$T/ghbin:$PATH" API=$T/api REPO=o/r BRANCH=dev SUITE=${S-7} SHA=aaaaaaa VERSION=${V:-aaaaaaa} GITHUB_OUTPUT=$T/out bash "$T/newest.sh" > "$T/nlog" 2>&1); }
is() { if newest && [ "$(cat "$T/out")" = "$1" ] && grep -qF -- "$3" <<<"$(cat "$T/nlog") "; then ok "newest: $2"; else bad "newest: $2"; cat "$T/out" "$T/nlog"; fi; }
A=$T/api; { run 1 chirp:version success 7; run 2 "build / build" success 7; run 3 "build / publish-release" skipped 7; } > "$A/suite"
: > "$A/compare"; is "" "the last commit of the branch" ""
echo 'bbbbbbb aaaaaaa' > "$A/compare"; built success > "$A/bbbbbbb"; is "ref=bbbbbbb" "a newer build is ready" "bbbbbbb instead of aaaaaaa"
built null > "$A/bbbbbbb"; is "" "the newer build still runs" ""
built failure > "$A/bbbbbbb"; is "" "the newer build failed" ""
{ built failure; run 9 "build / build" success 20; } > "$A/bbbbbbb"; is "ref=bbbbbbb" "the newer build passed on a second attempt" "instead of"
built success 40 > "$A/bbbbbbb"; is "ref=bbbbbbb" "the version stands in the suite of another workflow" "instead of"
built failure 40 > "$A/bbbbbbb"; is "" "the same, and the build failed" ""
{ run 1 chirp:version success 40; run 5 guards success 40; } > "$A/bbbbbbb"; is "" "only another workflow of the newer commit has ended" ""
: > "$A/bbbbbbb"; is "" "the newer commit has no build yet" ""
# f1 came with the merge bbbbbbb and was built by its pull request: it is not a state of the branch
printf 'f1f1f1f 0000000\nbbbbbbb aaaaaaa\n' > "$A/compare"; built success > "$A/f1f1f1f"; : > "$A/asked"; is "" "a build of a merged branch does not count" ""
grep -q f1f1f1f "$A/asked" && bad "newest: a merged branch was asked for" || ok "newest: only the merges of the branch are read"
printf 'bbbbbbb aaaaaaa\nccccccc bbbbbbb\n' > "$A/compare"; : > "$A/ccccccc"; built success > "$A/bbbbbbb"; is "ref=bbbbbbb" "the middle one of three is ready" "bbbbbbb instead of"
echo 'bbbbbbb 0ld0ld0' > "$A/compare"; : > "$A/bbbbbbb"; built success > "$A/0ld0ld0"; is "" "a commit from before the build is never taken" ""
echo 'bbbbbbb aaaaaaa' > "$A/compare"; rm "$A/bbbbbbb"; is "" "the builds cannot be read: deployed with a warning" "::warning::"
S='' is "" "no check suite: deployed with a warning" "::warning::"
V=main is "" "another version than the commit of the build" "::warning::"
rm "$A/compare"; is "" "the branch cannot be read: deployed with a warning" "::warning::"
# --- the deploy gate (render_policy_cmd): source before any helmfile call, then the render of the apply, then apply
python3 -c '
import yaml
steps = yaml.safe_load(open(".github/workflows/deploy-helmfile.yml"))["jobs"]["deploy"]["steps"]
print(next(s["run"] for s in steps if s.get("name") == "Deploy using helmfile"), end="")
' | sed 's/\${{ *inputs\.deploy_dir *}}/deploy/; s/\${{ *inputs\.namespace || inputs\.environment *}}/ns1/g; s/\${{ *inputs\.environment *}}/dev/g' > "$T/deploystep.sh"
R=$T/repo; mkdir -p "$R/deploy" "$R/scripts" "$T/bin"
# The fake helmfile logs its arguments and a digest of its environment; template prints a render unique to the run.
cat > "$T/bin/helmfile" <<'SH'
#!/bin/sh
echo "helmfile $* env=$(env | grep -v '^_=' | LC_ALL=C sort | cksum | cut -d' ' -f1) cwd=${PWD##*/}" >> "$CALLS"
case " $* " in *" template "*) echo "kind: Render"; echo "id: $RENDER_ID" ;; esac
exit 0
SH
cat > "$T/bin/renderer" <<'SH'
#!/bin/sh
echo "renderer $*" >> "$CALLS"
in=$(cat)
[ "$1" = --check ] || { printf '%s\n' "$in"; exit 0; }
SH
cat > "$R/scripts/gate" <<'SH'
#!/bin/sh
case $1 in
source) echo "gate source cwd=${PWD##*/} env=$RENDER_POLICY_ENVIRONMENT ns=$RENDER_POLICY_NAMESPACE dir=$RENDER_POLICY_DEPLOY_DIR" >> "$CALLS"; [ -z "$GATE_SOURCE_FAILS" ] ;;
render) in=$(cat); echo "gate render $(printf '%s' "$in" | tr '\n' ' ')" >> "$CALLS"; [ -z "$GATE_RENDER_FAILS" ] ;;
*) exit 2 ;;
esac
SH
chmod +x "$T/bin/helmfile" "$T/bin/renderer" "$R/scripts/gate"
echo 'exit 0' > "$R/scripts/not-exec"; chmod -x "$R/scripts/not-exec"
gstep() { : > "$T/calls"; (cd "$R" && env -u GATE_SOURCE_FAILS -u GATE_RENDER_FAILS "$@" PATH="$T/bin:$PATH" CALLS="$T/calls" RUNNER_TEMP="$T" \
  RENDER_POLICY_ENVIRONMENT=dev RENDER_POLICY_NAMESPACE=ns1 RENDER_POLICY_DEPLOY_DIR=deploy bash -e "$T/deploystep.sh") > "$T/glog" 2>&1; }
calls() { sed -E 's/ env=[0-9]+//' "$T/calls" | tr '\n' '|'; }
id=render-$RANDOM$RANDOM

gstep PIN_IMAGES=false RENDER_POLICY_CMD= RENDER_ID=$id \
  && [ "$(calls)" = "helmfile -e dev -n ns1 apply cwd=deploy|" ] && ok "gate unset: a plain apply, nothing else" || { bad "gate unset"; cat "$T/calls" "$T/glog"; }
gstep PIN_IMAGES=false RENDER_POLICY_CMD=scripts/gate RENDER_ID=$id \
  && [ "$(calls)" = "gate source cwd=repo env=dev ns=ns1 dir=deploy|helmfile -e dev -n ns1 template cwd=deploy|gate render kind: Render id: $id|helmfile -e dev -n ns1 apply cwd=deploy|" ] \
  && ok "gate set: source, template, the gate on that render, then apply" || { bad "gate set"; cat "$T/calls" "$T/glog"; }
envs=$(sed -n 's/^helmfile .* env=\([0-9]*\) .*/\1/p' "$T/calls" | sort -u | wc -l)
[ "$envs" -eq 1 ] && ok "gate set: template and apply see the same environment" || bad "gate set: template and apply environments differ"
gstep PIN_IMAGES=false RENDER_POLICY_CMD=scripts/gate GATE_SOURCE_FAILS=1 RENDER_ID=$id; rc=$?
[ $rc -ne 0 ] && ! grep -q '^helmfile' "$T/calls" && grep -q 'refused the source' "$T/glog" && ok "gate: a refused source stops before any helmfile call" || { bad "gate source refusal"; cat "$T/calls"; }
gstep PIN_IMAGES=false RENDER_POLICY_CMD=scripts/gate GATE_RENDER_FAILS=1 RENDER_ID=$id; rc=$?
[ $rc -ne 0 ] && ! grep -q 'helmfile.* apply' "$T/calls" && grep -q 'refused the render' "$T/glog" && ok "gate: a refused render stops before apply" || { bad "gate render refusal"; cat "$T/calls"; }
gstep PIN_IMAGES=true IMAGE_PINS_RENDERER=$T/bin/renderer RENDER_POLICY_CMD=scripts/gate RENDER_ID=$id \
  && [ "$(calls)" = "gate source cwd=repo env=dev ns=ns1 dir=deploy|helmfile -e dev -n ns1 template --post-renderer $T/bin/renderer cwd=deploy|renderer --check|gate render kind: Render id: $id|helmfile -e dev -n ns1 apply --post-renderer $T/bin/renderer cwd=deploy|" ] \
  && ok "gate with pinned images: the gate reads the pinned render, apply keeps the renderer" || { bad "gate pinned"; cat "$T/calls" "$T/glog"; }
gstep PIN_IMAGES=true IMAGE_PINS_RENDERER=$T/bin/renderer RENDER_POLICY_CMD=scripts/gate GATE_RENDER_FAILS=1 RENDER_ID=$id; rc=$?
[ $rc -ne 0 ] && ! grep -q 'helmfile.* apply' "$T/calls" && ok "gate with pinned images: a refused render stops before apply" || bad "gate pinned refusal"
for p in ../repo/scripts/gate /bin/true scripts/../scripts/gate ./scripts/gate 'scripts/gate source' 'scripts/$(id)' scripts/missing scripts/not-exec $'scripts/gate\nx'; do
  gstep PIN_IMAGES=false RENDER_POLICY_CMD="$p" RENDER_ID=$id && bad "gate path accepted: $(printf '%q' "$p")" \
    || { [ ! -s "$T/calls" ] && ok "gate path refused before anything runs: $(printf '%q' "$p")" || bad "gate path partly ran: $p"; }
done
python3 - <<'PY' && ok "wiring: the input is optional and empty by default, reaches the step through env only" || bad "wiring of render_policy_cmd"
import yaml
w = yaml.safe_load(open(".github/workflows/deploy-helmfile.yml"))
i = w[True]["workflow_call"]["inputs"]["render_policy_cmd"]
assert i["type"] == "string" and i["default"] == "" and not i.get("required", False)
step = next(s for s in w["jobs"]["deploy"]["steps"] if s.get("name") == "Deploy using helmfile")
assert step["env"]["RENDER_POLICY_CMD"] == "${{ inputs.render_policy_cmd }}"
assert "render_policy_cmd" not in step["run"].replace("render_policy_cmd is not", "").replace("render_policy_cmd $RENDER", "")
run = step["run"]
assert run.index('"$policy" source') < run.index("cd ${{ inputs.deploy_dir }}")
PY

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
