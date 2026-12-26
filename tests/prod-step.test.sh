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
# $FAKE/<what>.seq has one answer per line for each next call, the last one stays; without it everything goes well at once.
# job: Running, Complete, Failed:<reason>, error. pods: Pending, Running, error. logs: <lines written so far>[:cut|:node], forbidden.
echo "$*" >> "$FAKE/calls"
[ "$1" = -n ] || exit 9
for x in "$@"; do case $x in --request-timeout*) echo "The connection to the server localhost:8080 was refused" >&2; exit 1 ;; esac; done
hang() { [ ! -f "$FAKE/hang-$1" ] || exec sleep 60; }
shift 2
next() { local f=$FAKE/$1.seq v; [ -f "$f" ] || { echo "$2"; return; }; v=$(head -1 "$f"); [ "$(wc -l < "$f")" -le 1 ] || sed -i 1d "$f"; echo "$v"; }
refuse() { echo "$1" >&2; exit 1; }
tick() { local t; t=$(($(cat "$FAKE/clock") + 10)); echo "$t" > "$FAKE/clock"; date -u -d "@$t" +%FT%TZ; }
save() { cat > "$FAKE/j" && mv "$FAKE/j" "$FAKE/jobs.json"; }
opt() { local want=$1; shift; while [ $# -gt 0 ]; do [ "$1" != "$want" ] || { echo "$2"; return; }; shift; done; }
case "$1 $2" in
  "get deployment") cat "$FAKE/deployment.json" 2>/dev/null || exit 1 ;;
  "get services") [ ! -f "$FAKE/no-services" ] || refuse "connection refused"; cat "$FAKE/services.json" ;;
  "get jobs") [ ! -f "$FAKE/no-jobs" ] || [[ "$*" != *"$(cat "$FAKE/no-jobs")"* ]] || refuse "connection refused"; jq --arg l "$(opt -l "$@")" '($l | split(",")) as $terms | .items |= map(select((.metadata.labels // {}) as $have
      | all($terms[]; if startswith("!") then $have[.[1:]] == null else (split("=") as [$k, $v] | $have[$k] == $v) end)))' "$FAKE/jobs.json" ;;
  "get job")
    [ "$(jq --arg n "$3" 'any(.items[]; .metadata.name == $n)' "$FAKE/jobs.json")" = true ] || { [[ "$*" == *--ignore-not-found* ]] && exit 0; refuse "not found"; }
    [[ "$*" != *"-o name"* ]] || { echo "job.batch/$3"; exit; }
    a=$(next job Complete)
    [ "$a" != error ] || refuse "connection to the server was refused"
    [ "$a" = Running ] || jq --arg n "$3" --arg t "${a%%:*}" --arg r "${a#*:}" --arg now "$(tick)" '(.items[] | select(.metadata.name == $n) | .status) =
      {completionTime: $now, conditions: [{type: $t, status: "True", reason: $r}]}' "$FAKE/jobs.json" | save
    jq --arg n "$3" '.items[] | select(.metadata.name == $n)' "$FAKE/jobs.json" ;;
  "get pods") a=$(next pods Running); [ "$a" != error ] || refuse "connection to the server was refused"
    jq -n --arg p "$a" '{items: [{metadata: {name: "the-pod"}, status: {phase: $p, containerStatuses: [{state: (if $p == "Pending"
      then {waiting: {reason: "ImagePullBackOff", message: "no such image"}} else {terminated: {reason: "OOMKilled", exitCode: 137}} end)}]}}]}' ;;
  "get events") echo '{"items":[{"reason":"BackOff","message":"token=abc back-off"}]}' ;;
  "create -f") jq --arg now "$(tick)" '.metadata.creationTimestamp = $now | .status = {active: 1}' > "$FAKE/new.json"
    [ ! -f "$FAKE/refuse-create" ] || refuse "$(cat "$FAKE/refuse-create")"
    jq --slurpfile n "$FAKE/new.json" '.items += $n' "$FAKE/jobs.json" | save; hang create ;;
  "label job") jq --arg n "$3" --arg k "${4%=*}" --arg v "${4#*=}" '(.items[] | select(.metadata.name == $n) | .metadata.labels[$k]) = $v' "$FAKE/jobs.json" | save ;;
  "patch job") hang patch; a=$(next patch ok); [ "$a" != error ] || refuse "connection to the server was refused"
    [ "$(jq --arg n "$3" 'any(.items[]; .metadata.name == $n)' "$FAKE/jobs.json")" = true ] || refuse 'Error from server (NotFound): jobs.batch "x" not found' ;;
  "logs "*) a=$(next logs all); [ "$a" != forbidden ] || refuse "pods/log is forbidden"
    [[ "$a" != tail:* ]] || { tail -n "${a#tail:}" "$FAKE/log"; exit; }
    head -n "$([ "${a%%:*}" = all ] && echo 999999 || echo "${a%%:*}")" "$FAKE/log"
    [[ "$a" != *:node ]] || echo "unable to retrieve container logs for containerd://1"
    [[ "$a" != *:cut ]] || refuse "stream reset" ;;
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
  deployment "ghcr.io/chirpwireless/svc:2026.1222.1-$NEW" > "$FAKE/deployment.json"
  echo $(($(date +%s) - 3600)) > "$FAKE/clock"; output "step output"; git checkout -q main; }
