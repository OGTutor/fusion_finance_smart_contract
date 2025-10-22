// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {FusionFinance, IERC20, AggregatorV3Interface} from "../src/FusionFinance.sol";

/// ---- Simple ERC20 mock (implements IERC20 from FusionFinance.sol) ----
contract MockERC20 is IERC20 {
    string public name;
    string public symbol;
    uint8  private _decimals;

    mapping(address => uint256) public override balanceOf;
    mapping(address => mapping(address => uint256)) public override allowance;

    constructor(string memory n, string memory s, uint8 d) {
        name = n;
        symbol = s;
        _decimals = d;
    }

    function decimals() external view override returns (uint8) { return _decimals; }

    function mint(address to, uint256 amt) external { balanceOf[to] += amt; }

    function approve(address spender, uint256 amt) external returns (bool) {
        allowance[msg.sender][spender] = amt;
        return true;
    }

    function transfer(address to, uint256 value) external override returns (bool) {
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external override returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= value, "allow");
        allowance[from][msg.sender] = a - value;
        balanceOf[from] -= value;
        balanceOf[to] += value;
        return true;
    }
}

/// ---- Chainlink feed mock ----
contract MockFeed is AggregatorV3Interface {
    int256 public answer;
    uint256 public updatedAt;

    constructor(int256 _answer) { setAnswer(_answer); }

    function setAnswer(int256 a) public {
        answer = a;
        updatedAt = block.timestamp;
    }

    // implement the interface methods
    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (0, answer, updatedAt, updatedAt, 0);
    }

    function decimals() external pure override returns (uint8) {
        return 8;
    }
}

/// ---- Tests ----
contract FusionFinanceTest is Test {
    FusionFinance sweeper;
    MockERC20 usdc;
    MockERC20 junkA;
    MockERC20 junkB;
    MockFeed   feedJunkA;
    MockFeed   feedJunkB;
    MockFeed   feedEthUsd;

    address user = address(0xA11CE);
    address treasury = address(0xBEEF);
    address feeRecipient = address(0xFEE);

    function setUp() public {
        usdc  = new MockERC20("USD Coin", "USDC", 6);
        junkA = new MockERC20("JUNK-A", "JNKA", 18);
        junkB = new MockERC20("JUNK-B", "JNKB", 6);

        feedJunkA  = new MockFeed(50_000000);        // $0.50
        feedJunkB  = new MockFeed(1_000000);         // $0.01
        feedEthUsd = new MockFeed(3000_00000000);    // $3000 / ETH (8 decimals)

        sweeper = new FusionFinance(address(usdc), treasury, address(feedEthUsd), feeRecipient);
        sweeper.setTokenFeed(address(junkA), address(feedJunkA));
        sweeper.setTokenFeed(address(junkB), address(feedJunkB));

        // Reserve on contract
        usdc.mint(address(sweeper), 1_000_000_000); // 1,000 USDC (6d)

        // User balances
        junkA.mint(user, 1e18);          // $0.50 < $1  => sweep
        junkB.mint(user, 100_000000);    // $1.00 >= $1 => skip

        vm.prank(user); junkA.approve(address(sweeper), type(uint256).max);
        vm.prank(user); junkB.approve(address(sweeper), type(uint256).max);
    }

    function _tokens() internal view returns (address[] memory toks) {
        toks = new address[](2);             
        toks[0] = address(junkA);
        toks[1] = address(junkB);
    }

    function testQuote() public {
        address[] memory toks = _tokens();

        (uint256 totalUsd6, uint256 feeUsd6, uint256 payoutUsd6, uint256 feeEthWei) =
            sweeper.quoteSweep(user, toks);

        assertEq(totalUsd6, 500_000);    // $0.50
        assertEq(feeUsd6,   5_000);      // 1% fee
        assertEq(payoutUsd6,495_000);    // $0.495
        assertGt(feeEthWei, 0);
    }

    function testSweep() public {
        address[] memory toks = _tokens();

        (, uint256 feeUsd6,, uint256 feeEthWei) = sweeper.quoteSweep(user, toks);
        assertGt(feeEthWei, 0);

        vm.deal(user, 1 ether); // give ETH for fee

        uint256 usdcBefore = usdc.balanceOf(user);
        uint256 treasuryA  = junkA.balanceOf(treasury);

        vm.prank(user);
        (uint256 paidUsd6, uint256 execFeeUsd6, uint256 execFeeEth) =
            sweeper.sweep{value: feeEthWei}(toks);

        assertEq(execFeeUsd6, feeUsd6);
        assertEq(execFeeEth,  feeEthWei);
        assertEq(paidUsd6,    495_000);

        assertEq(usdc.balanceOf(user), usdcBefore + paidUsd6);
        assertEq(junkA.balanceOf(treasury), treasuryA + 1e18);
        assertEq(feeRecipient.balance, feeEthWei);
        assertEq(junkA.balanceOf(user), 0);
    }
}
