# Contributor Coverage Workflow

Use the coverage rake task to verify changed-line coverage after changing application code.

## Contributor Rule

Uncovered changed lines means the task is not complete. Add tests before closing the task.

## Run Tests First

If `coverage/coverage.json` is missing, run the relevant test suite first.

Common commands from `README.md`:

```bash
bundle exec rspec
bundle exec appraisal rails-7-1 rspec
bundle exec appraisal rails-7-2 rspec
bundle exec appraisal rails-8-1 rspec
bundle exec appraisal rspec
```

For the full local CI flow, use:

```bash
make ci
```

`make ci` does the following:
- removes `coverage/.resultset.json`
- runs the default RSpec suite with `COVERAGE_NAME=gem`
- runs the Rails 7.1 appraisal suite with `COVERAGE_NAME=rails-7-1`
- runs the Rails 7.2 appraisal suite with `COVERAGE_NAME=rails-7-2`
- runs the Rails 8.1 appraisal suite with `COVERAGE_NAME=rails-8-1`
- prints the merged coverage summary with `bundle exec rake 'coverage:report[sort]'`

Use `make ci` when you want the closest local approximation of the full gem validation workflow across supported Rails versions.

## Changed-Line Coverage

```bash
# staged changes only
bundle exec rake 'coverage:report[worst,,staged]'

# all branch changes since main
bundle exec rake 'coverage:report[worst,,branch]'

# last commit
bundle exec rake 'coverage:report[worst,,head]'
```

## Explore Weak Spots

```bash
bundle exec rake 'coverage:report[partial]'
bundle exec rake 'coverage:report[partial,service]'
bundle exec rake 'coverage:report[worst,controller]'
bundle exec rake coverage:report
```

## Source Of Truth

- Task implementation: `tasks/coverage.rake`
- Coverage artifact: `coverage/coverage.json`
