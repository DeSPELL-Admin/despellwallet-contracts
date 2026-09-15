// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MockERC20} from "./MockERC20.sol";

/**
 * @notice Mocks for the DeSpell router tests. Nothing here is ever deployed for real.
 * @dev These deliberately carry no forge-std import, because two different test runners use
 *      them: `contracts/test/DeSpellRouter.t.sol` under `forge test`, and
 *      `tests/router-contract.test.ts` which runs the same bytecode inside an in-process
 *      EVM out of `contracts/artifacts/DeSpellRouter.json`. Keeping the mocks plain solc
 *      source is what lets one file serve both.
 */

/// @notice A DEX with its own inventory. Every leg trades at `outPerInBps`, so a test can
///         predict the output exactly and a fuzz run can assert on it.
contract MockRouterDex {
    /// @notice Output per input, in basis points. 10,000 is one for one.
    uint256 public outPerInBps = 10_000;

    error NativeSendFailed();

    function setRate(uint256 bps) external {
        outPerInBps = bps;
    }

    /// @notice Token in, token out. Pulls with an allowance, which is what makes the router's
    ///         `approve` step part of the route.
    function swap(address tokenIn, uint256 amountIn, address tokenOut) external returns (uint256 amountOut) {
        MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        amountOut = (amountIn * outPerInBps) / 10_000;
        MockERC20(tokenOut).transfer(msg.sender, amountOut);
    }

    /// @notice Native in, token out.
    function buyWithNative(address tokenOut) external payable returns (uint256 amountOut) {
        amountOut = (msg.value * outPerInBps) / 10_000;
        MockERC20(tokenOut).transfer(msg.sender, amountOut);
    }

    /// @notice Token in, native out. Exercises the router's `receive()`.
    function sellForNative(address tokenIn, uint256 amountIn) external returns (uint256 amountOut) {
        MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        amountOut = (amountIn * outPerInBps) / 10_000;
        (bool ok,) = msg.sender.call{value: amountOut}("");
        if (!ok) revert NativeSendFailed();
    }

    receive() external payable {}
}

/// @notice A minimal ERC-4626 shaped vault. Shares are its own ERC-20 so the router can
///         measure and sweep them like any other output token.
contract MockRouterVault {
    address public immutable asset;

    mapping(address holder => uint256 amount) public balanceOf;
    mapping(address holder => mapping(address spender => uint256 amount)) public allowance;

    uint256 public totalSupply;

    error InsufficientBalance();
    error InsufficientAllowance();

    constructor(address underlying) {
        asset = underlying;
    }

    /// @notice ERC-4626 `deposit`. One share per asset, which keeps the arithmetic out of
    ///         the way of what is actually under test.
    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        MockERC20(asset).transferFrom(msg.sender, address(this), assets);
        shares = assets;
        balanceOf[receiver] += shares;
        totalSupply += shares;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) revert InsufficientAllowance();
        allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 current = balanceOf[from];
        if (current < amount) revert InsufficientBalance();
        balanceOf[from] = current - amount;
        balanceOf[to] += amount;
    }
}

/// @notice Wrapped native, the smallest version that still behaves like WETH9.
contract MockWeth {
    mapping(address holder => uint256 amount) public balanceOf;
    mapping(address holder => mapping(address spender => uint256 amount)) public allowance;

    error InsufficientBalance();
    error InsufficientAllowance();
    error NativeSendFailed();

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        uint256 current = balanceOf[msg.sender];
        if (current < amount) revert InsufficientBalance();
        balanceOf[msg.sender] = current - amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert NativeSendFailed();
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) revert InsufficientAllowance();
        allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 current = balanceOf[from];
        if (current < amount) revert InsufficientBalance();
        balanceOf[from] = current - amount;
        balanceOf[to] += amount;
    }
}

