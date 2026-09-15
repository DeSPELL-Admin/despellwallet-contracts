// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockOrderBridge, MockRouterDex, MockTokenMessenger} from "./RouterMocks.sol";
import {RouterFixture} from "./DeSpellRouter.t.sol";

/**
 * @title Router v1.2 pre-deployment audit, Solidity lane
 * @notice Every test in this file was written to decide one question about the immutable
 *         contract, and it is kept whether the answer was "closed" or "open".
 * @dev Naming. `test_gate_` re-proves one of the four deployment gates the 2026-09-13
 *      re-verification left open (`N8`, `N9`, `N25`, `L5`). `test_HOLE_` demonstrates a
 *      behaviour this audit believes is wrong, by asserting what the contract does today; the
 *      report says what the assertion becomes once the behaviour changes. `test_control_`
 *      proves the neighbouring case is safe, so a refusal cannot be mistaken for a broken
 *      fixture. Nothing in this file edits the contract.
 */
contract RouterAuditGatesTest is RouterFixture {
    address internal constant ATTACKER = address(0xBAD);
    address internal constant USER2 = address(0xB0B2);

    /// @dev The pinned bridge selector, taken from the mock rather than written as a literal.
    ///      It is a constant because a fuzz body must hold no external call between
    ///      `vm.expectRevert` and the call under test.
    bytes4 internal constant BURN_SELECTOR = MockTokenMessenger.depositForBurn.selector;

    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        tokenIn.mint(USER2, 1e30);
        vm.deal(USER, 1e24);
        vm.deal(USER2, 1e24);
    }

    // -- Gate N8: a bridge pin may only run through `bridge` ------------------

    /**
     * @notice `N8` closed. A pin that declares an argument word is refused by `swap` and by
     *         `deposit` before any balance moves, whatever the route around it looks like.
     * @dev The re-verification's proof of concept put a CCTP `depositForBurn` in a `swap`
     *      route with `minAmount = 0` and watched the whole input mint to the attacker on the
     *      far chain with no `Bridged` log. `contracts/DeSpellRouter.sol:1249` is the line
     *      that now refuses it, and it refuses on the pin rather than on the calldata, so the
     *      position in the route and the deposit bit cannot argue with it.
     */
    function testFuzz_gate_N8_bridgePinIsRefusedAtEveryPositionOfASwapRoute(
        uint8 lengthSeed,
        uint8 positionSeed
    ) public {
        uint256 length = 1 + (uint256(lengthSeed) % 4);
        uint256 position = uint256(positionSeed) % length;
        uint256 amountIn = 1_000e18;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](length);
        for (uint256 index = 0; index < length; ++index) {
            calls[index] = index == position
                ? _burnCall(amountIn, DESTINATION_DOMAIN, ATTACKER)
                : _fillerCall();
        }

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinIsBridgeOnly.selector, address(messenger), BURN_SELECTOR
            )
        );
        router.swap(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "the bridge ran through a door that has no BridgeSpec");
        assertEq(tokenIn.balanceOf(address(router)), 0, "the router kept input");
    }

    /**
     * @notice The fee-free door, same rule. The deposit bit is opened on the bridge pin for
     *         this test precisely so the refusal cannot be mistaken for the deposit check.
     * @dev `_checkPin` puts the bridge-only line above the deposit line
     *      (`contracts/DeSpellRouter.sol:1245-1251`) for that reason: it is a property of the
     *      pin, not a permission on a door, so opening the bit can never open this door.
     */
    function test_gate_N8_bridgePinIsRefusedOnDepositEvenWithTheDepositBitOpen() public {
        vm.prank(OWNER);
        router.setPin(
            address(messenger),
            BURN_SELECTOR,
            true,
            true,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(messenger).codehash,
            bytes32(0),
            address(0)
        );

        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = _burnCall(amountIn, DESTINATION_DOMAIN, ATTACKER);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinIsBridgeOnly.selector, address(messenger), BURN_SELECTOR
            )
        );
        router.deposit(_pull(address(tokenIn), amountIn), calls, _out(address(tokenOut), 0));
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "the fee-free door ran a bridge pin");
    }

    // -- Gate N9: a bridge pin may only be the last call ----------------------

    /**
     * @notice `N9` closed. Two bridge calls in one route is refused at the first of them, so
     *         there is no earlier transfer out of this chain for `_checkBridgeArguments` to
     *         miss and `Bridged.amountBridged` describes one call rather than a sum.
     * @dev `contracts/DeSpellRouter.sol:1163-1165`. The check lives in `_execute` because that
     *      is the only frame that knows where in the route a call sits.
     */
    function test_gate_N9_twoBridgeCallsInOneRouteAreRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), routed)
        });
        calls[1] = _burnCall(routed / 2, DESTINATION_DOMAIN, ATTACKER);
        calls[2] = _burnCall(routed / 2, DESTINATION_DOMAIN, RECIPIENT);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinNotLast.selector, uint256(1), address(messenger), BURN_SELECTOR
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "a bridge call ran before the one that was checked");
    }

    // -- Gate L5: a pin never points at an address without code ---------------

    /**
     * @notice `L5` closed, including the case the finding named as the reason it touched
     *         funds: a pin whose `codeHash` is `bytes32(0)` still requires code to be there.
     * @dev The re-verification's worry was a proxy that is later self-destructed. Cancun's
     *      EIP-6780 keeps `SELFDESTRUCT` from deleting code outside the creating transaction,
     *      so this test uses `vm.etch` to produce the same end state: an address that is
     *      pinned, carries `codeHash == 0`, and has no code. `contracts/DeSpellRouter.sol:1243`
     *      refuses it before the fee is taken, which is what makes the bridge path's missing
     *      output minimum survivable.
     */
    function test_gate_L5_zeroCodeHashPinStillRequiresCode() public {
        address proxy = address(0xDEAD0001);
        vm.etch(proxy, hex"600160005260206000f3");

        vm.prank(OWNER);
        router.setPin(
            proxy,
            BURN_SELECTOR,
            true,
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );

        // The proxy loses its code the way an upgrade-gone-wrong or a pre-Cancun selfdestruct
        // would leave it.
        vm.etch(proxy, hex"");

        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: proxy,
            value: 0,
            data: abi.encodeWithSelector(
                BURN_SELECTOR,
                amountIn,
                uint32(DESTINATION_DOMAIN),
                bytes32(uint256(uint160(RECIPIENT))),
                address(tokenIn),
                NO_DESTINATION_CALLER,
                uint256(0),
                uint32(2000)
            )
        });

        uint256 feeBefore = tokenIn.balanceOf(FEE_RECIPIENT);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinTargetHasNoCode.selector, proxy, BURN_SELECTOR
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), _bridgeTo(proxy, RECIPIENT)
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), feeBefore, "the caller paid a fee for nothing");
    }

    // -- Gate N25: self recipient on the bridge path --------------------------

    /**
     * @notice `N25` closed. `bridge` refuses a far-side recipient that is the router itself, by
     *         the same name `swap` has always used.
     * @dev The router has the same address on every chain (`FD5`, CREATE2 through the Arachnid
     *      proxy), so a CCTP burn addressed to `address(this)` minted the whole amount to the
     *      router on the destination chain. Nothing there could send it to the user: the owner
     *      has no function that moves a balance, and the first line of the next route's
     *      `_sweep` hands the balance to whoever routed next. The audit's demonstration ran
     *      that hand-off for real; the line in `_checkBridgeArguments` now stops it before the
     *      pull, so there is no balance to hand off.
     */
    function test_gate_N25_bridgeRefusesTheRouterAsTheFarSideRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 feeBefore = tokenIn.balanceOf(FEE_RECIPIENT);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SelfRecipientForbidden.selector));
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurnTo(routed, DESTINATION_DOMAIN, address(router)),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), address(router))
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "the messenger was never called");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), feeBefore, "the caller paid a fee for nothing");
    }

    /// @notice The same address on the same contract, one door over, is refused by name. This
    ///         is the asymmetry `N25` is about, not a claim that self-routing is exotic.
    function test_control_N25_swapRefusesTheRouterAsRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());

        DeSpellRouter.OutSpec memory out = DeSpellRouter.OutSpec({
            token: address(tokenOut),
            recipient: address(router),
            minAmount: 0,
            baselineAmount: 0,
            surplusSharePpb: 0
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SelfRecipientForbidden.selector));
        router.swap(_pull(address(tokenIn), amountIn), _approveAndSwap(routed), _fee(0, address(0), 0), out);
        vm.stopPrank();
    }

    /**
     * @notice The other half of `N25`: `bridgeTarget == address(this)` is refused by a line that
     *         says so, rather than only as the side effect of two other rules agreeing.
     * @dev `setPin` will not write a pin whose target is the router, so before 2026-09-15 this
     *      route ended at `TargetNotPinned`: the right outcome for the wrong reason. `bridge`
     *      now names it `SelfCallForbidden` at the index of the call, in the same block that
     *      compares the last target with the announcement and still before `_pull`.
     */
    function test_control_N25_bridgeTargetCannotBeTheRouterItself() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SelfPinForbidden.selector));
        router.setPin(
            address(router),
            BURN_SELECTOR,
            true,
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );

        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(router),
            value: 0,
            data: abi.encodeWithSelector(BURN_SELECTOR)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.SelfCallForbidden.selector, uint256(0)));
        router.bridge(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(router), RECIPIENT)
        );
        vm.stopPrank();
    }

    // -- New finding: `bridge` never asks whether the last call is a bridge ---

    /**
     * @notice `bridge` refuses a route whose last call is an ordinary swap pin, so a route that
     *         bridges nothing can no longer charge the bridge fee, write a `Bridged` log with
     *         an operator-chosen destination number, and leave the swap's output stranded in
     *         the router for the next caller to sweep.
     * @dev `_checkBridgeArguments` used to require only `pin.allowed`. A pin with no argument
     *      word satisfied that by announcing `recipient == address(0)`, and `_execute` only
     *      enforced the converse rule (a bridge pin may not sit anywhere but last). So the two
     *      rules together said "a bridge pin is last if it is present" and never "a bridge pin
     *      is present".
     *
     *      `bridge` has no `OutSpec`, so it has no `minAmount`, no output token and no
     *      `SelfRecipientForbidden`. Its sweep is `_sweep(pull.token, pull.token, msg.sender)`,
     *      which names the input twice; a token that is neither the input nor native is not in
     *      it. That is why the output of a swap run through this door did not come out.
     *
     *      `BridgePinRequired` is the mirror of the `N8` line and closes both halves at once:
     *      no fee is taken, and the second caller below finds nothing to sweep.
     */
    function test_gate_bridgeRefusesARouteThatBridgesNothing() public {
        uint256 amountIn = 1_000e18;
        uint256 madeUpDomain = 999_999;
        uint256 feeBefore = tokenIn.balanceOf(FEE_RECIPIENT);
        // Built before `vm.expectRevert`, because the cheat code applies to the next external
        // call and `_approveAndSwap` reads the floor off the router to size the swap.
        DeSpellRouter.Call[] memory calls =
            _approveAndSwap(amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB()));
        DeSpellRouter.BridgeSpec memory spec = _bridgeSpec(madeUpDomain, address(dex), address(0));

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinRequired.selector, address(dex), MockRouterDex.swap.selector
            )
        );
        router.bridge(_pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), spec);
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), feeBefore, "the caller paid a fee for nothing");
        assertEq(tokenOut.balanceOf(address(router)), 0, "no output was stranded in the router");

        // And with nothing stranded, the next caller takes away only its own output.
        uint256 second = 10e18;
        uint256 secondRouted = second - _ceilFee(second, router.OTHER_FEE_PPB());
        DeSpellRouter.OutSpec memory out = DeSpellRouter.OutSpec({
            token: address(tokenOut),
            recipient: USER2,
            minAmount: 0,
            baselineAmount: 0,
            surplusSharePpb: 0
        });

        vm.startPrank(USER2);
        tokenIn.approve(address(router), second);
        router.swap(_pull(address(tokenIn), second), _approveAndSwap(secondRouted), _fee(0, address(0), 0), out);
        vm.stopPrank();

        assertEq(tokenOut.balanceOf(USER2), secondRouted, "the next caller took only its own output");
        assertEq(tokenOut.balanceOf(address(router)), 0, "the router is empty");
    }

    /**
     * @notice The same door, used with a last call that moves nothing at all, is refused before
     *         the fee is taken.
     * @dev `approve` is checked by its spender, so the *target* of an approve is only required
     *      to have code. `_checkBridgeArguments` looks the pin up by `(target, selector)`
     *      instead, which for `approve` is the approve pin of whatever address the target
     *      happens to be. The vault is pinned as an approve spender and also implements
     *      `approve`, so the two lookups both succeeded on different pins and the route ran,
     *      charging the fee for a `Bridged` log that reported a bridge of zero. An approve pin
     *      declares no argument word, so `BridgePinRequired` closes this shape as well.
     */
    function test_gate_bridgeRefusesARouteThatMovesNothing() public {
        uint256 amountIn = 1_000e18;
        uint256 feeBefore = tokenIn.balanceOf(FEE_RECIPIENT);
        uint256 userBefore = tokenIn.balanceOf(USER);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), uint256(1))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinRequired.selector, address(vault), APPROVE_SELECTOR
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_DOMAIN, address(vault), address(0))
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), feeBefore, "a fee was taken for a route that did nothing");
        assertEq(tokenIn.balanceOf(USER), userBefore, "the caller lost part of the input");
    }

    // -- Runtime opcode sweep -------------------------------------------------

    /**
     * @notice The runtime code contains no DELEGATECALL, CALLCODE, SELFDESTRUCT, CREATE or
     *         CREATE2.
     * @dev `scripts/build-router.mjs` and `tests/router-contract.test.ts` sweep for the first
     *      two. The other three are the ones this audit was asked to check, and they matter
     *      for different reasons: SELFDESTRUCT would make "the router holds nothing" a
     *      statement about a contract that can stop existing, and CREATE/CREATE2 would give
     *      the contract a way to produce code whose behaviour no pin describes.
     */
    function test_runtimeCodeHasNoSelfdestructOrContractCreation() public view {
        bytes memory code = address(router).code;
        uint256 end = _metadataStart(code);
        uint256 index = 0;
        while (index < end) {
            uint8 op = uint8(code[index]);
            assertTrue(op != 0xf4, "DELEGATECALL found in runtime code");
            assertTrue(op != 0xf2, "CALLCODE found in runtime code");
            assertTrue(op != 0xff, "SELFDESTRUCT found in runtime code");
            assertTrue(op != 0xf0, "CREATE found in runtime code");
            assertTrue(op != 0xf5, "CREATE2 found in runtime code");
            if (op >= 0x60 && op <= 0x7f) index += uint256(op) - 0x5f + 1;
            else index += 1;
        }
        assertLt(code.length, 24_576, "EIP-170");
    }
}

