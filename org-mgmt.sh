#!/usr/bin/env bash
# =============================================================================
#  org-mgmt.sh — GitHub Organization Management Script
#
#  Manages org-level branch rulesets and the admin bypass team via the
#  GitHub API (gh CLI + jq).
#
#  Usage:
#    ./org-mgmt.sh [--dry-run] [--force] <command> <subcommand>
#
#  Requirements: gh (https://cli.github.com), jq (https://jqlang.org)
# =============================================================================
set -euo pipefail

# =============================================================================
# SECTION 1 — CONFIGURATION
# This is the only section you need to edit.
# =============================================================================

ORG="apprenticeship-demo-org"

# Name of the org ruleset that will be created/updated/deleted
RULESET_NAME="default-branch-protection"

# Path to the generated/editable ruleset JSON file (relative to this script)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RULESET_JSON="${SCRIPT_DIR}/ruleset.json"

# The bypass team — only members of this team can merge without review approval
TEAM_NAME="admins"
TEAM_SLUG="admins"

# GitHub usernames to keep in the bypass team.
# Add or remove names here; the script will sync membership on every run.
TEAM_MEMBERS=(
  "Bikaze"
)

# Number of approving reviews required before a PR can be merged
REQUIRED_APPROVALS=1

# Name and path for the org code-security configuration JSON
# (generated once, freely editable, used by 'org disable-codeql')
SECURITY_CONFIG_NAME="no-codeql"
SECURITY_CONFIG_JSON="${SCRIPT_DIR}/security-config.json"

# GitHub App credentials for CI Automation Bot.
# Used by 'org app-secrets' and 'org app-bypass'.
# Override at runtime with --app-id and --pem-file flags.
CI_APP_ID="3018009"
CI_PEM_FILE="${HOME}/Downloads/amalitech-ci-automation-bot.2026-03-05.private-key.pem"

# Runtime flags — set by the dispatcher after parsing CLI arguments.
# Defined here so 'set -u' never fires on an unbound variable.
DRY_RUN=false
FORCE=false

# =============================================================================
# SECTION 2 — UTILITY FUNCTIONS
# =============================================================================

# --- Terminal colors ---------------------------------------------------------
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${RESET}  $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${RESET}  $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${RESET} $*" >&2; }

# die <message>
#   Prints an error message and exits with code 1.
#   This is the single exit point for all fatal errors in the script.
die() {
  log_error "$*"
  exit 1
}

# require_commands
#   Verifies that all required external commands are available on $PATH.
#   Exits with a helpful install message if any are missing.
require_commands() {
  local missing=()
  command -v gh  &>/dev/null || missing+=("gh  → https://cli.github.com")
  command -v jq  &>/dev/null || missing+=("jq  → https://jqlang.org/download/")

  if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "Missing required commands — please install:"
    for cmd in "${missing[@]}"; do
      log_error "  • ${cmd}"
    done
    die "Cannot continue without the above tools."
  fi
}

# require_gh_auth
#   Checks that the gh CLI is authenticated. The token must have
#   admin:org and repo scopes (or equivalent fine-grained permissions).
require_gh_auth() {
  if ! gh auth status &>/dev/null; then
    log_error "Not authenticated with the GitHub CLI."
    log_error "Run:  gh auth login --scopes 'admin:org,repo'"
    die "GitHub authentication required."
  fi
}

# gh_api <args...>
#   Thin wrapper around 'gh api' that adds:
#     • dry-run support  — prints the command instead of running it
#     • error handling   — dies with GitHub's error message on non-2xx responses
#
#   For calls where a 404 is an expected/handled condition (e.g. checking whether
#   a team exists), call 'gh api' directly and handle the exit code yourself.
gh_api() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] gh api $*"
    return 0
  fi

  local output exit_code
  output=$(gh api "$@" 2>&1) && exit_code=0 || exit_code=$?

  if [[ $exit_code -ne 0 ]]; then
    # Extract GitHub's human-readable error message when available
    local msg
    msg=$(echo "$output" | jq -r '.message // empty' 2>/dev/null || true)
    die "GitHub API error (gh api $*): ${msg:-$output}"
  fi

  echo "$output"
}

# get_team_id
#   Returns the numeric ID of TEAM_SLUG, or an empty string if the team does
#   not exist (404). Dies on any other unexpected API error.
#   In dry-run mode returns "0" immediately — no real API call is made.
get_team_id() {
  # In dry-run the team may not exist yet; return a safe placeholder so the
  # rest of the flow (JSON generation, etc.) can still be previewed.
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "0"
    return 0
  fi

  # Capture stdout only — gh writes the JSON body to stdout and the human-
  # readable "gh: Not Found (HTTP 404)" line to stderr. Mixing them with 2>&1
  # produces invalid JSON that jq cannot parse.
  local response exit_code
  response=$(gh api "/orgs/${ORG}/teams/${TEAM_SLUG}" 2>/dev/null) \
    && exit_code=0 || exit_code=$?

  if [[ $exit_code -eq 0 ]]; then
    echo "$response" | jq -r '.id'
    return 0
  fi

  # gh exits non-zero and writes the JSON error body to stdout.
  # A "404 / Not Found" simply means the team doesn't exist yet — not fatal.
  if echo "$response" | jq -e '(.status == "404") or (.message == "Not Found")' &>/dev/null; then
    echo ""
    return 0
  fi

  local msg
  msg=$(echo "$response" | jq -r '.message // empty' 2>/dev/null || echo "$response")
  die "Unexpected error fetching team '${TEAM_SLUG}': ${msg}"
}

