// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { SimplePaymentProcessor } from "../../src/SimplePaymentProcessor.sol";
import { PaymentAutomation } from "../../src/PaymentAutomation.sol";
import { BaseSetUp } from "./BaseSetUp.sol";

abstract contract SimplePaymentProcessorSetUp is BaseSetUp {
    SimplePaymentProcessor simplePP;
    PaymentAutomation automation;

    /// @notice Initializes the base setup, which deploys and wires the simple payment processor.
    function setUp() public virtual {
        initialize();
    }

    /// @dev Deploys the processor against the predicted storage address so it can be authorized at
    ///      Notes construction. The automation adapter needs no authorization — it only calls
    ///      `processDueTasks` on the processor.
    function _deployAuthorized(address _predictedStorage, address _notesAddress) internal virtual override {
        super._deployAuthorized(_predictedStorage, _notesAddress);

        address predictedAutomation = vm.computeCreate2Address(
            TEST_SALT,
            keccak256(abi.encodePacked(type(PaymentAutomation).creationCode, abi.encode(_predictedStorage))),
            address(this)
        );

        simplePP = new SimplePaymentProcessor(
            _predictedStorage, _notesAddress, predictedAutomation, TEST_ESCROW_HOLD_PERIOD, TEST_MINIMUM_INVOICE_VALUE
        );
        pendingProcessorAddress = address(simplePP);
        automation = new PaymentAutomation{ salt: TEST_SALT }(_predictedStorage);
        require(address(automation) == predictedAutomation, "automation deployed away from prediction");
        _authorize(address(simplePP));
    }
}
