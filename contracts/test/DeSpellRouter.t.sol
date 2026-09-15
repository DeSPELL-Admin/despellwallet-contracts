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
    MockNativeBouncer,
    MockNativeBridge,
    MockNativeRejector,
    MockOrderBridge,
    MockPayableTokenBridge,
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
    /// @dev `DeSpellRouter.LAYOUT_LENGTH_WORD` and `DeSpellRouter.LAYOUT_RECIPIENT_FLAG`, and
    ///      the canonical calldata length of the two bridge entry points the vectors describe.
    uint8 internal constant LAYOUT_LENGTH_WORD = 0xff;
    uint8 internal constant LAYOUT_RECIPIENT_FLAG = 0x80;
    /// @dev Stargate `sendToken`: four head words, `SendParam`'s seven, and one length word for
    ///      each of its three empty `bytes` tails, plus the 4 byte selector.
    uint256 internal constant POOL_CANONICAL_CALLDATA_LENGTH = 4 + (14 * 32);
    /// @dev deBridge `createSaltedOrder`: six head words, the tuple's eleven, the three 20 byte
    ///      tails at two words each, six empty tails at one word each, plus the selector.
    uint256 internal constant ORDER_CANONICAL_CALLDATA_LENGTH = 4 + (29 * 32);

    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Marks the contract as a test for the runner.
    bool public constant IS_TEST = true;

    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;

    /// @dev The two selectors `setPin` refuses outright, spelled out here so the tests name
    ///      the same literals the contract does.
    bytes4 internal constant TRANSFER_SELECTOR = 0xa9059cbb;
    bytes4 internal constant TRANSFER_FROM_SELECTOR = 0x23b872dd;

    /// @dev `DeSpellRouter.NO_ARGUMENT_WORD`: "this selector has no such argument".
    uint8 internal constant NO_WORD = 0xff;

    /// @dev PUSH aware linear sweep for DELEGATECALL (0xf4) and CALLCODE (0xf2). Skipping the
    ///      immediate data of PUSH1..PUSH32 is what stops a constant that happens to contain
    ///      0xf4 from being read as an opcode. `scripts/build-router.mjs` runs the same sweep
    ///      over the compiled artifact and stops at the same place.
    ///
    ///      The sweep stops before the CBOR metadata trailer, because that region is data and
    ///      not code. Reading it as opcodes made this assertion a lottery that every source
    ///      edit re-rolled: the ipfs hash changes with the source, and on 2026-09-13 one of
    ///      its bytes landed on an offset the sweep read as DELEGATECALL.
    function _assertNoDelegateCall(bytes memory code) internal pure {
        uint256 end = _metadataStart(code);
        uint256 index = 0;
        while (index < end) {
            uint8 op = uint8(code[index]);
            assertTrue(op != 0xf4, "DELEGATECALL found in runtime code");
            assertTrue(op != 0xf2, "CALLCODE found in runtime code");
            if (op >= 0x60 && op <= 0x7f) index += uint256(op) - 0x5f + 1;
            else index += 1;
        }
    }

    /// @dev Where solc's CBOR metadata trailer starts. The last two bytes hold its length, and
    ///      a recognised trailer opens with a CBOR map marker. Anything this cannot recognise
    ///      is swept in full rather than trusted, so a missing trailer never creates a region
    ///      nobody looked at.
    function _metadataStart(bytes memory code) internal pure returns (uint256) {
        if (code.length < 3) return code.length;
        uint256 declared =
            (uint256(uint8(code[code.length - 2])) << 8) | uint256(uint8(code[code.length - 1]));
        if (declared + 2 >= code.length) return code.length;
        uint256 start = code.length - 2 - declared;
        uint8 marker = uint8(code[start]);
        if (marker != 0xa2 && marker != 0xa3) return code.length;
        return start;
    }

    /// @dev `allowance` read through a staticcall, so a target that is not a token answers 0
    ///      instead of reverting inside an assertion.
    function _allowanceOrZero(address token, address holder, address spender)
        internal
        view
        returns (uint256)
    {
        (bool ok, bytes memory data) =
            token.staticcall(abi.encodeWithSelector(0xdd62ed3e, holder, spender));
        if (!ok || data.length < 32) return 0;
        return abi.decode(data, (uint256));
    }
}

