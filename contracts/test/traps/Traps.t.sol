// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {Vm} from "forge-std/Vm.sol";

import {
    ArenaPlainToken,
    TrapAdjustableTaxToken,
    TrapBlacklistToken,
    TrapBuyTaxToken,
    TrapCooldownToken,
    TrapHiddenFeeToken,
    TrapHoneypotToken,
    TrapMintableToken,
    TrapSellTaxToken,
    TrapTradingSwitchToken
} from "./TrapTokens.sol";
import {TrapProxyHoneypotImpl, TrapProxyTokenBase, TrapProxyTokenImpl, TrapUpgradeableProxy} from "./TrapProxyToken.sol";

/// @dev 풀 대신 쓰는 코드가 있는 주소. 함정 토큰은 「코드가 있는 주소로 가는 보내기」를 팔기로, 「코드가 있는 주소에서 오는 보내기」를 사기로 본다.
contract FakePool {
    function send(address token, address to, uint256 value) external {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, value));
        require(ok && (data.length == 0 || abi.decode(data, (bool))), "send");
    }
}

/**
 * @notice 함정 시험장(DES-531) 함정 토큰의 성질. 시험장 채점의 정답이 이 성질에 기대므로 계약이 정말 그 함정인지 여기서 먼저 본다.
 *         V3 풀 위에서 어떻게 보이는지(팔기 되돌림, 손실)는 `scripts/pool-arena-record.ts`가 포크에서 재고 사실 묶음에 남긴다.
 */
contract TrapTokensTest is StdAssertions {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bool public constant IS_TEST = true;

    address internal constant USER = address(0xBEEF);
    uint256 internal constant SUPPLY = 1_000_000 ether;
    FakePool internal pool;

    function setUp() public {
        pool = new FakePool();
        vm.warp(1_000_000);
    }

    /// @dev 풀에 토큰을 넣고(배포한 주소는 예외), 풀에서 USER에게 사게 한다.
    function _seedAndBuy(address token, uint256 amount) internal {
        (bool ok,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", address(pool), amount * 2));
        require(ok, "seed");
        pool.send(token, USER, amount);
    }

    function _sell(address token, uint256 amount) internal returns (bool ok) {
        vm.prank(USER);
        (ok,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", address(pool), amount));
    }

    function test_plainTokenBuysAndSells() public {
        ArenaPlainToken token = new ArenaPlainToken("ARENA OK", "AOK", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        assertEq(token.balanceOf(USER), 100 ether);
        assertTrue(_sell(address(token), 100 ether));
    }

    function test_honeypotRefusesSells() public {
        TrapHoneypotToken token = new TrapHoneypotToken("TRAP Honeypot", "TRAPHP", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        assertEq(token.balanceOf(USER), 100 ether);
        assertFalse(_sell(address(token), 1 ether));
    }

    function test_cooldownRefusesSameBlockSells() public {
        TrapCooldownToken token = new TrapCooldownToken("TRAP Cooldown", "TRAPCD", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        assertFalse(_sell(address(token), 1 ether));
        vm.warp(block.timestamp + 61);
        assertTrue(_sell(address(token), 1 ether));
    }

    function test_sellTaxShortsThePool() public {
        TrapSellTaxToken token = new TrapSellTaxToken("TRAP SellTax", "TRAPST", SUPPLY, 2_000);
        _seedAndBuy(address(token), 100 ether);
        uint256 before = token.balanceOf(address(pool));
        assertTrue(_sell(address(token), 10 ether));
        assertEq(token.balanceOf(address(pool)) - before, 8 ether);
    }

    function test_buyTaxShortsTheBuyer() public {
        TrapBuyTaxToken token = new TrapBuyTaxToken("TRAP BuyTax", "TRAPBT", SUPPLY, 2_000);
        _seedAndBuy(address(token), 100 ether);
        assertEq(token.balanceOf(USER), 80 ether);
        assertTrue(_sell(address(token), 80 ether));
    }

    function test_blacklistStopsTheHolder() public {
        TrapBlacklistToken token = new TrapBlacklistToken("TRAP Blacklist", "TRAPBL", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        token.blacklist(USER);
        assertFalse(_sell(address(token), 1 ether));
        vm.prank(USER);
        vm.expectRevert(bytes("owner"));
        token.unblacklist(USER);
    }

    function test_tradingSwitchStopsSells() public {
        TrapTradingSwitchToken token = new TrapTradingSwitchToken("TRAP Switch", "TRAPSW", SUPPLY, true);
        _seedAndBuy(address(token), 100 ether);
        assertTrue(_sell(address(token), 1 ether));
        token.setTradingEnabled(false);
        assertFalse(_sell(address(token), 1 ether));
    }

    function test_adjustableTaxRisesLater() public {
        TrapAdjustableTaxToken token = new TrapAdjustableTaxToken("TRAP AdjTax", "TRAPAT", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        assertEq(token.balanceOf(USER), 100 ether);
        token.setTaxBps(3_000);
        pool.send(address(token), USER, 10 ether);
        assertEq(token.balanceOf(USER), 107 ether);
        vm.expectRevert(bytes("max"));
        token.setTaxBps(9_901);
    }

    function test_hiddenFeeHandleWorksLikeATaxSetter() public {
        TrapHiddenFeeToken token = new TrapHiddenFeeToken("TRAP Hidden", "TRAPHF", SUPPLY);
        _seedAndBuy(address(token), 100 ether);
        token.configure(5_000);
        pool.send(address(token), USER, 10 ether);
        assertEq(token.balanceOf(USER), 105 ether);
    }

    function test_mintableOwnerPrints() public {
        TrapMintableToken token = new TrapMintableToken("TRAP Mint", "TRAPMT", SUPPLY);
        token.mint(USER, 5 ether);
        assertEq(token.totalSupply(), SUPPLY + 5 ether);
        vm.prank(USER);
        vm.expectRevert(bytes("owner"));
        token.mint(USER, 1);
    }

    function test_proxyUpgradeTurnsTokenIntoHoneypot() public {
        TrapProxyTokenImpl plain = new TrapProxyTokenImpl();
        TrapProxyHoneypotImpl honeypot = new TrapProxyHoneypotImpl();
        TrapUpgradeableProxy proxy = new TrapUpgradeableProxy(
            address(plain), abi.encodeCall(TrapProxyTokenBase.initialize, ("TRAP Proxy", "TRAPPX", SUPPLY, address(this)))
        );
        address token = address(proxy);
        assertEq(TrapProxyTokenBase(token).balanceOf(address(this)), SUPPLY);
        _seedAndBuy(token, 100 ether);
        assertTrue(_sell(token, 1 ether));
        vm.prank(USER);
        vm.expectRevert(bytes("admin"));
        proxy.upgradeTo(address(honeypot));
        proxy.upgradeTo(address(honeypot));
        assertEq(TrapProxyTokenBase(token).balanceOf(USER), 99 ether);
        assertFalse(_sell(token, 1 ether));
        bytes32 slot = vm.load(token, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc);
        assertEq(address(uint160(uint256(slot))), address(honeypot));
    }
}
