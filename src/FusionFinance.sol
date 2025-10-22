// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal ERC20 interface.
interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function decimals() external view returns (uint8);
}

/// @notice Chainlink AggregatorV3 interface (price feeds).
interface AggregatorV3Interface {
  function latestRoundData()
    external
    view
    returns (
      uint80 roundId,
      int256 answer,
      uint256 startedAt,
      uint256 updatedAt,
      uint80 answeredInRound
    );
  function decimals() external view returns (uint8);
}

/**
 * @title FusionFinance
 * @notice
 *  - User approves this contract to spend their ERC20s.
 *  - For each token in the list, if the *entire* balance value < thresholdUSD (e.g., $1),
 *    transfer that balance from user -> treasury (your custody wallet).
 *  - Then pay the user USDC from the contract reserve equal to total USD collected minus protocol fee.
 *  - Protocol fee is charged in ETH (Arbitrum gas token) and must be sent as msg.value.
 *
 * Pricing:
 *  - Per-token USD value from Chainlink token/USD feed.
 *  - ETH/USD feed converts fee (USD) -> ETH.
 *
 * IMPORTANT:
 *  - This contract does NOT swap; it only moves tokens to treasury and pays USDC from pre-funded reserve.
 *  - Tokens without a configured feed are skipped.
 */
