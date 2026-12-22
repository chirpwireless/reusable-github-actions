#!/usr/bin/env bash
# Runs a one-off step of a service as a Job copied from its running Deployment. README, "Prod steps", has the rules.
# Usage: step.sh run | cancel; everything else comes from the environment (action.yaml).
set -euo pipefail

STEPS_DIR=deploy/steps
DRY_RUN_HOURS=24
KEEP_SECONDS=$((7 * 24 * 3600))
START_SECONDS=600
POLL_SECONDS=${POLL_SECONDS:-5}

say() { printf '%s' "$1" | tr -d '\r\n'; }
fail() { printf '::error::%s\n' "$(say "$1")"; exit 1; }
kube() { kubectl -n "$ENVIRONMENT" "$@"; }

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
    elif ((.command + .args) | any(.[]; test("^--?(apply|delete|remove|force|write|commit|execute)(=|$)|^--?dry-run=(false|0|f)$"; "i")))
      then "names a flag that writes: a step writes only by --apply, which is added on an apply run"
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
  local tag built commit
  image=$(jq -er --arg c "$container" '.spec.template.spec.containers[] | select(.name == $c) | .image' <<<"$deployment")
  tag=${image%@*}; tag=${tag##*:}
  [[ "$image" == ghcr.io/chirpwireless/* && "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+-([0-9a-f]{7})(-|$) ]] || fail "cannot tell the commit of the running image $image"
  built=${BASH_REMATCH[1]}
  commit=$(git log -1 --format=%H -- "$file")
  [ -n "$commit" ] || fail "$file is not committed"
  git merge-base --is-ancestor "$commit" "$built" 2>/dev/null ||
    fail "$ENVIRONMENT runs $tag, which does not have the current step $STEP: deploy the service first"
}

# The pod keeps the labels of the service, because network policies choose by them, and is never Ready, so no Service sends it traffic.
build_plan() {
  plan=$(jq -cS --arg container "$container" --arg step "$STEP" --arg environment "$ENVIRONMENT" --slurpfile file "$file" \
    --arg digest "$(sha256sum <"$file")" '
    $file[0] as $f
    | {digest: $digest, step: $step, environment: $environment, task: $f.task, writes: $f.writes, deadline: ($f.timeout_minutes * 60),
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
check_no_deploy() {
  local hooks
  jq -e '(.spec.replicas // 1) as $want | .status.observedGeneration == .metadata.generation
    and ((.status.updatedReplicas // 0) == $want) and ((.status.replicas // 0) == $want) and ((.status.availableReplicas // 0) == $want)' \
    <<<"$deployment" >/dev/null || fail "$name is being deployed or is not healthy: wait until all its pods are ready"
  hooks=$(kube get jobs -l "app.kubernetes.io/instance=$(jq -r '.metadata.labels["app.kubernetes.io/instance"] // .metadata.name' <<<"$deployment")" -o json |
    jq -r '[.items[] | select((.status.active // 0) > 0 and (.metadata.labels["prod-step/name"] | not)) | .metadata.name] | join(" ")')
  [ -z "$hooks" ] || fail "$name is being deployed, its job runs: $hooks"
}

check_traffic() {
  local open
  open=$(kube get services -o json | jq -r --argjson labels "$(jq .labels <<<"$plan")" '
    [.items[] | select(.spec.publishNotReadyAddresses == true and (.spec.selector // {}) != {})
     | select(.spec.selector | to_entries | all(.[]; $labels[.key] == .value)) | .metadata.name] | join(" ")')
  [ -z "$open" ] || fail "services $open send traffic to pods that are not ready, the step would get it"
}

check_dry_run() {
  [ "$CODE" = "$code" ] ||
    fail "the code is not the one of a dry run of this step on this version: it is mistyped, or the step, the service version or its settings changed. Make a new dry run"
  jq -e --arg hash "$hash" --argjson hours "$DRY_RUN_HOURS" '
    def mode($m): [.items[] | select(.metadata.labels["prod-step/plan"] == $hash and .metadata.labels["prod-step/mode"] == $m)];
    ([mode("apply")[].metadata.creationTimestamp | fromdate] | max // 0) as $applied
    | [mode("dry-run")[] | select(any(.status.conditions[]?; .type == "Complete" and .status == "True")) | .status.completionTime | fromdate]
    | any(.[]; . > $applied and . > now - $hours * 3600)' <<<"$jobs" >/dev/null ||
    fail "no successful dry run of this step in the last $DRY_RUN_HOURS hours that was not used yet: every apply needs its own dry run"
}

create_job() {
  local suffix=dry
  [ "$MODE" = dry-run ] || suffix=apply
  job=step-$STEP-$suffix-$RUN_ID-$RUN_ATTEMPT
  jq --arg job "$job" --arg mode "$MODE" --arg hash "$hash" --arg name "$name" --arg actor "$ACTOR" --arg run "$RUN_URL" \
    --arg commit "$(git rev-parse HEAD)" --argjson keep "$KEEP_SECONDS" '
    {"prod-step/name": .step, "prod-step/mode": $mode, "prod-step/plan": $hash, "prod-step/deployment": $name} as $labels
    | {"prod-step/actor": $actor, "prod-step/run": $run, "prod-step/commit": $commit, "prod-step/task": .task} as $notes
    | {apiVersion: "batch/v1", kind: "Job",
       metadata: {name: $job, labels: $labels, annotations: $notes},
       spec: {backoffLimit: 0, ttlSecondsAfterFinished: $keep, activeDeadlineSeconds: .deadline,
         template: {
           metadata: {labels: (.labels + $labels), annotations: ($notes + {"cluster-autoscaler.kubernetes.io/safe-to-evict": "false"})},
           spec: (if $mode == "apply" then .spec.containers[0].args += ["--apply"] else . end | .spec)}}}' <<<"$plan" |
    kube create -f - >/dev/null
  echo "PROD_STEP_JOB=$job" >>"$GITHUB_ENV"
  echo "Job $job in $ENVIRONMENT: $STEP, $MODE, started by $ACTOR"
}

job_state() {
  kube get job "$job" -o json | jq -r '[.status.conditions[]? | select(.status == "True" and (.type == "Complete" or .type == "Failed"))][0] | if . == null then "Running" else .type + " " + (.reason // "") end'
}

# GitHub keeps the output and every reader of the repository sees it. A net, not a permission to print people's data.
redact() {
  sed -uE -e 's#(://)[^/@[:space:]]+@#\1[credentials]@#g' -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/[email]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]+)*/[token]/g' -e 's/([Bb]earer|[Bb]asic) +[A-Za-z0-9._~+\/=-]{8,}/\1 [token]/g' \
    -e 's/((password|passwd|secret|token|api[_-]?key)"?[=:] *"?)[^",[:space:]]+/\1[hidden]/Ig' \
    -e 's/\+[0-9][0-9 ()-]{6,}[0-9]/[phone]/g'
}

# The output is the service's: the runner must not read workflow commands in it.
follow() {
  local token waited=0 since=() phase
  token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  state=Running
  while [ "$state" = Running ]; do
    phase=$(kube get pods -l "job-name=$job" -o json | jq -r '.items[0].status.phase // "Pending"')
    [ "$phase" = Pending ] || break
    [ "$waited" -lt "$START_SECONDS" ] || { kube delete job "$job" --wait=false >/dev/null; fail "the step did not start in $((START_SECONDS / 60)) minutes and is removed: see the events of job $job"; }
    sleep "$POLL_SECONDS"; waited=$((waited + POLL_SECONDS)); state=$(job_state)
  done
  echo "::stop-commands::$token"
  while :; do
    kube logs -f "job/$job" "${since[@]}" 2>&1 | redact || true
    state=$(job_state)
    [ "$state" = Running ] || break
    since=(--since="$((POLL_SECONDS + 1))s"); sleep "$POLL_SECONDS"
  done
  printf '\n::%s::\n' "$token"
}

summary() {
  {
    echo "### $STEP on $ENVIRONMENT: $MODE — ${state%% *}"
    echo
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
  jobs=$(kube get jobs -l "prod-step/deployment=$name" -o json)
  busy=$(jq -r '[.items[] | select((.status.active // 0) > 0) | .metadata.name] | join(" ")' <<<"$jobs")
  [ -z "$busy" ] || fail "another step of $name is running: $busy"
  [ "$MODE" = dry-run ] || check_dry_run
  create_job
  follow
  summary
  [[ "$state" == Complete* ]] || fail "step $STEP failed on $ENVIRONMENT (${state#* }): see its output above"
}

case ${1:-} in
  run) run ;;
  # A cancelled run stops the step too: nobody would be watching it.
  cancel)
    [ -n "${PROD_STEP_JOB:-}" ] || exit 0
    [ "$(job=$PROD_STEP_JOB job_state)" != Running ] || kube delete job "$PROD_STEP_JOB" --wait=false
    ;;
  *) echo "usage: step.sh run | cancel" >&2; exit 2 ;;
esac
