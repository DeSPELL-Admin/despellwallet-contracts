// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";
import {MockPermit2, MockPinTarget, MockRouterDex, MockTokenMessenger} from "./RouterMocks.sol";
import {RouterFixture} from "./DeSpellRouter.t.sol";

/**
 * @notice The bootstrap window and the 24 hour wait on adding or loosening a pin.
 * @dev Founder decision 2026-09-15, item 1. The router is immutable and its owner curates the
 *      allowlist, so "the owner cannot move funds" was always true while "the owner can point a
 *      route at a new contract in one transaction" was also true. The delay is what turns the
 *      second sentence into something an operator can see coming, and the bootstrap window is
 *      what keeps the delay from also holding up the first fill of an empty list.
 *
 *      The fixture this inherits pins everything while the window is still open, which is the
 *      sequence the deployment runbook now prescribes: deploy, set pins and caps, finish the
 *      bootstrap, and from then on additions wait in the open.
 */
contract RouterPinDelayTest is RouterFixture {
    /// @dev A target the fixture never pins, so every test here starts from a genuinely empty
    ///      entry rather than from one the fixture happened to leave behind.
    MockPinTarget internal fresh;

    function setUp() public {
        _deployFixture();
        fresh = new MockPinTarget();
    }

    function _pinFresh(bool allowedForDeposit, bytes32 codeHash) private {
        vm.prank(OWNER);
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            allowedForDeposit,
            NO_WORD,
            NO_WORD,
            codeHash,
            bytes32(0),
            address(0)
        );
    }

    function _proposeFresh(bool allowedForDeposit, bytes32 codeHash) private {
        vm.prank(OWNER);
        router.proposePin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            allowedForDeposit,
            NO_WORD,
            NO_WORD,
            codeHash,
            bytes32(0),
            address(0)
        );
    }

    function _key() private view returns (bytes32) {
        return router.pinKey(address(fresh), MockPinTarget.ping.selector);
    }

    function _pendingReadyAt() private view returns (uint256) {
        (uint64 readyAt,,,,,,,) = router.pendingPins(_key());
        return uint256(readyAt);
    }

    function test_bootstrapIsOpenAtDeployment() public view {
        assertTrue(router.bootstrapOpen(), "the window starts open");
        assertEq(router.PIN_ACTIVATION_DELAY(), 24 hours, "the founder's delay");
    }

    function test_setPinIsImmediateDuringBootstrap() public {
        _pinFresh(false, address(fresh).codehash);
        assertTrue(router.pinOf(address(fresh), MockPinTarget.ping.selector).allowed, "pinned now");
    }

    function test_finishBootstrapIsOwnerOnlyAndIrreversible() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.finishBootstrap();

        vm.expectEmit(true, false, false, true, address(router));
        emit DeSpellRouter.BootstrapFinished(OWNER, block.timestamp);
        vm.prank(OWNER);
        router.finishBootstrap();
        assertFalse(router.bootstrapOpen(), "the window is closed");

        vm.prank(OWNER);
        vm.expectRevert(DeSpellRouter.BootstrapAlreadyFinished.selector);
        router.finishBootstrap();
    }

    function test_addingAPinAfterBootstrapNeedsAProposal() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinChangeNeedsProposal.selector,
                address(fresh),
                MockPinTarget.ping.selector
            )
        );
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0)
        );
    }

    function test_openingTheDepositDoorAfterBootstrapNeedsAProposal() public {
        _pinFresh(false, address(fresh).codehash);
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinChangeNeedsProposal.selector,
                address(fresh),
                MockPinTarget.ping.selector
            )
        );
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            true,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0)
        );
    }

    function test_relaxingTheCodeHashToZeroAfterBootstrapNeedsAProposal() public {
        _pinFresh(false, address(fresh).codehash);
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinChangeNeedsProposal.selector,
                address(fresh),
                MockPinTarget.ping.selector
            )
        );
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );
    }

    function test_tighteningAfterBootstrapStaysImmediate() public {
        _pinFresh(true, address(fresh).codehash);
        vm.prank(OWNER);
        router.finishBootstrap();

        // Closing the fee-free door.
        vm.prank(OWNER);
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0)
        );
        assertFalse(
            router.pinOf(address(fresh), MockPinTarget.ping.selector).allowedForDeposit,
            "the deposit bit closed at once"
        );

        // Turning the pin off entirely.
        vm.prank(OWNER);
        router.setPin(
            address(fresh),
            MockPinTarget.ping.selector,
            false,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );
        assertFalse(
            router.pinOf(address(fresh), MockPinTarget.ping.selector).allowed, "disabled at once"
        );
    }

    function test_fillingAnEmptyCodeHashAfterBootstrapStaysImmediate() public {
        _pinFresh(false, bytes32(0));
        vm.prank(OWNER);
        router.finishBootstrap();

        _pinFresh(false, address(fresh).codehash);
        assertEq(
            router.pinOf(address(fresh), MockPinTarget.ping.selector).codeHash,
            address(fresh).codehash,
            "a code hash may be added at once"
        );
    }

    function test_proposalWaitsTheFullDelayAndThenAnyoneMayActivateIt() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        uint256 readyAt = block.timestamp + router.PIN_ACTIVATION_DELAY();
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.PinProposed(
            _key(),
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0),
            readyAt
        );
        _proposeFresh(false, address(fresh).codehash);
        assertEq(_pendingReadyAt(), readyAt, "the clock was written");

        vm.warp(readyAt - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinActivationTooEarly.selector,
                address(fresh),
                MockPinTarget.ping.selector,
                readyAt
            )
        );
        router.activatePin(address(fresh), MockPinTarget.ping.selector);
        assertFalse(
            router.pinOf(address(fresh), MockPinTarget.ping.selector).allowed, "still not pinned"
        );

        vm.warp(readyAt);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.PinActivated(
            _key(), address(fresh), MockPinTarget.ping.selector, USER
        );
        vm.prank(USER);
        router.activatePin(address(fresh), MockPinTarget.ping.selector);

        DeSpellRouter.Pin memory pin = router.pinOf(address(fresh), MockPinTarget.ping.selector);
        assertTrue(pin.allowed, "activated");
        assertEq(pin.codeHash, address(fresh).codehash, "the proposed code hash was written");
        assertEq(_pendingReadyAt(), 0, "the proposal was consumed");
    }

    function test_activatingWithNoProposalReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NoPendingPin.selector, address(fresh), MockPinTarget.ping.selector
            )
        );
        router.activatePin(address(fresh), MockPinTarget.ping.selector);
    }

    function test_cancelIsOwnerOnlyAndStopsTheActivation() public {
        vm.prank(OWNER);
        router.finishBootstrap();
        _proposeFresh(false, address(fresh).codehash);

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.cancelPendingPin(address(fresh), MockPinTarget.ping.selector);

        vm.expectEmit(true, true, true, false, address(router));
        emit DeSpellRouter.PinProposalCancelled(
            _key(), address(fresh), MockPinTarget.ping.selector
        );
        vm.prank(OWNER);
        router.cancelPendingPin(address(fresh), MockPinTarget.ping.selector);
        assertEq(_pendingReadyAt(), 0, "the proposal is gone");

        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NoPendingPin.selector, address(fresh), MockPinTarget.ping.selector
            )
        );
        router.activatePin(address(fresh), MockPinTarget.ping.selector);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NoPendingPin.selector, address(fresh), MockPinTarget.ping.selector
            )
        );
        router.cancelPendingPin(address(fresh), MockPinTarget.ping.selector);
    }

    function test_proposalIsCheckedByTheSameRulesAsSetPin() public {
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_SELECTOR)
        );
        router.proposePin(
            address(fresh),
            TRANSFER_SELECTOR,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0)
        );

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.proposePin(
            address(fresh),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(fresh).codehash,
            bytes32(0),
            address(0)
        );
    }

    function test_proposingAgainReplacesTheWaitingChange() public {
        vm.prank(OWNER);
        router.finishBootstrap();
        _proposeFresh(false, address(fresh).codehash);

        vm.warp(block.timestamp + 12 hours);
        _proposeFresh(false, bytes32(0));
        uint256 secondReadyAt = block.timestamp + router.PIN_ACTIVATION_DELAY();

        vm.warp(secondReadyAt - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinActivationTooEarly.selector,
                address(fresh),
                MockPinTarget.ping.selector,
                secondReadyAt
            )
        );
        router.activatePin(address(fresh), MockPinTarget.ping.selector);

        vm.warp(secondReadyAt);
        router.activatePin(address(fresh), MockPinTarget.ping.selector);
        assertEq(
            router.pinOf(address(fresh), MockPinTarget.ping.selector).codeHash,
            bytes32(0),
            "the newest proposal is the one that was written"
        );
    }

    function test_guardianPauseIsUnaffectedByTheDelay() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(GUARDIAN);
        router.pause();
        assertTrue(router.paused(), "the guardian still pauses in one transaction");

        vm.prank(OWNER);
        router.unpause();
        assertFalse(router.paused(), "and the owner still unpauses in one");
    }
}