# output <line>...: 50 lines of output a second, the fraction without its trailing zeros as containerd writes it
output() { local i=0 f; : > "$FAKE/log"; for line in "$@"; do i=$((i+1)); f=$(printf '%02d' $((i * 2 % 100))); f=${f%0}; echo "2026-12-22T12:00:$(printf '%02d' $((i / 50))).${f:-0}Z $line" >> "$FAKE/log"; done; }
seq_() { local n=$1; shift; printf '%s\n' "$@" > "$FAKE/$n.seq"; }
RUN=0
step() { RUN=$((RUN+1)); : > "$T/env"; : > "$T/summary"
  env PATH="$T/bin:$PATH" STEP="${1}" MODE="$2" CODE="${3:-}" ENVIRONMENT="${ENVIRONMENT-prod}" IS_PROD="${IS_PROD-true}" ACTOR=person \
    RUN_ID=$RUN RUN_ATTEMPT=1 RUN_URL=https://run GITHUB_ENV="$T/env" GITHUB_STEP_SUMMARY="$T/summary" POLL_SECONDS=0 START_POLLS=4 READ_POLLS=3 \
    bash "$ROOT/.github/actions/prod-step/step.sh" "${COMMAND-run}" > "$T/log" 2>&1; }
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
is "no retries, a deadline after the start, kept a week" "$(job '.spec|"\(.backoffLimit) \(.activeDeadlineSeconds) \(.ttlSecondsAfterFinished) \(.template.spec.restartPolicy)"')" "0 320 604800 Never"
is "who and from where" "$(job '.metadata.annotations|"\(.["prod-step/actor"]) \(.["prod-step/run"]) \(.["prod-step/task"])"')" "person https://run CHIRP-1"
is "the exact file" "$(job '.metadata.annotations["prod-step/file-sha256"]')" "$(sha256sum < deploy/steps/bind.json)"
C=$(code)
refuses "apply without the code" "code is not the one" bind apply
refuses "apply with another code" "code is not the one" bind apply 00000000
passes "apply after the dry run" bind apply "$C"
is "apply adds only --apply" "$(job '.spec.template.spec.containers[0].args|join(" ")')" "--report /dev/stdout --apply"
refuses "a second apply on the same dry run" "needs its own dry run" bind apply "$C"
passes "a new dry run" bind dry-run; passes "and its apply" bind apply "$C"

