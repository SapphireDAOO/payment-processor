// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/**
 * @title IPaymentAutomation
 * @notice Interface for the automation adapter that drives the payment processor's due-task queue.
 * @dev Holds no queue and no funds. Wraps the processor's `hasDueTasks()` / `processDueTasks()` pair.
 */
interface IPaymentAutomation {
    // ================================================================
    //                              ERRORS
    // ================================================================

    /// @notice Thrown when the processor or storage address supplied to the constructor is the zero address.
    error InvalidAddress();

    // ================================================================
    //                            FUNCTIONS
    // ================================================================

    /**
     * @notice Drains the processor's due invoice tasks (auto-release and auto-refund).
     * @dev Callable by anyone; a no-op when nothing is due, and the processor enforces every state rule.
     */
    function processDueTasks() external;

    /**
     * @notice Returns whether the processor has any scheduled invoice task due for processing.
     * @dev False while the system is paused, so keepers do not spend gas on calls that would revert.
     * @return dueTasksExist True when the processor's earliest scheduled task is due.
     */
    function hasDueTasks() external view returns (bool dueTasksExist);

    // ================================================================
    //                              EVENTS
    // ================================================================

    /// @notice Emitted whenever the due-task queue is drained through this adapter.
    /// @param caller The address that triggered processing.
    event DueTasksProcessed(address indexed caller);
}
