// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";
import {MockOrderBridge, MockPayableTokenBridge} from "./RouterMocks.sol";

/**
 * @notice Regression cover for the two holes the 2026-09-15 adversarial review opened with a
 *         proof of concept: `H1` (nine unpinned offset words in the deBridge assertion) and
 *         `H2` (Stargate's `refundAddress` compared with nothing).
 * @dev Both were demonstrated as routes that **succeeded**. These tests assert the opposite:
 *      with the assertion lists `lib/router/debridge-dln.ts` and `lib/router/stargate.ts` now
 *      derive, the same calldata is refused before any balance moves. The control cases are
 *      kept, because a test that only proves a refusal cannot tell "the fix works" from "the
 *      fixture is broken".
 *
 *      The lists here are the production ones, word for word, and the golden vectors in
 *      `tests/fixtures/router-layout-hash-vectors.json` carry the same two hashes. That is
 *      what keeps this file honest: if the TypeScript side ever derives a different list, the
 *      vector test fails and this file's numbers stop matching the thing being shipped.
 */
abstract contract CanonicalEncodingBase is StdAssertions, StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bool public constant IS_TEST = true;

    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;
    uint8 internal constant NO_WORD = 0xff;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GUARDIAN = address(0x6A6D);
    address internal constant FEE_RECIPIENT = address(0xFEE5);
    address internal constant USER = address(0xB0B);
    address internal constant RECIPIENT = address(0xCAFE);
    address internal constant ATTACKER = address(0xBAD);

    uint256 internal constant PPB = 1_000_000_000;

    DeSpellRouter internal router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    /// @dev `router.SWAP_FLOOR_PPB()` read once. Reading it inside a test body would be an
    ///      external call, and an external call between `vm.prank`/`vm.expectRevert` and the
    ///      call under test consumes the cheat code.
    uint256 internal floorPpb;

    function _routed(uint256 amount) internal view returns (uint256) {
        return amount - _ceilFee(amount, floorPpb);
    }

    function _ceilFee(uint256 amount, uint256 ratePpb) internal pure returns (uint256) {
        return (amount * ratePpb + PPB - 1) / PPB;
    }

    function _fee() internal pure returns (DeSpellRouter.FeeSpec memory) {
        return DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0});
    }

    function _pull(address token, uint256 amount)
        internal
        pure
        returns (DeSpellRouter.Pull memory)
    {
        return DeSpellRouter.Pull({token: token, amount: amount});
    }

    /// @dev `capsEnforced` is true from the constructor and an unopened token has a cap of 0,
    ///      which means "not allowed". Every fixture here opens its input tokens while the
    ///      bootstrap window is still open, which is the order the deployment runbook asks for.
    function _openInputCaps(address first, address second) internal {
        vm.startPrank(OWNER);
        router.setInputCap(first, type(uint256).max);
        router.setInputCap(second, type(uint256).max);
        vm.stopPrank();
    }

    uint8 internal constant LAYOUT_LENGTH_WORD = 0xff;
    uint8 internal constant LAYOUT_RECIPIENT_FLAG = 0x80;

    function _word(uint8 word, uint256 value)
        internal
        pure
        returns (DeSpellRouter.LayoutWord memory)
    {
        return DeSpellRouter.LayoutWord({word: word, value: value});
    }

    function _spec(
        uint256 domainOrChainId,
        address target,
        address recipient,
        uint256 nativeFeeBudget,
        DeSpellRouter.LayoutWord[] memory layout
    ) internal pure returns (DeSpellRouter.BridgeSpec memory) {
        return DeSpellRouter.BridgeSpec({
            destinationDomainOrChainId: domainOrChainId,
            bridgeTarget: target,
            recipient: recipient,
            nativeFeeBudget: nativeFeeBudget,
            layout: layout
        });
    }
}

/**
 * @notice `H1`: the deBridge assertion now names every head offset at both levels, so an
 *         offset pointed at a forged tail is refused.
 * @dev The review's proof of concept used the ten word list this repository shipped before
 *      2026-09-15: the top level offset plus nine tail lengths at their canonical positions.
 *      With that list the router compared word 24 (`externalCall`'s length) and read zero
 *      while the decoder followed word 15 to a forged tail two words past the end and found a
 *      destination call. The complete list is 21 words and word 15 is one of them.
 */
