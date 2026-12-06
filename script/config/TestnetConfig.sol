// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Base Sepolia deployment data.
library TestnetConfig {
    uint256 internal constant CHAIN_ID = 84532;

    uint32 internal constant ESCROW_HOLD_PERIOD = 5 minutes;
    uint256 internal constant MINIMUM_INVOICE_VALUE = 0.005 ether;
    /// @dev 0 disables the staleness check off mainnet.
    uint96 internal constant FEED_HEARTBEAT = 0;

    /// @dev Mock tokens already live on Base Sepolia, reused so the testnet never accumulates another pair.
    address internal constant MOCK_USDC = 0x9652aF270a39E8F63Fa801F6293DEb944FdEB5B9;
    address internal constant MOCK_WBTC = 0xc3a9d881A859EC02433eb0b6FaDC79F5678627b9;

    // Chainlink feeds
    address internal constant USDC_USD_PRICE_FEED = 0xd30e2101a97dcbAeBCBC04F14C3f624E67A35165;
    address internal constant WBTC_USD_PRICE_FEED = 0x0FB99723Aee6f420beAD13e6bBB79b7E6F034298;
    address internal constant NATIVE_TOKEN_USD_PRICE_FEED = 0x4aDC67696bA383F43DD60A9e78F2C97Fbbfc7cb1;
}
