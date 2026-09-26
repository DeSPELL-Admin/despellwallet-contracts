// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellRouter} from "../DeSpellRouter.sol";
import {MockERC20} from "./MockERC20.sol";

/**
 * @notice A Universal Router stand-in with the two recipient sentinels and one V2 style command,
 *         enough to measure what the deployed router does when the command grammar is bypassed.
 * @dev `MSG_SENDER` (address(1)) pays whoever called `execute`, `ADDRESS_THIS` (address(2)) keeps
 *      the output here, and any other value is a literal recipient, which is the mapping both
 *      Universal Routers apply (`Dispatcher.map`, `LockAndMsgSender.map`). The input is pulled
 *      from the caller through a plain ERC-20 allowance, which is the Aerodrome router's first
 *      payment path; the Uniswap router's Permit2 path pulls from the same caller.
 */
contract MockCommandRouter {
    address internal constant MSG_SENDER = address(1);
    address internal constant ADDRESS_THIS = address(2);

    address internal lockedBy;

    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external {
        require(block.timestamp <= deadline, "deadline");
        require(commands.length == inputs.length, "length");
        lockedBy = msg.sender;
        for (uint256 index = 0; index < commands.length; ++index) {
            require(uint8(commands[index]) == 0x08, "command");
            (address recipient, uint256 amountIn, uint256 amountOutMin, address[] memory path, bool payerIsUser) =
                abi.decode(inputs[index], (address, uint256, uint256, address[], bool));
            require(payerIsUser, "payer");
            address to = recipient == MSG_SENDER ? lockedBy : recipient == ADDRESS_THIS ? address(this) : recipient;
            require(MockERC20(path[0]).transferFrom(lockedBy, address(this), amountIn), "pull");
            // One to one, so the arithmetic of the tests below is the arithmetic of the split.
            require(amountIn >= amountOutMin, "min");
            require(MockERC20(path[path.length - 1]).transfer(to, amountIn), "pay");
        }
        lockedBy = address(0);
    }
}

/**
 * @notice What the deployed router guarantees about a Universal Router call when the only thing
 *         the chain checks is the pin (`UR-V2V3`, 2026-09-26).
 * @dev The (router, `execute`) pin carries no layout (`layoutHash == 0`), because one pin opens
 *      V4, V3 and V2 commands and a layout list can only hold constants. So on chain the router
 *      checks target, selector, code hash and code presence, and nothing about the command bytes.
 *      What still holds is the output measurement: `swap` compares its own balance increase of
 *      `out.token` with `out.minAmount` and sweeps the result to `out.recipient`. These tests pin
 *      that sentence down, including its limit: an output split between the router and a third
 *      party passes whenever the router's share still covers the minimum. That remaining slice is
 *      what the off-chain grammar (recipient `MSG_SENDER` only, one command, byte for byte) closes.
 */
