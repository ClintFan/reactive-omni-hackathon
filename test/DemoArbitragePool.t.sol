// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {DemoArbitragePool, DemoQuoteMath} from "../src/DemoArbitragePool.sol";
import {TestVm} from "./SepoliaTransferMonitor.t.sol";

contract DemoArbitragePoolTest {
    TestVm private constant CHEATS = TestVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant ASSET = 1000e6;
    uint256 private constant QUOTE = 100_000e6;
    DemoArbitragePool private pool;

    function setUp() public {
        pool = new DemoArbitragePool(ASSET, QUOTE);
        pool.fund(address(this), 10e6, 1000e6);
    }

    function testBuyEmitsFinalReservesAndDebitsOnlyTheTrader() public {
        uint256 cost = 100_401_305;
        CHEATS.expectEmit(true, true, false, true, address(pool));
        emit DemoArbitragePool.Swap(address(this), true, 1e6, cost, ASSET - 1e6, QUOTE + cost, block.timestamp);
        require(pool.buy(1e6, cost) == cost, "buy cost");
        require(pool.quoteBalance(address(this)) == 1000e6 - cost && pool.assetBalance(address(this)) == 11e6);
        require(pool.assetReserve() * pool.quoteReserve() >= ASSET * QUOTE, "pool invariant decreased");
    }

    function testSellEmitsFinalReservesAndCreditsOnlyTheTrader() public {
        uint256 proceeds = 99_600_698;
        CHEATS.expectEmit(true, true, false, true, address(pool));
        emit DemoArbitragePool.Swap(address(this), false, 1e6, proceeds, ASSET + 1e6, QUOTE - proceeds, block.timestamp);
        require(pool.sell(1e6, proceeds) == proceeds, "sell proceeds");
        require(pool.quoteBalance(address(this)) == 1000e6 + proceeds && pool.assetBalance(address(this)) == 9e6);
        require(pool.assetReserve() * pool.quoteReserve() >= ASSET * QUOTE, "pool invariant decreased");
    }

    function testPriceMovingTradeMakesTheEarlierMaximumFail() public {
        uint256 oldCost = DemoQuoteMath.buyCost(ASSET, QUOTE, 1e6);
        pool.buy(1e6, oldCost);
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.Slippage.selector));
        pool.buy(1e6, oldCost);
        require(pool.assetReserve() == ASSET - 1e6 && pool.quoteReserve() == QUOTE + oldCost);
    }

    function testSellFloorRevertsBeforeSpendingInventory() public {
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.Slippage.selector));
        pool.sell(1e6, 99_600_699);
        require(pool.assetBalance(address(this)) == 10e6 && pool.assetReserve() == ASSET);
    }

    function testOnlyDeployerCanIssueInventoryAndTradersCannotSpendSomeoneElses() public {
        address otherTrader = address(0xb0b);
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.OnlyDeployer.selector));
        CHEATS.prank(otherTrader);
        pool.fund(otherTrader, 99e6, 99e6);

        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.InsufficientInventory.selector));
        CHEATS.prank(otherTrader);
        pool.buy(1e6, type(uint256).max);
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.InsufficientInventory.selector));
        CHEATS.prank(otherTrader);
        pool.sell(1e6, 0);
        require(pool.assetReserve() == ASSET && pool.quoteReserve() == QUOTE);
    }

    function testRejectsDrainingAReserveOrSellingForZero() public {
        CHEATS.expectRevert(abi.encodeWithSelector(DemoQuoteMath.InvalidQuote.selector));
        pool.buy(ASSET, type(uint256).max);
        DemoArbitragePool small = new DemoArbitragePool(1000, 1);
        small.fund(address(this), 1, 0);
        CHEATS.expectRevert(abi.encodeWithSelector(DemoArbitragePool.Slippage.selector));
        small.sell(1, 0);
    }
}
