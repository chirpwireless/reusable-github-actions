#!/usr/bin/env bash
# Runs a one-off step of a service as a Job copied from its running Deployment. README, "Prod steps", has the rules.
# Usage: step.sh run | cancel; everything else comes from the environment (action.yaml).
set -euo pipefail

STEPS_DIR=deploy/steps
DRY_RUN_HOURS=24
KEEP_SECONDS=$((7 * 24 * 3600))
POLL_SECONDS=${POLL_SECONDS:-5}
START_POLLS=${START_POLLS:-120} # 10 minutes for the pod to start
READ_POLLS=${READ_POLLS:-60}
READ_SECONDS=${READ_SECONDS:-300} # without the Kubernetes API

say() { printf '%s' "$1" | tr -d '\r\n'; }
# Workflow commands are off while the output of the step is printed: they come back before an error.
stopped=
commands_on() { [ -z "$stopped" ] || printf '\n::%s::\n' "$stopped"; stopped=; }
fail() { commands_on; printf '::error::%s\n' "$(say "$1")"; exit 1; }
# Not --request-timeout: with it kubectl ignores the account of the runner's pod and calls localhost.
KUBE_SECONDS=${KUBE_SECONDS:-30}
STOP_SECONDS=${STOP_SECONDS:-200}
kube() {
  local status=0
  timeout "$KUBE_SECONDS" kubectl -n "$ENVIRONMENT" "$@" || status=$?
  [ "$status" -ne 124 ] || echo "no answer in $KUBE_SECONDS seconds" >&2
  return "$status"
}

check_inputs() {
  [[ "$ENVIRONMENT" =~ ^(prod|kiloiot-prod|dev|kiloiot-dev)$ ]] || fail "unknown environment: $ENVIRONMENT"
  [[ "$MODE" =~ ^(dry-run|apply)$ ]] || fail "mode is dry-run or apply, not $MODE"
  [[ "$STEP" =~ ^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$ ]] || fail "a step name is up to 30 lower-case letters, digits and dashes"
  file=$STEPS_DIR/$STEP.json
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    fail "no step $STEP in $STEPS_DIR; steps here: $(find "$STEPS_DIR" -maxdepth 1 -name '*.json' -exec basename {} .json \; 2>/dev/null | sort | xargs)"
  fi
}

