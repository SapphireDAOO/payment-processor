// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { Script, console } from "forge-std/Script.sol";
import { IPaymentProcessorStorage } from "../src/interface/IPaymentProcessorStorage.sol";
import { PaymentProcessorStorage } from "../src/PaymentProcessorStorage.sol";
import { MultiSig } from "../src/MultiSig.sol";
import { Sweeper } from "../src/Sweeper.sol";
import { MockUsdc, MockWbtc } from "../test/mock/mERC20.sol";
import { MockV3Aggregator } from "../test/mock/MockV3Aggregator.sol";
import { MockWeth } from "../test/mock/MockWeth.sol";
import { MainnetConfig } from "./config/MainnetConfig.sol";
import { TestnetConfig } from "./config/TestnetConfig.sol";
import { LocalConfig } from "./config/LocalConfig.sol";

/// @notice Tokens and Chainlink feeds for the current network.
struct Addr {
    address usdcPriceFeed;
    address wbtcPriceFeed;
    address nativeTokenPriceFeed;
    address sequencerUptimeFeed;
    address usdc;
    address wbtc;
    address weth;
}

/// @notice The contracts both processors share.
struct Core {
    MultiSig multiSig;
    PaymentProcessorStorage ppStorage;
    Sweeper sweeper;
}

/**
 * @title DeployConfig
 * @notice Constants, network setup, the shared core deployment and CREATE2 helpers used by both deploy scripts.
 * @dev Every contract goes through the deterministic CREATE2 factory and is reused when already deployed, so a
 *      run that failed partway resumes on the same addresses.
 */
