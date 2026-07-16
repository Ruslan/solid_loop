# Contributing to SolidLoop

Thanks for your interest in improving SolidLoop! This document explains how to
set up the project locally, run the test suite, and submit changes.

By participating in this project you agree to abide by our
[Code of Conduct](CODE_OF_CONDUCT.md).

## Getting started

SolidLoop is a Rails engine gem backed by ActiveJob + PostgreSQL. You will need:

- Ruby >= 3.1
- PostgreSQL (running locally and reachable by the dummy app)
- Bundler

Clone the repo and install dependencies:

```bash
git clone git@github.com:ruslan/solid_loop.git
cd solid_loop
bundle install
```

Prepare the test database (one-time):

```bash
cd test/dummy && RAILS_ENV=test bundle exec rails db:create db:schema:load && cd -
```

## Running the tests

The default suite runs against the current Rails version:

```bash
bundle exec rspec
# or
make test
```

We support Rails 7.1, 7.2, and 8.1 via [Appraisal](https://github.com/thoughtbot/appraisal).
Install the appraisal gemfiles and run the suite across all supported versions:

```bash
bundle exec appraisal install
bundle exec appraisal rspec
```

## Test coverage

Coverage is collected with SimpleCov (HTML + JSON formatters). After running the
suite, `coverage/coverage.json` is generated. Analyze it with the bundled Rake task:

```bash
bundle exec rake coverage:report            # full report, worst-covered first
bundle exec rake coverage:report'[partial]' # partially-covered files with line numbers
bundle exec rake coverage:report'[,,branch]' # coverage of lines changed on this branch
```

New code should ship with tests. Please check that your changed lines are covered
before opening a pull request.

## Submitting changes

1. Fork the repository and create a topic branch from the default branch.
2. Make your change with accompanying tests.
3. Ensure the full suite is green across supported Rails versions.
4. Update `CHANGELOG.md` under an `## [Unreleased]` heading describing your change.
5. Open a pull request with a clear description of the motivation and approach.

## Reporting bugs

Open an issue with:

- The SolidLoop version, Ruby version, and Rails version.
- A minimal reproduction (a failing spec is ideal).
- Expected vs. actual behavior, including any relevant backtrace.

## Coding style

Match the style of the surrounding code. Keep changes focused — unrelated
refactors are easier to review as separate pull requests.
