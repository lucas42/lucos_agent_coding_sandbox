#!/bin/bash
# setup-repos.sh — Run this inside the Lima VM after first boot.
#
# What this does:
#   1. Generates a new Ed25519 SSH key for Claude inside this VM
#   2. Prints the public key so you can add it to GitHub
#   3. Waits for you to confirm the key has been added
#   4. Tests GitHub SSH connectivity
#   5. Authenticates the GitHub CLI using device code flow
#   6. Clones lucos_claude_config -> ~/.claude
#   7. Clones all non-archived lucas42 repositories into ~/sandboxes/
#      (including private repos, since gh CLI is authenticated)
#
# This script is idempotent — safe to re-run.

set -euo pipefail

SSH_KEY="$HOME/.ssh/id_ed25519_lucos_agent"
SANDBOXES="$HOME/sandboxes"

echo "======================================================="
echo "  lucOS Agent Coding Sandbox -- Repository Setup"
echo "======================================================="
echo ""

# ---------------------------------------------------------------------------
# Step 1: Generate SSH key
# ---------------------------------------------------------------------------
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [ -f "$SSH_KEY" ]; then
    echo "SSH key already exists at $SSH_KEY -- skipping generation."
else
    echo "Generating new Ed25519 SSH key..."
    ssh-keygen -t ed25519 -C "lucos-agent-coding-sandbox" -f "$SSH_KEY" -N ""
    echo "Key generated."
fi

echo ""
echo "-------------------------------------------------------"
echo "  ACTION REQUIRED: Add this public key to GitHub"
echo "-------------------------------------------------------"
echo ""
echo "Go to:  https://github.com/settings/keys"
echo "Click 'New SSH key', title it 'lucos-agent-coding-sandbox',"
echo "set type to 'Authentication Key', and paste the following:"
echo ""
cat "${SSH_KEY}.pub"
echo ""
echo "-------------------------------------------------------"
echo ""
read -rp "Press Enter once you have added the key to GitHub... "

# ---------------------------------------------------------------------------
# Step 2: Configure SSH to use this key for GitHub
# ---------------------------------------------------------------------------
SSH_CONFIG="$HOME/.ssh/config"

if grep -q "Host github.com" "$SSH_CONFIG" 2>/dev/null; then
    echo "SSH config already has a github.com entry -- skipping."
else
    {
        echo ""
        echo "Host github.com"
        echo "    HostName github.com"
        echo "    User git"
        echo "    IdentityFile ~/.ssh/id_ed25519_lucos_agent"
        echo "    IdentitiesOnly yes"
        echo "    ServerAliveInterval 60"
        echo "    ServerAliveCountMax 3"
    } >> "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
    echo "SSH config updated."
fi

# ---------------------------------------------------------------------------
# Step 2.5: Install known_hosts for production hosts
# ---------------------------------------------------------------------------
KNOWN_HOSTS="$HOME/.ssh/known_hosts"
REPO_KNOWN_HOSTS="$(dirname "$0")/ssh/known_hosts"

if [ -f "$REPO_KNOWN_HOSTS" ]; then
    # Append any entries not already present (idempotent)
    while IFS= read -r line; do
        if [ -n "$line" ] && ! grep -qF "$line" "$KNOWN_HOSTS" 2>/dev/null; then
            echo "$line" >> "$KNOWN_HOSTS"
        fi
    done < "$REPO_KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    echo "Production host keys installed in $KNOWN_HOSTS."
else
    echo "WARNING: ssh/known_hosts not found in repo -- skipping."
fi

# ---------------------------------------------------------------------------
# Step 3: Test GitHub SSH connectivity
# ---------------------------------------------------------------------------
echo ""
echo "Testing GitHub SSH connectivity..."
SSH_RESULT=$(ssh -T git@github.com -o StrictHostKeyChecking=accept-new 2>&1 || true)
echo "$SSH_RESULT"
if echo "$SSH_RESULT" | grep -q "successfully authenticated"; then
    echo "GitHub SSH authentication successful."
else
    echo ""
    echo "WARNING: GitHub SSH test did not return the expected success message."
    echo "The key may not have been saved correctly, or GitHub may be slow to"
    echo "propagate the new key. If cloning fails below, check the key on"
    echo "https://github.com/settings/keys and re-run this script."
    echo ""
    read -rp "Continue anyway? (y/N) " CONTINUE
    if [[ ! "$CONTINUE" =~ ^[Yy]$ ]]; then
        echo "Aborting."
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Step 4: Authenticate GitHub CLI (for private repo access)
# ---------------------------------------------------------------------------
echo ""
echo "Authenticating GitHub CLI..."
if gh auth status &>/dev/null; then
    echo "GitHub CLI already authenticated."
