# Use GNU make: gmake check
RUBY_BIN ?= /opt/homebrew/opt/ruby/bin
export PATH := $(RUBY_BIN):$(PATH)

.PHONY: help deps test leak-scan self-test gate check
help: ## List targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*## "}{printf "  %-10s %s\n",$$1,$$2}'
deps: ## Install rack and minitest with bundler
	bundle install
test: ## Minitest: what the gate can't see (P, A7 across processes, E1, the bind address)
	bundle exec ruby -Ilib -Itest -e 'Dir["test/*_test.rb"].sort.each { |file| require_relative file }'
leak-scan: ## Fail on home paths, private addresses or queue ids in the tree or history
	@script/leak-scan
self-test: ## The gate's own calibration (G2)
	python3 gates/check.py --self-test
gate: ## The gate against the bundled server, in each configuration
	bundle exec ruby script/gate.rb
check: test leak-scan self-test gate ## Everything above
