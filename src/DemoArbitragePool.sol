// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

library DemoQuoteMath {
    uint256 internal constant MAX_RESERVE = type(uint112).max;

    error InvalidQuote();

    function validateReserves(uint256 assetReserve, uint256 quoteReserve) internal pure {
        if (assetReserve == 0 || quoteReserve == 0 || assetReserve > MAX_RESERVE || quoteReserve > MAX_RESERVE) {
            revert InvalidQuote();
        }
    }

    /// @dev Exact asset output. Round the quote payment up, including a 30 bps fee on the input.
    function buyCost(uint256 assetReserve, uint256 quoteReserve, uint256 assetOut) internal pure returns (uint256) {
        validateReserves(assetReserve, quoteReserve);
        if (assetOut == 0 || assetOut >= assetReserve) revert InvalidQuote();
        uint256 numerator = quoteReserve * assetOut * 1000;
        uint256 denominator = (assetReserve - assetOut) * 997;
        return (numerator - 1) / denominator + 1;
    }

    /// @dev Exact asset input. Round the quote proceeds down, retaining the input fee in the pool.
    function sellProceeds(uint256 assetReserve, uint256 quoteReserve, uint256 assetIn) internal pure returns (uint256) {
        validateReserves(assetReserve, quoteReserve);
        if (assetIn == 0 || assetIn > MAX_RESERVE) revert InvalidQuote();
        uint256 afterFee = assetIn * 997;
        return (quoteReserve * afterFee) / (assetReserve * 1000 + afterFee);
    }
}

/// @notice A testnet constant-product pool with two internal, six-decimal test units.
/// @dev The deployer issues test inventory with fund(). Traders spend their own balances.
contract DemoArbitragePool {
    address public immutable deployer = msg.sender;
    uint256 public assetReserve;
    uint256 public quoteReserve;
    mapping(address => uint256) public assetBalance;
    mapping(address => uint256) public quoteBalance;

    event Funded(address indexed account, uint256 assetAmount, uint256 quoteAmount);
    event Swap(
        address indexed trader,
        bool indexed boughtAsset,
        uint256 assetAmount,
        uint256 quoteAmount,
        uint256 assetReserve,
        uint256 quoteReserve,
        uint256 observedAt
    );

    error OnlyDeployer();
    error InvalidAccount();
    error Slippage();
    error InsufficientInventory();

    constructor(uint256 initialAssetReserve, uint256 initialQuoteReserve) {
        DemoQuoteMath.validateReserves(initialAssetReserve, initialQuoteReserve);
        assetReserve = initialAssetReserve;
        quoteReserve = initialQuoteReserve;
    }

    function fund(address account, uint256 assetAmount, uint256 quoteAmount) external {
        if (msg.sender != deployer) revert OnlyDeployer();
        if (account == address(0)) revert InvalidAccount();
        assetBalance[account] += assetAmount;
        quoteBalance[account] += quoteAmount;
        emit Funded(account, assetAmount, quoteAmount);
    }

    function buy(uint256 assetOut, uint256 maxQuoteIn) external returns (uint256 quoteIn) {
        quoteIn = DemoQuoteMath.buyCost(assetReserve, quoteReserve, assetOut);
        if (quoteIn > maxQuoteIn) revert Slippage();
        if (quoteIn > quoteBalance[msg.sender]) revert InsufficientInventory();
        uint256 newQuoteReserve = quoteReserve + quoteIn;
        DemoQuoteMath.validateReserves(assetReserve - assetOut, newQuoteReserve);

        quoteReserve = newQuoteReserve;
        assetReserve -= assetOut;
        quoteBalance[msg.sender] -= quoteIn;
        assetBalance[msg.sender] += assetOut;
        emit Swap(msg.sender, true, assetOut, quoteIn, assetReserve, quoteReserve, block.timestamp);
    }

    function sell(uint256 assetIn, uint256 minQuoteOut) external returns (uint256 quoteOut) {
        quoteOut = DemoQuoteMath.sellProceeds(assetReserve, quoteReserve, assetIn);
        if (quoteOut == 0 || quoteOut < minQuoteOut) revert Slippage();
        if (assetIn > assetBalance[msg.sender]) revert InsufficientInventory();
        uint256 newAssetReserve = assetReserve + assetIn;
        DemoQuoteMath.validateReserves(newAssetReserve, quoteReserve - quoteOut);

        assetReserve = newAssetReserve;
        quoteReserve -= quoteOut;
        assetBalance[msg.sender] -= assetIn;
        quoteBalance[msg.sender] += quoteOut;
        emit Swap(msg.sender, false, assetIn, quoteOut, assetReserve, quoteReserve, block.timestamp);
    }
}
