// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {DemoArbitragePool, DemoQuoteMath} from "./DemoArbitragePool.sol";

/// @notice Executes the authorized Lasna strategy's leg against a pre-funded test pool account.
contract ArbitrageLegReceiver is AbstractCallback {
    DemoArbitragePool public immutable pool;
    mapping(bytes32 => bool) public settled;

    error InvalidConfiguration();
    error QuoteExpired();

    event LegSettled(bytes32 indexed id, bool indexed boughtAsset, uint256 assetAmount, uint256 quoteAmount);

    constructor(address proxy, address reactive, address pool_)
        payable
        AbstractCallback(IPayable(payable(proxy)), reactive)
    {
        if (proxy == address(0) || reactive == address(0) || pool_.code.length == 0) {
            revert InvalidConfiguration();
        }
        pool = DemoArbitragePool(pool_);
    }

    function executeLeg(
        address reactiveSender,
        bytes32 id,
        bool buyAsset,
        uint256 assetAmount,
        uint256 quoteLimit,
        uint256 deadline
    ) external onlyServiceProvider onlyCallbackSender(reactiveSender) {
        if (settled[id]) return;
        if (block.timestamp > deadline) revert QuoteExpired();
        settled[id] = true;
        uint256 quoteAmount = buyAsset ? pool.buy(assetAmount, quoteLimit) : pool.sell(assetAmount, quoteLimit);
        emit LegSettled(id, buyAsset, assetAmount, quoteAmount);
    }
}

