# AGENTS.md

## Testing

Follow the repository testing commands from `README.md`.

- Default test run: `bundle exec rspec`
- Specific Rails version: `bundle exec appraisal rails-7-1 rspec`, `bundle exec appraisal rails-7-2 rspec`, `bundle exec appraisal rails-8-1 rspec`
- All appraisals: `bundle exec appraisal rspec`

## Coverage

If you change application code, check changed-line coverage before closing the task.

- Coverage workflow doc: `docs/contributing/coverage.md`
- Coverage task: `lib/tasks/coverage.rake`
- Coverage artifact: `coverage/coverage.json`

## Agent Guidance

- Prefer the coverage rake task over manual coverage inspection.
- Run the relevant RSpec tests first, then run one of the changed-line coverage commands.
- Call out uncovered changed lines explicitly in your final handoff if any remain.