/// @notice Everything the router tests need on chain, wired once.
abstract contract RouterFixture is RouterTestBase {
    DeSpellRouter internal router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    /// @dev A third token that is never pinned as a call target and is neither the input nor
    ///      the output of any route. It exists so a route can approve a token the final sweep
    ///      will never touch, which is the one case `_resetApprovals` is the sole defence for.
    MockERC20 internal stray;
    MockRouterDex internal dex;
    MockRouterVault internal vault;
    MockWeth internal weth;
    MockTokenMessenger internal messenger;
    MockNativeBridge internal nativeBridge;
    MockPayableTokenBridge internal pool;
    MockOrderBridge internal orderBridge;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GUARDIAN = address(0x6A6D);
    address internal constant FEE_RECIPIENT = address(0xFEE5);
    address internal constant REFERRER = address(0xBEEF);
    address internal constant USER = address(0xB0B);
    address internal constant RECIPIENT = address(0xCAFE);
    address internal constant NOMINEE = address(0x0FF1CE);

    uint256 internal constant PPB = 1_000_000_000;

    /// @dev CCTP's domain number for Base. The router never interprets it, so any number
    ///      would do; using a real one keeps the tests readable next to `lib/router/cctp.ts`.
    uint32 internal constant DESTINATION_DOMAIN = 6;

    /// @dev Arbitrum One, the destination number the native bridge mock is called with. A
    ///      canonical rollup bridge has no domain table, so it names a chain id instead.
    uint256 internal constant DESTINATION_CHAIN_ID = 42_161;

    /// @dev CCTP's "any address may receive this" sentinel.
    bytes32 internal constant NO_DESTINATION_CALLER = bytes32(0);

    /// @dev `depositForBurn(uint256 amount, uint32 destinationDomain, bytes32 mintRecipient, ...)`
    ///      puts the destination domain in word 1 and the mint recipient in word 2.
    uint8 internal constant CCTP_DOMAIN_WORD = 1;
    uint8 internal constant CCTP_RECIPIENT_WORD = 2;

    /// @dev `bridgeNative(uint256 destinationChainId, address recipient)` puts them the other
    ///      way round. The descriptor lives in the pin precisely because of this.
    uint8 internal constant NATIVE_BRIDGE_DOMAIN_WORD = 0;
    uint8 internal constant NATIVE_BRIDGE_RECIPIENT_WORD = 1;

    /// @dev `MockWeth.deposit()` takes no argument, so word 0 is whatever a test appends after
    ///      the selector. One test re-pins it with this number to build the one shape the
    ///      contract still accepts with no recipient: a bridge pin that names the destination
    ///      and nothing else.
    uint8 internal constant WETH_DEPOSIT_DOMAIN_WORD = 0;

    /// @dev `sendToken((uint32,bytes32,uint256,uint256,bytes,bytes,bytes),(uint256,uint256),address)`
    ///      has a four word head, so the canonical `SendParam` offset is `0x80` and the two
    ///      bound arguments sit immediately behind it. Every one of these numbers is only
    ///      true while word 0 is canonical, which is what the pin's assertion enforces.
    uint8 internal constant POOL_OFFSET_WORD = 0;
    uint256 internal constant POOL_CANONICAL_OFFSET = 0x80;
    uint8 internal constant POOL_DOMAIN_WORD = 4;
    uint8 internal constant POOL_RECIPIENT_WORD = 5;

    /// @dev LayerZero's endpoint id for Arbitrum One. Like the CCTP domain above, the router
    ///      never interprets it; using a real one keeps the fixture readable.
    uint32 internal constant DESTINATION_EID = 30_110;

    /// @dev `createSaltedOrder((address,uint256,bytes,uint256,uint256,bytes,address,bytes,bytes,bytes,bytes),uint64,bytes,uint32,bytes,bytes)`
    ///      has a six word head, so the canonical `OrderCreation` offset is `0xC0`, its own
    ///      eleven head words run from 4 to 16, and its tail starts at word 17.
    uint8 internal constant ORDER_OFFSET_WORD = 0;
    uint256 internal constant ORDER_CANONICAL_OFFSET = 0xC0;
    uint8 internal constant ORDER_CHAIN_WORD = 10;
    uint8 internal constant ORDER_TAKE_TOKEN_LENGTH_WORD = 17;
    uint8 internal constant ORDER_RECEIVER_LENGTH_WORD = 19;
    uint8 internal constant ORDER_RECEIVER_DATA_WORD = 20;
    uint8 internal constant ORDER_AUTHORITY_LENGTH_WORD = 21;
    uint8 internal constant ORDER_AUTHORITY_DATA_WORD = 22;
    uint8 internal constant ORDER_ALLOWED_TAKER_LENGTH_WORD = 23;
    uint8 internal constant ORDER_EXTERNAL_CALL_LENGTH_WORD = 24;
    uint8 internal constant ORDER_CANCEL_BENEFICIARY_LENGTH_WORD = 25;

    /// @dev The fixed native fee the order source mock charges, standing in for deBridge's
    ///      `globalFixedNativeFee()`.
    uint256 internal constant ORDER_FIXED_NATIVE_FEE = 0.001 ether;

    function _deployFixture() internal {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        stray = new MockERC20();
        dex = new MockRouterDex();
        vault = new MockRouterVault(address(tokenIn));
        weth = new MockWeth();
        messenger = new MockTokenMessenger();
        nativeBridge = new MockNativeBridge();
        pool = new MockPayableTokenBridge(address(tokenIn));
        orderBridge = new MockOrderBridge();
        orderBridge.setFixedNativeFee(ORDER_FIXED_NATIVE_FEE);

        vm.startPrank(OWNER);
        // The DEX is pinned for the swap path only. Every one of its pins, the `approve` pin
        // included, leaves `allowedForDeposit` false, so the fee-free door cannot reach it.
        // That is finding C3 of the 2026-09-11 audit, and `handleDepositThroughDex` in the
        // invariant handler is the regression detector for it.
        router.setPin(
            address(dex),
            MockRouterDex.swap.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(dex).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(dex),
            MockRouterDex.buyWithNative.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(dex).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(dex),
            MockRouterDex.sellForNative.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(dex).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(dex), APPROVE_SELECTOR, true, false, NO_WORD, NO_WORD, address(dex).codehash, bytes32(0), address(dex)
        );
        // The vault is the one target the fee-free door is open for, and both of its pins
        // carry the bit: a deposit route is an approve plus a deposit, so half a permission
        // would be no permission at all.
        router.setPin(
            address(vault),
            MockRouterVault.deposit.selector,
            true,
            true,
            NO_WORD,
            NO_WORD,
            address(vault).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(vault),
            APPROVE_SELECTOR,
            true,
            true,
            NO_WORD,
            NO_WORD,
            address(vault).codehash,
            bytes32(0),
            address(vault)
        );
        router.setPin(
            address(weth),
            MockWeth.deposit.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(weth).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(weth),
            MockWeth.withdraw.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(weth).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(messenger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(messenger).codehash,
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
        router.setPin(
            address(nativeBridge),
            MockNativeBridge.bridgeNative.selector,
            true,
            false,
            NATIVE_BRIDGE_RECIPIENT_WORD,
            NATIVE_BRIDGE_DOMAIN_WORD,
            address(nativeBridge).codehash,
            bytes32(0),
            address(0)
        );
        router.setPin(
            address(pool),
            MockPayableTokenBridge.sendToken.selector,
            true,
            false,
            POOL_RECIPIENT_WORD,
            POOL_DOMAIN_WORD,
            address(pool).codehash,
            _layoutHash(_poolLayout()),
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
        // The order source binds no recipient word: a DLN order carries its far-side address
        // as `bytes`, and that word holds an offset rather than an address. `BridgeSpec`
        // therefore announces `address(0)` and the assertion list is what speaks about the
        // destination instead.
        router.setPin(
            address(orderBridge),
            MockOrderBridge.createSaltedOrder.selector,
            true,
            false,
            NO_WORD,
            ORDER_CHAIN_WORD,
            address(orderBridge).codehash,
            _layoutHash(_orderLayout()),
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
        router.setReferrer(REFERRER, true);
        // The per token input caps, filled while the bootstrap window is still open, which is
        // the sequence the deployment runbook prescribes. `capsEnforced` is true from the
        // constructor, so a fixture that skipped this line would route nothing at all: an
        // unopened token has a cap of 0 and 0 means "not allowed", not "no limit".
        router.setInputCap(address(0), type(uint256).max);
        router.setInputCap(address(tokenIn), type(uint256).max);
        router.setInputCap(address(tokenOut), type(uint256).max);
        router.setInputCap(address(stray), type(uint256).max);
        router.setInputCap(address(weth), type(uint256).max);
        vm.stopPrank();

        tokenOut.mint(address(dex), 1e45);
        vm.deal(address(dex), 1e24);
    }

    /// @dev Opens one more input token for a test that mints its own. Immediate because the
    ///      fixture leaves the bootstrap window open.
    function _openInputCap(address token) internal {
        vm.prank(OWNER);
        router.setInputCap(token, type(uint256).max);
    }

    // -- route builders ------------------------------------------------------

    function _approveAndSwap(uint256 amountIn) internal view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountIn)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        return _approveAndBurnTo(amount, DESTINATION_DOMAIN, RECIPIENT);
    }

    /// @dev The same pair with the two bound arguments spelled out, so a test can send a
    ///      destination or a mint recipient that disagrees with what `BridgeSpec` announces.
    function _approveAndBurnTo(uint256 amount, uint32 domain, address mintRecipient)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amount)
        });
        calls[1] = _burnCall(amount, domain, mintRecipient);
    }

    /// @dev One `depositForBurn` call on its own. A route that carries two of them is the shape
    ///      the 2026-09-13 re-review used to show that only the last one was ever checked.
    function _burnCall(uint256 amount, uint32 domain, address mintRecipient)
        internal
        view
        returns (DeSpellRouter.Call memory)
    {
        return DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    amount,
                    domain,
                    bytes32(uint256(uint160(mintRecipient))),
                    address(tokenIn),
                    NO_DESTINATION_CALLER,
                    0,
                    2000
                )
            )
        });
    }

    /// @dev The Stargate shaped pair: an exact-amount approval to the pool, then `sendToken`
    ///      carrying the messaging fee as `value`. `oftCmd` is empty, which is Taxi mode.
    function _approveAndSend(uint256 amount, uint256 nativeFee)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        return _approveAndSendTo(amount, nativeFee, DESTINATION_EID, RECIPIENT);
    }

    function _approveAndSendTo(uint256 amount, uint256 nativeFee, uint32 eid, address to)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(pool),
            value: nativeFee,
            data: _sendTokenData(amount, eid, to)
        });
    }

    function _sendTokenData(uint256 amount, uint32 eid, address to)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(
            MockPayableTokenBridge.sendToken,
            (
                MockPayableTokenBridge.SendParam({
                    dstEid: eid,
                    to: bytes32(uint256(uint160(to))),
                    amountLD: amount,
                    minAmountLD: amount,
                    extraOptions: "",
                    composeMsg: "",
                    oftCmd: ""
                }),
                MockPayableTokenBridge.MessagingFee({nativeFee: 0, lzTokenFee: 0}),
                address(router)
            )
        );
    }

    /// @dev The deBridge shaped pair: an approval to the order source, then `createSaltedOrder`
    ///      carrying the fixed native fee as `value`. `affiliateFee` is the empty byte string
    ///      (`Q19` option 1) and every optional field of the order is empty as well.
    function _approveAndOrder(uint256 amount, uint256 nativeFee, address receiverDst)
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
            value: nativeFee,
            data: abi.encodeCall(
                MockOrderBridge.createSaltedOrder,
                (
                    MockOrderBridge.OrderCreation({
                        giveTokenAddress: address(tokenIn),
                        giveAmount: amount,
                        takeTokenAddress: abi.encodePacked(address(tokenOut)),
                        takeAmount: amount,
                        takeChainId: DESTINATION_CHAIN_ID,
                        receiverDst: abi.encodePacked(receiverDst),
                        givePatchAuthoritySrc: address(router),
                        orderAuthorityAddressDst: abi.encodePacked(receiverDst),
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

    /// @dev A pinned call that changes nothing, used as filler so a fuzzed route can be any
    ///      length. `deposit()` with no value moves no balance, and the pin declares no
    ///      argument word, so it is not a bridge pin.
    function _fillerCall() internal view returns (DeSpellRouter.Call memory) {
        return DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(weth),
            value: 0,
            data: abi.encodeWithSelector(MockWeth.deposit.selector)
        });
    }

    /// @dev A bridge announcement for the CCTP domain. The recipient is part of the
    ///      announcement now, because the router reads it back out of the bridge call's own
    ///      calldata and refuses the route when the two disagree.
    function _bridgeTo(address target, address recipient)
        internal
        pure
        returns (DeSpellRouter.BridgeSpec memory)
    {
        return _bridgeSpec(DESTINATION_DOMAIN, target, recipient);
    }

    function _bridgeSpec(uint256 domainOrChainId, address target, address recipient)
        internal
        pure
        returns (DeSpellRouter.BridgeSpec memory)
    {
        return _bridgeSpec(domainOrChainId, target, recipient, 0, _noLayout());
    }

    /// @dev The same announcement with the two v1.2 fields spelled out: the native fee this
    ///      route says it will spend, and the canonical encoding assertion its pin committed
    ///      to. A bridge with no native fee and a fully static head passes 0 and an empty
    ///      list, which is what every CCTP route in these tests does.
    function _bridgeSpec(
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

    function _noLayout() internal pure returns (DeSpellRouter.LayoutWord[] memory) {
        return new DeSpellRouter.LayoutWord[](0);
    }

    function _layoutWord(uint8 word, uint256 value)
        internal
        pure
        returns (DeSpellRouter.LayoutWord memory)
    {
        return DeSpellRouter.LayoutWord({word: word, value: value});
    }

    /// @dev The pool's assertion: word 0 is the `SendParam` offset and it must be canonical,
    ///      and the call is exactly as long as the reviewed encoding. The length entry is what
    ///      keeps trailing bytes out: an ABI decoder stops at the head and would never have
    ///      noticed them, so "byte for byte the reviewed call" needed a line of its own.
    function _poolLayout() internal pure returns (DeSpellRouter.LayoutWord[] memory layout) {
        layout = new DeSpellRouter.LayoutWord[](2);
        layout[0] = _layoutWord(POOL_OFFSET_WORD, POOL_CANONICAL_OFFSET);
        layout[1] = _layoutWord(LAYOUT_LENGTH_WORD, POOL_CANONICAL_CALLDATA_LENGTH);
    }

    /// @dev The order source's assertion. The far-side recipient of a DLN order is a `bytes`
    ///      field, so `recipientWord` cannot reach it; what the list can do is name the two
    ///      words behind the offset and close the three empty fields that would otherwise let
    ///      an order carry an arbitrary destination call. Word numbers were measured from the
    ///      encoding this fixture builds, not copied from a table.
    function _orderLayout() internal pure returns (DeSpellRouter.LayoutWord[] memory layout) {
        layout = new DeSpellRouter.LayoutWord[](10);
        layout[0] = _layoutWord(ORDER_OFFSET_WORD, ORDER_CANONICAL_OFFSET);
        layout[1] = _layoutWord(ORDER_TAKE_TOKEN_LENGTH_WORD, 20);
        layout[2] = _layoutWord(ORDER_RECEIVER_LENGTH_WORD, 20);
        layout[3] = _layoutWord(ORDER_AUTHORITY_LENGTH_WORD, 20);
        layout[4] = _layoutWord(ORDER_ALLOWED_TAKER_LENGTH_WORD, 0);
        layout[5] = _layoutWord(ORDER_EXTERNAL_CALL_LENGTH_WORD, 0);
        layout[6] = _layoutWord(ORDER_CANCEL_BENEFICIARY_LENGTH_WORD, 0);
        // The two words that carry the far-side address, bound to `BridgeSpec.recipient`
        // rather than to a literal: a `bytes` address is left aligned and takes two words, and
        // a DLN order carries two of them, so `recipientWord` could name neither one.
        layout[7] = _layoutWord(LAYOUT_RECIPIENT_FLAG | ORDER_RECEIVER_DATA_WORD, 0);
        layout[8] = _layoutWord(LAYOUT_RECIPIENT_FLAG | ORDER_AUTHORITY_DATA_WORD, 0);
        layout[9] = _layoutWord(LAYOUT_LENGTH_WORD, ORDER_CANONICAL_CALLDATA_LENGTH);
    }

    function _layoutHash(DeSpellRouter.LayoutWord[] memory layout) internal pure returns (bytes32) {
        return keccak256(abi.encode(layout));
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
        assertEq(stray.balanceOf(address(router)), 0, "router keeps the third token");
        assertEq(vault.balanceOf(address(router)), 0, "router keeps vault shares");
        assertEq(weth.balanceOf(address(router)), 0, "router keeps wrapped native");
        assertEq(address(router).balance, 0, "router keeps native");
    }
}

/// @notice Unit and fuzz coverage for the swap, deposit and bridge paths.
contract DeSpellRouterTest is RouterFixture {
    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    // -- the happy paths -----------------------------------------------------

    function test_swap_takesFloorFeeRoutesAndSweeps() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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
        assertEq(fee, 1.5e18, "0.15 percent of 1,000e18, the unclassified pair rate");
        _assertRouterEmpty();
    }

    function test_swap_nativeIn() public {
        uint256 amount = 10 ether;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), routed)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 shares =
            router.deposit(_pull(address(tokenIn), amount), _approveAndDeposit(amount), _out(address(vault), amount));
        vm.stopPrank();

        assertEq(shares, amount, "shares minted");
        assertEq(vault.balanceOf(RECIPIENT), amount, "recipient shares");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "deposit charges no fee");
        _assertRouterEmpty();
    }

    function test_swap_wrapThenUnwrapThroughWeth() public {
        uint256 amount = 4 ether;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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

    /// @dev The vault route: an approve to the vault and the vault's own `deposit`. Both pins
    ///      carry `allowedForDeposit`, so this is the one route the fee-free door accepts.
    function _approveAndDeposit(uint256 amount) internal view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(MockRouterVault.deposit.selector, amount, address(router))
        });
    }

    // -- the fee -------------------------------------------------------------

    function test_swap_rateBelowFloorIsClampedUp() public view {
        assertEq(router.effectiveSwapRatePpb(0, address(tokenIn), address(tokenOut)), router.OTHER_FEE_PPB(), "zero clamps to floor");
        assertEq(router.effectiveSwapRatePpb(1, address(tokenIn), address(tokenOut)), router.OTHER_FEE_PPB(), "one ppb clamps to floor");
        assertEq(router.effectiveSwapRatePpb(5_000_000, address(tokenIn), address(tokenOut)), 5_000_000, "above floor passes through");
    }

    function test_swap_rateAboveCeilingReverts() public {
        uint32 tooHigh = router.MAX_FEE_PPB() + 1;
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.FeeRateTooHigh.selector, tooHigh));
        router.effectiveSwapRatePpb(tooHigh, address(tokenIn), address(tokenOut));
    }

    function test_swap_ethereumMainnetChargesNothing() public {
        vm.chainId(1);
        assertEq(router.effectiveSwapRatePpb(router.MAX_FEE_PPB(), address(tokenIn), address(tokenOut)), 0, "chain 1 rate");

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
        // 1 wei at the unclassified pair rate is 0.0000015 wei, which has to round to 1 rather
        // than to 0.
        assertEq(router.quoteSwapFee(1, 0, address(tokenIn), address(tokenOut)), 1, "dust still pays");
        assertEq(
            router.quoteSwapFee(666, 0, address(tokenIn), address(tokenOut)),
            1,
            "666 wei at 0.15 percent rounds up to 1"
        );
        assertEq(
            router.quoteSwapFee(667, 0, address(tokenIn), address(tokenOut)),
            2,
            "667 wei rounds up to 2"
        );
    }

    /**
     * @notice The fee is computed for any `uint256` amount, including the largest one.
     * @dev `amount * ratePpb` overflows above `2^256 / ratePpb`, and `_pull` measures what
     *      actually arrived rather than what the caller asked for, so the product is reachable
     *      by a token with a large enough supply. Splitting the multiplication into a quotient
     *      term and a remainder term removes the product entirely (founder decision 2026-09-15,
     *      item 3).
     */
    function test_swap_feeIsComputedAtTheTopOfTheRange() public {
        uint256 max = type(uint256).max;
        uint32 floorPpb = router.OTHER_FEE_PPB();

        // The one line version reverted here. The split answers, and the answer is the ceiling.
        uint256 fee = router.quoteSwapFee(max, floorPpb, address(tokenIn), address(tokenOut));
        assertEq(
            fee,
            (max / PPB) * floorPpb + ((max % PPB) * floorPpb + PPB - 1) / PPB,
            "the ceiling of max * rate / 1e9"
        );
        assertLe(fee, max, "the fee never exceeds the amount");

        // At the contract's own ceiling rate, and at the largest rate the arithmetic claims to
        // hold for, the result is still the whole amount at most.
        assertLe(router.quoteSwapFee(max, router.MAX_FEE_PPB(), address(tokenIn), address(tokenOut)), max, "at the 1 percent ceiling");
        assertEq(router.quoteSwapFee(max - 1, 0, address(tokenIn), address(tokenOut)), (max - 1) / PPB * floorPpb + (((max - 1) % PPB) * floorPpb + PPB - 1) / PPB, "one below the top");
    }

    function testFuzz_feeMatchesTheCeilingForEveryAmount(uint256 amount, uint32 rateSeed) public view {
        uint32 requested = uint32(uint256(rateSeed) % (uint256(router.MAX_FEE_PPB()) + 1));
        uint256 effective = router.effectiveSwapRatePpb(requested, address(tokenIn), address(tokenOut));
        uint256 fee = router.quoteSwapFee(amount, requested, address(tokenIn), address(tokenOut));
        // The same ceiling, written the way the one line version wrote it, computed here in a
        // range where the product cannot overflow so the two can be compared at all.
        uint256 expected =
            (amount / PPB) * effective + ((amount % PPB) * effective + PPB - 1) / PPB;
        if (effective == 0) expected = 0;
        assertEq(fee, expected, "fee");
        assertLe(fee, amount, "the fee never exceeds the amount");
    }

    function test_swap_registeredReferrerTakesItsShare() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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

    /**
     * @notice A registered referrer whose share rounds down to nothing is not named in either
     *         log. `Routed.referrer` and `FeePaid.referrer` mean "the address that was paid",
     *         and an address that received zero was not paid. Audit finding on v1, item 6.
     */
    function test_swap_referrerWhoseShareRoundsToZeroIsNotNamed() public {
        // 400 wei at the floor rate is a fee of exactly 1 wei, and 1 ppb of 1 wei is 0.
        uint256 amount = 400;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;
        assertEq(fee, 1, "the fee has to be the smallest one that exists");

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.FeePaid(address(tokenIn), fee, FEE_RECIPIENT, fee, address(0), 0);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Routed(
            USER, address(tokenIn), amount, address(tokenOut), routed, fee, address(0), 0
        );
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(routed),
            _fee(0, REFERRER, 1),
            _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(REFERRER), 0, "a rounded down share was still paid");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "the whole fee did not stay with us");
        _assertRouterEmpty();
    }

    // -- the allowlist -------------------------------------------------------

    function test_swap_unpinnedTargetReverts() public {
        MockPinTarget stranger = new MockPinTarget();
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
            address(target),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(target).codehash,
            bytes32(0),
            address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, false, NO_WORD, NO_WORD, wrongHash, bytes32(0), address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, stranger, uint256(1e18))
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: address(tokenIn), value: 0, data: dirty});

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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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

    /// @notice An unlimited allowance is never what a route step needs, so the router refuses
    ///         to grant one at all. Audit finding on v1, item 4.
    function test_swap_unboundedApproveReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), type(uint256).max)
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.UnboundedApprove.selector, 0));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /// @notice The approve path does not review the token, but it does insist the token is a
    ///         contract, so the path cannot be used as a machine for calling an arbitrary
    ///         address with an arbitrary 4 byte selector.
    function test_swap_approveToATargetWithoutCodeReverts() public {
        address notAContract = address(0xE0A);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: notAContract,
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), uint256(1e18))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.ApproveTargetHasNoCode.selector, 0, notAContract)
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /**
     * @notice Every allowance a route granted is back to 0 before the entry point returns,
     *         including one on a token the final sweep never touches.
     * @dev `stray` is neither the input nor the output of this route, so in v1 the allowance
     *      it granted the DEX stayed behind forever with no owner power able to reach it.
     *      Note that the route is allowed to approve `stray` at all only because an `approve`
     *      pin is keyed by its SPENDER: the DEX is reviewed, the token is whatever the user
     *      happens to hold. That is exactly why the reset is the only defence here.
     */
    function test_swap_everyAllowanceTheRouteGrantedIsBackToZero() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(stray),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), routed)
        });
        calls[2] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), routed, address(tokenOut)
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount), calls, _fee(0, address(0), 0), _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(stray.allowance(address(router), address(dex)), 0, "allowance on the third token survived");
        assertEq(tokenIn.allowance(address(router), address(dex)), 0, "allowance on the input survived");
        assertEq(tokenOut.balanceOf(RECIPIENT), routed, "the route did not run");
        _assertRouterEmpty();
    }

    function test_swap_selfCallReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: address(dex), value: 0, data: hex"0102"});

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

    // -- the fee-free door ---------------------------------------------------

    /**
     * @notice `deposit` charges nothing, so it may only run pins whose `allowedForDeposit` bit
     *         is set. The DEX's pins do not set it, so the DEX route is refused there while
     *         the very same route through `swap` runs and pays the floor fee.
     * @dev This is the 2026-09-11 audit's C3 finding, inverted into a test: in v1 this call
     *      succeeded and handed the caller a free swap. The first pin the route touches is the
     *      DEX's own `approve` pin, which is why that is the pair the error names.
     */
    function test_deposit_dexRouteIsRefusedWhileSwapStillRuns() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
        uint256 routed = amount - fee;
        DeSpellRouter.Call[] memory calls = _approveAndSwap(routed);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinNotAllowedForDeposit.selector, address(dex), APPROVE_SELECTOR
            )
        );
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(tokenOut), routed));

        uint256 amountOut = router.swap(
            _pull(address(tokenIn), amount), calls, _fee(0, address(0), 0), _out(address(tokenOut), routed)
        );
        vm.stopPrank();

        assertEq(amountOut, routed, "the same route through swap did not produce the output");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "the swap path did not pay the floor fee");
        assertEq(fee, _ceilFee(amount, router.OTHER_FEE_PPB()), "the fee was not the floor fee");
        _assertRouterEmpty();
    }

    /// @notice Every call is checked against the deposit bit, not only the first one, so a
    ///         route cannot be half deposit and half free swap.
    function test_deposit_dexSwapSelectorIsRefusedEvenAfterAnAllowedApprove() public {
        uint256 amount = 1_000e18;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        // The vault's approve pin does carry the deposit bit, so this step passes.
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), amount, address(tokenOut)
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinNotAllowedForDeposit.selector, address(dex), MockRouterDex.swap.selector
            )
        );
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(tokenOut), 0));
        vm.stopPrank();
    }

    /// @notice A deposit route whose only fault is the spender it approves is refused too. The
    ///         `approve` steps are pin checks like any other.
    function test_deposit_approveToASpenderWithoutTheDepositBitReverts() public {
        uint256 amount = 500e18;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amount)
        });
        // The vault leg is perfectly legal on the fee-free door. Only the approve is not.
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(MockRouterVault.deposit.selector, amount, address(router))
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinNotAllowedForDeposit.selector, address(dex), APPROVE_SELECTOR
            )
        );
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(vault), 0));
        vm.stopPrank();
    }

    /// @notice Which pins the fee-free door accepts is an owner decision, one selector at a
    ///         time, and taking the bit away closes the door again on the next route.
    function test_deposit_ownerCanCloseTheVaultDoorAgain() public {
        uint256 amount = 500e18;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount * 2);
        router.deposit(_pull(address(tokenIn), amount), _approveAndDeposit(amount), _out(address(vault), amount));
        vm.stopPrank();
        assertEq(vault.balanceOf(RECIPIENT), amount, "the vault route did not run while the door was open");

        vm.prank(OWNER);
        router.setPin(
            address(vault),
            MockRouterVault.deposit.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(vault).codehash,
            bytes32(0),
            address(0)
        );

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinNotAllowedForDeposit.selector,
                address(vault),
                MockRouterVault.deposit.selector
            )
        );
        router.deposit(_pull(address(tokenIn), amount), _approveAndDeposit(amount), _out(address(vault), 0));
        _assertRouterEmpty();
    }

    // -- the output guarantee ------------------------------------------------

    // -- bridge pins belong to one door -------------------------------------

    /**
     * @notice A pin that declares an argument word is a bridge pin, and `swap` refuses it.
     * @dev 2026-09-13 re-review finding H3. `swap` has no `BridgeSpec`, so it never compares a
     *      far-side recipient with anything: before this rule the same messenger pin reached
     *      through `swap` sent the whole input to whatever mint recipient the calldata named
     *      and returned successfully, because a bridge produces no output this contract can
     *      measure and so `minAmount = 0` looks like an ordinary route. No `Bridged` log is
     *      emitted on that path either, so off chain accounting could not see it happen.
     */
    function test_swap_bridgePinIsRefusedOnTheSwapDoor() public {
        uint256 amount = 1_000e18;
        tokenIn.mint(USER, amount);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinIsBridgeOnly.selector,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndBurnTo(amount, DESTINATION_DOMAIN, USER),
            _fee(0, address(0), 0),
            _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "the bridge ran through the swap door");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "a refused route paid a fee");
    }

    /**
     * @notice `deposit` refuses a bridge pin too, and opening the deposit bit does not help.
     * @dev The second half is the point. `allowedForDeposit` is a permission on a door, while
     *      being a bridge pin is a property of the pin, so the owner cannot hand the fee-free
     *      door a way out of this rule by setting a bit. The error stays `PinIsBridgeOnly`
     *      rather than becoming `PinNotAllowedForDeposit`.
     */
    function test_deposit_bridgePinIsRefusedEvenWithTheDepositBitOpen() public {
        uint256 amount = 1_000e18;
        tokenIn.mint(USER, amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = _burnCall(amount, DESTINATION_DOMAIN, USER);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount * 2);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinIsBridgeOnly.selector,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(tokenOut), 0));
        vm.stopPrank();

        vm.prank(OWNER);
        router.setPin(
            address(messenger),
            MockTokenMessenger.depositForBurn.selector,
            true,
            true,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(messenger).codehash,
            bytes32(0),
            address(0)
        );

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinIsBridgeOnly.selector,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.deposit(_pull(address(tokenIn), amount), calls, _out(address(tokenOut), 0));

        assertEq(messenger.calls(), 0, "the bridge ran through the fee-free door");
    }

    function test_swap_belowMinimumReverts() public {
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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

    /// @notice Output "sent" to the router is not sent, it is stranded, and the next route
    ///         sweeps it to whoever ran that one. Audit finding on v1, item 5.
    function test_swap_recipientCannotBeTheRouterItself() public {
        DeSpellRouter.OutSpec memory out = DeSpellRouter.OutSpec({
            token: address(tokenOut),
            recipient: address(router),
            minAmount: 0,
            baselineAmount: 0,
            surplusSharePpb: 0
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.SelfRecipientForbidden.selector);
        router.swap(_pull(address(tokenIn), 1e18), _approveAndSwap(1e18), _fee(0, address(0), 0), out);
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
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        uint256 fee = _ceilFee(amount, router.OTHER_FEE_PPB());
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        uint256 fee = _ceilFee(1 ether, router.OTHER_FEE_PPB());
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
        _openInputCap(address(taxed));
        vm.prank(OWNER);
        router.setPin(
            address(sink),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(sink).codehash,
            bytes32(0),
            address(0)
        );

        uint256 amount = 1_000e18;
        uint256 arrived = amount - (amount * taxed.TAX_BPS()) / 10_000;
        uint256 fee = _ceilFee(arrived, router.OTHER_FEE_PPB());

        taxed.mint(USER, amount);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        _openInputCap(address(liar));
        liar.mint(USER, 1_000e18);
        liar.setTransferReturns(false);

        uint256 fee = _ceilFee(1_000e18, router.OTHER_FEE_PPB());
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
        router.setPin(
            address(evil),
            MockReentrantDex.swap.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(evil).codehash,
            bytes32(0),
            address(0)
        );

        DeSpellRouter.Call[] memory inner = new DeSpellRouter.Call[](1);
        inner[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
        router.setPin(
            address(dex), bytes4(0x11223344), true, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setFeeRecipient(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setReferrer(USER, true);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setGuardian(USER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.transferOwnership(USER);
        // The second half of the handover is gated on the nomination rather than on the role,
        // so it has its own error.
        vm.expectRevert(DeSpellRouter.NotPendingOwner.selector);
        router.acceptOwnership();
        vm.stopPrank();
    }

    /**
     * @notice Ownership moves in two steps, so a mistyped address cannot end the owner role.
     * @dev Audit finding on v1, item 7. One step would mean pins could never be added or
     *      removed and the router could never be unpaused.
     */
    function test_transferOwnership_movesOnlyAfterTheNomineeAccepts() public {
        vm.expectEmit(true, true, false, false, address(router));
        emit DeSpellRouter.OwnershipTransferStarted(OWNER, NOMINEE);
        vm.prank(OWNER);
        router.transferOwnership(NOMINEE);

        assertEq(router.owner(), OWNER, "nominating moved the role on its own");
        assertEq(router.pendingOwner(), NOMINEE, "the nominee was not recorded");

        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.NotPendingOwner.selector);
        router.acceptOwnership();
        assertEq(router.owner(), OWNER, "a stranger took the role");

        vm.expectEmit(true, true, false, false, address(router));
        emit DeSpellRouter.OwnershipTransferred(OWNER, NOMINEE);
        vm.prank(NOMINEE);
        router.acceptOwnership();

        assertEq(router.owner(), NOMINEE, "the nominee did not take the role");
        assertEq(router.pendingOwner(), address(0), "pendingOwner was not cleared");

        // The previous owner is now a stranger, and the new one holds the powers.
        vm.prank(OWNER);
        vm.expectRevert(DeSpellRouter.NotOwner.selector);
        router.setGuardian(OWNER);
        vm.prank(NOMINEE);
        router.setGuardian(GUARDIAN);
        assertEq(router.guardian(), GUARDIAN, "the new owner could not use the role");
    }

    /// @notice Zero cancels a nomination that has not been accepted yet, which is safe here
    ///         precisely because nominating is not transferring.
    function test_transferOwnership_zeroCancelsAPendingHandover() public {
        vm.startPrank(OWNER);
        router.transferOwnership(NOMINEE);
        assertEq(router.pendingOwner(), NOMINEE, "the nominee was not recorded");
        router.transferOwnership(address(0));
        vm.stopPrank();

        assertEq(router.pendingOwner(), address(0), "the handover was not cancelled");

        vm.prank(NOMINEE);
        vm.expectRevert(DeSpellRouter.NotPendingOwner.selector);
        router.acceptOwnership();
        assertEq(router.owner(), OWNER, "the owner changed after a cancelled handover");
    }

    function test_setPin_keepsTheTwoRolesApart() public {
        vm.startPrank(OWNER);
        // An approve pin has to name itself as the spender.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinRoleMismatch.selector, address(dex), APPROVE_SELECTOR, address(0)
            )
        );
        router.setPin(
            address(dex), APPROVE_SELECTOR, true, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );

        // A call target pin must not name one.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinRoleMismatch.selector,
                address(dex),
                MockRouterDex.swap.selector,
                address(dex)
            )
        );
        router.setPin(
            address(dex),
            MockRouterDex.swap.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            bytes32(0),
            address(dex)
        );

        // The router cannot pin itself.
        vm.expectRevert(DeSpellRouter.SelfPinForbidden.selector);
        router.setPin(
            address(router),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );
        vm.stopPrank();
    }

    /**
     * @notice `transfer` and `transferFrom` are never pinnable, so one owner mistake cannot
     *         turn every standing allowance into a drain. Audit finding on v1, item 3.
     */
    function test_setPin_refusesTransferAndTransferFrom() public {
        vm.startPrank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_SELECTOR)
        );
        router.setPin(
            address(tokenIn), TRANSFER_SELECTOR, true, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );

        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_FROM_SELECTOR)
        );
        router.setPin(
            address(tokenIn), TRANSFER_FROM_SELECTOR, true, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );

        // Refusing them on the way out as well, so "allowed = false" is not a way in.
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_FROM_SELECTOR)
        );
        router.setPin(
            address(tokenIn), TRANSFER_FROM_SELECTOR, false, false, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );
        vm.stopPrank();
    }

    /// @notice The same finding end to end: because the owner cannot pin `transferFrom`, a
    ///         route that carries `token.transferFrom(victim, attacker, amount)` has nowhere
    ///         to be allowed and the victim's standing allowance stays untouched.
    function test_swap_transferFromOfAnotherUsersAllowanceIsImpossible() public {
        address victim = address(0x5EED);
        address attacker = address(0xBAD);
        uint256 victimBalance = 5_000e18;

        tokenIn.mint(victim, victimBalance);
        vm.prank(victim);
        tokenIn.approve(address(router), type(uint256).max);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(TRANSFER_FROM_SELECTOR, victim, attacker, victimBalance)
        });

        vm.startPrank(attacker);
        tokenIn.mint(attacker, 1e18);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.TargetNotPinned.selector, address(tokenIn), TRANSFER_FROM_SELECTOR
            )
        );
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(victim), victimBalance, "the victim lost tokens");
        assertEq(tokenIn.balanceOf(attacker), 1e18, "the attacker gained tokens");
    }

    function test_setPin_argumentWordRules() public {
        MockPinTarget target = new MockPinTarget();
        vm.startPrank(OWNER);

        // An approve pin has no recipient and no destination, so it may not claim one.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.PinArgumentWordsForbidden.selector, address(dex), APPROVE_SELECTOR
            )
        );
        router.setPin(address(dex), APPROVE_SELECTOR, true, false, 0, NO_WORD, bytes32(0), bytes32(0), address(dex));

        // A word index has to be a real word.
        uint8 tooHigh = router.MAX_ARGUMENT_WORD() + 1;
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.ArgumentWordOutOfRange.selector, tooHigh));
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, false, tooHigh, NO_WORD, bytes32(0), bytes32(0), address(0)
        );
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.ArgumentWordOutOfRange.selector, tooHigh));
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, false, NO_WORD, tooHigh, bytes32(0), bytes32(0), address(0)
        );

        // The recipient and the destination cannot be the same word.
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.DuplicateArgumentWord.selector, uint8(3)));
        router.setPin(
            address(target), MockPinTarget.ping.selector, true, false, 3, 3, bytes32(0), bytes32(0), address(0)
        );
        vm.stopPrank();
    }

    /**
     * @notice A canonical-encoding assertion on a pin that declares no argument word is now
     *         legal, and `_checkPin` is what evaluates it.
     * @dev Until 2026-09-15 `setPin` refused this combination (`PinLayoutWithoutArgumentWord`),
     *      and the reason was true at the time: only `bridge` read `layoutHash`, so an assertion
     *      on a pin the other two doors could run was a promise nothing checked. `Call` carries
     *      a list now, so the promise is checked on every door. The founder asked for this
     *      because of Permit2: its reviewed shape binds `spender` to one chain's Universal
     *      Router, and that binding lived only in TypeScript.
     */
    function test_setPin_acceptsALayoutWithNoArgumentWord() public {
        MockPinTarget target = new MockPinTarget();
        DeSpellRouter.LayoutWord[] memory layout = new DeSpellRouter.LayoutWord[](1);
        layout[0] = _layoutWord(LAYOUT_LENGTH_WORD, 4);

        vm.prank(OWNER);
        router.setPin(
            address(target),
            MockPinTarget.ping.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            _layoutHash(layout),
            address(0)
        );
        assertEq(
            router.pinOf(address(target), MockPinTarget.ping.selector).layoutHash,
            _layoutHash(layout),
            "a swap path pin may carry an assertion"
        );
    }

    function test_setPin_removalTakesEffect() public {
        vm.prank(OWNER);
        router.setPin(
            address(dex),
            MockRouterDex.swap.selector,
            false,
            false,
            NO_WORD,
            NO_WORD,
            bytes32(0),
            bytes32(0),
            address(0)
        );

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
}