# The file is the whole request: whoever starts the run cannot add an argument.
check_file() {
  local problem
  problem=$(jq -r '
    def strings: type == "array" and all(.[]; type == "string");
    if type != "object" then "is not an object"
    elif (keys - ["args", "command", "container", "deployment", "description", "environments", "memory", "task", "timeout_minutes", "writes"]) != []
      then "has unknown keys"
    elif (.description | type != "string" or length < 10) then "needs a description"
    elif (.task | type != "string" or (test("^CHIRP-[0-9]+$") | not)) then "needs the task, CHIRP-<number>"
    elif (.deployment | type != "string" or (test("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$") | not)) then "needs the deployment"
    elif (has("container") and (.container | type != "string")) then "has a container that is not a name"
    elif (.command | (strings and length > 0) | not) then "needs the command as a list of strings"
    elif (.command[0] | test("^/[A-Za-z0-9/._-]+$") | not) then "needs the full path of the command"
    elif (.command[0] | test("/(sh|ash|bash|dash|busybox|env|python[0-9.]*|perl|node)$")) then "starts a shell or an interpreter, not a command of the service"
    elif (.args | strings | not) then "needs args as a list of strings"
    elif ((.command + .args) | any(.[]; test("^(--?)?(apply|delete|remove|force|write|commit|execute|confirm|yes)(=|$)|^--?dry-run=(false|0|f)$"; "i")))
      then "names a flag or a command that writes: a step writes only by --apply, which is added on an apply run"
    elif (.writes | type != "boolean") then "needs writes, true or false"
    elif (.timeout_minutes | type != "number" or . != floor or . < 1 or . > 60) then "needs timeout_minutes from 1 to 60"
    elif (has("memory") and (.memory | type != "string" or (test("^([1-9][0-9]{0,3}Mi|[1-8]Gi)$") | not))) then "has memory outside 1Mi-8Gi"
    elif (.environments | (strings and length > 0) | not) then "needs environments"
    else "" end' "$file") || fail "$file is not valid JSON"
  [ -z "$problem" ] || fail "$file $problem"
  jq -e --arg e "$ENVIRONMENT" '.environments | index($e)' "$file" >/dev/null || fail "step $STEP is not meant for $ENVIRONMENT"
  if [ "$MODE" = apply ]; then
    [ "$(jq -r .writes "$file")" = true ] || fail "step $STEP only reads: it has no apply run"
  fi
}

check_commit() {
  if [ "$IS_PROD" = true ]; then
    git merge-base --is-ancestor HEAD refs/remotes/origin/main || fail "prod steps run only from main"
    git diff --quiet HEAD refs/remotes/origin/main -- "$file" || fail "step $STEP changed on main since this run started: start a new one"
  fi
}

# The command of the step has to be in the image that runs now.
check_image() {
  local tag built
  image=$(jq -er --arg c "$container" '.spec.template.spec.containers[] | select(.name == $c) | .image' <<<"$deployment")
  tag=${image%@*}; tag=${tag##*:}
  [[ "$image" == ghcr.io/chirpwireless/* && "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+-([0-9a-f]{7})(-|$) ]] || fail "cannot tell the commit of the running image $image"
  built=${BASH_REMATCH[1]}
  git rev-parse -q --verify "$built^{commit}" >/dev/null || fail "commit $built of the running image is not in this repository"
  git diff --quiet "$built" HEAD -- "$file" ||
    fail "$ENVIRONMENT runs $tag, whose step $STEP is not the one on this branch: merge the step into the branch $ENVIRONMENT is built from and let it roll out"
}

# The pod keeps the labels of the service, because network policies choose by them, and is never Ready, so no Service sends it traffic.
build_plan() {
  plan=$(jq -cS --arg container "$container" --arg step "$STEP" --arg environment "$ENVIRONMENT" --slurpfile file "$file" \
    --arg digest "$(sha256sum <"$file")" '
    $file[0] as $f
    | {digest: $digest, annotations: (.spec.template.metadata.annotations // {}), step: $step, environment: $environment, task: $f.task, writes: $f.writes, deadline: ($f.timeout_minutes * 60),
       labels: (.spec.template.metadata.labels // {}),
       spec: (.spec.template.spec
         | .restartPolicy = "Never"
         | .readinessGates = [{conditionType: "prod-step/receives-no-traffic"}]
         | .containers = [.containers[] | select(.name == $container)
             | .command = $f.command | .args = $f.args
             | del(.ports, .livenessProbe, .readinessProbe, .startupProbe, .lifecycle)
             | if $f.memory then .resources.requests.memory = $f.memory | .resources.limits.memory = $f.memory else . end]
         | del(.initContainers, .affinity, .topologySpreadConstraints))}' <<<"$deployment")
  hash=$(sha256sum <<<"$plan" | cut -c1-40)
  code=${hash:0:8}
}

# A deploy may start during a step, the step keeps its image; a step does not start in the middle of a deploy.
UNFINISHED='select(any(.status.conditions[]?; (.type == "Complete" or .type == "Failed") and .status == "True") | not)'
check_no_deploy() {
  local hooks jobs
  [ "$(jq '.spec.replicas // 1' <<<"$deployment")" -gt 0 ] || fail "$name is stopped in $ENVIRONMENT"
  jq -e '(.spec.replicas // 1) as $want | .status.observedGeneration == .metadata.generation
    and ((.status.updatedReplicas // 0) == $want) and ((.status.replicas // 0) == $want) and ((.status.availableReplicas // 0) == $want)' \
    <<<"$deployment" >/dev/null || fail "$name is being deployed or is not healthy: wait until all its pods are ready"
  jobs=$(kube get jobs -l "app.kubernetes.io/instance=$(jq -r '.metadata.labels["app.kubernetes.io/instance"] // .metadata.name' <<<"$deployment"),!prod-step/name" -o json) ||
    fail "cannot read the jobs of $name in $ENVIRONMENT"
  hooks=$(jq -r "[.items[] | $UNFINISHED | .metadata.name] | join(\" \")" <<<"$jobs")
  [ -z "$hooks" ] || fail "$name is being deployed, its job runs: $hooks"
}

check_traffic() {
  local open services
  services=$(kube get services -o json) || fail "cannot read the services of $ENVIRONMENT"
  open=$(jq -r --argjson labels "$(jq .labels <<<"$plan")" '
    [.items[] | select(.spec.publishNotReadyAddresses == true and (.spec.selector // {}) != {})
     | select(.spec.selector | to_entries | all(.[]; $labels[.key] == .value)) | .metadata.name] | join(" ")' <<<"$services")
  [ -z "$open" ] || fail "services $open send traffic to pods that are not ready, the step would get it"
}

check_dry_run() {
  [ "$CODE" = "$code" ] ||
    fail "the code is not the one of a dry run of this step on this version: it is mistyped, or the step, the service version or its settings changed. Make a new dry run"
  jq -e --arg hash "$hash" --argjson hours "$DRY_RUN_HOURS" '
    def mode($m): [.items[] | select(.metadata.labels["prod-step/plan"] == $hash and .metadata.labels["prod-step/mode"] == $m)];
    # prod-step/read: its output reached the person
    ([mode("apply")[].metadata.creationTimestamp | fromdate] | max // 0) as $applied
    | [mode("dry-run")[] | select(.metadata.labels["prod-step/read"] == "yes") | select(any(.status.conditions[]?; .type == "Complete" and .status == "True")) | .status.completionTime | fromdate]
    | any(.[]; . > $applied and . > now - $hours * 3600)' <<<"$jobs" >/dev/null ||
    fail "no successful dry run of this step in the last $DRY_RUN_HOURS hours that was not used yet: every apply needs its own dry run"
}

# The last answer of kubectl: it can quote the values of a refused object.
answer() { tr '\n' ' ' <"$work/error" | redact; }

# Only these answers mean that no Job was made. After a timeout or a server error the Job may exist.
REFUSED='^(Error from server \((Forbidden|Invalid|BadRequest|NotFound|MethodNotAllowed)\)|Error from server: admission webhook .* denied|The [Jj]obs? .* is invalid)'

not_created() {
  local why
  why=$(answer)
  ! grep -qE "$REFUSED" "$work/error" || fail "the cluster refused the job, nothing was started: $why"
  fail "the cluster did not confirm job $job ($why): $STEP may be running. Start a new dry run in a few minutes: it is refused while that job runs, and then shows what is left"
}

job_name() {
  local suffix=dry
  [ "$MODE" = dry-run ] || suffix=apply
  echo "step-$STEP-$suffix-$RUN_ID-$RUN_ATTEMPT"
}

# The pod may start late: the time limit of the step comes on top of the time to start.
create_job() {
  job=$(job_name)
  jq --arg job "$job" --arg mode "$MODE" --arg hash "$hash" --arg name "$name" --arg actor "$ACTOR" --arg run "$RUN_URL" \
    --arg commit "$(git rev-parse HEAD)" --argjson keep "$KEEP_SECONDS" --argjson start "$((START_POLLS * 5))" '
    {"prod-step/name": .step, "prod-step/mode": $mode, "prod-step/plan": $hash, "prod-step/deployment": $name} as $labels
    | {"prod-step/actor": $actor, "prod-step/run": $run, "prod-step/commit": $commit, "prod-step/file-sha256": .digest, "prod-step/task": .task} as $notes
    | {apiVersion: "batch/v1", kind: "Job",
       metadata: {name: $job, labels: $labels, annotations: $notes},
       spec: {backoffLimit: 0, ttlSecondsAfterFinished: $keep, activeDeadlineSeconds: (.deadline + $start),
         template: {
           metadata: {labels: (.labels + $labels), annotations: ($notes + {"cluster-autoscaler.kubernetes.io/safe-to-evict": "false"})},
           spec: (if $mode == "apply" then .spec.containers[0].args += ["--apply"] else . end | .spec)}}}' <<<"$plan" |
    kube create -f - >/dev/null 2>"$work/error" || not_created
  echo "Job $job in $ENVIRONMENT: $STEP, $MODE, started by $ACTOR"
}

# Ends the step and keeps its Job: the record that the dry run was used.
stop_job() {
  local tries=0 missing=0 until=$((SECONDS + STOP_SECONDS)) # GitHub gives a cancelled job five minutes
  until kube patch job "$job" --type=merge -p '{"spec":{"activeDeadlineSeconds":1}}' >/dev/null 2>"$work/error"; do
    tries=$((tries + 1))
    [ "$tries" -lt 12 ] && [ "$SECONDS" -lt "$until" ] || return 1
    # The Job may be on its way when the run is cancelled right after its start: ask three times.
    ! grep -q NotFound "$work/error" || missing=$((missing + 1))
    [ "$missing" -lt 3 ] || return 2
    sleep "$POLL_SECONDS"
  done
}

# A step on prod outlives a restart of the Kubernetes API: read again before giving up on it.
read_kube() {
  local out tries=0 until=$((SECONDS + READ_SECONDS))
  until out=$(kube get "$@" -o json 2>"$work/error"); do
    tries=$((tries + 1))
    [ "$tries" -lt "$READ_POLLS" ] && [ "$SECONDS" -lt "$until" ] || return 1
    sleep "$POLL_SECONDS"
  done
  printf '%s' "$out"
}

lost() { fail "the Kubernetes API does not answer ($(answer)): $STEP may still be running as job $job, its result is unknown. Start a new dry run later: it is refused while that job runs, and then shows what is left"; }

read_state() {
  local found
  found=$(read_kube job "$job") || lost
  state=$(jq -r '[.status.conditions[]? | select(.status == "True" and (.type == "Complete" or .type == "Failed"))][0]
    | if . == null then "Running" else .type + " " + (.reason // "") end' <<<"$found")
}

# GitHub keeps the output and every reader of the repository sees it. A net, not a permission to print people's data.
redact() {
  local key='(pass(word|wd)?|secret|token|authorization|credentials?|(api|app|apps|nwk|nwks|private|access|secret)[_-]?(s[_-]?)?key)[a-z0-9_-]{0,40}'
  LC_ALL=C sed -uE -e 's#(://)[^[:space:]"]*@#\1[credentials]@#g' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]+)*/[token]/g' -e 's/([Bb]earer|[Bb]asic) +[A-Za-z0-9._~+\/=-]{8,}/\1 [token]/g' \
    -e "s/($key"'\\+"[[:space:]]*:[[:space:]]*\\+")([^"\\]|\\{2,}.)*/\1[hidden]/Ig' \
    -e "s/($key"'"[[:space:]]*:[[:space:]]*")([^"\\]|\\.)*/\1[hidden]/Ig' \
    -e "s/($key'?[[:space:]]*[=:][[:space:]]*')([^'\\\\]|\\\\.)*/\\1[hidden]/Ig" \
    -e "s/($key"'"?[[:space:]]*[=:][[:space:]]*(\[[[:space:]]*)?")([^"\\]|\\.)*/\1[hidden]/Ig' \
    -e "s/($key"'[[:space:]]*[=:][[:space:]]*"?)[^",[:space:]]+( +[A-Za-z0-9._~+\/=-]{16,})?/\1[hidden]/Ig' \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/[email]/g' -e 's/\+[0-9][0-9 ()-]{6,}[0-9]/[phone]/g' \
    -e 's/(AKIA|ASIA)[A-Z0-9]{16}/[key]/g' -e 's/[A-Za-z0-9+\/]{60,}={0,2}/[long value]/g'
}

# Every line the step wrote has a timestamp. The node answers "no such log" in plain text and with success, so a line
# without one is not from the step and means that the output is not whole.
STAMP='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9]{2}:[0-9]{2})( |$)'
show() { LC_ALL=C sed -uE -e "s/$STAMP//" -e t -e 's/^/[not from the step] /' | redact; }

# Succeeds only when the person saw the whole output: one stream from the start of the step to its end that nothing broke,
# equal to the log the cluster kept. Anything else is not guessed at. A dry run is then started again, it costs nothing.
follow_output() {
  local streamed="" broken="the connection to the log broke"
  timeout "$(($(jq .deadline <<<"$plan") + START_POLLS * 5 + 60))" kubectl -n "$ENVIRONMENT" logs -f --timestamps "job/$job" 2>"$work/error" |
    tee "$work/live" | show && streamed=yes
  while read_state && [ "$state" = Running ]; do sleep "$POLL_SECONDS"; done
  if ! timeout 120 kubectl -n "$ENVIRONMENT" logs --timestamps "job/$job" >"$work/kept" 2>"$work/error"; then
    broken="the cluster did not give the log"
  elif [ -n "$streamed" ] && cmp -s "$work/live" "$work/kept"; then
    LC_ALL=C grep -qavE "$STAMP" "$work/live" || return 0
    broken="the node could not read the log"
  else
    echo; echo "The live output above is not whole. What the cluster kept, the last 10 MB at most:"
    show <"$work/kept"
  fi
  echo "$broken" >"$work/error"
  return 1
}

wait_for_start() {
  local polls=0 pods
  while :; do
    read_state
    [ "$state" = Running ] || return 0
    pods=$(read_kube pods -l "job-name=$job") || lost
    [ "$(jq -r '.items[0].status.phase // "Pending"' <<<"$pods")" = Pending ] || return 0
    polls=$((polls + 1))
    if [ "$polls" -ge "$START_POLLS" ]; then
      explain
      stop_job || fail "the step did not start in 10 minutes and job $job could not be stopped: it may still start, check it before anything else"
      fail "the step did not start in 10 minutes and is stopped: the reason is above"
    fi
    sleep "$POLL_SECONDS"
  done
}

# The output is the service's: the runner must not read workflow commands in it.
quoted() {
  local status=0
  stopped=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  echo "::stop-commands::$stopped"
  "$@" || status=$?
  commands_on
  return "$status"
}

# Why a step did not start or finish: its last output does not say that.
explain() { quoted explain_pod; }
explain_pod() {
  local pods object
  echo "Why:"
  {
    pods=$(kube get pods -l "job-name=$job" -o json)
    jq -r '.items[] | "  \(.metadata.name): " + ([.status.reason, .status.message,
      (.status.conditions[]? | select(.status == "False" and .type == "PodScheduled") | .message),
      (.status.containerStatuses[]? | .state.waiting // .state.terminated // empty
        | "\(.reason) \(.message // "")" + if .exitCode then " exit code \(.exitCode)" else "" end)] | map(select(. != null)) | join("; "))' <<<"$pods"
    for object in "$job" $(jq -r '.items[].metadata.name' <<<"$pods"); do
      kube get events --field-selector "involvedObject.name=$object" -o json | jq -r '.items[-5:][] | "  \(.reason): \(.message)"'
    done
  } 2>&1 | redact || true
}