contract RouterDlnLayoutForgeryTest is CanonicalEncodingBase {
    MockOrderBridge internal orderBridge;

    /// @dev deBridge's `takeChainId`, the only word its pin binds by number (`Q20` option 1).
    uint8 internal constant ORDER_CHAIN_WORD = 10;
    uint256 internal constant DESTINATION_CHAIN_ID = 42_161;
    uint256 internal constant ORDER_FIXED_NATIVE_FEE = 0.001 ether;

    /// @dev Word 29 starts at byte 29 * 32 = 928. Offsets inside `OrderCreation` are relative
    ///      to the tuple's own start, byte 0xC0 = 192, so 928 - 192 = 736 = 0x2E0.
    uint256 internal constant FORGED_TUPLE_RELATIVE_OFFSET = 0x2E0;
    uint256 internal constant ORDER_CANONICAL_CALLDATA_LENGTH = 4 + (29 * 32);

    function setUp() public {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        floorPpb = router.SWAP_FLOOR_PPB();
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        orderBridge = new MockOrderBridge();
        orderBridge.setFixedNativeFee(ORDER_FIXED_NATIVE_FEE);

        vm.startPrank(OWNER);
        router.setPin(
            address(orderBridge),
            MockOrderBridge.createSaltedOrder.selector,
            true,
            false,
            NO_WORD,
            ORDER_CHAIN_WORD,
            address(orderBridge).codehash,
            keccak256(abi.encode(_productionLayout())),
            address(0)
        );
        router.setPin(
            address(orderBridge),
            APPROVE_SELECTOR,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(orderBridge).codehash,
            bytes32(0),
            address(orderBridge)
        );
        vm.stopPrank();
        _openInputCaps(address(tokenIn), address(0));

        tokenIn.mint(USER, 10_000e18);
        vm.deal(USER, 10 ether);
    }

    /**
     * @dev Exactly what `routerLayoutForShape` derives for `DLN_CREATE_SALTED_ORDER_SHAPE`:
     *      ten head offsets (0, 2, 4, 5 at the top level and 8, 11, 13, 14, 15, 16 inside the
     *      tuple), the two reviewed constants (3 `referralCode`, 12 `givePatchAuthoritySrc`)
     *      and the nine tail lengths that place the offsets. The hash of this list is the
     *      `debridge-create-salted-order` golden vector.
     */
    function _productionLayout()
        internal
        pure
        returns (DeSpellRouter.LayoutWord[] memory layout)
    {
        layout = new DeSpellRouter.LayoutWord[](24);
        layout[0] = _word(0, 192);
        layout[1] = _word(2, 832);
        layout[2] = _word(3, 0);
        layout[3] = _word(4, 864);
        layout[4] = _word(5, 896);
        layout[5] = _word(8, 352);
        layout[6] = _word(11, 416);
        layout[7] = _word(12, 0);
        layout[8] = _word(13, 480);
        layout[9] = _word(14, 544);
        layout[10] = _word(15, 576);
        layout[11] = _word(16, 608);
        layout[12] = _word(17, 20);
        layout[13] = _word(19, 20);
        layout[14] = _word(21, 20);
        layout[15] = _word(23, 0);
        layout[16] = _word(24, 0);
        layout[17] = _word(25, 0);
        layout[18] = _word(26, 0);
        layout[19] = _word(27, 0);
        layout[20] = _word(28, 0);
        layout[21] = _word(LAYOUT_RECIPIENT_FLAG | 20, 0);
        layout[22] = _word(LAYOUT_RECIPIENT_FLAG | 22, 0);
        layout[23] = _word(LAYOUT_LENGTH_WORD, ORDER_CANONICAL_CALLDATA_LENGTH);
    }

    /// @dev The ten word list this repository shipped before the fix. Kept so the tests can
    ///      say, in one line, which list lets the forgery through.
    function _incompleteLayout()
        internal
        pure
        returns (DeSpellRouter.LayoutWord[] memory layout)
    {
        layout = new DeSpellRouter.LayoutWord[](10);
        layout[0] = _word(0, 192);
        layout[1] = _word(17, 20);
        layout[2] = _word(19, 20);
        layout[3] = _word(21, 20);
        layout[4] = _word(23, 0);
        layout[5] = _word(24, 0);
        layout[6] = _word(25, 0);
        layout[7] = _word(26, 0);
        layout[8] = _word(27, 0);
        layout[9] = _word(28, 0);
    }

    function _calls(uint256 amount, bytes memory orderData)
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
            value: ORDER_FIXED_NATIVE_FEE,
            data: orderData
        });
    }

    /// @dev The canonical order this route is reviewed for. Every optional field is empty and
    ///      `givePatchAuthoritySrc` is the zero address, which is what the shape declares.
    function _canonicalOrder(uint256 amount, address receiver)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(
            MockOrderBridge.createSaltedOrder,
            (
                MockOrderBridge.OrderCreation({
                    giveTokenAddress: address(tokenIn),
                    giveAmount: amount,
                    takeTokenAddress: abi.encodePacked(address(tokenOut)),
                    takeAmount: amount,
                    takeChainId: DESTINATION_CHAIN_ID,
                    receiverDst: abi.encodePacked(receiver),
                    givePatchAuthoritySrc: address(0),
                    orderAuthorityAddressDst: abi.encodePacked(receiver),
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
        );
    }

    /**
     * @dev A canonical order with one head word overwritten and a forged tail appended.
     *
     *      `forgedWord` is the offset the attacker moves (11 for `receiverDst`, 15 for
     *      `externalCall`); `tail` is what the decoder finds there. Every word the ten word
     *      list named keeps its reviewed value, which is exactly why that list was not an
     *      assertion about the call the target decodes.
     */
    function _forgedOrder(uint256 amount, uint8 forgedWord, bytes memory tail)
        internal
        view
        returns (bytes memory forged)
    {
        forged = _canonicalOrder(amount, RECIPIENT);
        uint256 start = 4 + (uint256(forgedWord) * 32);
        bytes32 offset = bytes32(FORGED_TUPLE_RELATIVE_OFFSET);
        for (uint256 index = 0; index < 32; ++index) {
            forged[start + index] = offset[index];
        }
        forged = bytes.concat(forged, tail);
    }

    /// @dev `bytes` holding the attacker's address: length 20, then the address left aligned.
    function _addressTail(address who) internal pure returns (bytes memory) {
        return abi.encodePacked(uint256(20), bytes32(bytes20(who)));
    }

    /// @dev `bytes` holding one word of destination call data.
    function _callTail() internal pure returns (bytes memory) {
        return abi.encodePacked(uint256(32), bytes32(uint256(0xdeadbeef)));
    }

    /// @dev The allowance is granted in its own prank so that a `vm.expectRevert` placed
    ///      immediately before `_runOrder` lands on `bridge` rather than on this approval.
    function _approveRouter(uint256 amount) internal {
        vm.prank(USER);
        tokenIn.approve(address(router), amount);
    }

    function _runOrder(uint256 amount, bytes memory orderData) internal {
        vm.prank(USER);
        router.bridge{value: ORDER_FIXED_NATIVE_FEE}(
            _pull(address(tokenIn), amount),
            _calls(_routed(amount), orderData),
            _fee(),
            _spec(
                DESTINATION_CHAIN_ID,
                address(orderBridge),
                RECIPIENT,
                ORDER_FIXED_NATIVE_FEE,
                _productionLayout()
            )
        );
    }

    function test_control_canonicalOrderReachesTheAnnouncedRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);

        _approveRouter(amountIn);
        _runOrder(amountIn, _canonicalOrder(routed, RECIPIENT));

        assertEq(
            orderBridge.lastReceiverDst(),
            abi.encodePacked(RECIPIENT),
            "the canonical order reached the announced recipient"
        );
        assertEq(orderBridge.lastExternalCall().length, 0, "no destination call was attached");
        assertEq(orderBridge.lastGivePatchAuthority(), address(0), "nobody may raise the give amount");
        assertEq(orderBridge.taken(), routed, "the order source pulled the routed amount");
        assertEq(address(router).balance, 0, "the router kept nothing");
    }

    function test_forgedReceiverOffsetIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _forgedOrder(routed, 11, _addressTail(ATTACKER));
        _approveRouter(amountIn);

        // Word 11 is `receiverDst`'s offset, 0x1A0 in a canonical encoding. The forgery points
        // it two words past the end of the reviewed body.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(11),
                uint256(416),
                FORGED_TUPLE_RELATIVE_OFFSET
            )
        );
        _runOrder(amountIn, forged);

        assertEq(orderBridge.taken(), 0, "the order source was never called");
        assertEq(tokenIn.balanceOf(USER), 10_000e18, "the caller kept every token");
    }

    function test_forgedExternalCallOffsetIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _forgedOrder(routed, 15, _callTail());
        _approveRouter(amountIn);

        // Word 15 is `externalCall`'s offset, 0x240 in a canonical encoding. Binding the
        // length word at the canonical position while leaving this one free was binding
        // nothing: an order can carry an arbitrary destination chain call.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(15),
                uint256(576),
                FORGED_TUPLE_RELATIVE_OFFSET
            )
        );
        _runOrder(amountIn, forged);

        assertEq(orderBridge.lastExternalCall().length, 0, "no destination call was attached");
    }

    /**
     * @notice The incomplete list is what let the forgery through, and the contract cannot be
     *         handed it any more.
     * @dev The pin commits to the hash of the complete list, so a route that offers the ten
     *      word list is refused on the hash before a single word is compared. That is the
     *      structural half of the fix: `lib/router/pins.ts` will not build the short list, and
     *      even a route that hand-assembles one cannot get it past the pin.
     */
    function test_theIncompleteListNoLongerMatchesThePin() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutHashMismatch.selector,
                keccak256(abi.encode(_productionLayout())),
                keccak256(abi.encode(_incompleteLayout()))
            )
        );
        router.bridge{value: ORDER_FIXED_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn),
            _calls(routed, _canonicalOrder(routed, RECIPIENT)),
            _fee(),
            _spec(
                DESTINATION_CHAIN_ID,
                address(orderBridge),
                RECIPIENT,
                ORDER_FIXED_NATIVE_FEE,
                _incompleteLayout()
            )
        );
        vm.stopPrank();
    }

    /// @dev The twenty one word list is comfortably under the ceiling the `L6` fix raised.
    function test_theProductionListFitsTheContractCeiling() public view {
        assertEq(_productionLayout().length, 24, "the complete deBridge assertion is 24 words");
        uint256 ceiling = router.MAX_LAYOUT_WORDS();
        assertLe(
            _productionLayout().length,
            ceiling,
            "the complete assertion has to fit, or the design keeps the incomplete one"
        );
    }
}