/// @notice A token that taxes every move. The router charges its fee on what actually
///         arrived, so a route in this token has to still balance.
contract MockTaxedERC20 {
    /// @notice 1% burned on every move.
    uint256 public constant TAX_BPS = 100;

    mapping(address holder => uint256 amount) public balanceOf;
    mapping(address holder => mapping(address spender => uint256 amount)) public allowance;

    error InsufficientBalance();
    error InsufficientAllowance();

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) revert InsufficientAllowance();
        allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 current = balanceOf[from];
        if (current < amount) revert InsufficientBalance();
        balanceOf[from] = current - amount;
        balanceOf[to] += amount - ((amount * TAX_BPS) / 10_000);
    }
}

/// @notice A token whose `transfer` returns false instead of reverting. The router must read
///         the return value and refuse rather than believing the call succeeded.
contract MockFalseReturnERC20 {
    mapping(address holder => uint256 amount) public balanceOf;
    mapping(address holder => mapping(address spender => uint256 amount)) public allowance;

    bool public transferReturns;

    function setTransferReturns(bool value) external {
        transferReturns = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address, uint256) external view returns (bool) {
        return transferReturns;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/**
 * @notice A CCTP-shaped burner. The argument list is `TokenMessengerV2.depositForBurn`
 *         verbatim, so the calldata `lib/router/cctp.ts` builds is the calldata this mock
 *         decodes, and a change to either side shows up as a test failure rather than as a
 *         surprise on chain.
 * @dev `refundBps` is the knob the bridge tests turn. At 0 the mock keeps everything, which
 *      is what a burn looks like from the router's side. Above 0 it hands part of the
 *      amount straight back, which is what a bridge that accepts less than it was offered
 *      looks like, and the router's sweep has to return that to the caller.
 */
contract MockTokenMessenger {
    uint256 public refundBps;

    uint256 public burned;
    uint256 public calls;
    uint32 public lastDestinationDomain;
    bytes32 public lastMintRecipient;
    address public lastBurnToken;
    bytes32 public lastDestinationCaller;
    uint256 public lastMaxFee;
    uint32 public lastFinalityThreshold;

    error MaxFeeAboveAmount();

    function setRefundBps(uint256 bps) external {
        refundBps = bps;
    }

    function depositForBurn(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold
    ) external {
        if (maxFee > amount) revert MaxFeeAboveAmount();
        MockERC20(burnToken).transferFrom(msg.sender, address(this), amount);

        uint256 refund = (amount * refundBps) / 10_000;
        if (refund != 0) MockERC20(burnToken).transfer(msg.sender, refund);

        burned += amount - refund;
        calls += 1;
        lastDestinationDomain = destinationDomain;
        lastMintRecipient = mintRecipient;
        lastBurnToken = burnToken;
        lastDestinationCaller = destinationCaller;
        lastMaxFee = maxFee;
        lastFinalityThreshold = minFinalityThreshold;
    }
}

/// @notice A bridge that takes native instead of a token, so the bridge path's native pull
///         has something to send to. `refundBps` behaves exactly as it does above.
contract MockNativeBridge {
    uint256 public refundBps;

    uint256 public sent;
    uint256 public lastDestinationChainId;
    address public lastRecipient;

    error NativeSendFailed();

    function setRefundBps(uint256 bps) external {
        refundBps = bps;
    }

    function bridgeNative(uint256 destinationChainId, address recipient) external payable {
        uint256 refund = (msg.value * refundBps) / 10_000;
        sent += msg.value - refund;
        lastDestinationChainId = destinationChainId;
        lastRecipient = recipient;
        if (refund != 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            if (!ok) revert NativeSendFailed();
        }
    }
}

/// @notice A DEX that calls the router again from inside the route. The transient guard has
///         to stop it.
contract MockReentrantDex {
    address public router;
    bytes public payload;

    function arm(address routerAddress, bytes calldata callData) external {
        router = routerAddress;
        payload = callData;
    }

    function swap(address, uint256, address) external returns (uint256) {
        (bool ok, bytes memory reason) = router.call(payload);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(reason, 0x20), mload(reason))
            }
        }
        return 0;
    }
}

