// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @title DeSpellRouter
 * @notice The immutable contract that executes one DeSpell route inside one transaction.
 *         It pulls the user's input token, takes the DeSpell fee out of that input before
 *         any routing happens, runs a short list of reviewed calls, checks the output
 *         against the minimum the user was shown, and then hands every remaining balance
 *         back out. Nothing stays here between transactions.
 *
 * @dev ## What this contract is for
 *
 *      DeSpell charges its fee in two different places depending on the wallet. A Kernel
 *      smart account carries the ERC-7579 fee hook (`DeSpellFeeHook`), which reads a batch
 *      and refuses it when the fee leg is missing. An external wallet signing one
 *      transaction at a time has no hook and no batch, so nothing can hold it to a fee.
 *      This router is the single place that covers both: the fee is a step inside the same
 *      transaction as the trade, so a reverted trade reverts the fee with it, and a route
 *      that skips the fee is a route this contract never ran.
 *
 *      The hook already knows about this contract. Hook v3 has a trusted router list
 *      (`setRouterTrusted`), and a batch whose interactions are all calls to a trusted
 *      router (or `approve` calls whose spender is a trusted router) skips the hook's fee
 *      check entirely, because the fee was already taken in here. See
 *      `contracts/README-fee-hook.md` section 0.1 and founder decision `FD6`.
 *
 *      ## The security claim, stated so it can be checked
 *
 *      1. **The router holds nothing between transactions.** Every entry point ends by
 *         sending the whole output balance to the recipient, the whole remaining input
 *         balance to the caller, and any remaining native to the caller. `receive()`
 *         rejects native that arrives outside a route, so native cannot accumulate here
 *         at all except through a forced send (SELFDESTRUCT or a block reward), which the
 *         final sweep hands to the next caller.
 *      2. **No standing allowance ever points at this contract.** The router pulls an
 *         exact amount with `transferFrom` and approves downstream spenders for an exact
 *         amount inside the route. There is no "approve the router once and forget"
 *         pattern, so a bug in a later version cannot reach into a wallet that used an
 *         earlier one.
 *      3. **No arbitrary call target.** Every call in the route is checked against an
 *         owner-curated pin: target, selector, and (unless the target is a proxy) the
 *         keccak256 of its runtime code. `approve` is checked against the spender instead
 *         of the token, because the token is the user's own asset while the spender is the
 *         address that receives power over it.
 *      4. **No DELEGATECALL anywhere.** The `Call` struct has no call-type field, so the
 *         router cannot be asked to borrow code. `scripts/build-router.mjs` sweeps the
 *         compiled runtime for opcodes 0xf4 and 0xf2 and refuses to write the artifact if
 *         it finds either, and `tests/router-contract.test.ts` asserts the same thing on
 *         the committed artifact.
 *      5. **The owner cannot move funds.** The owner sets pins, the fee recipient, the
 *         referrer registry, the guardian, and the pause flag. There is no function on
 *         this contract, owner-gated or not, that moves a balance the contract is not
 *         already in the middle of routing.
 *
 *      Together those bound the worst case of any single bug to the funds inside that one
 *      transaction, which are the funds the caller chose to put in.
 *
 *      ## Fee arithmetic
 *
 *      Rates are parts per billion, the same unit as the fee hook, because the founder's
 *      rate table needs numbers that basis points cannot express (`G10`). 1 ppb =
 *      0.0000001%, so 0.25% = 2,500,000 ppb and the 1% ceiling = 10,000,000 ppb.
 *
 *      `swap` clamps the caller's rate up to `SWAP_FLOOR_PPB` and rejects anything above
 *      `MAX_FEE_PPB`. The floor is the same single number the hook enforces (`FD9`), so a
 *      caller cannot ask for a cheaper route than the hook would have allowed. On Ethereum
 *      mainnet (chain id 1) the rate is 0: gas there costs more than the fee is worth, and
 *      the founder decided the nominal rate is not collected (`G10` item c).
 *
 *      `deposit` has no fee at all. Its floor is 0. A vault deposit is not a trade and the
 *      fee table gives it no rate.
 *
 *      The fee rounds up, matching the hook and its client mirror. The referrer split
 *      rounds down out of the fee, so the two parts can never exceed the fee.
 *
 *      ## Deployment
 *
 *      Immutable, no proxy, CREATE2 through the Arachnid deterministic deployment proxy
 *      (`0x4e59b44847b379578588920cA78FbF26c0B4956C`) so the address is the same on every
 *      chain (`FD5`). The salt carries the version:
 *
 *          salt = keccak256(abi.encodePacked("DeSpellRouter", VERSION))
 *
 *      A new version is a new salt and therefore a new address, deployed alongside the old
 *      one rather than over it. Migration costs nothing because the router holds no user
 *      balance and no user allowance points at it. The constructor arguments are part of
 *      the initcode and therefore part of the address, so owner, fee recipient and guardian
 *      must be passed identically on every chain. `scripts/deploy-router.mjs` prints the
 *      predicted address before it sends anything.
 *
 *      ## Requires EIP-1153
 *
 *      The reentrancy guard uses transient storage (TSTORE/TLOAD). Every chain in this
 *      repository's chain table is post-Cancun, and the fee hook is already compiled with
 *      `evmVersion = cancun` for the same reason. A chain without EIP-1153 would revert on
 *      the first entry rather than silently run unguarded, which is the correct failure.
 *
 *      ## The bridge path
 *
 *      `bridge` runs the same order as `swap` and charges the same fee, but it has no
 *      `OutSpec`, because the output lands on another chain and cannot be measured here.
 *      What takes its place is `BridgeSpec`, which announces nothing more than where the
 *      money is going: a destination number and the address that takes it there. The
 *      target is checked against the last call in the route, so the announcement is a
 *      claim this contract verifies rather than a label it copies into a log.
 *
 *      The router knows nothing about any particular bridge. A CCTP transfer is an
 *      `approve` followed by a `depositForBurn`, both of them ordinary pinned calls, and
 *      the adapter that builds them lives in TypeScript (`lib/router/cctp.ts`). Adding a
 *      second bridge adds pins and a call builder, never a line in here.
 *
 *      ## Not in v1
 *
 *      There are no EIP-712 orders, no order book, no partial fills, no RFQ, no proxy, no
 *      custody, no fee tiers, no surplus capture (`FD1` keeps v1 at zero and asks only for
 *      the measurement), no Permit2 (v2), and no bridge filler of our own. The router does
 *      not wait for, prove, or settle the destination side of a bridge: it hands the input
 *      to a reviewed bridge contract and the bridge's own attestation flow takes it from
 *      there.
 */
