// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";
import {MockOrderBridge, MockTokenMessenger} from "./RouterMocks.sol";
import {CanonicalEncodingBase} from "./RouterCanonicalEncoding.t.sol";

/**
 * @notice The Solidity half of the 2026-09-15 pin differential audit.
 * @dev `tests/router-pin-differential-fuzz.test.ts` generates canonical calldata for every
 *      shipped shape, applies one mutation class at a time, and records which layer refuses
 *      it. That test measures the on-chain half through a pure mirror of `_checkBridgeLayout`,
 *      `_checkBridgeArguments` and `_argumentWord`, because `foundry.toml` sets `ffi = false`
 *      and the two worlds cannot be joined in one process.
 *
 *      This file is what makes the mirror trustworthy: the same mutation classes, as fixed
 *      vectors, run against the real contract. Each test is named for the verdict the
 *      TypeScript table records, so a change to either side breaks the pair rather than
 *      letting them drift apart.
 *
 *      Three of these tests assert a **success**. That is deliberate and it is the finding:
 *      trailing bytes, a tail's padding, and every value word the assertion list does not
 *      name are outside what this contract checks. Writing them down as passing tests is the
 *      only way the next reader learns it from the suite rather than from an incident.
 */
contract RouterPinMutationVectorsTest is CanonicalEncodingBase {
    MockOrderBridge internal orderBridge;
    MockTokenMessenger internal messenger;

    /// @dev `takeChainId`, the one word deBridge's pin binds by number (`Q20` option 1).
    uint8 internal constant ORDER_CHAIN_WORD = 10;
    uint256 internal constant DESTINATION_CHAIN_ID = 42_161;
    uint256 internal constant ORDER_FIXED_NATIVE_FEE = 0.001 ether;

    /// @dev CCTP's `depositForBurn` head is entirely static, so its pin carries no assertion.
    uint8 internal constant CCTP_DOMAIN_WORD = 1;
    uint8 internal constant CCTP_RECIPIENT_WORD = 2;
    uint8 internal constant CCTP_DESTINATION_CALLER_WORD = 4;
    uint8 internal constant CCTP_MAX_FEE_WORD = 5;
    uint32 internal constant CCTP_DOMAIN = 3;

    /// @dev The golden `debridge-create-salted-order` vector in
    ///      `tests/fixtures/router-layout-hash-vectors.json`.
    bytes32 internal constant DLN_GOLDEN_LAYOUT_HASH =
        0xe76b0611bc54a69626e4b2a70473e04253404da39d983f0b3fdf1cc4df64683f;

    function setUp() public {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        floorPpb = router.SWAP_FLOOR_PPB();
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        orderBridge = new MockOrderBridge();
        orderBridge.setFixedNativeFee(ORDER_FIXED_NATIVE_FEE);
        messenger = new MockTokenMessenger();

        vm.startPrank(OWNER);
        router.setPin(
            address(orderBridge),
            MockOrderBridge.createSaltedOrder.selector,
            true,
            false,
            NO_WORD,
            ORDER_CHAIN_WORD,
            address(orderBridge).codehash,
            keccak256(abi.encode(_dlnLayout())),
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
        router.setPin(
            address(messenger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(messenger).codehash,
            // A fully static head has no offset to forge, so `routerLayoutForShape` returns an
            // empty list and `assertPinIsRepresentable` refuses a pin that carries one.
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(messenger),
            APPROVE_SELECTOR,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(messenger).codehash,
            bytes32(0),
            address(messenger)
        );
        vm.stopPrank();

        tokenIn.mint(USER, 10_000e18);
        vm.deal(USER, 10 ether);
    }

    // ── deBridge ────────────────────────────────────────────────────────────

    uint256 internal constant ORDER_CANONICAL_CALLDATA_LENGTH = 4 + (29 * 32);
    uint256 internal constant CCTP_CANONICAL_CALLDATA_LENGTH = 4 + (7 * 32);

    /// @dev Word for word what `routerLayoutForShape` derives for `createSaltedOrder`.
    function _dlnLayout() internal pure returns (DeSpellRouter.LayoutWord[] memory layout) {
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

    function _order(uint256 amount, address receiver) internal view returns (bytes memory) {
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

    /// @dev Overwrites one 32 byte argument word, counted from 0 after the selector.
    function _setWord(bytes memory data, uint8 wordIndex, uint256 value)
        internal
        pure
        returns (bytes memory)
    {
        uint256 start = 4 + (uint256(wordIndex) * 32);
        bytes32 encoded = bytes32(value);
        for (uint256 index = 0; index < 32; ++index) {
            data[start + index] = encoded[index];
        }
        return data;
    }

    function _dlnCalls(uint256 amount, bytes memory orderData)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(orderBridge), amount)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(orderBridge),
            value: ORDER_FIXED_NATIVE_FEE,
            data: orderData
        });
    }

    function _approveRouter(uint256 amount) internal {
        vm.prank(USER);
        tokenIn.approve(address(router), amount);
    }

    function _runOrder(uint256 amount, bytes memory orderData) internal {
        vm.prank(USER);
        router.bridge{value: ORDER_FIXED_NATIVE_FEE}(
            _pull(address(tokenIn), amount),
            _dlnCalls(_routed(amount), orderData),
            _fee(),
            _spec(
                DESTINATION_CHAIN_ID,
                address(orderBridge),
                RECIPIENT,
                ORDER_FIXED_NATIVE_FEE,
                _dlnLayout()
            )
        );
    }

    function test_theDerivedListStillHashesToTheGoldenVector() public pure {
        assertEq(
            keccak256(abi.encode(_dlnLayout())),
            DLN_GOLDEN_LAYOUT_HASH,
            "the 24 word list is not the committed golden vector"
        );
    }

    /// @dev Mutation `path_offset_to_duplicated_tail`. The TypeScript table records `chain`.
    function test_pathOffsetMovedToADuplicatedTailIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        // Word 29 starts at byte 928; offsets inside `OrderCreation` are relative to byte 192.
        uint256 forgedRelative = 928 - 192;
        bytes memory forged = _setWord(_order(routed, RECIPIENT), 8, forgedRelative);
        forged = bytes.concat(forged, abi.encodePacked(uint256(20), bytes32(bytes20(ATTACKER))));
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector, uint8(8), uint256(352), forgedRelative
            )
        );
        _runOrder(amountIn, forged);
    }

    /// @dev Mutation `reorder_tails`. Two empty tails swap places, so the call still decodes.
    function test_reorderedTailsAreRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _order(routed, RECIPIENT);
        forged = _setWord(forged, 15, 608);
        forged = _setWord(forged, 16, 576);
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector, uint8(15), uint256(576), uint256(608)
            )
        );
        _runOrder(amountIn, forged);
    }

    /// @dev Mutation `length_word_changed`: 20 becomes 32 and the padded data word stays.
    function test_lengthWordChangedWithPaddingKeptIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _setWord(_order(routed, RECIPIENT), 17, 32);
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector, uint8(17), uint256(20), uint256(32)
            )
        );
        _runOrder(amountIn, forged);
    }

    /// @dev Mutation `domain_word_changed`.
    function test_domainWordChangedIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _setWord(_order(routed, RECIPIENT), ORDER_CHAIN_WORD, 8_453);
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeDomainMismatch.selector, DESTINATION_CHAIN_ID, uint256(8_453)
            )
        );
        _runOrder(amountIn, forged);
    }

    /**
     * @dev Mutation `trailing_bytes`, which the TypeScript table used to record as `none`:
     *      neither layer refused it. `matchPinCalldata` treats the word count as a lower bound
     *      once a shape has a dynamic head, and the contract compared `data.length` with
     *      nothing. Harmless for an ABI decoder, which stops at the head, but it meant "byte
     *      for byte the reviewed call" was not what either layer enforced. The assertion list
     *      now carries the canonical length as its own entry (`M-B`), so it is.
     */
    function test_trailingBytesAreRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory padded = bytes.concat(_order(routed, RECIPIENT), abi.encodePacked(uint256(0xdead)));
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeCallDataLengthMismatch.selector,
                ORDER_CANONICAL_CALLDATA_LENGTH,
                ORDER_CANONICAL_CALLDATA_LENGTH + 32
            )
        );
        _runOrder(amountIn, padded);

        assertEq(orderBridge.taken(), 0, "the order source was never called");
    }

    /**
     * @dev Mutation `amount_word_changed` on the destination side. Word 18 is the data word of
     *      `takeTokenAddress`: the assertion list binds its offset (8) and its length (17) but
     *      never the 20 bytes themselves, and the router has no `BridgeSpec` field for them.
     *      So the destination token of a deBridge order stays a value the contract cannot bind:
     *      it changes per route and `BridgeSpec` has no field it could be compared with. The
     *      two words that **can** be bound that way, 20 and 22, are recipient-flagged entries
     *      since `Q20` option 2; this one is checked off chain by `verifyRouterBridgeBytes`
     *      against the adapter's own quote instead.
     */
    function test_theUnboundTakeTokenDataWordIsAccepted() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged =
            _setWord(_order(routed, RECIPIENT), 18, uint256(uint160(ATTACKER)) << 96);
        _approveRouter(amountIn);
        _runOrder(amountIn, forged);

        assertEq(orderBridge.taken(), routed, "the order was created with a substituted take token");
    }

    /**
     * @dev Mutation `non_minimal_padding`. A 20 byte `bytes` tail leaves 12 bytes of padding
     *      that no layer used to inspect. The decoded value is the same either way, so this was
     *      recorded as harmless. It is refused now for a different reason: word 20 is a
     *      recipient-flagged entry, and that entry compares the **whole word** with the
     *      announced address left aligned, so the padding has to be zero as well.
     */
    function test_nonMinimalPaddingInATailIsRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        uint256 dirty = (uint256(uint160(RECIPIENT)) << 96) | 0xffffffff;
        bytes memory forged = _setWord(_order(routed, RECIPIENT), 20, dirty);
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                uint8(20),
                uint256(uint160(RECIPIENT)) << 96,
                dirty
            )
        );
        _runOrder(amountIn, forged);

        assertEq(orderBridge.taken(), 0, "the order source was never called");
    }

    // ── CCTP ────────────────────────────────────────────────────────────────

    function _burn(uint256 amount, address recipient) internal view returns (bytes memory) {
        return abi.encodeCall(
            MockTokenMessenger.depositForBurn,
            (
                amount,
                CCTP_DOMAIN,
                bytes32(uint256(uint160(recipient))),
                address(tokenIn),
                bytes32(0),
                0,
                uint32(1_000)
            )
        );
    }

    function _cctpCalls(uint256 amount, bytes memory burnData)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amount)
        });
        calls[1] = DeSpellRouter.Call({target: address(messenger), value: 0, data: burnData});
    }

    function _runBurn(uint256 amount, bytes memory burnData) internal {
        vm.prank(USER);
        router.bridge(
            _pull(address(tokenIn), amount),
            _cctpCalls(_routed(amount), burnData),
            _fee(),
            _spec(
                CCTP_DOMAIN,
                address(messenger),
                RECIPIENT,
                0,
                new DeSpellRouter.LayoutWord[](0)
            )
        );
    }

    function test_control_theCanonicalBurnReachesTheAnnouncedRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        _approveRouter(amountIn);
        _runBurn(amountIn, _burn(routed, RECIPIENT));

        assertEq(messenger.lastMintRecipient(), bytes32(uint256(uint160(RECIPIENT))), "recipient");
        assertEq(messenger.lastDestinationCaller(), bytes32(0), "the reviewed constant held");
        assertEq(uint256(messenger.lastDestinationDomain()), uint256(CCTP_DOMAIN), "domain");
    }

    /**
     * @dev **The reviewed `constant` word is enforced off chain only.**
     *
     *      `CCTP_DEPOSIT_FOR_BURN_SHAPE` declares word 4 (`destinationCaller`) as a `constant`
     *      of 32 zero bytes, and `matchPinCalldata` compares it. On chain nothing does:
     *      `routerLayoutForShape` returns an empty list for a fully static head, so the pin's
     *      `layoutHash` is `bytes32(0)`, `_checkBridgeLayout` returns immediately, and
     *      `assertPinIsRepresentable` refuses any attempt to give such a pin a list. A route
     *      assembler that is compromised or wrong can therefore name an arbitrary
     *      `destinationCaller` and the transfer still leaves this chain: the mint on the
     *      destination becomes callable by that address alone.
     */
    function test_cctp_theReviewedConstantWordIsNotBoundOnChain() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _setWord(
            _burn(routed, RECIPIENT), CCTP_DESTINATION_CALLER_WORD, uint256(uint160(ATTACKER))
        );
        _approveRouter(amountIn);
        _runBurn(amountIn, forged);

        assertEq(
            messenger.lastDestinationCaller(),
            bytes32(uint256(uint160(ATTACKER))),
            "an unreviewed destinationCaller reached the bridge"
        );
        assertEq(messenger.lastMintRecipient(), bytes32(uint256(uint160(RECIPIENT))), "recipient held");
    }

    /**
     * @dev The same shape of gap for a value word: `maxFee` is `max_fee` in the vocabulary,
     *      which binds nothing, and `BridgeSpec` has no field for it. Raising it to the whole
     *      routed amount is accepted, and on real CCTP that is the ceiling a fast-transfer
     *      relayer may take.
     */
    function test_cctp_theMaxFeeWordIsUnboundOnBothLayers() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _setWord(_burn(routed, RECIPIENT), CCTP_MAX_FEE_WORD, routed);
        _approveRouter(amountIn);
        _runBurn(amountIn, forged);

        assertEq(messenger.lastMaxFee(), routed, "the whole routed amount was offered as fee");
    }

    /**
     * @dev **The fix for the test above is a pin change, not a contract change.**
     *
     *      `setPin` only forbids a `layoutHash` when *both* word numbers are
     *      `NO_ARGUMENT_WORD` (`PinLayoutWithoutArgumentWord`). CCTP's pin declares two, so
     *      the deployed contract already accepts a constants-only assertion list for it and
     *      `_checkBridgeLayout` compares every word in it. What refuses to build such a list
     *      today is `lib/router/pins.ts`: `routerLayoutForShape` returns an empty list for a
     *      shape with no dynamic head word, and `assertPinIsRepresentable` throws
     *      "a layout assertion would be a claim nothing needs" if one is attached anyway.
     *
     *      This test re-pins the messenger with the one word list that shape's `constant`
     *      already states, and the same forged calldata is refused. The router about to be
     *      frozen needs no change for this.
     */
    function test_cctp_aConstantsOnlyLayoutWouldBindTheReviewedWord() public {
        DeSpellRouter.LayoutWord[] memory layout = new DeSpellRouter.LayoutWord[](1);
        layout[0] = _word(CCTP_DESTINATION_CALLER_WORD, 0);

        vm.prank(OWNER);
        router.setPin(
            address(messenger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(messenger).codehash,
            keccak256(abi.encode(layout)),
            address(0)
        );

        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory forged = _setWord(
            _burn(routed, RECIPIENT), CCTP_DESTINATION_CALLER_WORD, uint256(uint160(ATTACKER))
        );
        _approveRouter(amountIn);

        DeSpellRouter.Call[] memory calls = _cctpCalls(routed, forged);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                CCTP_DESTINATION_CALLER_WORD,
                uint256(0),
                uint256(uint160(ATTACKER))
            )
        );
        vm.prank(USER);
        router.bridge(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(),
            _spec(CCTP_DOMAIN, address(messenger), RECIPIENT, 0, layout)
        );
    }

    /// @dev Trailing bytes on a fully static head: refused off chain, accepted on chain.
    function test_cctp_trailingBytesAreAcceptedOnChain() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        bytes memory padded =
            bytes.concat(_burn(routed, RECIPIENT), abi.encodePacked(uint256(0xdead)));
        _approveRouter(amountIn);
        _runBurn(amountIn, padded);

        assertEq(messenger.calls(), 1, "the padded call still ran");
    }

    /// @dev The recipient word is compared as a whole 32 byte word, so upper-byte rubbish fails.
    function test_cctp_dirtyHighBytesOnTheRecipientWordAreRefused() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = _routed(amountIn);
        uint256 dirty = uint256(uint160(RECIPIENT)) | (uint256(1) << 200);
        bytes memory forged = _setWord(_burn(routed, RECIPIENT), CCTP_RECIPIENT_WORD, dirty);
        _approveRouter(amountIn);

        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.BridgeRecipientMismatch.selector, RECIPIENT, dirty)
        );
        _runBurn(amountIn, forged);
    }
}
