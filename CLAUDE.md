# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Centralized Docker Compose Workflow Management

This repository contains **reusable GitHub Actions workflows** that provide centralized CI/CD automation for Docker Compose environments. The goal is to eliminate code duplication while maintaining environment-specific configurations.

### Repository Purpose

**compose-workflow** serves as a centralized workflow hub providing reusable CI/CD workflows for Docker Compose deployments across multiple repositories. All caller repos (`docker-piwine`, `docker-piwine-office`; `docker-zendc` was decommissioned and archived, 2026-10) deploy via **self-hosted GitHub Actions runners** that live on the deployment hosts themselves — there is no longer any SSH-from-CI deploy path. (Migrated to self-hosted runners 2026-05-02; to add another host see [`docs/superpowers/runbooks/adding-a-new-host.md`](docs/superpowers/runbooks/adding-a-new-host.md).)

### Workflow Architecture

Six workflows live in `.github/workflows/`. `compose-lint.yml`, `compose-security.yml`, `compose-notify.yml` and `deploy.yml` are reusable (callers use them through `workflow_call`); `workflow-lint.yml` and `zizmor.yml` check this repo itself.

#### 1. Compose Lint Workflow (`compose-lint.yml`)
- **Purpose**: Validates Docker Compose files
- **Features**:
  - YAML linting with yamllint
  - Docker Compose validation
  - Parallel execution of all validation tasks
  - Returns results that `compose-notify.yml` reports to Discord
- **Runs on**: GitHub-hosted Ubuntu runners (no host access required for lint)
- **Key inputs**:
  - `stacks` — JSON array of stack names to lint
  - `webhook-url` — 1Password reference to Discord webhook
  - `repo-name` — Repository name for notifications
  - `target-repository`, `target-ref` — Checkout coordinates
  - `discord-user-id` — 1Password reference to Discord user ID for failure mentions

#### 2. Security and Notify Workflows (`compose-security.yml`, `compose-notify.yml`)
- `compose-security.yml` runs the Trivy IaC config scan on the caller repo and outputs `trivy-result`
- `compose-notify.yml` posts one Discord summary from the scan, arbitre and stack-lint results

#### 3. Deploy Workflow (`deploy.yml`)
- **Purpose**: Deploys to caller repo's host via a self-hosted runner that lives on the host itself
- **Runs on**: `[self-hosted, <runner-label>]` (e.g. `[self-hosted, piwine]`)
- **5 jobs** (consolidated 2026-04-30 from a prior 11-job structure — single-runner concurrency=1 means matrices serialize anyway):
  1. **`prepare`** — discover stacks, capture previous SHA, classify removed/existing/new, detect critical stacks
  2. **`deploy`** — skip-gate, teardown removed, update tree from workspace (no `git fetch` from origin needed; runner has no GitHub creds), 1P configure, multi-registry login (ghcr/dockerhub/gitlab/gitlab-zenterprise), ensure shared networks (optional), existing stacks, new stacks, cleanup-on-failure, summary outputs
  3. **`health-check`** — validate critical stacks via inline `docker compose ps -a` parsing (no separate script). Skips one-shot exit-0 containers (e.g. migration sidecars gated via `service_completed_successfully`)
  4. **`rollback`** — if `deploy` or `health-check` failed, reverts only the failed stacks when every changed path is inside a stack directory; otherwise `git reset --hard <previous_sha>` + redeploy
  5. **`notify`** — Discord webhook with status, pipeline icon line, and PR comment posting (when invoked from a PR-triggering chain)
