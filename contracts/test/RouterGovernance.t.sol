// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";
import {MockPinTarget, MockRouterDex} from "./RouterMocks.sol";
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
        uint256 routed = amount - _ceilFee(amount, router.SWAP_FLOOR_PPB());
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
        assertEq(tokenOut.balanceOf(RECIPIENT), 1_000e18 - 2.5e18, "the ceiling itself routes");
    }

    function test_theNativeCapIsKeyedByTheZeroAddress() public {
        vm.prank(OWNER);
        router.setInputCap(address(0), 1 ether);
        assertEq(router.inputCaps(address(0)), 1 ether, "native is keyed the way Pull keys it");

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({
            target: address(dex),
            value: 1 ether - _ceilFee(1 ether, router.SWAP_FLOOR_PPB()),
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
        assertEq(tokenOut.balanceOf(RECIPIENT), 1_000e18 - 2.5e18, "and the route ran");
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
        uint256 routed = amount - _ceilFee(amount, router.SWAP_FLOOR_PPB());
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