else
    echo "This will use a device code flow."
    echo "A URL and one-time code will be shown below."
    echo "Open the URL on your Mac browser and enter the code to authenticate."
    echo ""
    # --git-protocol ssh: use SSH for git operations
    # gh will show a device code URL since we are in a headless environment
    gh auth login --git-protocol ssh --hostname github.com
fi

# ---------------------------------------------------------------------------
# Step 5: Clone lucos_claude_config -> ~/.claude
# ---------------------------------------------------------------------------
echo ""
echo "Cloning lucos_claude_config -> ~/.claude ..."
if [ -d "$HOME/.claude/.git" ]; then
    echo "~/.claude already has a git repo -- pulling latest."
    git -C "$HOME/.claude" pull --ff-only || echo "  (could not fast-forward, skipping pull)"
elif [ -d "$HOME/.claude" ] && [ "$(ls -A "$HOME/.claude" 2>/dev/null)" ]; then
    echo "WARNING: ~/.claude exists and is non-empty but is not a git repo."
    echo "Moving existing contents to ~/.claude.bak before cloning."
    mv "$HOME/.claude" "$HOME/.claude.bak"
    git clone git@github.com:lucas42/lucos_claude_config.git "$HOME/.claude"
else
    git clone git@github.com:lucas42/lucos_claude_config.git "$HOME/.claude"
fi
echo "lucos_claude_config cloned to ~/.claude"

# ---------------------------------------------------------------------------
# Step 6: Clone all non-archived lucas42 repos into ~/sandboxes/
# ---------------------------------------------------------------------------
echo ""
echo "Fetching list of lucas42 repositories from GitHub..."

# Use authenticated gh CLI to get all repos including private ones
REPO_LIST=$(gh repo list lucas42 --limit 200 --json name,sshUrl,isArchived \
    --jq '.[] | select(.isArchived == false) | .sshUrl')

REPOS=()
while IFS= read -r line; do
    [ -n "$line" ] && REPOS+=("$line")
done <<< "$REPO_LIST"

echo "Found ${#REPOS[@]} non-archived repositories."
echo ""

mkdir -p "$SANDBOXES"

CLONED=0
UPDATED=0
SKIPPED=0

for REPO_URL in "${REPOS[@]}"; do
    REPO_NAME=$(basename "$REPO_URL" .git)

    # lucos_claude_config is already at ~/.claude
    if [ "$REPO_NAME" = "lucos_claude_config" ]; then
        echo "  [skip] $REPO_NAME (already at ~/.claude)"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    TARGET="$SANDBOXES/$REPO_NAME"
    if [ -d "$TARGET/.git" ]; then
        echo "  [pull] $REPO_NAME"
        git -C "$TARGET" pull --ff-only 2>/dev/null \
            || echo "    (could not fast-forward, skipping pull)"
        UPDATED=$((UPDATED + 1))
    else
        echo "  [clone] $REPO_NAME"
        git clone "$REPO_URL" "$TARGET" 2>/dev/null \
            || echo "    WARNING: clone failed for $REPO_NAME"
        CLONED=$((CLONED + 1))
    fi
done

# ---------------------------------------------------------------------------
# Step 7: Install cron job for auto-committing agent memory changes
# ---------------------------------------------------------------------------
echo ""
echo "Installing cron job for agent memory auto-commit..."

CRON_SCRIPT="$HOME/.claude/scripts/commit-agent-memory.sh"
CRON_LOG="$HOME/.claude/scripts/commit-agent-memory.log"
CRON_ENTRY="*/15 * * * * $CRON_SCRIPT >> $CRON_LOG 2>&1"

if crontab -l 2>/dev/null | grep -qF "$CRON_SCRIPT"; then
    echo "Cron job already installed -- skipping."
else
    # Append to any existing crontab entries (or start fresh if none)
    ( crontab -l 2>/dev/null; echo "$CRON_ENTRY" ) | crontab -
    echo "Cron job installed: runs every 15 minutes."
    echo "  Script: $CRON_SCRIPT"
    echo "  Log:    $CRON_LOG"
fi

# ---------------------------------------------------------------------------
# Step 7.5: Generate ~/.bash_aliases for lucos persona shortcuts
# ---------------------------------------------------------------------------
echo ""
echo "Generating ~/.bash_aliases for lucos persona shortcuts..."

BASH_ALIASES_FILE="$HOME/.bash_aliases"
touch "$BASH_ALIASES_FILE"

# The persona helper + function block is regenerated from scratch each run
# (the format may change between versions), but NEVER by truncating the
# whole file — lima.yaml's boot-time provisioning appends its own
# career-advisor entry to this same file before setup-repos.sh is ever run
# by hand, and a truncating write here silently destroyed it on every
# re-run. Instead, the block is delimited by marker comments so it can be
# replaced in place, leaving anything else in ~/.bash_aliases untouched.
# See lucas42/lucos_agent_coding_sandbox#104.
ALIASES_MARKER_BEGIN="# BEGIN lucos-managed persona functions (generated by setup-repos.sh -- do not edit by hand)"
ALIASES_MARKER_END="# END lucos-managed persona functions"

