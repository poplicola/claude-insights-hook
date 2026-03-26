# claude-insights-hook

A self-improving Claude Code setup. Run `/insights`, and your CLAUDE.md and memory files automatically update based on what's actually going wrong in your sessions.

## What it does

Claude Code's `/insights` command analyzes your sessions and generates a report with friction patterns, goal categories, and outcomes. But that report just sits there — you have to manually read it and decide what to change.

This hook closes the loop:

1. You run `/insights` in Claude Code
2. A `FileChanged` hook detects the new report
3. The script aggregates your session facet data (structured JSON, not HTML scraping) into a summary
4. Your current CLAUDE.md, memory, and settings are backed up to a private GitHub repo
5. A background Claude session reads the summary and makes small, targeted updates to your CLAUDE.md and memory based on observed friction patterns

```
/insights → report.html updated → hook fires → aggregate facets → backup to GitHub → Claude self-improves config
```

## How it works under the hood

`/insights` generates per-session facet files at `~/.claude/usage-data/facets/` with structured data:

```json
{
  "friction_counts": { "wrong_approach": 1, "buggy_code": 1 },
  "friction_detail": "Regex used /apps/ instead of /app/ ...",
  "goal_categories": { "bug_fix": 1 },
  "outcome": "mostly_achieved",
  "claude_helpfulness": "very_helpful"
}
```

The hook aggregates these across all recent sessions to find patterns — if "wrong_approach" shows up 33 times in 50 sessions, that's a signal worth acting on. The background Claude session is instructed to be conservative: only add rules for friction that's occurred 3+ times, never remove working rules, and make no changes if there's nothing actionable.

## Install

### 1. Copy the script

```bash
cp insights-hook.sh ~/bin/insights-hook.sh
chmod +x ~/bin/insights-hook.sh
```

### 2. Configure (optional but recommended)

```bash
cp insights-hook.conf.example ~/.claude/insights-hook.conf
```

Edit `~/.claude/insights-hook.conf`:

```bash
# Point to a private repo for config backups
INSIGHTS_BACKUP_REPO="https://github.com/YOUR_USERNAME/claude-config-backup.git"

# Tell it where your memory lives
INSIGHTS_MEMORY_DIR="$HOME/.claude/projects/-your-project/memory"

# Add all CLAUDE.md files you want tracked
INSIGHTS_CLAUDE_MD="$HOME/.claude/CLAUDE.md $HOME/your-project/CLAUDE.md"
```

### 3. Add the hook to Claude Code settings

Add this to `~/.claude/settings.json` (merge with existing hooks if you have them):

```json
{
  "hooks": {
    "FileChanged": [
      {
        "matcher": "report\\.html",
        "hooks": [
          {
            "type": "command",
            "command": "~/bin/insights-hook.sh",
            "timeout": 30
          }
        ]
      }
    ]
  }
}
```

### 4. Create your backup repo (optional)

```bash
gh repo create my-claude-backup --private
```

### 5. Run `/insights` in Claude Code

That's it. The hook fires, backs up your config, and launches a background Claude session that reads your friction data and updates your setup.

Check the log:
```bash
tail -f ~/.claude/usage-data/insights-hook.log
```

## What gets backed up

Before each self-improvement run, the hook commits a snapshot to your backup repo:

```
claude-config-backup/
  claude-md/          # All your CLAUDE.md files
  memory/             # Memory files (if configured)
  settings/           # global and project settings.json
  last-insights-summary.json  # The aggregated data that triggered changes
```

Each commit is timestamped, so you have full version history and can roll back any change.

## Configuration reference

| Variable | Default | Description |
|----------|---------|-------------|
| `INSIGHTS_BACKUP_REPO` | *(none)* | GitHub repo URL for backups. If unset, backup step is skipped |
| `INSIGHTS_BACKUP_DIR` | `~/.claude/config-backup` | Local clone path for backup repo |
| `INSIGHTS_CLAUDE_MD` | auto-detected | Space-separated CLAUDE.md paths |
| `INSIGHTS_MEMORY_DIR` | *(none)* | Memory directory path |
| `INSIGHTS_MAX_BUDGET` | `1.50` | Max API spend per run (USD) |
| `INSIGHTS_LOG` | `~/.claude/usage-data/insights-hook.log` | Log file path |
| `INSIGHTS_CLAUDE_BIN` | auto-detected | Path to `claude` binary |

## FAQ

**Will this make destructive changes to my CLAUDE.md?**
The Claude session is instructed to be conservative — only add rules for patterns that appear 3+ times, never remove working rules, and skip the run entirely if nothing is actionable. Plus, your config is backed up to GitHub before any changes are made.

**How much does each run cost?**
Typically under $0.50. The default budget cap is $1.50. The script reads a few files and writes small edits — it's not doing heavy generation.

**Does it run every time I use Claude Code?**
No. It only fires when `report.html` changes, which only happens when you run `/insights`. You control when it runs.

**Can I run it manually without `/insights`?**
Yes: `~/bin/insights-hook.sh`. It reads whatever facet data already exists.

## License

MIT
