## 0.1.22

FEATURES:

* `packer-build` command (and job): packer runs with `BOM_BUILD_SERVICE`, `BOM_BUILD_BRANCH` and
  `BOM_BUILD_COMMIT` in its environment, from CircleCI's `CIRCLE_PROJECT_REPONAME`, `CIRCLE_BRANCH` and
  `CIRCLE_SHA1` (empty where CircleCI sets nothing). The provisioners that write an image's BOM read these,
  so none of them names the CI. A build that doesn't go through this step has to set them itself.

## 0.1.21

FEATURES:

* `packer-build` command (and job): publishes the BOM an image build leaves in
  `manifests/bom/<arch>/` beside the template. Each AMI's directory is uploaded as it is to
  `s3://<bom bucket>/<ami id>/`, so anything secret has to be out of it already, and the AMI is then tagged
  `ec2:SharedTag/Bom` with that URL, so accounts the AMI is shared with can find it. A build that leaves
  none publishes nothing, and one that leaves a BOM for an arch none of its AMIs has fails. Publishing needs:
  * A `manifest` post-processor writing `manifests/packer-manifest.json` beside the template, with
    `custom_data.arch` matching the BOM's `<arch>` (`x86_64` or `arm64` in our templates, not Debian's
    `amd64`).
  * `region` in `var`.
  * `build_account_canonical_slug` in `var`, naming the omat registry account your packer build builds
    in. Your build has to respect it: only an AMI's owner can write the tag.
  * A role and a bucket. `bom_role_param_name` (default `packer`) and `bom_bucket_param_name` (default
    `config/ServerImages/bom_bucket`) name the SSM parameters under that account's prefix that say which,
    on the command, the job and `generate-continue`.
* `enforce_bom` on the `packer-build` command and job, and on `generate-continue`: fails a build that
  made an AMI with no BOM. Off by default. A failed upload fails the build either way.

A `manifests/packer-manifest.json` or `manifests/bom` left beside the template by an earlier build is
removed before this one. The command now needs the AWS CLI, which the job already installs.

## 0.1.20

FEATURES:

* `packer-build` command (and job): when every failed build hit AWS `InsufficientInstanceCapacity`, the step
  reruns just those builds in another zone, up to 3 times. Packer picks a zone once, at random, so a
  capacity error never moved zones. Any other failure still fails on the first try. Each rerun
  sets `PKR_VAR_availability_zone` to a comma separated list of the zones AWS's error says have capacity (plus
  earlier failures, minus the zone that just failed). It only takes effect once the template declares
  `variable "availability_zone"` (default `"*"`) and uses it in its `subnet_filter`:
  `"availability-zone" = var.availability_zone`. A template that doesn't declare it gets a rerun anyway,
  with the zone left to packer's random pick (maybe the same zone). When it gives up, the step prints the
  capacity error again. A rerun repeats the base-image lookup, so a base published in between can leave
  the rerun arch on a newer base than the other.

## 0.1.19

MAINTENANCE:

* `packer-build` command (and job): the step's shell moved from an inline block into
  `src/scripts/packer_build.sh`, so shellcheck covers it and params are expanded with
  `ExpandVars` instead of being interpolated into shell. The args passed to `packer build` are
  unchanged, with one difference: a `var` entry containing spaces is now passed as a single
  `-var` argument instead of being word-split. The step now prints the final `packer build`
  args before running, since CircleCI no longer renders them into the step.

## 0.1.18

BUG FIXES:

