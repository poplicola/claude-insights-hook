#!/bin/bash
# insights-hook.sh — Self-improving Claude Code
#
# Triggered by a FileChanged hook when /insights generates report.html.
# 1. Aggregates session facet data into a structured summary
# 2. Backs up current config to a GitHub repo (optional)
# 3. Launches a background Claude session that reads the summary and
#    makes targeted updates to CLAUDE.md and memory files
#
# Can also be run manually: ./insights-hook.sh
#
# Configuration (set in ~/.claude/insights-hook.conf or as env vars):
#   INSIGHTS_BACKUP_REPO  — GitHub repo URL for config backups (optional)
#   INSIGHTS_BACKUP_DIR   — Local path for backup repo clone (default: ~/.claude/config-backup)
#   INSIGHTS_CLAUDE_MD    — Space-separated paths to CLAUDE.md files to read/update
#   INSIGHTS_MEMORY_DIR   — Path to memory directory (optional)
#   INSIGHTS_MAX_BUDGET   — Max spend per run in USD (default: 1.50)
#   INSIGHTS_LOG          — Log file path (default: ~/.claude/usage-data/insights-hook.log)

set -euo pipefail

# Load config file if it exists
CONF="$HOME/.claude/insights-hook.conf"
if [ -f "$CONF" ]; then
    # shellcheck source=/dev/null
    source "$CONF"
fi

# Defaults
FACETS_DIR="$HOME/.claude/usage-data/facets"
META_DIR="$HOME/.claude/usage-data/session-meta"
LOG="${INSIGHTS_LOG:-$HOME/.claude/usage-data/insights-hook.log}"
SUMMARY="/tmp/insights-summary-$(date +%Y%m%d).json"
CLAUDE="${INSIGHTS_CLAUDE_BIN:-$(command -v claude || echo "$HOME/.local/bin/claude")}"
BACKUP_REPO="${INSIGHTS_BACKUP_REPO:-}"
BACKUP_DIR="${INSIGHTS_BACKUP_DIR:-$HOME/.claude/config-backup}"
MAX_BUDGET="${INSIGHTS_MAX_BUDGET:-1.50}"

# CLAUDE.md files to track — set your own or use these defaults
if [ -z "${INSIGHTS_CLAUDE_MD:-}" ]; then
    CLAUDE_MD_FILES=("$HOME/.claude/CLAUDE.md")
    # Auto-detect project CLAUDE.md if we're in a project
    if [ -f "./CLAUDE.md" ]; then
        CLAUDE_MD_FILES+=("$(pwd)/CLAUDE.md")
    fi
else
    read -ra CLAUDE_MD_FILES <<< "$INSIGHTS_CLAUDE_MD"
fi

MEMORY_DIR="${INSIGHTS_MEMORY_DIR:-}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

log "=== Insights hook triggered ==="

# ─── Step 1: Aggregate facet data ───────────────────────────────────────────

if [ ! -d "$FACETS_DIR" ] || [ -z "$(ls -A "$FACETS_DIR" 2>/dev/null)" ]; then
    log "No facet data found. Nothing to do."
    exit 0
fi

python3 << 'PYEOF' > "$SUMMARY"
import json, os, glob
from collections import Counter
from datetime import datetime, timedelta, timezone

facets_dir = os.path.expanduser("~/.claude/usage-data/facets")
meta_dir = os.path.expanduser("~/.claude/usage-data/session-meta")
cutoff = (datetime.now(timezone.utc) - timedelta(days=30)).isoformat()

def safe_load(path):
    try:
        with open(path) as fh:
            return json.load(fh)
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None

meta_by_id = {}
for f in glob.glob(os.path.join(meta_dir, "*.json")):
    m = safe_load(f)
    if m and "session_id" in m:
        meta_by_id[m["session_id"]] = m

friction_counts = Counter()
friction_details = []
goal_counts = Counter()
outcome_counts = Counter()
session_types = Counter()
helpfulness = Counter()
success_types = Counter()
summaries = []
projects = Counter()
total_sessions = 0
recent_sessions = 0
total_tokens_in = 0
total_tokens_out = 0
tool_counts = Counter()