// -- Helper contracts for the remaining cases --------------------------------

/// @notice A contract caller with no way to accept native, which is what a minimal ERC-4337
///         account without a `receive` looks like to the router's final sweep.
contract AuditSilentCaller {
    DeSpellRouter private immutable ROUTER;

    constructor(DeSpellRouter router_) {
        ROUTER = router_;
    }

    function approveRouter(address token, uint256 amount) external {
        (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, address(ROUTER), amount));
        require(ok, "approve failed");
    }

    function runBridge(
        DeSpellRouter.Pull calldata pull,
        DeSpellRouter.Call[] calldata calls,
        DeSpellRouter.FeeSpec calldata fee,
        DeSpellRouter.BridgeSpec calldata destination,
        uint256 value
    ) external payable returns (uint256) {
        return ROUTER.bridge{value: value}(pull, calls, fee, destination);
    }
}

/// @notice A pinned target that answers every call with a large return buffer. `_execute`
///         binds the return data to `bytes memory` on every call, success included, so the
///         memory expansion is paid whether or not anyone reads it.
contract AuditReturnBomb {
    uint256 public words;

    function setWords(uint256 value) external {
        words = value;
    }

    /// @dev `ping()` is what the route pins and calls.
    function ping() external view returns (bytes memory) {
        return new bytes(words * 32);
    }
}