- **Key inputs**:
  - `runner-label` — e.g. `piwine`, `piwine-office`. Combined with implicit `self-hosted`
  - `live-repo-path` — absolute path on the runner host (typically `/opt/compose`)
  - `repo-name`, `webhook-url`, `discord-user-id`, `target-ref`
  - (`has-dockge` / `live-dockge-path` were removed after dockge was retired on every host, 2026-10; callers must not pass them)
  - `shared-networks` — space-separated cross-stack networks (e.g. `"proxy backup"` on piwine), created by `ensure-shared-networks.sh` in both `deploy` and `rollback` before any `up`; labelled `com.compose-workflow.shared=true` so `docker-prune` skips them
  - `force-deploy` — skip the "already at target SHA" gate
  - `force-recreate` — pass `--force-recreate` to every `up` (implies `force-deploy`; rollback never force-recreates)
  - `auto-detect-critical` — read `com.compose.tier: infrastructure` labels (default: true)
  - `critical-services` — manual JSON array (when auto-detect is false)
  - `image-pull-timeout`, `service-startup-timeout` — bound long pulls/waits
  - `image-pull-attempts` — retries for a stack's image pull (default: 3);
    absorbs transient registry throttles like ghcr.io's `toomanyrequests`
  - `failed-container-log-lines` — diagnostic log tail size on failure (default: 50)
  - every `up --wait` also carries `--wait-timeout` at 90% of
    `service-startup-timeout`, so Compose exits on its own terms before the
    external `timeout` SIGKILLs it mid-recreate

#### 4. Workflow Lint (`workflow-lint.yml`)
- **Purpose**: yamllint + arbitre for the workflow files themselves, shellcheck for `scripts/`, plus a `test` job that runs every `scripts/testing/test-*.sh` (new test scripts are picked up by the pattern; manual helpers must not be named `test-*`)

#### 5. zizmor (`zizmor.yml`)
- **Purpose**: GitHub Actions security lint for this repo's own workflows; fails on any finding at medium severity or above
- A copy of the fleet's canonical workflow in owine/renovate-config (README, zizmor: GitHub Actions security lint), which also holds the ignore policy (inline `# zizmor: ignore[rule] <reason>` first). No `version:` input: the zizmor-action digest pins the CLI through its in-tree lockfiles, and the Action's Renovate bump moves both
- Template expressions never go straight into `run:`; pass them through step `env:` and read them as shell variables

### Why this design