reset; passes "dry run before a deploy" bind dry-run; C=$(code)
git commit -q --allow-empty -m later; git update-ref refs/remotes/origin/main HEAD
deployment "ghcr.io/chirpwireless/svc:2026.1223.1-$(git rev-parse --short=7 HEAD)" > "$FAKE/deployment.json"
refuses "apply after the service was deployed anew" "code is not the one" bind apply "$C"
reset; passes "dry run before a settings change" bind dry-run; C=$(code)
jq '.spec.template.spec.containers[0].env = [{name: "X", value: "1"}]' "$FAKE/deployment.json" > "$FAKE/d" && mv "$FAKE/d" "$FAKE/deployment.json"
refuses "apply after the settings changed" "code is not the one" bind apply "$C"
reset; passes "dry run a day ago" bind dry-run; C=$(code)
jq '.items[0].status.completionTime = (now - 86500 | floor | todate)' "$FAKE/jobs.json" > "$FAKE/j" && mv "$FAKE/j" "$FAKE/jobs.json"
refuses "apply on a dry run older than a day" "needs its own dry run" bind apply "$C"
reset; seq_ job Failed:BackoffLimitExceeded
step bind dry-run && bad "a failed dry run is green" || ok "a failed dry run is red"
is "a failed dry run gives no code" "$(code)" ""
C=$(job '.metadata.labels["prod-step/plan"]' | cut -c1-8); rm "$FAKE/job.seq"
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
refuses "a service without the step yet" "is not the one on this branch" bind dry-run
deployment "ghcr.io/chirpwireless/svc:2026.1.1-1234567" > "$FAKE/deployment.json"; refuses "an image of an unknown commit" "not in this repository" bind dry-run
deployment "docker.io/evil:1" > "$FAKE/deployment.json"; refuses "a foreign image" "cannot tell the commit" bind dry-run
rm "$FAKE/deployment.json"; refuses "no deployment" "cannot read deployment" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"headless"},"spec":{"publishNotReadyAddresses":true,"selector":{"app":"svc"}}}]}' > "$FAKE/services.json"
refuses "a service that sends traffic to pods not ready" "headless" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"step-x","labels":{"prod-step/name":"x","prod-step/deployment":"svc"}},"status":{}}]}' > "$FAKE/jobs.json"
refuses "a step while another runs" "another step of svc is running: step-x" bind dry-run

change() { jq "$1" "$FAKE/deployment.json" > "$FAKE/d" && mv "$FAKE/d" "$FAKE/deployment.json"; }
reset; change '.metadata.generation = 3'; refuses "a deploy that has just started" "is being deployed" bind dry-run
reset; change '.status.updatedReplicas = 0'; refuses "a deploy in the middle" "is being deployed" bind dry-run
reset; change '.status.availableReplicas = 0'; refuses "a service that is not healthy" "is not healthy" bind dry-run
reset; change '.spec.replicas = 0'; refuses "a stopped service" "is stopped in prod" bind dry-run
reset; change '.status.replicas = 2'; refuses "old pods not gone yet" "is being deployed" bind dry-run
reset; echo '{"items":[{"metadata":{"name":"svc-migrate","labels":{"app.kubernetes.io/instance":"svc"}},"status":{"failed":2}},{"metadata":{"name":"done","labels":{"app.kubernetes.io/instance":"svc"}},"status":{"conditions":[{"type":"Complete","status":"True"}]}}]}' > "$FAKE/jobs.json"
refuses "migrations of a deploy, between two tries" "its job runs: svc-migrate$" bind dry-run
reset; passes "dry run before the description changed" bind dry-run; C=$(code)
git checkout -q -B edit main; jq '.description = "Another description"' deploy/steps/bind.json > x && mv x deploy/steps/bind.json; git commit -qam text
change ".spec.template.spec.containers[0].image = \"ghcr.io/chirpwireless/svc:2026.1.1-$(git rev-parse --short=7 HEAD)\""; git update-ref refs/remotes/origin/main HEAD
refuses "apply after any change of the file" "code is not the one" bind apply "$C"; git checkout -q main; git update-ref refs/remotes/origin/main main
reset; passes "a dry run read" bind dry-run
change '.spec.template.metadata.annotations = {"checksum/config": "2"}'; seq_ logs forbidden; step bind dry-run; C=$(job '.metadata.labels["prod-step/plan"]' | cut -c1-8); rm "$FAKE/logs.seq"
refuses "the dry run of other settings does not count" "needs its own dry run" bind apply "$C"

