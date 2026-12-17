# Use GNU make: gmake check
RUBY_BIN ?= /opt/homebrew/opt/ruby/bin
export PATH := $(RUBY_BIN):$(PATH)
GEM_VERSION := $(shell sed -n 's/.*VERSION = "\(.*\)"/\1/p' lib/review_notes/version.rb)
GEM_FILE := pkg/review-notes-$(GEM_VERSION).gem
REPO := aygp-dr/review-notes-rb
SPEC_VERSION := $(shell sed -n 's/.*"spec": "\(.*\)".*/\1/p' oracle/manifest.json)
HOST_VERSION := $(shell sed -n 's/^.+PROPERTY: version //p' host.org)

.PHONY: help deps test leak-scan self-test gate check package package-check release publish
help: ## List targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*## "}{printf "  %-13s %s\n",$$1,$$2}'
deps: ## Install rack and minitest with bundler
	bundle install
test: ## Minitest: what the gate can't see (P, A7 across processes, E1, the bind address)
	bundle exec ruby -Ilib -Itest -e 'Dir["test/*_test.rb"].sort.each { |file| require_relative file }'
leak-scan: ## Fail on home paths, private addresses or queue ids in the tree or history
	@script/leak-scan
self-test: ## The gate's own calibration (G2)
	python3 gates/check.py --self-test
gate: ## The gate against the bundled server, in each configuration; GATE_FLAGS=--slow checks T4's dropped
	bundle exec ruby script/gate.rb $(GATE_FLAGS)
check: test leak-scan self-test gate ## Everything above

# The gem is dated by the last commit (SOURCE_DATE_EPOCH), so a build of one commit is the same bytes.
package: ## Build pkg/review-notes-VERSION.gem and pkg/SHA256SUMS
	@mkdir -p pkg
	SOURCE_DATE_EPOCH=$$(git log -1 --format=%ct) gem build review-notes.gemspec --output $(GEM_FILE)
	@cd pkg && shasum -a 256 $(notdir $(GEM_FILE)) > SHA256SUMS && cat SHA256SUMS
package-check: ## Unpack the built gem; check files, leaks, seals, install and load
	@test -f $(GEM_FILE) || { echo "no $(GEM_FILE): run gmake package"; exit 2; }
	@cd pkg && shasum -a 256 -c SHA256SUMS
	ruby script/package-check.rb $(GEM_FILE)
release: ## Tag vVERSION and make a GitHub release with the gem: gmake release VERSION=x.y.z
	@test -n "$(VERSION)" || { echo "VERSION= required"; exit 2; }
	@test "$(VERSION)" = "$(GEM_VERSION)" || { echo "VERSION $(VERSION) isn't the gemspec's $(GEM_VERSION)"; exit 2; }
	@test -z "$$(git status --porcelain)" || { echo "the tree isn't clean"; exit 2; }
	@git fetch -q origin && test "$$(git rev-parse HEAD)" = "$$(git rev-parse origin/main)" || { echo "HEAD isn't origin/main: push first"; exit 2; }
	@! git rev-parse -q --verify "refs/tags/v$(VERSION)" >/dev/null || { echo "v$(VERSION) exists"; exit 2; }
	$(MAKE) check package package-check
	git tag -a v$(VERSION) -m "review-notes $(VERSION) (Ruby): spec $(SPEC_VERSION), host profile $(HOST_VERSION)"
	git push origin v$(VERSION)
	gh release create v$(VERSION) --repo $(REPO) --verify-tag --title "review-notes $(VERSION)" \
	  --notes "review-notes $(VERSION), Rack middleware for development. Implements the review-notes spec $(SPEC_VERSION) (sealed; gmake check ran its gate at this tag) and serves the overlay sealed by the host-app profile $(HOST_VERSION). Not published to rubygems. Install: README.md, Install. Verify: shasum -a 256 -c SHA256SUMS." \
	  $(GEM_FILE) pkg/SHA256SUMS
publish: ## Not here: publishing to rubygems is the owner's go
	@echo "publish: not done here; rubygems is the owner's go"; exit 1