/**
 * @notice `H2`: Stargate's `refundAddress` is bound to the router, so the unspent native
 *         budget cannot leave with the route.
 * @dev The pool refunds `msg.value` minus its real fee to whatever address word 3 names. The
 *      router's `recipientWord` is the far-side recipient at word 5 and never looks at word 3,
 *      and `matchPinCalldata` compares only `constant` slots, so before 2026-09-15 that word
 *      was compared with nothing at all. The fix is a pin change: the assertion list binds
 *      word 3 to the router's own address, and the router's final sweep then returns the
 *      difference to the caller.
 */
contract RouterStargateRefundTest is CanonicalEncodingBase {
    MockPayableTokenBridge internal pool;

    uint8 internal constant POOL_DOMAIN_WORD = 4;
    uint8 internal constant POOL_RECIPIENT_WORD = 5;
    uint32 internal constant DESTINATION_EID = 30_110;

    /// @dev The pool keeps 10% of what it is sent and refunds the rest, standing in for a
    ///      quote that over-estimated the messaging fee.
    uint256 internal constant REFUND_BPS = 9_000;
    uint256 internal constant POOL_CANONICAL_CALLDATA_LENGTH = 4 + (14 * 32);

    function setUp() public {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        floorPpb = router.SWAP_FLOOR_PPB();
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        pool = new MockPayableTokenBridge(address(tokenIn));
        pool.setFeeRefundBps(REFUND_BPS);

        vm.startPrank(OWNER);
        router.setPin(
            address(pool),
            MockPayableTokenBridge.sendToken.selector,
            true,
            false,
            POOL_RECIPIENT_WORD,
            POOL_DOMAIN_WORD,
            address(pool).codehash,
            keccak256(abi.encode(_productionLayout())),
            address(0)
        );
        router.setPin(
            address(pool),
            APPROVE_SELECTOR,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(pool).codehash,
            bytes32(0),
            address(pool)
        );
        vm.stopPrank();
        _openInputCaps(address(tokenIn), address(0));

        tokenIn.mint(USER, 10_000e18);
        vm.deal(USER, 10 ether);
    }

    /**
     * @dev Exactly what `stargateSendTokenLayout(address(router))` derives: the four head
     *      offsets (0 for `SendParam`, 8, 9 and 10 for its three empty `bytes` tails), their
     *      three length words, the reviewed `lzTokenFee` zero at word 2, and `refundAddress`
     *      at word 3 bound to the router.
     */
    function _productionLayout()
        internal
        view
        returns (DeSpellRouter.LayoutWord[] memory layout)
    {
        layout = new DeSpellRouter.LayoutWord[](10);
        layout[0] = _word(0, 128);
        layout[1] = _word(2, 0);
        layout[2] = _word(3, uint256(uint160(address(router))));
        layout[3] = _word(8, 224);
        layout[4] = _word(9, 256);
        layout[5] = _word(10, 288);
        layout[6] = _word(11, 0);
        layout[7] = _word(12, 0);
        layout[8] = _word(13, 0);
        layout[9] = _word(LAYOUT_LENGTH_WORD, POOL_CANONICAL_CALLDATA_LENGTH);
    }

    function _sendTokenData(uint256 amount, address refundAddress)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(
            MockPayableTokenBridge.sendToken,
            (
                MockPayableTokenBridge.SendParam({
                    dstEid: DESTINATION_EID,
                    to: bytes32(uint256(uint160(RECIPIENT))),
                    amountLD: amount,
                    minAmountLD: amount,
                    extraOptions: "",
                    composeMsg: "",
                    oftCmd: ""
                }),
                MockPayableTokenBridge.MessagingFee({nativeFee: 0, lzTokenFee: 0}),
                refundAddress
            )
        );
    }

    /// @dev The allowance is granted in its own prank so that a `vm.expectRevert` placed
    ///      immediately before `_run` lands on `bridge` rather than on this approval.
    function _approveRouter(uint256 amount) internal {
        vm.prank(USER);
        tokenIn.approve(address(router), amount);
    }

    function _run(uint256 amountIn, uint256 budget, address refundAddress) internal {
        uint256 routed = _routed(amountIn);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), routed)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(pool),
            value: budget,
            data: _sendTokenData(routed, refundAddress)
        });

        vm.prank(USER);
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(),
            _spec(DESTINATION_EID, address(pool), RECIPIENT, budget, _productionLayout())
        );
    }

    function test_control_unspentBudgetReturnsToTheCaller() public {
        uint256 budget = 0.01 ether;
        uint256 before = USER.balance;

        _approveRouter(1_000e18);
        _run(1_000e18, budget, address(router));

        uint256 kept = (budget * (10_000 - REFUND_BPS)) / 10_000;
        assertEq(pool.lastRefundAddress(), address(router), "the refund came back to the router");
        assertEq(before - USER.balance, kept, "the caller paid only the fee the pool kept");
        assertEq(address(router).balance, 0, "the sweep emptied the router");
    }

    function test_unboundRefundAddressIsRefused() public {
        uint256 budget = 0.01 ether;
        uint256 before = ATTACKER.balance;

        _approveRouter(1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(3),
                uint256(uint160(address(router))),
                uint256(uint160(ATTACKER))
            )
        );
        _run(1_000e18, budget, ATTACKER);

        assertEq(ATTACKER.balance, before, "the unspent budget did not leave with the route");
        assertEq(pool.calls(), 0, "the pool was never called");
    }

    /// @dev `lzTokenFee` is a reviewed constant zero, and the derived list binds it too (`L1`).
    ///      A pool asked for a ZRO fee would try to pull a token the router does not hold.
    function test_nonZeroLzTokenFeeIsRefused() public {
        uint256 budget = 0.01 ether;
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), routed)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(pool),
            value: budget,
            data: abi.encodeCall(
                MockPayableTokenBridge.sendToken,
                (
                    MockPayableTokenBridge.SendParam({
                        dstEid: DESTINATION_EID,
                        to: bytes32(uint256(uint160(RECIPIENT))),
                        amountLD: routed,
                        minAmountLD: routed,
                        extraOptions: "",
                        composeMsg: "",
                        oftCmd: ""
                    }),
                    MockPayableTokenBridge.MessagingFee({nativeFee: 0, lzTokenFee: 1}),
                    address(router)
                )
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector, uint8(2), uint256(0), uint256(1)
            )
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(),
            _spec(DESTINATION_EID, address(pool), RECIPIENT, budget, _productionLayout())
        );
        vm.stopPrank();
    }

    /// @dev A non-empty `oftCmd` (Bus mode) moves the three tail offsets, so the list refuses
    ///      it without anyone having to name Bus.
    function test_nonEmptyOftCmdIsRefused() public {
        uint256 budget = 0.01 ether;
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), routed)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(pool),
            value: budget,
            data: abi.encodeCall(
                MockPayableTokenBridge.sendToken,
                (
                    MockPayableTokenBridge.SendParam({
                        dstEid: DESTINATION_EID,
                        to: bytes32(uint256(uint160(RECIPIENT))),
                        amountLD: routed,
                        minAmountLD: routed,
                        extraOptions: "",
                        composeMsg: "",
                        oftCmd: hex"01"
                    }),
                    MockPayableTokenBridge.MessagingFee({nativeFee: 0, lzTokenFee: 0}),
                    address(router)
                )
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        // `oftCmd` is the last tail, so its length word (13) is the one that changes.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector, uint8(13), uint256(0), uint256(1)
            )
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(),
            _spec(DESTINATION_EID, address(pool), RECIPIENT, budget, _productionLayout())
        );
        vm.stopPrank();
    }
}