/// @notice An ERC-20 whose `approve` refuses to write a zero, which is the shape
///         `_resetApprovals` documents as "the right failure".
contract AuditNoZeroApproveToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    error ZeroApproveRefused();

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (amount == 0) revert ZeroApproveRefused();
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice An ERC-20 whose 32 byte answer is a number the test picks: 2 for the dirty case
///         the decoder chokes on, 0 for the clean `false` the contract has a name for.
contract AuditDirtyBoolToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint256 public answer = 2;

    function setAnswer(uint256 value) external {
        answer = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (uint256) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return answer;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (uint256) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return answer;
    }
}

/**
 * @notice Token edge cases, contract callers, gas griefing, and the native fee budget's
 *         missing ceiling.
 */
contract RouterAuditEdgeCaseTest is RouterFixture {
    address internal constant ATTACKER = address(0xBAD);

    AuditReturnBomb internal bomb;
    AuditNoZeroApproveToken internal stubbornToken;
    AuditDirtyBoolToken internal dirtyToken;

    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);

        bomb = new AuditReturnBomb();
        stubbornToken = new AuditNoZeroApproveToken();
        dirtyToken = new AuditDirtyBoolToken();
        _openInputCap(address(dirtyToken));

        vm.startPrank(OWNER);
        router.setPin(
            address(bomb),
            AuditReturnBomb.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(bomb).codehash,
            bytes32(0),
            address(0)
        );
        vm.stopPrank();
    }

    /**
     * @notice A contract caller that cannot accept native loses the whole route rather than
     *         the refund. The bridge path is where this bites, because that is the only door
     *         that asks for native the caller does not spend.
     * @dev `_sweep` ends with `_sendNative(msg.sender, nativeLeft)` and reverts
     *      `NativeTransferFailed` when the caller has no way to take it
     *      (`contracts/DeSpellRouter.sol:1462-1467`, `:1493-1496`). That is the safe failure,
     *      not a loss, but it is a hard requirement on every smart account that is ever
     *      pointed at `bridge` with a `nativeFeeBudget`, and it is not written down anywhere a
     *      wallet integrator would read. A Kernel account has a `receive`; a hand-rolled
     *      ERC-4337 account need not.
     */
    function test_bridgeFromACallerThatCannotTakeItsRefundRevertsTheWholeRoute() public {
        AuditSilentCaller caller = new AuditSilentCaller(router);
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 budget = 0.01 ether;

        tokenIn.mint(address(caller), amountIn);
        caller.approveRouter(address(tokenIn), amountIn);
        pool.setFeeRefundBps(9_000);
        vm.deal(address(this), 1 ether);

        DeSpellRouter.Call[] memory calls = _approveAndSend(routed, budget);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NativeTransferFailed.selector, address(caller), (budget * 9_000) / 10_000
            )
        );
        caller.runBridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout()),
            budget
        );

        assertEq(pool.calls(), 0, "the route was rolled back in full");
    }

    /// @notice The same caller with no refund to take is fine, which is why the failure above
    ///         only shows up on the bridge path with a budget the bridge does not spend.
    function test_control_bridgeFromTheSameCallerSucceedsWhenThereIsNoRefund() public {
        AuditSilentCaller caller = new AuditSilentCaller(router);
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());

        tokenIn.mint(address(caller), amountIn);
        caller.approveRouter(address(tokenIn), amountIn);

        uint256 bridged = caller.runBridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT),
            0
        );

        assertEq(bridged, routed, "the CCTP route ran");
        assertEq(address(router).balance, 0, "the router kept nothing");
    }

    /**
     * @notice A pinned target can make every route that touches it cost an arbitrary amount of
     *         extra gas by returning a large buffer, even when the call succeeds.
     * @dev `_execute` writes `(bool ok, bytes memory returnData) = item.target.call(...)`
     *      (`contracts/DeSpellRouter.sol:1174`). Solidity copies the return data into memory
     *      unconditionally; `returnData` is only read on the failure branch. The quadratic part
     *      of memory expansion is what makes this worth naming: the measured numbers are in the
     *      report's gas table.
     */
    function test_gasGriefingByAPinnedTargetThatReturnsALargeBuffer() public {
        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(bomb),
            value: 0,
            data: abi.encodeWithSelector(AuditReturnBomb.ping.selector)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), type(uint128).max);

        bomb.setWords(0);
        uint256 quiet = gasleft();
        router.swap(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        quiet -= gasleft();

        bomb.setWords(16_384); // 512 KB
        uint256 loud = gasleft();
        router.swap(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        loud -= gasleft();
        vm.stopPrank();

        emit log_named_uint("swap gas, empty return", quiet);
        emit log_named_uint("swap gas, 512 KB return", loud);
        assertGt(loud, quiet * 4, "the return buffer is paid for on the success path too");
    }

    /**
     * @notice A token whose `approve` refuses to write a zero makes the whole route revert.
     * @dev Documented at `contracts/DeSpellRouter.sol:1406-1408` as the right failure, and it
     *      is: the route asked for an allowance it cannot give back. It is kept as a test
     *      because "the route reverts" and "the allowance survives" are the two possible
     *      outcomes and only one of them is safe.
     */
    function test_tokenThatRefusesAZeroApproveRevertsTheRouteRatherThanLeavingAnAllowance()
        public
    {
        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(stubbornToken),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), uint256(1e18))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.ApprovalResetFailed.selector, address(stubbornToken), address(dex)
            )
        );
        router.swap(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        assertEq(
            stubbornToken.allowance(address(router), address(dex)),
            0,
            "no allowance survived, because the route did not"
        );
    }

    /**
     * @notice A token that answers `transfer` or `transferFrom` with a 32 byte word that is
     *         neither 0 nor 1 is refused **by name**, with `TransferFromFailed`.
     * @dev This was `L3` of the 2026-09-15 Solidity audit, and the demonstration used to assert
     *      the opposite. `_transferSucceeded` ended in `abi.decode(data, (bool))`, and Solidity
     *      0.8's ABI decoder validates a `bool` with a bare `revert(0, 0)`, so the named error
     *      the three lines above it were written to produce never got the chance:
     *
     *          AuditDirtyBoolToken::transferFrom(...) -> 2
     *          DeSpellRouter::swap -> [Revert] EvmError: Revert        (zero bytes of data)
     *
     *      No value was ever at risk, because the route reverted either way. What was lost was
     *      every way to tell this apart from an out of gas, from a pinned target's own bare
     *      `revert()`, and from a wallet simulation that failed for an unrelated reason.
     *      `_transferSucceeded` now reads the word without the decoder and treats anything but 1
     *      as false, so this case and the clean `false` below produce the same named error.
     */
    function test_tokenReturningANonBooleanWordIsRefusedByName() public {
        dirtyToken.mint(USER, 1e30);
        uint256 amountIn = 1_000e18;

        vm.startPrank(USER);
        dirtyToken.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TransferFromFailed.selector, address(dirtyToken), USER, amountIn
            )
        );
        router.swap(
            _pull(address(dirtyToken), amountIn),
            _approveAndSwap(amountIn),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /// @notice The neighbouring case, for contrast: the same token returning a clean `false`
    ///         gets the named error the contract was written to produce. One value of one word
    ///         is the whole difference between a readable failure and a blank one.
    function test_control_tokenReturningACleanFalseRevertsByName() public {
        dirtyToken.mint(USER, 1e30);
        dirtyToken.setAnswer(0);
        uint256 amountIn = 1_000e18;

        vm.startPrank(USER);
        dirtyToken.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TransferFromFailed.selector, address(dirtyToken), USER, amountIn
            )
        );
        router.swap(
            _pull(address(dirtyToken), amountIn),
            _approveAndSwap(amountIn),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /**
     * @notice The native fee budget has no ceiling on chain. `bridge` will accept any
     *         `msg.value` a caller attaches as long as `BridgeSpec` announces the same number.
     * @dev Spec section 7.4 says `ROUTER_MAX_TX_USD` measures the pulled input and therefore
     *      does not cover a messaging fee, and puts the second ceiling
     *      (`BRIDGE_MAX_NATIVE_FEE_WEI`) in the server. So during the internal-only window the
     *      0.01 USD cap binds the input and nothing binds the native. Anyone who finds the
     *      address can call `bridge` directly; the contract is the half that cannot be
     *      redeployed, and it holds no ceiling at all.
     *
     *      This is not a loss: the budget the bridge does not spend comes back in the sweep.
     *      It is a statement about what the immutable half guarantees, which during an
     *      internal-only window is the only half an outsider is bound by.
     */
    function test_nativeFeeBudgetHasNoOnChainCeiling() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 absurdBudget = 100 ether;

        pool.setFeeRefundBps(10_000); // the pool keeps nothing
        vm.deal(USER, 1_000 ether);

        uint256 before = USER.balance;
        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge{value: absurdBudget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, absurdBudget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, absurdBudget, _poolLayout())
        );
        vm.stopPrank();

        assertEq(USER.balance, before, "the whole budget came back, and nothing bounded it");
        assertEq(address(router).balance, 0, "the router kept nothing");
    }
}

