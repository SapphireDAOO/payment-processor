// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Local Anvil deployment data; tokens, WETH and feeds are mocks deployed by the script.
library LocalConfig {
    uint256 internal constant CHAIN_ID = 31337;

    // Mock feed answers (8 decimals).
    uint8 internal constant MOCK_FEED_DECIMALS = 8;
    int256 internal constant MOCK_USDC_PRICE = 1e8;
    int256 internal constant MOCK_WBTC_PRICE = 90_000e8;
    int256 internal constant MOCK_NATIVE_TOKEN_PRICE = 1960e8;
}