contract RouterCommandGrammarBackstopTest is StdAssertions, StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bool public constant IS_TEST = true;

    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;
    uint8 internal constant NO_WORD = 0xff;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GUARDIAN = address(0x6A6D);
    address internal constant FEE_RECIPIENT = address(0xFEE5);
    address internal constant USER = address(0xB0B);
    address internal constant ATTACKER = address(0xBAD);
    address internal constant MSG_SENDER = address(1);
    address internal constant ADDRESS_THIS = address(2);

    uint256 internal constant AMOUNT = 1_000e18;

    DeSpellRouter internal router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    MockCommandRouter internal commandRouter;
    uint256 internal routed;

    function setUp() public {
        router = new DeSpellRouter(OWNER, FEE_RECIPIENT, GUARDIAN);
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        commandRouter = new MockCommandRouter();

        vm.startPrank(OWNER);
        // Exactly the two pins `lib/router/pins.ts` makes from `AERODROME_UNIVERSAL_ROUTER_PIN_DRAFTS`:
        // the router as its own approve spender, and `execute` with no argument word and no layout.
        router.setPin(
            address(commandRouter),
            APPROVE_SELECTOR,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(commandRouter).codehash,
            bytes32(0),
            address(commandRouter)
        );
        router.setPin(
            address(commandRouter),
            MockCommandRouter.execute.selector,
            true,
            false,
            NO_WORD,
            NO_WORD,
            address(commandRouter).codehash,
            bytes32(0),
            address(0)
        );
        router.setInputCap(address(tokenIn), type(uint256).max);
        vm.stopPrank();

        // What `swap` itself takes, read from the router rather than recomputed here.
        routed = AMOUNT - router.quoteSwapFee(AMOUNT, 0, address(tokenIn), address(tokenOut));
        tokenIn.mint(USER, AMOUNT);
        tokenOut.mint(address(commandRouter), 10 * AMOUNT);
        vm.prank(USER);
        tokenIn.approve(address(router), AMOUNT);
    }

    function _input(address recipient, uint256 amountIn, uint256 amountOutMin) internal view returns (bytes memory) {
        address[] memory path = new address[](2);
        path[0] = address(tokenIn);
        path[1] = address(tokenOut);
        return abi.encode(recipient, amountIn, amountOutMin, path, true);
    }

    function _calls(bytes memory commands, bytes[] memory inputs)
        internal
        view
        returns (DeSpellRouter.Call[] memory calls)
    {
        calls = new DeSpellRouter.Call[](2);
        calls[0] = DeSpellRouter.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(commandRouter), routed),
            layout: new DeSpellRouter.LayoutWord[](0)
        });
        calls[1] = DeSpellRouter.Call({
            target: address(commandRouter),
            value: 0,
            data: abi.encodeCall(MockCommandRouter.execute, (commands, inputs, block.timestamp + 600)),
            layout: new DeSpellRouter.LayoutWord[](0)
        });
    }

    function _one(address recipient) internal view returns (DeSpellRouter.Call[] memory) {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input(recipient, routed, routed);
        return _calls(hex"08", inputs);
    }

    function _swap(DeSpellRouter.Call[] memory calls, uint256 minAmount) internal returns (uint256) {
        vm.prank(USER);
        return router.swap(
            DeSpellRouter.Pull({token: address(tokenIn), amount: AMOUNT}),
            calls,
            DeSpellRouter.FeeSpec({ratePpb: 0, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouter.OutSpec({
                token: address(tokenOut),
                recipient: USER,
                minAmount: minAmount,
                baselineAmount: minAmount,
                surplusSharePpb: 0
            })
        );
    }

    /// The shape the grammar admits: recipient `MSG_SENDER` lands the output in the router, the
    /// router measures it and sweeps it to the route recipient, and nothing stays behind.
    function test_msgSenderRecipientDeliversThroughTheRouter() public {
        uint256 amountOut = _swap(_one(MSG_SENDER), routed);
        assertEq(amountOut, routed);
        assertEq(tokenOut.balanceOf(USER), routed);
        assertEq(tokenOut.balanceOf(address(router)), 0);
        assertEq(tokenIn.balanceOf(address(router)), 0);
        assertEq(tokenIn.allowance(address(router), address(commandRouter)), 0);
    }

    /// A literal recipient (a third party, or even the user's own address) bypasses the router's
    /// output measurement, so the route reverts on the minimum the user signed.
    function test_literalRecipientRevertsOnTheOutputMeasurement() public {
        DeSpellRouter.Call[] memory calls = _one(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.InsufficientOutput.selector, 0, routed));
        _swap(calls, routed);
        calls = _one(USER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.InsufficientOutput.selector, 0, routed));
        _swap(calls, routed);
    }

    /// `ADDRESS_THIS` strands the output inside the command router, where the next caller could
    /// sweep it. On chain the route reverts for the same reason as above.
    function test_addressThisRecipientReverts() public {
        DeSpellRouter.Call[] memory calls = _one(ADDRESS_THIS);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.InsufficientOutput.selector, 0, routed));
        _swap(calls, routed);
    }

    /// The limit of the on-chain guarantee, measured rather than argued. Two commands split the
    /// input between the router and a third party. The route stands exactly when the router's
    /// share covers the minimum, and then the third party walks away with the rest. So the chain
    /// alone bounds the loss by `output - minAmount`, the slippage slice, and the grammar's one
    /// command with recipient `MSG_SENDER` is what takes that slice to zero.
    function testFuzz_splitOutputIsBoundedByTheSignedMinimum(uint256 toRouter, uint256 minAmount) public {
        toRouter = bound(toRouter, 1, routed - 1);
        minAmount = bound(minAmount, 1, routed);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(MSG_SENDER, toRouter, 0);
        inputs[1] = _input(ATTACKER, routed - toRouter, 0);
        DeSpellRouter.Call[] memory calls = _calls(hex"0808", inputs);
        if (toRouter < minAmount) {
            vm.expectRevert(abi.encodeWithSelector(DeSpellRouter.InsufficientOutput.selector, toRouter, minAmount));
            _swap(calls, minAmount);
            return;
        }
        _swap(calls, minAmount);
        assertEq(tokenOut.balanceOf(USER), toRouter);
        assertEq(tokenOut.balanceOf(ATTACKER), routed - toRouter);
        assertLe(tokenOut.balanceOf(ATTACKER), routed - minAmount);
    }
}
