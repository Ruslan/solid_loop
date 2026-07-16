---
name: coverage-report
description: Script for analyzing test coverage from coverage/coverage.json. Group by directory, filter by pattern, check git diff coverage, shows uncovered line numbers.
---

# Coverage Report

After running tests with SimpleCov (JSON formatter enabled), use the script to analyze results.

## Prerequisites

Tests must be run first to generate `coverage/coverage.json`:

```bash
bundle exec rspec
```

## Usage

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb [options]
```

## Options

- `-s, --sort MODE`: Sort mode (`worst`, `uncovered`, `partial`, `full`). Default: `worst`.
- `-f, --filter PATTERN`: Filter by file name / pattern (regex).
- `-g, --git MODE`: Git diff mode (`staged`, `unstaged`, `head`, `branch`). Analyzes coverage only for changed lines.

## Commands

### Full report — all files grouped by directory

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb
```

### Filter by file name / pattern (regex)

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -f tool
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -f middleware
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -f 'controllers/.*_controller'
```

### Git diff modes — coverage of changed lines only

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -g staged    # staged changes only
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -g unstaged  # unstaged changes only
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -g head      # last commit (HEAD~1..HEAD)
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -g branch    # all changes since branching from main/master
```

Git mode parses `git diff` output and shows coverage **only for the lines you actually changed**. Files without changed lines in `app/` are excluded. Uncovered line numbers shown are **intersected with the diff** — only changed lines that lack test coverage are listed.

### Sort modes

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s worst      # all files sorted worst-first (default)
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s uncovered  # only 0% coverage files
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s partial    # only partially covered (1-99%)
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s full       # only 100% covered files
```

### Combine options

```bash
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s uncovered -f service
ruby .agents/skills/coverage-report/scripts/coverage_report.rb -s worst -f tool -g staged
```

## Output Format

```
============================================================
  Coverage Report [filter: service]
  397/447 lines (88.81%)
============================================================

--- app/services (88.8% | 397/447) ---
   81.8%  app/services/message_building_service.rb  (4 missed of 22)
         uncovered: 26-27, 40-41
   83.3%  app/services/tool_execution_service.rb  (6 missed of 36)
         uncovered: 19, 35, 66-67, 85-86
   90.7%  app/services/session_recovery_service.rb  (5 missed of 54)
         uncovered: 39-40, 53-54, 125
  100.0%  app/services/envelope_builder.rb  (0 missed of 12)
```

Each group shows: directory name, group coverage %, covered/total lines.
Each file shows: coverage %, path, missed lines count, total relevant lines, and **uncovered line ranges**.

Consecutive uncovered lines are collapsed into ranges (`26-27` instead of `26, 27`).

In git mode, files are tagged with `[changed]` and stats reflect only changed lines. The `uncovered:` line shows only those changed lines that are not covered by tests — this is the primary signal for what needs test attention.

## Groups

Files are automatically grouped into:
- `app/controllers`, `app/models`, `app/services`, `app/helpers`
- `app/jobs`, `app/mailers`, `app/queries`, `app/channels`
- `app/concerns`, `app/views`
- `app/other` — anything else under `app/` (admin, configs, etc.)

## When to Use

- **After implementing a feature + tests**: `-g staged` to verify changed lines are covered — uncovered line numbers point directly to gaps.
- **After a PR is ready**: `-g branch` to review coverage of all branch changes.
- **Exploring weak spots**: `-s partial` to find partially covered files with specific line numbers to target.
- **Checking specific area**: `-s partial -f toolset` to focus on a domain.
- **Finding dead code**: `-s uncovered` to find completely untested files.
