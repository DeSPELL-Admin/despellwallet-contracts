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