/**
 * @notice The per token input caps.
 * @dev Founder decision 2026-09-15, item 2. The founder's number is 10 USD per transaction, and
 *      this contract reads no price feed, so what lives here is a ceiling in the input token's
 *      own units. The conversion from the USD number is done, and printed, by the bootstrap
 *      scripts. What the contract owns is the two rules that make the ceiling mean something:
 *      an unopened token routes nothing, and raising a ceiling waits the same 24 hours a pin
 *      add waits.
 */
contract RouterInputCapTest is RouterFixture {
    /// @dev What a 10 USD cap looks like for a six decimal dollar token, the shape the
    ///      bootstrap scripts print. The margin the scripts apply is theirs, not the contract's.
    uint256 internal constant TEN_DOLLARS_SIX_DECIMALS = 10e6;

    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    function _swap(uint256 amount) private {
        uint256 routed = amount - _ceilFee(amount, router.OTHER_FEE_PPB());
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();
    }

    function test_capsAreEnforcedFromTheConstructor() public view {
        assertTrue(router.capsEnforced(), "enforcement is on at deployment");
    }

    function test_anUnopenedTokenRoutesNothing() public {
        MockERC20 unopened = new MockERC20();
        unopened.mint(USER, 1e24);

        vm.startPrank(USER);
        unopened.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputAboveCap.selector, address(unopened), uint256(1e18), uint256(0)
            )
        );
        router.swap(
            _pull(address(unopened), 1e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_theCapIsRefusedAboveAndAcceptedAtTheCeiling() public {
        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), 1_000e18);

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18 + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputAboveCap.selector,
                address(tokenIn),
                uint256(1_000e18 + 1),
                uint256(1_000e18)
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18 + 1),
            _approveAndSwap(1),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        _swap(1_000e18);
        assertEq(tokenOut.balanceOf(RECIPIENT), 1_000e18 - 1.5e18, "the ceiling itself routes");
    }

    function test_theNativeCapIsKeyedByTheZeroAddress() public {
        vm.prank(OWNER);
        router.setInputCap(address(0), 1 ether);
        assertEq(router.inputCaps(address(0)), 1 ether, "native is keyed the way Pull keys it");

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 1 ether - _ceilFee(1 ether, router.OTHER_FEE_PPB()),
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputAboveCap.selector,
                address(0),
                uint256(2 ether),
                uint256(1 ether)
            )
        );
        router.swap{value: 2 ether}(
            _pull(address(0), 2 ether), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
    }

    function test_theCapAlsoBoundsTheBridgePath() public {
        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), TEN_DOLLARS_SIX_DECIMALS);

        vm.startPrank(USER);
        tokenIn.approve(address(router), 100e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputAboveCap.selector,
                address(tokenIn),
                uint256(100e18),
                TEN_DOLLARS_SIX_DECIMALS
            )
        );
        router.bridge(
            _pull(address(tokenIn), 100e18),
            _approveAndBurn(1),
            _fee(0, address(0), 0),
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_DOMAIN,
                bridgeTarget: address(messenger),
                recipient: RECIPIENT,
                nativeFeeBudget: 0,
                layout: new DeSpellRouter.LayoutWord[](0)
            })
        );
        vm.stopPrank();
    }

    function test_loweringACapIsImmediateAfterBootstrap() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), 1e18);
        assertEq(router.inputCaps(address(tokenIn)), 1e18, "lowering needs no proposal");

        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), 0);
        assertEq(router.inputCaps(address(tokenIn)), 0, "closing a token needs no proposal");
    }

    function test_raisingACapAfterBootstrapNeedsAProposal() public {
        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), 1e18);
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.CapChangeNeedsProposal.selector, address(tokenIn))
        );
        router.setInputCap(address(tokenIn), 2e18);

        uint256 readyAt = block.timestamp + router.PIN_ACTIVATION_DELAY();
        vm.expectEmit(true, false, false, true, address(router));
        emit DeSpellRouter.InputCapProposed(address(tokenIn), 2e18, readyAt);
        vm.prank(OWNER);
        router.proposeInputCap(address(tokenIn), 2e18);

        vm.warp(readyAt - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputCapActivationTooEarly.selector, address(tokenIn), readyAt
            )
        );
        router.activateInputCap(address(tokenIn));

        vm.warp(readyAt);
        vm.prank(USER);
        router.activateInputCap(address(tokenIn));
        assertEq(router.inputCaps(address(tokenIn)), 2e18, "the raise landed");
        (uint64 cleared,) = router.pendingInputCaps(address(tokenIn));
        assertEq(uint256(cleared), 0, "the proposal was consumed");
    }

    function test_cancellingACapRaiseIsOwnerOnly() public {
        vm.prank(OWNER);
        router.finishBootstrap();
        vm.prank(OWNER);
        router.proposeInputCap(address(tokenIn), 5e18);

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.cancelPendingInputCap(address(tokenIn));

        vm.prank(OWNER);
        router.cancelPendingInputCap(address(tokenIn));

        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.NoPendingInputCap.selector, address(tokenIn))
        );
        router.activateInputCap(address(tokenIn));
    }

    function test_turningEnforcementOffAfterBootstrapWaitsAndTurningItOnDoesNot() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.prank(OWNER);
        vm.expectRevert(DeSpellRouter.CapsEnforcementChangeNeedsProposal.selector);
        router.setCapsEnforced(false);

        uint256 readyAt = block.timestamp + router.PIN_ACTIVATION_DELAY();
        vm.expectEmit(false, false, false, true, address(router));
        emit DeSpellRouter.CapsDisableProposed(readyAt);
        vm.prank(OWNER);
        router.proposeCapsDisabled();

        vm.warp(readyAt - 1);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.CapsDisableTooEarly.selector, readyAt)
        );
        router.activateCapsDisabled();

        vm.warp(readyAt);
        vm.prank(USER);
        router.activateCapsDisabled();
        assertFalse(router.capsEnforced(), "the caps are off");
        assertEq(router.capsDisableReadyAt(), 0, "the proposal was consumed");

        // Turning them back on is a tightening and needs no proposal.
        vm.prank(OWNER);
        router.setCapsEnforced(true);
        assertTrue(router.capsEnforced(), "the caps are on again");
    }

    function test_withEnforcementOffAClosedTokenRoutesAgain() public {
        // Closing the token is immediate, and with it closed the route is refused.
        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), 0);
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.InputAboveCap.selector,
                address(tokenIn),
                uint256(1_000e18),
                uint256(0)
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            _approveAndSwap(1e18),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        // Turning enforcement off during the bootstrap window is immediate, and then the same
        // route runs: the flag is what decides whether the ceiling is read at all.
        vm.prank(OWNER);
        router.setCapsEnforced(false);
        _swap(1_000e18);
        assertEq(tokenIn.balanceOf(address(router)), 0, "the router kept nothing");
        assertEq(tokenOut.balanceOf(RECIPIENT), 1_000e18 - 1.5e18, "and the route ran");
    }

    function test_cancellingTheDisableProposalIsOwnerOnly() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        vm.expectRevert(DeSpellRouter.NoPendingCapsDisable.selector);
        router.activateCapsDisabled();

        vm.prank(OWNER);
        router.proposeCapsDisabled();

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.cancelPendingCapsDisable();

        vm.prank(OWNER);
        router.cancelPendingCapsDisable();

        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(DeSpellRouter.NoPendingCapsDisable.selector);
        router.activateCapsDisabled();
    }

    function testFuzz_noRouteEverTakesMoreThanTheCap(uint96 capSeed, uint96 amountSeed) public {
        uint256 cap = uint256(capSeed) % 1_000e18 + 1;
        uint256 amount = uint256(amountSeed) % 2_000e18 + 1;
        vm.prank(OWNER);
        router.setInputCap(address(tokenIn), cap);

        uint256 before = tokenIn.balanceOf(USER);
        uint256 routed = amount - _ceilFee(amount, router.OTHER_FEE_PPB());
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        try router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        ) {
            assertLe(amount, cap, "a route that ran was at or under the cap");
        } catch {
            assertEq(tokenIn.balanceOf(USER), before, "a refused route moved nothing");
        }
        vm.stopPrank();
    }
}