/**
 * @notice The bridge path, plus the fuzz coverage for all three entry points.
 * @dev Split out of `DeSpellRouterTest` only for compiled size: both contracts sit on the same
 *      fixture and the bridge tests read as a continuation of it.
 */
contract DeSpellRouterBridgeTest is RouterFixture {
    function setUp() public {
        _deployFixture();
        tokenIn.mint(USER, 1e30);
        vm.deal(USER, 1e24);
    }

    // -- bridge --------------------------------------------------------------

    function test_bridge_burnsTheInputAndTakesTheFloorFee() public {
        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER,
            address(tokenIn),
            amountIn,
            fee,
            routed,
            address(0),
            DESTINATION_DOMAIN,
            address(messenger),
            RECIPIENT,
            0,
            0
        );
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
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
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;
        uint256 refund = (routed * 2_500) / 10_000;
        uint256 startingBalance = tokenIn.balanceOf(USER);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(bridged, routed - refund, "bridged amount ignored the refund");
        assertEq(messenger.burned(), routed - refund, "messenger kept the refund");
        assertEq(
            tokenIn.balanceOf(USER), startingBalance - amountIn + refund, "refund did not reach the sender"
        );
        _assertRouterEmpty();
    }

    /**
     * @notice `Bridged.amountBridged` is how much actually left, so it is strictly smaller than
     *         `amountIn - fee` whenever the bridge handed part of the amount straight back.
     * @dev Audit finding on v1, item 6: v1's log said what the caller asked for rather than
     *      what happened.
     */
    function test_bridge_amountBridgedIsSmallerWhenTheMessengerRefunds() public {
        messenger.setRefundBps(2_500);

        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;
        uint256 refund = (routed * 2_500) / 10_000;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER,
            address(tokenIn),
            amountIn,
            fee,
            routed - refund,
            address(0),
            DESTINATION_DOMAIN,
            address(messenger),
            RECIPIENT,
            0,
            0
        );
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(bridged, routed - refund, "return value did not match the log");
        assertLt(bridged, amountIn - fee, "amountBridged did not fall below amountIn minus the fee");
        _assertRouterEmpty();
    }

    function test_bridge_nativeIn() public {
        uint256 amountIn = 10 ether;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(nativeBridge),
            value: routed,
            data: abi.encodeCall(MockNativeBridge.bridgeNative, (DESTINATION_CHAIN_ID, RECIPIENT))
        });

        vm.deal(USER, amountIn);
        vm.prank(USER);
        uint256 bridged = router.bridge{value: amountIn}(
            _pull(address(0), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_CHAIN_ID, address(nativeBridge), RECIPIENT)
        );

        assertEq(bridged, routed, "bridged amount");
        assertEq(nativeBridge.sent(), routed, "bridge did not receive the native");
        assertEq(nativeBridge.lastDestinationChainId(), DESTINATION_CHAIN_ID, "destination chain id");
        assertEq(nativeBridge.lastRecipient(), RECIPIENT, "far side recipient");
        assertEq(FEE_RECIPIENT.balance, fee, "fee recipient");
        assertEq(USER.balance, 0, "sender kept native it should not have");
        _assertRouterEmpty();
    }

    /// @dev The refund arrives while the route is running, so `receive()` accepts it, and the
    ///      sweep hands it to the caller before the transaction ends.
    function test_bridge_nativeRefundComesBackThroughReceive() public {
        nativeBridge.setRefundBps(1_000);

        uint256 amountIn = 10 ether;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;
        uint256 refund = (routed * 1_000) / 10_000;

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(nativeBridge),
            value: routed,
            data: abi.encodeCall(MockNativeBridge.bridgeNative, (DESTINATION_CHAIN_ID, RECIPIENT))
        });

        vm.deal(USER, amountIn);
        vm.prank(USER);
        uint256 bridged = router.bridge{value: amountIn}(
            _pull(address(0), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_CHAIN_ID, address(nativeBridge), RECIPIENT)
        );

        assertEq(bridged, routed - refund, "bridged amount ignored the refund");
        assertEq(USER.balance, refund, "native refund did not reach the sender");
        _assertRouterEmpty();
    }

    /// @notice The same two values sit in different words for a different bridge, which is why
    ///         the descriptor lives in the pin. `bridgeNative` puts the destination in word 0
    ///         and the recipient in word 1; CCTP puts them in 1 and 2.
    function test_bridge_nativeBridgeUsesItsOwnWordLayout() public {
        DeSpellRouter.Pin memory pin =
            router.pinOf(address(nativeBridge), MockNativeBridge.bridgeNative.selector);
        assertEq(pin.domainWord, NATIVE_BRIDGE_DOMAIN_WORD, "native bridge domain word");
        assertEq(pin.recipientWord, NATIVE_BRIDGE_RECIPIENT_WORD, "native bridge recipient word");

        DeSpellRouter.Pin memory cctp =
            router.pinOf(address(messenger), MockTokenMessenger.depositForBurn.selector);
        assertEq(cctp.domainWord, CCTP_DOMAIN_WORD, "cctp domain word");
        assertEq(cctp.recipientWord, CCTP_RECIPIENT_WORD, "cctp recipient word");
    }

    function test_bridge_rateBelowFloorIsClampedUp() public {
        uint256 amountIn = 1_000e18;
        uint256 floorFee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn - floorFee),
            _fee(1, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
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
            _fee(router.BRIDGE_FEE_PPB(), address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(bridged, amountIn, "chain 1 took a fee out of the bridge");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "chain 1 collected a fee");
        _assertRouterEmpty();
    }

    function test_bridge_registeredReferrerTakesItsShare() public {
        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 share = (fee * 400_000_000) / PPB;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn - fee),
            _fee(0, REFERRER, 400_000_000),
            _bridgeTo(address(messenger), RECIPIENT)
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
            _bridgeTo(address(dex), RECIPIENT)
        );
        vm.stopPrank();
    }

    // -- bridge: the destination is bound to the calldata ---------------------

    /**
     * @notice A `BridgeSpec` recipient that is not the recipient in the bridge call's own
     *         calldata is refused, so the address in the log is one this contract verified.
     * @dev Audit finding on v1, item 2. In v1 `BridgeSpec` had no recipient at all and the
     *      far side address was whatever the route assembler had put in the calldata.
     */
    function test_bridge_recipientMismatchReverts() public {
        uint256 amountIn = 1_000e18;
        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeRecipientMismatch.selector, USER, uint256(uint160(RECIPIENT))
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), USER)
        );
        vm.stopPrank();
    }

    /// @notice The destination number is read back out of the same calldata and compared.
    function test_bridge_domainMismatchReverts() public {
        uint256 amountIn = 1_000e18;
        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeDomainMismatch.selector, uint256(9), uint256(DESTINATION_DOMAIN)
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(amountIn),
            _fee(0, address(0), 0),
            _bridgeSpec(9, address(messenger), RECIPIENT)
        );
        vm.stopPrank();
    }

    /// @notice A bridge whose pin declares no recipient word, and whose assertion list binds no
    ///         recipient either, must be called with `recipient == address(0)`. Announcing one
    ///         this contract cannot check would put an unverified address in the log, which is
    ///         the thing the path avoids.
    /// @dev The pin below declares the destination word and nothing else, which is what makes
    ///      it a bridge pin at all: a pin with neither word is refused one line earlier with
    ///      `BridgePinRequired`, because then the whole route would have been compared with
    ///      nothing.
    function test_bridge_recipientUnverifiableWhenThePinDeclaresNoWord() public {
        vm.prank(OWNER);
        router.setPin(
            address(weth),
            MockWeth.deposit.selector,
            true,
            false,
            NO_WORD,
            WETH_DEPOSIT_DOMAIN_WORD,
            address(weth).codehash,
            bytes32(0),
            address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(weth),
            value: 0,
            data: abi.encodePacked(MockWeth.deposit.selector, bytes32(uint256(DESTINATION_DOMAIN)))
        });

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeRecipientUnverifiable.selector, address(weth), MockWeth.deposit.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _bridgeTo(address(weth), RECIPIENT)
        );
    }

    /// @notice And the rule that makes the one above reachable at all: the last call of a
    ///         `bridge` route has to run a bridge pin. Without this line `bridge` accepted a
    ///         route that bridged nothing, emitted `Bridged` with an operator chosen
    ///         destination, and left the last call's output in the router for the next caller
    ///         to sweep (2026-09-15 Solidity audit `M2`).
    function test_bridge_lastCallMustRunABridgePin() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(weth),
            value: 0,
            data: abi.encodeWithSelector(MockWeth.deposit.selector)
        });

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinRequired.selector, address(weth), MockWeth.deposit.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_DOMAIN, address(weth), address(0), 0, _noLayout())
        );
    }

    /// @notice The other half of the same rule: a pin that does declare a recipient word has
    ///         to be given a real recipient to check against.
    function test_bridge_zeroRecipientWhenThePinDeclaresOneReverts() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.ZeroAddress.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18),
            _approveAndBurn(1e18),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), address(0))
        );
    }

    /// @notice Calldata too short to hold the word the pin points at fails closed rather than
    ///         reading whatever happens to sit past the end of it.
    function test_bridge_calldataTooShortForTheDeclaredWordReverts() public {
        // Only word 0 is present, but the messenger's pin points at word 2 for the recipient,
        // which starts at byte 4 + 2 * 32 and therefore needs 100 bytes.
        bytes memory truncated =
            abi.encodePacked(MockTokenMessenger.depositForBurn.selector, bytes32(uint256(1e18)));
        assertEq(truncated.length, 36, "the truncated calldata is not the length this test assumes");

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: address(messenger), value: 0, data: truncated});

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.BridgeArgumentMissing.selector, uint256(100), uint256(36))
        );
        router.bridge(
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
    }

    /// @notice A recipient word compares against the address left-padded into 32 bytes, so an
    ///         encoding with anything in the upper 12 bytes is a mismatch rather than a match.
    function test_bridge_dirtyRecipientWordReverts() public {
        uint256 dirtyWord = uint256(uint160(RECIPIENT)) | (uint256(1) << 200);
        bytes memory dirty = abi.encodePacked(
            MockTokenMessenger.depositForBurn.selector,
            bytes32(uint256(1e18)),
            bytes32(uint256(DESTINATION_DOMAIN)),
            bytes32(dirtyWord),
            bytes32(uint256(uint160(address(tokenIn)))),
            bytes32(0),
            bytes32(0),
            bytes32(uint256(2000))
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: address(messenger), value: 0, data: dirty});

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.BridgeRecipientMismatch.selector, RECIPIENT, dirtyWord)
        );
        router.bridge(
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
    }

    // -- bridge: the rest of the guardrails ----------------------------------

    function test_bridge_zeroTargetReverts() public {
        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(DeSpellRouter.ZeroAddress.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18),
            _approveAndBurn(1e18),
            _fee(0, address(0), 0),
            _bridgeTo(address(0), RECIPIENT)
        );
        vm.stopPrank();
    }

    function test_bridge_unpinnedTargetReverts() public {
        MockPinTarget stranger = new MockPinTarget();
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(stranger), RECIPIENT)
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
            false,
            CCTP_RECIPIENT_WORD,
            CCTP_DOMAIN_WORD,
            address(stranger).codehash,
            bytes32(0),
            address(0)
        );

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(stranger), uint256(1e18))
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(stranger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    1e18,
                    DESTINATION_DOMAIN,
                    bytes32(uint256(uint160(RECIPIENT))),
                    address(tokenIn),
                    bytes32(0),
                    0,
                    2000
                )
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
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(stranger), RECIPIENT)
        );
        vm.stopPrank();
    }

    /**
     * @notice A pin whose code hash check is off still requires the target to have code.
     * @dev 2026-09-13 re-review finding L5, and the one open finding that touched money. A pin
     *      with `codeHash == bytes32(0)` exists for proxies, whose own hash says nothing about
     *      the implementation behind them. It was never meant to mean "any address". Before
     *      this rule a bridge route onto an address with no code **succeeded**: the call to an
     *      address with no code does nothing and returns success, the bridge path has no output
     *      minimum that could notice, and the caller lost exactly the fee for a transaction
     *      that moved nothing. `swap` was saved from the same shape only by `minAmount`.
     */
    function test_bridge_pinOnATargetWithoutCodeReverts() public {
        address eoa = address(0xE0A);
        bytes4 selector = MockTokenMessenger.depositForBurn.selector;
        assertEq(eoa.code.length, 0, "the target of this test is supposed to have no code");

        // The pin declares the destination word so it is a bridge pin: since 2026-09-15 the last
        // call of a `bridge` route has to be one, and a pin with no argument word is refused a
        // step earlier with `BridgePinRequired`.
        vm.prank(OWNER);
        router.setPin(
            eoa, selector, true, false, NO_WORD, CCTP_DOMAIN_WORD, bytes32(0), bytes32(0), address(0)
        );

        uint256 amount = 1_000e18;
        tokenIn.mint(USER, amount);
        uint256 userBefore = tokenIn.balanceOf(USER);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: eoa,
            value: 0,
            data: abi.encodePacked(
                selector, bytes32(uint256(0)), bytes32(uint256(DESTINATION_DOMAIN))
            )
        });

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.PinTargetHasNoCode.selector, eoa, selector));
        router.bridge(
            _pull(address(tokenIn), amount),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_DOMAIN, eoa, address(0), 0, _noLayout())
        );
        vm.stopPrank();

        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "the caller paid a fee for a route that did nothing");
        assertEq(tokenIn.balanceOf(USER), userBefore, "the caller lost part of the input");
    }

    /**
     * @notice A bridge pin used before the last call of the route is refused.
     * @dev 2026-09-13 re-review finding H4. `bridge` checks the recipient and the destination
     *      number of the **last** call, while `Bridged.amountBridged` is the router's whole
     *      balance change across the route. Two burns therefore let the log say the full amount
     *      went to the announced recipient while all but one unit went somewhere nobody
     *      checked. The route below is that shape exactly, and none of the router's balance
     *      invariants could have caught it: every token still leaves the contract.
     */
    function test_bridge_bridgePinBeforeTheLastCallReverts() public {
        uint256 amount = 1_000e18;
        uint256 routed = amount - _ceilFee(amount, router.BRIDGE_FEE_PPB());
        tokenIn.mint(USER, amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), routed)
        });
        // Everything but one unit, to an address the announcement never mentions.
        calls[1] = _burnCall(routed - 1, DESTINATION_DOMAIN, USER);
        // The announced burn, which is the only one the old code looked at.
        calls[2] = _burnCall(1, DESTINATION_DOMAIN, RECIPIENT);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinNotLast.selector,
                uint256(1),
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), amount),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "a burn ran before the checked one");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "a refused route paid a fee");
    }

    function test_bridge_emptyRouteReverts() public {
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](0);
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.EmptyRoute.selector);
        router.bridge(
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
    }

    function test_bridge_zeroPullReverts() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouter.PullAmountZero.selector);
        router.bridge(
            _pull(address(tokenIn), 0),
            _approveAndBurn(0),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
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
            _bridgeTo(address(messenger), RECIPIENT)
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
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();
    }

    function test_bridge_reentrancyIsBlocked() public {
        MockReentrantDex evil = new MockReentrantDex();
        vm.prank(OWNER);
        router.setPin(
            address(evil),
            MockReentrantDex.swap.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(evil).codehash,
            bytes32(0),
            address(0)
        );

        DeSpellRouter.Call[] memory inner = new DeSpellRouter.Call[](1);
        inner[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    0,
                    DESTINATION_DOMAIN,
                    bytes32(uint256(uint160(RECIPIENT))),
                    address(tokenIn),
                    bytes32(0),
                    0,
                    2000
                )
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
                    _bridgeTo(address(messenger), RECIPIENT)
                )
            )
        );

        // The evil call sits before the bridge, because since 2026-09-15 the last call of a
        // `bridge` route has to run a bridge pin and this DEX pin is not one.
        DeSpellRouter.Call[] memory outer = _approveAndBurn(1e18);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(evil),
            value: 0,
            data: abi.encodeWithSelector(
                MockReentrantDex.swap.selector, address(tokenIn), uint256(0), address(tokenOut)
            )
        });
        calls[1] = outer[0];
        calls[2] = outer[1];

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
            _pull(address(tokenIn), 1e18),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();
    }

    // -- v1.2: the native fee budget and the canonical encoding assertion ----

    /// @notice A messaging fee arrives as `msg.value` on top of an ERC-20 pull, and the amount
    ///         announced in `BridgeSpec` is exactly the amount that may arrive.
    function test_bridgeAcceptsExactNativeFeeBudget() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;
        uint256 walletBefore = USER.balance;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER,
            address(tokenIn),
            amountIn,
            fee,
            routed,
            address(0),
            DESTINATION_EID,
            address(pool),
            RECIPIENT,
            budget,
            budget
        );
        uint256 bridged = router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();

        assertEq(bridged, routed, "the pool did not take the routed amount");
        assertEq(pool.nativeTaken(), budget, "the messaging fee did not arrive");
        assertEq(pool.lastDstEid(), DESTINATION_EID, "destination endpoint id");
        assertEq(pool.lastTo(), bytes32(uint256(uint160(RECIPIENT))), "far side recipient");
        assertEq(USER.balance, walletBefore - budget, "the caller paid something other than the budget");
        assertEq(tokenIn.allowance(address(router), address(pool)), 0, "allowance left behind");
        _assertRouterEmpty();
    }

    /// @notice An ERC-20 pull may carry the announced budget and nothing else.
    function test_bridgeRejectsWrongValueForErc20Pull() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.NativeValueMismatch.selector, budget, budget + 1)
        );
        router.bridge{value: budget + 1}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();
    }

    /// @notice A native pull carries the input and the budget, and the sum is exact.
    function test_bridgeRejectsWrongValueForNativePull() public {
        uint256 amountIn = 1 ether;
        uint256 budget = 0.01 ether;
        // Read the floor before the expectation: `OTHER_FEE_PPB()` is an external call, and
        // `vm.expectRevert` watches the very next one.
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        vm.startPrank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.NativeValueMismatch.selector, amountIn + budget, amountIn + budget + 1
            )
        );
        router.bridge{value: amountIn + budget + 1}(
            _pull(address(0), amountIn),
            _nativeBridgeCalls(routed + budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_CHAIN_ID, address(nativeBridge), RECIPIENT, budget, _noLayout())
        );
        vm.stopPrank();
    }

    /// @notice Whatever the bridge does not spend of the budget goes back to the caller, which
    ///         is the sweep that was already there rather than a new refund path.
    function test_bridgeRefundsUnusedBudget() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.02 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        pool.setFeeRefundBps(5_000);
        uint256 walletBefore = USER.balance;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();

        assertEq(pool.nativeTaken(), budget / 2, "the pool kept more than it charged");
        assertEq(USER.balance, walletBefore - budget / 2, "the unspent half did not come back");
        _assertRouterEmpty();
    }

    /// @notice Native may only leave through the last call. Without this rule a pinned call in
    ///         the middle of the route could spend the announced fee somewhere that is not the
    ///         bridge, and security claim 7 would hold for ERC-20 routes only.
    function test_bridgeRejectsValueOnNonLastCall() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        DeSpellRouter.Call[] memory sending = _approveAndSend(routed, budget - 1);
        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](3);
        calls[0] = _fillerCall();
        calls[0].value = 1;
        calls[1] = sending[0];
        calls[2] = sending[1];

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.CallValueForbidden.selector, 0));
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();
    }

    /// @notice The ceiling is defence in depth: the pull already bound what the router holds.
    ///         What it adds is a revert anyone can read.
    function test_bridgeRejectsValueAboveAllowance() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.CallValueAboveBudget.selector, 1, budget + 1, budget)
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget + 1),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();
    }

    /// @notice The attack the assertion exists for. Word 0 points at a forged tail, so the
    ///         pool would decode a different destination and a different recipient while
    ///         words 4 and 5 still carry the announced ones.
    function test_bridgeRejectsNonCanonicalOffset() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        DeSpellRouter.Call[] memory calls = _approveAndSend(routed, budget);
        bytes memory forged = calls[1].data;
        assembly ("memory-safe") {
            mstore(add(forged, 36), 0x180)
        }
        calls[1].data = forged;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                POOL_OFFSET_WORD,
                POOL_CANONICAL_OFFSET,
                0x180
            )
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            calls,
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();
    }

    /// @notice The route may only hand over the list its pin committed to.
    function test_bridgeRejectsLayoutHashMismatch() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        DeSpellRouter.LayoutWord[] memory wider = new DeSpellRouter.LayoutWord[](2);
        wider[0] = _layoutWord(POOL_OFFSET_WORD, POOL_CANONICAL_OFFSET);
        wider[1] = _layoutWord(POOL_DOMAIN_WORD, DESTINATION_EID);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutHashMismatch.selector,
                _layoutHash(_poolLayout()),
                _layoutHash(wider)
            )
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, wider)
        );
        vm.stopPrank();
    }

    /// @notice A pin with a fully static head asserts nothing, so a list handed to it is a
    ///         claim nobody checks. It is refused rather than ignored.
    function test_bridgeRejectsLayoutWithoutPin() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        DeSpellRouter.LayoutWord[] memory layout = new DeSpellRouter.LayoutWord[](1);
        layout[0] = _layoutWord(CCTP_DOMAIN_WORD, DESTINATION_DOMAIN);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutNotDeclared.selector,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_DOMAIN, address(messenger), RECIPIENT, 0, layout)
        );
        vm.stopPrank();
    }

    /// @notice The list is caller supplied, so the loop over it is bounded.
    function test_bridgeRejectsLayoutTooLong() public {
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.01 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        uint256 tooMany = router.MAX_LAYOUT_WORDS() + 1;
        DeSpellRouter.LayoutWord[] memory layout = new DeSpellRouter.LayoutWord[](tooMany);
        for (uint256 index = 0; index < tooMany; ++index) {
            layout[index] = _layoutWord(uint8(index), 0);
        }

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.BridgeLayoutLengthInvalid.selector, tooMany)
        );
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, layout)
        );
        vm.stopPrank();
    }

    /// @notice A DLN order carries its far-side recipient as `bytes`, which `recipientWord`
    ///         cannot reach. The assertion list reaches the word behind the offset, and this
    ///         is the positive half: an order addressed to the announced recipient goes out.
    function test_bridge_orderSourceBindsItsBytesRecipient() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        uint256 bridged = router.bridge{value: ORDER_FIXED_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn),
            _approveAndOrder(routed, ORDER_FIXED_NATIVE_FEE, RECIPIENT),
            _fee(0, address(0), 0),
            _bridgeSpec(
                DESTINATION_CHAIN_ID, address(orderBridge), RECIPIENT, ORDER_FIXED_NATIVE_FEE, _orderLayout()
            )
        );
        vm.stopPrank();

        assertEq(bridged, routed, "the order source did not take the routed amount");
        assertEq(orderBridge.nativeTaken(), ORDER_FIXED_NATIVE_FEE, "the fixed native fee did not arrive");
        assertEq(orderBridge.lastTakeChainId(), DESTINATION_CHAIN_ID, "take chain id");
        assertEq(orderBridge.lastReceiverDst(), abi.encodePacked(RECIPIENT), "far side recipient");
        _assertRouterEmpty();
    }

    /// @notice The negative half: an order addressed to someone else is refused by the word
    ///         behind the `receiverDst` offset, not by anything the router could read directly.
    function test_bridgeRejectsBytesRecipientMismatch() public {
        uint256 amountIn = 1_000e18;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        address stranger = address(0xDEAD);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeLayoutWordMismatch.selector,
                ORDER_RECEIVER_DATA_WORD,
                uint256(uint160(RECIPIENT)) << 96,
                uint256(uint160(stranger)) << 96
            )
        );
        router.bridge{value: ORDER_FIXED_NATIVE_FEE}(
            _pull(address(tokenIn), amountIn),
            _approveAndOrder(routed, ORDER_FIXED_NATIVE_FEE, stranger),
            _fee(0, address(0), 0),
            _bridgeSpec(
                DESTINATION_CHAIN_ID, address(orderBridge), RECIPIENT, ORDER_FIXED_NATIVE_FEE, _orderLayout()
            )
        );
        vm.stopPrank();
    }

    /// @notice CCTP has no native fee and a fully static head, so v1.2 changes nothing about
    ///         it: the pin carries no assertion, the announcement carries no budget and no
    ///         list, and the route sends the same bytes it always did.
    function test_cctpPathUnchanged() public {
        assertEq(
            router.pinOf(address(messenger), MockTokenMessenger.depositForBurn.selector).layoutHash,
            bytes32(0),
            "the CCTP pin grew an assertion"
        );

        uint256 amountIn = 1_000e18;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER,
            address(tokenIn),
            amountIn,
            fee,
            routed,
            address(0),
            DESTINATION_DOMAIN,
            address(messenger),
            RECIPIENT,
            0,
            0
        );
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amountIn),
            _approveAndBurn(routed),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(bridged, routed, "bridged amount");
        assertEq(messenger.burned(), routed, "messenger did not take the routed amount");
        _assertRouterEmpty();
    }

    /// @notice For a native pull the input and the messaging fee are the same asset, so the
    ///         contract reports one number twice rather than pretending to have split it.
    function test_nativeSpentEqualsAmountBridgedForNativePull() public {
        uint256 amountIn = 1 ether;
        uint256 budget = 0.01 ether;
        uint256 fee = _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        uint256 routed = amountIn - fee;

        vm.startPrank(USER);
        vm.expectEmit(true, true, true, true, address(router));
        emit DeSpellRouter.Bridged(
            USER,
            address(0),
            amountIn,
            fee,
            routed + budget,
            address(0),
            DESTINATION_CHAIN_ID,
            address(nativeBridge),
            RECIPIENT,
            budget,
            routed + budget
        );
        uint256 bridged = router.bridge{value: amountIn + budget}(
            _pull(address(0), amountIn),
            _nativeBridgeCalls(routed + budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_CHAIN_ID, address(nativeBridge), RECIPIENT, budget, _noLayout())
        );
        vm.stopPrank();

        assertEq(bridged, routed + budget, "bridged amount");
        assertEq(nativeBridge.sent(), routed + budget, "the bridge did not receive the whole value");
        _assertRouterEmpty();
    }

    /// @notice Native that was forced in before the route is not part of the budget arithmetic,
    ///         and it leaves with the caller like any other leftover.
    function test_forcedNativeDustGoesToCaller() public {
        uint256 dust = 3 wei;
        vm.deal(address(router), dust);

        uint256 amountIn = 1_000e18;
        uint256 budget = 0.02 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        pool.setFeeRefundBps(5_000);
        uint256 walletBefore = USER.balance;

        vm.startPrank(USER);
        tokenIn.approve(address(router), amountIn);
        router.bridge{value: budget}(
            _pull(address(tokenIn), amountIn),
            _approveAndSend(routed, budget),
            _fee(0, address(0), 0),
            _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
        );
        vm.stopPrank();

        assertEq(pool.nativeTaken(), budget / 2, "the dust changed what the bridge charged");
        assertEq(USER.balance, walletBefore - budget / 2 + dust, "the dust did not go to the caller");
        _assertRouterEmpty();
    }

    /**
     * @notice A contract caller cannot strand native in the router during its own refund.
     * @dev `_sweep` sends the leftover native last and forwards all gas, so the caller's
     *      `receive()` runs inside that transfer while the reentrancy flag is still set, which
     *      means the router's own `receive()` still accepts. Before the 2026-09-15 review's
     *      `L7` whatever arrived there stayed: it landed after the last sweep line and no owner
     *      power can move it. The sweep now re-reads its own balance and reverts, so
     *      "the router holds nothing between transactions" is true by construction rather than
     *      by the caller's good behaviour.
     */
    function test_bridge_refusesNativePushedBackDuringTheRefund() public {
        MockNativeBouncer bouncer = new MockNativeBouncer(payable(address(router)));
        uint256 amountIn = 1_000e18;
        uint256 budget = 0.02 ether;
        uint256 routed = amountIn - _ceilFee(amountIn, router.BRIDGE_FEE_PPB());
        pool.setFeeRefundBps(5_000);

        tokenIn.mint(address(bouncer), amountIn);
        vm.deal(address(bouncer), budget + 1 wei);
        bouncer.callTarget(
            address(tokenIn), abi.encodeWithSelector(APPROVE_SELECTOR, address(router), amountIn), 0
        );

        // The control: with no bounce the refund lands with the caller and the router empties.
        bouncer.call(
            abi.encodeCall(
                DeSpellRouter.bridge,
                (
                    _pull(address(tokenIn), amountIn),
                    _approveAndSend(routed, budget),
                    _fee(0, address(0), 0),
                    _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
                )
            ),
            budget
        );
        assertEq(address(router).balance, 0, "the sweep emptied the router");

        tokenIn.mint(address(bouncer), amountIn);
        vm.deal(address(bouncer), budget + 1 wei);
        bouncer.callTarget(
            address(tokenIn), abi.encodeWithSelector(APPROVE_SELECTOR, address(router), amountIn), 0
        );
        bouncer.setBounce(1 wei);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.NativeResidue.selector, uint256(1)));
        bouncer.call(
            abi.encodeCall(
                DeSpellRouter.bridge,
                (
                    _pull(address(tokenIn), amountIn),
                    _approveAndSend(routed, budget),
                    _fee(0, address(0), 0),
                    _bridgeSpec(DESTINATION_EID, address(pool), RECIPIENT, budget, _poolLayout())
                )
            ),
            budget
        );
        assertEq(address(router).balance, 0, "the router kept nothing after the revert");
    }

    /// @notice The budget arrives through `bridge`, never through a bare transfer.
    function test_receiveStillRejectsOutsideRoute() public {
        vm.deal(USER, 1 ether);
        vm.prank(USER);
        (bool ok, bytes memory reason) = address(router).call{value: 1 ether}("");
        assertFalse(ok, "router accepted a donation");
        assertEq(bytes4(reason), DeSpellRouter.NativeNotAccepted.selector, "wrong revert reason");
        assertEq(address(router).balance, 0, "router holds native");
    }

    /// @dev One `bridgeNative` call carrying `value`. The canonical bridge mock has a fully
    ///      static head, so its pin carries no assertion and its route hands over no list.
    function _nativeBridgeCalls(uint256 value)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(nativeBridge),
            value: value,
            data: abi.encodeCall(MockNativeBridge.bridgeNative, (DESTINATION_CHAIN_ID, RECIPIENT))
        });
    }

    function test_version_isTheStringInTheSalt() public view {
        assertEq(router.VERSION(), "v1.2", "version string");
        assertEq(
            keccak256(abi.encodePacked("DeSpellRouter", router.VERSION())),
            keccak256(abi.encodePacked("DeSpellRouter", "v1.2")),
            "salt preimage"
        );
    }

    // -- fuzz ----------------------------------------------------------------

    function testFuzz_effectiveRateNeverGoesBelowTheFloor(uint32 rateSeed) public view {
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint256 effective = router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut));
        assertGe(effective, router.OTHER_FEE_PPB(), "below the floor");
        assertLe(effective, router.MAX_FEE_PPB(), "above the ceiling");
        if (rate > router.OTHER_FEE_PPB()) assertEq(effective, rate, "clamped a rate above the floor");
    }

    function testFuzz_ethereumMainnetAlwaysChargesNothing(uint32 rateSeed) public {
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        vm.chainId(1);
        assertEq(router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut)), 0, "chain 1 collects nothing");
        assertEq(router.quoteSwapFee(type(uint128).max, rate, address(tokenIn), address(tokenOut)), 0, "chain 1 quotes nothing");
    }

    function testFuzz_rateAboveTheCeilingAlwaysReverts(uint32 rateSeed) public {
        uint32 rate = uint32(bound(rateSeed, uint256(router.MAX_FEE_PPB()) + 1, type(uint32).max));
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.FeeRateTooHigh.selector, rate));
        router.effectiveSwapRatePpb(rate, address(tokenIn), address(tokenOut));
    }

    function testFuzz_swapLeavesTheRouterEmpty(uint96 amountSeed, uint32 rateSeed, uint32 shareSeed)
        public
    {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, rate, address(tokenIn), address(tokenOut));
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
        assertGe(fee * PPB, amount * router.BRIDGE_FEE_PPB(), "effective rate fell below the floor");
        assertLe(tokenIn.balanceOf(REFERRER), fee, "referrer took more than the fee");
        assertEq(tokenIn.allowance(address(router), address(dex)), 0, "allowance left behind");
        _assertRouterEmpty();
    }

    function testFuzz_referrerNeverTakesMoreThanHalf(uint96 amountSeed, uint32 shareSeed) public {
        uint256 amount = bound(amountSeed, 1e6, 1e24);
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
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

        uint256 fee = router.quoteSwapFee(amount, rate, address(tokenIn), address(tokenOut));
        uint256 routed = amount - fee;

        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amount),
            _approveAndBurn(routed),
            _fee(rate, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertLe(bridged, routed, "more left the router than was routed");
        assertGe(fee * PPB, amount * router.BRIDGE_FEE_PPB(), "effective rate fell below the floor");
        assertEq(tokenIn.allowance(address(router), address(messenger)), 0, "allowance left behind");
        _assertRouterEmpty();
    }

    /// @notice Whatever the announced recipient is, it has to be the one in the calldata.
    function testFuzz_bridgeRecipientIsAlwaysBoundToTheCallData(address announced) public {
        // The router itself is refused a line earlier, by name (`SelfRecipientForbidden`), so
        // it is not a counterexample to this property.
        vm.assume(announced != address(0) && announced != RECIPIENT && announced != address(router));

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgeRecipientMismatch.selector, announced, uint256(uint160(RECIPIENT))
            )
        );
        router.bridge(
            _pull(address(tokenIn), 1e18),
            _approveAndBurn(1e18),
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), announced)
        );
        vm.stopPrank();
    }

    /**
     * @notice Wherever an unannounced bridge call sits in the route, the route is refused, and
     *         the error names the position it sat in.
     * @dev The fuzzed part is the position, because that is what finding H4 turned on: the last
     *      call was checked and every earlier one was not. The filler calls are a pinned no-op
     *      whose pin declares no argument word, so the only thing that varies between runs is
     *      where the second bridge call sits.
     */
    function testFuzz_bridgePinBeforeTheLastCallAlwaysReverts(uint8 lengthSeed, uint8 positionSeed)
        public
    {
        uint256 length = bound(lengthSeed, 3, 8);
        uint256 position = bound(positionSeed, 1, length - 2);

        uint256 amount = 1_000e18;
        uint256 routed = amount - _ceilFee(amount, router.BRIDGE_FEE_PPB());
        tokenIn.mint(USER, amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](length);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), routed)
        });
        for (uint256 index = 1; index < length - 1; ++index) {
            calls[index] = _fillerCall();
        }
        calls[position] = _burnCall(routed - 1, DESTINATION_DOMAIN, USER);
        calls[length - 1] = _burnCall(1, DESTINATION_DOMAIN, RECIPIENT);

        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeSpellRouter.BridgePinNotLast.selector,
                position,
                address(messenger),
                MockTokenMessenger.depositForBurn.selector
            )
        );
        router.bridge(
            _pull(address(tokenIn), amount),
            calls,
            _fee(0, address(0), 0),
            _bridgeTo(address(messenger), RECIPIENT)
        );
        vm.stopPrank();

        assertEq(messenger.calls(), 0, "a burn ran before the checked one");
    }

    function testFuzz_unpinnedTargetAlwaysReverts(address target, bytes4 selector) public {
        vm.assume(target != address(dex) && target != address(vault) && target != address(weth));
        vm.assume(target != address(messenger) && target != address(nativeBridge));
        vm.assume(target != address(router) && target != address(tokenIn));
        vm.assume(selector != APPROVE_SELECTOR);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: target, value: 0, data: abi.encodePacked(selector)});

        vm.startPrank(USER);
        tokenIn.approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.TargetNotPinned.selector, target, selector));
        router.swap(
            _pull(address(tokenIn), 1e18), calls, _fee(0, address(0), 0), _out(address(tokenOut), 0)
        );
        vm.stopPrank();
    }

    /// @notice `setPin` refuses the two selectors for every target and every flag combination.
    function testFuzz_setPinNeverAcceptsTransferOrTransferFrom(address target, bool allowed) public {
        vm.assume(target != address(0) && target != address(router));

        vm.startPrank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_SELECTOR)
        );
        router.setPin(target, TRANSFER_SELECTOR, allowed, allowed, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0));
        vm.expectRevert(
            abi.encodeWithSelector(DeSpellRouter.PinSelectorForbidden.selector, TRANSFER_FROM_SELECTOR)
        );
        router.setPin(
            target, TRANSFER_FROM_SELECTOR, allowed, allowed, NO_WORD, NO_WORD, bytes32(0), bytes32(0), address(0)
        );
        vm.stopPrank();
    }
}

