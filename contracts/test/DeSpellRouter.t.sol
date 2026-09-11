// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";
import {
    MockFalseReturnERC20,
    MockNativeBridge,
    MockNativeRejector,
    MockPinTarget,
    MockReentrantDex,
    MockRouterDex,
    MockRouterVault,
    MockTaxedERC20,
    MockTokenMessenger,
    MockWeth
} from "./RouterMocks.sol";

/**
 * @notice Base for the router tests.
 * @dev forge-std's own `Test.sol` drags in console.sol, safeconsole.sol (409 KB), StdChains,
 *      StdCheats, StdJson, StdToml, StdStorage and StdStyle. `foundry.toml` sets
 *      `src = "contracts"`, so every one of those would be compiled on every build for no
 *      reason. This base takes the three pieces the router tests actually use instead, which
 *      is also the reason `contracts/vendor/forge-std/` holds only their import closure.
 */
abstract contract RouterTestBase is StdAssertions, StdInvariant, StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Marks the contract as a test for the runner.
    bool public constant IS_TEST = true;

    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;

    /// @dev PUSH aware linear sweep for DELEGATECALL (0xf4) and CALLCODE (0xf2). Skipping the
    ///      immediate data of PUSH1..PUSH32 is what stops a constant that happens to contain
    ///      0xf4 from being read as an opcode. `scripts/build-router.mjs` runs the same sweep
    ///      over the compiled artifact.
    function _assertNoDelegateCall(bytes memory code) internal pure {
        uint256 index = 0;
        while (index < code.length) {
            uint8 op = uint8(code[index]);
            assertTrue(op != 0xf4, "DELEGATECALL found in runtime code");
            assertTrue(op != 0xf2, "CALLCODE found in runtime code");
            if (op >= 0x60 && op <= 0x7f) index += uint256(op) - 0x5f + 1;
            else index += 1;
        }
    }
}

/// @notice Everything the router tests need on chain, wired once.
abstract contract RouterFixture is RouterTestBase {
    DeSpellRouter internal router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    MockRouterDex internal dex;
    MockRouterVault internal vault;
    MockWeth internal weth;
    MockTokenMessenger internal messenger;
    MockNativeBridge internal nativeBridge;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GUARDIAN = address(0x6A6D);
    address internal constant FEE_RECIPIENT = address(0xFEE5);
    address internal constant REFERRER = address(0xBEEF);
    address internal constant USER = address(0xB0B);
    address internal constant RECIPIENT = address(0xCAFE);

    uint256 internal constant PPB = 1_000_000_000;

    /// @dev CCTP's domain number for Base. The router never interprets it, so any number
    ///      would do; using a real one keeps the tests readable next to `lib/router/cctp.ts`.
    uint32 internal constant DESTINATION_DOMAIN = 6;

    /// @dev CCTP's "any address may receive this" sentinel.
    bytes32 internal constant NO_DESTINATION_CALLER = bytes32(0);

    function _deployFixture() internal {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        dex = new MockRouterDex();
        vault = new MockRouterVault(address(tokenIn));
        weth = new MockWeth();
        messenger = new MockTokenMessenger();
        nativeBridge = new MockNativeBridge();

        vm.startPrank(OWNER);
        router.setPin(address(dex), MockRouterDex.swap.selector, true, address(dex).codehash, address(0));
        router.setPin(
            address(dex), MockRouterDex.buyWithNative.selector, true, address(dex).codehash, address(0)
        );
        router.setPin(
            address(dex), MockRouterDex.sellForNative.selector, true, address(dex).codehash, address(0)
        );
        router.setPin(address(dex), APPROVE_SELECTOR, true, address(dex).codehash, address(dex));
        router.setPin(
            address(vault), MockRouterVault.deposit.selector, true, address(vault).codehash, address(0)
        );
        router.setPin(address(vault), APPROVE_SELECTOR, true, address(vault).codehash, address(vault));
        router.setPin(address(weth), MockWeth.deposit.selector, true, address(weth).codehash, address(0));
        router.setPin(address(weth), MockWeth.withdraw.selector, true, address(weth).codehash, address(0));
        router.setPin(
            address(messenger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            address(messenger).codehash,
            address(0)
        );
        router.setPin(
            address(messenger), APPROVE_SELECTOR, true, address(messenger).codehash, address(messenger)
        );
        router.setPin(
            address(nativeBridge),
            MockNativeBridge.bridgeNative.selector,
            true,
            address(nativeBridge).codehash,
            address(0)
        );
        router.setReferrer(REFERRER, true);
        vm.stopPrank();

        tokenOut.mint(address(dex), 1e45);
        vm.deal(address(dex), 1e24);
    }

    // -- route builders ------------------------------------------------------

    function _approveAndSwap(uint256 amountIn) internal view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountIn)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), amountIn, address(tokenOut)
            )
        });
    }

    /// @dev The CCTP call pair exactly as `lib/router/cctp.ts` builds it: an exact-amount
    ///      approval to the messenger, then `depositForBurn` for the same amount.
    function _approveAndBurn(uint256 amount) internal view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amount)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    amount,
                    DESTINATION_DOMAIN,
                    bytes32(uint256(uint160(RECIPIENT))),
                    address(tokenIn),
                    NO_DESTINATION_CALLER,
                    0,
                    2000
                )
            )
        });
    }

    function _bridgeTo(address target) internal pure returns (DeSpellRouter.BridgeSpec memory) {
        return DeSpellRouter.BridgeSpec({
            destinationDomainOrChainId: DESTINATION_DOMAIN,
            bridgeTarget: target
        });
    }

    function _fee(uint32 ratePpb, address referrer, uint32 sharePpb)
        internal
        pure
        returns (DeSpellRouter.FeeSpec memory)
    {
        return DeSpellRouter.FeeSpec({ratePpb: ratePpb, referrer: referrer, referrerSharePpb: sharePpb});
    }

    function _out(address token, uint256 minAmount) internal pure returns (DeSpellRouter.OutSpec memory) {
        return DeSpellRouter.OutSpec({
            token: token,
            recipient: RECIPIENT,
            minAmount: minAmount,
            baselineAmount: minAmount,
            surplusSharePpb: 0
        });
    }

    function _pull(address token, uint256 amount) internal pure returns (DeSpellRouter.Pull memory) {
        return DeSpellRouter.Pull({token: token, amount: amount});
    }

    function _ceilFee(uint256 amount, uint256 ratePpb) internal pure returns (uint256) {
        if (ratePpb == 0) return 0;
        return (amount * ratePpb + PPB - 1) / PPB;
    }

    function _assertRouterEmpty() internal view {
        assertEq(tokenIn.balanceOf(address(router)), 0, "router keeps input token");
        assertEq(tokenOut.balanceOf(address(router)), 0, "router keeps output token");
        assertEq(vault.balanceOf(address(router)), 0, "router keeps vault shares");
        assertEq(weth.balanceOf(address(router)), 0, "router keeps wrapped native");
        assertEq(address(router).balance, 0, "router keeps native");
    }
}