/**
 * @notice The five invariants this audit was asked to fuzz, written as property tests over the
 *         three entry points rather than as an invariant campaign, because each of them is a
 *         statement about one transaction rather than about a sequence.
 */
contract RouterAuditInvariantTest is RouterFixture {
    address internal constant ATTACKER = address(0xBAD);

    /// @dev Read once in `setUp`. Reading it inside a fuzz body is an external call per run.
    uint256 internal floorPpb;
    /// @dev 브릿지 레그는 등급 표를 묻지 않는다. 같은 자산을 체인만 옮기므로 0.01% 한 줄이다.
    uint256 internal bridgeFloorPpb;
    uint32 internal maxFeePpb;

    function setUp() public {
        _deployFixture();
        floorPpb = router.OTHER_FEE_PPB();
        bridgeFloorPpb = router.BRIDGE_FEE_PPB();
        maxFeePpb = router.MAX_FEE_PPB();
        tokenIn.mint(USER, 1e40);
        vm.deal(USER, 1e26);
    }

    /// @notice Invariant 1: the fee never exceeds the rate it was quoted at, and never exceeds
    ///         the amount. Rounding up is bounded by one unit, which is the whole of the
    ///         difference between this contract and the client mirror.
    function testFuzz_feeNeverExceedsTheRate(uint96 amountSeed, uint32 rateSeed) public view {
        uint256 amount = bound(uint256(amountSeed), 1, 1e30);
        uint32 rate = uint32(bound(uint256(rateSeed), 0, maxFeePpb));

        uint256 effective = router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut));
        uint256 fee = router.quoteSwapFee(amount, rate, address(tokenIn), address(tokenOut));

        assertLe(fee, (amount * effective) / PPB + 1, "fee exceeded the rate by more than the rounding");
        assertGe(fee, (amount * effective) / PPB, "fee fell below the rate");
        assertLe(fee, amount, "fee exceeded the amount it came out of");
        assertGe(effective, rate < floorPpb ? floorPpb : rate, "the rate was not clamped up");
        assertLe(effective, uint256(maxFeePpb), "the rate passed the ceiling");
    }

    /// @notice Invariant 2: the router's native balance is zero after every entry point, and
    ///         invariant 3: every pinned spender's allowance is back to zero. Both are asserted
    ///         on the same runs so the fuzzer only pays for the routes once.
    function testFuzz_swapLeavesNoNativeAndNoAllowance(uint96 amountSeed, uint32 rateSeed)
        public
    {
        uint256 amount = bound(uint256(amountSeed), 1e6, 1e24);
        uint32 rate = uint32(bound(uint256(rateSeed), 0, maxFeePpb));
        uint256 routed = amount - _ceilFee(amount, router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut)));
        vm.assume(routed != 0);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), routed)
        });
        // A third token neither swept nor routed, so `_resetApprovals` is the only thing that
        // can put this one back.
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(stray),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), routed)
        });
        calls[2] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.swap.selector, address(tokenIn), routed, address(tokenOut))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(_pull(address(tokenIn), amount), calls, _fee(rate, address(0), 0), _out(address(tokenOut), 0));
        vm.stopPrank();

        _assertNoNativeAndNoAllowance();
    }

    function testFuzz_depositLeavesNoNativeAndNoAllowance(uint96 amountSeed) public {
        uint256 amount = bound(uint256(amountSeed), 1e6, 1e24);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(vault),
            value: 0,
            data: abi.encodeWithSignature("deposit(uint256,address)", amount, address(router))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(vault), 0));
        vm.stopPrank();

        _assertNoNativeAndNoAllowance();
    }

    function testFuzz_nativeSwapLeavesNoNative(uint96 amountSeed) public {
        uint256 amount = bound(uint256(amountSeed), 1e12, 1e21);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: amount - _ceilFee(amount, floorPpb),
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        vm.prank(USER);
        router.swap{value: amount}(
            _pull(address(0), amount), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );

        _assertNoNativeAndNoAllowance();
    }

    /**
     * @notice Invariant 4: `amountBridged <= pulled - fee` on the ERC-20 pull, and invariant 5:
     *         `nativeSpent + refund == budget`, read off the `Bridged` log rather than
     *         recomputed, so the log is what is being checked.
     * @dev The two are one test because they are two readings of the same route. The ERC-20
     *      qualifier on invariant 4 is not a shortcut: for a native pull the input and the
     *      messaging fee are the same asset and the contract says so
     *      (`contracts/DeSpellRouter.sol:769-779`), so `amountBridged` there is
     *      `input + fee budget` and the inequality is false by construction, not by accident.
     *      The native-pull case is asserted in its own test below.
     */
    function testFuzz_bridgeAmountAndNativeBudgetAreBothAccountedFor(
        uint96 amountSeed,
        uint32 rateSeed,
        uint16 refundSeed,
        uint16 budgetSeed
    ) public {
        uint256 amount = bound(uint256(amountSeed), 1e9, 1e24);
        uint32 rate = uint32(bound(uint256(rateSeed), 0, maxFeePpb));
        uint256 refundBps = bound(uint256(refundSeed), 0, 10_000);
        uint256 budget = bound(uint256(budgetSeed), 0, 1e18);

        uint256 fee = _ceilFee(amount, router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut)));
        uint256 routed = amount - fee;
        vm.assume(routed != 0);
        pool.setFeeRefundBps(refundBps);

        uint256 balanceBefore = USER.balance;
        vm.recordLogs();
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 bridged = router.bridge{value: budget}(
            _pull(address(tokenIn), amount),
            _approveAndSend(routed, budget),
            _fee(rate, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();

        assertLe(bridged, amount - fee, "amountBridged exceeded what survived the fee");
        assertEq(address(router).balance, 0, "the router kept native");

        uint256 nativeSpent = _lastBridgedNativeSpent();
        uint256 refund = USER.balance + budget - balanceBefore;
        assertEq(nativeSpent + refund, budget, "nativeSpent + refund did not close on the budget");
        _assertNoNativeAndNoAllowance();
    }

    /// @notice The native-pull reading of the same sentence, spelled out because the inequality
    ///         above deliberately does not hold here.
    function testFuzz_nativeBridgeSpendsNoMoreThanTheInputPlusTheBudget(
        uint96 amountSeed,
        uint16 budgetSeed
    ) public {
        uint256 amount = bound(uint256(amountSeed), 1e12, 1e21);
        uint256 budget = bound(uint256(budgetSeed), 0, 1e15);
        uint256 fee = _ceilFee(amount, bridgeFloorPpb);

        uint256 balanceBefore = USER.balance;
        vm.recordLogs();
        vm.prank(USER);
        uint256 bridged = router.bridge{value: amount + budget}(
            _pull(address(0), amount),
            _nativeBridgeCall(amount - fee + budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_CHAIN_ID, address(nativeBridge), RECIPIENT, budget, _noLayout())
        );

        assertLe(bridged, amount - fee + budget, "the route spent more than the input plus the budget");
        assertEq(bridged, _lastBridgedNativeSpent(), "the two numbers the log reports are one number");
        assertEq(address(router).balance, 0, "the router kept native");
        assertEq(
            balanceBefore - USER.balance,
            fee + bridged - _nativeBridgeRefund(),
            "the caller paid the fee plus what actually left"
        );
    }

    function _nativeBridgeCall(uint256 value) internal view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(nativeBridge),
            value: value,
            data: abi.encodeWithSelector(
                bytes4(keccak256("bridgeNative(uint256,address)")), DESTINATION_CHAIN_ID, RECIPIENT
            )
        });
    }

    /// @dev The native bridge mock refunds nothing unless a test asks it to, so this is zero
    ///      in the fuzz above. It is a function rather than a literal so the shape of the
    ///      accounting sentence stays readable if the mock's rate is ever moved.
    function _nativeBridgeRefund() internal pure returns (uint256) {
        return 0;
    }

    /// @dev `nativeSpent` is the last of the eight non-indexed fields of `Bridged`.
    function _lastBridgedNativeSpent() internal returns (uint256 nativeSpent) {
        bytes32 topic = keccak256(
            "Bridged(address,address,uint256,uint256,uint256,address,uint256,address,address,uint256,uint256)"
        );
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 index = entries.length; index > 0; --index) {
            Vm.Log memory entry = entries[index - 1];
            if (entry.emitter != address(router) || entry.topics[0] != topic) continue;
            (,,,,,,, nativeSpent) = abi.decode(
                entry.data, (uint256, uint256, uint256, address, uint256, address, uint256, uint256)
            );
            return nativeSpent;
        }
        revert("no Bridged log");
    }

    function _assertNoNativeAndNoAllowance() internal view {
        assertEq(address(router).balance, 0, "the router kept native");
        address[4] memory tokens =
            [address(tokenIn), address(tokenOut), address(stray), address(weth)];
        address[5] memory spenders =
            [address(dex), address(vault), address(messenger), address(pool), address(orderBridge)];
        for (uint256 i = 0; i < tokens.length; ++i) {
            for (uint256 j = 0; j < spenders.length; ++j) {
                assertEq(
                    _allowanceOrZero(tokens[i], address(router), spenders[j]),
                    0,
                    "a route left an allowance on a pinned spender"
                );
            }
        }
    }
}

