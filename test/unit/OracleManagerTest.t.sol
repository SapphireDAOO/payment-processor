// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { OracleManager } from "../../src/OracleManager.sol";
import { IOracleManager } from "../../src/interface/IOracleManager.sol";
import { MockV3Aggregator } from "../mock/MockV3Aggregator.sol";
import { MockUsdc } from "../mock/mERC20.sol";
import { BaseSetUp } from "../utils/BaseSetUp.sol";

contract OracleManagerTest is BaseSetUp {
    OracleManager oracle;
    MockV3Aggregator priceFeed;
    MockV3Aggregator seqFeed;

    address constant TOKEN = address(0xdead);
    address constant TOKEN_TWO = address(0xdead2);
    uint96 constant HEARTBEAT = 24 hours;
    int256 constant INITIAL_PRICE = 2000e8; // $2,000 in 8-decimal Chainlink format
    int256 constant INITIAL_PRICE_TWO = 1e8;

    MockV3Aggregator priceFeedTwo;

    function setUp() public {
        initialize();

        // Create feeds before warp so startedAt = 0 (passes grace period check after warp)
        seqFeed = new MockV3Aggregator(8, 0); // answer=0 means sequencer is up
        priceFeed = new MockV3Aggregator(8, INITIAL_PRICE);

        // Warp past the 1-hour sequencer grace period
        vm.warp(2 hours);

        oracle = new OracleManager(
            address(ppStorage), address(seqFeed), new address[](0), new IOracleManager.PriceFeedConfig[](0)
        );

        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        priceFeedTwo = new MockV3Aggregator(8, INITIAL_PRICE_TWO);
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN_TWO,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeedTwo), heartbeat: HEARTBEAT, allowed: true })
        );
    }

    // ── Constructor ──────────────────────────────────────────────────────────────

    function test_constructor() public view {
        assertEq(address(oracle.PP_STORAGE()), address(ppStorage));
        assertEq(oracle.SEQUENCER_UPTIME_FEED(), address(seqFeed));
    }

    function test_constructorInitializesFeedsWithoutStorageOwnership() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(0);
        IOracleManager.PriceFeedConfig[] memory configs = new IOracleManager.PriceFeedConfig[](1);
        configs[0] =
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true });

        OracleManager initialized = new OracleManager(address(ppStorage), address(0), tokens, configs);

        assertTrue(initialized.isSupportedToken(address(0)));
        assertEq(initialized.getUsdPerToken(address(0)), uint256(INITIAL_PRICE));
        vm.expectRevert(IOracleManager.NotAuthorized.selector);
        initialized.setPriceFeed(address(0), configs[0]);
    }

    function test_constructorRejectsMismatchedInitialFeeds() public {
        address[] memory tokens = new address[](1);
        vm.expectRevert(IOracleManager.InitialFeedLengthMismatch.selector);
        new OracleManager(address(ppStorage), address(0), tokens, new IOracleManager.PriceFeedConfig[](0));
    }

    // ── setPriceFeed ─────────────────────────────────────────────────────────────

    function test_setPriceFeed_owner() public {
        vm.expectRevert(IOracleManager.NotAuthorized.selector);
        oracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        MockV3Aggregator newFeed = new MockV3Aggregator(8, 3000e8);
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN, IOracleManager.PriceFeedConfig({ aggregator: address(newFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        assertEq(oracle.getUsdPerToken(TOKEN), 3000e8);
    }

    function test_setPriceFeed_ppStorageAddressIsAuthorized() public {
        MockV3Aggregator newFeed = new MockV3Aggregator(8, 5000e8);
        vm.prank(address(ppStorage));
        oracle.setPriceFeed(
            TOKEN, IOracleManager.PriceFeedConfig({ aggregator: address(newFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        assertEq(oracle.getUsdPerToken(TOKEN), 5000e8);
    }

    function test_setPriceFeed_removeToken() public {
        // Clearing `allowed` disables the token; the aggregator can stay in place for a later re-enable.
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: false })
        );

        assertFalse(oracle.isSupportedToken(TOKEN));

        vm.expectRevert(IOracleManager.UnsupportedToken.selector);
        oracle.getUsdPerToken(TOKEN);

        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        assertTrue(oracle.isSupportedToken(TOKEN));
        assertEq(oracle.getUsdPerToken(TOKEN), uint256(INITIAL_PRICE));
    }

    // ── getValueInCurrency ────────────────────────────────────────────────────────

    function test_getValueInCurrency_convertsViaUsd() public {
        // TOKEN is $2,000. 3 tokens = $6,000. At 1.25 USD per unit of the target, that is 4,800.
        MockV3Aggregator target = new MockV3Aggregator(8, 1.25e8);

        (uint256 value,) = oracle.getValueInCurrency(TOKEN, 3e18, address(target));
        assertEq(value, 4800e8);
    }

    function test_getValueInCurrency_returnsWhenTheTokenPriceGoesStale() public {
        MockV3Aggregator target = new MockV3Aggregator(8, 1e8);

        (,,, uint256 updatedAt,) = priceFeed.latestRoundData();
        (, uint256 validUntil) = oracle.getValueInCurrency(TOKEN, 1e18, address(target));
        assertEq(validUntil, updatedAt + HEARTBEAT);

        vm.warp(validUntil);
        oracle.getValueInCurrency(TOKEN, 1e18, address(target));

        vm.warp(validUntil + 1);
        vm.expectRevert(IOracleManager.StalePriceFeed.selector);
        oracle.getValueInCurrency(TOKEN, 1e18, address(target));
    }

    function test_getValueInCurrency_neverExpiresWithoutAHeartbeat() public {
        MockV3Aggregator target = new MockV3Aggregator(8, 1e8);
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN, IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: 0, allowed: true })
        );

        (, uint256 validUntil) = oracle.getValueInCurrency(TOKEN, 1e18, address(target));
        assertEq(validUntil, type(uint256).max);
    }

    function test_getValueInCurrency_usesTheTokensOwnDecimals() public {
        // A 6-decimal token priced at $1: 250 units is $250, and 1 USD per target unit keeps it there.
        MockUsdc sixDecimals = new MockUsdc("Mock Usdc", "mUsdc");
        vm.prank(admin);
        oracle.setPriceFeed(
            address(sixDecimals),
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeedTwo), heartbeat: HEARTBEAT, allowed: true })
        );

        MockV3Aggregator target = new MockV3Aggregator(8, 1e8);

        (uint256 value,) = oracle.getValueInCurrency(address(sixDecimals), 250e6, address(target));
        assertEq(value, 250e8);
    }

    function test_getValueInCurrency_rejectsAnUnsupportedSourceToken() public {
        MockV3Aggregator target = new MockV3Aggregator(8, 1e8);

        vm.expectRevert(IOracleManager.UnsupportedToken.selector);
        oracle.getValueInCurrency(address(0xdeadbeef), 1e18, address(target));
    }

    function test_getValueInCurrency_rejectsTheZeroAggregator() public {
        vm.expectRevert(IOracleManager.InvalidAggregator.selector);
        oracle.getValueInCurrency(TOKEN, 1e18, address(0));
    }

    function test_getValueInCurrency_rejectsANonPositiveTargetPrice() public {
        MockV3Aggregator target = new MockV3Aggregator(8, 0);

        vm.expectRevert(IOracleManager.InvalidPrice.selector);
        oracle.getValueInCurrency(TOKEN, 1e18, address(target));
    }

    function test_getValueInCurrency_appliesTheSequencerCheck() public {
        MockV3Aggregator target = new MockV3Aggregator(8, 1e8);
        seqFeed.updateAnswer(1);

        vm.expectRevert(IOracleManager.SequencerDown.selector);
        oracle.getValueInCurrency(TOKEN, 1e18, address(target));
    }

    // ── sequencer uptime feed ─────────────────────────────────────────────────────

    function test_sequencerUptimeFeedIsFixedAtConstruction() public view {
        assertEq(oracle.SEQUENCER_UPTIME_FEED(), address(seqFeed));
    }

    function test_zeroSequencerFeedDisablesTheCheck() public {
        OracleManager noSeqOracle = new OracleManager(
            address(ppStorage), address(0), new address[](0), new IOracleManager.PriceFeedConfig[](0)
        );
        vm.prank(admin);
        noSeqOracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        assertEq(noSeqOracle.SEQUENCER_UPTIME_FEED(), address(0));
        assertEq(noSeqOracle.getUsdPerToken(TOKEN), uint256(INITIAL_PRICE));
    }

    // ── getUsdPerToken — sequencer validation ─────────────────────────────────────

    function test_getUsdPerToken_sequencerDown() public {
        seqFeed.updateAnswer(1); // answer=1 means sequencer is down

        vm.expectRevert(IOracleManager.SequencerDown.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    function test_getUsdPerToken_sequencerInGracePeriod() public {
        // startedAt == block.timestamp → still within 1-hour grace period
        vm.mockCall(
            address(seqFeed),
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(0), block.timestamp, block.timestamp, uint80(1))
        );

        vm.expectRevert(IOracleManager.SequencerDown.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    function test_getUsdPerToken_sequencerFeedReverts() public {
        vm.mockCallRevert(address(seqFeed), abi.encodeWithSignature("latestRoundData()"), "");

        vm.expectRevert(IOracleManager.SequencerDown.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    // ── getUsdPerToken — price feed validation ────────────────────────────────────

    function test_getUsdPerToken_unsupportedToken() public {
        vm.expectRevert(IOracleManager.UnsupportedToken.selector);
        oracle.getUsdPerToken(address(0xdeadbeef));
    }

    function test_getUsdPerToken_staleRound() public {
        // answeredInRound(4) < roundId(5) → stale
        vm.mockCall(
            address(priceFeed),
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(5), INITIAL_PRICE, block.timestamp, block.timestamp, uint80(4))
        );

        vm.expectRevert(IOracleManager.StalePrice.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    function test_getUsdPerToken_invalidPrice_zero() public {
        priceFeed.updateAnswer(0);

        vm.expectRevert(IOracleManager.InvalidPrice.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    function test_getUsdPerToken_invalidPrice_negative() public {
        priceFeed.updateAnswer(-1);

        vm.expectRevert(IOracleManager.InvalidPrice.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    function test_getUsdPerToken_stalePriceFeed() public {
        // MockV3Aggregator hardcodes updatedAt = 500 days; heartbeat = 24 hours
        // Need block.timestamp > 500 days + 24 hours = 501 days
        vm.warp(501 days + 1);

        vm.expectRevert(IOracleManager.StalePriceFeed.selector);
        oracle.getUsdPerToken(TOKEN);
    }

    // ── getUsdPerToken — happy path ───────────────────────────────────────────────

    function test_getUsdPerToken_returnsCorrectPrice() public view {
        assertEq(oracle.getUsdPerToken(TOKEN), uint256(INITIAL_PRICE));
    }

    function test_getUsdPerToken_noSequencerFeedConfigured() public {
        OracleManager noSeqOracle = new OracleManager(
            address(ppStorage), address(0), new address[](0), new IOracleManager.PriceFeedConfig[](0)
        );
        vm.prank(admin);
        noSeqOracle.setPriceFeed(
            TOKEN,
            IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: HEARTBEAT, allowed: true })
        );

        assertEq(noSeqOracle.getUsdPerToken(TOKEN), uint256(INITIAL_PRICE));
    }

    // ── getUsdPerTokenBatch ────────────────────────────────────────────────────────

    function test_getUsdPerTokenBatch_returnsCorrectPrices() public view {
        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = TOKEN_TWO;

        (uint256[] memory prices,) = oracle.getUsdPerTokenBatch(tokens);

        assertEq(prices.length, 2);
        assertEq(prices[0], uint256(INITIAL_PRICE));
        assertEq(prices[1], uint256(INITIAL_PRICE_TWO));
    }

    function test_getUsdPerTokenBatch_returnsWhenEachPriceGoesStale() public {
        uint96 shortHeartbeat = 1 hours;
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN_TWO,
            IOracleManager.PriceFeedConfig({
                aggregator: address(priceFeedTwo), heartbeat: shortHeartbeat, allowed: true
            })
        );

        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = TOKEN_TWO;

        (,,, uint256 updatedAt,) = priceFeed.latestRoundData();
        (,,, uint256 updatedAtTwo,) = priceFeedTwo.latestRoundData();
        (, uint256[] memory validUntil) = oracle.getUsdPerTokenBatch(tokens);

        assertEq(validUntil.length, 2);
        assertEq(validUntil[0], updatedAt + HEARTBEAT);
        assertEq(validUntil[1], updatedAtTwo + shortHeartbeat);

        vm.warp(validUntil[1] + 1);
        vm.expectRevert(IOracleManager.StalePriceFeed.selector);
        oracle.getUsdPerTokenBatch(tokens);
    }

    function test_getUsdPerTokenBatch_neverExpiresWithoutAHeartbeat() public {
        vm.prank(admin);
        oracle.setPriceFeed(
            TOKEN, IOracleManager.PriceFeedConfig({ aggregator: address(priceFeed), heartbeat: 0, allowed: true })
        );

        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = TOKEN_TWO;

        (,,, uint256 updatedAtTwo,) = priceFeedTwo.latestRoundData();
        (, uint256[] memory validUntil) = oracle.getUsdPerTokenBatch(tokens);

        assertEq(validUntil[0], type(uint256).max);
        assertEq(validUntil[1], updatedAtTwo + HEARTBEAT);
    }

    function test_getUsdPerTokenBatch_empty() public view {
        (uint256[] memory prices, uint256[] memory validUntil) = oracle.getUsdPerTokenBatch(new address[](0));
        assertEq(prices.length, 0);
        assertEq(validUntil.length, 0);
    }

    function test_getUsdPerTokenBatch_revertsOnUnsupportedToken() public {
        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = address(0xdeadbeef);

        vm.expectRevert(IOracleManager.UnsupportedToken.selector);
        oracle.getUsdPerTokenBatch(tokens);
    }

    function test_getUsdPerTokenBatch_revertsWhenSequencerDown() public {
        seqFeed.updateAnswer(1); // answer=1 means sequencer is down

        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = TOKEN_TWO;

        vm.expectRevert(IOracleManager.SequencerDown.selector);
        oracle.getUsdPerTokenBatch(tokens);
    }

    function test_getUsdPerTokenBatch_revertsOnStalePriceFeed() public {
        // MockV3Aggregator hardcodes updatedAt = 500 days; heartbeat = 24 hours
        vm.warp(501 days + 1);

        address[] memory tokens = new address[](2);
        tokens[0] = TOKEN;
        tokens[1] = TOKEN_TWO;

        vm.expectRevert(IOracleManager.StalePriceFeed.selector);
        oracle.getUsdPerTokenBatch(tokens);
    }
}
