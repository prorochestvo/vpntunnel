# vpntunnel — forward HTTP proxy over WireGuard
#
# `make run` needs at least one wg-quick .conf in ./configs/tunnels/ (auto-
# discovered at startup) or the daemon exits; `make generate-vpn-config` makes one.

GOLANGCI_VERSION := v2.12.2
# Revision the adoption gate compares against: only code newer than this is
# required to be clean while the standing findings are worked off.
LINT_BASE ?= origin/main

.PHONY: build build-vpntunnel run test lint lint-new format clean generate-vpn-config examination

build: format
	CGO_ENABLED=0 go build -o ./build/vpntunnel ./cmd/vpntunnel/

run: build
	# no -tls-cert-dir: the API serves plain HTTP (loopback-only dev). Pass the
	# flag to get HTTPS; production also serves plain HTTP, behind cloudflared.
	# source ./.env (a real shell source, so quoted values are handled correctly)
	# so local dev matches production, where the container env_file injects the
	# same vars (e.g. VPNTUNNEL_TELEGRAMBOT_DSN).
	@if [ -f .env ]; then set -a; . ./.env; set +a; fi; \
	CGO_ENABLED=0 go run ./cmd/vpntunnel -config ./configs/proxy.json

# Deliberately does not depend on lint. The old lint target was `go vet` plus an
# echo, and the recipe below already vets; now that lint runs golangci-lint,
# keeping the dependency would gate every test run on the standing findings.
# Re-add it once `make lint` is clean.
test:
	@out=$$(gofmt -l .); if [ -n "$$out" ]; then echo "$$out"; exit 1; fi
	CGO_ENABLED=0 go vet ./...
	go test -race ./...

## lint: golangci-lint over the whole tree, then the text-level review checks
lint:
	@command -v golangci-lint >/dev/null 2>&1 || { \
		echo "golangci-lint not found — install $(GOLANGCI_VERSION): https://golangci-lint.run/docs/welcome/install/local/"; \
		exit 1; \
	}
	CGO_ENABLED=0 golangci-lint run ./...
	@scripts/lint-checks.sh

## lint-new: lint only code changed since $(LINT_BASE); this is the mergeable gate
lint-new:
	@command -v golangci-lint >/dev/null 2>&1 || { \
		echo "golangci-lint not found — install $(GOLANGCI_VERSION): https://golangci-lint.run/docs/welcome/install/local/"; \
		exit 1; \
	}
	CGO_ENABLED=0 golangci-lint run --new-from-rev=$(LINT_BASE) ./...
	@scripts/lint-checks.sh

format:
	go fmt ./...

clean:
	rm -rf ./build ./tmp/*.tmp

# interactively generate WireGuard tunnel .conf file(s) into configs/tunnels/.
# the zip-ingest flow prompts for an optional name prefix; pass -force to
# overwrite existing files: make generate-vpn-config ARGS="-force"
generate-vpn-config:
	CGO_ENABLED=0 go run ./cmd/generatevpnconfig $(ARGS)

# PASS/FAIL each API route against a daemon already running locally (`make run`):
# the 401 no-token gate and the two roles (user gets 403 on admin/health).
examination:
	@a=$$(cat configs/auth/admin_token 2>/dev/null); u=$$(cat configs/auth/user_token 2>/dev/null); b=http://127.0.0.1:8888; \
	code() { curl -s -m5 -o /dev/null -w '%{http_code}' "$$@"; }; \
	pf() { [ "$$1" = "$$2" ] && echo "PASS    $$3" || echo "FAILED  $$3 (got $$1 want $$2)"; }; \
	pf "$$(code $$b/v1/admin/health)" 401 "no-token  health"; \
	pf "$$(code -H "X-Vpntunnel-Token: $$a" $$b/v1/admin/health)" 200 "admin     health"; \
	pf "$$(code -H "X-Vpntunnel-Token: $$u" $$b/v1/admin/health)" 403 "user      health"; \
	pf "$$(code -H "X-Vpntunnel-Token: $$a" $$b/v1/tunnels)" 200 "admin     tunnels"; \
	pf "$$(code -H "X-Vpntunnel-Token: $$u" $$b/v1/tunnels)" 200 "user      tunnels"