# get_security_config_id
#   Returns the numeric ID of the org code-security configuration named
#   SECURITY_CONFIG_NAME, or an empty string if it does not yet exist.
get_security_config_id() {
  if [[ "$DRY_RUN" == "true" ]]; then echo ""; return 0; fi
  gh api "/orgs/${ORG}/code-security/configurations" 2>/dev/null \
    | jq -r --arg name "$SECURITY_CONFIG_NAME" '.[] | select(.name == $name) | .id' \
    2>/dev/null \
    || echo ""
}

# get_ruleset_id
#   Returns the numeric ID of the org ruleset named RULESET_NAME, or an empty
#   string if no such ruleset exists. Callers decide whether absence is an error.
get_ruleset_id() {
  local response
  response=$(gh_api "/orgs/${ORG}/rulesets") || return 1
  [[ "$DRY_RUN" == "true" ]] && { echo ""; return 0; }
  echo "$response" \
    | jq -r --arg name "$RULESET_NAME" '.[] | select(.name == $name) | .id' \
    2>/dev/null \
    || echo ""
}
# get_org_installation_id
#   Returns the installation ID for the GitHub App whose numeric App ID matches
#   CI_APP_ID, scoped to ORG (i.e. the app must be installed org-wide).
#   The installation ID — not the App ID — is what the rulesets API requires
#   as actor_id when actor_type is "Integration".
#   Dies with actionable instructions if the app is not yet installed.
get_org_installation_id() {
  if [[ "$DRY_RUN" == "true" ]]; then echo "0"; return 0; fi

  local response
  response=$(gh api --paginate "/orgs/${ORG}/installations?per_page=100" 2>&1) \
    || die "Failed to list app installations for '${ORG}': $response"

  local install_id
  install_id=$(echo "$response" \
    | jq -r --argjson app_id "$CI_APP_ID" \
        '.installations // . | .[] | select(.app_id == $app_id) | .id' \
    2>/dev/null || true)

  if [[ -z "$install_id" ]]; then
    log_error "GitHub App (id: ${CI_APP_ID}) is not installed on org '${ORG}'."
    log_error "Install it via the web UI:"
    log_error "  https://github.com/organizations/${ORG}/settings/apps"
    log_error "  → Configure → Install → select repositories (or 'All repositories')"
    die "App not installed. Install it and re-run."
  fi

  echo "$install_id"
}
# =============================================================================
# SECTION 3 — AUTOMATIC TEAM BOOTSTRAP
#
# ensure_team is called automatically before every mutating operation.
# It is fully idempotent — safe to run any number of times.
# It creates the team if missing, syncs TEAM_MEMBERS, and echoes the team ID.
# =============================================================================

# _sync_team_member <username>
#   Adds a single user to TEAM_SLUG if they are not already active/pending.
#   Non-fatal on failure — logs a warning instead of dying, because the user
#   may not yet be an org member (GitHub requires org membership before team add).
_sync_team_member() {
  local username="$1"

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would sync membership for '${username}' in team '${TEAM_SLUG}'."
    return 0
  fi

  local response exit_code
  response=$(gh api "/orgs/${ORG}/teams/${TEAM_SLUG}/memberships/${username}" 2>/dev/null) \
    && exit_code=0 || exit_code=$?

  if [[ $exit_code -eq 0 ]]; then
    local state
    state=$(echo "$response" | jq -r '.state // empty')
    case "$state" in
      active)
        log_info "  '${username}' is already an active member of '${TEAM_NAME}'."
        return 0
        ;;
      pending)
        log_warn "  '${username}' already has a pending invite to '${TEAM_NAME}' — skipping."
        return 0
        ;;
    esac
  fi

  # 404 means not yet a member — attempt to add them
  if echo "$response" | jq -e '(.status == "404") or (.message == "Not Found")' &>/dev/null \
      || [[ $exit_code -ne 0 ]]; then
    log_info "  Adding '${username}' to '${TEAM_NAME}'..."
    local invite_response invite_exit
    invite_response=$(gh api -X PUT \
      "/orgs/${ORG}/teams/${TEAM_SLUG}/memberships/${username}" \
      -f role="maintainer" 2>&1) && invite_exit=0 || invite_exit=$?

    if [[ $invite_exit -ne 0 ]]; then
      local err_msg
      err_msg=$(echo "$invite_response" | jq -r '.message // empty' 2>/dev/null \
                || echo "$invite_response")
      log_warn "  Could not add '${username}' to '${TEAM_NAME}': ${err_msg}"
      log_warn "  They may not yet be an org member. Invite them to '${ORG}' first, then re-run."
    else
      local new_state
      new_state=$(echo "$invite_response" | jq -r '.state // "invited"')
      if [[ "$new_state" == "active" ]]; then
        log_info "  '${username}' added to '${TEAM_NAME}' as maintainer."
      else
        log_info "  Invite sent to '${username}' for '${TEAM_NAME}' (state: ${new_state})."
      fi
    fi
  else
    # Unexpected non-404 error
    local msg
    msg=$(echo "$response" | jq -r '.message // empty' 2>/dev/null || echo "$response")
    die "Unexpected error checking membership for '${username}': ${msg}"
  fi
}