/// @notice Requests one pair of inventory-backed arbitrage legs from observed Base and Unichain Sepolia pool swaps.
contract TrackOneArbitrage is AbstractReactive {
    uint256 public constant BASE = 84532;
    uint256 public constant UNICHAIN = 1301;
    uint256 public constant MAX_FUTURE_SKEW = 5 seconds;
    uint256 private constant SWAP = uint256(keccak256("Swap(address,bool,uint256,uint256,uint256,uint256,uint256)"));
    uint64 private constant CALLBACK_GAS = 1_000_000;

    struct Quote {
        uint256 assetReserve;
        uint256 quoteReserve;
        uint256 observedAt;
        uint256 blockNumber;
        uint256 logIndex;
    }

    address public immutable deployer;
    address public immutable basePool;
    address public immutable uniPool;
    uint256 public immutable tradeSize;
    uint256 public immutable feeEstimate;
    uint256 public immutable minNetProfit;
    uint256 public immutable maxQuoteAge;

    mapping(uint256 => Quote) public quotes;
    mapping(uint256 => address) public receivers;
    bytes32 public opportunityId;

    error InvalidConfiguration();
    error ActivationDenied();

    event ArbitrageRequested(
        bytes32 indexed id,
        uint256 indexed triggerChain,
        bytes32 indexed sourceTx,
        uint256 sourceLogIndex,
        uint256 buyChain,
        uint256 sellChain,
        uint256 assetAmount,
        uint256 maxQuoteIn,
        uint256 minQuoteOut,
        uint256 estimatedNet,
        uint256 deadline
    );

    constructor(
        address basePool_,
        address uniPool_,
        uint256 tradeSize_,
        uint256 feeEstimate_,
        uint256 minNetProfit_,
        uint256 maxQuoteAge_
    ) payable {
        if (
            basePool_ == address(0) || uniPool_ == address(0) || tradeSize_ == 0 || tradeSize_ > type(uint112).max
                || maxQuoteAge_ == 0 || maxQuoteAge_ > type(uint64).max
        ) revert InvalidConfiguration();
        deployer = msg.sender;
        basePool = basePool_;
        uniPool = uniPool_;
        tradeSize = tradeSize_;
        feeEstimate = feeEstimate_;
        minNetProfit = minNetProfit_;
        maxQuoteAge = maxQuoteAge_;
    }

    function activate(address baseReceiver, address uniReceiver) external {
        if (msg.sender != deployer || receivers[BASE] != address(0)) revert ActivationDenied();
        if (
            baseReceiver == address(0) || uniReceiver == address(0) || baseReceiver == basePool
                || uniReceiver == uniPool
        ) {
            revert InvalidConfiguration();
        }
        receivers[BASE] = baseReceiver;
        receivers[UNICHAIN] = uniReceiver;
        SYSTEM.subscribe(BASE, basePool, SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(UNICHAIN, uniPool, SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function react(LogRecord calldata record) external override onlySystem {
        address receiver = receivers[record.chainId];
        if (receiver == address(0) || opportunityId != bytes32(0)) return;
        if (record.contractAddress != (record.chainId == BASE ? basePool : uniPool)) return;
        if (record.topic0 != SWAP || record.opCode != 3 || record.data.length != 160) return;
        if (record.topic1 > type(uint160).max || record.topic1 == uint160(receiver) || record.topic2 > 1) return;

        Quote storage previous = quotes[record.chainId];
        if (
            previous.observedAt != 0
                && (record.blockNumber < previous.blockNumber
                    || (record.blockNumber == previous.blockNumber && record.logIndex <= previous.logIndex))
        ) return;
        (,, uint256 asset, uint256 quote, uint256 observedAt) =
            abi.decode(record.data, (uint256, uint256, uint256, uint256, uint256));
        if (
            asset == 0 || asset > type(uint112).max || quote == 0 || quote > type(uint112).max || observedAt == 0
                || observedAt < previous.observedAt || observedAt > block.timestamp + MAX_FUTURE_SKEW
        ) return;
        quotes[record.chainId] = Quote(asset, quote, observedAt, record.blockNumber, record.logIndex);

        Quote memory base = quotes[BASE];
        Quote memory uni = quotes[UNICHAIN];
        if (!_fresh(base.observedAt) || !_fresh(uni.observedAt)) return;
        if (!_requestIfProfitable(record, BASE, UNICHAIN, base, uni)) {
            _requestIfProfitable(record, UNICHAIN, BASE, uni, base);
        }
    }

    function _fresh(uint256 observedAt) private view returns (bool) {
        return observedAt != 0 && block.timestamp <= observedAt + maxQuoteAge;
    }

    function _requestIfProfitable(
        LogRecord calldata record,
        uint256 buyChain,
        uint256 sellChain,
        Quote memory buyPool,
        Quote memory sellPool
    ) private returns (bool) {
        if (tradeSize >= buyPool.assetReserve || sellPool.assetReserve + tradeSize > type(uint112).max) return false;
        uint256 maxIn = DemoQuoteMath.buyCost(buyPool.assetReserve, buyPool.quoteReserve, tradeSize);
        if (maxIn > type(uint112).max - buyPool.quoteReserve) return false;
        uint256 minOut = DemoQuoteMath.sellProceeds(sellPool.assetReserve, sellPool.quoteReserve, tradeSize);
        if (minOut <= maxIn || minOut - maxIn <= feeEstimate) return false;
        uint256 net = minOut - maxIn - feeEstimate;
        if (net <= minNetProfit) return false;

        bytes32 id = keccak256(abi.encode(block.chainid, address(this), record.chainId, record.txHash, record.logIndex));
        uint256 deadline =
            (buyPool.observedAt < sellPool.observedAt ? buyPool.observedAt : sellPool.observedAt) + maxQuoteAge;
        opportunityId = id;
        _requestLeg(buyChain, id, true, maxIn, deadline);
        _requestLeg(sellChain, id, false, minOut, deadline);
        SYSTEM.unsubscribe(BASE, basePool, SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.unsubscribe(UNICHAIN, uniPool, SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit ArbitrageRequested(
            id,
            record.chainId,
            bytes32(record.txHash),
            record.logIndex,
            buyChain,
            sellChain,
            tradeSize,
            maxIn,
            minOut,
            net,
            deadline
        );
        return true;
    }

    function _requestLeg(uint256 chain, bytes32 id, bool buyAsset, uint256 quoteLimit, uint256 deadline) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chain,
                recipient: receivers[chain],
                gasLimit: CALLBACK_GAS,
                payload: abi.encodeCall(
                    ArbitrageLegReceiver.executeLeg, (address(0), id, buyAsset, tradeSize, quoteLimit, deadline)
                )
            })
        );
    }
}