// -- The deBridge shape: a far-side recipient nothing on chain compares -------

/// @notice A caller whose `receive` tries to enter the router again, which is the shape a
///         reentrancy through the router's own refund would have to take.
contract AuditReentrantCaller {
    DeSpellRouter private immutable ROUTER;
    bool public armed;

    constructor(DeSpellRouter router_) {
        ROUTER = router_;
    }

    function arm(bool value) external {
        armed = value;
    }

    function approveRouter(address token, uint256 amount) external {
        (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, address(ROUTER), amount));
        require(ok, "approve failed");
    }

    function runBridge(
        DeSpellRouter.Pull calldata pull,
        DeSpellRouter.Call[] calldata calls,
        DeSpellRouter.FeeSpec calldata fee,
        DeSpellRouter.BridgeSpec calldata destination,
        uint256 value
    ) external payable returns (uint256) {
        return ROUTER.bridge{value: value}(pull, calls, fee, destination);
    }

    receive() external payable {
        if (!armed) return;
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](0);
        ROUTER.swap(
            DeSpellRouter.Pull({token: address(0), amount: 1}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(1),
                recipient: address(2),
                minAmount: 0,
                baselineAmount: 0,
                surplusSharePpb: 0
            })
        );
    }
}

/// @notice A registered referrer that tries to enter the router from inside the fee payment,
///         which happens **before** the route runs.
contract AuditReentrantReferrer {
    DeSpellRouter private immutable ROUTER;

    constructor(DeSpellRouter router_) {
        ROUTER = router_;
    }

    receive() external payable {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](0);
        ROUTER.swap(
            DeSpellRouter.Pull({token: address(0), amount: 1}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(1),
                recipient: address(2),
                minAmount: 0,
                baselineAmount: 0,
                surplusSharePpb: 0
            })
        );
    }
}

