# org-mgmt-scripts

Bash scripts for managing the **apprenticeship-demo-org** GitHub organization via the GitHub CLI (`gh`) and `jq`. Enforces branch protection across all repositories through a single org-level ruleset, manages the admin bypass team, and includes optional org hardening utilities.

---

## Contents

| File | Purpose |
|---|---|
| `org-mgmt.sh` | Single entry-point script — all logic lives here |
| `ruleset.json` | Generated ruleset payload consumed by the GitHub Rulesets API. Edit this file to customise rules; delete it to regenerate from defaults on the next `ruleset apply` run. |
| `security-config.json` | Generated code-security configuration payload. Controls which GitHub security features (Dependabot, secret scanning, CodeQL, etc.) are enabled on new repos. Delete it to regenerate from defaults on the next `org disable-codeql` run. |

---

## Requirements

- [`gh`](https://cli.github.com) — GitHub CLI, authenticated with `admin:org` and `repo` scopes
- [`jq`](https://jqlang.org/download/) — JSON processor

Both are checked automatically on every run.

```bash
# Authenticate if not already done
gh auth login --scopes 'admin:org,repo'
```

---

## How it works

The script uses the [GitHub Organization Rulesets API](https://docs.github.com/en/rest/orgs/rules) — the modern replacement for per-repo branch protection. A single ruleset covers every repository in the org at once, targeting the default branch (`~DEFAULT_BRANCH`) of each repo.

### What the ruleset enforces

- **Pull request required** — no one can push directly to the default branch (except the `admins` bypass team and the CI Automation Bot GitHub App)
- **1 approving review required** before merging
- **Self-approval blocked** — the person who pushed the last commit cannot also approve the PR (`require_last_push_approval`)
- **Stale reviews dismissed** — approvals are invalidated when new commits are pushed
- **All conversations must be resolved** before merging
- **Code owner review required** — files with a designated code owner must be approved by that owner
- **All CI checks must pass** — every workflow that runs on a commit must be green (`~ALL` context); new workflows are automatically required once they exist
- **Branch deletion blocked** on the default branch
- **Force pushes are allowed** — the `non_fast_forward` rule is intentionally absent

### Bypass actors

Two actors are allowed to bypass the ruleset — they can push directly to protected branches, merge without a review, and merge without waiting for CI:

| Actor | Type | Added by |
|---|---|---|
| `admins` team | Team | `ruleset apply` (automatic) |
| CI Automation Bot | GitHub App (`Integration`) | `org app-bypass` (manual step) |

**`admins` team** — created and synced automatically before any ruleset operation. To add or remove members, edit the `TEAM_MEMBERS` array at the top of `org-mgmt.sh` and re-run `ruleset apply`.

**CI Automation Bot** — a GitHub App that allows CI workflows to push directly to `main` (e.g. committing auto-generated files) without opening a pull request. Added to the bypass list via `org app-bypass` using `actor_type: "Integration"` and `actor_id` equal to the App ID (`3018009`). Must be set up separately — see `org app-secrets` and `org app-bypass` under [Usage](#usage).

---

## Configuration

All configuration is at the top of `org-mgmt.sh`. No separate config file.

```bash
ORG="apprenticeship-demo-org"       # GitHub organization name
RULESET_NAME="default-branch-protection"
TEAM_NAME="admins"
TEAM_SLUG="admins"
TEAM_MEMBERS=(                      # Usernames to keep in the bypass team
  "Bikaze"
)
REQUIRED_APPROVALS=1

# GitHub App — used by 'org app-secrets' and 'org app-bypass'
CI_APP_ID="3018009"                 # Numeric App ID from the app's settings page
CI_PEM_FILE="~/Downloads/...pem"    # Path to the downloaded private key file
```

`CI_APP_ID` and `CI_PEM_FILE` can also be overridden at runtime without editing the file:

```bash
./org-mgmt.sh --app-id 9999999 --pem-file /path/to/key.pem org app-secrets
```

---

## Usage

```
./org-mgmt.sh [--dry-run] [--force] <command> <subcommand>
```

### Global flags

| Flag | Effect |
|---|---|
| `--dry-run` | Prints all API calls without executing them — safe preview mode |
| `--force` | Skips confirmation prompts — useful for CI/automated runs |
| `--app-id <id>` | Override `CI_APP_ID` at runtime (GitHub App numeric ID) |
| `--pem-file <path>` | Override `CI_PEM_FILE` at runtime (path to the `.pem` private key file) |

### Commands

#### `ruleset apply`
Creates or updates the org ruleset. Also ensures the `admins` team exists and all configured members are invited.

```bash
# Preview first
./org-mgmt.sh --dry-run ruleset apply

# Apply
./org-mgmt.sh ruleset apply
```

#### `ruleset remove`
Deletes the org ruleset (asks for confirmation).

```bash
./org-mgmt.sh ruleset remove

# Skip confirmation
./org-mgmt.sh --force ruleset remove
```

#### `ruleset status`
Lists all org rulesets and prints full details for the configured ruleset.

```bash
./org-mgmt.sh ruleset status
```

#### `org harden`
Applies conservative org-level defaults:
- Default repository permission → `read` (members can see but not write to all repos)
- Repository creation → owners only
- Private repo forking → disabled

```bash
./org-mgmt.sh org harden
```

#### `org require-2fa`
Enforces 2FA for all org members.

> **Warning:** Members without 2FA enabled will be **removed from the org immediately.**

```bash
./org-mgmt.sh org require-2fa
```

#### `org enable-security`
Enables Dependabot alerts, Dependabot security updates, secret scanning, and secret scanning push protection on every repo in the org.

```bash
./org-mgmt.sh org enable-security
```

#### `org audit`
Read-only. Prints the current state of org permissions, all rulesets, and the `admins` team membership — useful to review before or after making changes.

```bash
./org-mgmt.sh org audit
```

#### `org disable-codeql`
Creates (or updates) a custom org code-security configuration named `no-codeql` and sets it as the **default for all new repositories**. This prevents the GitHub-managed CodeQL workflow from being auto-enabled on repos created from templates or from scratch.

The configuration keeps all other security features active:

| Feature | Default |
|---|---|
| Advanced Security | enabled |
| Dependency graph | enabled |
| Dependabot alerts | enabled |
| Dependabot security updates | enabled |
| Secret scanning | enabled |
| Secret scanning push protection | enabled |
| **CodeQL default setup** | **disabled** |

```bash
# Preview what would happen
./org-mgmt.sh --dry-run org disable-codeql

# Apply
./org-mgmt.sh org disable-codeql
```

> **Note:** This only affects **new** repos going forward. Repos that already had CodeQL enabled before running this command are unaffected — disable it per-repo via **Repo → Settings → Code security** if needed.

#### `org app-secrets`

Sets two org-level Actions secrets that allow any workflow in the org to authenticate as the **CI Automation Bot** GitHub App:

| Secret | Value |
|---|---|
| `CI_APP_ID` | The numeric App ID (`3018009`) |
| `CI_APP_PRIVATE_KEY` | The full contents of the `.pem` private key file |

Both secrets are created with `--visibility all` so they are available to every repository in the org.

**Prerequisites (one-time, web UI):**
1. Go to `https://github.com/organizations/apprenticeship-demo-org/settings/apps/new`
2. Name: `CI Automation Bot`; uncheck **Active** under **Webhooks** (or leave it and use a placeholder URL)
3. Permissions: **Contents → Read & write**, **Metadata → Read-only**
4. Click **Create GitHub App** — note the **App ID** at the top of the page
5. Scroll down → **Generate a private key** → saves a `.pem` file to your machine
6. Update `CI_APP_ID` and `CI_PEM_FILE` in `org-mgmt.sh` (or use `--app-id` / `--pem-file`)

```bash
# Preview
./org-mgmt.sh --dry-run org app-secrets

# Apply (using defaults from the config block)
./org-mgmt.sh org app-secrets

# Apply with explicit overrides
./org-mgmt.sh --app-id 3018009 --pem-file ~/Downloads/ci-bot.pem org app-secrets

# Verify
gh secret list --org apprenticeship-demo-org
```

The `.pem` file is fed to `gh secret set` via file redirect — its contents never appear in the process list.

#### `org app-bypass`

Adds the CI Automation Bot as a **bypass actor** on the `default-branch-protection` org ruleset, so the app can push directly to protected branches without opening a pull request.

This is done by appending a bypass actor entry to the ruleset:

```json
{ "actor_id": 3018009, "actor_type": "Integration", "bypass_mode": "always" }
```

> **Important:** GitHub's Rulesets API uses the **App ID** (not the installation ID) as `actor_id` for `actor_type: "Integration"`. This is different from the App installations API.

**Prerequisites:**
- The ruleset must exist (run `ruleset apply` first)
- The app must be installed org-wide: **Settings → GitHub Apps → Configure → Install → All repositories**

```bash
# Preview
./org-mgmt.sh --dry-run org app-bypass

# Apply
./org-mgmt.sh org app-bypass

# Verify
./org-mgmt.sh ruleset status
```

The command is fully idempotent — re-running it when the actor is already present logs a message and exits cleanly.

---

## Typical workflow

```bash
# 1. Preview what apply would do (no changes made)
./org-mgmt.sh --dry-run ruleset apply

# 2. Apply — creates the admins team, sends invites, creates the ruleset
./org-mgmt.sh ruleset apply

# 3. Confirm everything looks right
./org-mgmt.sh ruleset status
./org-mgmt.sh org audit

# 4. Optionally harden org-level settings
./org-mgmt.sh org harden

# 5. Set up the CI Automation Bot GitHub App:
#    a. Create the app in the web UI (see 'org app-secrets' prerequisites above)
#    b. Set the org secrets
./org-mgmt.sh org app-secrets
#    c. Install the app org-wide in the web UI (Settings → GitHub Apps → Configure → Install)
#    d. Add the app as a bypass actor on the ruleset
./org-mgmt.sh org app-bypass

# 6. To tear everything down
./org-mgmt.sh --force ruleset remove
```

---

## Customising the security config

`security-config.json` is generated once on first run and never overwritten. Edit it to enable or disable individual security features — valid values for each field are `"enabled"`, `"disabled"`, or `"not_set"` — then re-run `org disable-codeql` to push the changes.

To reset to defaults, delete the file and re-run:

```bash
rm security-config.json
./org-mgmt.sh org disable-codeql
```

---

## Customising the ruleset

`ruleset.json` is generated once on first run and never overwritten. Edit it freely to add, remove, or tune rules — then re-run `ruleset apply` to push the changes.

To reset to defaults, delete the file and re-run `ruleset apply`:

```bash
rm ruleset.json
./org-mgmt.sh ruleset apply
```

> **Note:** The `bypass_actors` entry in `ruleset.json` contains a hardcoded team ID. If you recreate the `admins` team, delete `ruleset.json` so the ID is refreshed from the new team.