# ensure_team
#   1. Checks whether TEAM_SLUG exists; creates it if not.
#   2. Loops over TEAM_MEMBERS and syncs each one.
#   3. Echoes the numeric team ID (used by bypass_actors in the ruleset).
ensure_team() {
  log_info "Checking team '${TEAM_NAME}'..."
  local team_id
  team_id=$(get_team_id)

  if [[ -z "$team_id" ]]; then
    log_info "Team '${TEAM_NAME}' not found. Creating..."

    if [[ "$DRY_RUN" == "true" ]]; then
      log_info "[DRY-RUN] gh api -X POST /orgs/${ORG}/teams -f name='${TEAM_NAME}' -f privacy=closed"
      team_id="0"  # placeholder for JSON generation in dry-run
    else
      local create_response
      create_response=$(gh api -X POST "/orgs/${ORG}/teams" \
        -f name="${TEAM_NAME}" \
        -f privacy="closed" \
        -f description="Bypass team — members can merge without awaiting PR review" \
        2>&1) \
        || die "Failed to create team '${TEAM_NAME}': $create_response"

      team_id=$(echo "$create_response" | jq -r '.id') \
        || die "Could not parse team ID from create response: $create_response"

      log_info "Team '${TEAM_NAME}' created (id: ${team_id})."
    fi
  else
    log_info "Team '${TEAM_NAME}' already exists (id: ${team_id})."
  fi

  # Sync each configured member
  for username in "${TEAM_MEMBERS[@]}"; do
    _sync_team_member "$username"
  done

  echo "$team_id"
}

# =============================================================================
# SECTION 4 — RULESET MANAGEMENT
# =============================================================================

# generate_ruleset_json <team_id>
#   Writes RULESET_JSON using 'jq -n' for safe, interpolation-free JSON
#   construction. Never called if the file already exists.
generate_ruleset_json() {
  local team_id="$1"
  log_info "Generating '${RULESET_JSON}'..."

  jq -n \
    --arg     name      "$RULESET_NAME" \
    --argjson team_id   "$team_id" \
    --argjson app_id    "$CI_APP_ID" \
    --argjson approvals "$REQUIRED_APPROVALS" \
  '{
    name:        $name,
    target:      "branch",
    enforcement: "active",

    bypass_actors: [
      {
        actor_id:    $team_id,
        actor_type:  "Team",
        bypass_mode: "always"
      },
      {
        actor_id:    $app_id,
        actor_type:  "Integration",
        bypass_mode: "always"
      }
    ],

    conditions: {
      ref_name: {
        include: ["~DEFAULT_BRANCH"],
        exclude: []
      },
      repository_name: {
        include: ["~ALL"],
        exclude: [],
        protected: false
      }
    },

    rules: [
      {
        type: "pull_request",
        parameters: {
          required_approving_review_count: $approvals,
          require_code_owner_review:       false,
          dismiss_stale_reviews_on_push:   true,
          require_last_push_approval:      true,
          required_review_thread_resolution: true
        }
      },
      {
        type: "required_status_checks",
        parameters: {
          strict_required_status_checks_policy: true,
          do_not_enforce_on_create:             true,
          required_status_checks: [
            { context: "CI Status" }
          ]
        }
      },
      {
        type: "deletion"
      }
    ]
  }' > "$RULESET_JSON" \
    || die "Failed to write '${RULESET_JSON}'. Check directory permissions."

  log_info "Ruleset JSON written to '${RULESET_JSON}'."
  log_warn "You can edit '${RULESET_JSON}' to customise rules before re-running."
  log_warn "Delete the file to regenerate it from defaults on the next run."
}

# cmd_ruleset_apply
#   Full apply flow:
#     1. ensure_team   → create/sync team, get team ID
#     2. generate JSON → only if ruleset.json doesn't already exist
#     3. validate JSON → die on parse errors before touching the API
#     4. POST or PUT   → create if new, update if already exists (idempotent)
cmd_ruleset_apply() {
  local team_id
  team_id=$(ensure_team)

  # Generate JSON if missing; respect any edits the user has made to the file
  if [[ -f "$RULESET_JSON" ]]; then
    log_info "Using existing '${RULESET_JSON}'. Delete it to regenerate defaults."
  else
    generate_ruleset_json "$team_id"
  fi

  # Validate that the file is well-formed JSON before hitting the API
  if ! jq empty "$RULESET_JSON" 2>/dev/null; then
    die "'${RULESET_JSON}' is not valid JSON. Fix it and re-run 'ruleset apply'."
  fi

  local ruleset_id
  ruleset_id=$(get_ruleset_id)

  if [[ -z "$ruleset_id" ]]; then
    log_info "Creating ruleset '${RULESET_NAME}'..."
    local result
    result=$(gh_api -X POST "/orgs/${ORG}/rulesets" --input "$RULESET_JSON")
    if [[ "$DRY_RUN" != "true" ]]; then
      local new_id
      new_id=$(echo "$result" | jq -r '.id')
      log_info "Ruleset '${RULESET_NAME}' created successfully (id: ${new_id})."
    fi
  else
    log_info "Ruleset '${RULESET_NAME}' already exists (id: ${ruleset_id}). Updating..."
    gh_api -X PUT "/orgs/${ORG}/rulesets/${ruleset_id}" --input "$RULESET_JSON" > /dev/null
    log_info "Ruleset '${RULESET_NAME}' updated successfully."
  fi
}