/**
 * @notice The two reentrancy surfaces that are not a pinned call: the referrer's fee payment,
 *         which runs before the route, and the caller's own refund, which runs after it.
 */
contract RouterAuditReentrancyTest is RouterFixture {
    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    /**
     * @notice A caller cannot use its own refund to re-enter, and the attempt costs it the
     *         whole route rather than leaving the router in a half state.
     * @dev `_sweep` forwards all gas to `msg.sender` (`contracts/DeSpellRouter.sol:1493-1496`)
     *      and the transient flag is still set, so the caller's `receive` really does run
     *      inside the router. `_enter` finds the flag and reverts `Reentrancy`; that bubbles
     *      out of the `receive`, `_sendNative` sees `ok == false`, and the route ends as
     *      `NativeTransferFailed`. Both halves matter: the guard is what refuses, and the
     *      unchecked-send-free `_sendNative` is what makes the refusal fatal instead of silent.
     */
    function test_callerCannotReenterThroughItsOwnRefund() public {
        AuditReentrantCaller caller = new AuditReentrantCaller(router);
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 budget = 0.01 ether;
        uint256 refund = (budget * 9_000) / 10_000;

        tokenIn.mint(address(caller), amountIn);
        caller.approveRouter(address(tokenIn), amountIn);
        caller.arm(true);
        pool.setFeeRefundBps(9_000);
        vm.deal(address(this), 1 ether);

        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.NativeTransferFailed.selector, address(caller), refund)
        );
        caller.runBridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout()),
            budget
        );

        assertEq(pool.calls(), 0, "the route was rolled back in full");
        assertEq(address(router).balance, 0, "the router kept nothing");
    }

    /// @notice The same caller, not armed, gets its refund. Without this the test above cannot
    ///         tell "reentrancy was refused" from "this caller never worked".
    function test_control_theSameCallerGetsItsRefundWhenItDoesNotReenter() public {
        AuditReentrantCaller caller = new AuditReentrantCaller(router);
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 budget = 0.01 ether;

        tokenIn.mint(address(caller), amountIn);
        caller.approveRouter(address(tokenIn), amountIn);
        caller.arm(false);
        pool.setFeeRefundBps(9_000);
        vm.deal(address(this), 1 ether);

        caller.runBridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout()),
            budget
        );

        assertEq(address(caller).balance, (budget * 9_000) / 10_000, "the refund arrived");
        assertEq(address(router).balance, 0, "the router kept nothing");
    }

    /**
     * @notice A registered referrer gets control before the route runs, and the guard holds
     *         there too.
     * @dev `_takeFee` pays the referrer with `_send`, which for a native input forwards all gas
     *      (`contracts/DeSpellRouter.sol:1122`). That is the earliest point in the transaction
     *      at which an address the caller named runs code, and it is before `_execute`. The
     *      referrer is owner-registered, so this is defence in depth rather than an open door;
     *      the test exists because "the guard covers the pinned calls" is a weaker sentence
     *      than "the guard covers every reentry", and only the second one is true.
     */
    function test_registeredReferrerCannotReenterFromTheFeePayment() public {
        AuditReentrantReferrer referrer = new AuditReentrantReferrer(router);
        vm.prank(OWNER);
        router.setReferrer(address(referrer), true);

        uint256 amountIn = 1 ether;
        // Every external read is hoisted above `vm.expectRevert`. A `router.X()` left inside
        // the call's argument list is itself the next call, and the cheat code lands on it.
        uint32 share = router.MAX_REFERRER_PPB();
        uint256 fee = _ceilFee(amountIn, router.OTHER_FEE_PPB());
        uint256 referrerAmount = (fee * uint256(share)) / PPB;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: amountIn - fee,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });
        DeSpellRouter.FeeSpec memory feeSpec = _fee(0, address(referrer), share);
        DeSpellRouter.OutSpec memory out = _out(address(tokenOut), 0);
        DeSpellRouter.Pull memory pull = _pull(address(0), amountIn);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NativeTransferFailed.selector, address(referrer), referrerAmount
            )
        );
        router.swap{value: amountIn}(pull, calls, feeSpec, out);
    }
}