reset; output 'bound=12 id=8f14e45f-ceea-467f-a0e6-1b2c3d4e5f60 anna.b@example.co.uk +49 170 1234567 eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjF9.abc_d-e postgres://svc:pa55@db:5432/x token=abc123 {"password":"p w"} Bearer abcdefgh1234 2026-12-22T12:00:00Z'
passes "output with people's data" bind dry-run
is "it is cut, counters and ids stay" "$(grep '^bound=' "$T/log")" 'bound=12 id=8f14e45f-ceea-467f-a0e6-1b2c3d4e5f60 [email] [phone] [token] postgres://[credentials]@db:5432/x token=[hidden] {"password":"[hidden]"} Bearer [token] 2026-12-22T12:00:00Z'

hides() { reset; output "$2"; step bind dry-run; is "hides: $1" "$(sed -n '/^::stop-commands/,$p' "$T/log" | sed -n 2p)" "$3"; }
hides "escaped JSON" 'body={\"password\":\"hunter2\",\"n\":5}' 'body={\"password\":\"[hidden]\",\"n\":5}'
hides "LoRaWAN keys" 'AppKey=8D7F0102030405060708090A0B0C0D0E nwkKey: 8D7F01020304 app_s_key=1' 'AppKey=[hidden] nwkKey: [hidden] app_s_key=[hidden]'
hides "a quote inside a password" '{"password":"ab\"cdSECRET","n":5}' '{"password":"[hidden]","n":5}'
hides "single quotes" "{'password': 'x y', 'n': 5}" "{'password': '[hidden]', 'n': 5}"
hides "twice escaped JSON" 'x={\\\"secret\\\":\\\"SECRET\\\"}' 'x={\\\"secret\\\":\\\"[hidden]'
hides "a quote inside escaped JSON" 'x={\"password\":\"ab\\\"cdSECRET\",\"n\":5}' 'x={\"password\":\"[hidden]\",\"n\":5}'
hides "quoted values with a space" "password=\"ab SECRET\" token='ab SECRET' n=5" "password=\"[hidden]\" token=[hidden] n=5"
hides "a list" '{"token":["SECRET x"],"n":5}' '{"token":["[hidden]"],"n":5}'
hides "a broken byte" $'password=abc\xffdefSECRET n=5' 'password=[hidden] n=5'
hides "a password with @ and /" 'postgres://svc:p@ss/x@db:5432/n' 'postgres://[credentials]@db:5432/n'
hides "an authorization header" 'Authorization: ApiKey 0123456789abcdef0123' 'Authorization: [hidden]'
hides "keys of AWS" 'id AKIAIOSFODNN7EXAMPLE' 'id [key]'
hides "counters and ids alone" 'devices=120 monkey: 5 dev_eui=0004A30B001C0530 key_id' 'devices=120 monkey: 5 dev_eui=0004A30B001C0530 key_id'

lines() { sed -n '/^::stop-commands/,/^::[0-9a-f]\{32\}::$/p' "$T/log" | grep -E '^(l[0-9]+|The live output.*)$' | sed 's/^The live.*/--/' | xargs; }
ten=(l1 l2 l3 l4 l5 l6 l7 l8 l9 l10)
# whole <name> <logs: stream, then the kept log...>: green with a code and every line once. torn: red, no code, the kept log shown.
whole() { local n=$1; shift; reset; output "${ten[@]}"; seq_ job Running Running Complete; seq_ logs "$@"; passes "$n" bind dry-run; is "$n: every line once" "$(lines)" "${ten[*]}"; }
torn() { local n=$1 want=$2; shift 2; reset; output "${ten[@]}"; seq_ job Running Running Complete; seq_ logs "$@"
  step bind dry-run && bad "$n: green" || { grep -q '^::error::the dry run finished, but you may not have seen' "$T/log" && ok "red: $n" || { bad "$n: other reason"; cat "$T/log"; }; }
  is "$n: no code, what was kept is shown" "$(code)$(lines)" "$want"; }