* `packer-build` command (and job): image builds no longer fail sporadically with
  `/usr/bin/python: not found` from `ansible.legacy.setup`. If the first ssh connection
  (ansible's interpreter discovery) was lost right after boot, ansible silently fell back
  to `/usr/bin/python`, which Debian doesn't ship. The step now sets `ANSIBLE_SSH_RETRIES=5`
  so a lost connection is retried, and `ANSIBLE_PYTHON_INTERPRETER=/usr/bin/python3` so
  discovery can't pick the wrong interpreter. A playbook or inventory
  `ansible_python_interpreter` still takes precedence.

## 0.1.17

BUG FIXES:

* Params are no longer run through `eval echo`. Every script now expands `$NAME` and
  `${NAME}` from the environment and treats the rest of the value as text. Before, a
  newline-separated list (`auto_deploy_services`, `approve_deploy_services`,
  `auto_deploy_no_rollback_services`, `contexts`) dropped everything after the first line and
  ran each later line as a command, and any param containing `;`, `$(...)` or backticks ran as
  shell. Comma and newline separated lists now both work as documented.
* `generate-multi-root-continue` / `terraform-multi-root-continuation`: `roots` expands
  `$NAME` references like every other param.

Behavior change: values are no longer trimmed, whitespace-collapsed, unquoted, globbed or
tilde-expanded, and `${NAME:-default}` style forms stay literal.

## 0.1.16

ENHANCEMENTS:

* `ami-update-continuation` job (and command): new `check_environment_active` param,
  default `false`. When `true`, looks up whether `deploy_account_slug` is active and sends
  `environment-active` in `continue_params.json`, so an AMI-triggered pipeline for an
  inactive environment skips its deploy hold. The job installs the AWS cli and assumes the
  OIDC role, so it needs a context providing `AWS_ROLE_ARN`. Off, nothing changes.
* New `check-environment-active` command: the activation lookup `terraform-plan` already did,
  as its own step. It exports `ENVIRONMENT_ACTIVE` to later steps. A missing registry entry or
  parameter is active; other lookup errors fail the step.

MAINTENANCE:

* `terraform-plan` with `continuation: true` runs `check-environment-active` before
  generating `continue_params.json`. Same lookup and same output.
* `ami-update-continuation`: fix the misspelled `I_BUILI_ACCOUNT_SLUG` in the script's export.

## 0.1.15

BUG FIXES:

* `terraform-plan` with `continuation: true`: a workspace with no entry in the
  account registry (`/omat/account_registry/<workspace>`) is treated as ACTIVE,
  instead of failing the job with `ParameterNotFound`. Other registry lookup
  errors still fail the job.

## 0.1.14

ENHANCEMENTS:

* `terraform-multi-root-continuation` job (and `generate-multi-root-continue`
  command): the per-root Slack notification now links the root's plan log, the
  same artifact URL the single-root path uses, instead of the plan job.
* `terraform-slack-on-hold` job / `terraform-slack-on-hold-message` command:
  `root` now only names the root in the message; the link is always the plan
  log you pass in `plan-log-url`.
* `terraform-plan` with `continuation: true` no longer writes the `plan_job_url`
  file added in 0.1.13; the plan log URL is `plan-log-url` in `continue_params.json`.

## 0.1.13

ENHANCEMENTS:

* `terraform-multi-root-continuation` job (and `generate-multi-root-continue`
  command): new `slack_contexts` param. When set, each root with changes gets a
  `terraform-slack-on-hold` job, run with just those contexts, that runs
  alongside its approval hold (the hold doesn't wait on it). Empty (default) keeps today's output. Roots with no
  changes still get nothing, so a run with no changes posts nothing.
* `terraform-slack-on-hold` job / `terraform-slack-on-hold-message` command:
  new `root` param. When set, the message names the root and links the plan job
  instead of a plan log. Unset, the message is unchanged.
* `terraform-plan` with `continuation: true` writes a `plan_job_url` file next
  to `continue_params.json` when the plan has changes.

## 0.1.12

ENHANCEMENTS:

* New `terraform-multi-root-continuation` job (and `generate-multi-root-continue`
  command) for repos with several terraform roots. After one `terraform-plan`
  per root, it continues with an approval hold + apply for each root whose plan
  has changes, and nothing for the rest. When no root changed it ends green
  without continuing. Plans must use cache key
  `{{ .Environment.CIRCLE_WORKFLOW_ID }}-<root>-plan`; the apply restores
  from the plan job's workflow id, so a rerun-from-failed still finds it.
* `terraform-plan` command/job: new `continuation_cache_key` param (default
  unchanged, the workflow id). Several plans in one workflow need distinct
  keys, since the first save to a key wins.
* `terraform-plan` job: new `persist_root` param (default unchanged,
  `out_path`). Point it at a parent of `out_path` so parallel plans keep their
  own subdirectory in the workspace instead of overwriting each other.
* `terraform-plan` command/job: new `store_plan_artifact` param (default
  unchanged, `true`). A planfile holds data-source results in plaintext,
  including decrypted `aws_kms_secrets`; set `false` to keep it out of
  downloadable job artifacts. The continuation cache still gets it.

## 0.1.11

BUG FIXES:

* `terraform-init`: runs `terraform init -reconfigure`. The command restores a
  cache that includes `.terraform/terraform.tfstate` (the saved backend
  config), keyed only on the provider lock file, so a change to the backend
  block with an unchanged lock file failed with "Backend configuration
  changed". CI never migrates state, so the checked-in backend config now
  always wins.

## 0.1.10

BUG FIXES:

* `terraform-plan`: the `lock` param's string comparison only matched the
  literal word `false`, but CircleCI stringifies a boolean `false` to `0` when
  materializing an `environment:` block — so `lock: false` never actually
  reached `terraform plan` as `-lock=false`. Now matches both renderings.

ENHANCEMENTS:

* `terraform-plan`: logs the fully-built `terraform plan` argument string
  before running it, so a param like `lock` can be confirmed reaching the
  actual invocation rather than inferred from the env-var echo alone.

## 0.1.9

ENHANCEMENTS:

* `terraform-plan` command/job: new opt-in `lock` parameter (default `true`,
  matching existing behavior). Set to `false` for a plan whose output is
  discarded and never applied, to skip taking the state lock.

## 0.1.5

ENHANCEMENTS:

* Use CIRCLE_OIDC_TOKEN_V2 when assuming an AWS role.

## 0.1.4

BUG FIXES:

* Approval deploys might work now

## 0.1.3

BUG FIXES:

* hashicorp install might work now

## 0.1.2

BUG FIXES:

* generate-continue's default output path now aligns with terraform-continuation's default continuation path.

## 0.1.1

BUG FIXES:

* build-dependent-images might work now

## 0.1.0

Initial release.
