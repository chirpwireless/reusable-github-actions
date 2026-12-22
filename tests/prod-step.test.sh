#!/usr/bin/env bash
# Runs prod-step/step.sh against a fake kubectl that keeps Jobs in a file; run from the repository root.
set -uo pipefail
ROOT=$PWD
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }

mkdir -p "$T/bin" "$T/repo/deploy/steps"
cat > "$T/bin/kubectl" <<'K'
#!/usr/bin/env bash
# FAKE_RESULT: Complete or Failed for new Jobs; FAKE_LOG: their output. Every call is recorded.
echo "$*" >> "$FAKE/calls"
[ "$1" = -n ] || exit 9
shift 2
case "$1 $2" in
  "get deployment") cat "$FAKE/deployment.json" 2>/dev/null || exit 1 ;;
  "get services") cat "$FAKE/services.json" ;;
  "get jobs") cat "$FAKE/jobs.json" ;;
  "get job") jq --arg n "$3" '.items[] | select(.metadata.name == $n)' "$FAKE/jobs.json" ;;
  "get pods") echo '{"items":[{"status":{"phase":"Running"}}]}' ;;
  "create -f") jq --arg r "${FAKE_RESULT:-Complete}" --arg now "$(date -u +%FT%TZ)" '.metadata.creationTimestamp = $now
      | .status = {completionTime: $now, conditions: [{type: $r, status: "True", reason: "BackoffLimitExceeded"}]}' > "$FAKE/new.json"
    jq --slurpfile n "$FAKE/new.json" '.items += $n' "$FAKE/jobs.json" > "$FAKE/j" && mv "$FAKE/j" "$FAKE/jobs.json" ;;
  "logs -f") printf '%s\n' "${FAKE_LOG:-step output}" ;;
  "delete job") ;;
  *) exit 9 ;;
esac
K
chmod +x "$T/bin/kubectl"

cd "$T/repo"
git init -q -b main; git config user.email t@example.com; git config user.name t
git commit -q --allow-empty -m before; OLD=$(git rev-parse --short=7 HEAD)
cat > deploy/steps/bind.json <<'J'
{"description": "Bind devices to classes", "task": "CHIRP-1", "deployment": "svc", "command": ["/usr/bin/svc", "bind"],
 "args": ["--report", "/dev/stdout"], "environments": ["dev", "prod"], "writes": true, "timeout_minutes": 5, "memory": "1Gi"}
J
jq '.writes = false | del(.memory)' deploy/steps/bind.json > deploy/steps/look.json
git add -A; git commit -qm steps; NEW=$(git rev-parse --short=7 HEAD)
git update-ref refs/remotes/origin/main HEAD

deployment() { jq -n --arg image "$1" '{metadata: {name: "svc", generation: 2, labels: {"app.kubernetes.io/instance": "svc"}},
  status: {observedGeneration: 2, replicas: 1, updatedReplicas: 1, availableReplicas: 1}, spec: {replicas: 1, template: {metadata: {labels: {app: "svc"}}, spec: {
  serviceAccountName: "svc", initContainers: [{name: "migrate"}], affinity: {x: 1},
  containers: [{name: "app", image: $image, envFrom: [{secretRef: {name: "svc"}}], ports: [{containerPort: 1}], livenessProbe: {x: 1},
                resources: {limits: {memory: "256Mi"}}}, {name: "sidecar", image: "other"}]}}}}'; }
reset() { export FAKE=$T/fake; rm -rf "$FAKE"; mkdir -p "$FAKE"; : > "$FAKE/calls"; echo '{"items":[]}' | tee "$FAKE/jobs.json" > "$FAKE/services.json"
  deployment "ghcr.io/chirpwireless/svc:2026.1222.1-$NEW" > "$FAKE/deployment.json"; unset FAKE_RESULT FAKE_LOG; git checkout -q main; }
RUN=0
step() { RUN=$((RUN+1)); : > "$T/env"; : > "$T/summary"
  env PATH="$T/bin:$PATH" STEP="${1}" MODE="$2" CODE="${3:-}" ENVIRONMENT="${ENVIRONMENT-prod}" IS_PROD="${IS_PROD-true}" ACTOR=person \
    RUN_ID=$RUN RUN_ATTEMPT=1 RUN_URL=https://run GITHUB_ENV="$T/env" GITHUB_STEP_SUMMARY="$T/summary" POLL_SECONDS=0 \
    bash "$ROOT/.github/actions/prod-step/step.sh" run > "$T/log" 2>&1; }