whole "an unbroken stream" all all
torn "a broken stream" "l1 l2 l3 -- ${ten[*]}" 3:cut all
torn "a stream that ends early without an error" "l1 l2 l3 -- ${ten[*]}" 3 all
torn "a stream that never opened, a rotated log" "-- l8 l9 l10" forbidden tail:3
torn "a rotated log" "l1 l2 l3 -- l8 l9 l10" 3:cut tail:3
torn "a rotated log after a whole stream" "${ten[*]} -- l8 l9 l10" all tail:3
torn "a kept log cut short" "${ten[*]} -- l1 l2 l3 l4 l5" all 5
torn "no kept log" "${ten[*]}" all forbidden
torn "a log lost on the node" "" 0:node 0:node
torn "the end lost on the node" "l1 l2" 2:node 2:node
torn "the stream and the kept log broken at one place" "l1 l2 l3 -- l1 l2 l3" 3:cut 3
reset; output "${ten[@]}"; seq_ job Running error error Running error Complete; seq_ pods error Pending error Running; passes "short failures of the API around the stream" bind dry-run
is "every line once" "$(lines)" "${ten[*]}"
reset; output "${ten[@]}"; sed -i 's/Z l/+01:00 l/' "$FAKE/log"; passes "a node in another time zone" bind dry-run; is "its output is whole" "$(lines)" "${ten[*]}"
reset; output "l1" ""; printf '2026-12-22T12:00:09Z l2' >> "$FAKE/log"; passes "an empty line and no newline at the end" bind dry-run; is "nothing is lost" "$(lines)" "l1 l2"
reset; output; step bind dry-run && bad "an empty dry run opens an apply" || { grep -q 'printed nothing' "$T/log" && ok "an empty dry run opens no apply" || bad "an empty dry run: other reason"; }
reset; output; passes "a check may print nothing" look dry-run
reset; output $'a\1b'; sed -i 's/\x01/\x00/' "$FAKE/log"; passes "a zero byte in the output" bind dry-run

reset; seq_ job Running error; step bind dry-run && bad "the API is gone: passed" || { grep -q '^::error::.*may still be running as job step-bind-dry-' "$T/log" && ok "the API is gone: the result is called unknown" || { bad "the API is gone"; cat "$T/log"; }; }
is "no code when the result is unknown" "$(code)" ""
reset; seq_ job Running Running error; seq_ logs 1:cut; step bind dry-run
[ "$(grep -nE '^::[0-9a-f]{32}::$' "$T/log" | head -1 | cut -d: -f1)" -lt "$(grep -n '^::error::' "$T/log" | cut -d: -f1)" ] && ok "an error in the middle of the output is an error for GitHub" || { bad "the error is hidden"; cat "$T/log"; }
reset; seq_ logs forbidden; step bind dry-run && bad "unread output: green" || ok "a dry run without readable output is red"
is "and gives no code" "$(code)" ""; C=$(job '.metadata.labels["prod-step/plan"]' | cut -c1-8); rm "$FAKE/logs.seq"
refuses "apply after a dry run nobody read" "needs its own dry run" bind apply "$C"
reset; passes "dry run" bind dry-run; C=$(code); seq_ logs forbidden; passes "an apply without readable output is what it is: done" bind apply "$C"
grep -q '^::warning::.*may not be whole' "$T/log" && ok "with a warning" || bad "without a warning"

reset; seq_ job Running; seq_ pods Pending; step bind dry-run && bad "no start: passed" || ok "a step that does not start is red"
grep -q 'ImagePullBackOff no such image' "$T/log" && grep -q 'BackOff: token=\[hidden\] back-off' "$T/log" && ok "it says why" || { bad "it does not say why"; cat "$T/log"; }
grep -q 'patch job step-bind-dry-.*activeDeadlineSeconds":1' "$FAKE/calls" && ok "and is stopped" || bad "it is not stopped"
reset; passes "dry run" bind dry-run; C=$(code); seq_ job Running Failed:DeadlineExceeded; step bind apply "$C" && bad "a failed apply is green" || ok "a failed apply is red"
grep -q 'OOMKilled *exit code 137' "$T/log" && grep -q 'may have written a part' "$T/summary" && ok "it says why and that a part may be written" || { bad "a failed apply"; cat "$T/log" "$T/summary"; }
rm "$FAKE/job.seq"; refuses "a second try after a failed apply" "needs its own dry run" bind apply "$C"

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
edit "--apply in the arguments" '.args += ["--apply"]' "names a flag or a command"
edit "-apply=true in the command" '.command += ["-apply=true"]' "names a flag or a command"
edit "another flag that writes" '.args += ["--delete"]' "names a flag or a command"
edit "a dry run switched off" '.args += ["--dry-run=false"]' "names a flag or a command"
edit "a command that writes" '.args = ["apply"]' "names a flag or a command"
edit "a confirmation" '.args += ["--confirm", "CHIRP-1"]' "names a flag or a command"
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