/// @notice Unit and fuzz coverage for the swap and deposit paths.
contract DeSpellRouterTest is RouterFixture {
    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    // -- the happy paths -----------------------------------------------------

    function test_swap_takesFloorFeeRoutesAndSweeps() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 amountOut = router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(amountOut, routed, "output amount");
        assertEq(tokenOut.balanceOf(RECIPIENT), routed, "recipient output");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "fee recipient");
        assertEq(fee, 2.5e18, "0.25 percent of 1,000e18");
        _assertRouterEmpty();
    }

    function test_swap_nativeIn() public {
        uint256 amount = 10 ether;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(dex),
            value: routed,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        vm.prank(USER);
        uint256 amountOut = router.swap{value: amount}(
            _pull(address(0), amount), calls, _fee(0, address(0), 0), _out(address(tokenOut), routed)
        );

        assertEq(amountOut, routed, "output amount");
        assertEq(tokenOut.balanceOf(RECIPIENT), routed, "recipient output");
        assertEq(FEE_RECIPIENT.balance, fee, "native fee");
        _assertRouterEmpty();
    }

    function test_swap_nativeOut() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), routed)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.sellForNative.selector, address(tokenIn), routed)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 amountOut =
            router.swap(_pull(address(tokenIn), amount), calls, _fee(0, address(0), 0), _out(address(0), routed));
        vm.stopPrank();

        assertEq(amountOut, routed, "native output amount");
        assertEq(RECIPIENT.balance, routed, "recipient native");
        _assertRouterEmpty();
    }

    function test_swap_leftoverInputGoesBackToSender() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;
        uint256 spent = routed / 2;

        uint256 balanceBefore = tokenIn.balanceOf(USER);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(spent),
            _fee(0, address(0), 0),
            _out(address(tokenOut), spent)
        );
        vm.stopPrank();

        uint256 leftover = routed - spent;
        assertEq(tokenIn.balanceOf(USER), balanceBefore - amount + leftover, "leftover input returned");
        _assertRouterEmpty();
    }

    function test_deposit_takesNoFee() public {
        uint256 amount = 500e18;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(MockRouterVault.deposit.selector, amount, address(router))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 shares =
            router.deposit(_pull(address(tokenIn), amount), calls, _out(address(vault), amount));
        vm.stopPrank();

        assertEq(shares, amount, "shares minted");
        assertEq(vault.balanceOf(RECIPIENT), amount, "recipient shares");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "deposit charges no fee");
        _assertRouterEmpty();
    }

    function test_swap_wrapThenUnwrapThroughWeth() public {
        uint256 amount = 4 ether;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(weth),
            value: routed,
            data: abi.encodeWithSelector(MockWeth.deposit.selector)
        });

        vm.prank(USER);
        uint256 amountOut = router.swap{value: amount}(
            _pull(address(0), amount), calls, _fee(0, address(0), 0), _out(address(weth), routed)
        );

        assertEq(amountOut, routed, "wrapped amount");
        assertEq(weth.balanceOf(RECIPIENT), routed, "recipient wrapped native");
        _assertRouterEmpty();
    }

    // -- the fee -------------------------------------------------------------

    function test_swap_rateBelowFloorIsClampedUp() public view {
        assertEq(router.effectiveSwapRatePpb(0), router.SWAP_FLOOR_PPB(), "zero clamps to floor");
        assertEq(router.effectiveSwapRatePpb(1), router.SWAP_FLOOR_PPB(), "one ppb clamps to floor");
        assertEq(router.effectiveSwapRatePpb(5_000_000), 5_000_000, "above floor passes through");
    }

    function test_swap_rateAboveCeilingReverts() public {
        uint32 tooHigh = router.MAX_FEE_PPB() + 1;
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.FeeRateTooHigh.selector, tooHigh));
        router.effectiveSwapRatePpb(tooHigh);
    }

    function test_swap_ethereumMainnetChargesNothing() public {
        vm.chainId(1);
        assertEq(router.effectiveSwapRatePpb(router.MAX_FEE_PPB()), 0, "chain 1 rate");

        uint256 amount = 1_000e18;
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(amount),
            _fee(router.MAX_FEE_PPB(), address(0), 0),
            _out(address(tokenOut), amount)
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "no fee on Ethereum mainnet");
        _assertRouterEmpty();
    }

    function test_swap_feeRoundsUp() public {
        // 1 wei at the floor rate is 0.0025 wei, which has to round to 1 rather than to 0.
        assertEq(router.quoteSwapFee(1, 0), 1, "dust still pays");
        assertEq(router.quoteSwapFee(400, 0), 1, "400 wei at 0.25 percent rounds up to 1");
        assertEq(router.quoteSwapFee(401, 0), 2, "401 wei rounds up to 2");
    }

    function test_swap_registeredReferrerTakesItsShare() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;
        uint32 share = router.MAX_REFERRER_PPB();
        uint256 referrerCut = (fee * share) / PPB;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, REFERRER, share),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(referrerCut, fee / 2, "half of the fee at the 50 percent ceiling");
        assertEq(tokenIn.balanceOf(REFERRER), referrerCut, "referrer share");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee - referrerCut, "our share");
        _assertRouterEmpty();
    }

    function test_swap_unregisteredReferrerIsDemotedNotRejected() public {
        address stranger = address(0xDEAD);
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, stranger, router.MAX_REFERRER_PPB()),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(stranger), 0, "unregistered referrer is paid nothing");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "whole fee stays with us");
        _assertRouterEmpty();
    }

    function test_swap_referrerShareAboveHalfReverts() public {
        uint32 share = router.MAX_REFERRER_PPB() + 1;
        uint256 amount = 1_000e18;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.ReferrerShareTooHigh.selector, share));
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(amount),
            _fee(0, REFERRER, share),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    // -- the allowlist -------------------------------------------------------

    function test_swap_unpinnedTargetReverts() public {
        MockPinTarget stranger = new MockPinTarget();
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(stranger),
            value: 0,
            data: abi.encodeWithSelector(MockPinTarget.ping.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(stranger), MockPinTarget.ping.selector
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_pinnedTargetWithUnpinnedSelectorReverts() public {
        MockPinTarget target = new MockPinTarget();
        vm.prank(OWNER);
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, address(target).codehash, address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(target),
            value: 0,
            data: abi.encodeWithSelector(MockPinTarget.pong.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(target), MockPinTarget.pong.selector
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_codeHashMismatchReverts() public {
        MockPinTarget target = new MockPinTarget();
        bytes32 wrongHash = keccak256("not this code");
        vm.prank(OWNER);
        router.setPin(address(target), MockPinTarget.ping.selector, true, wrongHash, address(0));

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(target),
            value: 0,
            data: abi.encodeWithSelector(MockPinTarget.ping.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.CodeHashMismatch.selector, address(target), wrongHash, address(target).codehash
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_zeroCodeHashSkipsTheCheckForProxies() public {
        MockPinTarget target = new MockPinTarget();
        vm.prank(OWNER);
        router.setPin(address(target), MockPinTarget.ping.selector, true, bytes32(0), address(0));

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(target),
            value: 0,
            data: abi.encodeWithSelector(MockPinTarget.ping.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        router.swap(_pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0));
        vm.stopPrank();

        assertEq(target.touched(), 1, "proxy style pin still runs");
        _assertRouterEmpty();
    }

    function test_swap_approveToUnpinnedSpenderReverts() public {
        address stranger = address(0xD00D);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, stranger, type(uint256).max)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.TargetNotPinned.selector, stranger, APPROVE_SELECTOR)
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_approveWithDirtySpenderWordReverts() public {
        bytes memory dirty = abi.encodePacked(
            APPROVE_SELECTOR,
            bytes32(uint256(uint160(address(dex))) | (uint256(1) << 200)),
            bytes32(uint256(1e18))
        );
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({target: address(tokenIn), value: 0, data: dirty});

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.MalformedApprove.selector, 0));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_approveWithNativeValueReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 1,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), 1e18)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.ApproveValueForbidden.selector, 0));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_selfCallReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(router),
            value: 0,
            data: abi.encodeWithSelector(DeSpellRouter.pause.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SelfCallForbidden.selector, 0));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_callDataShorterThanASelectorReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({target: address(dex), value: 0, data: hex"0102"});

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.CallDataTooShort.selector, 0));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /// @notice The `Call` struct has no call-type field, so there is no delegatecall to attempt.
    ///         This proves the stronger statement: the compiled router cannot emit the opcode.
    function test_runtimeCodeContainsNoDelegateCall() public view {
        _assertNoDelegateCall(address(router).code);
    }

    // -- the output guarantee ------------------------------------------------

    function test_swap_belowMinimumReverts() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        vm.prank(address(this));
        dex.setRate(9_000); // ten percent worse than quoted

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InsufficientOutput.selector, (routed * 9_000) / 10_000, routed
            )
        );
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();
    }

    function test_swap_sameInputAndOutputTokenReverts() public {
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SameTokenRoute.selector, address(tokenIn)));
        router.swap(
            _pull(address(tokenIn), 1e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenIn), 0)
        );
        vm.stopPrank();
    }

    function test_swap_emptyRouteReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](0);
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.EmptyRoute.selector);
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_swap_surplusShareMustBeZeroInV1() public {
        DeSpellRouter.OutSpec memory out = DeSpellRouter.OutSpec({
            token: address(tokenOut),
            recipient: RECIPIENT,
            minAmount: 0,
            baselineAmount: 0,
            surplusSharePpb: 1
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SurplusShareNotZero.selector, uint32(1)));
        router.swap(_pull(address(tokenIn), 1e18), _approveAndSwap(1e18), _fee(0, address(0), 0), out);
        vm.stopPrank();
    }

    function test_swap_surplusIsObservedNotTaken() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.OutSpec memory out = DeSpellRouter.OutSpec({
            token: address(tokenOut),
            recipient: RECIPIENT,
            minAmount: routed / 2,
            baselineAmount: routed / 2,
            surplusSharePpb: 0
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectEmit(true, true, false, true, address(router));
        emit DeSpellRouter.SurplusObserved(
            address(tokenOut), RECIPIENT, routed / 2, routed, routed - routed / 2
        );
        router.swap(_pull(address(tokenIn), amount), _approveAndSwap(routed), _fee(0, address(0), 0), out);
        vm.stopPrank();

        assertEq(tokenOut.balanceOf(RECIPIENT), routed, "the whole surplus went to the user");
        _assertRouterEmpty();
    }

    // -- the native rules ----------------------------------------------------

    function test_swap_nativeValueMustMatchThePull() public {
        vm.deal(USER, 10 ether);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(dex),
            value: 1,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.NativeValueMismatch.selector, 2 ether, 1 ether));
        router.swap{value: 1 ether}(
            _pull(address(0), 2 ether), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
    }

    function test_swap_nativeValueWithAnErc20PullReverts() public {
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.NativeValueMismatch.selector, 0, 1 ether));
        router.swap{value: 1 ether}(
            _pull(address(tokenIn), 1e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_receive_rejectsNativeOutsideARoute() public {
        vm.deal(USER, 1 ether);
        vm.prank(USER);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok, "router accepted a donation");
        assertEq(address(router).balance, 0, "router holds native");
    }

    /// @notice A forced send (SELFDESTRUCT or a block reward) is the one way native can land
    ///         here without `receive()`. Nobody can pull it out, and the next route sweeps it
    ///         to whoever ran that route. This is the only recovery path, by design.
    function test_forcedNativeIsSweptByTheNextRoute() public {
        vm.deal(address(router), 3 ether);
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.SWAP_FLOOR_PPB());
        uint256 routed = amount - fee;
        uint256 userNativeBefore = USER.balance;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(USER.balance, userNativeBefore + 3 ether, "forced native swept to the caller");
        _assertRouterEmpty();
    }

    function test_swap_failedNativeSendSurfaces() public {
        MockNativeRejector rejector = new MockNativeRejector();
        vm.prank(OWNER);
        router.setFeeRecipient(address(rejector));

        vm.deal(USER, 10 ether);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        uint256 fee = _ceilFee(1 ether, router.SWAP_FLOOR_PPB());
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.NativeTransferFailed.selector, address(rejector), fee)
        );
        router.swap{value: 1 ether}(
            _pull(address(0), 1 ether), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
    }

    // -- odd tokens ----------------------------------------------------------

    /// @notice Fee on transfer tokens are HANDLED, not rejected. The router measures what
    ///         actually arrived and charges the DeSpell fee on that, so the token's own tax
    ///         comes out first and ours never overcharges.
    function test_swap_taxedTokenChargesTheFeeOnWhatArrived() public {
        MockTaxedERC20 taxed = new MockTaxedERC20();
        MockPinTarget sink = new MockPinTarget();
        vm.prank(OWNER);
        router.setPin(address(sink), MockPinTarget.ping.selector, true, address(sink).codehash, address(0));

        uint256 amount = 1_000e18;
        uint256 arrived = amount - (amount * taxed.TAX_BPS()) / 10_000;
        uint256 fee = _ceilFee(arrived, router.SWAP_FLOOR_PPB());

        taxed.mint(USER, amount);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(sink),
            value: 0,
            data: abi.encodeWithSelector(MockPinTarget.ping.selector)
        });

        vm.startPrank(USER);
        taxed.approve(address(router), amount);
        router.swap(
            _pull(address(taxed), amount), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        // The fee recipient is charged the token's tax on the way out as well, which is the
        // token's behaviour and not ours to undo.
        uint256 taxOnFee = (fee * taxed.TAX_BPS()) / 10_000;
        assertEq(taxed.balanceOf(FEE_RECIPIENT), fee - taxOnFee, "fee taken on the arrived amount");
        assertEq(taxed.balanceOf(address(router)), 0, "router keeps no taxed token");
    }

    function test_swap_tokenReturningFalseIsRejected() public {
        MockFalseReturnERC20 liar = new MockFalseReturnERC20();
        liar.mint(USER, 1_000e18);
        liar.setTransferReturns(false);

        uint256 fee = _ceilFee(1_000e18, router.SWAP_FLOOR_PPB());
        vm.startPrank(USER);
        liar.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TransferFailed.selector, address(liar), FEE_RECIPIENT, fee
            )
        );
        router.swap(
            _pull(address(liar), 1_000e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    // -- reentrancy, pause, ownership ---------------------------------------

    function test_swap_reentrancyIsBlocked() public {
        MockReentrantDex evil = new MockReentrantDex();
        vm.prank(OWNER);
        router.setPin(address(evil), MockReentrantDex.swap.selector, true, address(evil).codehash, address(0));

        DeSpellRouter.Call[] memory inner = new DeSpellRouter.Call[](1);
        inner[0] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), 0, address(tokenOut)
            )
        });
        evil.arm(
            address(router),
            abi.encodeCall(
                DeSpellRouter.swap,
                (
                    _pull(address(tokenIn), 1e18),
                    inner,
                    _fee(0, address(0), 0),
                    _out(address(tokenOut), 0)
                )
            )
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(evil),
            value: 0,
            data: abi.encodeWithSelector(
                MockReentrantDex.swap.selector, address(tokenIn), uint256(0), address(tokenOut)
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.CallFailed.selector,
                0,
                abi.encodeWithSelector(DeSpellRouter.Reentrancy.selector)
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_pause_guardianMayStopButNotResume() public {
        vm.prank(GUARDIAN);
        router.pause();
        assertTrue(router.paused(), "guardian could not pause");

        vm.prank(GUARDIAN);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.unpause();

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.RouterPaused.selector);
        router.swap(
            _pull(address(tokenIn), 1e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        vm.prank(OWNER);
        router.unpause();
        assertFalse(router.paused(), "owner could not resume");
    }

    function test_pause_strangerCannot() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotPauser.selector);
        router.pause();
    }

    function test_ownerPowersAreAllGated() public {
        vm.startPrank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setPin(address(dex), bytes4(0x11223344), true, bytes32(0), address(0));
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setFeeRecipient(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setReferrer(USER, true);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setGuardian(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.transferOwnership(USER);
        vm.stopPrank();
    }

    function test_setPin_keepsTheTwoRolesApart() public {
        vm.startPrank(OWNER);
        // An approve pin has to name itself as the spender.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinRoleMismatch.selector, address(dex), APPROVE_SELECTOR, address(0)
            )
        );
        router.setPin(address(dex), APPROVE_SELECTOR, true, bytes32(0), address(0));

        // A call target pin must not name one.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinRoleMismatch.selector,
                address(dex),
                MockRouterDex.swap.selector,
                address(dex)
            )
        );
        router.setPin(address(dex), MockRouterDex.swap.selector, true, bytes32(0), address(dex));

        // The router cannot pin itself.
        vm.expectRevert(DeSpellRouter.SelfPinForbidden.selector);
        router.setPin(address(router), MockPinTarget.ping.selector, true, bytes32(0), address(0));
        vm.stopPrank();
    }

    function test_setPin_removalTakesEffect() public {
        vm.prank(OWNER);
        router.setPin(address(dex), MockRouterDex.swap.selector, false, bytes32(0), address(0));

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(dex), MockRouterDex.swap.selector
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    // -- bridge --------------------------------------------------------------

    function test_bridge_burnsTheInputAndTakesTheFloorFee() public {
        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());
        uint256 routed = amountIn - fee;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER, address(tokenIn), amountIn, fee, address(0), DESTINATION_DOMAIN, address(messenger)
        );
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertEq(bridged, routed, "bridged amount");
        assertEq(messenger.burned(), routed, "messenger did not take the routed amount");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "fee recipient");
        assertEq(messenger.lastDestinationDomain(), DESTINATION_DOMAIN, "destination domain");
        assertEq(messenger.lastBurnToken(), address(tokenIn), "burn token");
        assertEq(messenger.lastMintRecipient(), bytes32(uint256(uint160(RECIPIENT))), "mint recipient");
        assertEq(messenger.lastFinalityThreshold(), 2000, "standard finality threshold");
        assertEq(tokenIn.allowance(address(router), address(messenger)), 0, "allowance left behind");
        _assertRouterEmpty();
    }

    function test_bridge_refundGoesBackToTheSender() public {
        messenger.setRefundBps(2_500);

        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());
        uint256 routed = amountIn - fee;
        uint256 refund = (routed * 2_500) / 10_000;
        uint256 startingBalance = tokenIn.balanceOf(USER);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertEq(bridged, routed - refund, "bridged amount ignored the refund");
        assertEq(messenger.burned(), routed - refund, "messenger kept the refund");
        assertEq(
            tokenIn.balanceOf(USER), startingBalance - amountIn + refund, "refund did not reach the sender"
        );
        _assertRouterEmpty();
    }

    function test_bridge_nativeIn() public {
        uint256 amountIn = 10 ether;
        uint256 fee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());
        uint256 routed = amountIn - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(nativeBridge),
            value: routed,
            data: abi.encodeCall(MockNativeBridge.bridgeNative, (uint256(42_161), RECIPIENT))
        });

        vm.deal(USER, amountIn);
        vm.prank(USER);
        uint256 bridged = router.bridge{value: amountIn}(
            _pull(address(0), amountIn), calls, _fee(0, address(0), 0), _bridgeTo(address(nativeBridge))
        );

        assertEq(bridged, routed, "bridged amount");
        assertEq(nativeBridge.sent(), routed, "bridge did not receive the native");
        assertEq(nativeBridge.lastDestinationChainId(), 42_161, "destination chain id");
        assertEq(FEE_RECIPIENT.balance, fee, "fee recipient");
        assertEq(USER.balance, 0, "sender kept native it should not have");
        _assertRouterEmpty();
    }

    /// @dev The refund arrives while the route is running, so `receive()` accepts it, and the
    ///      sweep hands it to the caller before the transaction ends.
    function test_bridge_nativeRefundComesBackThroughReceive() public {
        nativeBridge.setRefundBps(1_000);

        uint256 amountIn = 10 ether;
        uint256 fee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());
        uint256 routed = amountIn - fee;
        uint256 refund = (routed * 1_000) / 10_000;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(nativeBridge),
            value: routed,
            data: abi.encodeCall(MockNativeBridge.bridgeNative, (uint256(42_161), RECIPIENT))
        });

        vm.deal(USER, amountIn);
        vm.prank(USER);
        uint256 bridged = router.bridge{value: amountIn}(
            _pull(address(0), amountIn), calls, _fee(0, address(0), 0), _bridgeTo(address(nativeBridge))
        );

        assertEq(bridged, routed - refund, "bridged amount ignored the refund");
        assertEq(USER.balance, refund, "native refund did not reach the sender");
        _assertRouterEmpty();
    }

    function test_bridge_rateBelowFloorIsClampedUp() public {
        uint256 amountIn = 1_000e18;
        uint256 floorFee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn - floorFee),
            _fee(1, address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), floorFee, "a rate of 1 ppb was not clamped up");
    }

    function test_bridge_ethereumMainnetChargesNothing() public {
        vm.chainId(1);
        uint256 amountIn = 1_000e18;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn),
            _fee(router.SWAP_FLOOR_PPB(), address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertEq(bridged, amountIn, "chain 1 took a fee out of the bridge");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "chain 1 collected a fee");
        _assertRouterEmpty();
    }

    function test_bridge_registeredReferrerTakesItsShare() public {
        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.SWAP_FLOOR_PPB());
        uint256 share = (fee * 400_000_000) / PPB;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn - fee),
            _fee(0, REFERRER, 400_000_000),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(REFERRER), share, "referrer share");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee - share, "recipient share");
        _assertRouterEmpty();
    }

    function test_bridge_targetMustMatchTheLastCall() public {
        uint256 amountIn = 1_000e18;
        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeTargetMismatch.selector, address(dex), address(messenger)
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn),
            _fee(0, address(0), 0),
            _bridgeTo(address(dex))
        );
        vm.stopPrank();
    }

    function test_bridge_zeroTargetReverts() public {
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.ZeroAddress.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18),
            _approveAndBurn(1e18),
            _fee(0, address(0), 0),
            _bridgeTo(address(0))
        );
        vm.stopPrank();
    }

    function test_bridge_unpinnedTargetReverts() public {
        MockPinTarget stranger = new MockPinTarget();
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(stranger),
            value: 0,
            data: abi.encodeCall(MockPinTarget.ping, ())
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(stranger), MockPinTarget.ping.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _bridgeTo(address(stranger))
        );
        vm.stopPrank();
    }

    function test_bridge_approveToUnpinnedSpenderReverts() public {
        MockTokenMessenger stranger = new MockTokenMessenger();
        vm.prank(OWNER);
        router.setPin(
            address(stranger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            address(stranger).codehash,
            address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(stranger), uint256(1e18))
        });
        calls[1] = DeSpellRouter.Call({
            target: address(stranger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (1e18, DESTINATION_DOMAIN, bytes32(0), address(tokenIn), bytes32(0), 0, 2000)
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(stranger), APPROVE_SELECTOR
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _bridgeTo(address(stranger))
        );
        vm.stopPrank();
    }

    function test_bridge_emptyRouteReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](0);
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.EmptyRoute.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _bridgeTo(address(messenger))
        );
    }

    function test_bridge_zeroPullReverts() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.PullAmountZero.selector);
        router.bridge(
            _pull(address(tokenIn), 0),
            _approveAndBurn(0),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger))
        );
    }

    function test_bridge_nativeValueMustMatchThePull() public {
        vm.deal(USER, 2 ether);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.NativeValueMismatch.selector, 1 ether, 2 ether));
        router.bridge{value: 2 ether}(
            _pull(address(0), 1 ether),
            _approveAndBurn(1 ether),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger))
        );
    }

    function test_bridge_pausedReverts() public {
        vm.prank(GUARDIAN);
        router.pause();

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.RouterPaused.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18),
            _approveAndBurn(1e18),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();
    }

    function test_bridge_reentrancyIsBlocked() public {
        MockReentrantDex evil = new MockReentrantDex();
        vm.prank(OWNER);
        router.setPin(address(evil), MockReentrantDex.swap.selector, true, address(evil).codehash, address(0));

        DeSpellRouter.Call[] memory inner = new DeSpellRouter.Call[](1);
        inner[0] = DeSpellRouter.Call({
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (0, DESTINATION_DOMAIN, bytes32(0), address(tokenIn), bytes32(0), 0, 2000)
            )
        });
        evil.arm(
            address(router),
            abi.encodeCall(
                DeSpellRouter.bridge,
                (
                    _pull(address(tokenIn), 1e18),
                    inner,
                    _fee(0, address(0), 0),
                    _bridgeTo(address(messenger))
                )
            )
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(evil),
            value: 0,
            data: abi.encodeWithSelector(
                MockReentrantDex.swap.selector, address(tokenIn), uint256(0), address(tokenOut)
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.CallFailed.selector,
                0,
                abi.encodeWithSelector(DeSpellRouter.Reentrancy.selector)
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _bridgeTo(address(evil))
        );
        vm.stopPrank();
    }

    function test_version_isTheStringInTheSalt() public view {
        assertEq(router.VERSION(), "v1", "version string");
        assertEq(
            keccak256(abi.encodePacked("DeSpellRouter", router.VERSION())),
            keccak256(abi.encodePacked("DeSpellRouter", "v1")),
            "salt preimage"
        );
    }

    // -- fuzz ----------------------------------------------------------------

    function testFuzz_effectiveRateNeverGoesBelowTheFloor(uint32 rateSeed) public view {
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint256 effective = router.effectiveSwapRatePpb(rate);
        assertGe(effective, router.SWAP_FLOOR_PPB(), "below the floor");
        assertLe(effective, router.MAX_FEE_PPB(), "above the ceiling");
        if (rate > router.SWAP_FLOOR_PPB()) assertEq(effective, rate, "clamped a rate above the floor");
    }

    function testFuzz_ethereumMainnetAlwaysChargesNothing(uint32 rateSeed) public {
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        vm.chainId(1);
        assertEq(router.effectiveSwapRatePpb(rate), 0, "chain 1 collects nothing");
        assertEq(router.quoteSwapFee(type(uint128).max, rate), 0, "chain 1 quotes nothing");
    }

    function testFuzz_rateAboveTheCeilingAlwaysReverts(uint32 rateSeed) public {
        uint32 rate = uint32(bound(rateSeed, uint256(router.MAX_FEE_PPB()) + 1, type(uint32).max));
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.FeeRateTooHigh.selector, rate));
        router.effectiveSwapRatePpb(rate);
    }

    function testFuzz_swapLeavesTheRouterEmpty(uint96 amountSeed, uint32 rateSeed, uint32 shareSeed)
        public
    {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, rate);
        uint256 routed = amount - fee;

        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 amountOut = router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(rate, REFERRER, share),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(amountOut, routed, "output amount");
        assertGe(fee * PPB, amount * router.SWAP_FLOOR_PPB(), "effective rate fell below the floor");
        assertLe(tokenIn.balanceOf(REFERRER), fee, "referrer took more than the fee");
        _assertRouterEmpty();
    }

    function testFuzz_referrerNeverTakesMoreThanHalf(uint96 amountSeed, uint32 shareSeed) public {
        uint256 amount = bound(amountSeed, 1e6, 1e24);
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, 0);
        uint256 routed = amount - fee;

        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, REFERRER, share),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        uint256 referrerCut = tokenIn.balanceOf(REFERRER);
        assertLe(referrerCut * 2, fee, "referrer took more than half of the fee");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT) + referrerCut, fee, "the split lost or made money");
        _assertRouterEmpty();
    }

    function testFuzz_bridgeLeavesTheRouterEmpty(uint96 amountSeed, uint32 rateSeed, uint16 refundSeed)
        public
    {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        messenger.setRefundBps(bound(refundSeed, 0, 10_000));

        uint256 fee = router.quoteSwapFee(amount, rate);
        uint256 routed = amount - fee;

        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amount),
            _approveAndBurn(routed),
            _fee(rate, address(0), 0),
            _bridgeTo(address(messenger))
        );
        vm.stopPrank();

        assertLe(bridged, routed, "more left the router than was routed");
        assertGe(fee * PPB, amount * router.SWAP_FLOOR_PPB(), "effective rate fell below the floor");
        assertEq(tokenIn.allowance(address(router), address(messenger)), 0, "allowance left behind");
        _assertRouterEmpty();
    }

    function testFuzz_unpinnedTargetAlwaysReverts(address target, bytes4 selector) public {
        vm.assume(target != address(dex) && target != address(vault) && target != address(weth));
        vm.assume(target != address(router) && target != address(tokenIn));
        vm.assume(selector != APPROVE_SELECTOR);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({target: target, value: 0, data: abi.encodePacked(selector)});

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.TargetNotPinned.selector, target, selector));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }
}