created() { grep -c '^-n [a-z-]* create' "$FAKE/calls"; }
code() { grep -oE 'code `[0-9a-f]{8}`' "$T/summary" | tr -d '`' | cut -d' ' -f2; }
passes() { local n=$1 before; shift; before=$(created); if step "$@" && [ "$(created)" -eq $((before + 1)) ]; then ok "$n"; else bad "$n"; cat "$T/log"; fi; }
refuses() { local n=$1 why=$2 before; shift 2; before=$(created); if step "$@"; then bad "$n: passed"; elif ! grep -q "$why" "$T/log"; then bad "$n: other reason"; cat "$T/log"; elif [ "$(created)" -ne "$before" ]; then bad "$n: a Job was created"; else ok "refused: $n"; fi; }
job() { jq ".items[-1]$1" -r "$FAKE/jobs.json"; }
is() { [ "$2" = "$3" ] && ok "$1" || bad "$1: want '$3', got '$2'"; }

reset
passes "dry run" bind dry-run
is "the dry run has no --apply" "$(job '.spec.template.spec.containers[0].args|join(" ")')" "--report /dev/stdout"
is "one container, the running image" "$(job '.spec.template.spec.containers|map(.image)|join(" ")')" "ghcr.io/chirpwireless/svc:2026.1222.1-$NEW"
is "no ports, probes, init containers" "$(job '.spec.template.spec|[has("initContainers"), has("affinity"), (.containers[0]|has("ports")), (.containers[0]|has("livenessProbe"))]|any')" false
is "secrets stay references" "$(job '.spec.template.spec.containers[0].envFrom[0].secretRef.name')" svc
is "the pod is never ready" "$(job '.spec.template.spec.readinessGates[0].conditionType')" prod-step/receives-no-traffic
is "network policies still choose it" "$(job '.spec.template.metadata.labels.app')" svc
is "memory of the step" "$(job '.spec.template.spec.containers[0].resources.limits.memory')" 1Gi
is "no retries, a deadline" "$(job '.spec|"\(.backoffLimit) \(.activeDeadlineSeconds)"')" "0 300"
is "who and from where" "$(job '.metadata.annotations|"\(.["prod-step/actor"]) \(.["prod-step/run"]) \(.["prod-step/task"])"')" "person https://run CHIRP-1"
C=$(code)
refuses "apply without the code" "code is not the one" bind apply
refuses "apply with another code" "code is not the one" bind apply 00000000
passes "apply after the dry run" bind apply "$C"
is "apply adds only --apply" "$(job '.spec.template.spec.containers[0].args|join(" ")')" "--report /dev/stdout --apply"
refuses "a second apply on the same dry run" "needs its own dry run" bind apply "$C"
sleep 1; passes "a new dry run" bind dry-run; passes "and its apply" bind apply "$C"

reset; passes "dry run before a deploy" bind dry-run; C=$(code)
git commit -q --allow-empty -m later; git update-ref refs/remotes/origin/main HEAD
deployment "ghcr.io/chirpwireless/svc:2026.1223.1-$(git rev-parse --short=7 HEAD)" > "$FAKE/deployment.json"
refuses "apply after the service was deployed anew" "code is not the one" bind apply "$C"
reset; passes "dry run before a settings change" bind dry-run; C=$(code)
jq '.spec.template.spec.containers[0].env = [{name: "X", value: "1"}]' "$FAKE/deployment.json" > "$FAKE/d" && mv "$FAKE/d" "$FAKE/deployment.json"
refuses "apply after the settings changed" "code is not the one" bind apply "$C"
reset; passes "dry run a day ago" bind dry-run; C=$(code)
jq '.items[0].status.completionTime = (now - 86500 | todate)' "$FAKE/jobs.json" > "$FAKE/j" && mv "$FAKE/j" "$FAKE/jobs.json"
refuses "apply on a dry run older than a day" "needs its own dry run" bind apply "$C"
reset; export FAKE_RESULT=Failed
step bind dry-run && bad "a failed dry run is green" || ok "a failed dry run is red"
is "a failed dry run gives no code" "$(code)" ""
C=$(job '.metadata.labels["prod-step/plan"]' | cut -c1-8); unset FAKE_RESULT
refuses "apply after a failed dry run" "needs its own dry run" bind apply "$C"
reset; passes "dry run on prod" bind dry-run; C=$(code)
ENVIRONMENT=dev IS_PROD=false refuses "a prod code on dev" "code is not the one" bind apply "$C"

