// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { IPaymentAutomation } from "../../src/interface/IPaymentAutomation.sol";
import { ISimplePaymentProcessor } from "../../src/SimplePaymentProcessor.sol";
import { PaymentAutomation } from "../../src/PaymentAutomation.sol";
import { SimplePaymentProcessorSetUp } from "../utils/SimplePaymentProcessorSetUp.sol";

import { PAID, REFUNDED, RELEASED, SELLER_DEFAULT_DECISION_WINDOW } from "src/constants/Simple.sol";

contract PaymentAutomationTest is SimplePaymentProcessorSetUp {
    function test_constructorState() public view {
        assertEq(address(automation.PROCESSOR()), address(simplePP));
        assertEq(address(automation.PP_STORAGE()), address(ppStorage));
    }

    function test_constructorRejectsZeroStorage() public {
        // The test contract answers {pendingProcessor}, so only the storage address is checked here.
        pendingProcessorAddress = address(simplePP);

        vm.expectRevert(IPaymentAutomation.InvalidAddress.selector);
        new PaymentAutomation(address(0));
    }

    function test_constructorRejectsAnAbsentProcessor() public {
        pendingProcessorAddress = address(0);

        vm.expectRevert(IPaymentAutomation.InvalidAddress.selector);
        new PaymentAutomation(address(ppStorage));
    }

    // ================================================================
    //                         PROCESSING
    // ================================================================

    function test_processDueTasksIsPermissionless() public {
        uint216 invoiceId = _payInvoiceAndWarpPastDecisionWindow();

        vm.prank(buyerTwo);
        vm.expectEmit(true, false, false, false);
        emit IPaymentAutomation.DueTasksProcessed(buyerTwo);
        automation.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
    }

    function test_processDueTasksIsANoOpWhenNothingIsDue() public {
        uint216 invoiceId = _payInvoice();

        vm.prank(buyerTwo);
        automation.processDueTasks();

        (uint216[] memory queued,) = simplePP.getItems();
        assertEq(queued.length, 1);
        assertEq(simplePP.getInvoiceData(invoiceId).state, PAID);
    }

    function test_hasDueTasksMirrorsTheProcessor() public {
        assertFalse(automation.hasDueTasks());

        _payInvoice();
        assertFalse(automation.hasDueTasks());

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);
        assertTrue(automation.hasDueTasks());
        assertEq(automation.hasDueTasks(), simplePP.hasDueTasks());
    }

    function test_anyoneCanProcessDueTasksOnTheProcessor() public {
        _payInvoiceAndWarpPastDecisionWindow();

        vm.prank(buyerOne);
        simplePP.processDueTasks();

        assertFalse(simplePP.hasDueTasks());
    }

    function test_automatedReleaseAfterHoldPeriod() public {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        assertTrue(automation.hasDueTasks());

        uint256 sellerBalanceBefore = sellerOne.balance;
        uint256 fee = simplePP.calculateFee(invoicePrice);

        automation.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, RELEASED);
        assertEq(sellerOne.balance, sellerBalanceBefore + invoicePrice - fee);
    }

    // ================================================================
    //                              PAUSE
    // ================================================================

    function test_hasDueTasksReportsNoWorkWhilePaused() public {
        _payInvoiceAndWarpPastDecisionWindow();
        assertTrue(automation.hasDueTasks());

        vm.prank(admin);
        ppStorage.pause();

        assertFalse(automation.hasDueTasks());
        assertTrue(simplePP.hasDueTasks());
    }

    function test_processDueTasksRevertsWhilePaused() public {
        _payInvoiceAndWarpPastDecisionWindow();

        vm.prank(admin);
        ppStorage.pause();

        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        automation.processDueTasks();
    }

    function test_unpauseResumesProcessing() public {
        uint216 invoiceId = _payInvoiceAndWarpPastDecisionWindow();

        vm.startPrank(admin);
        ppStorage.pause();
        ppStorage.unpause();
        vm.stopPrank();

        assertTrue(automation.hasDueTasks());

        automation.processDueTasks();
        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
    }

    // ================================================================
    //                            HELPERS
    // ================================================================

    /// @dev Creates and pays an invoice, leaving it scheduled for auto-refund at `sellerActionDeadline`.
    function _payInvoice() internal returns (uint216 invoiceId) {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
    }

    /// @dev Same as {_payInvoice}, then warps past the seller's decision window so the task is due.
    function _payInvoiceAndWarpPastDecisionWindow() internal returns (uint216 invoiceId) {
        invoiceId = _payInvoice();
        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);
    }
}