/**
 * @notice Drives random routes at the router so the invariants have something to hold over.
 * @dev Every call is wrapped in try/catch, so the handler itself never reverts and
 *      `fail_on_revert = true` stays meaningful: a revert that escapes this contract is a
 *      genuine bug, not a bounded input the fuzzer happened to pick.
 */
contract RouterHandler is StdUtils {
    DeSpellRouter internal immutable router;
    MockERC20 internal immutable tokenIn;
    MockERC20 internal immutable tokenOut;
    MockRouterDex internal immutable dex;
    MockRouterVault internal immutable vault;
    MockTokenMessenger internal immutable messenger;
    address internal immutable recipient;
    address internal immutable referrer;

    uint256 public routed;
    uint256 public rejected;
    uint256 public volume;
    uint256 public feesPaid;

    constructor(
        DeSpellRouter routerAddress,
        MockERC20 inputToken,
        MockERC20 outputToken,
        MockRouterDex dexAddress,
        MockRouterVault vaultAddress,
        MockTokenMessenger messengerAddress,
        address outputRecipient,
        address registeredReferrer
    ) {
        router = routerAddress;
        tokenIn = inputToken;
        tokenOut = outputToken;
        dex = dexAddress;
        vault = vaultAddress;
        messenger = messengerAddress;
        recipient = outputRecipient;
        referrer = registeredReferrer;
    }

    receive() external payable {}

    function handleSwap(uint96 amountSeed, uint32 rateSeed, uint32 shareSeed, bool withReferrer) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, rate);
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(0x095ea7b3, address(dex), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), amountToRoute, address(tokenOut)
            )
        });

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({
                ratePpb: rate,
                referrer: withReferrer ? referrer : address(0),
                referrerSharePpb: share
            }),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: recipient,
                minAmount: 0,
                baselineAmount: amountToRoute,
                surplusSharePpb: 0
            })
        ) {
            routed += 1;
            volume += amount;
            feesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    function handleDeposit(uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(0x095ea7b3, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(MockRouterVault.deposit.selector, amount, address(router))
        });

        try router.deposit(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.OutSpec({
                token: address(vault),
                recipient: recipient,
                minAmount: 0,
                baselineAmount: amount,
                surplusSharePpb: 0
            })
        ) {
            routed += 1;
        } catch {
            rejected += 1;
        }
    }

    /// @notice Bridge routes, including the case where the bridge hands part of the amount
    ///         straight back. The refund has to leave the router in the same transaction, so
    ///         `invariant_routerHoldsNothing` covers it without a separate assertion.
    function handleBridge(uint96 amountSeed, uint32 rateSeed, uint32 shareSeed, uint16 refundSeed)
        external
    {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));
        messenger.setRefundBps(bound(refundSeed, 0, 10_000));

        uint256 fee = router.quoteSwapFee(amount, rate);
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(0x095ea7b3, address(messenger), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    amountToRoute,
                    uint32(6),
                    bytes32(uint256(uint160(recipient))),
                    address(tokenIn),
                    bytes32(0),
                    0,
                    2000
                )
            )
        });

        try router.bridge(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: rate, referrer: referrer, referrerSharePpb: share}),
            DeSpellRouter.BridgeSpec({destinationDomainOrChainId: 6, bridgeTarget: address(messenger)})
        ) {
            routed += 1;
            volume += amount;
            feesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    /// @notice Random unreviewed calldata, to keep proving that the allowlist is the only way in.
    function handleUnpinnedRoute(address target, bytes4 selector, uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({target: target, value: 0, data: abi.encodePacked(selector)});

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: recipient,
                minAmount: 0,
                baselineAmount: 0,
                surplusSharePpb: 0
            })
        ) {
            routed += 1;
        } catch {
            rejected += 1;
        }
    }
}

