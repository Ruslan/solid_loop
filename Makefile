.PHONY: test test-all test-71 test-72 test-81 coverage ci

# Default Rails version (8.1)
test:
	bundle exec rspec

# All supported Rails versions via appraisals
test-all:
	bundle exec appraisal rspec

test-71:
	bundle exec appraisal rails-7-1 rspec

test-72:
	bundle exec appraisal rails-7-2 rspec

test-81:
	bundle exec appraisal rails-8-1 rspec

# Run full suite and open coverage report
coverage:
	bundle exec rspec && bundle exec rake 'coverage:report[sort,filter,git]'

# Full CI: gem suite + all Rails versions, coverage merged across all runs
ci:
	rm -f coverage/.resultset.json
	COVERAGE_NAME=gem bundle exec rspec
	COVERAGE_NAME=rails-7-1 bundle exec appraisal rails-7-1 rspec
	COVERAGE_NAME=rails-7-2 bundle exec appraisal rails-7-2 rspec
	COVERAGE_NAME=rails-8-1 bundle exec appraisal rails-8-1 rspec
	bundle exec rake 'coverage:report[sort]'