// -- The deBridge shape: a far-side receiver nothing on chain compares --------

/// @notice The deBridge fixture, standing on its own so the pin carries the production
///         assertion list rather than the shorter one `RouterFixture` writes.
abstract contract CanonicalBase is RouterFixture {
    address internal constant DLN_ATTACKER = address(0xBAD);
    uint256 internal constant DLN_CHAIN_ID = 42_161;
    uint256 internal constant DLN_NATIVE_FEE = 0.001 ether;
    uint8 internal constant DLN_CHAIN_WORD = 10;

    uint256 internal floorPpb;

    function _deployOrderFixture() internal {
        _deployFixture();
        floorPpb = router.OTHER_FEE_PPB();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);

        // Re-pin the order source with the 21 word production list, replacing the fixture's
        // seven word one. The production list cannot name the receiver's data word, because a
        // layout is one constant list per pin and the receiver is per route.
        vm.prank(OWNER);
        router.setPin(
            address(orderBridge),
            MockOrderBridge.createSaltedOrder.selector,
            true,
            false,
            NO_WORD,
            DLN_CHAIN_WORD,
            address(orderBridge).codehash,
            _layoutHash(_productionLayout()),
            address(0)
        );
    }

    function _routed(uint256 amount) internal view returns (uint256) {
        return amount - _ceilFee(amount, floorPpb);
    }

    /// @dev Exactly `routerLayoutForShape(DLN_CREATE_SALTED_ORDER_SHAPE)`: ten head offsets at
    ///      both levels, the two reviewed constants, the nine tail lengths that place them, the
    ///      two recipient-flagged words, and the calldata length.
    function _productionLayout() internal pure returns (DeSpellRouter.LayoutWord[] memory layout) {
        layout = new DeSpellRouter.LayoutWord[](24);
        layout[0] = _layoutWord(0, 192);
        layout[1] = _layoutWord(2, 832);
        layout[2] = _layoutWord(3, 0);
        layout[3] = _layoutWord(4, 864);
        layout[4] = _layoutWord(5, 896);
        layout[5] = _layoutWord(8, 352);
        layout[6] = _layoutWord(11, 416);
        layout[7] = _layoutWord(12, 0);
        layout[8] = _layoutWord(13, 480);
        layout[9] = _layoutWord(14, 544);
        layout[10] = _layoutWord(15, 576);
        layout[11] = _layoutWord(16, 608);
        layout[12] = _layoutWord(17, 20);
        layout[13] = _layoutWord(19, 20);
        layout[14] = _layoutWord(21, 20);
        layout[15] = _layoutWord(23, 0);
        layout[16] = _layoutWord(24, 0);
        layout[17] = _layoutWord(25, 0);
        layout[18] = _layoutWord(26, 0);
        layout[19] = _layoutWord(27, 0);
        layout[20] = _layoutWord(28, 0);
        // `Q20` option 2, 2026-09-15: the two words that carry a far-side address are bound to
        // `BridgeSpec.recipient` rather than to a literal, and the call's whole length is bound
        // so nothing can ride behind the canonical encoding.
        layout[21] = _layoutWord(LAYOUT_RECIPIENT_FLAG | 20, 0);
        layout[22] = _layoutWord(LAYOUT_RECIPIENT_FLAG | 22, 0);
        layout[23] = _layoutWord(LAYOUT_LENGTH_WORD, ORDER_CANONICAL_CALLDATA_LENGTH);
    }

    function _orderCalls(uint256 amount, address receiverDst)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        return _orderCalls(amount, receiverDst, receiverDst);
    }

    function _orderCalls(uint256 amount, address receiverDst, address authorityDst)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(orderBridge), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(orderBridge),
            value: DLN_NATIVE_FEE,
            data: abi.encodeCall(
                MockOrderBridge.createSaltedOrder,
                (
                    MockOrderBridge.OrderCreation({
                        giveTokenAddress: address(tokenIn),
                        giveAmount: amount,
                        takeTokenAddress: abi.encodePacked(address(tokenOut)),
                        takeAmount: amount,
                        takeChainId: DLN_CHAIN_ID,
                        receiverDst: abi.encodePacked(receiverDst),
                        givePatchAuthoritySrc: address(0),
                        orderAuthorityAddressDst: abi.encodePacked(authorityDst),
                        allowedTakerDst: "",
                        externalCall: "",
                        allowedCancelBeneficiarySrc: ""
                    }),
                    uint64(1),
                    bytes(""),
                    uint32(0),
                    bytes(""),
                    bytes("")
                )
            )
        });
    }

    /// @dev `recipient` is the sixth non-indexed field of `Bridged`.
    function _loggedRecipient() internal returns (address recipient) {
        bytes32 topic = keccak256(
            "Bridged(address,address,uint256,uint256,uint256,address,uint256,address,address,uint256,uint256)"
        );
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 index = entries.length; index > 0; --index) {
            Vm.Log memory entry = entries[index - 1];
            if (entry.emitter != address(router) || entry.topics[0] != topic) continue;
            (,,,,, recipient,,) = abi.decode(
                entry.data, (uint256, uint256, uint256, address, uint256, address, uint256, uint256)
            );
            return recipient;
        }
        revert("no Bridged log");
    }
}

