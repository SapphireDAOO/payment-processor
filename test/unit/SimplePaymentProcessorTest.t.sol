// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { ISimplePaymentProcessor, SimplePaymentProcessor } from "../../src/SimplePaymentProcessor.sol";
import { SimplePaymentProcessorSetUp } from "../utils/SimplePaymentProcessorSetUp.sol";
import { IEscrow } from "src/interface/IEscrow.sol";
import { NoReceiveEther } from "../utils/NoReceiveEther.sol";

import {
    CREATED,
    PAID,
    ACCEPTED,
    REJECTED,
    CANCELED,
    REFUNDED,
    RELEASED,
    BURNED,
    BASIS_POINTS,
    SELLER_DEFAULT_DECISION_WINDOW
} from "src/constants/Simple.sol";

error NotAuthorized();

contract SimplePaymentProcessorTest is SimplePaymentProcessorSetUp {
    function test_storageState() public view {
        assertEq(ppStorage.FEE_RATE(), FEE_RATE);
        assertEq(ppStorage.FEE_RECEIVER(), feeReceiver);
        assertEq(simplePP.getNextInvoiceNonce(), 1);
        assertEq(simplePP.MINIMUM_INVOICE_VALUE(), TEST_MINIMUM_INVOICE_VALUE);
        assertEq(simplePP.AUTOMATION(), address(automation));
    }

    function test_configurationIsFixedAtDeployment() public view {
        // The automation pairing, minimum invoice value and decision window can no longer change.
        assertEq(simplePP.AUTOMATION(), address(automation));
        assertEq(simplePP.MINIMUM_INVOICE_VALUE(), TEST_MINIMUM_INVOICE_VALUE);
        assertEq(SELLER_DEFAULT_DECISION_WINDOW, SELLER_DEFAULT_DECISION_WINDOW);
    }

    function test_invoiceBelowTheFixedMinimumIsRejected() public {
        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ValueIsTooLow.selector);
        simplePP.createInvoice(TEST_MINIMUM_INVOICE_VALUE - 1, "", false);
    }

    function test_constructorRejectsZeroHoldPeriod() public {
        vm.expectRevert(ISimplePaymentProcessor.InvalidHoldPeriod.selector);
        new SimplePaymentProcessor(address(ppStorage), address(0), address(0), 0, TEST_MINIMUM_INVOICE_VALUE);
    }

    function test_constructorRejectsZeroMinimumInvoiceValue() public {
        vm.expectRevert(ISimplePaymentProcessor.InvalidMinimumInvoiceValue.selector);
        new SimplePaymentProcessor(address(ppStorage), address(0), address(0), TEST_ESCROW_HOLD_PERIOD, 0);
    }

    function test_invoiceCreation() public {
        uint256 cOneInvoicePrice = 100 ether;
        vm.startPrank(sellerOne);

        vm.expectRevert(ISimplePaymentProcessor.ValueIsTooLow.selector);
        simplePP.createInvoice(0, "", false);

        uint216 invoiceId = simplePP.createInvoice(cOneInvoicePrice, "", false);
        vm.stopPrank();

        ISimplePaymentProcessor.Invoice memory invoiceDataOne = simplePP.getInvoiceData(invoiceId);
        assertEq(invoiceDataOne.seller, sellerOne);
        assertEq(invoiceDataOne.createdAt, block.timestamp);
        assertEq(invoiceDataOne.paidAt, 0);
        assertEq(invoiceDataOne.price, 100 ether);
        assertEq(invoiceDataOne.balance, 0);
        assertEq(invoiceDataOne.buyer, address(0));
        assertEq(invoiceDataOne.state, CREATED);
        assertEq(invoiceDataOne.escrow, address(0));
        assertEq(invoiceDataOne.invoiceNonce, 1);
        assertEq(simplePP.getNextInvoiceNonce(), 2);

        vm.prank(sellerTwo);
        invoiceId = simplePP.createInvoice(25 ether, "hello", false);

        ISimplePaymentProcessor.Invoice memory invoiceDataTwo = simplePP.getInvoiceData(invoiceId);
        assertEq(invoiceDataTwo.seller, sellerTwo);
        assertEq(invoiceDataTwo.createdAt, block.timestamp);
        assertEq(invoiceDataTwo.paidAt, 0);
        assertEq(invoiceDataTwo.price, 25 ether);
        assertEq(invoiceDataTwo.balance, 0);
        assertEq(invoiceDataTwo.buyer, address(0));
        assertEq(invoiceDataTwo.state, CREATED);
        assertEq(invoiceDataTwo.escrow, address(0));
        assertEq(invoiceDataTwo.invoiceNonce, 2);
        assertEq(simplePP.getNextInvoiceNonce(), 3);
    }

    function test_cancelInvoice() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.expectRevert(NotAuthorized.selector);
        simplePP.cancelInvoice(invoiceId);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        uint256 currentInvoiceStatus = simplePP.getInvoiceData(invoiceId).state;

        vm.expectRevert(
            abi.encodeWithSelector(ISimplePaymentProcessor.InvalidInvoiceState.selector, currentInvoiceStatus)
        );
        vm.startPrank(sellerOne);
        simplePP.cancelInvoice(invoiceId);

        invoiceId = simplePP.createInvoice(invoicePrice, "", false);
        simplePP.cancelInvoice(invoiceId);
        vm.stopPrank();

        assertEq(simplePP.getInvoiceData(invoiceId).state, CANCELED);
    }

    function test_payment() public {
        // CREATE INVOICE
        uint256 invoicePrice = 100 ether;
        vm.deal(sellerOne, 1);
        vm.startPrank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.expectRevert(ISimplePaymentProcessor.SellerCannotPayOwnedInvoice.selector);
        simplePP.pay{ value: 1 }(invoiceId, "", false);
        vm.stopPrank();

        vm.startPrank(buyerOne);

        // TRY INCORRECT PAYMENT

        uint256 s = invoicePrice + 1;
        vm.expectRevert(
            abi.encodeWithSelector(ISimplePaymentProcessor.IncorrectPaymentAmount.selector, s, invoicePrice)
        );
        simplePP.pay{ value: s }(invoiceId, "", false);

        // TRY EXPIRED INVOICE
        vm.warp(block.timestamp + ppStorage.DEFAULT_PAYMENT_VALIDITY_PERIOD() + 1);
        vm.expectRevert(ISimplePaymentProcessor.InvoiceIsNoLongerValid.selector);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        // MAKE VALID PAYMENT
        vm.warp(block.timestamp - ppStorage.DEFAULT_PAYMENT_VALIDITY_PERIOD());
        address escrowAddress = simplePP.pay{ value: invoicePrice }(invoiceId, "correct", false);

        uint256 currentInvoiceStatus = simplePP.getInvoiceData(invoiceId).state;
        // TRY ALREADY PAID INVOICE
        vm.expectRevert(
            abi.encodeWithSelector(ISimplePaymentProcessor.InvalidInvoiceState.selector, currentInvoiceStatus)
        );
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
        vm.stopPrank();

        ISimplePaymentProcessor.Invoice memory invoiceData = simplePP.getInvoiceData(invoiceId);

        assertEq(buyerOne.balance, INITIAL_BALANCE - invoicePrice);
        assertEq(escrowAddress.balance, invoicePrice);
        assertEq(escrowAddress.balance + address(simplePP).balance, invoicePrice);
        assertEq(invoiceData.escrow, escrowAddress);
        assertEq(invoiceData.state, PAID);
        assertEq(invoiceData.buyer, buyerOne);
    }

    function test_paymentAcceptance() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.expectRevert(NotAuthorized.selector);
        vm.prank(sellerTwo);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.number + 10);

        vm.expectRevert(abi.encodeWithSelector(ISimplePaymentProcessor.InvalidInvoiceState.selector, CREATED));
        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));
        ISimplePaymentProcessor.Invoice memory i = simplePP.getInvoiceData(invoiceId);

        assertEq(i.state, ACCEPTED);
    }

    function test_paymentAcceptanceAfterDecisionWindow() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);
        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.AcceptanceWindowExceeded.selector);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));
    }

    function test_payerRefundDecisionWindow() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        // 10000
        uint256 balanceBeforePayment = buyerOne.balance;
        vm.startPrank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.expectRevert(ISimplePaymentProcessor.InvoiceNotEligibleForRefund.selector);
        simplePP.refundBuyer(invoiceId);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);
        simplePP.refundBuyer(invoiceId);
        vm.stopPrank();

        uint256 balanceAfterRefund = buyerOne.balance;

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
        assertEq(balanceBeforePayment, balanceAfterRefund);
    }

    function test_refundMaliciousBuyer() public {
        NoReceiveEther a = new NoReceiveEther{ value: 100 ether }();
        address thisBuyer = address(a);
        uint256 invoicePrice = 100 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.startPrank(thisBuyer);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);
        simplePP.refundBuyer(invoiceId);

        assertEq(simplePP.getInvoiceData(invoiceId).withdrawalRetries, 1);

        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);

        vm.stopPrank();

        assertEq(simplePP.getInvoiceData(invoiceId).state, BURNED);
    }

    function test_paymentRejection() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
        uint256 buyerOneBalanceAfterPayment = address(buyerOne).balance;
        assertEq(buyerOneBalanceAfterPayment, INITIAL_BALANCE - invoicePrice);

        vm.prank(sellerOne);
        simplePP.rejectPayment(invoiceId);

        assertEq(simplePP.getInvoiceData(invoiceId).state, REJECTED);
        assertEq(buyerOne.balance, buyerOneBalanceAfterPayment + invoicePrice);
    }

    function test_defaultHoldReleaseInvoice() public {
        // CREATE
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        uint256 fee = simplePP.calculateFee(invoicePrice);

        // PAY
        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        vm.expectRevert(abi.encodeWithSelector(ISimplePaymentProcessor.InvalidInvoiceState.selector, PAID));
        simplePP.release(invoiceId);

        // // ACCEPT
        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        //RELEASE
        vm.expectRevert(NotAuthorized.selector);
        simplePP.release(invoiceId);

        vm.startPrank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.HoldPeriodHasNotBeenExceeded.selector);
        simplePP.release(invoiceId);

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        simplePP.release(invoiceId);

        vm.expectRevert(abi.encodeWithSelector(ISimplePaymentProcessor.InvalidInvoiceState.selector, RELEASED));
        simplePP.release(invoiceId);
        vm.stopPrank();

        assertEq(sellerOne.balance, INITIAL_BALANCE + invoicePrice - fee);
        assertEq(simplePP.getInvoiceData(invoiceId).state, RELEASED);
    }

    function test_feeRateSnapshotAtCreationIsUsedOnRelease() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        assertEq(simplePP.getInvoiceData(invoiceId).feeRate, FEE_RATE);
        uint256 expectedFee = (invoicePrice * FEE_RATE) / BASIS_POINTS;

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        assertEq(sellerOne.balance, INITIAL_BALANCE + invoicePrice - expectedFee);
        assertEq(weth.balanceOf(feeReceiver), expectedFee);
    }

    function test_systemHoldPeriodGovernsRelease() public {
        // Sellers no longer choose a hold period: every invoice uses the deployment-wide value.
        uint32 holdPeriod = simplePP.ESCROW_HOLD_PERIOD();

        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        uint256 fee = simplePP.calculateFee(invoicePrice);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        uint256 acceptedAt = block.timestamp;
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        assertEq(simplePP.getInvoiceData(invoiceId).releaseAt, acceptedAt + holdPeriod);

        vm.warp(block.timestamp + holdPeriod);
        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        assertEq(sellerOne.balance, INITIAL_BALANCE + invoicePrice - fee);
        assertEq(simplePP.getInvoiceData(invoiceId).state, RELEASED);
    }

    function test_releaseRevertsBeforeTheSystemHoldPeriodElapses() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.timestamp + simplePP.ESCROW_HOLD_PERIOD() - 1);

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.HoldPeriodHasNotBeenExceeded.selector);
        simplePP.release(invoiceId);
    }

    function test_automatedRelease() public {
        uint256 invoicePrice = 100 ether;
        uint256 numberOfInvoice = 10;
        uint216[] memory invoiceIds = new uint216[](numberOfInvoice);

        uint32 holdPeriod = simplePP.ESCROW_HOLD_PERIOD();
        uint256 firstAcceptedAt = block.timestamp;

        // The hold period is uniform now, so staggering acceptance is what gives the heap distinct
        // release times to order by.
        for (uint256 i = 0; i < numberOfInvoice; i++) {
            vm.prank(sellerOne);
            uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

            vm.prank(buyerOne);
            simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

            vm.prank(sellerOne);
            simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));
            invoiceIds[i] = invoiceId;

            vm.warp(block.timestamp + 1 hours);
        }

        // Accepted first, so it releases first and sits at the heap root.
        (uint216[] memory queued,) = simplePP.getItems();
        assertEq(queued[0], invoiceIds[0]);

        // Past the release time of every invoice but the last, which was accepted an hour later.
        vm.warp(firstAcceptedAt + holdPeriod + ((numberOfInvoice - 2) * 1 hours) + 30 minutes);
        assertTrue(simplePP.hasDueTasks());

        vm.prank(address(automation));
        simplePP.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceIds[0]).state, RELEASED);
        assertEq(simplePP.getInvoiceData(invoiceIds[9]).state, ACCEPTED);
    }

    function test_automatedRefund() public {
        uint256 invoicePrice = 100 ether;

        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        uint256 buyerBalanceBeforeRefund = address(buyerOne).balance;

        vm.warp(block.timestamp + 3 days);

        vm.prank(address(automation));
        simplePP.processDueTasks();

        uint256 buyerBalanceAfterRefund = address(buyerOne).balance;

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
        assertEq(buyerBalanceBeforeRefund + invoicePrice, buyerBalanceAfterRefund);
        (uint216[] memory drained,) = simplePP.getItems();
        assertEq(drained.length, 0);
    }

    function test_invoiceExpiresAfterTheFixedValidityPeriod() public {
        uint256 invoicePrice = 100 ether;

        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.warp(block.timestamp + ppStorage.DEFAULT_PAYMENT_VALIDITY_PERIOD() + 1);

        vm.prank(buyerOne);
        vm.expectRevert(ISimplePaymentProcessor.InvoiceIsNoLongerValid.selector);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);
    }

    function test_acceptanceWindowUsesTheFixedDecisionWindow() public {
        uint256 invoicePrice = 100 ether;

        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);

        vm.prank(address(automation));
        simplePP.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
    }

    function test_ineligibleRelease() public {
        uint256 invoicePrice = 100 ether;

        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.prank(address(automation));
        simplePP.processDueTasks();
    }

    function test_directEscrowWithdrawal() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        address escrow = simplePP.getInvoiceData(invoiceId).escrow;

        vm.expectRevert(IEscrow.Unauthorized.selector);
        IEscrow(escrow).withdraw(address(0), address(this), escrow.balance);
    }

    function test_hasDueTasksReturnsFalseWhenEmpty() public view {
        bool dueTasksExist = simplePP.hasDueTasks();
        assertFalse(dueTasksExist);
    }

    function test_processDueTasksAcceptsRegisteredAutomation() public {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);

        vm.prank(address(automation));
        simplePP.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
    }

    function test_processDueTasksIsANoOpForAnyCallerWhenNothingIsDue() public {
        vm.prank(address(0xcafe));
        simplePP.processDueTasks();

        assertFalse(simplePP.hasDueTasks());
    }

    function test_rejectPaymentRevertsAfterWindowExpires() public {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.AcceptanceWindowExceeded.selector);
        simplePP.rejectPayment(invoiceId);
    }

    function test_manualRefundBurnsOnceRetriesAreExhausted() public {
        uint256 invoicePrice = 10 ether;
        uint256 burnAddressBefore = address(0).balance;

        uint216 invoiceId = _burnInvoiceViaFailedRefunds(invoicePrice);

        ISimplePaymentProcessor.Invoice memory i = simplePP.getInvoiceData(invoiceId);
        assertEq(i.state, BURNED);
        assertEq(i.balance, 0);
        assertEq(i.escrow.balance, 0);
        assertEq(address(0).balance, burnAddressBefore + invoicePrice);
    }

    function test_burnEmitsPaymentBurned() public {
        uint256 invoicePrice = 10 ether;
        NoReceiveEther noReceiveBuyer = new NoReceiveEther{ value: invoicePrice }();

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.deal(address(noReceiveBuyer), invoicePrice);
        vm.prank(address(noReceiveBuyer));
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);

        vm.startPrank(address(noReceiveBuyer));
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);

        vm.expectEmit(true, false, false, true);
        emit ISimplePaymentProcessor.PaymentBurned(invoiceId, invoicePrice);
        simplePP.refundBuyer(invoiceId);
        vm.stopPrank();
    }

    function test_burnedInvoiceIsRemovedFromTheQueue() public {
        uint216 invoiceId = _burnInvoiceViaFailedRefunds(10 ether);

        (uint216[] memory drained,) = simplePP.getItems();
        assertEq(drained.length, 0);
        assertFalse(simplePP.hasDueTasks());
        assertEq(simplePP.getInvoiceData(invoiceId).state, BURNED);
    }

    function test_automatedSellerReleaseRetry() public {
        uint256 invoicePrice = 10 ether;
        NoReceiveEther noReceiveSeller = new NoReceiveEther();

        vm.prank(address(noReceiveSeller));
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(address(noReceiveSeller));
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);

        uint256 buyerBefore = buyerOne.balance;
        vm.prank(address(automation));
        simplePP.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, REFUNDED);
        assertEq(simplePP.getInvoiceData(invoiceId).withdrawalRetries, 3);
        assertEq(buyerOne.balance, buyerBefore + invoicePrice);
    }

    function test_automatedBurnFromAcceptedInvoice() public {
        // processDueTask loops: 3 seller retries + 3 buyer retries all fail → burn
        // in a single performUpkeep call (task stays at heap top until removed).
        uint256 invoicePrice = 10 ether;
        NoReceiveEther noReceiveSeller = new NoReceiveEther();
        NoReceiveEther noReceiveBuyer = new NoReceiveEther();

        vm.prank(address(noReceiveSeller));
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.deal(address(noReceiveBuyer), invoicePrice);
        vm.prank(address(noReceiveBuyer));
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(address(noReceiveSeller));
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);

        vm.prank(address(automation));
        simplePP.processDueTasks();

        assertEq(simplePP.getInvoiceData(invoiceId).state, BURNED);
        assertEq(simplePP.getInvoiceData(invoiceId).withdrawalRetries, 6);
        assertEq(simplePP.getInvoiceData(invoiceId).escrow.balance, 0);
    }

    function test_invoiceCreation(uint256 _amount) public {
        _amount = bound(_amount, 1 ether, 1000 ether);
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(_amount, "", false);
        ISimplePaymentProcessor.Invoice memory invoiceData = simplePP.getInvoiceData(invoiceId);
        assertEq(invoiceData.seller, sellerOne);
        assertEq(invoiceData.createdAt, block.timestamp);
        assertEq(invoiceData.paidAt, 0);
        assertEq(invoiceData.price, _amount);
        assertEq(invoiceData.balance, 0);
        assertEq(invoiceData.buyer, address(0));
        assertEq(invoiceData.state, CREATED);
        assertEq(invoiceData.escrow, address(0));
        assertEq(invoiceData.invoiceNonce, 1);
        assertEq(simplePP.getNextInvoiceNonce(), 2);
    }

    function test_invoiceCreationEmitsOnlyCreationFields() public {
        uint256 price = 1 ether;
        uint216 nonce = simplePP.getNextInvoiceNonce();
        uint216 expectedId =
            uint216(uint256(keccak256(abi.encode(address(simplePP), sellerOne, uint256(nonce)))) & ((1 << 216) - 1));

        vm.expectEmit(address(simplePP));
        emit ISimplePaymentProcessor.InvoiceCreated(
            expectedId,
            sellerOne,
            nonce,
            price,
            uint40(block.timestamp + ppStorage.DEFAULT_PAYMENT_VALIDITY_PERIOD()),
            uint16(FEE_RATE)
        );
        vm.prank(sellerOne);
        simplePP.createInvoice(price, "", false);
    }

    function test_createAndPayInvoice(uint256 _invoicePrice) public {
        _invoicePrice = bound(_invoicePrice, 1 ether, 1000 ether);

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(_invoicePrice, "", false);

        ISimplePaymentProcessor.Invoice memory invoice = simplePP.getInvoiceData(invoiceId);
        assertEq(invoice.price, _invoicePrice);
        assertEq(invoice.state, CREATED);

        vm.prank(buyerOne);
        address escrow = simplePP.pay{ value: _invoicePrice }(invoiceId, "", false);

        ISimplePaymentProcessor.Invoice memory updated = simplePP.getInvoiceData(invoiceId);
        assertEq(updated.buyer, buyerOne);
        assertEq(updated.balance, _invoicePrice);
        assertEq(updated.state, PAID);
        assertEq(updated.escrow, escrow);
    }

    function test_acceptAndRelease(uint256 _invoicePrice) public {
        _invoicePrice = bound(_invoicePrice, 1 ether, 1000 ether);

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(_invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: _invoicePrice }(invoiceId, "", false);

        uint256 feeReceiverBefore = weth.balanceOf(feeReceiver);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        uint256 expectedFee = simplePP.calculateFee(_invoicePrice);

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);

        uint256 sellerBefore = sellerOne.balance;

        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        ISimplePaymentProcessor.Invoice memory inv = simplePP.getInvoiceData(invoiceId);
        assertEq(inv.state, RELEASED);
        assertEq(sellerOne.balance, sellerBefore + (_invoicePrice - expectedFee));
        assertEq(weth.balanceOf(feeReceiver), feeReceiverBefore + expectedFee);
    }

    function test_rejectPayment(uint256 _invoicePrice) public {
        _invoicePrice = bound(_invoicePrice, 1 ether, 1000 ether);

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(_invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: _invoicePrice }(invoiceId, "", false);

        uint256 buyerBefore = buyerOne.balance;

        vm.prank(sellerOne);
        simplePP.rejectPayment(invoiceId);

        ISimplePaymentProcessor.Invoice memory inv = simplePP.getInvoiceData(invoiceId);
        assertEq(inv.state, REJECTED);
        assertEq(buyerOne.balance, buyerBefore + _invoicePrice);
    }

    function test_cancelInvoice(uint256 _invoicePrice) public {
        _invoicePrice = bound(_invoicePrice, 1 ether, 1000 ether);

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(_invoicePrice, "", false);

        vm.prank(sellerOne);
        simplePP.cancelInvoice(invoiceId);

        ISimplePaymentProcessor.Invoice memory inv = simplePP.getInvoiceData(invoiceId);
        assertEq(inv.state, CANCELED);
        assertEq(inv.escrow, address(0));
    }

    function test_calculateFee(uint256 _amount) public view {
        _amount = bound(_amount, 0, type(uint256).max / FEE_RATE);

        uint256 fee = simplePP.calculateFee(_amount);
        uint256 expected = (_amount * FEE_RATE) / BASIS_POINTS;

        assertEq(fee, expected);
    }

    // ================================================================
    //                              PAUSE
    // ================================================================

    function test_pauseBlocksEveryValueMovingEntrypoint() public {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(admin);
        ppStorage.pause();

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerTwo);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.rejectPayment(invoiceId);

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.release(invoiceId);

        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.refundBuyer(invoiceId);

        vm.prank(admin);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.processDueTasks();
    }

    function test_pauseLeavesCancelInvoiceOpen() public {
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(10 ether, "", false);

        vm.prank(admin);
        ppStorage.pause();

        vm.prank(sellerOne);
        simplePP.cancelInvoice(invoiceId);

        assertEq(simplePP.getInvoiceData(invoiceId).state, CANCELED);
    }

    function test_unpauseRestoresNormalFlow() public {
        uint256 invoicePrice = 10 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.startPrank(admin);
        ppStorage.pause();
        ppStorage.unpause();
        vm.stopPrank();

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        assertEq(simplePP.getInvoiceData(invoiceId).state, PAID);
    }

    function test_lapsedEmergencyPauseStopsBlocking() public {
        address pauser = address(0x9a);
        vm.prank(admin);
        ppStorage.setEmergencyPauser(pauser);

        vm.prank(pauser);
        ppStorage.emergencyPause();

        vm.prank(sellerOne);
        vm.expectRevert(ISimplePaymentProcessor.ContractPaused.selector);
        simplePP.createInvoice(10 ether, "", false);

        vm.warp(block.timestamp + ppStorage.EMERGENCY_PAUSE_DURATION());

        vm.prank(sellerOne);
        simplePP.createInvoice(10 ether, "", false);
    }

    function _burnInvoiceViaFailedRefunds(uint256 _price) internal returns (uint216 invoiceId) {
        NoReceiveEther noReceiveBuyer = new NoReceiveEther{ value: _price }();

        vm.prank(sellerOne);
        invoiceId = simplePP.createInvoice(_price, "", false);

        vm.deal(address(noReceiveBuyer), _price);
        vm.prank(address(noReceiveBuyer));
        simplePP.pay{ value: _price }(invoiceId, "", false);

        vm.warp(block.timestamp + SELLER_DEFAULT_DECISION_WINDOW + 1);

        // 4 calls: retries 0 -> 1, 1 -> 2, 2 -> 3, then 3+1 > MAX_WITHDRAWAL_RETRIES -> burn
        vm.startPrank(address(noReceiveBuyer));
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);
        simplePP.refundBuyer(invoiceId);
        vm.stopPrank();
    }

    function test_acceptPaymentRequiresAnAuthorizedFeeReceiver() public {
        uint256 invoicePrice = 100 ether;
        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        address attackerFeeReceiver = address(0xbad);

        vm.startPrank(sellerOne);

        vm.expectRevert(ISimplePaymentProcessor.InvalidFeeReceiver.selector);
        simplePP.acceptPayment(invoiceId, address(0), _feeSig(address(simplePP), invoiceId, address(0)));

        // A valid signature for one receiver does not authorize another.
        vm.expectRevert(ISimplePaymentProcessor.InvalidFeeAuthorization.selector);
        simplePP.acceptPayment(invoiceId, attackerFeeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        // Nor does a signature bound to a different invoice.
        vm.expectRevert(ISimplePaymentProcessor.InvalidFeeAuthorization.selector);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId + 1, feeReceiver));

        vm.expectRevert(ISimplePaymentProcessor.InvalidFeeAuthorization.selector);
        simplePP.acceptPayment(invoiceId, feeReceiver, hex"");

        vm.expectEmit(address(simplePP));
        emit ISimplePaymentProcessor.InvoiceAccepted(
            invoiceId, feeReceiver, uint40(block.timestamp + TEST_ESCROW_HOLD_PERIOD)
        );
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));
        vm.stopPrank();

        assertEq(simplePP.getInvoiceData(invoiceId).feeReceiver, feeReceiver);
    }

    function test_releasePaysTheInvoicesAuthorizedFeeReceiver() public {
        uint256 invoicePrice = 100 ether;
        address invoiceFeeReceiver = address(0xfee5);

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, invoiceFeeReceiver, _feeSig(address(simplePP), invoiceId, invoiceFeeReceiver));

        uint256 fee = simplePP.calculateFee(invoicePrice);
        uint256 globalFeeReceiverBalance = weth.balanceOf(feeReceiver);

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        assertEq(weth.balanceOf(invoiceFeeReceiver), fee);
        assertEq(weth.balanceOf(feeReceiver), globalFeeReceiverBalance, "global fee receiver should not be paid");
    }

    function test_feeIsPaidAsWrappedNativeToken() public {
        uint256 invoicePrice = 100 ether;

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, feeReceiver, _feeSig(address(simplePP), invoiceId, feeReceiver));

        uint256 fee = simplePP.calculateFee(invoicePrice);
        uint256 nativeBefore = feeReceiver.balance;

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        assertEq(weth.balanceOf(feeReceiver), fee);
        assertEq(feeReceiver.balance, nativeBefore, "fee receiver should not be paid natively");
        assertEq(address(weth).balance, fee, "wrapper should hold the native fee");
        assertEq(address(simplePP).balance, 0, "processor should hold no native currency");
    }

    function test_feeReachesAReceiverThatRejectsNativeTransfers() public {
        uint256 invoicePrice = 100 ether;
        address rejectingReceiver = address(new NoReceiveEther());

        vm.prank(sellerOne);
        uint216 invoiceId = simplePP.createInvoice(invoicePrice, "", false);

        vm.prank(buyerOne);
        simplePP.pay{ value: invoicePrice }(invoiceId, "", false);

        vm.prank(sellerOne);
        simplePP.acceptPayment(invoiceId, rejectingReceiver, _feeSig(address(simplePP), invoiceId, rejectingReceiver));

        vm.warp(block.timestamp + TEST_ESCROW_HOLD_PERIOD + 1);
        vm.prank(sellerOne);
        simplePP.release(invoiceId);

        assertEq(weth.balanceOf(rejectingReceiver), simplePP.calculateFee(invoicePrice));
    }

    function test_processorRejectsStrayNativeTransfers() public {
        vm.deal(buyerOne, 1 ether);
        vm.prank(buyerOne);
        (bool ok,) = address(simplePP).call{ value: 1 ether }("");

        assertFalse(ok, "processor should reject unsolicited native currency");
        assertEq(address(simplePP).balance, 0);
    }
}