for f in glob.glob(os.path.join(facets_dir, "*.json")):
    facet = safe_load(f)
    if not facet:
        continue
    sid = facet.get("session_id", "")
    meta = meta_by_id.get(sid, {})
    total_sessions += 1
    start = meta.get("start_time", "")
    if start and start < cutoff:
        continue
    recent_sessions += 1
    for ftype, count in facet.get("friction_counts", {}).items():
        friction_counts[ftype] += count
    detail = facet.get("friction_detail", "")
    if detail:
        friction_details.append(detail)
    for gtype, count in facet.get("goal_categories", {}).items():
        goal_counts[gtype] += count
    outcome_counts[facet.get("outcome", "unknown")] += 1
    session_types[facet.get("session_type", "unknown")] += 1
    helpfulness[facet.get("claude_helpfulness", "unknown")] += 1
    success_types[facet.get("primary_success", "unknown")] += 1
    s = facet.get("brief_summary", "")
    if s:
        summaries.append(s)
    proj = meta.get("project_path", "unknown")
    projects[proj.split("/")[-1] if "/" in proj else proj] += 1
    total_tokens_in += meta.get("input_tokens", 0)
    total_tokens_out += meta.get("output_tokens", 0)
    for tool, cnt in meta.get("tool_counts", {}).items():
        tool_counts[tool] += cnt

result = {
    "period": f"Last 30 days (as of {datetime.now().strftime('%Y-%m-%d')})",
    "total_sessions": total_sessions,
    "recent_sessions": recent_sessions,
    "tokens": {"input": total_tokens_in, "output": total_tokens_out},
    "top_projects": dict(projects.most_common(10)),
    "goal_categories": dict(goal_counts.most_common(10)),
    "outcomes": dict(outcome_counts),
    "session_types": dict(session_types.most_common(10)),
    "helpfulness": dict(helpfulness),
    "success_types": dict(success_types.most_common(10)),
    "friction_types": dict(friction_counts.most_common(10)),
    "friction_details": friction_details[-20:],
    "tool_usage": dict(tool_counts.most_common(10)),
    "recent_summaries": summaries[-15:],
}
print(json.dumps(result, indent=2))
PYEOF

SESSION_COUNT=$(python3 -c "import json; d=json.load(open('$SUMMARY')); print(d['recent_sessions'])")
FRICTION_COUNT=$(python3 -c "import json; d=json.load(open('$SUMMARY')); print(len(d['friction_details']))")
log "Summary: $SESSION_COUNT sessions, $FRICTION_COUNT friction events"

# ─── Step 2: Backup config to GitHub (if configured) ───────────────────────

