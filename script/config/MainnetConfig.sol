// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Base mainnet deployment data.
library MainnetConfig {
    uint256 internal constant CHAIN_ID = 1;

    uint32 internal constant ESCROW_HOLD_PERIOD = 5 minutes;
    uint96 internal constant FEED_HEARTBEAT = 24 hours;
    uint256 internal constant MINIMUM_INVOICE_VALUE = 0.0005 ether;

    /// @dev ETH-only for now: intermediated invoices can only accept tokens with a registered feed.
    bool internal constant ERC20_PAYMENTS_ENABLED = false;

    // Tokens
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant WBTC = 0x0555E30da8f98308EdB960aa94C0Db47230d2B9c;

    // Chainlink feeds
    address internal constant USDC_USD_PRICE_FEED = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address internal constant WBTC_USD_PRICE_FEED = 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F;
    address internal constant NATIVE_TOKEN_USD_PRICE_FEED = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address internal constant SEQUENCER_UPTIME_FEED = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
}
