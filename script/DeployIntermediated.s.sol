// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { console } from "forge-std/Script.sol";
import { DeployConfig, Addr, Core } from "./DeployConfig.s.sol";
import { IntermediatedPaymentProcessor } from "../src/IntermediatedPaymentProcessor.sol";
import { OracleManager } from "../src/OracleManager.sol";
import { IOracleManager } from "../src/interface/IOracleManager.sol";
import { MainnetConfig } from "./config/MainnetConfig.sol";

/**
 * @title DeployIntermediated
 * @notice Deploys the core (unless reused from env), the OracleManager (unless ORACLE_MANAGER is set) and the
 *         IntermediatedPaymentProcessor. New OracleManagers receive their price feeds at construction.
 */
contract DeployIntermediated is DeployConfig {
    function run() external {
        bytes32 salt = _deploySalt();
        _logHeader("Intermediated Processor Deployment", salt);

        vm.startBroadcast();
        Addr memory addr = _network(salt);
        Core memory core = _deployCore(salt, addr.weth);
        _deployIntermediated(salt, address(core.ppStorage), addr);
        _handover(core);
        vm.stopBroadcast();
    }

    function _deployIntermediated(bytes32 _salt, address _ppStorage, Addr memory _addr)
        internal
        returns (IntermediatedPaymentProcessor processor)
    {
        address existingOracle = _envAddress("ORACLE_MANAGER");

        console.log("--- Intermediated processor ---");

        (address[] memory tokens, IOracleManager.PriceFeedConfig[] memory configs) = _initialPriceFeeds(_addr);

        OracleManager oracle = existingOracle != address(0)
            ? OracleManager(existingOracle)
            : OracleManager(
                _create2(
                    "OracleManager",
                    _salt,
                    abi.encodePacked(
                        type(OracleManager).creationCode,
                        abi.encode(_ppStorage, _addr.sequencerUptimeFeed, tokens, configs)
                    )
                )
            );
        if (existingOracle != address(0)) {
            console.log("OracleManager (reused):", existingOracle);
            for (uint256 i; i < tokens.length; ++i) {
                require(oracle.isSupportedToken(tokens[i]), "Existing OracleManager is missing a payment token feed");
            }
        }

        processor = IntermediatedPaymentProcessor(
            payable(_create2(
                    "IntermediatedPaymentProcessor",
                    _salt,
                    abi.encodePacked(
                        type(IntermediatedPaymentProcessor).creationCode, abi.encode(_ppStorage, address(oracle))
                    )
                ))
        );

        if (existingOracle != address(0)) {
            console.log("Price feeds left as configured on the existing OracleManager");
        } else {
            console.log("Price feeds set at OracleManager deployment");
        }
        console.log("");
    }

    /// @dev Mainnet enables native ETH only; other networks also enable USDC and WBTC.
    function _initialPriceFeeds(Addr memory _addr)
        private
        view
        returns (address[] memory tokens, IOracleManager.PriceFeedConfig[] memory configs)
    {
        bool nativeOnly = block.chainid == MainnetConfig.CHAIN_ID && !MainnetConfig.ERC20_PAYMENTS_ENABLED;
        uint256 length = nativeOnly ? 1 : 3;
        tokens = new address[](length);
        configs = new IOracleManager.PriceFeedConfig[](length);
        uint96 heartbeat = _feedHeartbeat();

        tokens[0] = address(0);
        configs[0] = IOracleManager.PriceFeedConfig({
            aggregator: _addr.nativeTokenPriceFeed, heartbeat: heartbeat, allowed: true
        });
        if (nativeOnly) return (tokens, configs);

        tokens[1] = _addr.usdc;
        configs[1] =
            IOracleManager.PriceFeedConfig({ aggregator: _addr.usdcPriceFeed, heartbeat: heartbeat, allowed: true });
        tokens[2] = _addr.wbtc;
        configs[2] =
            IOracleManager.PriceFeedConfig({ aggregator: _addr.wbtcPriceFeed, heartbeat: heartbeat, allowed: true });
    }
}