reset; output '::error::from the service'; passes "output with a workflow command" bind dry-run
stop=$(grep -n '^::stop-commands::[0-9a-f]\{32\}$' "$T/log" | cut -d: -f1); line=$(grep -n '^::error::from the service' "$T/log" | cut -d: -f1)
resume=$(grep -nE '^::[0-9a-f]{32}::$' "$T/log" | cut -d: -f1)
[ "${stop:-9}" -lt "${line:-0}" ] && [ "$line" -lt "${resume:-0}" ] && ok "the runner does not obey the output" || bad "the runner obeys the output"

reset; passes "dry run" bind dry-run; C=$(code); before=$RUN; seq_ job Running error; step bind apply "$C"
RUN=$before; rm "$FAKE/job.seq"; : > "$FAKE/calls"; COMMAND=cancel step bind apply "$C" && ok "a cancelled run" || { bad "cancel"; cat "$T/log"; }
grep -q "patch job step-bind-apply-$RUN-1 " "$FAKE/calls" && ! grep -q delete "$FAKE/calls" && ok "stops its own step and keeps the Job" || { bad "cancel does something else"; cat "$FAKE/calls"; }
jq '.items[-1].status = {completionTime: "2026-01-01T00:00:00Z", conditions: [{type: "Failed", status: "True"}]}' "$FAKE/jobs.json" > "$FAKE/j" && mv "$FAKE/j" "$FAKE/jobs.json"
refuses "apply again after a cancelled apply" "needs its own dry run" bind apply "$C"
RUN=900; COMMAND=cancel step bind dry-run && ok "a run cancelled before its step has nothing to stop" || bad "cancel without a Job"
RUN=901; seq_ patch error; COMMAND=cancel step bind dry-run && bad "cancel without the API: green" || { grep -q '^::error::cannot stop job' "$T/log" && ok "cancel without the API is red: it may still be running" || bad "cancel without the API"; }
RUN=902; seq_ patch error error ok; COMMAND=cancel step bind dry-run; is "no job only after three such answers" "$(grep -c 'patch job step-bind-dry-903-1' "$FAKE/calls")" 5
reset; passes "dry run" bind dry-run; RUN=$((RUN-1)); seq_ patch error error ok; COMMAND=cancel step bind dry-run && ok "cancel tries again" || bad "cancel gives up at once"
COMMAND=cancel step $'x\n::error::hi' dry-run; grep -q '^::error::hi' "$T/log" && bad "cancel prints a command" || ok "cancel checks its inputs"
reset; seq_ job Running; seq_ pods Pending; seq_ patch error; step bind dry-run; grep -q '^::error::.*could not be stopped: it may still start' "$T/log" && ok "a step that could not be stopped is called so" || { bad "stop failed"; cat "$T/log"; }