/**
 * @notice Drives random routes at the router so the invariants have something to hold over.
 * @dev Every call is wrapped in try/catch, so the handler itself never reverts and
 *      `fail_on_revert = true` stays meaningful: a revert that escapes this contract is a
 *      genuine bug, not a bounded input the fuzzer happened to pick.
 *
 *      This handler holds the router's OWNER role, handed over with the two-step transfer the
 *      contract now has. The owner powers it is allowed to use are exactly four: the vault
 *      pin's deposit bit, `pause`, `unpause` and `setReferrer`. It must never call
 *      `setFeeRecipient`, because `invariant_feeSplitIsConserved` counts the fee token at one
 *      fixed pair of addresses, and it must never re-pin the DEX with the deposit bit set,
 *      because `invariant_feeNeverFallsBelowTheFloor` would then be broken by a route the
 *      owner legitimately allowed instead of by the bug `handleDepositThroughDex` is watching
 *      for. Those two powers are the load bearing assumptions of two invariants, so they stay
 *      put for the whole run.
 */
contract RouterHandler is StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;
    uint8 internal constant NO_WORD = 0xff;
    uint32 internal constant DESTINATION_DOMAIN = 6;

    /// @dev The same three numbers `RouterFixture` uses for the Stargate shaped pool, repeated
    ///      here because the handler is a separate contract with no access to the fixture.
    uint32 internal constant DESTINATION_EID = 30_110;
    uint8 internal constant POOL_OFFSET_WORD = 0;
    uint256 internal constant POOL_CANONICAL_OFFSET = 0x80;
    uint8 internal constant LAYOUT_LENGTH_WORD = 0xff;
    uint256 internal constant POOL_CANONICAL_CALLDATA_LENGTH = 4 + (14 * 32);

    DeSpellRouter internal immutable router;
    MockERC20 internal immutable tokenIn;
    MockERC20 internal immutable tokenOut;
    MockERC20 internal immutable stray;
    MockRouterDex internal immutable dex;
    MockRouterVault internal immutable vault;
    MockTokenMessenger internal immutable messenger;
    MockPayableTokenBridge internal immutable pool;
    address internal immutable recipient;
    address internal immutable referrer;

    uint256 public routed;
    uint256 public rejected;

    /// @notice Input amount and fee of every route whose fee came out of an ERC-20, so the
    ///         token side of the fee floor and the fee split can be checked against them.
    uint256 public volume;
    uint256 public feesPaid;

    /// @notice The same two numbers for routes whose fee came out of native. The fee always
    ///         comes out of the INPUT, so only a native-in route produces a native fee: a
    ///         route that sells a token FOR native pays its fee in that token and belongs to
    ///         `volume` and `feesPaid` above.
    uint256 public nativeVolume;
    uint256 public nativeFeesPaid;

    /// @notice Counts routes that were accepted with `out.recipient` set to the router or to
    ///         zero. Both are refused, so this has to stay 0 forever.
    uint256 public illegalRecipientAccepted;

    /// @notice Counts routes that ran a bridge pin somewhere the contract must refuse it: on
    ///         the `swap` door, and on the `bridge` door before the last call. Both are the
    ///         2026-09-13 re-review's findings H3 and H4, so this has to stay 0 forever.
    uint256 public bridgePinAccepted;

    /// @notice The native fee budget every accepted bridge announced, and what actually left
    ///         the router of it. The second can never exceed the first: the budget is bound by
    ///         `_pull`, only the last call may spend it, and the sweep returns the rest.
    uint256 public bridgeNativeAllowance;
    uint256 public bridgeNativeSpent;

    /// @notice Counts routes whose bridge call carried a non-canonical offset word and were
    ///         accepted anyway. The canonical encoding assertion has to keep this at 0.
    uint256 public forgedLayoutAccepted;

    /// @notice The last fuzzed token a successful route approved, so the allowance invariant
    ///         can look at it as well as at the three tokens it knows by name.
    address public lastArbitraryApproveTarget;

    constructor(
        DeSpellRouter routerAddress,
        MockERC20 inputToken,
        MockERC20 outputToken,
        MockERC20 thirdToken,
        MockRouterDex dexAddress,
        MockRouterVault vaultAddress,
        MockTokenMessenger messengerAddress,
        MockPayableTokenBridge poolAddress,
        address outputRecipient,
        address registeredReferrer
    ) {
        router = routerAddress;
        tokenIn = inputToken;
        tokenOut = outputToken;
        stray = thirdToken;
        dex = dexAddress;
        vault = vaultAddress;
        messenger = messengerAddress;
        pool = poolAddress;
        recipient = outputRecipient;
        referrer = registeredReferrer;
    }

    receive() external payable {}

    /**
     * @notice Takes the owner role the test nominated this contract for.
     * @dev Guarded rather than plain, because the invariant fuzzer calls every external
     *      function on a targeted contract and a second `acceptOwnership` would revert
     *      `NotPendingOwner` outside a try/catch, which `fail_on_revert = true` would report
     *      as a failure.
     */
    function acceptOwnership() external {
        if (router.pendingOwner() != address(this)) return;
        router.acceptOwnership();
    }

    // -- routes --------------------------------------------------------------

    function handleSwap(uint96 amountSeed, uint32 rateSeed, uint32 shareSeed, bool withReferrer) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint32 share = uint32(bound(shareSeed, 0, router.MAX_REFERRER_PPB()));

        uint256 fee = router.quoteSwapFee(amount, rate, address(tokenIn), address(tokenOut));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            _swapCalls(amountToRoute),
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

    /// @notice The vault route through the fee-free door. It stays out of `volume` on purpose:
    ///         a vault deposit is not a trade, the fee table gives it no rate, and counting it
    ///         as volume would make the fee floor invariant fail on a route that is supposed
    ///         to be free.
    function handleDeposit(uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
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

    /**
     * @notice The C3 regression detector. Sends the ordinary DEX swap route through `deposit`,
     *         the entry point whose fee rate is a constant zero.
     * @dev In v1 this succeeded and handed the caller a free swap, which is what the
     *      2026-09-11 audit found. Post-fix it always reverts `PinNotAllowedForDeposit` and
     *      lands in `rejected`.
     *
     *      The success branch is the detector: it adds the amount to `volume` and adds nothing
     *      to `feesPaid`, so the very first `invariant_feeNeverFallsBelowTheFloor` check after
     *      a successful call fails. That is also the one place the deposit path is aggregated
     *      into `volume` at all, which is why `handleDeposit` above must stay out of it.
     */
    function handleDepositThroughDex(uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        try router.deposit(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            _swapCalls(amount),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: recipient,
                minAmount: 0,
                baselineAmount: amount,
                surplusSharePpb: 0
            })
        ) {
            routed += 1;
            volume += amount;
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

        uint256 fee = router.quoteBridgeFee(amount, rate, address(tokenIn));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    amountToRoute,
                    DESTINATION_DOMAIN,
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
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_DOMAIN,
                bridgeTarget: address(messenger),
                recipient: recipient,
                nativeFeeBudget: 0,
                layout: new DeSpellRouter.LayoutWord[](0)
            })
        ) {
            routed += 1;
            volume += amount;
            feesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    /// @notice Native in, token out. The fee leaves as ETH at the fee recipient, which is why
    ///         this is the only handler that feeds `nativeVolume` and `nativeFeesPaid`.
    function handleSwapNativeIn(uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e18);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        uint256 amountToRoute = amount - fee;

        vm.deal(address(this), address(this).balance + amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: amountToRoute,
            data: abi.encodeWithSelector(MockRouterDex.buyWithNative.selector, address(tokenOut))
        });

        try router.swap{value: amount}(
            DeSpellRouter.Pull({token: address(0), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: recipient,
                minAmount: 0,
                baselineAmount: amountToRoute,
                surplusSharePpb: 0
            })
        ) {
            routed += 1;
            nativeVolume += amount;
            nativeFeesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    /// @notice Token in, native out. This is the leg that exercises `receive()` (the DEX pays
    ///         the router in native while the route is running) and the native branch of
    ///         `_sweep`. Its fee came out of the input token, so it counts as token volume.
    function handleSwapNativeOut(uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e18);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.sellForNative.selector, address(tokenIn), amountToRoute
            )
        });

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(0),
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

    /**
     * @notice Donates to the router in both shapes it can be donated to, then runs an ordinary
     *         swap so the donation leaves with the sweep.
     * @dev The token donation is a plain mint straight into the router, and the native one is a
     *      forced send, which is what `vm.deal` models: `receive()` never sees it, so it is the
     *      one way native can be sitting there at the start of a route.
     *
     *      Whatever is still stranded afterwards is drained unconditionally. Without that, a
     *      reverted swap would leave the donation behind and every later
     *      `invariant_routerHoldsNothing` would fail for a reason that has nothing to do with
     *      the router, which would turn a real assertion into noise.
     */
    function handleDonationThenSwap(uint96 amountSeed, uint96 donationSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint256 donation = bound(donationSeed, 0, 1e21);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        tokenIn.mint(address(router), donation);
        vm.deal(address(router), donation);

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            _swapCalls(amountToRoute),
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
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

        uint256 stranded = tokenIn.balanceOf(address(router));
        if (stranded != 0) {
            vm.prank(address(router));
            tokenIn.transfer(address(this), stranded);
        }
        if (address(router).balance != 0) vm.deal(address(router), 0);
    }

    /// @notice A swap whose output recipient is the router itself, or zero. Both are refused,
    ///         so the success branch is a bug report rather than a path.
    function handleRecipientManipulation(uint96 amountSeed, bool useRouter) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            _swapCalls(amount - fee),
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: useRouter ? address(router) : address(0),
                minAmount: 0,
                baselineAmount: 0,
                surplusSharePpb: 0
            })
        ) {
            illegalRecipientAccepted += 1;
            routed += 1;
            volume += amount;
            feesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    /**
     * @notice A route that approves a fuzzed token to the DEX alongside the two it needs.
     * @dev An `approve` pin is keyed by its SPENDER, so approving any token at all to the
     *      reviewed DEX is allowed by design. A random address is almost always an EOA and
     *      fails on `ApproveTargetHasNoCode`; whatever does succeed must leave no allowance
     *      behind, which `invariant_noAllowanceSurvivesARoute` checks on `stray` and on
     *      `lastArbitraryApproveTarget`.
     */
    function handleApproveArbitraryTarget(address target, uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](4);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: target,
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amount)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(stray),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amount)
        });
        calls[2] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountToRoute)
        });
        calls[3] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), amountToRoute, address(tokenOut)
            )
        });

        try router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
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
            lastArbitraryApproveTarget = target;
        } catch {
            rejected += 1;
        }
    }

    /**
     * @notice Tries to run the bridge pin where it does not belong: through `swap`, which has
     *         no `BridgeSpec` to compare anything with, and through `bridge` as an unannounced
     *         call before the last one.
     * @dev Both shapes succeeded before the 2026-09-13 re-review, and neither shows up in the
     *      balance invariants, because the money does leave the router in both: it just leaves
     *      for a destination nothing checked. So the detector has to be a counter on the
     *      success branch rather than an assertion about a balance.
     */
    function handleBridgePinOutsideItsPlace(uint96 amountSeed, bool throughSwap) external {
        uint256 amount = bound(amountSeed, 4, 1e24);
        uint256 amountToRoute = amount - router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        if (throughSwap) {
            DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
            calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
                target: address(tokenIn),
                value: 0,
                data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amountToRoute)
            });
            calls[1] = _burnCall(amountToRoute, recipient);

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
                bridgePinAccepted += 1;
            } catch {
                rejected += 1;
            }
            return;
        }

        DeSpellRouter.Call[] memory bridgeCalls = new DeSpellRouter.Call[](3);
        bridgeCalls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amountToRoute)
        });
        bridgeCalls[1] = _burnCall(amountToRoute - 1, address(this));
        bridgeCalls[2] = _burnCall(1, recipient);

        try router.bridge(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            bridgeCalls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_DOMAIN,
                bridgeTarget: address(messenger),
                recipient: recipient,
                nativeFeeBudget: 0,
                layout: new DeSpellRouter.LayoutWord[](0)
            })
        ) {
            bridgePinAccepted += 1;
        } catch {
            rejected += 1;
        }
    }

    /// @notice Random unreviewed calldata, to keep proving that the allowlist is the only way
    ///         in. A pinned pair that happens to take no arguments can genuinely succeed, so
    ///         the success branch books the fee like any other route.
    function handleUnpinnedRoute(address target, bytes4 selector, uint96 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint256 fee = router.quoteSwapFee(amount, 0, address(tokenIn), address(tokenOut));
        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](1);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: target, value: 0, data: abi.encodePacked(selector)});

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
            volume += amount;
            feesPaid += fee;
        } catch {
            rejected += 1;
        }
    }

    // -- owner powers --------------------------------------------------------

    /// @notice Opens and closes the fee-free door on the vault's `deposit` pin. This is the
    ///         only pin this handler ever writes: see the note on the contract above for why
    ///         the DEX pins and the fee recipient have to stay where `_deployFixture` put them.
    function handleOwnerTogglesVaultDepositRole(bool on) external {
        try router.setPin(
            address(vault),
            MockRouterVault.deposit.selector,
            true,
            on,
            NO_WORD,
            NO_WORD,
            address(vault).codehash,
            bytes32(0),
            address(0)
        ) {} catch {
            rejected += 1;
        }
    }

    function handlePause() external {
        try router.pause() {} catch {
            rejected += 1;
        }
    }

    function handleUnpause() external {
        try router.unpause() {} catch {
            rejected += 1;
        }
    }

    function handleSetReferrer(bool registered) external {
        try router.setReferrer(referrer, registered) {} catch {
            rejected += 1;
        }
    }

    // -- internals -----------------------------------------------------------

    /// @dev One `depositForBurn` call, the shape `lib/router/cctp.ts` builds.
    /// @notice A bridge whose messaging fee arrives as `msg.value`. The announced budget is
    ///         the only native the router may take in and the only native the route may spend,
    ///         which is what `invariant_bridgeNativeFeeNeverExceedsBudget` measures.
    function handleBridgeWithNativeFee(uint96 amountSeed, uint32 rateSeed, uint16 budgetSeed) external {
        _bridgeThroughThePool(amountSeed, rateSeed, budgetSeed, 0);
    }

    /// @notice The same route with a pool that hands part of the fee straight back. The refund
    ///         lands on the router mid-route and has to leave again in the same transaction.
    function handleBridgeRefundingPartOfTheBudget(
        uint96 amountSeed,
        uint32 rateSeed,
        uint16 budgetSeed,
        uint16 refundSeed
    ) external {
        _bridgeThroughThePool(amountSeed, rateSeed, budgetSeed, bound(refundSeed, 1, 10_000));
    }

    /// @notice The forged offset word, run as a handler so the fuzzer tries it in every order
    ///         and against every state the other handlers leave behind. It has to be refused
    ///         every single time, and `forgedLayoutAccepted` is what would say otherwise.
    function handleBridgeWithForgedOffsetWord(uint96 amountSeed, uint16 budgetSeed) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint256 budget = bound(budgetSeed, 0, 1e18);
        uint256 fee = router.quoteBridgeFee(amount, 0, address(tokenIn));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);
        vm.deal(address(this), address(this).balance + budget);

        bytes memory forged = _sendTokenData(amountToRoute);
        assembly ("memory-safe") {
            mstore(add(forged, 36), 0x180)
        }

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), target: address(pool), value: budget, data: forged});

        try router.bridge{value: budget}(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_EID,
                bridgeTarget: address(pool),
                recipient: recipient,
                nativeFeeBudget: budget,
                layout: _poolLayout()
            })
        ) {
            forgedLayoutAccepted += 1;
        } catch {
            rejected += 1;
        }
    }

    function _bridgeThroughThePool(
        uint96 amountSeed,
        uint32 rateSeed,
        uint16 budgetSeed,
        uint256 refundBps
    ) private {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 rate = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        uint256 budget = bound(budgetSeed, 0, 1e18);
        pool.setFeeRefundBps(refundBps);

        uint256 fee = router.quoteBridgeFee(amount, rate, address(tokenIn));
        uint256 amountToRoute = amount - fee;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);
        vm.deal(address(this), address(this).balance + budget);

        DeSpellRouter.Call[] memory calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(pool), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(pool),
            value: budget,
            data: _sendTokenData(amountToRoute)
        });

        uint256 poolBefore = address(pool).balance;
        try router.bridge{value: budget}(
            DeSpellRouter.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: rate, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.BridgeSpec({
                destinationDomainOrChainId: DESTINATION_EID,
                bridgeTarget: address(pool),
                recipient: recipient,
                nativeFeeBudget: budget,
                layout: _poolLayout()
            })
        ) {
            routed += 1;
            volume += amount;
            feesPaid += fee;
            bridgeNativeAllowance += budget;
            bridgeNativeSpent += address(pool).balance - poolBefore;
        } catch {
            rejected += 1;
        }
    }

    /// @dev Taxi mode: no extra options, no compose message, an empty `oftCmd`.
    function _sendTokenData(uint256 amount) private view returns (bytes memory) {
        return abi.encodeCall(
            MockPayableTokenBridge.sendToken,
            (
                MockPayableTokenBridge.SendParam({
                    dstEid: DESTINATION_EID,
                    to: bytes32(uint256(uint160(recipient))),
                    amountLD: amount,
                    minAmountLD: amount,
                    extraOptions: "",
                    composeMsg: "",
                    oftCmd: ""
                }),
                MockPayableTokenBridge.MessagingFee({nativeFee: 0, lzTokenFee: 0}),
                address(router)
            )
        );
    }

    /// @dev The pool pin's assertion: word 0 is the `SendParam` offset and it is canonical.
    function _poolLayout() private pure returns (DeSpellRouter.LayoutWord[] memory layout) {
        layout = new DeSpellRouter.LayoutWord[](2);
        layout[0] = DeSpellRouter.LayoutWord({word: POOL_OFFSET_WORD, value: POOL_CANONICAL_OFFSET});
        layout[1] =
            DeSpellRouter.LayoutWord({word: LAYOUT_LENGTH_WORD, value: POOL_CANONICAL_CALLDATA_LENGTH});
    }

    function _burnCall(uint256 amount, address mintRecipient)
        private
        view
        returns (DeSpellRouter.Call memory)
    {
        return DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (
                    amount,
                    DESTINATION_DOMAIN,
                    bytes32(uint256(uint160(mintRecipient))),
                    address(tokenIn),
                    bytes32(0),
                    0,
                    2000
                )
            )
        });
    }

    /// @dev The ordinary DEX route: approve the exact amount, then swap it.
    function _swapCalls(uint256 amountToRoute) private view returns (DeSpellRouter.Call[] memory calls) {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountToRoute)
        });
        calls[1] = DeSpellRouter.Call({layout: new DeSpellRouter.LayoutWord[](0), 
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(
                MockRouterDex.swap.selector, address(tokenIn), amountToRoute, address(tokenOut)
            )
        });
    }
}