/**
 * @notice The deBridge shape, with the production assertion list, asking one question the
 *         `RouterCanonicalEncoding.t.sol` regression file does not: what does the contract
 *         guarantee about **who receives the money on the far chain**?
 * @dev Since 2026-09-15 it guarantees the same thing it guarantees for CCTP. A DLN order carries
 *      `receiverDst` and `orderAuthorityAddressDst` as `bytes`, so the words at their data
 *      positions hold left aligned `bytes20` while `_checkBridgeArguments` compares
 *      `_argumentWord(...)` with the right aligned `uint256(uint160(recipient))`. The two can
 *      never be equal, which is why the pin still sets `recipientWord = NO_ARGUMENT_WORD`. What
 *      changed is that the assertion list can now say "this word carries the announced
 *      recipient, left aligned": `LAYOUT_RECIPIENT_FLAG | 20` and `| 22`. The pin fixes which
 *      words, the route supplies the address, and `Bridged.recipient` names a checked value.
 */
contract RouterAuditOrderRecipientTest is CanonicalBase {
    function setUp() public {
        _deployOrderFixture();
    }

    /**
     * @notice A deBridge route addressed to an arbitrary far-side receiver is refused, and the
     *         one addressed to the announced recipient logs that recipient by name.
     * @dev Security claim 7 in the contract header reads "every route step that can send funds
     *      to another chain is a step whose recipient and destination were compared with what
     *      `BridgeSpec` announced". For this bridge only the destination was, and the contract
     *      was honest about it one level down at `BridgeRecipientUnverifiable` while the top
     *      level claim an integrator reads was not. `Q20` option 2 makes the claim true here.
     *
     *      Word 22 is the half that mattered most and that nothing compared at all: it is the
     *      address `DlnDestination` checks in `sendEvmOrderCancel` and `patchOrderTake`, so
     *      holding it is enough to lower the order's take amount to dust, fill it, and unlock
     *      the whole give amount back on this chain.
     */
    function test_gate_deBridgeFarSideReceiverIsBoundOnChain() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        DeSpellRouter.Call[] memory calls = _orderCalls(routed, DLN_ATTACKER);
        DeSpellRouter.BridgeSpec memory spec = _bridgeSpec(
            DLN_CHAIN_ID, address(orderBridge), RECIPIENT, DLN_NATIVE_FEE, _productionLayout()
        );

        vm.prank(USER);
        tokenIn.approve(address(router), amountIn);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(20),
                uint256(uint160(RECIPIENT)) << 96,
                uint256(uint160(DLN_ATTACKER)) << 96
            )
        );
        router.bridge{value: DLN_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), spec
        );

        assertEq(orderBridge.taken(), 0, "the order source was never called");
    }

    /// @notice The order authority is the second half of the same binding, and it was the word
    ///         no layer looked at before `Q20` option 2 (2026-09-15 bridge audit `C-C1`).
    function test_gate_deBridgeOrderAuthorityIsBoundOnChain() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        DeSpellRouter.Call[] memory calls = _orderCalls(routed, RECIPIENT, DLN_ATTACKER);
        DeSpellRouter.BridgeSpec memory spec = _bridgeSpec(
            DLN_CHAIN_ID, address(orderBridge), RECIPIENT, DLN_NATIVE_FEE, _productionLayout()
        );

        vm.prank(USER);
        tokenIn.approve(address(router), amountIn);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(22),
                uint256(uint160(RECIPIENT)) << 96,
                uint256(uint160(DLN_ATTACKER)) << 96
            )
        );
        router.bridge{value: DLN_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), spec
        );

        assertEq(orderBridge.taken(), 0, "the order source was never called");
    }

    /// @notice The control: the canonical order reaches the announced recipient and the log
    ///         names it, where before it named nobody.
    function test_control_deBridgeCanonicalOrderNamesItsRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);

        vm.prank(USER);
        tokenIn.approve(address(router), amountIn);

        vm.recordLogs();
        vm.prank(USER);
        router.bridge{value: DLN_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn),
            _orderCalls(routed, RECIPIENT),
            _fee(0, address(0), 0),
            _bridgeSpec(
                DLN_CHAIN_ID, address(orderBridge), RECIPIENT, DLN_NATIVE_FEE, _productionLayout()
            )
        );

        assertEq(
            orderBridge.lastReceiverDst(),
            abi.encodePacked(RECIPIENT),
            "the order went to the address the contract compared it with"
        );
        assertEq(orderBridge.taken(), routed, "the whole routed amount left");
        assertEq(_loggedRecipient(), RECIPIENT, "`Bridged.recipient` names the checked address");
    }

    /// @notice The destination chain id, by contrast, is bound: word 10 is the pin's
    ///         `domainWord`, and a route that disagrees with its own announcement is refused.
    ///         The asymmetry is exactly one field wide, which is what makes it a finding rather
    ///         than a design.
    function test_control_deBridgeDestinationChainIdIsBound() public {
        uint256 amountIn = 1_000e18;
        DeSpellRouter.Call[] memory calls = _orderCalls(_routed(amountIn), RECIPIENT);
        DeSpellRouter.BridgeSpec memory spec = _bridgeSpec(
            8_453, address(orderBridge), RECIPIENT, DLN_NATIVE_FEE, _productionLayout()
        );

        vm.prank(USER);
        tokenIn.approve(address(router), amountIn);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeDomainMismatch.selector, uint256(8_453), DLN_CHAIN_ID
            )
        );
        router.bridge{value: DLN_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn), calls, _fee(0, address(0), 0), spec
        );
    }
}