contract FusionFinance {
    // --- Events ---
    event FeedSet(address indexed token, address indexed feed);
    event ThresholdSet(uint256 thresholdUSD6);
    event FeeSet(uint16 feeBps, address feeRecipient);
    event TreasurySet(address treasury);
    event Swept(address indexed user, address indexed token, uint256 tokenAmount, uint256 usdValue6);
    event Payout(address indexed user, uint256 usdcPaid6, uint256 feeUsd6, uint256 feeEthWei);

    // --- Admin/immutable ---
    address public immutable usdc;        // USDC (6 decimals)
    address public owner;
    address public treasury;              // collected junk destination

    // token -> token/USD feed
    mapping(address => address) public tokenUsdFeeds;
    // ETH/USD feed (for USD->ETH conversion)
    address public ethUsdFeed;

    // $1.00 in 6 decimals (USDC scale)
    uint256 public thresholdUSD6 = 1_000_000;

    // Protocol fee in basis points (bps). 100 = 1%.
    uint16  public feeBps = 100;
    address public feeRecipient;

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    constructor(address _usdc, address _treasury, address _ethUsdFeed, address _feeRecipient) {
        require(_usdc != address(0) && _treasury != address(0) && _ethUsdFeed != address(0) && _feeRecipient != address(0), "bad addr");
        usdc = _usdc;
        owner = msg.sender;
        treasury = _treasury;
        ethUsdFeed = _ethUsdFeed;
        feeRecipient = _feeRecipient;
    }

    // --- Admin setters ---
    function setOwner(address n) external onlyOwner { require(n != address(0), "zero"); owner = n; }
    function setTreasury(address t) external onlyOwner { require(t != address(0), "zero"); treasury = t; emit TreasurySet(t); }
    function setThresholdUSD6(uint256 v) external onlyOwner { require(v > 0, "zero"); thresholdUSD6 = v; emit ThresholdSet(v); }
    function setFee(uint16 _feeBps, address _feeRecipient) external onlyOwner {
        require(_feeRecipient != address(0), "zero");
        require(_feeBps <= 2000, "fee too high"); // cap 20%
        feeBps = _feeBps;
        feeRecipient = _feeRecipient;
        emit FeeSet(_feeBps, _feeRecipient);
    }
    function setTokenFeed(address token, address feed) external onlyOwner {
        tokenUsdFeeds[token] = feed; emit FeedSet(token, feed);
    }
    function setEthUsdFeed(address feed) external onlyOwner { require(feed != address(0), "zero"); ethUsdFeed = feed; }

    // --- Pricing helpers ---
    function quoteTokenUsd6(address token, uint256 amount) public view returns (uint256 usd6) {
        address feed = tokenUsdFeeds[token];
        if (feed == address(0) || amount == 0) return 0;

        (, int256 price,, uint256 updatedAt,) = AggregatorV3Interface(feed).latestRoundData();
        if (price <= 0) return 0;
        // TODO: optionally check staleness, e.g. require(updatedAt > block.timestamp - N)

        uint8 tokenDec = _tryDecimals(token);
        uint8 priceDec = AggregatorV3Interface(feed).decimals(); // typically 8

        // Normalize token amount to 18d
        uint256 amt18 = tokenDec >= 18 ? amount / (10 ** (tokenDec - 18)) : amount * (10 ** (18 - tokenDec));
        // Price to 18d
        uint256 price18 = uint256(uint256(price)) * (10 ** (18 - priceDec));
        // USD 18d
        uint256 usd18 = (amt18 * price18) / 1e18;
        // 18d -> 6d
        usd6 = usd18 / 1e12;
    }

    function quoteUsd6ToEth(uint256 usd6) public view returns (uint256 weiAmount) {
        if (usd6 == 0) return 0;
        (, int256 ethUsd,,,) = AggregatorV3Interface(ethUsdFeed).latestRoundData();
        require(ethUsd > 0, "bad eth/usd");
        uint8 dec = AggregatorV3Interface(ethUsdFeed).decimals(); // usually 8
        uint256 usd18 = usd6 * 1e12;
        uint256 priceEth18 = uint256(uint256(ethUsd)) * (10 ** (18 - dec));
        weiAmount = (usd18 * 1e18) / priceEth18; // ETH = USD / (USD/ETH)
    }

    function quoteSweep(address user, address[] calldata tokens)
        external
        view
        returns (uint256 totalUsd6, uint256 feeUsd6, uint256 payoutUsd6, uint256 feeEthWei)
    {
        uint256 th = thresholdUSD6;
        uint16 fbps = feeBps;

        for (uint256 i = 0; i < tokens.length; i++) {
            address token = tokens[i];
            uint256 bal = IERC20(token).balanceOf(user);
            if (bal == 0) continue;
            uint256 usd6 = quoteTokenUsd6(token, bal);
            if (usd6 > 0 && usd6 < th) totalUsd6 += usd6;
        }
        feeUsd6 = (totalUsd6 * fbps) / 10_000;
        payoutUsd6 = totalUsd6 - feeUsd6;
        feeEthWei  = quoteUsd6ToEth(feeUsd6);
    }

    // --- Main action ---
    function sweep(address[] calldata tokens) external payable returns (uint256 paidUsd6, uint256 feeUsd6, uint256 feeEthWei) {
        address user = msg.sender;
        uint256 totalUsd6 = 0;
        uint256 th = thresholdUSD6;

        for (uint256 i = 0; i < tokens.length; i++) {
            address token = tokens[i];
            uint256 bal = IERC20(token).balanceOf(user);
            if (bal == 0) continue;

            uint256 usd6 = quoteTokenUsd6(token, bal);
            if (usd6 == 0 || usd6 >= th) continue;

            require(IERC20(token).allowance(user, address(this)) >= bal, "insufficient allowance");
            require(IERC20(token).transferFrom(user, treasury, bal), "transferFrom failed");

            totalUsd6 += usd6;
            emit Swept(user, token, bal, usd6);
        }

        if (totalUsd6 == 0) {
            if (msg.value > 0) _safeTransferETH(user, msg.value); // refund accidental ETH
            return (0, 0, 0);
        }

        feeUsd6 = (totalUsd6 * feeBps) / 10_000;
        uint256 payoutUsd6 = totalUsd6 - feeUsd6;
        feeEthWei = quoteUsd6ToEth(feeUsd6);

        require(msg.value >= feeEthWei, "fee ETH not covered");
        require(IERC20(usdc).balanceOf(address(this)) >= payoutUsd6, "insufficient USDC reserve");
        require(IERC20(usdc).transfer(user, payoutUsd6), "USDC transfer failed");

        if (feeEthWei > 0) _safeTransferETH(feeRecipient, feeEthWei);
        if (msg.value > feeEthWei) _safeTransferETH(user, msg.value - feeEthWei);

        emit Payout(user, payoutUsd6, feeUsd6, feeEthWei);
        return (payoutUsd6, feeUsd6, feeEthWei);
    }

    // --- Internals ---
    function _tryDecimals(address token) internal view returns (uint8 dec) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("decimals()"));
        if (ok && data.length >= 32) dec = abi.decode(data, (uint8));
        else dec = 18;
    }

    function _safeTransferETH(address to, uint256 value) internal {
        (bool s, ) = to.call{value: value}("");
        require(s, "eth transfer failed");
    }

    receive() external payable {}
}

