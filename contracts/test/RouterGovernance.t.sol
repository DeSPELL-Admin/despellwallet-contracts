// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockPinTarget} from "./RouterMocks.sol";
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
