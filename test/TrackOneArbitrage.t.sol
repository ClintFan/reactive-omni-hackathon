// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {DemoArbitragePool, DemoQuoteMath} from "../src/DemoArbitragePool.sol";
import {TrackOneArbitrage, ArbitrageLegReceiver} from "../src/TrackOneArbitrage.sol";
import {TestVm} from "./SepoliaTransferMonitor.t.sol";

interface ArbitrageTestVm is TestVm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
    function warp(uint256 timestamp) external;
}

contract ArbitrageSystemMock {
    ISystemContract.CallbackConfiguration_V_1_0[] private callbacks;
    uint256 public removed;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        ++removed;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata config) external {
        callbacks.push(config);
    }

    function count() external view returns (uint256) {
        return callbacks.length;
    }

    function at(uint256 index) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) {
        return callbacks[index];
    }
}

contract TrackOneArbitrageTest {
    ArbitrageTestVm private constant CHEATS = ArbitrageTestVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    ArbitrageSystemMock private constant SYSTEM = ArbitrageSystemMock(0x8888888888888888888888888888888888888888);
    address private constant PROXY = address(0xc1);
    uint256 private constant BASE = 84532;
    uint256 private constant UNI = 1301;
    uint256 private constant SIZE = 1e6;
    uint256 private constant FEE = 1e6;
    uint256 private constant MIN_NET = 2e6;
    uint256 private constant AGE = 300;
    DemoArbitragePool private base;
    DemoArbitragePool private uni;
    ArbitrageLegReceiver private baseReceiver;
    ArbitrageLegReceiver private uniReceiver;
    TrackOneArbitrage private strategy;

    function setUp() public {
        CHEATS.warp(1_000);
        CHEATS.etch(address(SYSTEM), address(new ArbitrageSystemMock()).code);
        base = new DemoArbitragePool(1000e6, 100000e6);
        uni = new DemoArbitragePool(1000e6, 100000e6);
        strategy = new TrackOneArbitrage(address(base), address(uni), SIZE, FEE, MIN_NET, AGE);
        baseReceiver = new ArbitrageLegReceiver(PROXY, address(strategy), address(base));
        uniReceiver = new ArbitrageLegReceiver(PROXY, address(strategy), address(uni));
        strategy.activate(address(baseReceiver), address(uniReceiver));
        base.fund(address(this), 200e6, 20000e6);
        uni.fund(address(this), 200e6, 20000e6);
        base.fund(address(baseReceiver), 10e6, 1000e6);
        uni.fund(address(uniReceiver), 10e6, 1000e6);
    }

    /// @dev Captures a real pool event. Chain delivery, transaction hash, and log position are test fixtures.
    function _swap(DemoArbitragePool pool, uint256 qty, uint256 logIndex)
        private
        returns (IReactive.LogRecord memory r)
    {
        CHEATS.recordLogs();
        pool.buy(qty, type(uint256).max);
        ArbitrageTestVm.Log[] memory events = CHEATS.getRecordedLogs();
        require(events.length == 1, "expected one pool swap");
        r.chainId = pool == base ? BASE : UNI;
        r.contractAddress = events[0].emitter;
        r.topic0 = uint256(events[0].topics[0]);
        r.topic1 = uint256(events[0].topics[1]);
        r.topic2 = uint256(events[0].topics[2]);
        r.data = events[0].data;
        r.opCode = events[0].topics.length;
        r.blockNumber = 55;
        r.logIndex = logIndex;
        r.txHash = uint256(keccak256(abi.encode(r.chainId, logIndex)));
    }

    function _observe(IReactive.LogRecord memory r) private {
        CHEATS.prank(address(SYSTEM));
        strategy.react(r);
    }

    function _opportunity() private returns (bytes32 id) {
        _observe(_swap(base, 1e6, 1));
        IReactive.LogRecord memory trigger = _swap(uni, 100e6, 2);
        _observe(trigger);
        id = keccak256(abi.encode(block.chainid, address(strategy), UNI, trigger.txHash, trigger.logIndex));
        require(
            strategy.opportunityId() == id && SYSTEM.count() == 2 && SYSTEM.removed() == 2,
            "correlation or request count"
        );
        _observe(trigger);
        require(SYSTEM.count() == 2, "duplicate callback requests");
    }

    // Simulate Omni's first-parameter substitution and forward the original request payload as the proxy.
    function deliverCallback(uint256 index) external {
        ISystemContract.CallbackConfiguration_V_1_0 memory config = SYSTEM.at(index);
        address sender = address(strategy);
        bytes memory payload = config.payload;
        assembly ("memory-safe") {
            mstore(add(payload, 36), sender)
        }
        CHEATS.prank(PROXY);
        (bool success, bytes memory reason) = config.recipient.call(payload);
        if (!success) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }

    function testSourceSwapRequestsAndSettlesBothLegs() public {
        bytes32 id = _opportunity();
        ISystemContract.CallbackConfiguration_V_1_0 memory buy = SYSTEM.at(0);
        ISystemContract.CallbackConfiguration_V_1_0 memory sell = SYSTEM.at(1);
        require(buy.chainId == BASE && buy.recipient == address(baseReceiver), "wrong buy destination");
        require(sell.chainId == UNI && sell.recipient == address(uniReceiver), "wrong sell destination");
        uint256 cost = DemoQuoteMath.buyCost(base.assetReserve(), base.quoteReserve(), SIZE);
        uint256 proceeds = DemoQuoteMath.sellProceeds(uni.assetReserve(), uni.quoteReserve(), SIZE);
        require(
            keccak256(buy.payload)
                == keccak256(
                    abi.encodeCall(
                        ArbitrageLegReceiver.executeLeg, (address(0), id, true, SIZE, cost, block.timestamp + AGE)
                    )
                ),
            "buy calldata"
        );
        require(
            keccak256(sell.payload)
                == keccak256(
                    abi.encodeCall(
                        ArbitrageLegReceiver.executeLeg, (address(0), id, false, SIZE, proceeds, block.timestamp + AGE)
                    )
                ),
            "sell calldata"
        );
        this.deliverCallback(0);
        this.deliverCallback(1);
        this.deliverCallback(1);
        // Apply the same competing order at the same simulated time as in the delayed case.
        CHEATS.warp(block.timestamp + 5);
        uni.sell(100e6, 0);
        require(baseReceiver.settled(id) && uniReceiver.settled(id), "pair did not settle");
        require(
            base.quoteBalance(address(baseReceiver)) == 1000e6 - cost
                && base.assetBalance(address(baseReceiver)) == 11e6,
            "buy inventory"
        );
        require(
            uni.quoteBalance(address(uniReceiver)) == 1000e6 + proceeds
                && uni.assetBalance(address(uniReceiver)) == 9e6,
            "sell inventory"
        );
        require(proceeds - cost - FEE > MIN_NET, "unprofitable signal");
    }

    function testMarketMoveLeavesOnlyOneLegSettled() public {
        bytes32 id = _opportunity();
        this.deliverCallback(0);
        CHEATS.warp(block.timestamp + 5);
        uni.sell(100e6, 0);
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.Slippage.selector));
        this.deliverCallback(1);
        require(baseReceiver.settled(id) && !uniReceiver.settled(id), "partial outcome");
        require(
            base.assetBalance(address(baseReceiver)) == 11e6 && uni.assetBalance(address(uniReceiver)) == 10e6,
            "residual inventory"
        );
    }

    function testDeadlineGuardsDeliveryOnDestination() public {
        bytes32 id = _opportunity();
        CHEATS.warp(block.timestamp + AGE + 1);
        CHEATS.expectRevert(abi.encodeWithSelector(ArbitrageLegReceiver.QuoteExpired.selector));
        this.deliverCallback(0);
        require(!baseReceiver.settled(id), "expired leg executed");
    }

    function testReverseDirectionAndFlatMarket() public {
        _observe(_swap(uni, 1e6, 1));
        _observe(_swap(base, 1e6, 1));
        require(SYSTEM.count() == 0, "flat market signaled");
        _observe(_swap(base, 100e6, 2));
        require(
            SYSTEM.count() == 2 && SYSTEM.at(0).chainId == UNI && SYSTEM.at(1).chainId == BASE,
            "wrong reverse direction"
        );
    }

    function testLateQuotesMalformedOriginsAndOwnTrades() public {
        IReactive.LogRecord memory onBase = _swap(base, 1e6, 3);
        _observe(onBase);
        CHEATS.warp(block.timestamp + AGE + 1);
        _observe(_swap(uni, 100e6, 1));
        require(SYSTEM.count() == 0, "stale quote used");
        IReactive.LogRecord memory update = _swap(base, 1e6, 2);
        _observe(update);
        update.logIndex = 4;
        update.topic1 = uint160(address(baseReceiver));
        _observe(update);
        update.topic1 = uint160(address(this));
        update.contractAddress = address(uni);
        _observe(update);
        update.contractAddress = address(base);
        bytes memory originalData = update.data;
        update.data = hex"01";
        _observe(update);
        update.data = abi.encode(uint256(1), uint256(1), base.assetReserve(), base.quoteReserve(), block.timestamp + 6);
        _observe(update);
        require(SYSTEM.count() == 0, "incorrect observation advanced quote");
        update.data = originalData;
        _observe(update);
        require(SYSTEM.count() == 2, "fresh quote did not restore signal");
    }

    function testRejectsUntrustedCalls() public {
        IReactive.LogRecord memory onBase = _swap(base, 1e6, 1);
        CHEATS.expectRevert(
            abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(SYSTEM))
        );
        strategy.react(onBase);
        CHEATS.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), PROXY));
        baseReceiver.executeLeg(address(strategy), bytes32(0), true, SIZE, 1, block.timestamp);
        CHEATS.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, address(this), address(strategy))
        );
        CHEATS.prank(PROXY);
        baseReceiver.executeLeg(address(this), bytes32(0), true, SIZE, 1, block.timestamp);
    }
}