abstract contract DeployConfig is Script {
    uint96 constant FEE_RATE = 500;

    /// @dev Canonical wrapped-native predeploy on Base mainnet and Base Sepolia.
    address constant WETH = 0x4200000000000000000000000000000000000006;

    uint256 constant INITIAL_THRESHOLD = 2;

    /// @dev Key whose signature authorizes the per-invoice fee receiver. Override with FEE_SIGNER.
    address constant DEFAULT_FEE_SIGNER = 0x06124927895eF15c6f436988E47C73a80c220c3b;

    address constant SIGNER_ONE = 0x60D7dD3b4248D53Abba8DA999B22023656A2E4B3;
    address constant SIGNER_TWO = 0x62775504Fc519717fF45F2A20Eb861EB8ae8C6c3;
    address[] signers = [SIGNER_ONE, SIGNER_TWO];

    /// @dev Bump the version (or set CREATE2_SALT) to redeploy at fresh addresses.
    bytes32 constant DEFAULT_SALT = keccak256("sapphiredao.payment-processor.deploy");

    function _deploySalt() internal view returns (bytes32 salt) {
        salt = vm.envOr("CREATE2_SALT", DEFAULT_SALT);
    }

    function _logHeader(string memory _title, bytes32 _salt) internal view {
        console.log(string.concat("=== SapphireDAO ", _title, " ==="));
        console.log("Network:  ", _networkName());
        console.log("Chain ID: ", block.chainid);
        console.log("Deployer: ", msg.sender);
        console.log("CREATE2 salt:");
        console.logBytes32(_salt);
        console.log("");
    }

    /**
     * @notice Deploys `_initCode` through the CREATE2 factory, or returns the contract already there.
     * @param _name Label for the log line.
     * @return deployed The contract's address.
     */
    function _create2(string memory _name, bytes32 _salt, bytes memory _initCode) internal returns (address deployed) {
        deployed = vm.computeCreate2Address(_salt, keccak256(_initCode));
        if (deployed.code.length != 0) {
            console.log(string.concat(_name, " (existing):"), deployed);
            return deployed;
        }

        (bool ok,) = CREATE2_FACTORY.call(abi.encodePacked(_salt, _initCode));
        require(ok && deployed.code.length != 0, string.concat(_name, " deployment failed"));
        console.log(string.concat(_name, " deployed:"), deployed);
    }

    /// @notice Storage configuration; the deployer owns it until ownership moves to the MultiSig.
    function _storageConfig(address _weth) internal view returns (IPaymentProcessorStorage.Configuration memory) {
        return IPaymentProcessorStorage.Configuration({
            owner: msg.sender, feeReceiver: msg.sender, intermediatedPlatformsOperator: msg.sender, weth: _weth
        });
    }

    /// @notice The address in env `_key`, or `_initCode` deployed through {_create2} when unset.
    function _reuseOrDeploy(string memory _key, string memory _name, bytes32 _salt, bytes memory _initCode)
        internal
        returns (address deployed)
    {
        deployed = _envAddress(_key);
        if (deployed == address(0)) return _create2(_name, _salt, _initCode);
        console.log(string.concat(_name, " (", _key, "):"), deployed);
    }

    /// @notice Env `_key` as an address, address(0) when unset; a set address must hold code.
    function _envAddress(string memory _key) internal view returns (address addr) {
        addr = vm.envOr(_key, address(0));
        require(addr == address(0) || addr.code.length != 0, string.concat(_key, " has no code"));
    }

    /// @notice Reuses MULTISIG, PP_STORAGE and SWEEPER from env, deploys the rest, and sets the fee signer.
    function _deployCore(bytes32 _salt, address _weth) internal returns (Core memory core) {
        console.log("--- Core ---");

        core.multiSig = MultiSig(_reuseOrDeploy("MULTISIG", "MultiSig", _salt, _multiSigInitCode()));
        core.ppStorage = PaymentProcessorStorage(
            _reuseOrDeploy("PP_STORAGE", "PaymentProcessorStorage", _salt, _storageInitCode(_weth))
        );
        core.sweeper = Sweeper(_reuseOrDeploy("SWEEPER", "Sweeper", _salt, _sweeperInitCode(address(core.ppStorage))));

        // Without a fee signer every acceptPayment and payInvoice reverts with InvalidFeeAuthorization.
        address feeSigner = vm.envOr("FEE_SIGNER", DEFAULT_FEE_SIGNER);
        if (core.ppStorage.owner() != msg.sender) {
            console.log("Fee signer left as set by the owner:", core.ppStorage.getFeeSigner());
        } else if (core.ppStorage.getFeeSigner() != feeSigner) {
            core.ppStorage.setFeeSigner(feeSigner);
            console.log("Fee signer set:", feeSigner);
        }
        console.log("");
    }

    function _multiSigInitCode() private view returns (bytes memory) {
        return abi.encodePacked(type(MultiSig).creationCode, abi.encode(signers, INITIAL_THRESHOLD));
    }

    function _storageInitCode(address _weth) private view returns (bytes memory) {
        return abi.encodePacked(type(PaymentProcessorStorage).creationCode, abi.encode(_storageConfig(_weth)));
    }

    function _sweeperInitCode(address _ppStorage) private pure returns (bytes memory) {
        return abi.encodePacked(type(Sweeper).creationCode, abi.encode(_ppStorage));
    }

    /// @notice Hands storage ownership to the MultiSig when HANDOVER=true; set it on the last script you run.
    function _handover(Core memory _core) internal {
        if (!vm.envOr("HANDOVER", false)) {
            console.log("Storage owner (set HANDOVER=true to transfer):", _core.ppStorage.owner());
            return;
        }

        if (_core.ppStorage.owner() == msg.sender) _core.ppStorage.transferOwnership(address(_core.multiSig));
        console.log("Storage owner:", _core.ppStorage.owner());
    }

    /// @notice Mainnet's hold period on Base mainnet, the testnet's everywhere else.
    function _escrowHoldPeriod() internal view returns (uint32 holdPeriod) {
        holdPeriod = block.chainid == MainnetConfig.CHAIN_ID
            ? MainnetConfig.ESCROW_HOLD_PERIOD
            : TestnetConfig.ESCROW_HOLD_PERIOD;
    }

    /// @notice Mainnet's minimum invoice value on Base mainnet, the testnet's everywhere else.
    function _minimumInvoiceValue() internal view returns (uint256 minimum) {
        minimum = block.chainid == MainnetConfig.CHAIN_ID
            ? MainnetConfig.MINIMUM_INVOICE_VALUE
            : TestnetConfig.MINIMUM_INVOICE_VALUE;
    }

    /// @notice Mainnet's feed heartbeat on Base mainnet, the testnet's everywhere else.
    function _feedHeartbeat() internal view returns (uint96 heartbeat) {
        heartbeat =
            block.chainid == MainnetConfig.CHAIN_ID ? MainnetConfig.FEED_HEARTBEAT : TestnetConfig.FEED_HEARTBEAT;
    }

    function _networkName() internal view returns (string memory) {
        if (block.chainid == MainnetConfig.CHAIN_ID) return "Base Mainnet";
        if (block.chainid == LocalConfig.CHAIN_ID) return "Localhost (Anvil)";
        return "Base Sepolia";
    }

    /// @notice Tokens and feeds for the current network, deploying mocks where the network has none.
    function _network(bytes32 _salt) internal returns (Addr memory) {
        if (block.chainid == MainnetConfig.CHAIN_ID) {
            return Addr({
                usdcPriceFeed: MainnetConfig.USDC_USD_PRICE_FEED,
                wbtcPriceFeed: MainnetConfig.WBTC_USD_PRICE_FEED,
                nativeTokenPriceFeed: MainnetConfig.NATIVE_TOKEN_USD_PRICE_FEED,
                sequencerUptimeFeed: MainnetConfig.SEQUENCER_UPTIME_FEED,
                usdc: MainnetConfig.USDC,
                wbtc: MainnetConfig.WBTC,
                weth: WETH
            });
        }

        if (block.chainid == TestnetConfig.CHAIN_ID) {
            return Addr({
                usdcPriceFeed: TestnetConfig.USDC_USD_PRICE_FEED,
                wbtcPriceFeed: TestnetConfig.WBTC_USD_PRICE_FEED,
                nativeTokenPriceFeed: TestnetConfig.NATIVE_TOKEN_USD_PRICE_FEED,
                sequencerUptimeFeed: address(0),
                usdc: TestnetConfig.MOCK_USDC,
                wbtc: TestnetConfig.MOCK_WBTC,
                weth: WETH
            });
        }

        address usdc = _mockToken("MockUsdc", _salt, type(MockUsdc).creationCode, "Mock Usdc", "mUsdc");
        address wbtc = _mockToken("MockWbtc", _salt, type(MockWbtc).creationCode, "Mock WBtc", "mWBtc");

        if (block.chainid == LocalConfig.CHAIN_ID) {
            return Addr({
                usdcPriceFeed: _mockFeed("Mock USDC feed", _salt, LocalConfig.MOCK_USDC_PRICE),
                wbtcPriceFeed: _mockFeed("Mock WBTC feed", _salt, LocalConfig.MOCK_WBTC_PRICE),
                nativeTokenPriceFeed: _mockFeed("Mock ETH feed", _salt, LocalConfig.MOCK_NATIVE_TOKEN_PRICE),
                sequencerUptimeFeed: address(0),
                usdc: usdc,
                wbtc: wbtc,
                weth: _create2("MockWeth", _salt, type(MockWeth).creationCode)
            });
        }

        return Addr({
            usdcPriceFeed: TestnetConfig.USDC_USD_PRICE_FEED,
            wbtcPriceFeed: TestnetConfig.WBTC_USD_PRICE_FEED,
            nativeTokenPriceFeed: TestnetConfig.NATIVE_TOKEN_USD_PRICE_FEED,
            sequencerUptimeFeed: address(0),
            usdc: usdc,
            wbtc: wbtc,
            weth: WETH
        });
    }

    /// @dev The constructor mints to the CREATE2 factory, so a fresh token also mints to the deployer.
    function _mockToken(
        string memory _label,
        bytes32 _salt,
        bytes memory _creationCode,
        string memory _name,
        string memory _symbol
    ) private returns (address token) {
        bytes memory initCode = abi.encodePacked(_creationCode, abi.encode(_name, _symbol));
        bool isNew = vm.computeCreate2Address(_salt, keccak256(initCode)).code.length == 0;

        token = _create2(_label, _salt, initCode);
        if (isNew) MockUsdc(token).mint(msg.sender, MockUsdc(token).INITIAL_SUPPLY());
    }

    function _mockFeed(string memory _label, bytes32 _salt, int256 _answer) private returns (address feed) {
        feed = _create2(
            _label,
            _salt,
            abi.encodePacked(type(MockV3Aggregator).creationCode, abi.encode(LocalConfig.MOCK_FEED_DECIMALS, _answer))
        );
    }
}