# cmd_ruleset_remove
#   Deletes the named ruleset. Requires confirmation unless --force is passed.
#   Treats "ruleset not found" as a no-op (idempotent).
cmd_ruleset_remove() {
  local ruleset_id
  ruleset_id=$(get_ruleset_id)

  if [[ -z "$ruleset_id" ]]; then
    log_warn "No ruleset named '${RULESET_NAME}' found — nothing to remove."
    return 0
  fi

  if [[ "$FORCE" != "true" ]]; then
    echo -e "${BOLD}${RED}WARNING:${RESET} This will permanently delete the '${RULESET_NAME}' ruleset from '${ORG}'."
    echo -e "         This removes all branch protection rules for the default branch across all repos."
    echo -n "Proceed? [y/N]: "
    read -r confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { log_info "Aborted — no changes made."; return 0; }
  fi

  gh_api -X DELETE "/orgs/${ORG}/rulesets/${ruleset_id}" > /dev/null
  log_info "Ruleset '${RULESET_NAME}' (id: ${ruleset_id}) deleted."
}

# cmd_ruleset_status
#   Lists all org rulesets, then prints full details for the named ruleset.
cmd_ruleset_status() {
  log_info "All rulesets for org '${ORG}':"
  local all
  all=$(gh_api "/orgs/${ORG}/rulesets")
  [[ "$DRY_RUN" == "true" ]] && return 0

  local count
  count=$(echo "$all" | jq 'length')
  if [[ "$count" -eq 0 ]]; then
    log_warn "No rulesets configured for '${ORG}'."
    return 0
  fi

  echo "$all" | jq -r '.[] | "  [\(.enforcement | ascii_upcase)] \(.name)  (id: \(.id), target: \(.target))"'

  local ruleset_id
  ruleset_id=$(get_ruleset_id)
  if [[ -z "$ruleset_id" ]]; then
    echo ""
    log_warn "Ruleset '${RULESET_NAME}' is not currently applied."
    return 0
  fi

  echo ""
  log_info "Full details for '${RULESET_NAME}':"
  gh_api "/orgs/${ORG}/rulesets/${ruleset_id}" | jq '.'
}

# =============================================================================
# SECTION 4b — CODE-SECURITY CONFIG
# =============================================================================

# generate_security_config_json
#   Writes SECURITY_CONFIG_JSON with CodeQL default-setup disabled and all
#   other recommended security features enabled.
#   Only called when the file does not already exist.
generate_security_config_json() {
  log_info "Generating '${SECURITY_CONFIG_JSON}'..."
  jq -n \
    --arg name "$SECURITY_CONFIG_NAME" \
    '{
      name:                          $name,
      description:                   "Org default — all security features except CodeQL default setup",
      advanced_security:             "enabled",
      dependency_graph:              "enabled",
      dependabot_alerts:             "enabled",
      dependabot_security_updates:   "enabled",
      secret_scanning:               "enabled",
      secret_scanning_push_protection: "enabled",
      code_scanning_default_setup:   "disabled"
    }' > "$SECURITY_CONFIG_JSON" \
    || die "Failed to write '${SECURITY_CONFIG_JSON}'. Check directory permissions."
  log_info "Security config JSON written to '${SECURITY_CONFIG_JSON}'."
  log_warn "You can edit '${SECURITY_CONFIG_JSON}' to customise settings before re-running."
  log_warn "Delete the file to regenerate it from defaults on the next run."
}