if [ -n "$BACKUP_REPO" ]; then
    log "Backing up config to $BACKUP_REPO"

    # Initialize backup repo if needed
    if [ ! -d "$BACKUP_DIR/.git" ]; then
        git clone "$BACKUP_REPO" "$BACKUP_DIR" 2>>"$LOG" || {
            # Empty repo — initialize locally and set remote
            mkdir -p "$BACKUP_DIR"
            git -C "$BACKUP_DIR" init -b main 2>>"$LOG"
            git -C "$BACKUP_DIR" remote add origin "$BACKUP_REPO" 2>>"$LOG" || true
        }
    fi

    # Copy config files into backup
    mkdir -p "$BACKUP_DIR/claude-md" "$BACKUP_DIR/memory" "$BACKUP_DIR/settings"

    for md_file in "${CLAUDE_MD_FILES[@]}"; do
        if [ -f "$md_file" ]; then
            # Use a safe filename: replace / with __
            safe_name=$(echo "$md_file" | sed 's|/|__|g' | sed 's|^__||')
            cp "$md_file" "$BACKUP_DIR/claude-md/$safe_name"
        fi
    done

    # Backup settings
    [ -f "$HOME/.claude/settings.json" ] && cp "$HOME/.claude/settings.json" "$BACKUP_DIR/settings/global-settings.json"
    [ -f ".claude/settings.json" ] && cp ".claude/settings.json" "$BACKUP_DIR/settings/project-settings.json"

    # Backup memory directory
    if [ -n "$MEMORY_DIR" ] && [ -d "$MEMORY_DIR" ]; then
        cp "$MEMORY_DIR"/*.md "$BACKUP_DIR/memory/" 2>/dev/null || true
    fi

    # Also save the summary that triggered this run
    cp "$SUMMARY" "$BACKUP_DIR/last-insights-summary.json"

    # Commit and push
    git -C "$BACKUP_DIR" add -A 2>>"$LOG"
    if ! git -C "$BACKUP_DIR" diff --cached --quiet 2>/dev/null; then
        git -C "$BACKUP_DIR" commit -m "Pre-insights backup $(date '+%Y-%m-%d %H:%M')" >>"$LOG" 2>&1
        git -C "$BACKUP_DIR" push -u origin main >>"$LOG" 2>&1 && \
            log "Backup pushed to GitHub" || \
            log "Backup committed locally (push failed — check remote auth)"
    else
        log "No config changes since last backup"
    fi
else
    log "No INSIGHTS_BACKUP_REPO configured, skipping backup"
fi

# ─── Step 3: Launch Claude for self-improvement (background) ────────────────

# Build the file list for Claude to read
FILE_READ_INSTRUCTIONS=""
for md_file in "${CLAUDE_MD_FILES[@]}"; do
    if [ -f "$md_file" ]; then
        FILE_READ_INSTRUCTIONS="$FILE_READ_INSTRUCTIONS
- $md_file"
    fi
done

if [ -n "$MEMORY_DIR" ] && [ -d "$MEMORY_DIR" ]; then
    MEMORY_INDEX="$MEMORY_DIR/MEMORY.md"
    if [ -f "$MEMORY_INDEX" ]; then
        FILE_READ_INSTRUCTIONS="$FILE_READ_INSTRUCTIONS
- $MEMORY_INDEX (memory index — read individual memory files as needed)"
    fi
fi

PROMPT="You are performing a self-improvement review based on Claude Code /insights data.

The JSON piped to you is a structured summary of the last 30 days of session data — friction patterns, goal types, outcomes, and session summaries. This was aggregated from the per-session facet files that /insights generates.

Your job:
1. Read the summary data piped to you.
2. Read these config files:$FILE_READ_INSTRUCTIONS
3. Based on the friction patterns and session data, identify:
   - Recurring friction that could be prevented with CLAUDE.md rules
   - Patterns that suggest missing tools, hooks, or workflows
   - Things that are working well (reinforce, do not remove)
4. Make SMALL, TARGETED updates:
   - Add or update rules in CLAUDE.md files if a friction pattern has occurred 3+ times
   - Add a memory note if you discover a non-obvious workflow pattern
   - Do NOT rewrite sections that are working fine
   - Do NOT add speculative rules — only address observed friction
5. Output a brief report of what you changed and why.

Rules:
- Be conservative. One good rule beats five speculative ones.
- If there is nothing actionable, say so and make no changes. That is fine.
- Never remove existing rules unless they directly contradict the data.
- Keep the same formatting style as the existing files."

CHANGE_REPORT="$HOME/.claude/usage-data/last-insights-changes.md"

log "Launching Claude analysis in background..."
nohup bash -c '
LOG="'"$LOG"'"
SUMMARY="'"$SUMMARY"'"
CLAUDE="'"$CLAUDE"'"
BACKUP_DIR="'"$BACKUP_DIR"'"
BACKUP_REPO="'"$BACKUP_REPO"'"
CHANGE_REPORT="'"$CHANGE_REPORT"'"
PROMPT='"$(printf '%q' "$PROMPT")"'

# Run Claude
cat "$SUMMARY" | "$CLAUDE" \
    -p "$PROMPT" \
    --allowedTools "Read,Edit,Write,Glob,Grep" \
    --max-turns 15 \
    >> "$LOG" 2>&1

echo "[$(date "+%Y-%m-%d %H:%M:%S")] Analysis complete" >> "$LOG"

# Generate change report by diffing tracked files against backup
{
    echo "# Insights Self-Improvement Report"
    echo "**Date:** $(date "+%Y-%m-%d %H:%M")"
    echo ""

    if [ -d "$BACKUP_DIR/claude-md" ]; then
        any_changes=false
        for backup_file in "$BACKUP_DIR"/claude-md/*.md; do
            [ -f "$backup_file" ] || continue
            basename=$(basename "$backup_file")
            # Reconstruct original path from safe name
            original=$(echo "$basename" | sed "s|__|/|g" | sed "s|^|/|")
            if [ -f "$original" ]; then
                changes=$(diff "$backup_file" "$original" 2>/dev/null || true)
                if [ -n "$changes" ]; then
                    any_changes=true
                    echo "## Changes to \`$(basename "$original")\`"
                    echo "\`$original\`"
                    echo ""
                    echo "\`\`\`diff"
                    echo "$changes"
                    echo "\`\`\`"
                    echo ""
                fi
            fi
        done

        if [ "$any_changes" = false ]; then
            echo "## No changes made"
            echo "The analysis found nothing actionable. All existing rules are validated by the data."
            echo ""
        fi
    fi

    if [ -d "$BACKUP_DIR/memory" ]; then
        for backup_file in "$BACKUP_DIR"/memory/*.md; do
            [ -f "$backup_file" ] || continue
            basename=$(basename "$backup_file")
            mem_dir=$(dirname "$BACKUP_DIR")/projects/*/memory 2>/dev/null
            # Check against the configured memory dir
            original=""
            for candidate in '"'${INSIGHTS_MEMORY_DIR:-/dev/null}'"'"/$basename"; do
                [ -f "$candidate" ] && original="$candidate" && break
            done
            if [ -n "$original" ] && [ -f "$original" ]; then
                changes=$(diff "$backup_file" "$original" 2>/dev/null || true)
                if [ -n "$changes" ]; then
                    echo "## Memory changes: \`$basename\`"
                    echo ""
                    echo "\`\`\`diff"
                    echo "$changes"
                    echo "\`\`\`"
                    echo ""
                fi
            fi
        done
    fi
} > "$CHANGE_REPORT"

