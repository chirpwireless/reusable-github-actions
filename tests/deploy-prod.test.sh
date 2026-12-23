#!/usr/bin/env bash
# Runs the environment step of deploy-prod.yml on allowed and refused inputs; run from the repository root.
set -uo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
python3 -c '
import yaml
wf = yaml.safe_load(open(".github/workflows/deploy-prod.yml"))
print(wf["jobs"]["environments"]["steps"][0]["run"], end="")
' > "$T/step.sh" || { echo "FAIL the environment step is not found"; exit 1; }

# envs <expect list|fail> <name> <prod_environments> [VAR=value...]
envs() { local want=$1 name=$2 list=$3; shift 3; : > "$T/out"
  env -i PATH=/usr/bin:/bin ENVIRONMENTS="$list" EVENT=push REF=refs/heads/main GITHUB_OUTPUT="$T/out" "$@" \
    bash "$T/step.sh" > "$T/log" 2>&1
  local rc=$?
  if [ "$want" = fail ]; then
    [ $rc -ne 0 ] && ! grep -q '^list=' "$T/out" && ok "refused: $name" || { bad "$name (rc $rc)"; cat "$T/log"; }
  else
    [ $rc -eq 0 ] && grep -qxF "list=$want" "$T/out" && ok "$name" || { bad "$name (rc $rc)"; cat "$T/out" "$T/log"; }
  fi; }

envs '["prod","kiloiot-prod"]' "both brands" "prod kiloiot-prod"
envs '["kiloiot-prod"]' "one brand" "kiloiot-prod"
envs '["fleet-prod"]' "fleet" "fleet-prod"
envs '["prod","kiloiot-prod"]' "extra spaces" "  prod   kiloiot-prod "
envs fail "empty" ""
envs fail "a dev environment" "prod dev"
envs fail "staging" "staging"
envs fail "a listed environment twice" "prod prod"
envs fail "upper case" "PROD"
envs fail "a quote inside" 'prod" ,"dev'
envs fail "a pull request" "prod" EVENT=pull_request
envs fail "a push to develop" "prod" REF=refs/heads/develop
envs fail "a manual run" "prod" EVENT=workflow_dispatch

# A permission the caller does not grant refuses the whole Build of every service before it starts.
python3 - <<'EOF' && ok "the caller grants the permissions, pin_images is off by default and passed on" || bad "wiring"
import yaml
w = yaml.safe_load(open(".github/workflows/deploy-prod.yml"))
j = w["jobs"]
assert "permissions" not in w and "permissions" not in j["deploy"] and j["environments"]["permissions"] == {}
assert w[True]["workflow_call"]["inputs"]["pin_images"]["default"] is False
assert j["deploy"]["with"]["pin_images"] == "${{ inputs.pin_images }}"
EOF

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