# cmd_org_disable_codeql
#   Creates (or updates) a custom org code-security configuration that has
#   code_scanning_default_setup=disabled, then sets it as the default for all
#   new repos.  This permanently prevents the GitHub-managed CodeQL workflow
#   from being auto-enabled on repos created from templates.
cmd_org_disable_codeql() {
  # Generate JSON if missing
  if [[ -f "$SECURITY_CONFIG_JSON" ]]; then
    log_info "Using existing '${SECURITY_CONFIG_JSON}'. Delete it to regenerate defaults."
  else
    generate_security_config_json
  fi

  # Validate JSON before hitting the API
  if ! jq empty "$SECURITY_CONFIG_JSON" 2>/dev/null; then
    die "'${SECURITY_CONFIG_JSON}' is not valid JSON. Fix it and re-run 'org disable-codeql'."
  fi

  local cfg_id
  cfg_id=$(get_security_config_id)

  if [[ -z "$cfg_id" ]]; then
    log_info "Creating code-security configuration '${SECURITY_CONFIG_NAME}'..."
    local result
    result=$(gh_api -X POST "/orgs/${ORG}/code-security/configurations" --input "$SECURITY_CONFIG_JSON")
    if [[ "$DRY_RUN" != "true" ]]; then
      cfg_id=$(echo "$result" | jq -r '.id')
      log_info "Configuration '${SECURITY_CONFIG_NAME}' created (id: ${cfg_id})."
    fi
  else
    log_info "Configuration '${SECURITY_CONFIG_NAME}' already exists (id: ${cfg_id}). Updating..."
    gh_api -X PATCH "/orgs/${ORG}/code-security/configurations/${cfg_id}" \
      --input "$SECURITY_CONFIG_JSON" > /dev/null
    log_info "Configuration updated."
  fi

  # Set this config as the default for all new repos
  [[ "$DRY_RUN" == "true" ]] && { log_info "[DRY-RUN] Would set '${SECURITY_CONFIG_NAME}' as org default for new repos."; return 0; }
  log_info "Setting '${SECURITY_CONFIG_NAME}' as the org default for all new repos..."
  gh_api -X PUT "/orgs/${ORG}/code-security/configurations/${cfg_id}/defaults" \
    -f default_for_new_repos=all > /dev/null
  log_info "Done. New repos (including from templates) will no longer auto-enable CodeQL."
  log_warn "Existing repos that already have CodeQL enabled are unaffected."
  log_warn "To clean those up, run: 'org disable-codeql-existing' (or manually via repo settings)."
}

# =============================================================================
# SECTION 5 — ORG HARDENING
# =============================================================================

# cmd_org_harden
#   Applies sensible org-level defaults:
#     • default_repository_permission = "read"   (members see but cannot write)
#     • members_can_create_repositories = false  (owners only)
#     • members_can_fork_private_repositories = false
cmd_org_harden() {
  log_info "Applying org-level hardening to '${ORG}'..."
  gh_api -X PATCH "/orgs/${ORG}" \
    -f default_repository_permission="read" \
    -F members_can_create_repositories=false \
    -F members_can_fork_private_repositories=false \
    > /dev/null
  log_info "Done."
  log_info "  • Default permission:          read-only"
  log_info "  • Repo creation:               owners only"
  log_info "  • Private repo forking:        disabled"
}

# cmd_org_require_2fa
#   Enables mandatory 2FA for the org.
#   WARNING: Members without 2FA will be removed from the org immediately.
cmd_org_require_2fa() {
  log_warn "Enabling 2FA enforcement for '${ORG}'."
  log_warn "Any member who does not have 2FA enabled will be REMOVED from the org immediately."

  if [[ "$FORCE" != "true" ]]; then
    echo -n "Proceed? [y/N]: "
    read -r confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { log_info "Aborted — no changes made."; return 0; }
  fi

  gh_api -X PATCH "/orgs/${ORG}" -F two_factor_requirement_enabled=true > /dev/null
  log_info "2FA requirement enabled for '${ORG}'."
}

# cmd_org_enable_security
#   Iterates all org repos and enables:
#     • Dependabot vulnerability alerts
#     • Secret scanning
#     • Secret scanning push protection
#   Skips repos where these features are unavailable (e.g. public forks without GHAS).
cmd_org_enable_security() {
  log_info "Enabling Dependabot alerts and secret scanning on all repos in '${ORG}'..."

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would iterate all repos in '${ORG}' and PATCH security_and_analysis."
    return 0
  fi

  local repos
  repos=$(gh api --paginate "/orgs/${ORG}/repos?per_page=100" --jq '.[].name' 2>&1) \
    || die "Failed to list repos for '${ORG}': $repos"

  local count=0 failed=0
  while IFS= read -r repo; do
    [[ -z "$repo" ]] && continue
    log_info "  Enabling security features on '${repo}'..."
    local response err_exit
    response=$(gh api -X PATCH "/repos/${ORG}/${repo}" \
      --field 'security_and_analysis[dependabot_alerts][status]=enabled' \
      --field 'security_and_analysis[secret_scanning][status]=enabled' \
      --field 'security_and_analysis[secret_scanning_push_protection][status]=enabled' \
      2>&1) && err_exit=0 || err_exit=$?

    if [[ $err_exit -ne 0 ]]; then
      local err_msg
      err_msg=$(echo "$response" | jq -r '.message // empty' 2>/dev/null || echo "$response")
      log_warn "  Skipped '${repo}': ${err_msg}"
      log_warn "  (Public repos or forks may not support all security features without GitHub Advanced Security.)"
      (( failed++ )) || true
    else
      (( count++ )) || true
    fi
  done <<< "$repos"

  echo ""
  log_info "Security features enabled on ${count} repo(s). ${failed} skipped/failed (see warnings above)."
}

