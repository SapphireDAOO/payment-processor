SENDER=0x0f447989b14a3f0bbf08808020ec1a6de0b8cbc4
MAINNET_SENDER=0x9bAA3f3a2B19AC70FA121423c876129Ab9d845Dd

include .env
export

.PHONY: help build test format clean deploy-local deploy-test deploy-mainnet

help:
	@echo "Usage: make <target>"
	@echo ""
	@echo "Targets:"
	@echo "  build           Compile contracts"
	@echo "  test            Run tests"
	@echo "  format          Format Solidity source files"
	@echo "  clean           Remove build artifacts"
	@echo "  deploy-local    Deploy to local Anvil node"
	@echo "  deploy-test     Deploy to testnet sepolia and verify"
	@echo "  deploy-mainnet  Deploy to mainnet and verify"
	@echo ""
	@echo "Deploy targets take TARGET=simple|intermediated, e.g. make deploy-test TARGET=simple"

build:
	@forge build

test:
	@forge test -vvv

format:
	@forge fmt

clean:
	@forge clean

deploy-local:
	@script/deploy.sh local $(TARGET)

deploy-test:
	@script/deploy.sh testnet $(TARGET)

deploy-mainnet:
	@script/deploy.sh mainnet $(TARGET)