/// @notice The invariants. Every one of them is a sentence from the contract documentation.
contract DeSpellRouterInvariantTest is RouterFixture {
    RouterHandler internal handler;

    function setUp() public {
        _deployFixture();
        handler = new RouterHandler(router, tokenIn, tokenOut, dex, vault, messenger, RECIPIENT, REFERRER);
        targetContract(address(handler));
    }

    /// @notice "The router holds nothing between transactions."
    function invariant_routerHoldsNothing() public view {
        _assertRouterEmpty();
    }

    /// @notice "A caller cannot ask for a cheaper route than the hook would have allowed."
    function invariant_feeNeverFallsBelowTheFloor() public view {
        assertGe(
            handler.feesPaid() * PPB,
            handler.volume() * router.SWAP_FLOOR_PPB(),
            "aggregate fee fell below the floor"
        );
    }

    /// @notice "No standing allowance ever points at this contract."
    function invariant_routerLeavesNoAllowanceBehindForItself() public view {
        assertEq(tokenIn.allowance(address(router), address(router)), 0, "router approved itself");
    }

    /// @notice "The router only ever approves the exact amount a step needs." A bridge route
    ///         approves the messenger and the messenger takes all of it, so no allowance
    ///         survives the transaction that created it.
    function invariant_bridgeLeavesNoAllowanceForTheMessenger() public view {
        assertEq(
            tokenIn.allowance(address(router), address(messenger)),
            0,
            "router left an allowance pointing at the bridge"
        );
    }

    /// @notice The fee recipient and the referrer between them received exactly the fees the
    ///         handler paid, so the split never creates or destroys value.
    function invariant_feeSplitIsConserved() public view {
        assertEq(
            tokenIn.balanceOf(FEE_RECIPIENT) + tokenIn.balanceOf(REFERRER),
            handler.feesPaid(),
            "fee split lost or made money"
        );
    }
}