/// @notice Refuses native. Used to prove the router surfaces a failed native send instead of
///         swallowing it.
contract MockNativeRejector {
    error NoThankYou();

    receive() external payable {
        revert NoThankYou();
    }
}

/**
 * @notice A caller that pushes native back into the router while the router is refunding it.
 * @dev `_sweep` sends the leftover native last and `_sendNative` forwards all gas, so this
 *      contract's `receive()` runs inside that transfer, and the router's own `receive()` still
 *      accepts native because the reentrancy flag is set until `_sweep` returns. Before the
 *      2026-09-15 review's `L7` the pushed wei stayed in the router with no owner power able to
 *      move it. It now reverts `NativeResidue`, which is what this mock exists to prove.
 */
contract MockNativeBouncer {
    address payable public immutable router;
    uint256 public bounce;

    constructor(address payable router_) {
        router = router_;
    }

    function setBounce(uint256 amount) external {
        bounce = amount;
    }

    function call(bytes calldata data, uint256 value) external payable returns (bytes memory) {
        return callTarget(router, data, value);
    }

    function callTarget(address target, bytes memory data, uint256 value)
        public
        payable
        returns (bytes memory)
    {
        (bool ok, bytes memory result) = target.call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 0x20), mload(result))
            }
        }
        return result;
    }

    receive() external payable {
        uint256 amount = bounce;
        if (amount == 0) return;
        bounce = 0;
        (bool ok,) = router.call{value: amount}("");
        ok; // 되돌아가면 그것도 결과다. 라우터의 `_sweep`이 잔액을 다시 재는 것이 요점이다.
    }
}

/// @notice A target that does nothing. Used for pin tests where the call itself is irrelevant
///         and only the allowlist decision is under test.
contract MockPinTarget {
    uint256 public touched;

    function ping() external {
        touched += 1;
    }

    function pong() external {
        touched += 2;
    }
}

/**
 * @notice Permit2's `approve(address token, address spender, uint160 amount, uint48 expiration)`
 *         shape, which is the pin the swap path assertion exists for.
 * @dev Four static head words and no bridge argument at all, so before 2026-09-15 its pin could
 *      carry no `layoutHash` and the only thing binding `spender` to one chain's Universal
 *      Router was the TypeScript shape. A route assembled anywhere else could name any spender
 *      and the allowlist would still say "Permit2's approve may be called". The assertion list
 *      is that binding written where the contract can hold it.
 */
contract MockPermit2 {
    struct Allowance {
        uint160 amount;
        uint48 expiration;
    }

    mapping(address token => mapping(address spender => Allowance allowance)) public allowances;

    function approve(address token, address spender, uint160 amount, uint48 expiration) external {
        allowances[token][spender] = Allowance({amount: amount, expiration: expiration});
    }
}

/**
 * @notice A Stargate shaped bridge: the first argument is a dynamic tuple, the messaging fee
 *         arrives as `msg.value`, and the pool pulls the ERC-20 itself.
 * @dev This is the shape the canonical-encoding assertion exists for. `sendToken`'s head is
 *      four words (the `SendParam` offset, the two `MessagingFee` words and the refund
 *      address), so the canonical offset is `0x80` and `dstEid`·`to` sit at words 4 and 5.
 *      Point word 0 somewhere else and those two words stop meaning what the pin says they
 *      mean, which is exactly what `layoutHash` is there to refuse.
 *
 *      `feeRefundBps` is the knob the budget tests turn: at 0 the pool keeps the whole
 *      messaging fee, above 0 it hands part of it back to `refundAddress`, which is the
 *      router, and the router's sweep has to return that to the caller.
 */