/// @notice The invariants. Every one of them is a sentence from the contract documentation.
contract DeSpellRouterInvariantTest is RouterFixture {
    RouterHandler internal handler;

    function setUp() public {
        _deployFixture();
        handler = new RouterHandler(
            router, tokenIn, tokenOut, stray, dex, vault, messenger, pool, RECIPIENT, REFERRER
        );

        // The handler holds the owner role, so the invariants have to survive pins, the pause
        // flag and the referrer registry moving underneath them. The handover uses the two step
        // transfer the contract now has, which is also the only way to hand the role to a
        // contract that has to call in to claim it.
        vm.prank(OWNER);
        router.transferOwnership(address(handler));
        handler.acceptOwnership();
        assertEq(router.owner(), address(handler), "the handler did not take the owner role");

        targetContract(address(handler));
    }

    /// @notice Security claim 1: "The router holds nothing between transactions." Every entry
    ///         point ends by sweeping the output, the remaining input and any native out.
    function invariant_routerHoldsNothing() public view {
        _assertRouterEmpty();
    }

    /// @notice v1.2 security claim 7, the native half: a bridge route never spends more native
    ///         than the budget its `BridgeSpec` announced, in any order the fuzzer finds. The
    ///         second assertion is the same sentence for the assertion list: a route whose
    ///         bridge call carried a forged offset word is never accepted.
    function invariant_bridgeNativeFeeNeverExceedsBudget() public view {
        assertLe(
            handler.bridgeNativeSpent(),
            handler.bridgeNativeAllowance(),
            "a bridge route spent more native than it announced"
        );
        assertEq(
            handler.forgedLayoutAccepted(),
            0,
            "a bridge call with a non-canonical offset word was accepted"
        );
    }

    /// @notice Fee arithmetic, `FD9`: "a caller cannot ask for a cheaper route than the table
    ///         allows", and security claim 6: the fee-free door only runs pins the owner opened
    ///         it for. The second half is what `handleDepositThroughDex` attacks: a free swap
    ///         through `deposit` grows `volume` without growing `feesPaid`.
    /// @dev The floor is `MIN_FEE_PPB`, the smallest rate the class table can produce, because
    ///      the handlers mix swaps at the unclassified rate with bridge legs at the flat bridge
    ///      rate. A per route assertion would be a stronger statement, and the handlers already
    ///      make it: each one reads the router's own quote before it sends.
    function invariant_feeNeverFallsBelowTheFloor() public view {
        assertGe(
            handler.feesPaid() * PPB,
            handler.volume() * router.MIN_FEE_PPB(),
            "aggregate fee fell below the floor"
        );
    }

    /// @notice The same sentence for routes whose input was native. The fee comes out of the
    ///         input, so a native-in route pays its fee in ETH and is counted separately.
    function invariant_nativeFeeNeverFallsBelowTheFloor() public view {
        assertGe(
            handler.nativeFeesPaid() * PPB,
            handler.nativeVolume() * router.OTHER_FEE_PPB(),
            "aggregate native fee fell below the floor"
        );
    }

    /// @notice "The fee is a step inside the same transaction as the trade." Every native fee
    ///         the handler booked actually arrived, and nothing else ever sends ETH here.
    function invariant_nativeFeesAllArrived() public view {
        assertEq(FEE_RECIPIENT.balance, handler.nativeFeesPaid(), "native fee did not arrive in full");
    }

    /**
     * @notice Security claim 2: "No allowance survives a route, in either direction." Every
     *         `approve` a route makes is recorded in transient storage and set back to 0 before
     *         the entry point returns.
     * @dev The v1 version of this invariant asserted only
     *      `allowance(router, router) == 0`, which the router never writes, so it held whatever
     *      the contract did. It is kept here as one line, alongside the nine pairs that can
     *      actually be written: the three tokens the routes touch against the three spenders
     *      they approve. `stray` is the one that matters, because it is neither the input nor
     *      the output of any route and the final sweep therefore never covers it.
     */
    function invariant_noAllowanceSurvivesARoute() public view {
        address[3] memory tokens = [address(tokenIn), address(tokenOut), address(stray)];
        address[3] memory spenders = [address(dex), address(vault), address(messenger)];
        for (uint256 i = 0; i < tokens.length; ++i) {
            for (uint256 j = 0; j < spenders.length; ++j) {
                assertEq(
                    _allowanceOrZero(tokens[i], address(router), spenders[j]),
                    0,
                    "a route left an allowance behind"
                );
            }
        }
        assertEq(tokenIn.allowance(address(router), address(router)), 0, "router approved itself");

        address arbitrary = handler.lastArbitraryApproveTarget();
        if (arbitrary != address(0)) {
            assertEq(
                _allowanceOrZero(arbitrary, address(router), address(dex)),
                0,
                "a route left an allowance behind on an unreviewed token"
            );
        }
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

    /// @notice Security claim 5: "The owner cannot move funds." The fee recipient and the
    ///         referrer between them received exactly the fees the handler paid, so the split
    ///         never creates or destroys value no matter what the owner did in between.
    function invariant_feeSplitIsConserved() public view {
        assertEq(
            tokenIn.balanceOf(FEE_RECIPIENT) + tokenIn.balanceOf(REFERRER),
            handler.feesPaid(),
            "fee split lost or made money"
        );
    }

    /// @notice Security claim 7: "Money leaves this chain only through the last call of
    ///         `bridge`." A bridge pin is refused on the other two doors outright, and on the
    ///         bridge door anywhere but the last call, so no route can send funds off this
    ///         chain without the recipient and the destination having been compared with the
    ///         announcement the `Bridged` log then carries.
    function invariant_noBridgePinRunsOutsideTheLastCallOfBridge() public view {
        assertEq(handler.bridgePinAccepted(), 0, "a bridge pin ran where it must be refused");
    }

    /// @notice Audit finding on v1, item 5: "`out.recipient` cannot be this contract." Zero is
    ///         refused for the same reason, one step earlier.
    function invariant_noRouteAcceptsAForbiddenRecipient() public view {
        assertEq(
            handler.illegalRecipientAccepted(), 0, "a route sent its output to the router or to zero"
        );
    }
}

/**
 * @notice The golden `layoutHash` vectors, asserted on the Solidity side.
 * @dev A bridge pin stores `keccak256(abi.encode(LayoutWord[]))` and the route hands over the
 *      list, so the hash TypeScript computes and the hash this contract computes have to be
 *      the same number. If they are not, every bridge reverts, and it reverts **after** an
 *      immutable contract is already deployed.
 *
 *      The shared source of truth is `tests/fixtures/router-layout-hash-vectors.json`. This
 *      suite does not read it: `foundry.toml` sets `ffi = false` and `fs_permissions = []` on
 *      purpose, and opening the filesystem to the test runner to prove a hash would be a poor
 *      trade. Instead the literals below are the file's values, and
 *      `tests/router-pins.test.ts` asserts that this source carries exactly the hashes the
 *      fixture holds, so the two sides cannot drift apart silently.
 */
contract DeSpellRouterLayoutHashTest is RouterTestBase {
    /// @dev `stargate-send-token`, the production ten word assertion.
    bytes32 internal constant VECTOR_STARGATE =
        0x5d658e8484be62dbc3d162e3bb3c58eae30be970272aeb8f632f2451851d0ca8;
    /// @dev `two-words`.
    bytes32 internal constant VECTOR_TWO_WORDS =
        0xf63be956f2986bcffc54028a2b14679c425df850ae5ace0b0de5c2862a98cd47;
    /// @dev `debridge-create-salted-order`, the production twenty four word assertion.
    bytes32 internal constant VECTOR_DEBRIDGE =
        0xe76b0611bc54a69626e4b2a70473e04253404da39d983f0b3fdf1cc4df64683f;
    /// @dev `thirty-two-words`.
    bytes32 internal constant VECTOR_THIRTY_TWO =
        0xba4b5003ad3569e2e15c0a684526468fc9b3f13a9714af832e231ece2577aa56;
    /// @dev `highest-word-and-value`.
    bytes32 internal constant VECTOR_HIGHEST =
        0x31f771154208245957e526eb9c5efdd944d4c6c78aeefca57d2e863a32de9e8b;
    /// @dev `permit2-approve-base`, the first assertion on a pin that is not a bridge pin.
    bytes32 internal constant VECTOR_PERMIT2 =
        0xb3b1c923b582fdbcd484a15017b44e269e97f1d9ac904892c616a3059f6eaa45;

    /// @dev Base's Universal Router, the address the Permit2 vector binds `spender` to.
    address internal constant VECTOR_UNIVERSAL_ROUTER =
        0x6fF5693b99212Da76ad316178A184AB56D299b43;

    /// @dev `approve(address,address,uint160,uint48)`: four static head words plus the selector.
    uint256 internal constant PERMIT2_CANONICAL_CALLDATA_LENGTH = 4 + (4 * 32);

    /// @dev The sample router address the Stargate vector binds `refundAddress` to.
    address internal constant VECTOR_ROUTER = 0x1111111111111111111111111111111111111111;

    function test_layoutHashGoldenVectors() public pure {
        // Stargate `sendToken`: four head offsets, three empty tail lengths, the reviewed
        // `lzTokenFee` zero and `refundAddress` bound to the router.
        DeSpellRouter.LayoutWord[] memory stargate = new DeSpellRouter.LayoutWord[](10);
        stargate[0] = DeSpellRouter.LayoutWord({word: 0, value: 128});
        stargate[1] = DeSpellRouter.LayoutWord({word: 2, value: 0});
        stargate[2] = DeSpellRouter.LayoutWord({word: 3, value: uint256(uint160(VECTOR_ROUTER))});
        stargate[3] = DeSpellRouter.LayoutWord({word: 8, value: 224});
        stargate[4] = DeSpellRouter.LayoutWord({word: 9, value: 256});
        stargate[5] = DeSpellRouter.LayoutWord({word: 10, value: 288});
        stargate[6] = DeSpellRouter.LayoutWord({word: 11, value: 0});
        stargate[7] = DeSpellRouter.LayoutWord({word: 12, value: 0});
        stargate[8] = DeSpellRouter.LayoutWord({word: 13, value: 0});
        stargate[9] = DeSpellRouter.LayoutWord({
            word: LAYOUT_LENGTH_WORD,
            value: POOL_CANONICAL_CALLDATA_LENGTH
        });
        assertEq(keccak256(abi.encode(stargate)), VECTOR_STARGATE, "stargate-send-token");

        DeSpellRouter.LayoutWord[] memory two = new DeSpellRouter.LayoutWord[](2);
        two[0] = DeSpellRouter.LayoutWord({word: 0, value: 128});
        two[1] = DeSpellRouter.LayoutWord({word: 4, value: 30_110});
        assertEq(keccak256(abi.encode(two)), VECTOR_TWO_WORDS, "two-words");

        // deBridge `createSaltedOrder`: ten head offsets across both levels, the nine tail
        // lengths that place them, the two reviewed constants, the two recipient-flagged words
        // that carry the far-side address, and the canonical calldata length.
        DeSpellRouter.LayoutWord[] memory dln = new DeSpellRouter.LayoutWord[](24);
        dln[0] = DeSpellRouter.LayoutWord({word: 0, value: 192});
        dln[1] = DeSpellRouter.LayoutWord({word: 2, value: 832});
        dln[2] = DeSpellRouter.LayoutWord({word: 3, value: 0});
        dln[3] = DeSpellRouter.LayoutWord({word: 4, value: 864});
        dln[4] = DeSpellRouter.LayoutWord({word: 5, value: 896});
        dln[5] = DeSpellRouter.LayoutWord({word: 8, value: 352});
        dln[6] = DeSpellRouter.LayoutWord({word: 11, value: 416});
        dln[7] = DeSpellRouter.LayoutWord({word: 12, value: 0});
        dln[8] = DeSpellRouter.LayoutWord({word: 13, value: 480});
        dln[9] = DeSpellRouter.LayoutWord({word: 14, value: 544});
        dln[10] = DeSpellRouter.LayoutWord({word: 15, value: 576});
        dln[11] = DeSpellRouter.LayoutWord({word: 16, value: 608});
        dln[12] = DeSpellRouter.LayoutWord({word: 17, value: 20});
        dln[13] = DeSpellRouter.LayoutWord({word: 19, value: 20});
        dln[14] = DeSpellRouter.LayoutWord({word: 21, value: 20});
        dln[15] = DeSpellRouter.LayoutWord({word: 23, value: 0});
        dln[16] = DeSpellRouter.LayoutWord({word: 24, value: 0});
        dln[17] = DeSpellRouter.LayoutWord({word: 25, value: 0});
        dln[18] = DeSpellRouter.LayoutWord({word: 26, value: 0});
        dln[19] = DeSpellRouter.LayoutWord({word: 27, value: 0});
        dln[20] = DeSpellRouter.LayoutWord({word: 28, value: 0});
        dln[21] = DeSpellRouter.LayoutWord({word: LAYOUT_RECIPIENT_FLAG | 20, value: 0});
        dln[22] = DeSpellRouter.LayoutWord({word: LAYOUT_RECIPIENT_FLAG | 22, value: 0});
        dln[23] = DeSpellRouter.LayoutWord({
            word: LAYOUT_LENGTH_WORD,
            value: ORDER_CANONICAL_CALLDATA_LENGTH
        });
        assertEq(keccak256(abi.encode(dln)), VECTOR_DEBRIDGE, "debridge-create-salted-order");

        DeSpellRouter.LayoutWord[] memory ceiling = new DeSpellRouter.LayoutWord[](32);
        for (uint256 index = 0; index < 32; ++index) {
            ceiling[index] = DeSpellRouter.LayoutWord({word: uint8(index), value: index * 7 + 1});
        }
        assertEq(keccak256(abi.encode(ceiling)), VECTOR_THIRTY_TWO, "thirty-two-words");

        DeSpellRouter.LayoutWord[] memory highest = new DeSpellRouter.LayoutWord[](1);
        highest[0] = DeSpellRouter.LayoutWord({word: 31, value: type(uint256).max});
        assertEq(keccak256(abi.encode(highest)), VECTOR_HIGHEST, "highest-word-and-value");

        // Permit2 `approve`: the reviewed spender constant and the canonical calldata length.
        // This one is the swap path assertion, on a pin that declares no argument word at all.
        DeSpellRouter.LayoutWord[] memory permit2 = new DeSpellRouter.LayoutWord[](2);
        permit2[0] = DeSpellRouter.LayoutWord({
            word: 1,
            value: uint256(uint160(VECTOR_UNIVERSAL_ROUTER))
        });
        permit2[1] = DeSpellRouter.LayoutWord({
            word: LAYOUT_LENGTH_WORD,
            value: PERMIT2_CANONICAL_CALLDATA_LENGTH
        });
        assertEq(keccak256(abi.encode(permit2)), VECTOR_PERMIT2, "permit2-approve-base");
    }
}
