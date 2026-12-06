// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { IPaymentAutomation } from "./interface/IPaymentAutomation.sol";
import { IPaymentProcessorStorage } from "./interface/IPaymentProcessorStorage.sol";
import { ISimplePaymentProcessor } from "./interface/ISimplePaymentProcessor.sol";
import { IPendingProcessorProvider } from "./interface/IDeploymentProviders.sol";

/**
 * @title PaymentAutomation
 * @notice Keeper adapter that triggers automated release and refund of due invoices on the payment processor.
 * @dev Owns no queue, no invoice state and no funds — it only reads `hasDueTasks()` and calls
 *      `processDueTasks()` on {SimplePaymentProcessor}. Callable by anyone.
 */
contract PaymentAutomation is IPaymentAutomation {
    /// @notice The payment processor whose due-task queue this contract drives.
    ISimplePaymentProcessor public immutable PROCESSOR;

    /// @notice Reference to the external Payment Processor storage contract, read for the pause state.
    IPaymentProcessorStorage public immutable PP_STORAGE;

    /**
     * @notice Wires the adapter to the storage contract and the processor.
     * @dev The processor is read back from the deployer via {IPendingProcessorProvider} rather than
     *      passed in, which keeps this contract's address predictable.
     * @param _paymentProcessorStorageAddress The address of the shared payment processor storage contract.
     */
    constructor(address _paymentProcessorStorageAddress) {
        if (_paymentProcessorStorageAddress == address(0)) revert InvalidAddress();

        address processorAddress = IPendingProcessorProvider(msg.sender).pendingProcessor();
        if (processorAddress == address(0)) revert InvalidAddress();

        PROCESSOR = ISimplePaymentProcessor(processorAddress);
        PP_STORAGE = IPaymentProcessorStorage(_paymentProcessorStorageAddress);
    }

    /// @inheritdoc IPaymentAutomation
    function processDueTasks() external {
        PROCESSOR.processDueTasks();

        emit DueTasksProcessed(msg.sender);
    }

    /// @inheritdoc IPaymentAutomation
    function hasDueTasks() external view returns (bool dueTasksExist) {
        return !PP_STORAGE.isPaused() && PROCESSOR.hasDueTasks();
    }
}