PERSONA_BLOCK=$(mktemp)
{
    echo "$ALIASES_MARKER_BEGIN"
    echo '# Launch Claude Code directly as a specific lucos persona.'
    echo '# Uses functions (not aliases) so process substitution works correctly.'
    echo '_lucos_persona() {'
    echo '    local persona="$1"; shift'
    echo '    claude --append-system-prompt-file <('
    echo '        echo "You are operating directly as the ${persona} persona. Do not act as a dispatcher. Do not route tasks to other agents via the Task tool."'
    echo '        echo'
    echo '        cat ~/.claude/agents/${persona}.md'
    echo '    ) "$@"'
    echo '}'
    ALIASES_ADDED=0
    for PERSONA_FILE in "$HOME/.claude/agents/lucos-"*.md; do
        [ -f "$PERSONA_FILE" ] || continue
        PERSONA_NAME=$(basename "$PERSONA_FILE" .md)
        echo "${PERSONA_NAME}() { _lucos_persona ${PERSONA_NAME} \"\$@\"; }"
        echo "  [added] ${PERSONA_NAME}" >&2
        ALIASES_ADDED=$((ALIASES_ADDED + 1))
    done
    echo "$ALIASES_MARKER_END"
} > "$PERSONA_BLOCK"

if grep -qF "$ALIASES_MARKER_BEGIN" "$BASH_ALIASES_FILE"; then
    # Re-run: replace the existing managed block in place.
    awk -v begin="$ALIASES_MARKER_BEGIN" -v end="$ALIASES_MARKER_END" -v blockfile="$PERSONA_BLOCK" '
        $0 == begin { while ((getline line < blockfile) > 0) print line; close(blockfile); skip=1; next }
        $0 == end   { skip=0; next }
        skip        { next }
        { print }
    ' "$BASH_ALIASES_FILE" > "${BASH_ALIASES_FILE}.tmp"
    mv "${BASH_ALIASES_FILE}.tmp" "$BASH_ALIASES_FILE"
else
    # First run: append the managed block, preserving whatever is already
    # in the file (e.g. lima.yaml's career-advisor entry).
    cat "$PERSONA_BLOCK" >> "$BASH_ALIASES_FILE"
fi
rm -f "$PERSONA_BLOCK"

# Add tmux-claude alias: starts (or re-attaches to) a tmux session running Claude.
# Claude teammates use the tmux backend and inherit bypassPermissions from this session.
# Guarded (like lima.yaml's career-advisor entry) now that Step 7.5 no longer
# truncates the file on re-run -- without this check, re-running the script
# would append a duplicate tmux-claude block every time instead of leaving
# the existing one alone.
if ! grep -qF "alias tmux-claude=" "$BASH_ALIASES_FILE"; then
    echo "" >> "$BASH_ALIASES_FILE"
    echo "# Start (or re-attach to) a tmux session running Claude." >> "$BASH_ALIASES_FILE"
    echo "# Claude teammates use the tmux backend and inherit bypassPermissions from this session." >> "$BASH_ALIASES_FILE"
    echo "alias tmux-claude='tmux new-session -A -s main claude'" >> "$BASH_ALIASES_FILE"
fi

echo "$ALIASES_ADDED persona function(s) written to $BASH_ALIASES_FILE"

# ---------------------------------------------------------------------------
# Step 7.6: Configure ~/.tmux.conf
# ---------------------------------------------------------------------------
echo ""
echo "Configuring ~/.tmux.conf..."
TMUX_CONF="$HOME/.tmux.conf"
if ! grep -q 'mouse on' "$TMUX_CONF" 2>/dev/null; then
  echo "set -g mouse on" >> "$TMUX_CONF"
  echo "  [added] mouse support"
fi

echo ""
echo "======================================================="
echo "  Setup complete!"
echo "======================================================="
echo ""
echo "Summary:"
echo "  Cloned:  $CLONED repositories"
echo "  Updated: $UPDATED repositories"
echo "  Skipped: $SKIPPED repositories"
echo ""
echo "Key locations:"
echo "  ~/.claude         <- lucos_claude_config (Claude config + personas)"
echo "  ~/sandboxes/      <- all other lucas42 repositories"
echo "  ~/.ssh/id_ed25519_lucos_agent  <- SSH key for GitHub"
echo ""
echo "To launch Claude Code inside the VM:"
echo "  cd ~/sandboxes/<repo-name>"
echo "  claude"
echo ""