summary() {
  {
    echo "### $STEP on $ENVIRONMENT: $MODE — ${state%% *}"
    echo
    [ "$MODE" = dry-run ] || [[ "$state" == Complete* ]] ||
      echo "- **It may have written a part.** Do not apply again before you know what was written: a new dry run shows what is left."
    echo "- Service version: \`${image##*:}\`, started by $ACTOR, task $(jq -r .task "$file")"
    if [ "$MODE" = dry-run ] && [ "$(jq -r .writes "$file")" = true ] && [[ "$state" == Complete* ]]; then
      echo "- **To apply:** read the output, then run again with mode \`apply\` and code \`$code\` within $DRY_RUN_HOURS hours."
    fi
  } >>"$GITHUB_STEP_SUMMARY"
}

run() {
  check_inputs
  check_file
  check_commit
  name=$(jq -r .deployment "$file")
  deployment=$(kube get deployment "$name" -o json) || fail "cannot read deployment $name in $ENVIRONMENT"
  container=$(jq -r --slurpfile file "$file" '$file[0].container // .spec.template.spec.containers[0].name' <<<"$deployment")
  jq -e --arg c "$container" 'any(.spec.template.spec.containers[]; .name == $c)' <<<"$deployment" >/dev/null || fail "deployment $name has no container $container"
  check_image
  check_no_deploy
  build_plan
  check_traffic
  jobs=$(kube get jobs -l "prod-step/deployment=$name" -o json) || fail "cannot read the jobs of $ENVIRONMENT"
  busy=$(jq -r "[.items[] | $UNFINISHED | .metadata.name] | join(\" \")" <<<"$jobs")
  [ -z "$busy" ] || fail "another step of $name is running: $busy"
  [ "$MODE" = dry-run ] || check_dry_run
  create_job
  wait_for_start
  local printed=yes
  quoted follow_output || printed=no
  if [[ "$state" != Complete* ]]; then
    explain
  elif [ "$printed" = no ] && [ "$MODE" = dry-run ]; then
    fail "the dry run finished, but you may not have seen all of its output ($(say "$(tail -1 "$work/error")")): it opens no apply. Start it again; if this repeats, the step has to print less"
  elif [ "$printed" = no ]; then
    echo "::warning::$STEP finished on $ENVIRONMENT, but its output above may not be whole"
  elif [ "$MODE" = dry-run ] && [ ! -s "$work/live" ] && [ "$(jq -r .writes "$file")" = true ]; then
    fail "the dry run printed nothing: it opens no apply, the command has to say what it would write"
  elif [ "$MODE" = dry-run ]; then
    kube label job "$job" prod-step/read=yes >/dev/null || fail "cannot mark the dry run as read: make a new one"
  fi
  summary
  [[ "$state" == Complete* ]] || fail "step $STEP failed on $ENVIRONMENT (${state#* }): see its output and the reason above"
}

# A cancelled run stops the step too: nobody would be watching it.
cancel() {
  local status=0
  check_inputs
  job=$(job_name)
  stop_job || status=$?
  case $status in
    0) echo "::warning::job $job is told to stop on $ENVIRONMENT; an apply that was running may have written a part" ;;
    2) echo "no job $job: the run was cancelled before the step" ;;
    *) fail "cannot stop job $job ($(answer)): it may still be running in $ENVIRONMENT, up to its time limit" ;;
  esac
}

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
case ${1:-} in
  run) run ;;
  cancel) cancel ;;
  *) echo "usage: step.sh run | cancel" >&2; exit 2 ;;
esac
