// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import { EscrowFactory } from "./EscrowFactory.sol";
import { IEscrow } from "./interface/IEscrow.sol";
import { IWETH } from "./interface/IWETH.sol";
import { IOracleManager } from "./interface/IOracleManager.sol";
import { IPaymentProcessorStorage, PaymentProcessorStorage } from "./PaymentProcessorStorage.sol";
import { IIntermediatedPaymentProcessor } from "./interface/IIntermediatedPaymentProcessor.sol";

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";

import { FeeAuthorizationLib } from "./libraries/FeeAuthorizationLib.sol";

import {
    CREATED,
    PAID,
    REFUNDED,
    CANCELED,
    DISPUTED,
    DISPUTE_RESOLVED,
    DISPUTE_DISMISSED,
    DISPUTE_SETTLED,
    DISPUTE_EXPIRED,
    RELEASED,
    BASIS_POINTS,
    DEFAULT_DECIMAL,
    DEFAULT_MINIMUM_INVOICE_PRICE
} from "./constants/Intermediated.sol";

/**
 * @title IntermediatedPaymentProcessor
 * @notice Handles the creation, payment, and lifecycle management of single and meta invoices with escrow logic.
 * @dev Releases and refunds are triggered manually by the Intermediated Platforms Operator; there is no
 *      automated upkeep path. Inherits interfaces for payment processing and escrow deployment.
 */