reset; passes "dry run" bind dry-run; C=$(code); touch "$FAKE/hang-create"; KUBE_SECONDS=1 step bind apply "$C" && bad "an unconfirmed job: green" || { grep -q '^::error::the cluster did not confirm job step-bind-apply-.*may be running' "$T/log" && ok "a job the cluster took without an answer is called possibly running" || { bad "an unconfirmed job"; cat "$T/log"; }; }
rm "$FAKE/hang-create"; seq_ job Running; refuses "a new dry run while that job runs" "another step of svc is running: step-bind-apply" bind dry-run
creation() {
  reset; printf '%s\n' "$2" > "$FAKE/refuse-create"
  step bind dry-run && { bad "creation, $2: green"; return; }
  grep -q "^::error::the cluster $1.*" "$T/log" && ok "creation, $2: $1" || { bad "creation, $2"; cat "$T/log"; }
}
creation "refused the job, nothing was started" "Error from server (Forbidden): exceeded quota"
creation "refused the job, nothing was started" 'Error from server: admission webhook "x" denied the request: no'
creation "refused the job, nothing was started" 'The Job "x" is invalid: spec.template: Required value'
creation "refused the job, nothing was started" "The jobs \"x\" is invalid: : ValidatingAdmissionPolicy 'x' denied request: no"
creation "did not confirm job" "Error from server (Timeout): the server was unable to return a response in the time allotted"
creation "did not confirm job" "Error from server (ServiceUnavailable): the server is currently unable to handle the request"
creation "did not confirm job" "Error from server (InternalError): an error on the server"
creation "did not confirm job" "Error from server: etcdserver: request timed out"
creation "did not confirm job" 'Error from server (AlreadyExists): jobs.batch "x" already exists'
creation "did not confirm job" "error: unexpected EOF"
creation "refused the job, nothing was started: .*password=\[hidden\]" "Error from server (Forbidden): Invalid value: password=hunter2"
reset; echo '!prod-step/name' > "$FAKE/no-jobs"; refuses "deploy jobs that cannot be read" "cannot read the jobs of svc" bind dry-run
reset; echo 'prod-step/deployment=' > "$FAKE/no-jobs"; refuses "steps that cannot be read" "cannot read the jobs of prod" bind dry-run
reset; seq_ job error Complete; READ_SECONDS=0 step bind dry-run && bad "reading past its time: green" || { grep -q 'the Kubernetes API does not answer' "$T/log" && ok "reading a job ends with its time" || { bad "reading time"; cat "$T/log"; }; }
reset; step bind dry-run >/dev/null; seq_ patch error ok; STOP_SECONDS=0 COMMAND=cancel step bind dry-run && bad "stopping past its time: green" || { grep -q 'cannot stop job' "$T/log" && ok "stopping a job ends with its time" || { bad "stopping time"; cat "$T/log"; }; }
reset; touch "$FAKE/no-services"; refuses "services that cannot be read" "cannot read the services" bind dry-run
reset; touch "$FAKE/hang-patch"; KUBE_SECONDS=1 COMMAND=cancel step bind dry-run && bad "cancel on a hanging API: green" || { grep -q '^::error::cannot stop job .*no answer in 1 seconds' "$T/log" && ok "cancel on a hanging API says that it could not stop the job" || { bad "cancel on a hanging API"; cat "$T/log"; }; }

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
allowed yes "the measurement service" REPO=chirpwireless/sensor-query-service
allowed no "a measurement service suffix" REPO=chirpwireless/sensor-query-service-x
allowed no "subscription" REPO=chirpwireless/subscription
allowed no "a longer name" REPO=chirpwireless/resource-inventory-service-x
allowed no "a part of a name" REPO=chirpwireless/resource
allowed no "another organisation" REPO=evil/resource-inventory-service
allowed no "growth-service, it can erase accounts" REPO=chirpwireless/growth-service
allowed no "a merge" EVENT=push
allowed no "a schedule" EVENT=schedule
allowed no "fleet" ENVIRONMENT=fleet-prod
python3 - <<'P' && ok "the step job keeps its guards" || bad "the step job lost a guard"
import yaml
j = yaml.safe_load(open(".github/workflows/run-prod-step.yml"))["jobs"]
s = j["step"]
assert set(s["needs"]) == {"allowed", "gate"} and "deployers" in s["if"] and "triggering_actor" in s["if"]
assert s["environment"]["name"] == "${{ inputs.environment }}-steps" and s["concurrency"]["cancel-in-progress"] is False
for f in ("deploy-helmfile", "deploy-k8s"):
    d = yaml.safe_load(open(f".github/workflows/{f}.yml"))["jobs"]["deploy"]["concurrency"]
    assert "'true' && format('deploy-prod-{0}-{1}', github.repository, inputs.environment)" in d["group"] and d["cancel-in-progress"] is False
run, cancel = s["steps"][1], s["steps"][2]
assert cancel["if"] == "cancelled()" and cancel["with"]["command"] == "cancel" and "command" not in run["with"]
assert all(cancel["with"][k] == run["with"][k] for k in ("step", "environment", "mode"))
assert s["permissions"] == {"contents": "read"} and j["gate"]["with"]["version"] == "${{ github.sha }}"
P

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
