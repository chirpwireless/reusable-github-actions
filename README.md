# Reusable GitHub Actions

This repository contains a set of GitHub actions and workflows which can be used by all the teams.

## Prod steps

`run-prod-step.yml` lets a release person (the list in `prod-deploy-gate.yml`) run a one-off step or a check of a service
from GitHub: a data backfill, a counter, a link check. `prod` is Chirp, `kiloiot-prod` is Kilo; each has its own dry run and
apply. The step is a file in the service repository, so it goes through the usual review.

**Not for** money, Zitadel, people's rights, or deleting and rewriting customers' data. Only the services listed in the
workflow have steps; a new one is a change here.

### Describe a step

`deploy/steps/<name>.json` in the service:

```json
{
  "description": "Bind legacy devices to classifier classes",
  "task": "CHIRP-1234",
  "deployment": "resource-inventory-service",
  "command": ["/usr/bin/resource-inventory-service", "bind-device-classes"],
  "args": ["--created-before", "2026-12-01T00:00:00Z", "--report", "/dev/stdout"],
  "environments": ["dev", "kiloiot-dev", "prod", "kiloiot-prod"],
  "writes": true,
  "timeout_minutes": 30
}
```

Optional: `container` (the first one by default) and `memory` (up to `8Gi`).

- The command is a command of the service, in its image. Without `--apply` it only reports; `--apply` is added on an apply
  run and is the only difference between the two. `"writes": false` is a check: it has no apply run.
- **A command that writes by default is changed first**, so that it writes only with `--apply`. In resource-inventory-service
  these are `migrate-photos`, `migrate-widget-scene-urls`, `republish-device-config` and `strip-codec-comments`. Nothing here
  can tell that a command writes on a dry run: that is on the review of the step.
- The output goes to GitHub, where every reader of the repository sees it: counters and ids only. Test that in the
  service, and keep it far under 10 MB: a dry run that prints more, or
  nothing at all, opens no apply. More than 10 MB in the first seconds
  loses its beginning, and the run does not notice: print totals, not rows. Emails, phones, tokens and passwords are cut from the output, but this is a net, not a permission.
- The pull request says what the step changes and how to undo it, and has code-review and security verdicts on its head.

### Run it

1. Merge the step into the development branch and let it roll out. GitHub shows **Prod step** in Actions only when the
   workflow is on the default branch. Try the step on `dev` and `kiloiot-dev`, started from that branch.
2. Merge it into `main` and let the service roll out on prod: the step runs in the image that is live.
3. Actions, **Prod step**, branch `main`, mode `dry-run`. Read the output.
4. Run again with mode `apply` and the code from the summary of the dry run. The code is good for 24 hours and one apply,
   and only while the step, the service version, its settings and the environment are the same. Values in Secrets and
   ConfigMaps are not compared: after changing one, make a new dry run.

| You see | It means |
|---|---|
| the step failed, or the run was cancelled | The step is stopped, unless the run says that it could not stop the job. A part may be written. Make a new dry run: it shows what is left |
| "may still be running as job ...", "did not confirm job ..." | GitHub lost the cluster, not the step. Start a new dry run later: it is refused while that job runs, and then shows what is left |
| "you may not have seen all of its output" | The connection to the log broke. The dry run gives no code: start it again |
| "is not the one on this branch" | The live version does not have this step yet: merge and roll out first |
| a third run cancelled the waiting one | One step runs per service and environment, one waits |

The step runs as a Job with the image, settings and secrets of the running service, without its init containers and
sidecars. It gets no traffic, is not retried, and stops at its time limit (counted after up to 10 minutes to start) or when
the run is cancelled. It does not start while the service is being deployed; a deploy or a rollback during a step goes ahead,
the step finishes on its own image. If the runner itself dies, the step goes on to its time limit.

Who ran what: the runs of the workflow, the deployments of the environments `prod-steps` and `kiloiot-prod-steps`, and for a
week the Job in the cluster.

### Connect a service

Add it to `SERVICES` in `run-prod-step.yml` and put this into `.github/workflows/prod-step.yml` of the service:

```yaml
name: Prod step
run-name: "${{ inputs.step }}: ${{ inputs.mode }} on ${{ inputs.environment }}"

on:
  workflow_dispatch:
    inputs:
      step:
        description: "Name of the file in deploy/steps, without .json"
        required: true
        type: string
      environment:
        required: true
        type: choice
        options: [dev, kiloiot-dev, prod, kiloiot-prod]
      mode:
        description: "Start with dry-run"
        required: true
        type: choice
        options: [dry-run, apply]
      code:
        description: "Only for apply: the code from the summary of the dry run"
        type: string

permissions:
  contents: read

jobs:
  step:
    uses: chirpwireless/reusable-github-actions/.github/workflows/run-prod-step.yml@main
    with:
      step: ${{ inputs.step }}
      environment: ${{ inputs.environment }}
      mode: ${{ inputs.mode }}
      code: ${{ inputs.code }}
```
