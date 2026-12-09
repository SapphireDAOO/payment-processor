// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Base mainnet deployment data.
library MainnetConfig {
    uint256 internal constant CHAIN_ID = 1;

    address internal constant INTERMEDIATED_OPERATOR = 0x681c8C99186356d05c422D8Fb42514c042420906;
    address internal constant FEE_SIGNER = 0xBF6747e7839662A30e5Ee59f9C301DD40311B163;
    address internal constant NOTES_OPERATOR = 0x49cF3FB1456BC116d6ad2b85F12763A2e18711fa;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    uint32 internal constant ESCROW_HOLD_PERIOD = 5 minutes;
    uint96 internal constant FEED_HEARTBEAT = 1 hours;
    uint256 internal constant MINIMUM_INVOICE_VALUE = 0.0005 ether;

    /// @dev ETH-only for now: intermediated invoices can only accept tokens with a registered feed.
    bool internal constant ERC20_PAYMENTS_ENABLED = false;

    // Chainlink feeds
    address internal constant NATIVE_TOKEN_USD_PRICE_FEED = 0x5147eA642CAEF7BD9c1265AadcA78f997AbB9649;
}
