# Meridian: common development tasks. Run `make` or `make help` for the list.
#
# Local demo (separate terminals):
#   make anvil        # 1. local devnet
#   make demo         # 2. deploy, seed and print a status snapshot
#   make ui           # 3. dashboard on http://localhost:5173
#   make keeper       # 4. liquidation bot
#   make allocator    # 5. vault allocator bot
#   make crash PCT=8  # drop ETH and BTC prices and watch the keeper react

RPC ?= http://127.0.0.1:8545
PCT ?= 8
export PATH := $(HOME)/.foundry/bin:$(PATH)

.DEFAULT_GOAL := help
.PHONY: help install build test test-ci cov gas fmt fmt-check lint abis anvil deploy seed demo status \
	keeper allocator crash ui e2e clean

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2}'

# --------------------------------------------------------------------------- #
#                                  Contracts                                  #
# --------------------------------------------------------------------------- #

install: keeper/node_modules dashboard/node_modules ## Fetch Solidity libraries and npm packages
	git submodule update --init

build: ## Compile contracts
	forge build

test: ## Run unit, fuzz and invariant tests
	forge test -vv

test-ci: ## Run tests with the heavier CI fuzz and invariant settings
	FOUNDRY_PROFILE=ci forge test -vv

cov: ## Print a coverage summary
	forge coverage --ir-minimum --report summary --no-match-coverage "(script|test|mocks)"

gas: ## Print a gas report for the core contracts
	forge test --gas-report --no-match-path "test/invariant/*"

fmt: ## Format Solidity sources
	forge fmt

fmt-check: ## Fail if Solidity sources are not formatted
	forge fmt --check

lint: ## Lint production contracts
	forge lint

abis: build ## Regenerate typed ABIs for the keeper and dashboard
	node keeper/scripts/gen-abis.mjs

# --------------------------------------------------------------------------- #
#                                 Local demo                                  #
# --------------------------------------------------------------------------- #

anvil: ## Start a local devnet with 2-second blocks
	anvil --block-time 2

deploy: abis ## Deploy the protocol, three markets and a vault to RPC (default: local anvil)
	forge script script/Deploy.s.sol --rpc-url $(RPC) --broadcast

seed: ## Advance past the cap timelock, accept caps and open demo positions
	cast rpc --rpc-url $(RPC) evm_increaseTime 86401 > /dev/null
	cast rpc --rpc-url $(RPC) evm_mine > /dev/null
	forge script script/Seed.s.sol --rpc-url $(RPC) --broadcast

demo: deploy seed status ## Deploy, seed and print a status snapshot

status: keeper/node_modules ## Print markets and vault state
	cd keeper && RPC_URL=$(RPC) npm run -s status

keeper: keeper/node_modules ## Run the liquidation bot
	cd keeper && RPC_URL=$(RPC) npm run -s liquidator

allocator: keeper/node_modules ## Run the vault allocator bot
	cd keeper && RPC_URL=$(RPC) npm run -s allocator

crash: keeper/node_modules ## Drop ETH and BTC oracle prices by PCT percent
	cd keeper && RPC_URL=$(RPC) npm run -s crash -- $(PCT)

ui: dashboard/node_modules ## Start the dashboard dev server
	cd dashboard && VITE_RPC_URL=$(RPC) npm run dev

e2e: keeper/node_modules ## Scripted end-to-end run on a fresh anvil (used by CI)
	./script/e2e.sh

clean: ## Remove build output
	forge clean
	rm -rf dashboard/dist

keeper/node_modules: keeper/package-lock.json
	cd keeper && npm ci --no-audit --no-fund
	@touch $@

dashboard/node_modules: dashboard/package-lock.json
	cd dashboard && npm ci --no-audit --no-fund
	@touch $@