contract IntermediatedPaymentProcessor is IIntermediatedPaymentProcessor, EscrowFactory, ReentrancyGuard {
    using { SafeTransferLib.safeTransferETH, SafeTransferLib.safeTransferFrom } for address;
    using { SafeCastLib.toUint16, SafeCastLib.toUint40, SafeCastLib.toUint216 } for uint256;
    using { SafeCastLib.toUint256 } for int256;
    using { FixedPointMathLib.mulDivUp } for uint256;

    /// @notice Reference to the external Payment Processor storage contract.
    IPaymentProcessorStorage public immutable PP_STORAGE;

    /// @notice OracleManager used to convert USD-denominated invoice prices into payment-token amounts.
    IOracleManager public immutable ORACLE;

    /// @notice The nonce the next invoice (standalone or sub-invoice) created here will be assigned.
    uint216 private nextInvoiceNonce;

    /// @notice The next available meta-invoice ID to be assigned.
    uint216 private nextMetaInvoiceNonce;

    /// @dev True only while a fee is in flight from escrow to WETH, so `receive` accepts nothing else.
    bool transient wrappingFee;

    /// @notice Invoice data by invoice ID, for standalone invoices and sub-invoices alike.
    mapping(uint216 invoiceId => Invoice invoice) private invoices;

    /**
     * @notice Mapping from meta-invoice ID to its aggregate meta-invoice data.
     * @dev Stores metadata for grouped payments consisting of multiple sub-invoices.
     *      Each MetaInvoice contains the total price and all associated sub-invoice IDs.
     */
    mapping(uint216 metaInvoiceId => MetaInvoice invoice) private metaInvoices;

    /**
     * @notice Tokens each invoice accepts as payment.
     * @dev Fixed at invoice creation and never widened afterwards, so a buyer can only pay in a
     *      currency the operator listed for that invoice. `address(0)` means native currency.
     */
    mapping(uint216 invoiceId => mapping(address paymentToken => bool allowed)) private allowedPaymentTokens;

    /**
     * @notice Restricts function access to the authorized Intermediated Platforms Operator.
     * @dev Reverts with NotAuthorized() if the caller is not the Intermediated Platforms Operator.
     */
    modifier onlyIntermediatedPlatformsOperator() {
        _onlyIntermediatedPlatformsOperator();
        _;
    }

    /**
     * @notice Restricts function access to the owner of the PaymentProcessorStorage contract.
     * @dev Reverts with NotAuthorized() if the caller is not the owner.
     */
    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

    /**
     * @notice Blocks the call while the system is paused.
     * @dev Reverts with ContractPaused. `cancelInvoice`, `resolveDispute`, `expireDispute` and
     *      `setInvoiceReleaseTime` are exempt: they move no funds.
     */
    modifier whenNotPaused() {
        _whenNotPaused();
        _;
    }

    /**
     * @notice Initializes the IntermediatedPaymentProcessor contract with core configuration.
     * @param _paymentProcessorStorageAddress The address of the shared payment processor storage contract.
     * @param _oracle The address of the deployed OracleManager contract used for token price conversions.
     */
    constructor(address _paymentProcessorStorageAddress, address _oracle) {
        PP_STORAGE = IPaymentProcessorStorage(_paymentProcessorStorageAddress);
        ORACLE = IOracleManager(_oracle);
        nextInvoiceNonce = 1;
        nextMetaInvoiceNonce = 1;
    }

    /// @dev Accepts native currency only while a platform fee is being wrapped into WETH.
    receive() external payable {
        if (!wrappingFee) revert UnexpectedNativeTransfer();
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function createSingleInvoice(InvoiceCreationParam calldata _param)
        external
        onlyIntermediatedPlatformsOperator
        whenNotPaused
        returns (uint216 invoiceId)
    {
        return _createInvoice(nextInvoiceNonce++, 0, _param);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function createMetaInvoice(InvoiceCreationParam[] calldata _param)
        external
        onlyIntermediatedPlatformsOperator
        whenNotPaused
        returns (uint216 metaInvoiceId)
    {
        uint256 length = _param.length;
        if (length == 0) revert EmptyMetaInvoice();

        uint256 totalPrice = 0;
        uint216 firstInvoiceNonce = nextInvoiceNonce;

        uint256 lastInvoiceNonce = length + firstInvoiceNonce - 1;

        metaInvoiceId = _computeMetaInvoiceId(firstInvoiceNonce, lastInvoiceNonce, nextMetaInvoiceNonce);
        if (metaInvoices[metaInvoiceId].price != 0) revert MetaInvoiceAlreadyExists();

        for (uint216 j = 0; j < length; j++) {
            totalPrice += _param[j].price;
            uint216 invoiceId = _createInvoice(firstInvoiceNonce + j, metaInvoiceId, _param[j]);
            metaInvoices[metaInvoiceId].subInvoiceIds.push(invoiceId);
        }

        metaInvoices[metaInvoiceId].price = totalPrice;
        nextMetaInvoiceNonce++;
        nextInvoiceNonce = firstInvoiceNonce + length.toUint216();

        emit MetaInvoiceCreated(metaInvoiceId, totalPrice);

        return metaInvoiceId;
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function payInvoice(uint216 _invoiceId, address _paymentToken, address _feeReceiver, bytes memory _data)
        external
        payable
        nonReentrant
        whenNotPaused
    {
        if (!allowedPaymentTokens[_invoiceId][_paymentToken]) {
            revert PaymentTokenNotAllowed(_invoiceId, _paymentToken);
        }

        Invoice storage i = invoices[_invoiceId];
        uint256 priceInToken = getTokenValueFromUsd(_paymentToken, i.price);

        _validateFeeAuthorization(_invoiceId, _feeReceiver, _data);

        if (_paymentToken == address(0)) {
            if (msg.value < priceInToken) revert InvalidNativePayment();
        } else {
            if (msg.value != 0) revert InvalidNativePayment();
        }

        uint256 amountPaid = _pay(i, _invoiceId, _paymentToken, priceInToken, _feeReceiver);

        if (_paymentToken == address(0)) _refundExtra(msg.value, amountPaid);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function payMetaInvoiceWithValue(uint216 _invoiceId, address[] calldata _feeReceivers, bytes memory _data)
        external
        payable
        nonReentrant
        whenNotPaused
    {
        MetaInvoice storage m = metaInvoices[_invoiceId];
        if (m.price == 0) revert InvoiceDoesNotExist();

        _validateMetaFeeAuthorization(_invoiceId, m.subInvoiceIds.length, _feeReceivers, _data);

        uint256 usdPerToken = _usdPerToken(address(0));
        uint256 priceInToken = _metaTokenValue(m.subInvoiceIds, usdPerToken, DEFAULT_DECIMAL);

        if (priceInToken != msg.value) revert InvalidMetaInvoicePaymentAmount(msg.value, priceInToken);

        uint256 amountPaid = _paySubInvoices(m.subInvoiceIds, address(0), usdPerToken, DEFAULT_DECIMAL, _feeReceivers);
        if (amountPaid == 0) revert InvalidInvoiceState();

        _refundExtra(priceInToken, amountPaid);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function payMetaInvoice(
        uint216 _invoiceId,
        address _paymentToken,
        address[] calldata _feeReceivers,
        bytes memory _data
    ) external nonReentrant whenNotPaused {
        if (_paymentToken == address(0)) revert InvalidNativePayment();

        MetaInvoice storage m = metaInvoices[_invoiceId];
        if (m.price == 0) revert InvoiceDoesNotExist();

        _validateMetaFeeAuthorization(_invoiceId, m.subInvoiceIds.length, _feeReceivers, _data);

        uint256 usdPerToken = _usdPerToken(_paymentToken);
        uint8 decimals = _getDecimals(_paymentToken);

        _paySubInvoices(m.subInvoiceIds, _paymentToken, usdPerToken, decimals, _feeReceivers);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function createDispute(uint216 _invoiceId) external onlyIntermediatedPlatformsOperator whenNotPaused {
        Invoice storage i = invoices[_invoiceId];
        if (i.state != PAID) revert InvalidInvoiceState();

        i.state = DISPUTED;
        emit DisputeCreated(_invoiceId);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function handleDispute(uint216 _invoiceId, uint8 _resolution, uint256 _sellerShare)
        external
        onlyIntermediatedPlatformsOperator
        whenNotPaused
    {
        Invoice storage i = invoices[_invoiceId];

        if (i.state != DISPUTED) revert InvalidInvoiceState();
        if (_sellerShare > BASIS_POINTS) revert InvalidSellersPayoutShare();
        if (_resolution != DISPUTE_DISMISSED && _resolution != DISPUTE_SETTLED) {
            revert InvalidDisputeResolution();
        }

        i.state = _resolution;

        if (_resolution == DISPUTE_DISMISSED) {
            emit DisputeDismissed(_invoiceId);
        }

        if (_resolution == DISPUTE_SETTLED) {
            Invoice memory payout = i;
            i.balance = 0;
            (uint256 sellerReceivingValue, uint256 buyerReceivingValue, uint256 fee) =
                _distributeFunds(payout, _sellerShare);
            emit DisputeSettled(_invoiceId, sellerReceivingValue, buyerReceivingValue, fee);
        }
    }

    /**
     * @notice Sends the platform fee to its receiver, wrapping it into WETH when the escrow holds native.
     * @dev Paying an ERC20 means a receiver that rejects native transfers is still paid. ERC20 escrows
     *      already pay in a token, so they transfer straight from escrow.
     * @param _escrow The escrow holding the invoice's funds.
     * @param _paymentToken The escrowed token; `address(0)` for native currency.
     * @param _feeReceiver The address to pay the fee to.
     * @param _fee The fee amount.
     * @return success True when the fee reached `_feeReceiver`.
     */
    function _payFee(address _escrow, address _paymentToken, address _feeReceiver, uint256 _fee)
        internal
        returns (bool success)
    {
        if (_paymentToken != address(0)) {
            return IEscrow(_escrow).withdraw(_paymentToken, _feeReceiver, _fee);
        }

        wrappingFee = true;
        success = IEscrow(_escrow).withdraw(address(0), address(this), _fee);
        wrappingFee = false;

        if (!success) return false;

        IWETH weth = IWETH(PP_STORAGE.WETH());
        weth.deposit{ value: _fee }();
        return weth.transfer(_feeReceiver, _fee);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function release(uint216 _invoiceId) external onlyIntermediatedPlatformsOperator whenNotPaused {
        Invoice memory i = invoices[_invoiceId];
        if (!_isReleasable(i.state)) revert InvalidInvoiceState();

        uint256 fee = _applyBasisPoints(i.balance, i.feeRate);
        uint256 sellerNetAmount = i.balance - fee;
        if (!IEscrow(i.escrow).withdraw(i.paymentToken, i.seller, sellerNetAmount)) revert EscrowWithdrawFailed();

        invoices[_invoiceId].state = RELEASED;
        invoices[_invoiceId].balance = 0;

        address feeReceiver = _feeReceiverFor(i.feeReceiver);
        if (!_payFee(i.escrow, i.paymentToken, feeReceiver, fee)) {
            emit TransferFailed(_invoiceId, feeReceiver, fee);
        }

        emit PaymentReleased(_invoiceId, i.seller, i.paymentToken, sellerNetAmount, fee);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function refund(uint216 _invoiceId, uint256 _refundShare)
        external
        onlyIntermediatedPlatformsOperator
        whenNotPaused
    {
        Invoice storage i = invoices[_invoiceId];
        if (i.state != PAID) revert InvalidInvoiceState();
        if (_refundShare == 0 || _refundShare > BASIS_POINTS) revert InvalidSellersPayoutShare();

        uint256 amount = _applyBasisPoints(i.balance, _refundShare);

        if (amount > i.balance) revert InsufficientBalance();

        if (_refundShare == BASIS_POINTS) {
            i.state = REFUNDED;
        }

        i.balance -= amount;

        if (!IEscrow(i.escrow).withdraw(i.paymentToken, i.buyer, amount)) revert EscrowWithdrawFailed();

        emit Refunded(_invoiceId, amount);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function cancelInvoice(uint216 _invoiceId) public onlyIntermediatedPlatformsOperator {
        Invoice storage i = invoices[_invoiceId];
        if (i.state != CREATED) revert InvalidInvoiceState();
        invoices[_invoiceId].state = CANCELED;
        if (i.metaInvoiceId != 0) {
            metaInvoices[i.metaInvoiceId].price -= i.price;
        }
        emit InvoiceCanceled(_invoiceId);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function resolveDispute(uint216 _invoiceId) external onlyIntermediatedPlatformsOperator {
        Invoice storage i = invoices[_invoiceId];
        if (i.state != DISPUTED) revert InvalidInvoiceState();
        i.state = DISPUTE_RESOLVED;

        emit DisputeResolved(_invoiceId);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function expireDispute(uint216 _invoiceId) external onlyIntermediatedPlatformsOperator {
        if (invoices[_invoiceId].state != DISPUTED) revert InvalidInvoiceState();
        invoices[_invoiceId].state = DISPUTE_EXPIRED;
        emit DisputeExpired(_invoiceId);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function setInvoiceReleaseTime(uint216 _invoiceId, uint256 _holdPeriod) external onlyOwner {
        Invoice storage i = invoices[_invoiceId];

        if (!_isReleasable(i.state)) revert InvalidInvoiceState();

        i.releaseAt = (block.timestamp + _holdPeriod).toUint40();

        emit UpdateReleaseTime(_invoiceId, _holdPeriod);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getTokenValueFromUsd(address _paymentToken, uint256 _usdAmount) public view returns (uint256 tokenValue) {
        uint256 usdPerToken = _usdPerToken(_paymentToken);
        tokenValue = _toTokenValue(_usdAmount, _tokenDecimals(_paymentToken), usdPerToken);
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getMetaInvoiceTokenValue(uint216 _metaInvoiceId, address _paymentToken)
        external
        view
        returns (uint256 tokenValue)
    {
        MetaInvoice storage m = metaInvoices[_metaInvoiceId];
        if (m.price == 0) revert InvoiceDoesNotExist();

        tokenValue = _metaTokenValue(m.subInvoiceIds, _usdPerToken(_paymentToken), _tokenDecimals(_paymentToken));
    }

    /// @notice Converts a USD amount (8 decimals) to token units, rounding up in the seller's favour.
    function _toTokenValue(uint256 _usdAmount, uint8 _decimals, uint256 _tokenUsdPrice)
        internal
        pure
        returns (uint256 tokenValue)
    {
        tokenValue = _usdAmount.mulDivUp(10 ** _decimals, _tokenUsdPrice);
    }

    /// @notice Sum of each non-canceled sub-invoice's token value, matching what {_paySubInvoices} charges.
    function _metaTokenValue(uint216[] storage _subInvoiceIds, uint256 _tokenUsdPrice, uint8 _decimals)
        internal
        view
        returns (uint256 tokenValue)
    {
        uint256 length = _subInvoiceIds.length;
        for (uint256 j = 0; j < length; j++) {
            Invoice storage i = invoices[_subInvoiceIds[j]];
            if (i.state != CANCELED) tokenValue += _toTokenValue(i.price, _decimals, _tokenUsdPrice);
        }
    }

    /// @notice Decimals of `_paymentToken`; native ETH uses {DEFAULT_DECIMAL}.
    function _tokenDecimals(address _paymentToken) internal view returns (uint8 decimals) {
        decimals = _paymentToken == address(0) ? DEFAULT_DECIMAL : _getDecimals(_paymentToken);
    }

    /**
     * @notice Fetches a payment token's USD price from the OracleManager.
     * @dev The OracleManager checks sequencer uptime, round completeness and feed freshness.
     * @param _paymentToken The token address (address(0) for native ETH).
     * @return The token's USD price with 8 decimals.
     */
    function _usdPerToken(address _paymentToken) internal view returns (uint256) {
        return ORACLE.getUsdPerToken(_paymentToken);
    }

    /**
     * @notice Shared base for all invoice payment paths.
     * @dev Native escrows are funded from this contract's balance, so the caller must have checked that
     *      `msg.value` covers `_tokenPrice`. ERC20 payments are pulled from the caller via safeTransferFrom.
     * @param _i The stored invoice to update after the external token transfer.
     * @param _invoiceId The ID of the invoice being paid.
     * @param _paymentToken The token address (address(0) for native ETH).
     * @param _tokenPrice The oracle-converted price in the payment token's units.
     * @param _feeReceiver The authorized fee receiver recorded on the invoice.
     * @return amountPaid The amount escrowed, equal to `_tokenPrice`.
     */
    function _pay(
        Invoice storage _i,
        uint216 _invoiceId,
        address _paymentToken,
        uint256 _tokenPrice,
        address _feeReceiver
    ) internal returns (uint256 amountPaid) {
        if (block.timestamp > _i.expiresAt) revert InvoiceExpired();
        if (msg.sender == _i.seller) revert BuyerCannotBeSeller();
        if (_i.state != CREATED) revert InvalidInvoiceState();

        address seller = _i.seller;
        uint40 releaseAt = _i.releaseAt;
        uint32 holdPeriod = _i.holdPeriod;
        uint256 nativeValue = _paymentToken == address(0) ? _tokenPrice : 0;
        address escrowAddress = _create(
            EscrowCreationParams({
                seller: seller,
                buyer: msg.sender,
                invoiceId: _invoiceId,
                value: nativeValue,
                paymentToken: _paymentToken
            })
        );

        if (_paymentToken != address(0)) {
            _paymentToken.safeTransferFrom(msg.sender, escrowAddress, _tokenPrice);
        }

        if (releaseAt == 0) {
            releaseAt = (block.timestamp + holdPeriod).toUint40();
        }

        _i.buyer = msg.sender;
        _i.state = PAID;
        _i.escrow = escrowAddress;
        _i.paidAt = (block.timestamp).toUint40();
        _i.balance = _tokenPrice;
        _i.amountPaid = _tokenPrice;
        _i.paymentToken = _paymentToken;
        _i.feeReceiver = _feeReceiver;
        _i.releaseAt = releaseAt;

        emit InvoicePaid(_invoiceId, msg.sender, _paymentToken, escrowAddress, _tokenPrice, releaseAt, _feeReceiver);
        return _tokenPrice;
    }

    /**
     * @notice Iterates sub-invoices and pays each one that is still in the CREATED state.
     * @dev Computes each sub-invoice's token price from a single cached oracle price to avoid
     *      multiple Chainlink calls and to ensure consistent rounding across the batch.
     * @param _subInvoiceIds The array of sub-invoice IDs to process.
     * @param _paymentToken The token address (address(0) for native ETH).
     * @param _tokenUsdPrice The oracle USD price per token unit (8 decimals), fetched once by the caller.
     * @param _decimals The token's decimal precision.
     * @param _feeReceivers The authorized fee receiver for each sub-invoice, index-aligned with `_subInvoiceIds`.
     * @return amountPaid Total token amount paid across all processed sub-invoices.
     */
    function _paySubInvoices(
        uint216[] storage _subInvoiceIds,
        address _paymentToken,
        uint256 _tokenUsdPrice,
        uint8 _decimals,
        address[] calldata _feeReceivers
    ) internal returns (uint256 amountPaid) {
        uint256 length = _subInvoiceIds.length;
        for (uint256 j = 0; j < length; j++) {
            uint216 subInvoiceId = _subInvoiceIds[j];
            Invoice storage i = invoices[subInvoiceId];
            if (i.state == CREATED) {
                if (!allowedPaymentTokens[subInvoiceId][_paymentToken]) {
                    revert PaymentTokenNotAllowed(subInvoiceId, _paymentToken);
                }

                uint256 price = _toTokenValue(i.price, _decimals, _tokenUsdPrice);
                amountPaid += _pay(i, subInvoiceId, _paymentToken, price, _feeReceivers[j]);
            }
        }
    }

    /**
     * @notice Creates a new invoice and stores it in contract state.
     * @param _nonce The unique ID to assign to the new invoice.
     * @param _metaInvoiceId The associated meta-invoice ID, or 0 for standalone invoices.
     * @param _param The parameters required to create the invoice.
     * @return invoiceId `keccak256(_param.invoiceId)` truncated to 216 bits.
     */
    function _createInvoice(uint216 _nonce, uint216 _metaInvoiceId, InvoiceCreationParam calldata _param)
        internal
        returns (uint216 invoiceId)
    {
        if (_param.seller == address(0)) revert InvalidSeller();
        if (_param.price == 0) revert PriceCannotBeZero();
        if (_param.price < DEFAULT_MINIMUM_INVOICE_PRICE) revert PriceIsTooLow();
        if (_param.holdPeriod == 0) revert HoldPeriodCanNotBeZero();
        if (_param.paymentTokens.length == 0) revert NoPaymentTokens();

        Invoice memory i;
        i.seller = _param.seller;
        i.price = _param.price;
        i.createdAt = (block.timestamp).toUint40();
        i.metaInvoiceId = _metaInvoiceId;
        i.state = CREATED;
        i.invoiceNonce = _nonce;
        i.holdPeriod = _param.holdPeriod;
        i.feeRate = uint256(PP_STORAGE.FEE_RATE()).toUint16();
        i.expiresAt = (PP_STORAGE.DEFAULT_PAYMENT_VALIDITY_PERIOD() + block.timestamp).toUint40();

        invoiceId = (uint256(keccak256(abi.encode(_param.invoiceId))) & ((1 << 216) - 1)).toUint216();

        if (invoices[invoiceId].createdAt != 0) revert InvoiceAlreadyExists();

        invoices[invoiceId] = i;

        for (uint256 j = 0; j < _param.paymentTokens.length; j++) {
            if (!ORACLE.isSupportedToken(_param.paymentTokens[j])) revert UnsupportedToken();
            allowedPaymentTokens[invoiceId][_param.paymentTokens[j]] = true;
        }

        emit InvoiceCreated(
            invoiceId,
            i.seller,
            i.metaInvoiceId,
            _param.invoiceId,
            i.invoiceNonce,
            i.price,
            i.expiresAt,
            i.holdPeriod,
            i.feeRate
        );
        emit PaymentTokensRegistered(invoiceId, _param.paymentTokens);
        return invoiceId;
    }

    /**
     * @notice Calculates a portion of an amount using basis points.
     * @param _amount The base amount to apply the percentage to.
     * @param _basisPoints The percentage value in basis points (1 BPS = 0.01%).
     * @return value The resulting value after applying basis points.
     */
    function _applyBasisPoints(uint256 _amount, uint256 _basisPoints) internal pure returns (uint256 value) {
        value = (_amount * _basisPoints) / BASIS_POINTS;
    }

    /**
     * @notice Whether an invoice in `_state` can be released to its seller.
     * @param _state The invoice state.
     * @return releasable True for PAID and for disputes that ended without a payout.
     */
    function _isReleasable(uint8 _state) internal pure returns (bool releasable) {
        return _state == PAID || _state == DISPUTE_RESOLVED || _state == DISPUTE_DISMISSED || _state == DISPUTE_EXPIRED;
    }

    /**
     * @notice Distributes the remaining invoice balance between the seller and the buyer.
     * @dev Transfers the buyer's refund (if any) and the seller's payout based on the given share.
     * @param _i The invoice containing payment and escrow details.
     * @param _sellerShare The portion of the invoice balance (in basis points) to be sent to the seller.
     * @return sellerReceivingValue The net amount sent to the seller, after fees.
     * @return buyerReceivingValue The amount refunded to the buyer (zero if sellerShare == 10000).
     * @return fee The platform fee deducted from the seller's share and sent to the fee receiver.
     */
    function _distributeFunds(Invoice memory _i, uint256 _sellerShare)
        internal
        returns (uint256 sellerReceivingValue, uint256 buyerReceivingValue, uint256 fee)
    {
        if (_sellerShare != BASIS_POINTS) {
            buyerReceivingValue = _applyBasisPoints(_i.balance, BASIS_POINTS - _sellerShare);

            if (!IEscrow(_i.escrow).withdraw(_i.paymentToken, _i.buyer, buyerReceivingValue)) {
                revert EscrowWithdrawFailed();
            }
        }

        sellerReceivingValue = _i.balance - buyerReceivingValue;
        if (sellerReceivingValue != 0) {
            (sellerReceivingValue, fee) = _processSellerPayout(_i, sellerReceivingValue, true);
        }
    }

    /**
     * @notice Distributes the seller's payout from the escrow, applying platform fees.
     * @param _i The invoice data containing escrow and recipient info.
     * @param _sellerReceivingValue The gross amount owed to the seller before fees.
     * @param _revertOnFail If true, reverts on a failed transfer. If false, the failure is ignored.
     * @return sellerNetAmount The amount the seller receives after fees are deducted.
     * @return fee The platform fee deducted and sent to the fee receiver.
     */
    function _processSellerPayout(Invoice memory _i, uint256 _sellerReceivingValue, bool _revertOnFail)
        internal
        returns (uint256 sellerNetAmount, uint256 fee)
    {
        fee = _applyBasisPoints(_sellerReceivingValue, _i.feeRate);
        sellerNetAmount = _sellerReceivingValue - fee;

        if (!IEscrow(_i.escrow).withdraw(_i.paymentToken, _i.seller, sellerNetAmount)) {
            if (_revertOnFail) revert EscrowWithdrawFailed();
        }

        if (!_payFee(_i.escrow, _i.paymentToken, _feeReceiverFor(_i.feeReceiver), fee)) {
            if (_revertOnFail) revert EscrowWithdrawFailed();
        }
    }

    /**
     * @notice Reverts unless every fee receiver in a meta-invoice payment was authorized by the fee signer.
     * @dev One signature covers the whole array, so the receivers must be supplied in the same order as
     *      the meta-invoice's sub-invoice IDs and the count must match exactly.
     * @param _metaInvoiceId The meta-invoice being paid.
     * @param _subInvoiceCount How many sub-invoices the meta-invoice holds.
     * @param _feeReceivers The fee receivers supplied by the caller.
     * @param _data The fee signer's ECDSA signature over the authorization digest.
     */
    function _validateMetaFeeAuthorization(
        uint216 _metaInvoiceId,
        uint256 _subInvoiceCount,
        address[] calldata _feeReceivers,
        bytes memory _data
    ) internal view {
        if (_feeReceivers.length != _subInvoiceCount) {
            revert FeeReceiverCountMismatch(_feeReceivers.length, _subInvoiceCount);
        }

        for (uint256 j = 0; j < _feeReceivers.length; j++) {
            if (_feeReceivers[j] == address(0)) revert InvalidFeeReceiver();
        }

        if (!FeeAuthorizationLib.isAuthorized(PP_STORAGE.getFeeSigner(), _metaInvoiceId, _feeReceivers, _data)) {
            revert InvalidFeeAuthorization();
        }
    }

    function _validateFeeAuthorization(uint216 _invoiceId, address _feeReceiver, bytes memory _data) internal view {
        if (_feeReceiver == address(0)) revert InvalidFeeReceiver();
        if (!FeeAuthorizationLib.isAuthorized(PP_STORAGE.getFeeSigner(), _invoiceId, _feeReceiver, _data)) {
            revert InvalidFeeAuthorization();
        }
    }

    /**
     * @notice Resolves the address that should receive an invoice's platform fee.
     * @dev Every payment path records a non-zero receiver, so the `FEE_RECEIVER` fallback is defensive.
     * @param _feeReceiver The fee receiver stored on the invoice; zero when it has none.
     * @return feeReceiver The address to send the fee to.
     */
    function _feeReceiverFor(address _feeReceiver) internal view returns (address feeReceiver) {
        return _feeReceiver == address(0) ? PP_STORAGE.FEE_RECEIVER() : _feeReceiver;
    }

    /**
     * @notice Computes a deterministic meta-invoice ID.
     * @dev Hashes the sub-invoice nonce range, the meta-invoice nonce and this contract's address.
     * @param _lower The first sub-invoice nonce in the group.
     * @param _upper The last sub-invoice nonce in the group.
     * @param _salt The meta-invoice nonce.
     * @return metaInvoiceId The hash truncated to 216 bits.
     */
    function _computeMetaInvoiceId(uint256 _lower, uint256 _upper, uint256 _salt)
        internal
        view
        returns (uint216 metaInvoiceId)
    {
        metaInvoiceId =
            (uint256(keccak256(abi.encode(_lower, _upper, _salt, address(this)))) & ((1 << 216) - 1)).toUint216();
    }

    /**
     * @notice Returns the decimal precision of an ERC20 token by calling its `decimals()` function.
     * @dev Falls back to `DEFAULT_DECIMAL` (18) if the call fails or the token does not implement `decimals()`.
     * @param _token The address of the ERC20 token.
     * @return tokenDecimals The number of decimals the token uses.
     */
    function _getDecimals(address _token) internal view returns (uint8 tokenDecimals) {
        (bool ok, bytes memory data) = _token.staticcall(abi.encodeWithSignature("decimals()"));

        if (ok && data.length > 0) {
            return abi.decode(data, (uint8));
        }

        return DEFAULT_DECIMAL;
    }

    /**
     * @notice Returns the part of a native payment that was not applied to the invoice(s).
     * @param _amountSent The native amount the caller sent.
     * @param _amountPaid The amount actually applied.
     */
    function _refundExtra(uint256 _amountSent, uint256 _amountPaid) internal {
        uint256 refundableAmount = _amountSent - _amountPaid;
        if (refundableAmount > 0) (msg.sender).safeTransferETH(refundableAmount);
    }

    /**
     * @notice Returns the owner of the PaymentProcessorStorage contract.
     * @dev This helper reads the owner directly from the linked PaymentProcessorStorage instance.
     * @return ownerAddress The address that currently owns the PaymentProcessorStorage contract.
     */
    function _owner() internal view returns (address ownerAddress) {
        ownerAddress = PaymentProcessorStorage(address(PP_STORAGE)).owner();
    }

    /**
     * @notice Ensures that the caller is the owner of the PaymentProcessorStorage contract.
     * @dev Reverts with `NotAuthorized` if `msg.sender` is not the storage owner.
     */
    function _onlyOwner() internal view {
        if (msg.sender != _owner()) revert NotAuthorized();
    }

    /// @dev Reverts with ContractPaused while the storage contract reports a pause.
    function _whenNotPaused() internal view {
        if (PP_STORAGE.isPaused()) revert ContractPaused();
    }

    /**
     * @notice Ensures that the caller is the registered Intermediated Platforms Operator.
     * @dev Reverts with `NotAuthorized` if `msg.sender` is not equal to
     *      the Intermediated Platforms Operator address stored in `PP_STORAGE`.
     */
    function _onlyIntermediatedPlatformsOperator() internal view {
        if (msg.sender != PP_STORAGE.getIntermediatedPlatformsOperator()) revert NotAuthorized();
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getInvoice(uint216 _invoiceId) external view returns (Invoice memory i) {
        return invoices[_invoiceId];
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function isPaymentTokenAllowed(uint216 _invoiceId, address _paymentToken) external view returns (bool allowed) {
        return allowedPaymentTokens[_invoiceId][_paymentToken];
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getMetaInvoice(uint216 _metaInvoiceId) public view returns (MetaInvoice memory m) {
        return metaInvoices[_metaInvoiceId];
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function totalUniqueInvoiceCreated() external view returns (uint216 totalInvoices) {
        return nextInvoiceNonce - 1;
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function totalMetaInvoiceCreated() external view returns (uint216 totalMetaInvoices) {
        return nextMetaInvoiceNonce - 1;
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getNextInvoiceNonce() external view returns (uint216 nextInvoiceNonceValue) {
        return nextInvoiceNonce;
    }

    /// @inheritdoc IIntermediatedPaymentProcessor
    function getNextMetaInvoiceNonce() external view returns (uint216 nextMetaInvoiceId) {
        return nextMetaInvoiceNonce;
    }
}