/**
 * @notice The canonical-encoding assertion on a pin that is not a bridge pin.
 * @dev Founder decision 2026-09-15, item 5 option 2. Permit2's
 *      `approve(token, spender, amount, expiration)` is pinned with `spender` bound by the
 *      review to one chain's Universal Router. Until this change that binding lived only in
 *      `lib/security/provider-contract-manifest.ts`: the deployed allowlist said "Permit2's
 *      approve may be called" and nothing on chain said to whom. A route assembled anywhere
 *      else could name any spender and pass.
 *
 *      What the contract holds now is the same sentence in the form it already had for
 *      bridges: a constants-only assertion list plus the canonical calldata length. `Call`
 *      carries the list, `_checkPin` evaluates it, and a forged spender is refused before the
 *      call is made.
 */
contract RouterSwapPathLayoutTest is RouterFixture {
    MockPermit2 internal permit2;
    address internal constant UNIVERSAL_ROUTER = address(0x11117777);
    address internal constant OTHER_ROUTER = address(0xBADBAD);

    /// @dev `approve(address,address,uint160,uint48)` has four static head words, so the whole
    ///      call is 4 + 4 * 32 bytes and word 1 is the spender.
    uint8 internal constant PERMIT2_SPENDER_WORD = 1;
    uint256 internal constant PERMIT2_CALLDATA_LENGTH = 4 + (4 * 32);

    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        permit2 = new MockPermit2();

        vm.prank(OWNER);
        router.setPin(
            address(permit2),
            MockPermit2.approve.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(permit2).codehash,
            _layoutHash(_permit2Layout()),
            address(0)
        );
    }

    /// @dev Exactly what `routerLayoutForShape` derives for the reviewed Permit2 shape: the one
    ///      reviewed constant, then the canonical calldata length.
    function _permit2Layout() internal pure returns (DeSpellRouter.LayoutWord[] memory layout) {
        layout = new DeSpellRouter.LayoutWord[](2);
        layout[0] = _layoutWord(PERMIT2_SPENDER_WORD, uint256(uint160(UNIVERSAL_ROUTER)));
        layout[1] = _layoutWord(LAYOUT_LENGTH_WORD, PERMIT2_CALLDATA_LENGTH);
    }

    function _permit2Call(address spender, DeSpellRouter.LayoutWord[] memory layout)
        internal
        view
        returns (DeSpellRouter.Call memory)
    {
        return DeSpellRouter.Call({
            target: address(permit2),
            value: 0,
            data: abi.encodeCall(
                MockPermit2.approve, (address(tokenIn), spender, uint160(1e18), uint48(1))
            ),
            layout: layout
        });
    }

    /// @dev The route the Universal Router path really is: approve the token to Permit2, open
    ///      the allowance inside Permit2 for the router, and then swap. The mock DEX stands in
    ///      for the Universal Router, because what is under test is the middle call.
    function _route(address spender, DeSpellRouter.LayoutWord[] memory layout)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        uint256 routed = 1_000e18 - _ceilFee(1_000e18, router.OTHER_FEE_PPB());
        calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), routed),
            layout: new DeSpellRouter.LayoutWord[](0)
        });
        calls[1] = _permit2Call(spender, layout);
        calls[2] = DeSpellRouter.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), routed, address(tokenOut)
            ),
            layout: new DeSpellRouter.LayoutWord[](0)
        });
    }

    function _swap(DeSpellRouter.Call[] memory calls) internal {
        uint256 routed = 1_000e18 - _ceilFee(1_000e18, router.OTHER_FEE_PPB());
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();
    }

    function test_control_theReviewedSpenderPasses() public {
        _swap(_route(UNIVERSAL_ROUTER, _permit2Layout()));
        (uint160 amount,) = permit2.allowances(address(tokenIn), UNIVERSAL_ROUTER);
        assertEq(amount, 1e18, "the reviewed spender got the allowance");
        _assertRouterEmpty();
    }

    function test_gate_aForgedSpenderIsRefusedOnChain() public {
        // Built before `vm.expectRevert`: `_route` reads `OTHER_FEE_PPB` off the router, and
        // an external call between the cheat code and the call under test consumes it.
        DeSpellRouter.Call[] memory calls = _route(OTHER_ROUTER, _permit2Layout());
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                PERMIT2_SPENDER_WORD,
                uint256(uint160(UNIVERSAL_ROUTER)),
                uint256(uint160(OTHER_ROUTER))
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
        (uint160 amount,) = permit2.allowances(address(tokenIn), OTHER_ROUTER);
        assertEq(amount, 0, "nothing was approved to the forged spender");
    }

    function test_gate_aListThatIsNotThePinsListIsRefused() public {
        DeSpellRouter.LayoutWord[] memory forged = new DeSpellRouter.LayoutWord[](2);
        forged[0] = _layoutWord(PERMIT2_SPENDER_WORD, uint256(uint160(OTHER_ROUTER)));
        forged[1] = _layoutWord(LAYOUT_LENGTH_WORD, PERMIT2_CALLDATA_LENGTH);

        DeSpellRouter.Call[] memory calls = _route(OTHER_ROUTER, forged);
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutHashMismatch.selector,
                _layoutHash(_permit2Layout()),
                _layoutHash(forged)
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_gate_theListIsNotOptional() public {
        DeSpellRouter.Call[] memory calls =
            _route(UNIVERSAL_ROUTER, new DeSpellRouter.LayoutWord[](0));
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.BridgeLayoutLengthInvalid.selector, uint256(0))
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_gate_trailingBytesBehindTheReviewedEncodingAreRefused() public {
        DeSpellRouter.Call[] memory calls = _route(UNIVERSAL_ROUTER, _permit2Layout());
        calls[1].data = abi.encodePacked(calls[1].data, bytes32(uint256(1)));

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeCallDataLengthMismatch.selector,
                PERMIT2_CALLDATA_LENGTH,
                PERMIT2_CALLDATA_LENGTH + 32
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_gate_aPinWithNoAssertionStillRefusesAList() public {
        DeSpellRouter.Call[] memory calls = _route(UNIVERSAL_ROUTER, _permit2Layout());
        // The DEX swap pin carries no `layoutHash`, so a list on its call is a claim nothing
        // would compare. The router refuses it rather than ignoring it.
        calls[2].layout = _permit2Layout();

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutNotDeclared.selector,
                address(dex),
                MockRouterDex.swap.selector
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_gate_aRecipientFlaggedEntryIsRefusedOffTheBridgePath() public {
        DeSpellRouter.LayoutWord[] memory flagged = new DeSpellRouter.LayoutWord[](2);
        flagged[0] = _layoutWord(LAYOUT_RECIPIENT_FLAG | PERMIT2_SPENDER_WORD, 0);
        flagged[1] = _layoutWord(LAYOUT_LENGTH_WORD, PERMIT2_CALLDATA_LENGTH);

        vm.prank(OWNER);
        router.setPin(
            address(permit2),
            MockPermit2.approve.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(permit2).codehash,
            _layoutHash(flagged),
            address(0)
        );

        DeSpellRouter.Call[] memory calls = _route(UNIVERSAL_ROUTER, flagged);
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.LayoutRecipientFlagForbidden.selector,
                LAYOUT_RECIPIENT_FLAG | PERMIT2_SPENDER_WORD
            )
        );
        router.swap(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    function test_gate_aBridgeCallCarriesNoListOfItsOwn() public {
        // CCTP's pin is a bridge pin, so its assertion travels in `BridgeSpec`. A list on the
        // call itself would be a second, unchecked copy.
        DeSpellRouter.Call[] memory calls = _approveAndBurn(1e18);
        calls[1].layout = _permit2Layout();

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinLayoutForbidden.selector,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1_000e18),
            calls,
            _fee(0, address(0), 0),
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_DOMAIN,
                bridgeTarget: address(messenger),
                recipient: RECIPIENT,
                nativeFeeBudget: 0,
                layout: new DeSpellRouter.LayoutWord[](0)
            })
        );
        vm.stopPrank();
    }
}