A prior attempt (~2026-04-27) used `tailscale/github-action` to dial *into* hosts from GitHub-hosted runners and SSH from there. Sudo friction with the Tailscale action and SSH-key juggling led to the rewrite: put the runner *on* the host as a `deploy` user (member of `docker` and the admin's group, via `safe.directory` for the admin-owned `/opt/compose` tree). Eliminates the entire SSH-key/Tailscale/sudo-rule class of issues, and removes all network round trips during a deploy except registry pulls and 1P calls.

## Workflow Configuration

### Required Secrets

Calling repositories need exactly **one** secret:

- `OP_SERVICE_ACCOUNT_TOKEN` — 1Password service account token. Used by both lint (`compose-lint.yml` registry credentials, `compose-notify.yml` Discord webhook) and `deploy.yml` (for `op run` env-file resolution + multi-registry credentials + Discord webhook).

The previously-required `SSH_USER` / `SSH_HOST` secrets were deleted from all three caller repos on 2026-05-03; only `OP_SERVICE_ACCOUNT_TOKEN` remains.

### Repository Structure Requirements

Calling repos must have:

```
├── .yamllint                     # yamllint configuration
├── compose.env                   # env file with op:// references
├── .github/
│   ├── actionlint.yaml           # declares the runner-label (`piwine`, etc.); arbitre reads it
│   └── workflows/
│       ├── lint.yml              # calls compose-lint.yml
│       └── deploy.yml            # calls compose-workflow's deploy.yml
├── stack1/
│   └── compose.yaml
├── stack2/
│   └── compose.yaml
└── ...
```

`actionlint.yaml` declares the runner label. arbitre, the workflow linter, reads it too (the filename is the one its predecessor used). A job with a bare `runs-on: <label>` fails lint with "label X is unknown" if the label isn't listed. arbitre doesn't check a label written next to `self-hosted`, so a typo in `[self-hosted, <label>]` passes lint and the job just queues:

```yaml
self-hosted-runner:
  labels:
    - <runner-label>
```

### Self-hosted runner host requirements

For `deploy.yml` to function, the host must have:

| Tool | Why |
|---|---|
| `docker` | Compose ops |
| `jq` | JSON parsing in workflow steps |
| `timeout` (coreutils) | Bound long pulls/waits |
| `gh` | Commit message lookups in notify job |
| `op` (1Password CLI) | env-file resolution at deploy time |

Plus a `deploy` user running the GitHub Actions runner as a systemd service, in the `docker` group and the admin's group, with `safe.directory` configured for the live tree. See `docs/superpowers/runbooks/self-hosted-runner-migration.md` for the full host-prep playbook (path ownership pattern, setgid, `umask 002` for both admin and runner users).

### Healthcheck Requirements for --wait Flag

`deploy.yml` invokes `docker compose up --wait`, which only verifies services that have healthchecks defined. Services without healthchecks will start but won't gate the deploy. Patterns:

```yaml
# HTTP/Web Services
healthcheck:
  test: ["CMD-SHELL", "curl -f http://localhost:PORT || exit 1"]
  interval: 30s
  timeout: 10s
  start_period: 60s
  retries: 3

# Database (PostgreSQL)
healthcheck:
  test: ["CMD-SHELL", "pg_isready -U ${DB_USER}"]
  interval: 5s
  timeout: 5s
  retries: 5
```

### One-shot containers must exit 0

Services gated via `service_completed_successfully` (alembic migrations, db seeds, etc.) end up in state `exited` after `up --wait` settles. The health-check job's jq selector treats `exited + ExitCode=0` as success, not failure — so one-shot completion gates do not trip the rollback path. If you add a one-shot, ensure it can actually exit zero in the happy case.

### Discord Webhook Configuration

Webhook URLs are stored in 1Password and referenced at workflow-call time:

```yaml
webhook-url: "op://Docker/discord-github-notifications/<env>_webhook_url"
```

The notify job uses `1password/load-secrets-action` to resolve the reference, sends via `sarisia/actions-status-discord`, and unloads at the end.

### Critical Stack Auto-Detection

The deploy workflow auto-detects critical stacks by scanning each stack's `compose.yaml` for labels on any service:

```yaml
services:
  traefik:
    labels:
      com.compose.tier: "infrastructure"   # marks the *stack* as critical
      # OR
      com.compose.critical: "true"
```

Values may be unquoted, double- or single-quoted, in block map form or list form (`- com.compose.tier=infrastructure`); commented-out lines, unpaired quotes and other values never match (flow-style `{…}` label maps are not recognised). Covered by `scripts/testing/test-detect-critical-stacks.sh` — re-run it after touching the matcher.

The `prepare` job's `detect-critical-stacks.sh` builds a JSON array of stacks containing such labels; `health-check` uses it to decide which stacks gate the rollback. To override:

```yaml
with:
  auto-detect-critical: false
  critical-services: '["stack1", "stack2"]'
```

Examples of stacks typically marked critical:
- **Reverse proxies** (`swag`, `traefik`) — all external access depends on them
- **Container management** (`portainer`) — needed for manual intervention if other stacks fail
- **Authentication** (`authelia`) — SSO gateway
- **Monitoring** (`dozzle`, `beszel`) — operational visibility

### Disabling stacks and services

Two mechanisms with different scopes. Full operational walkthrough lives in [README.md](README.md#disabling-stacks-and-services); only the AI-relevant gotchas appear here.

- **Stack-level:** a `<stack>/.disabled` marker file. The `Discover stacks` step in `deploy.yml` and the detectors in `detect-stack-changes.sh` both have special-case handling that depends on the "effectively present" predicate (`compose.yaml` exists ∧ `.disabled` does not). Don't change either without re-running the test harness at `scripts/testing/test-detect-stack-changes.sh` — it covers all 8 transition rows including the regression-prone born-disabled and delete-while-disabled cases.
- **Service-level:** commenting out the service block in `compose.yaml`. No workflow code is involved — `docker compose up --wait --remove-orphans` (already on every `up` call in `deploy.yml`) handles the teardown.

Design spec: `docs/superpowers/specs/2026-05-26-disabled-stacks-design.md`.

## Modular Scripts

### `scripts/linting/`

Used by `compose-lint.yml`:

- **`lib/env-helpers.sh`** — `create_temp_env()` generates temporary .env files with placeholders, eliminating env warnings during compose validation
- **`lib/common.sh`** — colored logging, `validate_stack_name`, GitHub Actions output helpers
- **`validate-stack.sh`** — parallel YAML lint + `docker compose config` per stack
- **`validate-image-platforms.sh`** — checks that each digest-pinned image publishes a manifest for the target platforms
- **`validate-renovate.sh`** — runs `renovate-config-validator` on a repo's Renovate config

### `scripts/deployment/`

Used by `deploy.yml`. The deploy/health/rollback logic is **inlined as workflow steps**, so this directory is small:

- **`lib/common.sh`** — colored logging, `validate_stack_name` / `validate_sha` / `validate_op_reference`, GitHub Actions output helpers
- **`detect-stack-changes.sh`** — three-method detection (git diff, tree comparison, discovery analysis) for removed/existing/new stacks. Runs locally on the runner against the workspace checkout (which has full history + GitHub creds), then the workflow uses the classifications to drive teardown / sequential deploy. Cleanup of removed stacks happens in the workflow's `Teardown removed stacks` step, not in this script.
- **`detect-critical-stacks.sh`** — scans for `com.compose.tier: infrastructure` labels, emits JSON array
- **`build-pr-comment.sh`** — builds the deploy-status PR comment body (called by `post-pr-comments.sh`)
- **`post-pr-comments.sh`** — posts or updates that comment on every merged PR between the previously deployed commit and the target, since one deploy can contain several PRs merged seconds apart. Covered by `scripts/testing/test-post-pr-comments.sh`
- **`classify-rollback-scope.sh`** — decides whether a failed deploy can be rolled back `per-stack` or needs `whole-tree`; anything uncertain is `whole-tree`. Covered by `scripts/testing/test-classify-rollback-scope.sh`
- **`holds.sh`** — remembers a rolled-back stack (`<live>/.git/compose-holds.json`: last good + failed commit) and keeps it on the good version until its directory changes. Commands: `apply`, `last-good`, `restore`, `record`, `settle`, `list`. Covered by `scripts/testing/test-holds.sh`
- **`preexisting-unhealthy.sh`** — `classify` (before/after `compose ps` snapshots → `preexisting`|`fail`), `converged` (desired config hash + image ID per service vs. the containers' labels) and `readiness` (non-exempt containers → `ready`|`pending`|`failed`). Lets an existing stack pass when the only failing containers were already failing before `up` and kept their container ID. Installed to `$RUNNER_TEMP/preexisting/` with `lib/common.sh`, since `.compose-workflow` is only re-fetched after the target checkout when `shared-networks` is set. Doubt resolves to `fail`. Covered by `scripts/testing/test-preexisting-unhealthy.sh`
- **`ensure-shared-networks.sh`** — idempotently creates the `shared-networks` bridge networks outside any Compose project. Run by `deploy` and `rollback` when that input is set, from their compose-workflow checkout (at `job.workflow_sha`); `deploy`'s own target checkout runs `git clean -ffdx`, so `deploy` checks compose-workflow out twice (once for the compose project helper, before the target checkout, and again for this script)

The previously-existing `deploy-stacks.sh`, `health-check.sh`, `rollback-stacks.sh`, `cleanup-stack.sh`, and `lib/ssh-helpers.sh` were removed when the SSH-based reusable workflow was retired in favor of the inline-step approach now in `deploy.yml` — their logic lives directly in the workflow file.

## Development Commands

```bash
# Lint workflow files
uvx arbitre@3.2.0 --profile correctness   # lints .github/workflows/ by default
yamllint --strict .github/workflows/*.yml

# Lint deployment scripts
shellcheck scripts/deployment/*.sh scripts/linting/*.sh

# GitHub Actions security lint (zizmor), as CI runs it. <version> = the first
# line of CI's zizmor step log (owine/renovate-config README, zizmor)
GH_TOKEN=$(gh auth token) uvx zizmor@<version> --min-severity medium .

# Unit tests for scripts/deployment + scripts/linting (CI: workflow-lint.yml's
# `test` job runs every scripts/testing/test-*.sh). No Docker needed: each test
# stubs docker/yamllint/npx on PATH; test-validate-renovate.sh's fixture half
# runs the real validator via npx (SKIP_RENOVATE_VALIDATOR=1 skips it offline)
for t in scripts/testing/test-*.sh; do bash "$t" || exit 1; done

# Manual helpers (not part of the test loop)
./scripts/testing/simulate-workflow.sh
./scripts/testing/validate-compose.sh
```

### Validating compose files in a caller repo

```bash
yamllint --strict --config-file .yamllint stack/compose.yaml
docker compose -f stack/compose.yaml config
```

## Workflow Features

### Lint Pipeline

- Secret scanning is NOT a workflow step: the GitGuardian GitHub App checks every PR, and GitHub secret scanning + push protection cover the repos. `compose-security.yml` runs only the Trivy IaC scan (ggshield removed 2026-12)
- yamllint formatting validation
- `docker compose config` syntax validation
- Single `lint` job: arbitre runs as a step, then every stack is validated sequentially in one runner (a `failed=()` loop preserves the old matrix's `fail-fast: false` without per-stack runner startup). Posts one `lint / lint` status check.
- Discord notifications

### Deploy Pipeline

- **Smart deployment** — skips if `/opt/compose` HEAD already matches target SHA (override with `force-deploy`)
- **Per-stack failure isolation** — `set +e` + `failed=()` array within the deploy loop matches the prior matrix's `fail-fast: false`
- **Per-stack timeout** — `timeout $SERVICE_STARTUP_TIMEOUT` inside each loop iteration (not step-level — that would apply to the whole loop)
- **Native health verification** — `docker compose up --wait` for atomic readiness
- **Pre-existing unhealthy tolerance** — `up --wait` gates on every service in the project, so a container that was already unhealthy before the deploy and that the deploy never recreated would otherwise fail the stack and trigger a rollback that can't fix it. For existing stacks the deploy job snapshots `compose ps` before `up`; if `up` fails, every failing container kept its container ID and was already failing in that snapshot, and `up` still applied the commit (every service's container carries the `config --hash` and image ID Compose wants, no orphans left), the rest of the stack is polled to readiness without them, within the same per-stack `service-startup-timeout` as `up`, and the stack passes with a warning. The health-check job skips those container IDs (not service names, so a recreated container is checked again) and the Discord message lists them under **Unhealthy before deploy (left as-is)**. Anything else, including a Compose run killed by the external `timeout`, fails as before. Logic: `scripts/deployment/preexisting-unhealthy.sh`, tests: `scripts/testing/test-preexisting-unhealthy.sh`.
- **Multi-registry auth** — single `1password/load-secrets-action` step pulls all four registry credential pairs, four `docker/login-action` steps with `logout: false` and `continue-on-error: true` so a single misconfigured registry doesn't block deploys that may not pull from it
- **Sequential existing-then-new** — new stacks only deploy if existing stacks succeeded
- **No-env compose calls** — `ps`/`logs`/`down` run without `op run`, so they go through `compose_p` from `scripts/deployment/lib/compose-project.sh` (each of `deploy`, `health-check`, `rollback` checks out compose-workflow at `job.workflow_sha` and copies it to `$RUNNER_TEMP/compose-project.sh`). It resolves the stack's Compose project(s) from the containers' `com.docker.compose.project.working_dir` label (all distinct matches) and runs `docker compose -p <project>` from `/` for each, so the stack's compose file — whose syntax may need `${VARS}` — is never parsed. With no containers under the stack dir it falls back to the normalised stack name only if every container of that project came from a dir also named `<stack>` (a stale label from an older checkout; `::warning::`); a same-named project from any other dir is left alone (`::warning::`). Covered by `scripts/testing/test-compose-project.sh`
- **Failure diagnostics** — on stack failure or health failure, dumps `docker compose ps -a`, `docker inspect` of `.State.Health.Log` (probe history with exit codes + stdout), and `docker compose logs --tail N` scoped to the failing service
- **Automatic rollback** — if deploy or health-check failed, reverts only the failed stacks when every changed path is inside a stack directory (`classify-rollback-scope.sh`); otherwise `git reset --hard <previous_sha>` + redeploy
- **One deploy per merge** — callers trigger on `push` to main with `concurrency: queue: max`, wait for that commit's Lint run, and pass `target-ref: ${{ github.sha }}`, so PRs merged together deploy one at a time in merge order. As a backstop the skip-gate skips a target that is an ancestor of the live commit; `force-deploy` overrides that
- **Holds after a rollback** — a stack rolled back per-stack stays on its last good version on later deploys, instead of retrying the bad one each time (which failed outside the change set, forced a whole-tree rollback, and undid the unrelated update). Any change in the stack's directory releases it; `force-deploy` retries it as is. If it fails again it returns to the last version that worked, not to `previous_sha`. No hold is recorded if the old version doesn't come back healthy, or after a whole-tree rollback. Held stacks skip the image pull, deploy green with a `::warning::`, and are listed in Discord under **Held after rollback**. A held stack runs its old compose file with the current `compose.env`, so don't remove variables it still needs
- **Discord notifications** — pipeline-status icon line, removed-stacks list, commit link, user mention on failure

## Security Integration

### Secret Management

- All secrets use 1Password references (`op://Vault/Item/field`)
- GitGuardian GitHub App (PR checks) + GitHub push protection catch accidental secret commits
- 1Password service account token provides CI/CD access
- Secrets resolve at runtime via `op run --env-file=…` and `1password/load-secrets-action`
- Every `1password/load-secrets-action` call pins the op CLI it installs: `version: "X.Y.Z"  # renovate: datasource=docker depName=1password/op`. Renovate's github-actions manager doesn't read that input, so a trailing-annotation customManager in `.github/renovate.json` tracks it (copied from owine/renovate-config). Keep the trailing-comment form on any new call. The action skips installing when `op` is already on PATH, so on the self-hosted deploy runners the host's `op` is what runs
- Multi-registry credentials (ghcr/dockerhub/gitlab/gitlab-zenterprise) cached in the runner host's `~/.docker/config.json` via `docker/login-action` with `logout: false`

### Network model

- **No inbound network access required for deploys** — the runner is on the host. CI never connects *to* the host; the host pulls jobs *from* GitHub.
- **Outbound network** — runner → GitHub Actions API, runner → image registries, runner → 1Password, runner → Discord webhook
- **No Tailscale dependency** — the prior SSH-based path required Tailscale for zero-trust networking; the self-hosted runner approach makes this unnecessary

### Input Security

- Stack names validated against `^[a-zA-Z0-9._-]+$` before use in compose calls
- Target refs validated as 40-char hex SHAs
- Webhook URLs validated for 1Password format

## Workflow Maintenance

### Updating Workflows

1. Run `uvx arbitre@3.2.0 --profile correctness`, `yamllint --strict` and zizmor (see Development Commands) on the modified workflow file
2. For bash logic changes, run `shellcheck` on the affected script
3. For deploy.yml changes, callers will pick up the new SHA via Renovate auto-bumps. Breaking changes (new required input) need a coordinated push: bump every caller's pin in the same minute to avoid a window of broken deploys
4. Update CLAUDE.md and README.md when behavior changes

### Adding a new self-hosted host

Follow `docs/superpowers/runbooks/adding-a-new-host.md` (the generic step-by-step procedure). Highlights:
- Pick a unique runner label (e.g. `<node>` for a new `docker-<node>` repo). Runners register per repo, so the new repo needs its own runner whatever the label; a reused label wouldn't reach another repo's host, the job would just queue
- Add the label to **both** `compose-workflow/.github/actionlint.yaml` and the caller repo's `.github/actionlint.yaml`
- Run host prep (deploy user, path ownership pattern, `safe.directory`, umask 002 in admin's rcs)
- Register the runner as a systemd service running as `deploy`

### Renovate

- GitHub Actions dependencies (including the SHA pin on `uses: owine/compose-workflow/.github/workflows/deploy.yml@<sha>`) are auto-bumped
- Major version bumps are grouped separately by manager: GitHub Actions majors auto-merge after a 3-day soak; Docker image majors are grouped for manual review (`automerge: false`)

## Repository Structure

```
├── .github/
│   ├── actionlint.yaml           # self-hosted runner labels, read by arbitre
│   └── workflows/
│       ├── compose-lint.yml      # reusable lint workflow
│       ├── compose-security.yml  # reusable Trivy IaC scan
│       ├── compose-notify.yml    # reusable Discord summary
│       ├── deploy.yml            # reusable deploy workflow (self-hosted)
│       ├── workflow-lint.yml     # lint for this repo's workflow files
│       └── zizmor.yml            # GitHub Actions security lint (fleet convention)
├── scripts/
│   ├── linting/
│   │   ├── lib/
│   │   │   ├── env-helpers.sh    # temp .env generation
│   │   │   └── common.sh         # logging + helpers
│   │   ├── validate-image-platforms.sh
│   │   ├── validate-renovate.sh
│   │   └── validate-stack.sh
│   ├── deployment/
│   │   ├── lib/
│   │   │   ├── common.sh         # logging + validation
│   │   │   └── compose-project.sh # compose_p: no-env ps/logs/down by project label
│   │   ├── classify-rollback-scope.sh
│   │   ├── detect-stack-changes.sh
│   │   ├── detect-critical-stacks.sh
│   │   ├── ensure-shared-networks.sh
│   │   ├── holds.sh
│   │   ├── preexisting-unhealthy.sh
│   │   ├── post-pr-comments.sh
│   │   └── build-pr-comment.sh
│   └── testing/
│       ├── test-*.sh             # unit tests, one or more per script; CI-gated
│       ├── simulate-workflow.sh  # manual helper
│       ├── validate-compose.sh
│       └── README.md
├── docs/
│   └── superpowers/
│       ├── plans/                # historical plan docs
│       ├── specs/                # historical design docs
│       └── runbooks/
│           ├── adding-a-new-host.md
│           ├── secret-and-stack-change-order-of-operations.md
│           └── self-hosted-runner-migration.md
├── CLAUDE.md
└── README.md
```

## Troubleshooting

### Runner offline

```bash
gh api repos/owine/<caller-repo>/actions/runners --jq '.runners[] | {name, status}'
```

If status is `offline`:
```bash
ssh <admin>@<host> 'sudo systemctl status actions.runner.owine-<caller-repo>.<host>.service'
sudo journalctl -u 'actions.runner.owine-*' -n 50
```

Common causes: host reboot without `enabled` on the unit, network blip, expired runner registration.

### Permission denied during `git reset --hard` in deploy

Likely the path-ownership pattern broke — usually because the admin user's `umask` reverted to 022 and a new file/dir was created without group-write. One-time repair + permanent fix:

```bash
sudo chmod -R g+w /opt/compose
sudo find /opt/compose -type d -exec chmod g+s {} +
echo 'umask 002' | sudo tee -a /home/<admin>/.zshrc /home/<admin>/.bashrc
```

See the runbook's "umask 002 for the admin user is required (not optional)" section for the full diagnosis.

### Registry login failing

Per-registry login is non-fatal (`continue-on-error: true`). Cached creds in the runner's `~/.docker/config.json` from a prior successful run may carry through. If a particular stack fails to pull:

```bash
ssh <admin>@<host> 'sudo -iu deploy cat ~/.docker/config.json | jq .auths'
```

Verify the relevant registry has `auth: <base64>`. If missing, check the 1P references in `deploy.yml`'s registry-login steps and the service account's permissions.

### Health check fails but containers look fine manually

The selector treats these as unhealthy:
- `Health == "unhealthy"`
- `State == "exited" && ExitCode != 0`
- `Health == "" && State != "running" && State != "exited"`

So a *clean* one-shot exit (`exited`, `ExitCode=0`) is **fine**. A non-zero exit is not. A no-healthcheck running service is fine. A no-healthcheck stopped service is not.

If you see false positives, check the diagnostic dump in the failed run — it shows the exact ps output the selector saw.

Containers listed in the deploy job's `preexisting_unhealthy` output (unhealthy before the deploy, same container ID) are skipped by ID, with a `::warning::`.

### Discord notification has wrong color/title

The notify job normalizes `health-check.outputs.status` (`healthy`/`failed`) to `success`/`failure` for the embed. If you see a green deploy showing as red in Discord, check that the case-statement at the top of `compose status` step is intact — copy/paste of the workflow into a per-repo file is the most common cause of breakage.
