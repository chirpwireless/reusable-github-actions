# Reusable GitHub Actions

This repository contains a set of GitHub actions and workflows which can be used by all the teams.

## Prod steps

`run-prod-step.yml` lets a release person run a one-off step or a check of a service on prod from GitHub: a data backfill,
a counter, a link check. The step is a file in the service repository, so it goes through the usual review.

**Not for** money, Zitadel, people's rights, or deleting and rewriting customers' data. Only the services listed in the
workflow have steps; a new one is a change here.

### Describe a step

`deploy/steps/<name>.json` in `main` of the service:

```json
{
  "description": "Bind legacy devices to classifier classes",
  "task": "CHIRP-1234",
  "deployment": "resource-inventory-service",
  "command": ["/usr/bin/resource-inventory-service", "bind-device-classes"],
  "args": ["--created-before", "2026-12-01T00:00:00Z"],
  "environments": ["dev", "kiloiot-dev", "prod", "kiloiot-prod"],
  "writes": true,
  "timeout_minutes": 30
}
```

Optional: `container` (the first one by default) and `memory` (up to `8Gi`).

- The command is a command of the service, in its image. Without `--apply` it only reports; `--apply` is added on an apply
  run and is the only difference between the two. `"writes": false` is a check: it has no apply run.
- The output goes to GitHub, where every reader of the repository sees it: counters and ids only. Test that in the
  service. Emails, phones, tokens and passwords are cut from the output, but this is a net, not a permission.
- The pull request says what the step changes and how to undo it, and has code-review and security verdicts on its head.

### Run it

1. Merge the step into `main` and let the service roll out: the step runs in the image that is live.
2. Actions, **Prod step**, branch `main`, mode `dry-run`. Read the output.
3. Run again with mode `apply` and the code from the summary of the dry run. The code is good for 24 hours and one apply,
   and only while the step, the service version, its settings and the environment are the same.

The step runs as a Job with the image, settings and secrets of the running service. It gets no traffic, is not retried,
and stops at its time limit or when the run is cancelled. It does not start while the service is being deployed; a deploy
or a rollback during a step goes ahead, the step finishes on its own image. Who ran what is in the runs of the workflow
and in the deployments of the environments `prod-steps` and `kiloiot-prod-steps`.

What this does not catch: a command that writes without `--apply`. That is on the review of the step.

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