contract MockPayableTokenBridge {
    struct SendParam {
        uint32 dstEid;
        bytes32 to;
        uint256 amountLD;
        uint256 minAmountLD;
        bytes extraOptions;
        bytes composeMsg;
        bytes oftCmd;
    }

    struct MessagingFee {
        uint256 nativeFee;
        uint256 lzTokenFee;
    }

    address public immutable token;

    uint256 public feeRefundBps;
    uint256 public sent;
    uint256 public nativeTaken;
    uint256 public calls;
    uint32 public lastDstEid;
    bytes32 public lastTo;
    /// @dev Where the unspent native actually went. A refund address the route chose freely
    ///      is the 2026-09-15 review's `H2`, so a test needs to be able to read it back.
    address public lastRefundAddress;

    error NativeRefundFailed();

    constructor(address token_) {
        token = token_;
    }

    function setFeeRefundBps(uint256 bps) external {
        feeRefundBps = bps;
    }

    function sendToken(SendParam calldata sendParam, MessagingFee calldata, address refundAddress)
        external
        payable
        returns (uint256 amountSentLD)
    {
        MockERC20(token).transferFrom(msg.sender, address(this), sendParam.amountLD);
        amountSentLD = sendParam.amountLD;
        sent += amountSentLD;
        calls += 1;
        lastDstEid = sendParam.dstEid;
        lastTo = sendParam.to;

        lastRefundAddress = refundAddress;
        uint256 refund = (msg.value * feeRefundBps) / 10_000;
        nativeTaken += msg.value - refund;
        if (refund != 0) {
            (bool ok,) = refundAddress.call{value: refund}("");
            if (!ok) revert NativeRefundFailed();
        }
    }
}

/**
 * @notice A deBridge DLN shaped order source: a dynamic tuple whose far-side recipient is a
 *         `bytes` field rather than a word, plus a fixed native fee taken as `msg.value`.
 * @dev The router cannot bind a `bytes` recipient through `recipientWord`, because that word
 *      holds an offset rather than an address. What it can do is assert the words behind the
 *      offset, and this mock exists so a test can prove that an assertion on the
 *      `receiverDst` data word refuses an order addressed to someone else.
 */
contract MockOrderBridge {
    struct OrderCreation {
        address giveTokenAddress;
        uint256 giveAmount;
        bytes takeTokenAddress;
        uint256 takeAmount;
        uint256 takeChainId;
        bytes receiverDst;
        address givePatchAuthoritySrc;
        bytes orderAuthorityAddressDst;
        bytes allowedTakerDst;
        bytes externalCall;
        bytes allowedCancelBeneficiarySrc;
    }

    uint256 public fixedNativeFee;
    uint256 public taken;
    uint256 public nativeTaken;
    uint256 public lastTakeChainId;
    bytes public lastReceiverDst;
    /// @dev The destination-chain call the order carries. An offset pointed at a forged tail
    ///      is how this field gets filled while the word at the canonical position reads zero,
    ///      which is the 2026-09-15 review's `H1`.
    bytes public lastExternalCall;
    address public lastGivePatchAuthority;

    error NativeFeeMismatch();

    function setFixedNativeFee(uint256 value) external {
        fixedNativeFee = value;
    }

    function createSaltedOrder(
        OrderCreation calldata order,
        uint64,
        bytes calldata,
        uint32,
        bytes calldata,
        bytes calldata
    ) external payable returns (bytes32 orderId) {
        if (msg.value != fixedNativeFee) revert NativeFeeMismatch();
        MockERC20(order.giveTokenAddress).transferFrom(msg.sender, address(this), order.giveAmount);
        taken += order.giveAmount;
        nativeTaken += msg.value;
        lastTakeChainId = order.takeChainId;
        lastReceiverDst = order.receiverDst;
        lastExternalCall = order.externalCall;
        lastGivePatchAuthority = order.givePatchAuthoritySrc;
        orderId = keccak256(abi.encode(order.giveAmount, order.takeChainId, order.receiverDst));
    }
}