echo "[$(date "+%Y-%m-%d %H:%M:%S")] Change report saved to $CHANGE_REPORT" >> "$LOG"

# Push post-change snapshot to backup repo
if [ -n "$BACKUP_REPO" ] && [ -d "$BACKUP_DIR/.git" ]; then
    # Re-copy files to capture changes
    for md_file in '"${CLAUDE_MD_FILES[*]}"'; do
        if [ -f "$md_file" ]; then
            safe_name=$(echo "$md_file" | sed "s|/|__|g" | sed "s|^__||")
            cp "$md_file" "$BACKUP_DIR/claude-md/$safe_name"
        fi
    done
    cp "$CHANGE_REPORT" "$BACKUP_DIR/last-change-report.md" 2>/dev/null || true
    git -C "$BACKUP_DIR" add -A 2>/dev/null
    if ! git -C "$BACKUP_DIR" diff --cached --quiet 2>/dev/null; then
        git -C "$BACKUP_DIR" commit -m "Post-insights changes $(date "+%Y-%m-%d %H:%M")" >> "$LOG" 2>&1
        git -C "$BACKUP_DIR" push >> "$LOG" 2>&1 && \
            echo "[$(date "+%Y-%m-%d %H:%M:%S")] Post-change snapshot pushed to GitHub" >> "$LOG" || \
            echo "[$(date "+%Y-%m-%d %H:%M:%S")] Post-change commit saved locally" >> "$LOG"
    fi
fi

echo "[$(date "+%Y-%m-%d %H:%M:%S")] Done" >> "$LOG"
' >> "$LOG" 2>&1 &

log "Background analysis PID: $!"
