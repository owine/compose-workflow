# Local Testing Scripts

This directory holds the unit tests for `scripts/deployment` and
`scripts/linting`, plus two manual helpers.

## Unit tests (`test-*.sh`)

Every `test-*.sh` here is a self-contained test script, and
`workflow-lint.yml`'s `test` job runs all of them on every PR and push to main.
Run them locally the same way:

```bash
for t in scripts/testing/test-*.sh; do bash "$t" || exit 1; done
```

Conventions (see `test-classify-rollback-scope.sh`): `expect_case`-style
helpers with `PASS`/`FAIL` counters and a non-zero exit on any failure, a
`mktemp -d` scratch dir removed by `trap`, `GITHUB_OUTPUT` pointed at a temp
file, and stub `docker` / `yamllint` / `npx` / `sleep` executables on `PATH`, so
no test needs Docker. The exception is the fixture half of
`test-validate-renovate.sh`, which runs the real `renovate-config-validator`
through `npx` (needs node and the npm registry; `SKIP_RENOVATE_VALIDATOR=1`
skips it offline). Tests must pass on macOS's bash 3.2 as well as the runners'
bash 5.

Only name a file `test-*.sh` if it is a test: the CI job picks the pattern up
automatically.

## Manual helpers

### `simulate-workflow.sh`

Formerly `test-workflow.sh`; renamed so the `test-*.sh` pattern only matches
unit tests. Testing script that simulates GitHub Actions workflows locally.

**Usage:**
```bash
# Test lint workflow with validation
./simulate-workflow.sh --workflow lint --stacks '["dozzle", "portainer"]' --repo docker-test --dry-run

# Test deploy workflow (simulation)
./simulate-workflow.sh --workflow deploy --stacks '["services"]' --repo docker-test --dry-run

# Validate inputs with invalid data to test validation
./simulate-workflow.sh --workflow lint --stacks '["invalid stack!"]' --repo test --dry-run
```

**Features:**
- Input validation testing (matches workflow validation)
- Workflow simulation in dry-run mode
- Dependency checking
- Colored output for easy reading

### `validate-compose.sh`

Docker Compose file validation and security checking script.

**Usage:**
```bash
# Validate all stacks in a repository
./validate-compose.sh /path/to/docker-repo

# Validate specific stack
./validate-compose.sh --stack dozzle /path/to/docker-repo

# Quick config validation only (skip YAML linting)
./validate-compose.sh --config-only /path/to/docker-repo
```

**Features:**
- YAML syntax validation with yamllint
- Docker Compose configuration validation
- Security best practices checking
- Support for yamllint configuration files

## Setup

1. Make scripts executable:
```bash
chmod +x scripts/testing/*.sh
```

2. Install dependencies:
```bash
# Required
brew install jq git docker

# Optional (for enhanced validation)
pip install yamllint
```

## Examples

### Test Input Validation

```bash
# Test with valid inputs
./simulate-workflow.sh --workflow lint --stacks '["dozzle", "portainer"]' --repo docker-test --dry-run

# Test with invalid stack name (should fail)
./simulate-workflow.sh --workflow lint --stacks '["invalid stack!"]' --repo test --dry-run

# Test with invalid JSON (should fail)
./simulate-workflow.sh --workflow lint --stacks 'invalid-json' --repo test --dry-run
```

### Validate Docker Compose Files

```bash
# Validate all stacks in a repository
./validate-compose.sh ../docker-piwine

# Validate specific stack with verbose output
./validate-compose.sh --stack dozzle --verbose ../docker-piwine

# Quick validation without YAML linting
./validate-compose.sh --config-only ../docker-piwine-office
```

### Security Checks

The validation script automatically checks for common security issues:

- Privileged containers
- Host network mode
- Sensitive bind mounts
- Latest image tags (recommends pinning)
- Potential hardcoded secrets

## Integration with Development

### Pre-commit Validation

Add to your development workflow:

```bash
# Validate before committing
./scripts/testing/validate-compose.sh .

# Test workflow inputs before pushing
./scripts/testing/simulate-workflow.sh --workflow lint --stacks '["your", "stacks"]' --repo your-repo --dry-run
```

### CI/CD Testing

Use these scripts in CI pipelines for additional validation:

```yaml
- name: Local validation
  run: |
    ./scripts/testing/validate-compose.sh .
    ./scripts/testing/simulate-workflow.sh --workflow lint --stacks '${{ inputs.stacks }}' --repo test --dry-run
```

## Troubleshooting

### Common Issues

1. **Missing dependencies**: Install jq, git, docker, and yamllint
2. **Permission denied**: Run `chmod +x scripts/testing/*.sh`
3. **YAML validation fails**: Check your `.yamllint` configuration
4. **Compose validation fails**: Verify your compose file syntax

### Debug Mode

Run scripts with `set -x` for detailed debugging:

```bash
bash -x scripts/testing/simulate-workflow.sh --workflow lint --stacks '["test"]' --repo test --dry-run
```