contract DeSpellRouter {
    // -- Units and limits ----------------------------------------------------

    /// @notice Denominator for every rate on this contract. Rates are parts per billion.
    uint256 internal constant PPB_DENOMINATOR = 1_000_000_000;

    /// @notice Hard ceiling on the fee rate a caller may ask for: 10,000,000 ppb = 1%.
    ///         Same number as `DeSpellFeeHook.MAX_FEE_RATE_PPB`.
    uint32 public constant MAX_FEE_PPB = 10_000_000;

    /// @notice Floor the `swap` path clamps up to: 2,500,000 ppb = 0.25%. Same number the
    ///         hook enforces, so neither path can undercut the other (`FD9`).
    uint32 public constant SWAP_FLOOR_PPB = 2_500_000;

    /// @notice Ceiling on the referrer's share of the DeSpell fee: 500,000,000 ppb = 50%
    ///         (`FD3`). The share is a share of our fee, never of the user's amount.
    uint32 public constant MAX_REFERRER_PPB = 500_000_000;

    /// @notice Ethereum mainnet collects no fee. See the fee arithmetic note above.
    uint256 internal constant ETHEREUM_MAINNET_CHAIN_ID = 1;

    /// @notice The zero address stands for the chain's native asset in `Pull` and `OutSpec`.
    address internal constant NATIVE = address(0);

    /// @notice `approve(address,uint256)`.
    bytes4 internal constant SELECTOR_APPROVE = 0x095ea7b3;

    /// @notice `balanceOf(address)`.
    bytes4 internal constant SELECTOR_BALANCE_OF = 0x70a08231;

    /// @notice `transfer(address,uint256)`.
    bytes4 internal constant SELECTOR_TRANSFER = 0xa9059cbb;

    /// @notice `transferFrom(address,address,uint256)`.
    bytes4 internal constant SELECTOR_TRANSFER_FROM = 0x23b872dd;

    /// @notice A well formed `approve(address,uint256)` is 4 + 32 + 32 bytes. Anything else
    ///         is rejected rather than parsed, the same rule the hook applies.
    uint256 internal constant APPROVE_CALLDATA_LENGTH = 68;

    /// @notice Version string that goes into the CREATE2 salt. Part of the deployed code so
    ///         an address can be asked what it is.
    string public constant VERSION = "v1";

    /// @notice Transient slot holding the reentrancy flag.
    bytes32 internal constant REENTRANCY_SLOT = keccak256("despell.router.v1.reentrancy");

    // -- Call shapes ---------------------------------------------------------

    /// @notice What the router takes from the caller. `token == address(0)` means native,
    ///         and then `msg.value` must equal `amount` exactly.
    struct Pull {
        address token;
        uint256 amount;
    }

    /// @notice One step of the route. There is deliberately no call-type field: the router
    ///         can only CALL, never DELEGATECALL or CALLCODE.
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    /// @notice The DeSpell fee for this route. `ratePpb` is clamped up to `SWAP_FLOOR_PPB`
    ///         on the swap path and must not exceed `MAX_FEE_PPB`. An unregistered
    ///         `referrer` is demoted to a zero share rather than reverting (`FD3`).
    struct FeeSpec {
        uint32 ratePpb;
        address referrer;
        uint32 referrerSharePpb;
    }

    /// @notice What the route must produce. `minAmount` is the number the user was shown.
    ///         `baselineAmount` is the public aggregator quote the route is measured
    ///         against; the difference is emitted so the eight week distribution study
    ///         (`FD1`) has data. `surplusSharePpb` must be 0 in v1.
    struct OutSpec {
        address token;
        address recipient;
        uint256 minAmount;
        uint256 baselineAmount;
        uint32 surplusSharePpb;
    }

    /// @notice Where a bridge route is sending the money. This is the bridge path's stand-in
    ///         for `OutSpec`, and it deliberately asks for no output measurement: the output
    ///         arrives on another chain, so nothing this contract can read would be the
    ///         truth about it.
    /// @dev `destinationDomainOrChainId` is whatever number the bridge itself uses to name a
    ///      destination. CCTP calls it a domain (Base is 6, Arbitrum is 3); a canonical
    ///      rollup bridge has no such number and uses the destination chain id. The router
    ///      never interprets it, it only puts it in the log, which is the one place an
    ///      indexer can learn where a route went without decoding a bridge's calldata.
    ///      `bridgeTarget` is checked against the last call of the route, so it cannot
    ///      disagree with what actually happened.
    struct BridgeSpec {
        uint256 destinationDomainOrChainId;
        address bridgeTarget;
    }

    /// @notice One entry of the allowlist.
    /// @dev `allowed` says whether this (address, selector) pair may be used at all.
    ///      `codeHash` is the expected `address.codehash`, and `bytes32(0)` turns the check
    ///      off. A proxy is the case that needs the distinction: its own runtime code is
    ///      stable, so pinning it works, but it says nothing about the implementation behind
    ///      it, so passing that check is not the guarantee it looks like.
    ///      `lib/router/pins.ts` sends the proxy's own hash (stricter, and free) and marks
    ///      the entry `codeHashGuaranteed: false` so an operator reading the list is not
    ///      misled. `bytes32(0)` stays available for a target whose code is expected to move.
    ///      `spender` is zero for a call-target pin. For an `approve` pin it is the pinned
    ///      spender itself, which is also the address the key was built from, so the two
    ///      roles cannot be confused for each other.
    struct Pin {
        bool allowed;
        bytes32 codeHash;
        address spender;
    }

    // -- State ---------------------------------------------------------------

    /// @notice Sets pins, the fee recipient, the referrer registry and the guardian, and may
    ///         pause and unpause. Cannot move funds.
    address public owner;

    /// @notice May pause and nothing else. Zero means no guardian.
    address public guardian;

    /// @notice Where the DeSpell share of each fee goes.
    address public feeRecipient;

    /// @notice While true, `swap` and `deposit` revert. Pins and balances are untouched.
    bool public paused;

    /// @notice `pinKey(address, selector)` to its pin.
    mapping(bytes32 key => Pin pin) public pins;

    /// @notice Referrers allowed to take a share of the fee. An address that is not in here
    ///         gets nothing and the whole fee goes to `feeRecipient` (`FD3`).
    mapping(address referrer => bool registered) public referrers;

    // -- Events --------------------------------------------------------------

    /// @notice One completed route. `fee` is in the input token. `referrer` is the address
    ///         that was actually paid, so it is zero when the caller named an unregistered
    ///         one. `surplus` is observed, never captured, in v1.
    event Routed(
        address indexed user,
        address indexed tokenIn,
        uint256 amountIn,
        address indexed tokenOut,
        uint256 amountOut,
        uint256 fee,
        address referrer,
        uint256 surplus
    );

    /// @notice One completed bridge route. There is no `amountOut` and no `tokenOut`, because
    ///         the output is on another chain by the time this log is written. `amountIn` is
    ///         what arrived here, `fee` came out of it, and the return value of `bridge`
    ///         says how much of the rest actually left the router, which is smaller than
    ///         `amountIn - fee` whenever the bridge refunded part of it.
    event Bridged(
        address indexed user,
        address indexed tokenIn,
        uint256 amountIn,
        uint256 fee,
        address referrer,
        uint256 destinationDomainOrChainId,
        address indexed bridgeTarget
    );

    /// @notice The fee split, emitted at the moment it is paid, before any routing.
    event FeePaid(
        address indexed token,
        uint256 total,
        address indexed recipient,
        uint256 recipientAmount,
        address indexed referrer,
        uint256 referrerAmount
    );

    /// @notice How the realized output compared with the public quote the user was shown.
    ///         v1 keeps none of it. This event is the measurement `FD1` asked for.
    event SurplusObserved(
        address indexed token,
        address indexed recipient,
        uint256 baselineAmount,
        uint256 amountOut,
        uint256 surplus
    );

    event PinSet(
        bytes32 indexed key,
        address indexed target,
        bytes4 indexed selector,
        bool allowed,
        bytes32 codeHash,
        address spender
    );
    event FeeRecipientSet(address indexed feeRecipient);
    event ReferrerSet(address indexed referrer, bool registered);
    event GuardianSet(address indexed guardian);
    event PauseSet(bool paused, address indexed by);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // -- Errors --------------------------------------------------------------

    error NotOwner();
    error NotPauser();
    error ZeroAddress();
    error RouterPaused();
    error Reentrancy();
    error NativeNotAccepted();
    error FeeRateTooHigh(uint32 ratePpb);
    error ReferrerShareTooHigh(uint32 sharePpb);
    error SurplusShareNotZero(uint32 sharePpb);
    error PullAmountZero();
    error NativeValueMismatch(uint256 expected, uint256 actual);
    error SameTokenRoute(address token);
    error EmptyRoute();
    error CallDataTooShort(uint256 index);
    error SelfCallForbidden(uint256 index);
    error ApproveValueForbidden(uint256 index);
    error MalformedApprove(uint256 index);
    error TargetNotPinned(address target, bytes4 selector);
    error CodeHashMismatch(address target, bytes32 expected, bytes32 actual);
    error PinRoleMismatch(address target, bytes4 selector, address spender);
    error SelfPinForbidden();
    error CallFailed(uint256 index, bytes reason);
    error InsufficientOutput(uint256 amountOut, uint256 minAmount);
    error BalanceUnavailable(address token);
    error TransferFailed(address token, address to, uint256 amount);
    error TransferFromFailed(address token, address from, uint256 amount);
    error NativeTransferFailed(address to, uint256 amount);
    error BridgeTargetMismatch(address announced, address lastCall);

    // -- Construction --------------------------------------------------------

    /**
     * @notice Deploy the router.
     * @dev Every argument is part of the initcode and therefore part of the CREATE2 address.
     *      Pass the same three values on every chain or the addresses will not match.
     * @param initialOwner        Owner. Cannot be zero.
     * @param initialFeeRecipient Where the DeSpell share goes. Cannot be zero.
     * @param initialGuardian     May pause only. Zero means the role starts empty.
     */
    constructor(address initialOwner, address initialFeeRecipient, address initialGuardian) {
        if (initialOwner == address(0)) revert ZeroAddress();
        if (initialFeeRecipient == address(0)) revert ZeroAddress();
        owner = initialOwner;
        feeRecipient = initialFeeRecipient;
        guardian = initialGuardian;
        emit OwnershipTransferred(address(0), initialOwner);
        emit FeeRecipientSet(initialFeeRecipient);
        emit GuardianSet(initialGuardian);
    }

    /**
     * @notice Accept native only while a route is running.
     * @dev A WETH unwrap or a DEX refund inside a route lands here. Anything else has no
     *      owner inside this contract and no function that could return it, so it is
     *      refused instead of stranded. This is also what makes "the router holds nothing
     *      between transactions" true by construction rather than by convention.
     */
    receive() external payable {
        if (!_entered()) revert NativeNotAccepted();
    }

    // -- Modifiers -----------------------------------------------------------

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev Transient storage guard. See the EIP-1153 note in the contract documentation.
    modifier nonReentrant() {
        _enter();
        _;
        _leave();
    }

    // -- Entry points --------------------------------------------------------

    /**
     * @notice Swap through one or more reviewed steps and pay the DeSpell fee out of the
     *         input token before any of them run.
     * @param pull  What to take from the caller. Native requires `msg.value == pull.amount`.
     * @param calls The route. Every call is checked against the pin allowlist.
     * @param fee   Requested rate and referrer split. The rate is clamped up to the floor.
     * @param out   Output token, recipient, minimum, and the quote to measure against.
     * @return amountOut How much of `out.token` this route produced, measured as the
     *         router's own balance change across `calls`.
     */
    function swap(Pull calldata pull, Call[] calldata calls, FeeSpec calldata fee, OutSpec calldata out)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        amountOut =
            _route(pull, calls, effectiveSwapRatePpb(fee.ratePpb), fee.referrer, fee.referrerSharePpb, out);
    }

    /**
     * @notice Deposit into a reviewed vault through one or more steps. No fee: a deposit is
     *         not a trade, and its floor is 0.
     * @param pull  What to take from the caller.
     * @param calls The route. Every call is checked against the pin allowlist.
     * @param out   Output token (usually the vault share), recipient, and minimum.
     * @return amountOut How many output tokens this route produced.
     */
    function deposit(Pull calldata pull, Call[] calldata calls, OutSpec calldata out)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        amountOut = _route(pull, calls, 0, address(0), 0, out);
    }

    /**
     * @notice Hand the input to a reviewed bridge inside the same transaction that takes the
     *         DeSpell fee, so a bridge that reverts takes the fee back with it.
     * @dev The order is `swap`'s order, minus the output measurement.
     *
     *      1. Refuse everything structurally wrong before touching a balance, including a
     *         `BridgeSpec` whose target is not the route's last call.
     *      2. Pull, and measure what arrived rather than trusting `pull.amount`.
     *      3. Pay the fee out of the input token before any route step runs.
     *      4. Run the route. The last step is the bridge call itself.
     *      5. Sweep. After this the router holds none of the input token and no native,
     *         whether the bridge took the whole amount or refunded part of it.
     *
     *      Step 5 is what makes a refunding bridge safe to route through: the refund lands
     *      here and leaves again to `msg.sender` in the same transaction, so a bridge that
     *      accepts less than it was offered costs the caller nothing but gas.
     *
     *      The fee rate is `swap`'s rate, clamped up to the same floor and zero on Ethereum
     *      mainnet, because a bridge is a trade in the sense the rate table means (`FD9`).
     * @param pull        What to take from the caller. Native requires `msg.value == amount`.
     * @param calls       The route. Every call is checked against the pin allowlist, and the
     *                    last one must be the bridge named in `destination`.
     * @param fee         Requested rate and referrer split. The rate is clamped up.
     * @param destination Where the money is going, for the log and for the target check.
     * @return amountBridged How much of the input actually left this contract, measured as
     *         the router's own balance change across `calls`. It is `pull.amount` minus the
     *         fee when the bridge took everything, and less when the bridge refunded.
     */
    function bridge(
        Pull calldata pull,
        Call[] calldata calls,
        FeeSpec calldata fee,
        BridgeSpec calldata destination
    ) external payable nonReentrant returns (uint256 amountBridged) {
        if (paused) revert RouterPaused();
        if (fee.referrerSharePpb > MAX_REFERRER_PPB) revert ReferrerShareTooHigh(fee.referrerSharePpb);
        if (pull.amount == 0) revert PullAmountZero();
        if (calls.length == 0) revert EmptyRoute();
        if (destination.bridgeTarget == address(0)) revert ZeroAddress();

        address lastTarget = calls[calls.length - 1].target;
        if (lastTarget != destination.bridgeTarget) {
            revert BridgeTargetMismatch(destination.bridgeTarget, lastTarget);
        }

        uint256 pulled = _pull(pull);
        (uint256 feeAmount, address paidReferrer) = _takeFee(
            pull.token, pulled, effectiveSwapRatePpb(fee.ratePpb), fee.referrer, fee.referrerSharePpb
        );

        uint256 beforeCalls = _selfBalance(pull.token);
        _execute(calls);
        uint256 afterCalls = _selfBalance(pull.token);
        amountBridged = beforeCalls > afterCalls ? beforeCalls - afterCalls : 0;

        // The input token is its own output here, so the sweep is `swap`'s sweep with the
        // input named twice and the caller as the recipient: everything left goes back.
        _sweep(pull.token, pull.token, msg.sender);

        emit Bridged(
            msg.sender,
            pull.token,
            pulled,
            feeAmount,
            paidReferrer,
            destination.destinationDomainOrChainId,
            destination.bridgeTarget
        );
    }

    // -- Views ---------------------------------------------------------------

    /// @notice The allowlist key for a pin. For a call target it is built from the target.
    ///         For an `approve` it is built from the spender.
    function pinKey(address target, bytes4 selector) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(target, selector));
    }

    /// @notice Read one pin as a struct. The public mapping getter returns a flat tuple.
    function pinOf(address target, bytes4 selector) external view returns (Pin memory) {
        return pins[pinKey(target, selector)];
    }

    /**
     * @notice The rate `swap` will actually charge for a requested rate.
     * @dev Reverts above the ceiling, returns 0 on Ethereum mainnet, and otherwise returns
     *      the requested rate clamped up to the floor. The client mirrors this function, so
     *      a quote shown in the app and the fee charged on chain come from one rule.
     */
    function effectiveSwapRatePpb(uint32 ratePpb) public view returns (uint256) {
        if (ratePpb > MAX_FEE_PPB) revert FeeRateTooHigh(ratePpb);
        if (block.chainid == ETHEREUM_MAINNET_CHAIN_ID) return 0;
        return ratePpb < SWAP_FLOOR_PPB ? SWAP_FLOOR_PPB : ratePpb;
    }

    /// @notice What `swap` would take from `amount` at `ratePpb`. Rounds up, like the hook.
    function quoteSwapFee(uint256 amount, uint32 ratePpb) external view returns (uint256) {
        return _feeOf(amount, effectiveSwapRatePpb(ratePpb));
    }

    // -- Owner and guardian --------------------------------------------------

    /**
     * @notice Add or remove one allowlist entry.
     * @dev The `approve` role and the call-target role are kept apart by construction. An
     *      `approve` pin must name the pinned address as its own spender, and a call-target
     *      pin must name no spender at all, so neither can be read as the other.
     * @param target   Call target for a normal pin, or the approved spender for an
     *                 `approve` pin.
     * @param selector The 4 byte selector this pin authorises.
     * @param allowed  False deletes the entry.
     * @param codeHash Expected `target.codehash`, or `bytes32(0)` to skip the check because
     *                 the target is a proxy and its code hash guarantees nothing.
     * @param spender  `target` for an `approve` pin, zero otherwise.
     */
    function setPin(address target, bytes4 selector, bool allowed, bytes32 codeHash, address spender)
        external
        onlyOwner
    {
        if (target == address(0)) revert ZeroAddress();
        if (target == address(this)) revert SelfPinForbidden();
        if (selector == SELECTOR_APPROVE) {
            if (spender != target) revert PinRoleMismatch(target, selector, spender);
        } else if (spender != address(0)) {
            revert PinRoleMismatch(target, selector, spender);
        }

        bytes32 key = pinKey(target, selector);
        if (allowed) {
            pins[key] = Pin({allowed: true, codeHash: codeHash, spender: spender});
        } else {
            delete pins[key];
        }
        emit PinSet(key, target, selector, allowed, codeHash, spender);
    }

    /// @notice Move where the DeSpell share of the fee goes. Does not touch any balance.
    function setFeeRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        feeRecipient = recipient;
        emit FeeRecipientSet(recipient);
    }

    /// @notice Register or unregister a referrer. Unregistered referrers are paid nothing.
    function setReferrer(address referrer, bool registered) external onlyOwner {
        if (referrer == address(0)) revert ZeroAddress();
        referrers[referrer] = registered;
        emit ReferrerSet(referrer, registered);
    }

    /// @notice Replace the guardian. Zero clears the role.
    function setGuardian(address newGuardian) external onlyOwner {
        guardian = newGuardian;
        emit GuardianSet(newGuardian);
    }

    /// @notice Stop routing. Owner or guardian. The guardian can do this and nothing else.
    function pause() external {
        if (msg.sender != owner && msg.sender != guardian) revert NotPauser();
        paused = true;
        emit PauseSet(true, msg.sender);
    }

    /// @notice Resume routing. Owner only, so a compromised guardian cannot unpause.
    function unpause() external onlyOwner {
        paused = false;
        emit PauseSet(false, msg.sender);
    }

    /// @notice Hand the owner role over. Still cannot move funds, in either pair of hands.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // -- Routing -------------------------------------------------------------

    /**
     * @dev The order here is the security argument, so it is worth reading as a list.
     *      1. Refuse everything that is structurally wrong before touching a balance.
     *      2. Pull, and measure what actually arrived rather than trusting `pull.amount`,
     *         so a fee on transfer token charges its own tax and ours is taken on the rest.
     *      3. Pay the fee immediately, out of the input token, before any route step runs.
     *         A route that reverts later reverts the fee with it.
     *      4. Snapshot the output balance, run the route, and measure the difference.
     *      5. Enforce the minimum the user was shown.
     *      6. Sweep everything out.
     */
    function _route(
        Pull calldata pull,
        Call[] calldata calls,
        uint256 ratePpb,
        address referrer,
        uint32 referrerSharePpb,
        OutSpec calldata out
    ) private returns (uint256 amountOut) {
        if (paused) revert RouterPaused();
        if (out.recipient == address(0)) revert ZeroAddress();
        if (out.surplusSharePpb != 0) revert SurplusShareNotZero(out.surplusSharePpb);
        if (referrerSharePpb > MAX_REFERRER_PPB) revert ReferrerShareTooHigh(referrerSharePpb);
        if (pull.amount == 0) revert PullAmountZero();
        if (out.token == pull.token) revert SameTokenRoute(out.token);
        if (calls.length == 0) revert EmptyRoute();

        uint256 pulled = _pull(pull);
        (uint256 feeAmount, address paidReferrer) =
            _takeFee(pull.token, pulled, ratePpb, referrer, referrerSharePpb);

        uint256 outBefore = _selfBalance(out.token);
        _execute(calls);
        amountOut = _selfBalance(out.token) - outBefore;
        if (amountOut < out.minAmount) revert InsufficientOutput(amountOut, out.minAmount);

        _sweep(pull.token, out.token, out.recipient);

        uint256 surplus = amountOut > out.baselineAmount ? amountOut - out.baselineAmount : 0;
        emit SurplusObserved(out.token, out.recipient, out.baselineAmount, amountOut, surplus);
        emit Routed(msg.sender, pull.token, pulled, out.token, amountOut, feeAmount, paidReferrer, surplus);
    }

    /// @dev Takes the input from the caller and returns what actually arrived.
    function _pull(Pull calldata pull) private returns (uint256 received) {
        if (pull.token == NATIVE) {
            if (msg.value != pull.amount) revert NativeValueMismatch(pull.amount, msg.value);
            return pull.amount;
        }
        if (msg.value != 0) revert NativeValueMismatch(0, msg.value);

        uint256 startingBalance = _erc20BalanceOf(pull.token, address(this));
        _safeTransferFrom(pull.token, msg.sender, address(this), pull.amount);
        received = _erc20BalanceOf(pull.token, address(this)) - startingBalance;
        if (received == 0) revert PullAmountZero();
    }

    /// @dev Pays the fee out of the input token and returns the amount and the referrer that
    ///      was actually paid. Both parts round so that they can never exceed the fee.
    function _takeFee(
        address token,
        uint256 amount,
        uint256 ratePpb,
        address referrer,
        uint32 referrerSharePpb
    ) private returns (uint256 feeAmount, address paidReferrer) {
        feeAmount = _feeOf(amount, ratePpb);
        if (feeAmount == 0) return (0, address(0));

        uint256 referrerAmount;
        if (referrer != address(0) && referrers[referrer]) {
            paidReferrer = referrer;
            referrerAmount = (feeAmount * referrerSharePpb) / PPB_DENOMINATOR;
        }
        uint256 recipientAmount = feeAmount - referrerAmount;

        address recipient = feeRecipient;
        if (recipientAmount != 0) _send(token, recipient, recipientAmount);
        if (referrerAmount != 0) _send(token, paidReferrer, referrerAmount);
        emit FeePaid(token, feeAmount, recipient, recipientAmount, paidReferrer, referrerAmount);
    }

    /// @dev Runs the route. Every step is checked before it is made, never after.
    function _execute(Call[] calldata calls) private {
        uint256 length = calls.length;
        for (uint256 index = 0; index < length; ++index) {
            Call calldata item = calls[index];
            if (item.target == address(this)) revert SelfCallForbidden(index);
            if (item.data.length < 4) revert CallDataTooShort(index);

            bytes4 selector = bytes4(item.data[0:4]);
            if (selector == SELECTOR_APPROVE) {
                if (item.value != 0) revert ApproveValueForbidden(index);
                _checkApprove(index, item.data);
            } else {
                _checkPin(item.target, selector);
            }

            (bool ok, bytes memory returnData) = item.target.call{value: item.value}(item.data);
            if (!ok) revert CallFailed(index, returnData);
        }
    }

    /**
     * @dev An `approve` is pinned by its spender, not by its target.
     *
     *      The target of an approve is the token, which is whatever the user happens to
     *      hold, so pinning it would mean reviewing every token in existence before anyone
     *      could trade it. The spender is the address that walks away with power over the
     *      allowance, and that is the address worth reviewing. The router only ever approves
     *      the exact amount a step needs, and the sweep at the end means a leftover
     *      allowance has nothing left to reach. `value` is forced to 0 on this path so an
     *      unreviewed target cannot be handed native along the way.
     *
     *      The whole 32 byte word is inspected, so an encoding with rubbish in the upper 12
     *      bytes fails closed. That is the same rule hook v3 applies to the same selector.
     */
    function _checkApprove(uint256 index, bytes calldata data) private view {
        if (data.length != APPROVE_CALLDATA_LENGTH) revert MalformedApprove(index);
        uint256 word = uint256(bytes32(data[4:36]));
        if (word > type(uint160).max) revert MalformedApprove(index);
        _checkPin(address(uint160(word)), SELECTOR_APPROVE);
    }

    /// @dev Allowlist check: the pair exists, the role matches, and the code is the code that
    ///      was reviewed unless the pin says the target is a proxy.
    function _checkPin(address target, bytes4 selector) private view {
        Pin storage pin = pins[pinKey(target, selector)];
        if (!pin.allowed) revert TargetNotPinned(target, selector);

        if (selector == SELECTOR_APPROVE) {
            if (pin.spender != target) revert PinRoleMismatch(target, selector, pin.spender);
        } else if (pin.spender != address(0)) {
            revert PinRoleMismatch(target, selector, pin.spender);
        }

        bytes32 expected = pin.codeHash;
        if (expected != bytes32(0)) {
            bytes32 actual = target.codehash;
            if (actual != expected) revert CodeHashMismatch(target, expected, actual);
        }
    }

    /**
     * @dev Empties the router. Output first so that it wins if a route ever produced the
     *      output token out of nothing, then the rest of the input back to the caller, then
     *      any native at all. After this the router's balance of the input token, the output
     *      token and native is zero, which is the invariant the fuzz tests assert.
     *
     *      Tokens that are neither the input nor the output are the route's own business. A
     *      correct route leaves none behind. One that did would leave it here, and no owner
     *      power can move it, which is the price of the owner having no power to move funds.
     */
    function _sweep(address tokenIn, address tokenOut, address recipient) private {
        uint256 outBalance = _selfBalance(tokenOut);
        if (outBalance != 0) _send(tokenOut, recipient, outBalance);

        uint256 inBalance = _selfBalance(tokenIn);
        if (inBalance != 0) _send(tokenIn, msg.sender, inBalance);

        uint256 nativeLeft = address(this).balance;
        if (nativeLeft != 0) _sendNative(msg.sender, nativeLeft);
    }

    // -- Arithmetic and balances ---------------------------------------------

    /// @dev Rounds up, so a dust sized trade still pays something rather than nothing.
    ///      `ratePpb` is at most `MAX_FEE_PPB`, far below the denominator, so the result is
    ///      always at most `amount`.
    function _feeOf(uint256 amount, uint256 ratePpb) private pure returns (uint256) {
        if (ratePpb == 0) return 0;
        return (amount * ratePpb + PPB_DENOMINATOR - 1) / PPB_DENOMINATOR;
    }

    function _selfBalance(address token) private view returns (uint256) {
        if (token == NATIVE) return address(this).balance;
        return _erc20BalanceOf(token, address(this));
    }

    function _erc20BalanceOf(address token, address holder) private view returns (uint256) {
        (bool ok, bytes memory data) =
            token.staticcall(abi.encodeWithSelector(SELECTOR_BALANCE_OF, holder));
        if (!ok || data.length < 32) revert BalanceUnavailable(token);
        return abi.decode(data, (uint256));
    }

    function _send(address token, address to, uint256 amount) private {
        if (token == NATIVE) _sendNative(to, amount);
        else _safeTransfer(token, to, amount);
    }

    function _sendNative(address to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed(to, amount);
    }

    /// @dev Accepts the tokens that return nothing as well as the ones that return a bool,
    ///      and rejects a short or false return.
    function _safeTransfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(SELECTOR_TRANSFER, to, amount));
        if (!_transferSucceeded(ok, data)) revert TransferFailed(token, to, amount);
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory data) =
            token.call(abi.encodeWithSelector(SELECTOR_TRANSFER_FROM, from, to, amount));
        if (!_transferSucceeded(ok, data)) revert TransferFromFailed(token, from, amount);
    }

    function _transferSucceeded(bool ok, bytes memory data) private pure returns (bool) {
        if (!ok) return false;
        if (data.length == 0) return true;
        if (data.length < 32) return false;
        return abi.decode(data, (bool));
    }

    // -- Reentrancy guard ----------------------------------------------------

    function _enter() private {
        bytes32 slot = REENTRANCY_SLOT;
        uint256 flag;
        assembly ("memory-safe") {
            flag := tload(slot)
        }
        if (flag != 0) revert Reentrancy();
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
    }

    function _leave() private {
        bytes32 slot = REENTRANCY_SLOT;
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    function _entered() private view returns (bool flag) {
        bytes32 slot = REENTRANCY_SLOT;
        assembly ("memory-safe") {
            flag := tload(slot)
        }
    }
}