reset; passes "a reading step" look dry-run; is "a reading step gives no code" "$(code)" ""
refuses "apply of a reading step" "only reads" look apply x
refuses "a step that is not there" "steps here: bind look" nothing dry-run
refuses "a path instead of a name" "a step name is" ../../etc dry-run
refuses "an unknown mode" "mode is" bind delete
ENVIRONMENT=kiloiot-prod refuses "an environment the step does not name" "not meant for" bind dry-run
ENVIRONMENT=kube-system refuses "an unknown environment" "unknown environment" bind dry-run

reset; deployment "ghcr.io/chirpwireless/svc:2026.1.1-$OLD" > "$FAKE/deployment.json"
refuses "a service without the step yet" "deploy the service first" bind dry-run
deployment "docker.io/evil:1" > "$FAKE/deployment.json"; refuses "a foreign image" "cannot tell the commit" bind dry-run
rm "$FAKE/deployment.json"; refuses "no deployment" "cannot read deployment" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"headless"},"spec":{"publishNotReadyAddresses":true,"selector":{"app":"svc"}}}]}' > "$FAKE/services.json"
refuses "a service that sends traffic to pods not ready" "headless" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"step-x","labels":{"prod-step/name":"x"}},"status":{"active":1}}]}' > "$FAKE/jobs.json"
refuses "a step while another runs" "another step of svc is running: step-x" bind dry-run

change() { jq "$1" "$FAKE/deployment.json" > "$FAKE/d" && mv "$FAKE/d" "$FAKE/deployment.json"; }
reset; change '.metadata.generation = 3'; refuses "a deploy that has just started" "is being deployed" bind dry-run
reset; change '.status.updatedReplicas = 0'; refuses "a deploy in the middle" "is being deployed" bind dry-run
reset; change '.status.replicas = 2'; refuses "old pods not gone yet" "is being deployed" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"svc-migrate","labels":{}},"status":{"active":1}}]}' > "$FAKE/migrating.json"
sed -i 's|  "get jobs") |  "get jobs") [[ "$*" != *app.kubernetes.io/instance* \|\| ! -f "$FAKE/migrating.json" ]] \|\| { cat "$FAKE/migrating.json"; exit; }; |' "$T/bin/kubectl"
refuses "migrations of a deploy" "its job runs: svc-migrate" bind dry-run
reset; passes "dry run before the description changed" bind dry-run; C=$(code)
git checkout -q -B edit main; jq '.description = "Another description"' deploy/steps/bind.json > x && mv x deploy/steps/bind.json; git commit -qam text
change ".spec.template.spec.containers[0].image = \"ghcr.io/chirpwireless/svc:2026.1.1-$(git rev-parse --short=7 HEAD)\""; git update-ref refs/remotes/origin/main HEAD
refuses "apply after any change of the file" "code is not the one" bind apply "$C"; git checkout -q main; git update-ref refs/remotes/origin/main main

reset; export FAKE_LOG='bound=12 id=8f14e45f-ceea-467f-a0e6-1b2c3d4e5f60 anna.b@example.co.uk +49 170 1234567 eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjF9.abc_d-e postgres://svc:pa55@db:5432/x token=abc123 {"password":"p w"} Bearer abcdefgh1234 2026-12-22T12:00:00Z'
passes "output with people's data" bind dry-run
is "it is cut, counters and ids stay" "$(grep '^bound=' "$T/log")" 'bound=12 id=8f14e45f-ceea-467f-a0e6-1b2c3d4e5f60 [email] [phone] [token] postgres://[credentials]@db:5432/x token=[hidden] {"password":"[hidden] w"} Bearer [token] 2026-12-22T12:00:00Z'

reset; git checkout -q -b side; jq '.args = ["--all"]' deploy/steps/bind.json > x && mv x deploy/steps/bind.json; git commit -qam side
refuses "a branch on prod" "only from main" bind dry-run
deployment "ghcr.io/chirpwireless/svc:2026.1.1-$(git rev-parse --short=7 HEAD)-side" > "$FAKE/deployment.json"
ENVIRONMENT=dev IS_PROD=false passes "a branch on dev" bind dry-run
git update-ref refs/remotes/origin/main HEAD; git checkout -q main
refuses "an old run after the step changed on main" "changed on main" bind dry-run
git update-ref refs/remotes/origin/main main

edit() { reset; git checkout -q -B edit main; jq "$2" deploy/steps/bind.json > x && mv x deploy/steps/bind.json; git commit -qam edit
  deployment "ghcr.io/chirpwireless/svc:2026.1.1-$(git rev-parse --short=7 HEAD)" > "$FAKE/deployment.json"
  ENVIRONMENT=dev IS_PROD=false refuses "$1" "$3" bind dry-run; }