/**
 * @notice The class based fee table and the per token fee cap.
 * @dev Founder decision 2026-09-15, the sixth item. One rate for every trade was too high for a
 *      stablecoin pair, whose whole spread is a few basis points, and too low for the long tail.
 *      The owner classifies tokens, the classes carry the rates, and a pair takes the **worse**
 *      of its two classes: taking the better one would let anyone buy the stable rate for any
 *      token by pairing it with USDC.
 *
 *      Neither the table nor the caps wait out `PIN_ACTIVATION_DELAY`. Only pins and input caps
 *      do. A rate cannot reach a balance the route was not already moving, it is bounded above
 *      by `MAX_FEE_PPB` and below by the caller's own `minAmount`, and making it wait would put
 *      a day's delay on lowering a price for users as well as on raising one.
 */
contract RouterFeeClassTest is RouterFixture {
    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    function _classify(address token, DeSpellRouter.TokenClass tokenClass) private {
        vm.prank(OWNER);
        router.setTokenClass(token, tokenClass);
    }

    function _swap(uint256 amount, uint32 ratePpb, address referrer, uint32 sharePpb) private {
        uint256 routed = amount - router.quoteSwapFee(amount, ratePpb, address(tokenIn), address(tokenOut));
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(ratePpb, referrer, sharePpb),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();
    }

    function test_theFounderRatesAreTheConstants() public view {
        assertEq(router.STABLE_FEE_PPB(), 100_000, "stable is 0.01 percent");
        assertEq(router.MAJOR_FEE_PPB(), 500_000, "major is 0.05 percent");
        assertEq(router.OTHER_FEE_PPB(), 1_500_000, "other is 0.15 percent");
        assertEq(router.BRIDGE_FEE_PPB(), 100_000, "a bridge leg is 0.01 percent");
        assertEq(router.MIN_FEE_PPB(), router.STABLE_FEE_PPB(), "the floor is the cheapest class");
    }

    function test_aPairTakesTheWorseOfItsTwoClasses() public {
        // Unclassified on both sides is the default and the most expensive.
        assertEq(
            router.classRatePpb(address(tokenIn), address(tokenOut)),
            router.OTHER_FEE_PPB(),
            "two unclassified tokens"
        );

        _classify(address(tokenIn), DeSpellRouter.TokenClass.Stable);
        assertEq(
            router.classRatePpb(address(tokenIn), address(tokenOut)),
            router.OTHER_FEE_PPB(),
            "stable paired with an unclassified token is still other"
        );

        _classify(address(tokenOut), DeSpellRouter.TokenClass.Major);
        assertEq(
            router.classRatePpb(address(tokenIn), address(tokenOut)),
            router.MAJOR_FEE_PPB(),
            "stable with major is major"
        );
        assertEq(
            router.classRatePpb(address(tokenOut), address(tokenIn)),
            router.MAJOR_FEE_PPB(),
            "and the order of the two does not matter"
        );

        _classify(address(tokenOut), DeSpellRouter.TokenClass.Stable);
        assertEq(
            router.classRatePpb(address(tokenIn), address(tokenOut)),
            router.STABLE_FEE_PPB(),
            "stable with stable is stable"
        );
    }

    function test_theClassRateIsWhatTheRouteActuallyPays() public {
        _classify(address(tokenIn), DeSpellRouter.TokenClass.Stable);
        _classify(address(tokenOut), DeSpellRouter.TokenClass.Stable);

        uint256 amount = 1_000e18;
        _swap(amount, 0, address(0), 0);
        assertEq(
            tokenIn.balanceOf(FEE_RECIPIENT),
            0.1e18,
            "0.01 percent of 1,000e18"
        );
        _assertRouterEmpty();
    }

    function test_aCallerMayAskToPayMoreAndNeverLess() public {
        _classify(address(tokenIn), DeSpellRouter.TokenClass.Stable);
        _classify(address(tokenOut), DeSpellRouter.TokenClass.Stable);

        assertEq(
            router.effectiveSwapRatePpb(1, address(tokenIn), address(tokenOut)),
            router.STABLE_FEE_PPB(),
            "1 ppb clamps up to the class rate"
        );
        assertEq(
            router.effectiveSwapRatePpb(5_000_000, address(tokenIn), address(tokenOut)),
            5_000_000,
            "above the class rate passes through"
        );
        // Read the ceiling before the expectation: an external call between the cheat code and
        // the call under test consumes it.
        uint32 tooHigh = uint32(router.MAX_FEE_PPB() + 1);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.FeeRateTooHigh.selector, tooHigh)
        );
        router.effectiveSwapRatePpb(tooHigh, address(tokenIn), address(tokenOut));
    }

    function test_theBridgeRateIgnoresTheClassTable() public {
        // The bridge floor is flat, so classifying either token changes nothing.
        assertEq(router.effectiveBridgeRatePpb(0), router.BRIDGE_FEE_PPB(), "flat floor");
        _classify(address(tokenIn), DeSpellRouter.TokenClass.Other);
        assertEq(
            router.effectiveBridgeRatePpb(0),
            router.BRIDGE_FEE_PPB(),
            "still flat with an other token"
        );
        assertEq(router.effectiveBridgeRatePpb(9_000_000), 9_000_000, "and a higher ask passes");
    }

    function test_theFeeCapBindsAndZeroMeansUncapped() public {
        uint256 amount = 1_000e18;
        uint256 uncapped = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        assertEq(uncapped, 1.5e18, "0.15 percent, uncapped");

        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 0.4e18);
        assertEq(
            router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut)),
            0.4e18,
            "the quote is capped too"
        );

        _swap(amount, 0, address(0), 0);
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0.4e18, "the cap is what was taken");
        _assertRouterEmpty();

        // 0 is not a cap of zero, it is no cap at all.
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 0);
        assertEq(
            router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut)),
            uncapped,
            "back to uncapped"
        );
    }

    function test_theCapIsBelowTheRateOnlyWhenItBinds() public {
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 1_000e18);
        // A cap far above the fee changes nothing at all.
        assertEq(
            router.quoteSwapFee(1_000e18, 0, address(tokenIn), address(tokenOut)),
            1.5e18,
            "a cap above the fee is not a cap"
        );
    }

    function test_theReferrerShareComesOutOfTheCappedFee() public {
        uint256 amount = 1_000e18;
        uint32 share = router.MAX_REFERRER_PPB();
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 0.4e18);

        _swap(amount, 0, REFERRER, share);

        uint256 referrerCut = tokenIn.balanceOf(REFERRER);
        uint256 ourCut = tokenIn.balanceOf(FEE_RECIPIENT);
        assertEq(referrerCut, 0.2e18, "half of the capped fee");
        assertEq(referrerCut + ourCut, 0.4e18, "the two parts are the capped fee, not the raw one");
        _assertRouterEmpty();
    }

    function test_theCapAlsoBindsOnTheBridgePath() public {
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 0.05e18);
        assertEq(
            router.quoteBridgeFee(1_000e18, 0, address(tokenIn)),
            0.05e18,
            "0.01 percent of 1,000e18 is 0.1e18, and the cap is lower"
        );
    }

    function test_theClassTableAndTheCapsDoNotWaitAfterBootstrap() public {
        vm.prank(OWNER);
        router.finishBootstrap();

        // Both directions, immediately. Only pins and input caps wait.
        vm.prank(OWNER);
        router.setTokenClass(address(tokenIn), DeSpellRouter.TokenClass.Stable);
        assertEq(uint8(router.tokenClass(address(tokenIn))), uint8(DeSpellRouter.TokenClass.Stable));

        vm.prank(OWNER);
        router.setTokenClass(address(tokenIn), DeSpellRouter.TokenClass.Other);
        assertEq(uint8(router.tokenClass(address(tokenIn))), uint8(DeSpellRouter.TokenClass.Other));

        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 1);
        assertEq(router.feeCapByToken(address(tokenIn)), 1);

        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 0);
        assertEq(router.feeCapByToken(address(tokenIn)), 0);
    }

    function test_onlyTheOwnerMovesTheTableOrTheCaps() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setTokenClass(address(tokenIn), DeSpellRouter.TokenClass.Stable);

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setFeeCap(address(tokenIn), 1);
    }

    function testFuzz_theFeeIsNeverBelowTheMinimumAndNeverAboveTheCap(
        uint96 amountSeed,
        uint8 classSeed,
        uint96 capSeed
    ) public {
        uint256 amount = bound(uint256(amountSeed), 1, 1e24);
        DeSpellRouter.TokenClass tokenClass = DeSpellRouter.TokenClass(bound(classSeed, 0, 2));
        uint256 cap = bound(uint256(capSeed), 0, 1e21);
        _classify(address(tokenIn), tokenClass);
        _classify(address(tokenOut), tokenClass);
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), cap);

        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        uint256 uncapped = _ceilFee(amount, router.classRatePpb(address(tokenIn), address(tokenOut)));
        if (cap != 0 && uncapped > cap) {
            assertEq(fee, cap, "the cap binds");
        } else {
            assertEq(fee, uncapped, "the class rate, rounded up");
            assertGe(fee * PPB, amount * router.MIN_FEE_PPB(), "never below the minimum rate");
        }
        assertLe(fee, amount, "the fee never exceeds the amount");
    }
}