# cmd_org_app_secrets
#   Sets two org-level Actions secrets that allow workflows to authenticate as
#   the CI Automation Bot GitHub App:
#     • CI_APP_ID          — the numeric App ID
#     • CI_APP_PRIVATE_KEY — the contents of the .pem private key file
#
#   Prerequisites (one-time, web UI):
#     1. Go to https://github.com/organizations/${ORG}/settings/apps/new
#     2. Name: "CI Automation Bot"; uncheck Active under Webhooks
#     3. Permissions: Contents → Read & write, Metadata → Read-only
#     4. Click "Create GitHub App" — note the App ID at the top of the page
#     5. Scroll down → "Generate a private key" → saves a .pem file
#     6. Update CI_APP_ID and CI_PEM_FILE in this script (or use --app-id / --pem-file)
cmd_org_app_secrets() {
  [[ -z "$CI_APP_ID" ]]  && die "CI_APP_ID is not set. Use --app-id <id> or edit the config block."
  [[ -z "$CI_PEM_FILE" ]] && die "CI_PEM_FILE is not set. Use --pem-file <path> or edit the config block."

  if [[ "$DRY_RUN" != "true" ]]; then
    [[ -f "$CI_PEM_FILE" ]] || die "PEM file not found: '${CI_PEM_FILE}'"
    [[ -r "$CI_PEM_FILE" ]] || die "PEM file is not readable: '${CI_PEM_FILE}'"
  fi

  log_info "Setting org secret CI_APP_ID (value: ${CI_APP_ID})..."
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] gh secret set CI_APP_ID --org '${ORG}' --visibility all --body '${CI_APP_ID}'"
  else
    gh secret set CI_APP_ID \
      --org "${ORG}" \
      --visibility all \
      --body "${CI_APP_ID}" \
      || die "Failed to set secret CI_APP_ID."
    log_info "  CI_APP_ID set."
  fi

  log_info "Setting org secret CI_APP_PRIVATE_KEY from '${CI_PEM_FILE}'..."
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] gh secret set CI_APP_PRIVATE_KEY --org '${ORG}' --visibility all < '${CI_PEM_FILE}'"
  else
    gh secret set CI_APP_PRIVATE_KEY \
      --org "${ORG}" \
      --visibility all \
      < "${CI_PEM_FILE}" \
      || die "Failed to set secret CI_APP_PRIVATE_KEY."
    log_info "  CI_APP_PRIVATE_KEY set."
  fi

  log_info "Done. Verify with: gh secret list --org '${ORG}'"
  log_warn "Next step: install the app org-wide if you haven't yet, then run 'org app-bypass'."
}