edit "--apply in the arguments" '.args += ["--apply"]' "names a flag that writes"
edit "-apply=true in the command" '.command += ["-apply=true"]' "names a flag that writes"
edit "another flag that writes" '.args += ["--delete"]' "names a flag that writes"
edit "a dry run switched off" '.args += ["--dry-run=false"]' "names a flag that writes"
edit "a shell" '.command = ["/bin/sh", "-c", "x"]' "starts a shell"
edit "env as a wrapper" '.command = ["/usr/bin/env", "sh"]' "starts a shell"
edit "a command without a path" '.command = ["svc"]' "full path"
edit "an unknown key" '.image = "x"' "unknown keys"
edit "no task" 'del(.task)' "needs the task"
edit "writes as a string" '.writes = "false"' "needs writes"
edit "two hours" '.timeout_minutes = 120' "timeout_minutes"
edit "too much memory" '.memory = "64Gi"' "memory outside"
edit "a number among the arguments" '.args = [1]' "list of strings"
edit "a container that is not there" '.container = "nope"' "no container nope"
reset; git checkout -q -B edit main; echo '{' > deploy/steps/bind.json; git commit -qam broken
ENVIRONMENT=dev IS_PROD=false refuses "broken JSON" "not valid JSON" bind dry-run

reset; export FAKE_LOG='::error::from the service'; passes "output with a workflow command" bind dry-run
stop=$(grep -n '^::stop-commands::[0-9a-f]\{32\}$' "$T/log" | cut -d: -f1); line=$(grep -n '^::error::from the service' "$T/log" | cut -d: -f1)
resume=$(grep -nE '^::[0-9a-f]{32}::$' "$T/log" | cut -d: -f1)
[ "${stop:-9}" -lt "${line:-0}" ] && [ "$line" -lt "${resume:-0}" ] && ok "the runner does not obey the output" || bad "the runner obeys the output"

reset; jq -n '{items:[{metadata:{name:"step-a"},status:{active:1}},{metadata:{name:"step-b"},status:{conditions:[{type:"Complete",status:"True"}]}}]}' > "$FAKE/jobs.json"
for j in step-a step-b ""; do PATH="$T/bin:$PATH" ENVIRONMENT=prod PROD_STEP_JOB=$j bash "$ROOT/.github/actions/prod-step/step.sh" cancel > /dev/null; done
is "a cancelled run removes only a running step" "$(grep -o 'delete job [a-z-]*' "$FAKE/calls" | xargs)" "delete job step-a"

cd "$ROOT"
python3 - <<'P' > "$T/allowed.sh"
import yaml
wf = yaml.safe_load(open(".github/workflows/run-prod-step.yml"))
s = wf["jobs"]["allowed"]["steps"][0]
print("SERVICES='%s'" % s["env"]["SERVICES"]); print(s["run"])
P
allowed() { local want=$1 n=$2; shift 2; env -i PATH=/usr/bin:/bin REPO=chirpwireless/resource-inventory-service EVENT=workflow_dispatch ENVIRONMENT=prod "$@" bash "$T/allowed.sh" > "$T/log" 2>&1
  local rc=$?; { [ "$want" = yes ] && [ $rc -eq 0 ]; } || { [ "$want" = no ] && [ $rc -ne 0 ]; } && ok "list: $n" || { bad "list: $n (rc $rc)"; cat "$T/log"; }; }
allowed yes "a listed service"
allowed no "subscription" REPO=chirpwireless/subscription
allowed no "a longer name" REPO=chirpwireless/resource-inventory-service-x
allowed no "a part of a name" REPO=chirpwireless/growth
allowed no "another organisation" REPO=evil/growth-service
allowed no "a merge" EVENT=push
allowed no "a schedule" EVENT=schedule
allowed no "fleet" ENVIRONMENT=fleet-prod
python3 - <<'P' && ok "the step job keeps its guards" || bad "the step job lost a guard"
import yaml
j = yaml.safe_load(open(".github/workflows/run-prod-step.yml"))["jobs"]
s = j["step"]
assert set(s["needs"]) == {"allowed", "gate"} and "deployers" in s["if"] and "triggering_actor" in s["if"]
assert s["environment"]["name"] == "${{ inputs.environment }}-steps" and s["concurrency"]["cancel-in-progress"] is False
d = yaml.safe_load(open(".github/workflows/deploy-helmfile.yml"))["jobs"]["deploy"]["concurrency"]
assert "format('deploy-prod-{0}-{1}', github.repository, inputs.environment)" in d["group"] and d["cancel-in-progress"] is False
assert s["permissions"] == {"contents": "read"} and j["gate"]["with"]["version"] == "${{ github.sha }}"
P

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