# cmd_org_app_bypass
#   Adds the CI Automation Bot GitHub App as a bypass actor on the org ruleset
#   so it can push directly to protected branches without opening a PR.
#
#   Requires:
#     • The ruleset to exist  (run 'ruleset apply' first)
#     • The app to be installed org-wide (run 'org app-secrets' + install via web UI first)
#
#   The bypass actor entry uses:
#     actor_type: "Integration"  (correct type for GitHub Apps in rulesets)
#     actor_id:   CI_APP_ID      (the numeric App ID — NOT the installation ID)
#     bypass_mode: "always"
cmd_org_app_bypass() {
  [[ -z "$CI_APP_ID" ]] && die "CI_APP_ID is not set. Use --app-id <id> or edit the config block."

  local ruleset_id
  ruleset_id=$(get_ruleset_id)
  [[ -z "$ruleset_id" ]] && die "Ruleset '${RULESET_NAME}' does not exist. Run 'ruleset apply' first."
  log_info "Found ruleset '${RULESET_NAME}' (id: ${ruleset_id})."

  # Fetch the current full ruleset JSON so we can merge in the new bypass actor
  local current_ruleset
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[DRY-RUN] Would GET /orgs/${ORG}/rulesets/${ruleset_id}"
    log_info "[DRY-RUN] Would append Integration actor (app_id=${CI_APP_ID}) to bypass_actors and PUT back."
    return 0
  fi

  current_ruleset=$(gh api "/orgs/${ORG}/rulesets/${ruleset_id}" 2>&1) \
    || die "Failed to fetch ruleset (id: ${ruleset_id}): $current_ruleset"

  # Idempotency: skip if this App ID is already in the bypass list as Integration
  local already
  already=$(echo "$current_ruleset" \
    | jq -r --argjson app_id "$CI_APP_ID" \
        '.bypass_actors // [] | .[] | select(.actor_type == "Integration" and .actor_id == $app_id) | .actor_id' \
    2>/dev/null || true)

  if [[ -n "$already" ]]; then
    log_info "App (app_id: ${CI_APP_ID}) is already a bypass actor on '${RULESET_NAME}'. Nothing to do."
    return 0
  fi

  # Build the updated ruleset body: strip read-only fields the API rejects on PUT,
  # then append the new bypass actor using the App ID as actor_id.
  local updated_body
  updated_body=$(echo "$current_ruleset" | jq \
    --argjson app_id "$CI_APP_ID" \
    'del(._links, .id, .node_id, .source, .source_type, .created_at, .updated_at)
     | .bypass_actors += [{ actor_id: $app_id, actor_type: "Integration", bypass_mode: "always" }]' \
  ) || die "Failed to build updated ruleset JSON."

  log_info "Adding Integration bypass actor (app_id: ${CI_APP_ID}) to '${RULESET_NAME}'..."
  gh api -X PUT "/orgs/${ORG}/rulesets/${ruleset_id}" \
    --input - <<< "$updated_body" \
    > /dev/null \
    || die "Failed to update ruleset '${RULESET_NAME}'."

  log_info "Done. Verify with: $(basename "$0") ruleset status"
}

# cmd_org_audit
#   Read-only command — prints a human-readable summary of the current state of:
#     • Org-level permissions and 2FA settings
#     • All configured rulesets
#     • The bypass team and its members
cmd_org_audit() {
  log_info "Auditing org '${ORG}'..."

  local org_data
  org_data=$(gh_api "/orgs/${ORG}")
  [[ "$DRY_RUN" == "true" ]] && return 0

  echo ""
  echo -e "${BOLD}${CYAN}━━━ Org Settings ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo "$org_data" | jq -r '
    "  default_repository_permission:       \(.default_repository_permission // "n/a")",
    "  members_can_create_repositories:     \(.members_can_create_repositories // "n/a")",
    "  members_can_fork_private_repos:      \(.members_can_fork_private_repositories // "n/a")",
    "  two_factor_requirement_enabled:      \(.two_factor_requirement_enabled // "n/a")"
  '

  echo ""
  echo -e "${BOLD}${CYAN}━━━ Org Rulesets ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  local rulesets ruleset_exit
  rulesets=$(gh api "/orgs/${ORG}/rulesets" 2>&1) && ruleset_exit=0 || ruleset_exit=$?

  if [[ $ruleset_exit -ne 0 ]]; then
    log_warn "Could not fetch rulesets: $rulesets"
  elif [[ "$(echo "$rulesets" | jq 'length')" -eq 0 ]]; then
    log_warn "  No rulesets configured."
  else
    echo "$rulesets" | jq -r '.[] |
      "  [\(.enforcement | ascii_upcase)] \(.name)  (id: \(.id), target: \(.target))"'
  fi

  echo ""
  echo -e "${BOLD}${CYAN}━━━ Bypass Team: '${TEAM_NAME}' ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  local team_id
  team_id=$(get_team_id)

  if [[ -z "$team_id" ]]; then
    log_warn "  Team '${TEAM_NAME}' does not exist."
    log_warn "  Run 'ruleset apply' to create it automatically."
  else
    log_info "  Team '${TEAM_NAME}' exists (id: ${team_id}). Members:"
    local members members_exit
    members=$(gh api "/orgs/${ORG}/teams/${TEAM_SLUG}/members" --jq '.[] | "    • \(.login)"' 2>&1) \
      && members_exit=0 || members_exit=$?

    if [[ $members_exit -ne 0 ]]; then
      log_warn "  Could not retrieve member list: $members"
    elif [[ -z "$members" ]]; then
      log_warn "  Team has no members yet."
    else
      echo "$members"
    fi
  fi
  echo ""
}

# =============================================================================
# SECTION 6 — DISPATCHER
# =============================================================================

usage() {
  local b="$BOLD" r="$RESET" c="$CYAN"
  printf "\n"
  printf "${b}org-mgmt.sh${r} — GitHub Organization Management Script\n"
  printf "\n"
  printf "${b}USAGE${r}\n"
  printf "  %s [--dry-run] [--force] <command> <subcommand>\n" "$(basename "$0")"
  printf "\n"
  printf "${b}GLOBAL FLAGS${r}\n"
  printf "  --dry-run            Print all API calls without executing them (safe preview)\n"
  printf "  --force              Skip confirmation prompts (suitable for CI environments)\n"
  printf "  --app-id <id>        Override CI_APP_ID (GitHub App numeric ID)\n"
  printf "  --pem-file <path>    Override CI_PEM_FILE (path to the .pem private key file)\n"
  printf "\n"
  printf "${b}COMMANDS${r}\n"
  printf "\n"
  printf "  ${b}ruleset apply${r}\n"
  printf "      Ensure the '%s' team exists and members are synced, generate\n"      "$TEAM_NAME"
  printf "      %s (if missing), then create or update the '%s' org ruleset.\n"      "${RULESET_JSON##*/}" "$RULESET_NAME"
  printf "\n"
  printf "  ${b}ruleset remove${r}\n"
  printf "      Delete the '%s' org ruleset (asks for confirmation).\n"              "$RULESET_NAME"
  printf "\n"
  printf "  ${b}ruleset status${r}\n"
  printf "      List all org rulesets and show full details for '%s'.\n"             "$RULESET_NAME"
  printf "\n"
  printf "  ${b}org harden${r}\n"
  printf "      Set default repo permission to read-only, restrict repo creation\n"
  printf "      to owners, and disable private repo forking.\n"
  printf "\n"
  printf "  ${b}org require-2fa${r}\n"
  printf "      Enforce 2FA for all org members. Members without 2FA are removed!\n"
  printf "\n"
  printf "  ${b}org enable-security${r}\n"
  printf "      Enable Dependabot alerts and secret scanning on every repo.\n"
  printf "\n"
  printf "  ${b}org audit${r}\n"
  printf "      Print current state of org settings, rulesets, and team membership.\n"
  printf "\n"
  printf "  ${b}org disable-codeql${r}\n"
  printf "      Create a custom org code-security config with CodeQL default-setup\n"
  printf "      disabled, then set it as the default for all new repos. Prevents\n"
  printf "      the GitHub-managed CodeQL workflow from auto-running on new repos.\n"
  printf "\n"
  printf "  ${b}org app-secrets${r}\n"
  printf "      Set org-level Actions secrets CI_APP_ID and CI_APP_PRIVATE_KEY from\n"
  printf "      the CI Automation Bot GitHub App. Requires --app-id and --pem-file\n"
  printf "      (or the CI_APP_ID / CI_PEM_FILE config vars at the top of this script).\n"
  printf "\n"
  printf "  ${b}org app-bypass${r}\n"
  printf "      Add the CI Automation Bot as a bypass actor on the '%s' ruleset\n"  "$RULESET_NAME"
  printf "      so it can push directly to protected branches without a PR.\n"
  printf "      Requires the ruleset to exist ('ruleset apply') and the app to be\n"
  printf "      installed org-wide (Settings → GitHub Apps → Configure → Install).\n"
  printf "\n"
  printf "  ${b}help${r}\n"
  printf "      Show this message.\n"
  printf "\n"
  printf "${b}CONFIGURATION${r}  (edit the top of this script)\n"
  printf "  ORG            = \"%s\"\n"  "$ORG"
  printf "  RULESET_NAME   = \"%s\"\n"  "$RULESET_NAME"
  printf "  TEAM_NAME      = \"%s\"\n"  "$TEAM_NAME"
  printf "  TEAM_MEMBERS   = (%s)\n"    "${TEAM_MEMBERS[*]}"
  printf "  RULESET_JSON   = \"%s\"\n"  "$RULESET_JSON"
  printf "  CI_APP_ID      = \"%s\"\n"  "$CI_APP_ID"
  printf "  CI_PEM_FILE    = \"%s\"\n"  "$CI_PEM_FILE"
  printf "\n"
  printf "${b}QUICK START${r}\n"
  printf "  # Preview what apply would do:\n"
  printf "  %s --dry-run ruleset apply\n\n"  "$(basename "$0")"
  printf "  # Apply ruleset (creates team + sends invites automatically):\n"
  printf "  %s ruleset apply\n\n"            "$(basename "$0")"
  printf "  # Check current state:\n"
  printf "  %s ruleset status\n"             "$(basename "$0")"
  printf "  %s org audit\n\n"                "$(basename "$0")"
}

main() {
  # --- Parse global flags (consume them before positional args) ---------------
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)  DRY_RUN=true; shift ;;
      --force)    FORCE=true;   shift ;;
      --app-id)   [[ -n "${2:-}" ]] || die "--app-id requires a value."
                  CI_APP_ID="$2"; shift 2 ;;
      --pem-file) [[ -n "${2:-}" ]] || die "--pem-file requires a value."
                  CI_PEM_FILE="$2"; shift 2 ;;
      --)         shift; break  ;;
      -*)         die "Unknown flag: '$1'. Run '$(basename "$0") help' for usage." ;;
      *)          break ;;
    esac
  done

  local command="${1:-}"
  local subcommand="${2:-}"

  # Short-circuit for help — no auth or tooling needed
  case "$command" in
    help|--help|-h|"")
      usage
      return 0
      ;;
  esac

  [[ "$DRY_RUN" == "true" ]] && log_warn "DRY-RUN mode active — no changes will be made to GitHub."

  # Always verify tooling and auth before doing anything
  require_commands
  require_gh_auth

  case "$command" in
    ruleset)
      case "$subcommand" in
        apply)  cmd_ruleset_apply  ;;
        remove) cmd_ruleset_remove ;;
        status) cmd_ruleset_status ;;
        "")     usage; die "Missing subcommand for 'ruleset'. Expected: apply | remove | status" ;;
        *)      usage; die "Unknown subcommand: 'ruleset ${subcommand}'" ;;
      esac
      ;;

    org)
      case "$subcommand" in
        harden)           cmd_org_harden           ;;
        require-2fa)      cmd_org_require_2fa      ;;
        enable-security)  cmd_org_enable_security  ;;
        audit)            cmd_org_audit            ;;
        disable-codeql)   cmd_org_disable_codeql   ;;
        app-secrets)      cmd_org_app_secrets      ;;
        app-bypass)       cmd_org_app_bypass       ;;
        "")               usage; die "Missing subcommand for 'org'. Expected: harden | require-2fa | enable-security | audit | disable-codeql | app-secrets | app-bypass" ;;
        *)                usage; die "Unknown subcommand: 'org ${subcommand}'" ;;
      esac
      ;;

    help|--help|-h|"")
      usage
      ;;

    *)
      usage
      die "Unknown command: '${command}'"
      ;;
  esac
}

main "$@"
