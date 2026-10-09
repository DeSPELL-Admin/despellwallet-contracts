// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @title DeSpellRouterV13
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
 *      ## What changed in v1.1
 *
 *      v1.1 is the first version anyone outside DeSpell is meant to touch. It closes the
 *      seven findings the 2026-09-11 audit raised against v1 (`B1` in that report), and
 *      because the CREATE2 salt carries `VERSION`, it is a new address deployed beside the
 *      old one rather than an upgrade of it. Nothing migrates: the router holds no balance
 *      and no user allowance points at it. The one operational step per chain is calling
 *      the fee hook's `setRouterTrusted(newRouter, true)` again, because that list lives in
 *      the hook's storage and storage is per chain.
 *
 *      1. `deposit` is no longer a fee-free door onto the whole allowlist. A pin now
 *         carries `allowedForDeposit`, and `deposit` accepts only pins that set it.
 *      2. `bridge` binds the destination. `BridgeSpec` carries a `recipient`, and a pin
 *         says which calldata word of its selector holds the recipient and which holds the
 *         destination number, so the announcement is checked against the bytes that are
 *         actually sent.
 *      3. `setPin` refuses `transfer` and `transferFrom`. Users hold an allowance pointing
 *         at this router, so pinning either selector would turn one owner mistake into a
 *         drain of every standing allowance.
 *      4. `approve` is bounded: `type(uint256).max` is refused, the token has to have code,
 *         and every allowance a route granted is set back to 0 before the route ends.
 *      5. `out.recipient` cannot be this contract. Output sent here is not "sent", it is
 *         stranded, and the next route sweeps it to whoever ran that one.
 *      6. `Routed.referrer` names an address only when it was actually paid, and `Bridged`
 *         carries the amount that actually left.
 *      7. Ownership moves in two steps (`transferOwnership` then `acceptOwnership`), so a
 *         mistyped address cannot take the role away from everyone.
 *
 *      The 2026-09-13 re-review of that work found three more, and they are in here as well.
 *      `VERSION` stays `v1.1` because nothing was deployed between the two dates: there is no
 *      v1.1 address on any chain for this code to be confused with, so a new version string
 *      would name a deployment that never existed.
 *
 *      8. A pin authorises an address only while that address has code. `codeHash ==
 *         bytes32(0)` turns off the check that the code is the code that was reviewed, which
 *         is all a proxy's own hash could ever have said; it was never meant to turn off the
 *         check that there is code at all. Without it a pin on an address with no code let
 *         `bridge` "succeed" while moving nothing, and the caller lost exactly the fee
 *         (`PinTargetHasNoCode`).
 *      9. A pin that declares an argument word is a bridge pin, and only `bridge` may run
 *         it. `swap` and `deposit` have no `BridgeSpec`, so running a bridge pin through them
 *         dropped the recipient and the destination binding entirely (`PinIsBridgeOnly`).
 *     10. A bridge pin may only be the last call of the route. `bridge` reads the recipient
 *         and the destination out of the last call, so an earlier call to a bridge pin left
 *         with the money unchecked while the `Bridged` log still described the whole amount
 *         as having gone to the announced recipient (`BridgePinNotLast`).
 *
 *      ## What changed in v1.2
 *
 *      v1.2 is what a second and a third bridge need. CCTP is the only bridge this router
 *      has ever run, and CCTP is the easy case: it charges no native fee and every word of
 *      `depositForBurn` is static. Stargate takes its LayerZero messaging fee as `msg.value`
 *      and deBridge takes a fixed native fee the same way, and both put a dynamic tuple
 *      first in their calldata. Neither could be routed through v1.1 at all. `VERSION` moves
 *      to `v1.2`, so the salt and therefore the address move with it, and each chain calls
 *      the fee hook's `setRouterTrusted(newRouter, true)` once more.
 *
 *     11. `bridge` accepts a native fee budget. `BridgeSpec` carries `nativeFeeBudget`, and
 *         `msg.value` must equal the native input (zero for an ERC-20 pull) plus exactly
 *         that number. `swap` and `deposit` are unchanged: they pass a budget of zero, which
 *         is the two-line rule `_pull` has always enforced.
 *     12. Native leaves through the last call or not at all. On the bridge path only the
 *         last call may carry `value`, and only up to the budget plus, for a native pull,
 *         the input that survived the fee. Whatever the bridge does not spend is swept back
 *         to the caller by the sweep that was already there.
 *     13. A bridge pin may assert its own canonical encoding. Solidity's calldata decoder
 *         accepts a non-canonical offset, so for an entry point whose first argument is a
 *         dynamic tuple the words this contract reads and the words the bridge decodes can
 *         be different words. A pin now carries `layoutHash`, the route hands over the
 *         `LayoutWord[]` it hashes to, and every named word is compared with the bytes that
 *         are about to be sent. A selector with a fully static head keeps `bytes32(0)` and
 *         is refused if a route hands it a list anyway, so CCTP's calldata and its `setPin`
 *         call are byte for byte what they were.
 *     14. `Bridged` says what the fee budget was and what the route actually spent of it.
 *
 *      The founder read the v1.2 code on 2026-09-15, before it was deployed anywhere, and asked
 *      for four more things. They are in the same version string and the same salt, because
 *      there is still no v1.2 address on any chain for the old initcode to be confused with.
 *
 *     15. **Adding a pin is no longer a single transaction.** The owner curates the allowlist,
 *         and until now a new target could be pinned and used in the same block. A bootstrap
 *         window (`bootstrapOpen`, closed once and forever by `finishBootstrap`) keeps the
 *         first fill immediate, because a delay in front of an empty list only delays the first
 *         route. After that window any change that adds a pin or loosens one goes through
 *         `proposePin` and waits `PIN_ACTIVATION_DELAY` (24 hours) in the open, and anyone may
 *         call `activatePin` once the clock runs out. Taking permission away, including the
 *         guardian's `pause`, is immediate in every phase.
 *     16. **One route cannot take more than the owner opened, per input token.** `inputCaps`
 *         holds a per token ceiling in that token's own units and `capsEnforced` is true at
 *         deployment, so a token nobody has opened routes nothing. There is no oracle in here:
 *         the founder's "10 USD per transaction" is turned into token units by the bootstrap
 *         scripts, which print what they computed. Raising a cap or turning enforcement off
 *         waits the same 24 hours as a pin add; lowering a cap is immediate.
 *     17. **A pin's reviewed constants are checked on chain on every door, not only on the
 *         bridge.** `Call` carries the canonical-encoding assertion its pin committed to, and
 *         `_checkPin` evaluates it. The pin this exists for is Permit2's
 *         `approve(token, spender, amount, expiration)`, whose review binds `spender` to one
 *         chain's Universal Router: that binding was real in `lib/security/pin-argument-shape.ts`
 *         and absent here, so the allowlist said "Permit2's approve may be called" while
 *         nothing on chain said to whom. A bridge pin still carries its list in `BridgeSpec`,
 *         because that list is the only one that can name the far-side recipient and the
 *         recipient lives nowhere else.
 *
 *      ## What changed in v1.3
 *
 *      v1.3 is what per account fee levels need (`FEE-04`, founder decision `G45` item 9 of
 *      2026-10-10). v1.2 fixed its four rates as constants and clamped every request up to
 *      them, so it could charge neither the beta's 0%, nor a level cheaper than the table, nor
 *      the launch ceiling of 0.01%. Everything else is v1.2 byte for byte in intent: pins, the
 *      bootstrap window, input caps, fee caps, the token class table, the referrer split,
 *      `deposit` at 0, the guardian and the pause flag. `VERSION` moves to `v1.3`, so the salt
 *      and therefore the address move with it, and each chain calls the fee hook's
 *      `setRouterTrusted(newRouter, true)` once more.
 *
 *     18. **The four base rates are owner settings, and 0 is a legal rate.** `stableFeePpb`,
 *         `majorFeePpb`, `otherFeePpb` and `bridgeFeePpb` replace the v1.2 constants. They
 *         start at 0, `setFeeRates` writes all four at once, each at most `MAX_FEE_PPB`, and
 *         `MIN_FEE_PPB` is gone. A stage of the product (beta, launch ceiling, full table) is
 *         one `setFeeRates` call, so the rate on chain can equal the rate the card shows.
 *     19. **A level is a Merkle proof the caller brings, and it can only lower the floor.**
 *         The owner publishes `levelRoot` with an expiry (`setLevelRoot`). A route may carry a
 *         `LevelProof` naming four rates for `msg.sender`. When the proof checks out and the
 *         root has not expired, the floor for that route is `min(base, proven)` per class;
 *         otherwise it is the base rate. Because it is a minimum, a proof can never raise what
 *         anybody pays, and an expired or forgotten root falls back to the base table rather
 *         than to a stale discount. The leaf binds the account, the four rates, the chain id
 *         and this contract's address, so a proof cannot be replayed on another chain or on
 *         another router version. There is no server signing key anywhere in this design.
 *
 *      ## The security claim, stated so it can be checked
 *
 *      1. **The router holds nothing between transactions.** Every entry point ends by
 *         sending the whole output balance to the recipient, the whole remaining input
 *         balance to the caller, and any remaining native to the caller. `receive()`
 *         rejects native that arrives outside a route, so native cannot accumulate here
 *         at all except through a forced send (SELFDESTRUCT or a block reward), which the
 *         final sweep hands to the next caller.
 *      2. **No allowance survives a route, in either direction.** The router pulls an exact
 *         amount with `transferFrom`, so there is no "approve the router once and forget"
 *         pattern pointing at it. In the other direction, every `approve` the route makes
 *         is recorded in transient storage and set back to 0 before the entry point
 *         returns, so an allowance this contract granted cannot outlive the transaction
 *         that needed it. That closes the case the sweep never covered: a token that is
 *         neither the input nor the output of this route.
 *      3. **No arbitrary call target.** Every call in the route is checked against an
 *         owner-curated pin: target, selector, (unless the target is a proxy) the
 *         keccak256 of its runtime code, and every calldata word the review bound to a value. `approve` is checked against the spender instead
 *         of the token, because the token is the user's own asset while the spender is the
 *         address that receives power over it, and the token still has to be a contract.
 *      4. **No DELEGATECALL anywhere.** The `Call` struct has no call-type field, so the
 *         router cannot be asked to borrow code. `scripts/build-router.mjs` sweeps the
 *         compiled runtime for opcodes 0xf4 and 0xf2 and refuses to write the artifact if
 *         it finds either, and `tests/router-contract.test.ts` asserts the same thing on
 *         the committed artifact.
 *      5. **The owner cannot move funds.** The owner sets pins, the fee recipient, the
 *         referrer registry, the guardian, and the pause flag. There is no function on
 *         this contract, owner-gated or not, that moves a balance the contract is not
 *         already in the middle of routing. `setPin` refuses the two selectors that would
 *         have turned that claim into a technicality, `transfer` and `transferFrom`.
 *         **And once the bootstrap window is closed the owner cannot widen the allowlist in
 *         one transaction at all:** adding a pin or loosening one is a proposal that waits 24
 *         hours where anyone can read it, which is the difference between "the owner cannot
 *         take your money" and "the owner cannot take your money without telling you a day
 *         early".
 *      6. **Which pins the fee-free door accepts is an explicit owner decision.** `deposit`
 *         charges nothing, so it may only run pins whose `allowedForDeposit` bit is set.
 *         A DEX pinned for `swap` is not reachable through `deposit` unless the owner said
 *         so in that pin, one selector at a time.
 *      7. **Money leaves this chain only through the last call of `bridge`.** A pin that
 *         declares which calldata word holds the far-side recipient or the destination number
 *         is a bridge pin, and a bridge pin is refused by `swap` and `deposit` outright and by
 *         `bridge` anywhere but the last call. So every route step that can send funds to
 *         another chain is a step whose recipient and destination were compared with what
 *         `BridgeSpec` announced, which is what makes the `Bridged` log a verified statement
 *         about the whole route rather than about one call of it. Since v1.2 the same is
 *         true of native: on the bridge path only that last call may carry `value`, so a
 *         messaging fee cannot be spent anywhere but on the bridge that was announced.
 *      8. **A pin never points at an address without code.** The code hash check is optional
 *         for a proxy; the existence of code is not optional for anything.
 *      9. **A word number means what the reviewer meant only in a canonical encoding.** A
 *         bridge pin whose entry point has a dynamic head carries `layoutHash`, and `bridge`
 *         compares every word that assertion names with the bytes the route is sending. The
 *         assertion names **every** head offset, at every nesting level, so an offset pointed
 *         at a forged tail is refused before any balance moves. Naming only the outermost one
 *         would leave the rest free, and a decoder follows the offsets rather than the word
 *         numbers this contract read.
 *
 *      Together those bound the worst case of any single bug to the funds inside that one
 *      transaction, which are the funds the caller chose to put in.
 *
 *      ## Fee arithmetic
 *
 *      Rates are parts per billion, the same unit as the fee hook, because the founder's
 *      rate table needs numbers that basis points cannot express (`G10`). 1 ppb =
 *      0.0000001%, so 0.01% = 100,000 ppb and the 1% ceiling = 10,000,000 ppb.
 *
 *      **The rate depends on what the trade touches** (`G10` as the founder amended it on
 *      2026-09-15). One rate for every trade was a rate that was too high for a stablecoin
 *      pair, whose whole spread is a few basis points, and too low for the long tail, where we
 *      do the most work. The owner puts tokens in classes and the classes carry the rates.
 *      Since v1.3 the rates themselves are owner settings (`setFeeRates`), 0 at deployment;
 *      the table below is the full `G10` table, which is level `L0` of `G45`:
 *
 *      | class    | full table rate | what is in it |
 *      |----------|-----------------|---------------|
 *      | `Stable` | 100,000 ppb, 0.01% | USDC, USDT, DAI, USDS |
 *      | `Major`  | 500,000 ppb, 0.05% | native, WETH, wstETH, cbBTC, WBTC |
 *      | `Other`  | 1,500,000 ppb, 0.15% | everything the owner has not classified |
 *
 *      **A pair takes the worse of its two classes.** stable with stable is stable, major with
 *      stable is major, and anything paired with an unclassified token is `Other`. Taking the
 *      better one would let anyone buy the stable rate for any token by pairing it with USDC,
 *      which is the same as having no table. `bridge` asks no such question: a bridge leg moves
 *      one asset between chains, so its rate is the flat `bridgeFeePpb` (0.01% in the full
 *      table).
 *
 *      `swap` clamps the caller's rate up to the route's floor and rejects anything above
 *      `MAX_FEE_PPB`, so a caller can ask to pay more and never less. The floor is the pair's
 *      base rate, or the lower rate a valid `LevelProof` names for the caller. On Ethereum mainnet
 *      (chain id 1) the rate is 0: gas there costs more than the fee is worth, and the founder
 *      decided the nominal rate is not collected (`G10` item c).
 *
 *      **The fee is capped per input token.** `feeCapByToken` holds a ceiling in that token's
 *      own units, 0 means no cap, and the founder's number is 500 USD per transaction. Without
 *      it a 0.15% rate on a large enough trade is a number nobody intended to charge. The USD
 *      to token conversion is not in here, for the same reason `inputCaps` has no oracle: the
 *      bootstrap scripts read a reference price, apply a margin, and print what they computed.
 *
 *      `deposit` has no fee at all. Its floor is 0. A vault deposit is not a trade and the
 *      fee table gives it no rate. That is exactly why it needs its own pin bit: a rate of
 *      zero on a door that reaches every pinned DEX is a free swap, not a deposit. Plain
 *      transfers never reach this contract, so they are 0 by construction rather than by rule.
 *
 *      The fee rounds up, matching the hook and its client mirror, and the cap applies after
 *      the rounding. The referrer split rounds down out of the capped fee, so the two parts can
 *      never exceed what the user actually paid.
 *
 *      **The ERC-7579 fee hook has to move first.** The hook enforces one floor rate for a
 *      Kernel batch and it is still 2,500,000 ppb. A client that sends a 100,000 ppb fee leg
 *      while the hook demands 0.25% has every batch reverted. The order is: lower the hook with
 *      `setFeePolicy(recipient, 5000)`, then ship the client. See `contracts/README-fee-hook.md`
 *      and `docs/reference/ENGINEERING.md` section 6.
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
 *      The reentrancy guard and the approval log both use transient storage (TSTORE/TLOAD).
 *      Every chain in this repository's chain table is post-Cancun, and the fee hook is
 *      already compiled with `evmVersion = cancun` for the same reason. A chain without
 *      EIP-1153 would revert on the first entry rather than silently run unguarded, which
 *      is the correct failure. `scripts/deploy-router.mjs` proves the opcode runs on the
 *      target chain with an `eth_call` before it deploys anything.
 *
 *      ## The bridge path
 *
 *      `bridge` runs the same order as `swap` and charges the same fee, but it has no
 *      `OutSpec`, because the output lands on another chain and cannot be measured here.
 *      What takes its place is `BridgeSpec`: a destination number, the address that takes
 *      the money there, and the address that receives it on the far side. All three are
 *      checked against the route rather than copied into a log. The target is checked
 *      against the last call, and the recipient and the destination number are read back
 *      out of that call's own calldata at the word offsets its pin declares.
 *
 *      The router still knows nothing about any particular bridge. A CCTP transfer is an
 *      `approve` followed by a `depositForBurn`, both of them ordinary pinned calls, and
 *      the adapter that builds them lives in TypeScript (`lib/router/cctp.ts`). What the
 *      contract learned in v1.1 is not how a bridge works but where in a pinned selector's
 *      arguments those two values sit, and that is one number per pin, supplied by the
 *      same review that decided to pin the selector at all. Adding a second bridge adds
 *      pins and a call builder, never a line in here.
 *
 *      ## Not in v1.1
 *
 *      There are no EIP-712 orders, no order book, no partial fills, no RFQ, no proxy, no
 *      custody, no server-signed fee quote (v1.3 levels are a Merkle root the owner publishes), no surplus capture (`FD1` keeps v1 at zero and asks only for
 *      the measurement), no Permit2 (v2), and no bridge filler of our own. The router does
 *      not wait for, prove, or settle the destination side of a bridge: it hands the input
 *      to a reviewed bridge contract and the bridge's own attestation flow takes it from
 *      there.
 */
contract DeSpellRouterV13 {
    // -- Units and limits ----------------------------------------------------

    /// @notice Denominator for every rate on this contract. Rates are parts per billion.
    uint256 internal constant PPB_DENOMINATOR = 1_000_000_000;

    /// @notice Hard ceiling on the fee rate a caller may ask for: 10,000,000 ppb = 1%.
    ///         Same number as `DeSpellFeeHook.MAX_FEE_RATE_PPB`.
    uint32 public constant MAX_FEE_PPB = 10_000_000;

    /// @notice Position of each rate in `LevelProof.rates` and in the leaf. The same order as
    ///         `setFeeRates`: stable, major, other, bridge.
    uint256 internal constant RATE_SLOT_STABLE = 0;
    uint256 internal constant RATE_SLOT_MAJOR = 1;
    uint256 internal constant RATE_SLOT_OTHER = 2;
    uint256 internal constant RATE_SLOT_BRIDGE = 3;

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

    /// @notice `transfer(address,uint256)`. Never pinnable. See `setPin`.
    bytes4 internal constant SELECTOR_TRANSFER = 0xa9059cbb;

    /// @notice `transferFrom(address,address,uint256)`. Never pinnable. See `setPin`.
    bytes4 internal constant SELECTOR_TRANSFER_FROM = 0x23b872dd;

    /// @notice A well formed `approve(address,uint256)` is 4 + 32 + 32 bytes. Anything else
    ///         is rejected rather than parsed, the same rule the hook applies.
    uint256 internal constant APPROVE_CALLDATA_LENGTH = 68;

    /// @notice "This selector has no such argument" in a pin's argument descriptor.
    uint8 public constant NO_ARGUMENT_WORD = 0xff;

    /// @notice Highest argument word index a pin may point at. A reviewed bridge entry point
    ///         puts its recipient and destination in the fixed head of its calldata, so a
    ///         descriptor that points past word 31 is a mistake rather than a use case.
    uint8 public constant MAX_ARGUMENT_WORD = 31;

    /// @notice The most calldata words one bridge pin's canonical-encoding assertion may
    ///         name. An assertion states **every** head offset of a reviewed entry point, at
    ///         every nesting level, plus the tail lengths and reviewed constants behind them.
    /// @dev 32 is a budget, not a natural ceiling. `MAX_ARGUMENT_WORD` = 31 binds
    ///      `recipientWord` and `domainWord` only: a `LayoutWord.word` is a full `uint8`, this
    ///      contract does not require the list to be ascending or free of duplicates (the hash
    ///      fixes one array, so it does not have to), and `_argumentWord` can read word 255. The
    ///      discipline that keeps one assertion to one encoding lives in
    ///      `lib/router/pins.ts` (`normalizeRouterLayout`). So an assertion that has to name more
    ///      than 32 words cannot be expressed here at all; deBridge's complete list is 24, which
    ///      is the largest one this repository has. It was 16 until 2026-09-15, and 16 was too
    ///      small for a sound assertion: a cap that cannot hold the complete assertion is a cap
    ///      that keeps the incomplete one.
    ///
    ///      Cost at the new ceiling. The list is calldata the caller supplies, so 32 entries
    ///      cost about 3.4k gas to bring in, the `keccak256(abi.encode(layout))` over 66
    ///      words costs about 0.4k, and the per-word `_argumentWord` compare is about 40 gas
    ///      each. deBridge's real 21 word list measures around 12k gas on top of a bridge
    ///      that already costs several hundred thousand. `forge test --gas-report` on
    ///      `RouterCanonicalEncoding.t.sol` is where that number is re-measured.
    uint256 public constant MAX_LAYOUT_WORDS = 32;

    /// @notice Layout entry word number that asserts the whole calldata length rather than one
    ///         word: `last.data.length` must equal the entry's value.
    /// @dev Trailing bytes behind a canonical encoding decode to the same arguments, so nothing
    ///      above this line would ever have noticed them, and "byte for byte the reviewed call"
    ///      was therefore not true of any bridge. A length entry makes it true, and 0xff is the
    ///      right number to spend on it: word 255 starts at byte 8,164 of a call whose whole head
    ///      is at most 32 words, so no assertion could ever have meant it as a word index.
    uint8 public constant LAYOUT_LENGTH_WORD = 0xff;

    /// @notice Flag on a layout entry's word number: the word `(word & 0x7f)` must hold the
    ///         `BridgeSpec.recipient` this route announced, left aligned the way a 20 byte
    ///         `bytes` tail is encoded.
    /// @dev A bridge that carries its far-side addresses as `bytes` rather than `address` puts
    ///      them left aligned, and it can carry more than one of them (deBridge's order names the
    ///      receiver and the order authority separately, and both have to be the user). A single
    ///      `recipientWord` can say neither thing, so the assertion list says both: the pin fixes
    ///      **which** words carry the recipient, and the route supplies the address, which is why
    ///      the entry's own value must be zero.
    uint8 public constant LAYOUT_RECIPIENT_FLAG = 0x80;

    /// @notice How long a pin change that adds or loosens waits before anyone may activate it.
    /// @dev A constant rather than an owner setting, because a delay the owner can shorten is a
    ///      delay that is exactly as long as the owner wants it to be on the day it matters.
    ///      24 hours is the number the founder set on 2026-09-15: long enough that an operator
    ///      watching `PinProposed` has a working day to look at a new target before it can run,
    ///      short enough that adding a reviewed DEX is still the same week's work.
    ///
    ///      Only additions and loosenings wait. Turning a pin off, closing the fee-free door,
    ///      and the guardian's `pause` are all immediate, because a delay on a withdrawal of
    ///      permission is a delay on the only move that makes a bad pin stop running.
    uint256 public constant PIN_ACTIVATION_DELAY = 24 hours;

    /// @notice Version string that goes into the CREATE2 salt. Part of the deployed code so
    ///         an address can be asked what it is. `scripts/build-router.mjs` reads this
    ///         literal out of the source, so the salt cannot drift from the deployed code.
    string public constant VERSION = "v1.3";

    /// @notice Transient slot holding the reentrancy flag.
    bytes32 internal constant REENTRANCY_SLOT = keccak256("despell.router.v1.reentrancy");

    /// @notice Transient slot holding the number of allowances this route granted. The pairs
    ///         themselves live in the slots above it, two words each.
    bytes32 internal constant APPROVAL_LOG_SLOT = keccak256("despell.router.v1.approvalLog");

    // -- Call shapes ---------------------------------------------------------

    /**
     * @notice What a token is, for the purpose of the fee it attracts.
     * @dev The order is the point: a smaller value is a worse class and a worse class is a
     *      higher rate, so a pair's class is `min(classOf(in), classOf(out))` and `Other` is
     *      both the default and the floor. A token the owner has never classified is `Other`,
     *      which is the safe direction: charging too much for a token nobody reviewed is a
     *      complaint, charging too little is a subsidy anyone can take by pairing an unknown
     *      token with USDC.
     */
    enum TokenClass {
        Other,
        Major,
        Stable
    }

    /// @notice Which entry point this route came in through.
    /// @dev The three doors do not accept the same pins, so every check that depends on the
    ///      door needs to know which one it was rather than only whether it was the fee-free
    ///      one. `Deposit` additionally requires a pin's `allowedForDeposit` bit, and
    ///      `Bridge` is the only door a bridge pin may be run through. See `_checkPin`.
    enum Entry {
        Swap,
        Deposit,
        Bridge
    }

    /// @notice What the router takes from the caller. `token == address(0)` means native,
    ///         and then `msg.value` must equal `amount` exactly.
    struct Pull {
        address token;
        uint256 amount;
    }

    /// @notice One step of the route. There is deliberately no call-type field: the router
    ///         can only CALL, never DELEGATECALL or CALLCODE.
    /// @dev `layout` is the canonical-encoding assertion this call's pin committed to, for
    ///      every pin except a bridge pin. A bridge pin's assertion travels in `BridgeSpec`
    ///      instead, because it is checked against the announcement before any balance moves
    ///      and it is the only one that can name the far-side recipient; this field must be
    ///      empty for such a call. A pin whose `layoutHash` is zero takes an empty list here
    ///      and refuses a non-empty one, so a list nothing compares cannot ride along.
    struct Call {
        address target;
        uint256 value;
        bytes data;
        LayoutWord[] layout;
    }

    /// @notice The DeSpell fee for this route. `ratePpb` is clamped up to the route's floor
    ///         (the pair's base rate on the swap path, `bridgeFeePpb` on the bridge path, or the
    ///         lower rate a valid `LevelProof` names), and must not exceed
    ///         `MAX_FEE_PPB`. An unregistered `referrer` is demoted to a zero share rather than
    ///         reverting (`FD3`).
    struct FeeSpec {
        uint32 ratePpb;
        address referrer;
        uint32 referrerSharePpb;
    }

    /**
     * @notice A caller's fee level, proven against `levelRoot`.
     * @dev `rates` is stable, major, other, bridge in parts per billion. The leaf is the
     *      OpenZeppelin StandardMerkleTree leaf of
     *      `(address account, uint32 stable, uint32 major, uint32 other, uint32 bridge,
     *      uint256 chainId, address router)`, that is
     *      `keccak256(bytes.concat(keccak256(abi.encode(...))))`, and the tree hashes sorted
     *      pairs. `scripts/fee-level-root.mjs` builds it. The account is always `msg.sender`;
     *      there is no field for it, so nobody can bring somebody else's proof. An empty value
     *      (no proof, zero rates) simply fails to verify and the route pays the base rate.
     */
    struct LevelProof {
        uint32[4] rates;
        bytes32[] proof;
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

    /// @notice One "this calldata word must hold this value" assertion.
    /// @dev The router reads argument words by number, and a word number is only the argument
    ///      the reviewer meant when the encoding is canonical. Solidity's calldata decoder
    ///      does not require canonical offsets, so a dynamic head word can be pointed at a
    ///      forged tail while the words the router reads still carry the announced values.
    ///      An assertion list closes that: the pin commits to the hash of the list, `bridge`
    ///      receives the list itself, and every named word is compared with the bytes the
    ///      route is about to send. A bridge whose head is entirely static needs no list.
    struct LayoutWord {
        uint8 word;
        uint256 value;
    }

    /// @notice Where a bridge route is sending the money. This is the bridge path's stand-in
    ///         for `OutSpec`, and it deliberately asks for no output measurement: the output
    ///         arrives on another chain, so nothing this contract can read would be the
    ///         truth about it. What it can do instead is check that the three things it
    ///         announces are the three things the route actually does.
    /// @dev `destinationDomainOrChainId` is whatever number the bridge itself uses to name a
    ///      destination. CCTP calls it a domain (Base is 6, Arbitrum is 3); a canonical
    ///      rollup bridge has no such number and uses the destination chain id. The router
    ///      never interprets it, but it does compare it with the word the bridge call
    ///      carries, whenever that call's pin declares which word that is.
    ///
    ///      `bridgeTarget` is checked against the last call of the route.
    ///
    ///      `recipient` is the address that receives the money on the far chain. It is
    ///      compared with the word the bridge call carries, and a bridge whose pin declares
    ///      no recipient word must be called with `recipient == address(0)`, because this
    ///      contract does not put a value in a log that it could not verify.
    struct BridgeSpec {
        uint256 destinationDomainOrChainId;
        address bridgeTarget;
        address recipient;
        uint256 nativeFeeBudget;
        LayoutWord[] layout;
    }

    /// @notice One entry of the allowlist.
    /// @dev `allowed` says whether this (address, selector) pair may be used at all.
    ///
    ///      `allowedForDeposit` says whether it may also be used through `deposit`, the
    ///      entry point whose fee rate is a constant zero. Without this bit `deposit` is a
    ///      second door onto the same list with the fee turned off, which is what the
    ///      2026-09-11 audit found (`C3`). The bit is off by default, so opening it is
    ///      always something the owner did on purpose, per pin.
    ///
    ///      `recipientWord` and `domainWord` are the pin's argument descriptor, used by
    ///      `bridge` only. They are 0-based word indexes into the call's calldata after the
    ///      4 byte selector, and `NO_ARGUMENT_WORD` (0xff) means the selector has no such
    ///      argument. For CCTP's
    ///      `depositForBurn(uint256,uint32,bytes32,address,bytes32,uint256,uint32)` the
    ///      destination domain is word 1 and the mint recipient is word 2. Every bridge
    ///      puts them somewhere else, which is why this is per pin rather than per
    ///      contract: the review that decided to pin a selector is the review that knows
    ///      where its arguments are.
    ///
    ///      `codeHash` is the expected `address.codehash`, and `bytes32(0)` turns the check
    ///      off. A proxy is the case that needs the distinction: its own runtime code is
    ///      stable, so pinning it works, but it says nothing about the implementation behind
    ///      it, so passing that check is not the guarantee it looks like.
    ///      `lib/router/pins.ts` sends the proxy's own hash (stricter, and free) and marks
    ///      the entry `codeHashGuaranteed: false` so an operator reading the list is not
    ///      misled. `bytes32(0)` stays available for a target whose code is expected to move.
    ///
    ///      `spender` is zero for a call-target pin. For an `approve` pin it is the pinned
    ///      spender itself, which is also the address the key was built from, so the two
    ///      roles cannot be confused for each other.
    struct Pin {
        bool allowed;
        bool allowedForDeposit;
        uint8 recipientWord;
        uint8 domainWord;
        bytes32 codeHash;
        bytes32 layoutHash;
        address spender;
    }

    /// @notice One pin change waiting out `PIN_ACTIVATION_DELAY`.
    /// @dev `readyAt == 0` means there is nothing waiting for this key, which is why the whole
    ///      struct can be deleted rather than flagged. The pin fields are the pin that will be
    ///      written when the wait is over, already checked by the same rules `setPin` applies,
    ///      so activation adds no judgement of its own and can therefore be called by anyone.
    ///
    ///      The first five fields pack into one slot (8 + 1 + 1 + 1 + 1 + 20 = 32 bytes), so a
    ///      proposal costs three slots and a cancellation refunds all three.
    struct PendingPin {
        uint64 readyAt;
        bool allowed;
        bool allowedForDeposit;
        uint8 recipientWord;
        uint8 domainWord;
        address spender;
        bytes32 codeHash;
        bytes32 layoutHash;
    }

    /// @notice One raise of a per token input cap, waiting out `PIN_ACTIVATION_DELAY`.
    /// @dev Same shape and same rule as `PendingPin`: `readyAt == 0` is "nothing waiting", and
    ///      lowering a cap never comes through here because taking room away is immediate.
    struct PendingCap {
        uint64 readyAt;
        uint256 cap;
    }

    // -- State ---------------------------------------------------------------

    /// @notice Sets pins, the fee recipient, the referrer registry and the guardian, and may
    ///         pause and unpause. Cannot move funds.
    address public owner;

    /// @notice Nominated by the owner, becomes the owner by calling `acceptOwnership`. Zero
    ///         means no handover is in flight.
    address public pendingOwner;

    /// @notice May pause and nothing else. Zero means no guardian.
    address public guardian;

    /// @notice Where the DeSpell share of each fee goes.
    address public feeRecipient;

    /// @notice While true, `swap`, `deposit` and `bridge` revert. Pins and balances are
    ///         untouched.
    bool public paused;

    /// @notice `pinKey(address, selector)` to its pin.
    mapping(bytes32 key => Pin pin) public pins;

    /// @notice Referrers allowed to take a share of the fee. An address that is not in here
    ///         gets nothing and the whole fee goes to `feeRecipient` (`FD3`).
    mapping(address referrer => bool registered) public referrers;

    /// @notice True from deployment until `finishBootstrap`. While it is true the owner fills
    ///         the allowlist and the input caps with immediate writes, because an empty
    ///         allowlist routes nothing and a delay on the first fill would only delay the
    ///         first route. It can be turned off once and never back on.
    bool public bootstrapOpen;

    /// @notice `pinKey(address, selector)` to the change waiting on the clock, or an entry
    ///         whose `readyAt` is 0 when nothing is waiting. One pin has at most one pending
    ///         change; proposing again replaces it and restarts the wait.
    mapping(bytes32 key => PendingPin proposal) public pendingPins;

    /// @notice The most one route may take from a caller, per input token, in that token's own
    ///         units. `address(0)` is the chain's native asset, the same key `Pull` uses.
    /// @dev Zero means "not allowed" rather than "no limit" while `capsEnforced` is true, so a
    ///      token the owner has never thought about routes nothing. This contract reads no
    ///      price feed and never will: a router that trusts an oracle for a safety limit has a
    ///      new way to be attacked in exchange for a nicer unit. The USD number the founder set
    ///      (10 USD per transaction) is turned into these token units by the bootstrap scripts,
    ///      which do read a reference price and print what they computed.
    mapping(address token => uint256 cap) public inputCaps;

    /// @notice What class each token is in. Unset is `Other`, which is the highest rate.
    /// @dev Owner-set and **immediate in every phase**, including after `finishBootstrap`. The
    ///      founder's line on 2026-09-15 is that only pins and input caps wait, because those
    ///      two decide what a route may touch and how much it may move. A rate change cannot
    ///      reach a balance the route was not already moving, it is bounded by `MAX_FEE_PPB`
    ///      above and by the caller's own `minAmount` below, and making it wait would mean a
    ///      day's delay on lowering a price for users as well as on raising one.
    mapping(address token => TokenClass class) public tokenClass;

    /// @notice The most fee one route may take of one input token, in that token's own units.
    ///         0 means no cap, which is also the default.
    /// @dev The founder's number is 500 USD per transaction. Like `inputCaps`, the USD to token
    ///      conversion happens in the bootstrap scripts, which read a reference price and print
    ///      what they computed. A token with no entry here is uncapped, so the cap table is
    ///      something the operator opens deliberately rather than something a default pretends
    ///      to have done.
    mapping(address token => uint256 cap) public feeCapByToken;

    /// @notice While true, `_pull` refuses an input above that token's cap. True at deployment.
    bool public capsEnforced;

    /// @notice Per token cap change waiting out `PIN_ACTIVATION_DELAY`, or `readyAt == 0` when
    ///         nothing is waiting for that token.
    mapping(address token => PendingCap proposal) public pendingInputCaps;

    /// @notice When `capsEnforced` may be turned off, or 0 when nothing is waiting. Turning it
    ///         back on needs no proposal, so one timestamp says everything this needs to say.
    uint64 public capsDisableReadyAt;

    /// @notice Base rate for a trade between two `stable` tokens, in ppb. 0 at deployment.
    /// @dev The four base rates are owner settings since v1.3 and, like `tokenClass`,
    ///      **immediate in every phase**: a rate is bounded by `MAX_FEE_PPB` above and by the
    ///      caller's own `minAmount` below, it cannot reach a balance the route was not already
    ///      moving, and the seven day notice before a raise (`G45` item 11) is a product rule
    ///      kept off chain. Full table (`L0`): 100,000 ppb = 0.01%.
    uint32 public stableFeePpb;

    /// @notice Base rate for a trade that touches a `major` token and nothing worse, in ppb.
    ///         Full table: 500,000 ppb = 0.05%.
    uint32 public majorFeePpb;

    /// @notice Base rate for a trade that touches any token the owner has not classified, in
    ///         ppb. Full table: 1,500,000 ppb = 0.15%.
    uint32 public otherFeePpb;

    /// @notice Base rate for a bridge leg, in ppb. Full table: 100,000 ppb = 0.01%.
    uint32 public bridgeFeePpb;

    /// @notice Merkle root of the fee levels the owner published, or zero for none.
    bytes32 public levelRoot;

    /// @notice Last timestamp (inclusive) at which `levelRoot` is honoured. After it every
    ///         route pays the base rate, so a root nobody refreshed decays towards the full
    ///         price rather than freezing a discount. The weekly refresh writes asOf + 8 days.
    uint64 public levelValidUntil;

    // -- Events --------------------------------------------------------------

    /// @notice One completed route. `fee` is in the input token. `referrer` is the address
    ///         that was actually paid, so it is zero both when the caller named an
    ///         unregistered one and when the registered one's share rounded to nothing.
    ///         `surplus` is observed, never captured, in v1.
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
    ///         what arrived here, `fee` came out of it, and `amountBridged` is how much of
    ///         the rest actually left the router, which is smaller than `amountIn - fee`
    ///         whenever the bridge refunded part of it. `recipient` is the far-side address
    ///         this contract read back out of the bridge call, or zero when the bridge's pin
    ///         declares no recipient word.
    event Bridged(
        address indexed user,
        address indexed tokenIn,
        uint256 amountIn,
        uint256 fee,
        uint256 amountBridged,
        address referrer,
        uint256 destinationDomainOrChainId,
        address indexed bridgeTarget,
        address recipient,
        uint256 nativeFeeBudget,
        uint256 nativeSpent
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
        bool allowedForDeposit,
        uint8 recipientWord,
        uint8 domainWord,
        bytes32 codeHash,
        bytes32 layoutHash,
        address spender
    );
    /// @notice A pin change that adds or loosens has started its wait. Every field of the pin
    ///         that will be written is in here, so an operator watching this log can review the
    ///         target before `readyAt` rather than after it ran.
    event PinProposed(
        bytes32 indexed key,
        address indexed target,
        bytes4 indexed selector,
        bool allowed,
        bool allowedForDeposit,
        uint8 recipientWord,
        uint8 domainWord,
        bytes32 codeHash,
        bytes32 layoutHash,
        address spender,
        uint256 readyAt
    );

    /// @notice A proposal reached its `readyAt` and was written. `PinSet` is emitted with it, so
    ///         every pin write in this contract's history is still one `PinSet`.
    event PinActivated(
        bytes32 indexed key, address indexed target, bytes4 indexed selector, address activatedBy
    );

    /// @notice The owner dropped a proposal before it was activated.
    event PinProposalCancelled(bytes32 indexed key, address indexed target, bytes4 indexed selector);

    /// @notice The bootstrap window closed. There is no event for reopening it because there is
    ///         no function that reopens it.
    event BootstrapFinished(address indexed by, uint256 at);

    /// @notice One token's fee class was written.
    event TokenClassSet(address indexed token, TokenClass tokenClass);

    /// @notice One token's per transaction fee cap was written, in that token's own units.
    event FeeCapSet(address indexed token, uint256 cap);

    /// @notice The four base rates changed. Same order as `setFeeRates`.
    event FeeRatesSet(uint32 stablePpb, uint32 majorPpb, uint32 otherPpb, uint32 bridgePpb);

    /// @notice A new level root, honoured until `validUntil` inclusive.
    event LevelRootSet(bytes32 indexed root, uint64 validUntil);

    /// @notice One input token's per transaction cap was written, in that token's own units.
    event InputCapSet(address indexed token, uint256 cap);

    /// @notice A cap raise started its wait.
    event InputCapProposed(address indexed token, uint256 cap, uint256 readyAt);

    /// @notice The owner dropped a cap raise before it was activated.
    event InputCapProposalCancelled(address indexed token);

    /// @notice Cap enforcement was turned on or off.
    event CapsEnforcedSet(bool enforced);

    /// @notice Turning cap enforcement off started its wait.
    event CapsDisableProposed(uint256 readyAt);

    /// @notice The owner dropped that proposal.
    event CapsDisableProposalCancelled();

    event FeeRecipientSet(address indexed feeRecipient);
    event ReferrerSet(address indexed referrer, bool registered);
    event GuardianSet(address indexed guardian);
    event PauseSet(bool paused, address indexed by);
    event OwnershipTransferStarted(address indexed currentOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // -- Errors --------------------------------------------------------------

    error NotOwner();
    error NotPendingOwner();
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
    error SelfRecipientForbidden();
    error EmptyRoute();
    error CallDataTooShort(uint256 index);
    error SelfCallForbidden(uint256 index);
    error ApproveValueForbidden(uint256 index);
    error MalformedApprove(uint256 index);
    error UnboundedApprove(uint256 index);
    error ApproveTargetHasNoCode(uint256 index, address target);
    error ApprovalResetFailed(address token, address spender);
    error TargetNotPinned(address target, bytes4 selector);
    error PinNotAllowedForDeposit(address target, bytes4 selector);
    error PinTargetHasNoCode(address target, bytes4 selector);
    error PinIsBridgeOnly(address target, bytes4 selector);
    error PinSelectorForbidden(bytes4 selector);
    error PinArgumentWordsForbidden(address target, bytes4 selector);
    /// @notice The call carries a canonical-encoding assertion but its pin is a bridge pin, and
    ///         a bridge pin's assertion travels in `BridgeSpec` where the announced recipient
    ///         can be compared with it.
    error PinLayoutForbidden(address target, bytes4 selector);
    /// @notice An assertion outside the bridge path named a word that must hold the announced
    ///         far-side recipient. There is no announced recipient there to compare it with.
    error LayoutRecipientFlagForbidden(uint8 word);
    error ArgumentWordOutOfRange(uint8 word);
    error DuplicateArgumentWord(uint8 word);
    error CodeHashMismatch(address target, bytes32 expected, bytes32 actual);
    error PinRoleMismatch(address target, bytes4 selector, address spender);
    error SelfPinForbidden();
    /// @notice `finishBootstrap` was called a second time. The window closes once.
    error BootstrapAlreadyFinished();
    /// @notice The bootstrap window is closed and this `setPin` would add a pin or loosen one,
    ///         so it has to go through `proposePin` and wait out `PIN_ACTIVATION_DELAY`.
    error PinChangeNeedsProposal(address target, bytes4 selector);
    /// @notice Nothing is waiting for this pin.
    error NoPendingPin(address target, bytes4 selector);
    /// @notice The proposal exists but its clock has not run out.
    error PinActivationTooEarly(address target, bytes4 selector, uint256 readyAt);
    /// @notice The route wants to take more of this token than one transaction may take. A cap
    ///         of 0 means the owner never opened this token at all.
    error InputAboveCap(address token, uint256 amount, uint256 cap);
    /// @notice The bootstrap window is closed and this `setInputCap` would raise the cap, so it
    ///         has to go through `proposeInputCap` and wait.
    error CapChangeNeedsProposal(address token);
    /// @notice Nothing is waiting for this token's cap.
    error NoPendingInputCap(address token);
    /// @notice The cap raise exists but its clock has not run out.
    error InputCapActivationTooEarly(address token, uint256 readyAt);
    /// @notice The bootstrap window is closed and turning enforcement off has to wait.
    error CapsEnforcementChangeNeedsProposal();
    /// @notice Nothing is waiting to turn enforcement off.
    error NoPendingCapsDisable();
    /// @notice The proposal to turn enforcement off exists but its clock has not run out.
    error CapsDisableTooEarly(uint256 readyAt);
    error CallFailed(uint256 index, bytes reason);
    error InsufficientOutput(uint256 amountOut, uint256 minAmount);
    error BalanceUnavailable(address token);
    error TransferFailed(address token, address to, uint256 amount);
    error TransferFromFailed(address token, address from, uint256 amount);
    error NativeTransferFailed(address to, uint256 amount);
    /// @notice Native arrived back in the router after the final sweep had already run, so
    ///         "the router holds nothing between transactions" would have stopped being true.
    error NativeResidue(uint256 amount);
    error BridgeTargetMismatch(address announced, address lastCall);
    error BridgePinNotLast(uint256 index, address target, bytes4 selector);
    error BridgeArgumentMissing(uint256 needed, uint256 length);
    error BridgeRecipientMismatch(address announced, uint256 inCallData);
    error BridgeRecipientUnverifiable(address target, bytes4 selector);
    error BridgeDomainMismatch(uint256 announced, uint256 inCallData);
    error CallValueForbidden(uint256 index);
    error CallValueAboveBudget(uint256 index, uint256 value, uint256 allowance);
    error BridgeLayoutNotDeclared(address target, bytes4 selector);
    error BridgeLayoutLengthInvalid(uint256 length);
    error BridgeLayoutHashMismatch(bytes32 expected, bytes32 actual);
    error BridgeLayoutWordMismatch(uint8 word, uint256 expected, uint256 actual);
    /// @notice The last call of a `bridge` route runs a pin that declares no argument word, so
    ///         nothing in the route was ever compared with what `BridgeSpec` announced.
    error BridgePinRequired(address target, bytes4 selector);
    /// @notice A layout assertion named no calldata length, so trailing bytes behind the
    ///         canonical encoding would have gone unnoticed.
    error BridgeLayoutLengthNotAsserted(address target, bytes4 selector);
    /// @notice The bridge call is longer or shorter than the reviewed encoding of its selector.
    error BridgeCallDataLengthMismatch(uint256 expected, uint256 actual);
    /// @notice A recipient-flagged layout entry carries a value of its own. The address comes
    ///         from `BridgeSpec.recipient`, so the entry has nothing to say.
    error BridgeLayoutRecipientEntryInvalid(uint8 word);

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
        bootstrapOpen = true;
        capsEnforced = true;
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
     * @param level The caller's fee level proof, or an empty one. It can only lower the floor.
     * @return amountOut How much of `out.token` this route produced, measured as the
     *         router's own balance change across `calls`.
     */
    function swap(
        Pull calldata pull,
        Call[] calldata calls,
        FeeSpec calldata fee,
        OutSpec calldata out,
        LevelProof calldata level
    ) external payable nonReentrant returns (uint256 amountOut) {
        amountOut = _route(
            pull,
            calls,
            effectiveSwapRatePpb(msg.sender, fee.ratePpb, pull.token, out.token, level),
            fee.referrer,
            fee.referrerSharePpb,
            out,
            Entry.Swap
        );
    }

    /**
     * @notice Deposit into a reviewed vault through one or more steps. No fee: a deposit is
     *         not a trade, and its floor is 0.
     * @dev Because the rate here is a constant zero, this entry point only accepts pins the
     *      owner marked `allowedForDeposit`. Every call in the route is checked against that
     *      bit, the `approve` steps included, so a route cannot be half deposit and half
     *      free swap.
     * @param pull  What to take from the caller.
     * @param calls The route. Every call is checked against the pin allowlist and its
     *              deposit bit.
     * @param out   Output token (usually the vault share), recipient, and minimum.
     * @return amountOut How many output tokens this route produced.
     */
    function deposit(Pull calldata pull, Call[] calldata calls, OutSpec calldata out)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        amountOut = _route(pull, calls, 0, address(0), 0, out, Entry.Deposit);
    }

    /**
     * @notice Hand the input to a reviewed bridge inside the same transaction that takes the
     *         DeSpell fee, so a bridge that reverts takes the fee back with it.
     * @dev The order is `swap`'s order, minus the output measurement.
     *
     *      1. Refuse everything structurally wrong before touching a balance, including a
     *         `BridgeSpec` whose target is not the route's last call, and one whose
     *         recipient or destination number disagrees with the bytes that call carries.
     *      2. Pull, and measure what arrived rather than trusting `pull.amount`.
     *      3. Pay the fee out of the input token before any route step runs.
     *      4. Run the route. The last step is the bridge call itself.
     *      5. Put every allowance the route granted back to 0.
     *      6. Sweep. After this the router holds none of the input token and no native,
     *         whether the bridge took the whole amount or refunded part of it.
     *
     *      Step 6 is what makes a refunding bridge safe to route through: the refund lands
     *      here and leaves again to `msg.sender` in the same transaction, so a bridge that
     *      accepts less than it was offered costs the caller nothing but gas.
     *
     *      The fee rate is `swap`'s rate, clamped up to the same floor and zero on Ethereum
     *      mainnet, because a bridge is a trade in the sense the rate table means (`FD9`).
     * @param pull        What to take from the caller. Native requires `msg.value == amount`.
     * @param calls       The route. Every call is checked against the pin allowlist, and the
     *                    last one must be the bridge named in `destination`.
     * @param fee         Requested rate and referrer split. The rate is clamped up.
     * @param destination Where the money is going. Every field is checked, not copied.
     * @param level       The caller's fee level proof, or an empty one. It can only lower the
     *                    floor.
     * @return amountBridged How much of the input actually left this contract, measured as
     *         the router's own balance change across `calls`. It is `pull.amount` minus the
     *         fee when the bridge took everything, and less when the bridge refunded.
     */
    function bridge(
        Pull calldata pull,
        Call[] calldata calls,
        FeeSpec calldata fee,
        BridgeSpec calldata destination,
        LevelProof calldata level
    ) external payable nonReentrant returns (uint256 amountBridged) {
        if (paused) revert RouterPaused();
        if (fee.referrerSharePpb > MAX_REFERRER_PPB) revert ReferrerShareTooHigh(fee.referrerSharePpb);
        if (pull.amount == 0) revert PullAmountZero();
        if (calls.length == 0) revert EmptyRoute();
        if (destination.bridgeTarget == address(0)) revert ZeroAddress();

        // Scoped so the two locals this check needs are gone before the route runs. Without
        // the scope the function carries them all the way to the log and the legacy code
        // generator runs out of reachable stack slots.
        {
            uint256 lastIndex = calls.length - 1;
            address lastTarget = calls[lastIndex].target;
            if (lastTarget != destination.bridgeTarget) {
                revert BridgeTargetMismatch(destination.bridgeTarget, lastTarget);
            }
            // `_execute` refuses this too, but only after the pull and the fee have moved.
            // Saying it here says it before any balance does, and says it by name rather than
            // as the side effect of `setPin` refusing to pin this address.
            if (lastTarget == address(this)) revert SelfCallForbidden(lastIndex);
            _checkBridgeArguments(lastIndex, calls[lastIndex], destination);
        }

        uint256 pulled = _pull(pull, destination.nativeFeeBudget);
        (uint256 feeAmount, address paidReferrer) = _takeFee(
            pull.token, pulled, effectiveBridgeRatePpb(msg.sender, fee.ratePpb, level), fee.referrer, fee.referrerSharePpb
        );

        // A native pull and its messaging fee are the same asset, so the allowance the last
        // call may carry is the announced budget plus, when the input itself is native, the
        // part of the input that is still here after the fee.
        uint256 nativeSpent;
        (amountBridged, nativeSpent) = _runBridgeCalls(
            pull.token,
            calls,
            destination.nativeFeeBudget + (pull.token == NATIVE ? pulled - feeAmount : 0)
        );

        _resetApprovals();

        // The input token is its own output here, so the sweep is `swap`'s sweep with the
        // input named twice and the caller as the recipient: everything left goes back. That
        // is also what returns the unspent part of the native fee budget.
        _sweep(pull.token, pull.token, msg.sender);

        _emitBridged(pull.token, pulled, feeAmount, amountBridged, nativeSpent, paidReferrer, destination);
    }

    /// @dev Runs the route and measures both of the numbers the `Bridged` log carries, in its
    ///      own frame so `bridge` does not have to hold four more locals across the call. The
    ///      legacy code generator runs out of reachable stack slots otherwise, which is the
    ///      same reason `_emitBridged` exists.
    ///
    ///      `amountBridged` is the input token's balance drop, and `nativeSpent` is the
    ///      native balance drop. For an ERC-20 pull the second one is the messaging fee the
    ///      bridge actually charged. For a native pull the input and the fee are the same
    ///      asset, so the two numbers are equal and the contract does not pretend to have
    ///      split something it cannot see.
    function _runBridgeCalls(address token, Call[] calldata calls, uint256 valueAllowance)
        private
        returns (uint256 amountBridged, uint256 nativeSpent)
    {
        uint256 tokenBefore = _selfBalance(token);
        uint256 nativeBefore = address(this).balance;
        _execute(calls, Entry.Bridge, valueAllowance);
        uint256 tokenAfter = _selfBalance(token);
        uint256 nativeAfter = address(this).balance;
        amountBridged = tokenBefore > tokenAfter ? tokenBefore - tokenAfter : 0;
        nativeSpent = nativeBefore > nativeAfter ? nativeBefore - nativeAfter : 0;
    }

    /// @dev The `Bridged` log, moved into its own frame. Nine event fields plus everything
    ///      `bridge` still holds live is more than the legacy code generator can reach on the
    ///      stack, and a private call is the cheapest way to hand it a fresh frame. Behaviour
    ///      is identical: this is the only caller and it runs at the end of a successful route.
    function _emitBridged(
        address tokenIn,
        uint256 amountIn,
        uint256 feeAmount,
        uint256 amountBridged,
        uint256 nativeSpent,
        address paidReferrer,
        BridgeSpec calldata destination
    ) private {
        emit Bridged(
            msg.sender,
            tokenIn,
            amountIn,
            feeAmount,
            amountBridged,
            paidReferrer,
            destination.destinationDomainOrChainId,
            destination.bridgeTarget,
            destination.recipient,
            destination.nativeFeeBudget,
            nativeSpent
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
     * @notice The base rate this pair of tokens attracts, before the caller's own request or
     *         level is considered.
     * @dev The worse of the two classes wins. Taking the better one would let anyone buy the
     *      stable rate for any token by pairing it with USDC, which is the same as having no
     *      table at all.
     */
    function classRatePpb(address tokenIn, address tokenOut) public view returns (uint32) {
        return _baseRatePpb(_pairSlot(tokenIn, tokenOut));
    }

    /**
     * @notice Whether `level` is a valid proof for `account` against the current root.
     * @dev False when no root is set, when the root has expired, or when the proof does not
     *      lead from this account's leaf to the root. The leaf carries `block.chainid` and
     *      `address(this)`, so a proof built for another chain or another router fails here.
     */
    function levelProofValid(address account, LevelProof calldata level) public view returns (bool) {
        bytes32 root = levelRoot;
        if (root == bytes32(0) || block.timestamp > levelValidUntil) return false;
        bytes32 leaf = keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(
                        account,
                        level.rates[RATE_SLOT_STABLE],
                        level.rates[RATE_SLOT_MAJOR],
                        level.rates[RATE_SLOT_OTHER],
                        level.rates[RATE_SLOT_BRIDGE],
                        block.chainid,
                        address(this)
                    )
                )
            )
        );
        return _processProof(level.proof, leaf) == root;
    }

    /**
     * @notice The rate `swap` will actually charge `account` for a requested rate and a pair.
     * @dev Reverts above the ceiling, returns 0 on Ethereum mainnet, and otherwise returns the
     *      requested rate clamped up to the floor: the pair's base rate, or the lower rate a
     *      valid proof names. The client mirrors this function, so a quote shown in the app and
     *      the fee charged on chain come from one rule.
     */
    function effectiveSwapRatePpb(
        address account,
        uint32 ratePpb,
        address tokenIn,
        address tokenOut,
        LevelProof calldata level
    ) public view returns (uint256) {
        if (ratePpb > MAX_FEE_PPB) revert FeeRateTooHigh(ratePpb);
        if (block.chainid == ETHEREUM_MAINNET_CHAIN_ID) return 0;
        uint32 floorPpb = _floorPpb(account, _pairSlot(tokenIn, tokenOut), level);
        return ratePpb < floorPpb ? floorPpb : ratePpb;
    }

    /// @notice The rate `bridge` will actually charge `account`. A bridge leg moves one asset
    ///         between chains, so there is no pair and the floor is `bridgeFeePpb` or the lower
    ///         bridge rate a valid proof names.
    function effectiveBridgeRatePpb(address account, uint32 ratePpb, LevelProof calldata level)
        public
        view
        returns (uint256)
    {
        if (ratePpb > MAX_FEE_PPB) revert FeeRateTooHigh(ratePpb);
        if (block.chainid == ETHEREUM_MAINNET_CHAIN_ID) return 0;
        uint32 floorPpb = _floorPpb(account, RATE_SLOT_BRIDGE, level);
        return ratePpb < floorPpb ? floorPpb : ratePpb;
    }

    /// @notice What `swap` would take from `amount` for `account`. Rounds up like the hook,
    ///         then the input token's fee cap applies, which is the same order `_takeFee` uses.
    function quoteSwapFee(
        address account,
        uint256 amount,
        uint32 ratePpb,
        address tokenIn,
        address tokenOut,
        LevelProof calldata level
    ) external view returns (uint256) {
        return _capFee(tokenIn, _feeOf(amount, effectiveSwapRatePpb(account, ratePpb, tokenIn, tokenOut, level)));
    }

    /// @notice The same quote for the bridge path.
    function quoteBridgeFee(
        address account,
        uint256 amount,
        uint32 ratePpb,
        address token,
        LevelProof calldata level
    ) external view returns (uint256) {
        return _capFee(token, _feeOf(amount, effectiveBridgeRatePpb(account, ratePpb, level)));
    }

    // -- Owner and guardian --------------------------------------------------

    /**
     * @notice Add or remove one allowlist entry.
     * @dev Three rules are enforced here rather than trusted to the operator.
     *
     *      The `approve` role and the call-target role are kept apart by construction. An
     *      `approve` pin must name the pinned address as its own spender, and a call-target
     *      pin must name no spender at all, so neither can be read as the other. An
     *      `approve` pin also carries no argument descriptor, because `approve` has neither
     *      a recipient nor a destination.
     *
     *      `transfer` and `transferFrom` are never pinnable. Users give this router an
     *      allowance so `_pull` can take the exact input amount, so pinning either selector
     *      would let anyone route `token.transferFrom(victim, attacker, amount)` through a
     *      single call and empty every standing allowance. The owner cannot move funds, and
     *      refusing these two selectors is what keeps that from being a formality.
     *
     *      An argument word index must be a real word (at most `MAX_ARGUMENT_WORD`) or
     *      `NO_ARGUMENT_WORD`, and the recipient and the destination cannot be the same
     *      word.
     *
     *      **After `finishBootstrap` this door only tightens.** A change that adds a pin or
     *      loosens one goes through `proposePin` and waits out `PIN_ACTIVATION_DELAY` in the
     *      open; a change that takes permission away still happens in this one transaction.
     *      See `_pinChangeLoosens` for the field by field line between the two.
     * @param target            Call target for a normal pin, or the approved spender for an
     *                          `approve` pin.
     * @param selector          The 4 byte selector this pin authorises.
     * @param allowed           False deletes the entry.
     * @param allowedForDeposit Whether `deposit`, the fee-free entry point, may run it.
     * @param recipientWord     Word index of the far-side recipient in this selector's
     *                          calldata, or `NO_ARGUMENT_WORD`.
     * @param domainWord        Word index of the destination domain or chain id, or
     *                          `NO_ARGUMENT_WORD`.
     * @param codeHash          Expected `target.codehash`, or `bytes32(0)` to skip the check
     *                          because the target is a proxy and its code hash guarantees
     *                          nothing.
     * @param layoutHash        `keccak256(abi.encode(LayoutWord[]))` of the canonical
     *                          encoding assertion this selector must satisfy, or
     *                          `bytes32(0)` when its calldata head is entirely static and
     *                          therefore has no offset to forge. `bridge` refuses a route
     *                          that hands it a list this hash does not cover, and refuses a
     *                          list at all when the hash is zero.
     * @param spender           `target` for an `approve` pin, zero otherwise.
     */
    function setPin(
        address target,
        bytes4 selector,
        bool allowed,
        bool allowedForDeposit,
        uint8 recipientWord,
        uint8 domainWord,
        bytes32 codeHash,
        bytes32 layoutHash,
        address spender
    ) external onlyOwner {
        Pin memory pin = _validatePin(
            target, selector, allowed, allowedForDeposit, recipientWord, domainWord, codeHash, layoutHash, spender
        );
        bytes32 key = pinKey(target, selector);
        // The bootstrap window is what makes this door usable at all on the day of deployment:
        // an empty allowlist routes nothing, so a delay on the first fill would only delay the
        // first route. Once the window is closed, this door still runs every change that takes
        // permission away and refuses every change that hands it out.
        if (!bootstrapOpen && _pinChangeLoosens(key, pin)) {
            revert PinChangeNeedsProposal(target, selector);
        }
        _writePin(key, target, selector, pin);
    }

    /**
     * @notice Start the clock on a pin change that adds or loosens.
     * @dev Same arguments and same checks as `setPin`; the only difference is that the write
     *      happens later and can be made by anyone. Proposing again for the same pin replaces
     *      the waiting change and restarts the wait, so there is never more than one pending
     *      change per pin and the newest proposal is the one an operator has to read.
     *
     *      Available during the bootstrap window as well. There is no reason to forbid it and
     *      one reason to allow it: the owner can rehearse the post-bootstrap flow before the
     *      window closes, which is the only time that rehearsal costs nothing.
     */
    function proposePin(
        address target,
        bytes4 selector,
        bool allowed,
        bool allowedForDeposit,
        uint8 recipientWord,
        uint8 domainWord,
        bytes32 codeHash,
        bytes32 layoutHash,
        address spender
    ) external onlyOwner {
        Pin memory pin = _validatePin(
            target, selector, allowed, allowedForDeposit, recipientWord, domainWord, codeHash, layoutHash, spender
        );
        uint256 readyAt = block.timestamp + PIN_ACTIVATION_DELAY;
        bytes32 key = pinKey(target, selector);
        pendingPins[key] = PendingPin({
            readyAt: uint64(readyAt),
            allowed: pin.allowed,
            allowedForDeposit: pin.allowedForDeposit,
            recipientWord: pin.recipientWord,
            domainWord: pin.domainWord,
            spender: pin.spender,
            codeHash: pin.codeHash,
            layoutHash: pin.layoutHash
        });
        emit PinProposed(
            key,
            target,
            selector,
            pin.allowed,
            pin.allowedForDeposit,
            pin.recipientWord,
            pin.domainWord,
            pin.codeHash,
            pin.layoutHash,
            pin.spender,
            readyAt
        );
    }

    /**
     * @notice Write a proposal that has waited out `PIN_ACTIVATION_DELAY`.
     * @dev Callable by anyone on purpose. The proposal was checked by the same rules `setPin`
     *      applies and stored whole, so this function makes no decision of its own; what it
     *      does is stop a delay from also being a second veto, where the owner could propose a
     *      change and then quietly never write it while the list says the change is coming.
     */
    function activatePin(address target, bytes4 selector) external {
        bytes32 key = pinKey(target, selector);
        PendingPin memory proposal = pendingPins[key];
        if (proposal.readyAt == 0) revert NoPendingPin(target, selector);
        if (block.timestamp < proposal.readyAt) {
            revert PinActivationTooEarly(target, selector, proposal.readyAt);
        }
        delete pendingPins[key];
        _writePin(
            key,
            target,
            selector,
            Pin({
                allowed: proposal.allowed,
                allowedForDeposit: proposal.allowedForDeposit,
                recipientWord: proposal.recipientWord,
                domainWord: proposal.domainWord,
                codeHash: proposal.codeHash,
                layoutHash: proposal.layoutHash,
                spender: proposal.spender
            })
        );
        emit PinActivated(key, target, selector, msg.sender);
    }

    /// @notice Drop a proposal before it is activated. Owner only: cancelling is a withdrawal
    ///         of a change that has not happened yet, so it is the one half of this machine
    ///         that stays with the role that started it.
    function cancelPendingPin(address target, bytes4 selector) external onlyOwner {
        bytes32 key = pinKey(target, selector);
        if (pendingPins[key].readyAt == 0) revert NoPendingPin(target, selector);
        delete pendingPins[key];
        emit PinProposalCancelled(key, target, selector);
    }

    /**
     * @notice Put a token in a fee class, or take it out of one.
     * @dev Immediate in every phase, including after `finishBootstrap`. See `tokenClass` for
     *      why this is not one of the two things that wait.
     */
    function setTokenClass(address token, TokenClass newClass) external onlyOwner {
        tokenClass[token] = newClass;
        emit TokenClassSet(token, newClass);
    }

    /// @notice Set the most fee one route may take of one input token, in that token's own
    ///         units. 0 means no cap. Immediate in every phase, for the same reason.
    function setFeeCap(address token, uint256 cap) external onlyOwner {
        feeCapByToken[token] = cap;
        emit FeeCapSet(token, cap);
    }

    /**
     * @notice Set the four base rates at once: stable, major, other, bridge, in ppb.
     * @dev 0 is a legal rate (the beta stage is `setFeeRates(0, 0, 0, 0)`), and each value must
     *      be at most `MAX_FEE_PPB`. Immediate in every phase, for the reason written on
     *      `stableFeePpb`.
     */
    function setFeeRates(uint32 stablePpb, uint32 majorPpb, uint32 otherPpb, uint32 bridgePpb)
        external
        onlyOwner
    {
        if (stablePpb > MAX_FEE_PPB) revert FeeRateTooHigh(stablePpb);
        if (majorPpb > MAX_FEE_PPB) revert FeeRateTooHigh(majorPpb);
        if (otherPpb > MAX_FEE_PPB) revert FeeRateTooHigh(otherPpb);
        if (bridgePpb > MAX_FEE_PPB) revert FeeRateTooHigh(bridgePpb);
        stableFeePpb = stablePpb;
        majorFeePpb = majorPpb;
        otherFeePpb = otherPpb;
        bridgeFeePpb = bridgePpb;
        emit FeeRatesSet(stablePpb, majorPpb, otherPpb, bridgePpb);
    }

    /**
     * @notice Publish the fee level root, honoured until `validUntil` inclusive.
     * @dev A zero root turns levels off. No bound on `validUntil` is enforced here: a proof can
     *      only lower a rate to a number the owner could already set as the base rate, so a long
     *      expiry gives the owner no power it did not have. The weekly refresh writes asOf +
     *      8 days so one missed week costs a day of discounts rather than a day of errors.
     */
    function setLevelRoot(bytes32 root, uint64 validUntil) external onlyOwner {
        levelRoot = root;
        levelValidUntil = validUntil;
        emit LevelRootSet(root, validUntil);
    }

    /**
     * @notice Set what one route may take of one input token, in that token's own units.
     * @dev Lowering a cap, including to zero, is immediate in every phase: it takes room away,
     *      and a delay on that is a delay on the only move that stops a route that is already
     *      too large. Raising one after the bootstrap window is a loosening and goes through
     *      `proposeInputCap` like a pin does.
     *
     *      There is no USD in here and no price feed. The founder's number is 10 USD per
     *      transaction; `scripts/router-bootstrap-dryrun.mjs` and `scripts/deploy-router.mjs`
     *      read a reference price, turn that number into token units with a margin, and print
     *      what they computed so the value that goes on chain is one a person looked at.
     */
    function setInputCap(address token, uint256 cap) external onlyOwner {
        if (!bootstrapOpen && cap > inputCaps[token]) revert CapChangeNeedsProposal(token);
        inputCaps[token] = cap;
        emit InputCapSet(token, cap);
    }

    /// @notice Start the clock on raising one token's cap.
    function proposeInputCap(address token, uint256 cap) external onlyOwner {
        uint256 readyAt = block.timestamp + PIN_ACTIVATION_DELAY;
        pendingInputCaps[token] = PendingCap({readyAt: uint64(readyAt), cap: cap});
        emit InputCapProposed(token, cap, readyAt);
    }

    /// @notice Write a cap raise that has waited out `PIN_ACTIVATION_DELAY`. Anyone may call it,
    ///         for the same reason `activatePin` is open to anyone.
    function activateInputCap(address token) external {
        PendingCap memory proposal = pendingInputCaps[token];
        if (proposal.readyAt == 0) revert NoPendingInputCap(token);
        if (block.timestamp < proposal.readyAt) {
            revert InputCapActivationTooEarly(token, proposal.readyAt);
        }
        delete pendingInputCaps[token];
        inputCaps[token] = proposal.cap;
        emit InputCapSet(token, proposal.cap);
    }

    /// @notice Drop a waiting cap raise. Owner only.
    function cancelPendingInputCap(address token) external onlyOwner {
        if (pendingInputCaps[token].readyAt == 0) revert NoPendingInputCap(token);
        delete pendingInputCaps[token];
        emit InputCapProposalCancelled(token);
    }

    /**
     * @notice Turn the per token caps on or off.
     * @dev Turning them on is immediate in every phase. Turning them off removes every limit at
     *      once, which is the largest loosening this contract has, so after the bootstrap window
     *      it goes through `proposeCapsDisabled` and waits in the open like everything else that
     *      hands out permission.
     */
    function setCapsEnforced(bool enforced) external onlyOwner {
        if (!enforced && !bootstrapOpen) revert CapsEnforcementChangeNeedsProposal();
        capsEnforced = enforced;
        emit CapsEnforcedSet(enforced);
    }

    /// @notice Start the clock on turning the caps off.
    function proposeCapsDisabled() external onlyOwner {
        uint256 readyAt = block.timestamp + PIN_ACTIVATION_DELAY;
        capsDisableReadyAt = uint64(readyAt);
        emit CapsDisableProposed(readyAt);
    }

    /// @notice Turn the caps off once that proposal has waited out `PIN_ACTIVATION_DELAY`.
    function activateCapsDisabled() external {
        uint64 readyAt = capsDisableReadyAt;
        if (readyAt == 0) revert NoPendingCapsDisable();
        if (block.timestamp < readyAt) revert CapsDisableTooEarly(readyAt);
        capsDisableReadyAt = 0;
        capsEnforced = false;
        emit CapsEnforcedSet(false);
    }

    /// @notice Drop the waiting proposal to turn the caps off. Owner only.
    function cancelPendingCapsDisable() external onlyOwner {
        if (capsDisableReadyAt == 0) revert NoPendingCapsDisable();
        capsDisableReadyAt = 0;
        emit CapsDisableProposalCancelled();
    }

    /**
     * @notice Close the bootstrap window. Irreversible.
     * @dev After this, `setPin` only tightens and every addition or loosening waits 24 hours in
     *      the open. There is no function that opens the window again, and that is the whole
     *      value of the window: a router whose owner can reopen immediate pin adds has a 24
     *      hour delay exactly until the day someone wants it gone.
     */
    function finishBootstrap() external onlyOwner {
        if (!bootstrapOpen) revert BootstrapAlreadyFinished();
        bootstrapOpen = false;
        emit BootstrapFinished(msg.sender, block.timestamp);
    }

    /// @dev Every rule `setPin` and `proposePin` share, in one place, returning the pin those
    ///      two would write. Keeping the rules here is what lets activation be trustless: a
    ///      proposal cannot carry a shape the immediate door would have refused.
    function _validatePin(
        address target,
        bytes4 selector,
        bool allowed,
        bool allowedForDeposit,
        uint8 recipientWord,
        uint8 domainWord,
        bytes32 codeHash,
        bytes32 layoutHash,
        address spender
    ) private view returns (Pin memory) {
        if (target == address(0)) revert ZeroAddress();
        if (target == address(this)) revert SelfPinForbidden();
        if (selector == SELECTOR_TRANSFER || selector == SELECTOR_TRANSFER_FROM) {
            revert PinSelectorForbidden(selector);
        }
        if (selector == SELECTOR_APPROVE) {
            if (spender != target) revert PinRoleMismatch(target, selector, spender);
            if (
                recipientWord != NO_ARGUMENT_WORD || domainWord != NO_ARGUMENT_WORD
                    || layoutHash != bytes32(0)
            ) {
                revert PinArgumentWordsForbidden(target, selector);
            }
        } else if (spender != address(0)) {
            revert PinRoleMismatch(target, selector, spender);
        }
        if (recipientWord != NO_ARGUMENT_WORD && recipientWord > MAX_ARGUMENT_WORD) {
            revert ArgumentWordOutOfRange(recipientWord);
        }
        if (domainWord != NO_ARGUMENT_WORD && domainWord > MAX_ARGUMENT_WORD) {
            revert ArgumentWordOutOfRange(domainWord);
        }
        if (recipientWord != NO_ARGUMENT_WORD && recipientWord == domainWord) {
            revert DuplicateArgumentWord(recipientWord);
        }
        // A pin with an assertion and no argument word used to be refused here, because until
        // 2026-09-15 only `bridge` ever read `layoutHash` and the other two doors had nowhere
        // to put the list. `Call` carries one now, so such a pin is not a promise nobody
        // checks: `_checkPin` evaluates it on every door. What is still refused is the same
        // assertion on an `approve` pin, one rule above, because that selector's two words are
        // the router's own and the pin is keyed by the spender rather than by the target.

        return Pin({
            allowed: allowed,
            allowedForDeposit: allowedForDeposit,
            recipientWord: recipientWord,
            domainWord: domainWord,
            codeHash: codeHash,
            layoutHash: layoutHash,
            spender: spender
        });
    }

    /// @dev Writes one pin and says so. `allowed == false` deletes the entry, and the log still
    ///      carries the fields the caller passed, which is what it has always done.
    function _writePin(bytes32 key, address target, bytes4 selector, Pin memory pin) private {
        if (pin.allowed) pins[key] = pin;
        else delete pins[key];
        emit PinSet(
            key,
            target,
            selector,
            pin.allowed,
            pin.allowedForDeposit,
            pin.recipientWord,
            pin.domainWord,
            pin.codeHash,
            pin.layoutHash,
            pin.spender
        );
    }

    /**
     * @dev Whether writing `next` over the pin at `key` hands out permission the pin does not
     *      already have. That is the line between the immediate door and the 24 hour one.
     *
     *      Loosening, one field at a time. Turning a pin on that was off is the plain case.
     *      Opening the fee-free `deposit` door is the second. Setting `codeHash` to zero turns
     *      off the check that the code is the code that was reviewed, and moving it to a
     *      different non-zero hash authorises code no review has seen, so both wait; filling a
     *      zero in with a real hash is the opposite move and goes straight through. The three
     *      words that tell `bridge` how to read a call (`recipientWord`, `domainWord`,
     *      `layoutHash`) wait on any change at all, because a different word number is a
     *      different sentence about the same calldata rather than a smaller one. `spender` is
     *      pinned to `target` or to zero by the role rules above, so a change to it is a change
     *      of role and waits with the rest.
     *
     *      Everything else is immediate: removal, closing the deposit door, and adding a code
     *      hash where there was none. A delay on taking permission away would be a delay on the
     *      only move that stops a bad pin.
     */
    function _pinChangeLoosens(bytes32 key, Pin memory next) private view returns (bool) {
        if (!next.allowed) return false;
        Pin storage current = pins[key];
        if (!current.allowed) return true;
        if (next.allowedForDeposit && !current.allowedForDeposit) return true;
        if (next.codeHash != current.codeHash) {
            if (next.codeHash == bytes32(0) || current.codeHash != bytes32(0)) return true;
        }
        if (next.recipientWord != current.recipientWord) return true;
        if (next.domainWord != current.domainWord) return true;
        if (next.layoutHash != current.layoutHash) return true;
        if (next.spender != current.spender) return true;
        return false;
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

    /**
     * @notice Nominate the next owner. The role does not move until that address calls
     *         `acceptOwnership`.
     * @dev One step would mean a mistyped address ends the owner role forever: pins could
     *      never be added or removed and the router could never be unpaused. Zero cancels a
     *      nomination that has not been accepted yet, which is safe here precisely because
     *      nominating is not transferring.
     */
    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Take the owner role this address was nominated for. Still cannot move funds.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner || msg.sender == address(0)) revert NotPendingOwner();
        address previousOwner = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(previousOwner, msg.sender);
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
     *      5. Put every allowance the route granted back to 0.
     *      6. Enforce the minimum the user was shown.
     *      7. Sweep everything out.
     * @param entry Which door the caller came in through. `Entry.Deposit` charges nothing,
     *        so every pin the route uses then has to carry the deposit bit as well, and
     *        neither of the two doors this function serves may run a bridge pin.
     */
    function _route(
        Pull calldata pull,
        Call[] calldata calls,
        uint256 ratePpb,
        address referrer,
        uint32 referrerSharePpb,
        OutSpec calldata out,
        Entry entry
    ) private returns (uint256 amountOut) {
        if (paused) revert RouterPaused();
        if (out.recipient == address(0)) revert ZeroAddress();
        // Output "sent" to this contract is not sent, it is stranded: the balance check
        // passes, nothing reverts, and the next route sweeps it to whoever ran that one.
        if (out.recipient == address(this)) revert SelfRecipientForbidden();
        if (out.surplusSharePpb != 0) revert SurplusShareNotZero(out.surplusSharePpb);
        if (referrerSharePpb > MAX_REFERRER_PPB) revert ReferrerShareTooHigh(referrerSharePpb);
        if (pull.amount == 0) revert PullAmountZero();
        if (out.token == pull.token) revert SameTokenRoute(out.token);
        if (calls.length == 0) revert EmptyRoute();

        // `swap` and `deposit` carry no native fee budget, so their pull is the same two
        // lines it has always been and their route may attach native to any call it likes.
        uint256 pulled = _pull(pull, 0);
        (uint256 feeAmount, address paidReferrer) =
            _takeFee(pull.token, pulled, ratePpb, referrer, referrerSharePpb);

        uint256 outBefore = _selfBalance(out.token);
        _execute(calls, entry, type(uint256).max);
        amountOut = _selfBalance(out.token) - outBefore;

        _resetApprovals();

        if (amountOut < out.minAmount) revert InsufficientOutput(amountOut, out.minAmount);

        _sweep(pull.token, out.token, out.recipient);

        uint256 surplus = amountOut > out.baselineAmount ? amountOut - out.baselineAmount : 0;
        emit SurplusObserved(out.token, out.recipient, out.baselineAmount, amountOut, surplus);
        emit Routed(msg.sender, pull.token, pulled, out.token, amountOut, feeAmount, paidReferrer, surplus);
    }

    /**
     * @dev Takes the input from the caller and returns what actually arrived.
     *
     *      `nativeExtra` is the native a payable bridge call is allowed to spend on top of
     *      the input. `swap` and `deposit` pass 0, which is the rule this contract has always
     *      enforced: `msg.value` is either exactly the native input or exactly nothing. Only
     *      `bridge` passes a budget, and it passes the one its `BridgeSpec` announced, so a
     *      route can never bring in native the announcement did not name.
     */
    function _pull(Pull calldata pull, uint256 nativeExtra) private returns (uint256 received) {
        // The cap is read against the announced amount rather than against what arrives, so it
        // is decided before any balance moves and a fee on transfer token cannot buy room by
        // delivering less than it was asked for. A cap of 0 is "this token is not open", which
        // is why the default of every token this contract has never been told about is 0.
        if (capsEnforced) {
            uint256 cap = inputCaps[pull.token];
            if (pull.amount > cap) revert InputAboveCap(pull.token, pull.amount, cap);
        }
        if (pull.token == NATIVE) {
            uint256 expected = pull.amount + nativeExtra;
            if (msg.value != expected) revert NativeValueMismatch(expected, msg.value);
            return pull.amount;
        }
        if (msg.value != nativeExtra) revert NativeValueMismatch(nativeExtra, msg.value);

        uint256 startingBalance = _erc20BalanceOf(pull.token, address(this));
        _safeTransferFrom(pull.token, msg.sender, address(this), pull.amount);
        received = _erc20BalanceOf(pull.token, address(this)) - startingBalance;
        if (received == 0) revert PullAmountZero();
    }

    /// @dev Pays the fee out of the input token and returns the amount and the referrer that
    ///      was actually paid. Both parts round so that they can never exceed the fee. A
    ///      registered referrer whose share rounds down to nothing is not named, because the
    ///      event says "the address that was paid" and that address received nothing.
    function _takeFee(
        address token,
        uint256 amount,
        uint256 ratePpb,
        address referrer,
        uint32 referrerSharePpb
    ) private returns (uint256 feeAmount, address paidReferrer) {
        feeAmount = _capFee(token, _feeOf(amount, ratePpb));
        if (feeAmount == 0) return (0, address(0));

        uint256 referrerAmount;
        if (referrer != address(0) && referrers[referrer]) {
            referrerAmount = (feeAmount * referrerSharePpb) / PPB_DENOMINATOR;
            if (referrerAmount != 0) paidReferrer = referrer;
        }
        uint256 recipientAmount = feeAmount - referrerAmount;

        address recipient = feeRecipient;
        if (recipientAmount != 0) _send(token, recipient, recipientAmount);
        if (referrerAmount != 0) _send(token, paidReferrer, referrerAmount);
        emit FeePaid(token, feeAmount, recipient, recipientAmount, paidReferrer, referrerAmount);
    }

    /**
     * @dev Runs the route. Every step is checked before it is made, never after.
     *
     *      The position check is here rather than in `_checkPin` because this is the only
     *      frame that knows where in the route a call sits. A bridge pin is the one pin whose
     *      position matters: `bridge` reads the far-side recipient and the destination number
     *      out of the last call's calldata, so a bridge pin anywhere else would be a transfer
     *      out of this chain that nothing compared against the announcement, while the
     *      `Bridged` log still described the whole amount as having gone where the last call
     *      said. Refusing that shape is what makes the log's claim true rather than probable.
     *
     *      **Native leaves through the last call or not at all.** On the bridge path a call
     *      that carries `value` may only be the last one, and it may not carry more than
     *      `valueAllowance`. The first half is the rule that works: without it an earlier
     *      pinned call could spend the announced fee budget somewhere that is not the bridge,
     *      and security claim 7 would be true of ERC-20 routes and false of native ones. The
     *      ceiling is defence in depth, because `_pull` already bound the native this
     *      contract holds and `_sweep` already returns what is left; what it adds is a
     *      readable revert reason and a sentence that separates the input from the fee.
     *      `swap` and `deposit` pass `type(uint256).max` and are not narrowed at all.
     */
    function _execute(Call[] calldata calls, Entry entry, uint256 valueAllowance) private {
        uint256 length = calls.length;
        bool bridging = entry == Entry.Bridge;
        for (uint256 index = 0; index < length; ++index) {
            Call calldata item = calls[index];
            if (item.target == address(this)) revert SelfCallForbidden(index);
            if (item.data.length < 4) revert CallDataTooShort(index);

            bytes4 selector = bytes4(item.data[0:4]);
            if (selector == SELECTOR_APPROVE) {
                if (item.value != 0) revert ApproveValueForbidden(index);
                address spender = _checkApprove(index, item.target, item.data, item.layout, entry);
                _recordApproval(item.target, spender);
            } else {
                bool bridgePin = _checkPin(item.target, selector, entry, item.data, item.layout);
                if (bridgePin && index + 1 != length) {
                    revert BridgePinNotLast(index, item.target, selector);
                }
            }

            if (bridging && item.value != 0) {
                if (index + 1 != length) revert CallValueForbidden(index);
                if (item.value > valueAllowance) {
                    revert CallValueAboveBudget(index, item.value, valueAllowance);
                }
            }

            _call(index, item.target, item.value, item.data);
        }
    }

    /**
     * @dev One step of the route, with the return data copied into memory only when it failed.
     *
     *      `target.call(data)` in Solidity copies the whole return buffer even on success, and
     *      memory expansion is quadratic, so a pinned target that returns half a megabyte turned
     *      a 108k gas swap into a 3M gas one while still succeeding. Nothing reads that buffer on
     *      the success path. The failure path still copies it, because `CallFailed` carries the
     *      reason and a failed route reverts anyway, so the cost lands on a transaction that
     *      keeps none of its effects.
     */
    function _call(uint256 index, address target, uint256 value, bytes calldata data) private {
        bool ok;
        assembly ("memory-safe") {
            let input := mload(0x40)
            calldatacopy(input, data.offset, data.length)
            ok := call(gas(), target, value, input, data.length, 0, 0)
        }
        if (ok) return;
        bytes memory reason;
        assembly ("memory-safe") {
            let size := returndatasize()
            reason := mload(0x40)
            mstore(reason, size)
            returndatacopy(add(reason, 0x20), 0, size)
            mstore(0x40, add(add(reason, 0x20), and(add(size, 0x1f), not(0x1f))))
        }
        revert CallFailed(index, reason);
    }

    /**
     * @dev An `approve` is pinned by its spender, not by its target.
     *
     *      The target of an approve is the token, which is whatever the user happens to
     *      hold, so pinning it would mean reviewing every token in existence before anyone
     *      could trade it. The spender is the address that walks away with power over the
     *      allowance, and that is the address worth reviewing. `value` is forced to 0 on
     *      this path so an unreviewed target cannot be handed native along the way.
     *
     *      The target is not reviewed, but three things about it are still checked, because
     *      "we do not review the token" is not the same as "anything goes". It has to be a
     *      contract, so this entry point cannot be used as a machine for calling arbitrary
     *      addresses with an arbitrary 4 byte selector. The amount cannot be
     *      `type(uint256).max`, because an unlimited allowance is never what a route step
     *      needs. And the allowance is written down and set back to 0 before the entry point
     *      returns, so the leftover cannot outlive the transaction even when the token is
     *      neither the input nor the output and the final sweep therefore never touches it.
     *
     *      The whole 32 byte word is inspected, so an encoding with rubbish in the upper 12
     *      bytes fails closed. That is the same rule hook v3 applies to the same selector.
     * @return spender The pinned spender this approval points at.
     */
    function _checkApprove(
        uint256 index,
        address target,
        bytes calldata data,
        LayoutWord[] calldata layout,
        Entry entry
    ) private view returns (address spender) {
        if (data.length != APPROVE_CALLDATA_LENGTH) revert MalformedApprove(index);
        uint256 word = uint256(bytes32(data[4:36]));
        if (word > type(uint160).max) revert MalformedApprove(index);
        if (uint256(bytes32(data[36:68])) == type(uint256).max) revert UnboundedApprove(index);
        if (target.code.length == 0) revert ApproveTargetHasNoCode(index, target);
        spender = address(uint160(word));
        _checkPin(spender, SELECTOR_APPROVE, entry, data, layout);
    }

    /**
     * @dev Allowlist check: the pair exists, the address has code, the fee-free door was
     *      opened for it if that is the door being used, a bridge pin is only used through
     *      `bridge`, the role matches, and the code is the code that was reviewed unless the
     *      pin says the target is a proxy.
     *
     *      **Code has to be there.** `codeHash == bytes32(0)` turns off the check that the
     *      code is the code that was reviewed, which is the only thing a proxy's own hash
     *      could ever have told us. It was never meant to turn off the check that there is
     *      code at all. Without this line a pin on an address with no code made `bridge`
     *      "succeed" while moving nothing: the bridge path has no output minimum that could
     *      have noticed, so the caller paid the fee for a transaction that did nothing. A
     *      proxy that is later self-destructed lands in the same place.
     *
     *      **A pin that declares an argument word is a bridge pin.** The descriptor exists so
     *      `bridge` can read the far-side recipient and the destination number back out of
     *      the call's own calldata, and `swap` and `deposit` have no `BridgeSpec` to compare
     *      them with. Running such a pin through those doors therefore dropped the binding
     *      entirely, which is a route that sends the input to another chain with nothing
     *      checking where. The rule is a property of the pin rather than of the calldata, so
     *      it cannot be encoded around.
     * @return bridgePin Whether this pin declares an argument word, which its caller needs in
     *         order to refuse it anywhere but the last call of the route.
     */
    function _checkPin(
        address target,
        bytes4 selector,
        Entry entry,
        bytes calldata data,
        LayoutWord[] calldata layout
    ) private view returns (bool bridgePin) {
        Pin storage pin = pins[pinKey(target, selector)];
        if (!pin.allowed) revert TargetNotPinned(target, selector);
        if (target.code.length == 0) revert PinTargetHasNoCode(target, selector);

        // The bridge-only rule comes before the deposit bit because it is a property of the
        // pin rather than a permission on a door: a bridge pin is refused here even when the
        // owner also set `allowedForDeposit`, so opening that bit can never open this door.
        bridgePin = pin.recipientWord != NO_ARGUMENT_WORD || pin.domainWord != NO_ARGUMENT_WORD;
        if (bridgePin && entry != Entry.Bridge) revert PinIsBridgeOnly(target, selector);

        if (entry == Entry.Deposit && !pin.allowedForDeposit) revert PinNotAllowedForDeposit(target, selector);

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

        // The canonical-encoding assertion, for every pin that is not a bridge pin. A bridge
        // pin's list is checked in `_checkBridgeArguments` instead: that is the only frame that
        // holds `BridgeSpec.recipient`, and a bridge assertion can name words that must carry
        // it. Evaluating the same list twice would cost gas to reach the same verdict, so the
        // rule here is that a bridge call carries no list of its own at all.
        if (bridgePin) {
            if (layout.length != 0) revert PinLayoutForbidden(target, selector);
            return bridgePin;
        }
        _checkLayout(target, data, layout, pin.layoutHash, selector, address(0), false);
    }

    /**
     * @dev Checks that what `BridgeSpec` announces is what the bridge call carries.
     *
     *      The pin of the bridge call says which calldata word holds the far-side recipient
     *      and which holds the destination number. Both are read back out of the call the
     *      route is about to make and compared with the announcement, so the values in the
     *      `Bridged` log are claims this contract verified rather than labels a route
     *      assembler chose. A recipient word compares against the address left-padded into a
     *      32 byte word, which is how both `bytes32` and `address` arguments are encoded, so
     *      an encoding with anything in the upper 12 bytes fails closed.
     *
     *      This function only ever sees the last call, and what makes that enough for the
     *      whole route is `_execute`: a bridge pin used anywhere but the last call reverts
     *      `BridgePinNotLast`, so there is no earlier bridge call for this one to miss.
     *
     *      A bridge whose pin declares no recipient word must be called with
     *      `recipient == address(0)`. Announcing a recipient this contract cannot check
     *      would put an unverified address in the log, which is the thing the bridge path is
     *      trying not to do. The destination number has no such rule available, because 0 is
     *      a real CCTP domain (Ethereum) and cannot double as "none"; when a pin declares no
     *      domain word, that number stays an operator label and the pins for every bridge in
     *      `lib/router/cctp.ts` declare one.
     */
    function _checkBridgeArguments(uint256 index, Call calldata last, BridgeSpec calldata destination)
        private
        view
    {
        if (last.data.length < 4) revert CallDataTooShort(index);
        bytes4 selector = bytes4(last.data[0:4]);
        Pin storage pin = pins[pinKey(last.target, selector)];
        if (!pin.allowed) revert TargetNotPinned(last.target, selector);

        uint8 recipientWord = pin.recipientWord;
        uint8 domainWord = pin.domainWord;
        // The mirror of the rule `_execute` already holds. That rule says a bridge pin may only
        // be the last call; this one says the last call has to be a bridge pin. Without it the
        // two together only said "if there is a bridge pin it is last", and a route whose last
        // call was an ordinary pinned swap ran through here, emitted `Bridged` with an operator
        // chosen destination, and left its output in the router for the next caller to sweep.
        if (recipientWord == NO_ARGUMENT_WORD && domainWord == NO_ARGUMENT_WORD) {
            revert BridgePinRequired(last.target, selector);
        }
        // The same sentence `_route` says at `out.recipient`. The router has the same address on
        // every chain (`FD5`) and no function that moves a balance it is not already routing, so
        // a far side recipient of this contract is money minted into an address nobody can empty,
        // until the next route on that chain sweeps it to whoever ran it.
        if (destination.recipient == address(this)) revert SelfRecipientForbidden();

        // The canonical encoding assertion runs first. Every word number below is only the
        // argument the reviewer meant while the head offsets are the canonical ones, so a
        // recipient that matches a forged layout is not a recipient this contract verified.
        uint256 boundByLayout = _checkLayout(
            last.target,
            last.data,
            destination.layout,
            pin.layoutHash,
            selector,
            destination.recipient,
            true
        );

        if (recipientWord == NO_ARGUMENT_WORD) {
            // A `bytes` recipient is bound by the assertion list rather than by a word number,
            // because it takes two words (length and data) and a bridge can name more than one
            // of them. Either way something compared it, which is what the log needs.
            if (boundByLayout == 0) {
                if (destination.recipient != address(0)) {
                    revert BridgeRecipientUnverifiable(last.target, selector);
                }
            } else if (destination.recipient == address(0)) {
                revert ZeroAddress();
            }
        } else {
            if (destination.recipient == address(0)) revert ZeroAddress();
            uint256 announced = _argumentWord(last.data, recipientWord);
            if (announced != uint256(uint160(destination.recipient))) {
                revert BridgeRecipientMismatch(destination.recipient, announced);
            }
        }

        if (domainWord != NO_ARGUMENT_WORD) {
            uint256 announced = _argumentWord(last.data, domainWord);
            if (announced != destination.destinationDomainOrChainId) {
                revert BridgeDomainMismatch(destination.destinationDomainOrChainId, announced);
            }
        }
    }

    /**
     * @dev Checks one call's calldata against the assertion list its pin committed to.
     *
     *      Solidity's calldata decoder accepts any in-range offset, canonical or not. So for
     *      an entry point whose first argument is a dynamic tuple, a caller can point the head
     *      word at a forged tail and leave the words this contract reads holding the announced
     *      destination and recipient, while the target itself decodes entirely different ones.
     *      Reading words by number is only sound once the offsets are pinned down, and that is
     *      what this list does: the reviewer writes down which words must hold which values
     *      (the canonical offsets first), the pin stores the hash of that list, and the route
     *      hands the list over so every named word can be compared with the bytes it sends.
     *
     *      The hash rather than the list lives in the pin so that extending an assertion is a
     *      pin change rather than a contract change. This contract is immutable and its
     *      address comes from its code, so a new field in `Pin` would be a new address and a
     *      fresh `setRouterTrusted` on every chain.
     *
     *      A selector whose whole head is static and whose review bound no word at all carries
     *      `bytes32(0)`, and a route that hands such a pin a list is refused rather than
     *      quietly ignored: a list nothing compares is a claim nobody checked.
     *
     *      **This is not only for bridges.** Until 2026-09-15 it was, and the sentence that
     *      justified it was "the swap and deposit doors have nowhere to put a list". They do
     *      now: `Call` carries one. The pin that made the difference is Permit2's
     *      `approve(token, spender, amount, expiration)`, whose reviewed shape binds `spender`
     *      to one chain's Universal Router. That binding was real off chain and absent on it,
     *      so the allowlist said "Permit2's approve may be called" while the only thing that
     *      made it safe, the spender constant, lived in TypeScript. A constants-only list is
     *      exactly that sentence in a form the contract can hold.
     *
     *      `recipientFlagAllowed` is false everywhere but the bridge path. The flag says "this
     *      word must hold the recipient this route announced", and outside `BridgeSpec` there
     *      is no announced recipient, so a flagged entry is a claim this frame cannot evaluate.
     */
    function _checkLayout(
        address target,
        bytes calldata data,
        LayoutWord[] calldata layout,
        bytes32 expected,
        bytes4 selector,
        address recipient,
        bool recipientFlagAllowed
    ) private pure returns (uint256 recipientWords) {
        if (expected == bytes32(0)) {
            if (layout.length != 0) revert BridgeLayoutNotDeclared(target, selector);
            return 0;
        }
        if (layout.length == 0 || layout.length > MAX_LAYOUT_WORDS) {
            revert BridgeLayoutLengthInvalid(layout.length);
        }
        // Scoped so the hash is gone before the walk starts. Seven parameters plus the walk's
        // own locals is more than the legacy code generator can reach, which is also why the
        // loop lives in its own frame below.
        {
            bytes32 actual = keccak256(abi.encode(layout));
            if (actual != expected) revert BridgeLayoutHashMismatch(expected, actual);
        }
        bool lengthAsserted;
        (recipientWords, lengthAsserted) =
            _walkLayout(data, layout, recipient, recipientFlagAllowed);
        if (!lengthAsserted) revert BridgeLayoutLengthNotAsserted(target, selector);
    }

    /// @dev The per word comparison of an assertion whose hash already matched its pin. Split
    ///      out of `_checkLayout` for stack room, and it decides nothing `_checkLayout` would
    ///      not: the list is already fixed by the hash before this runs.
    function _walkLayout(
        bytes calldata data,
        LayoutWord[] calldata layout,
        address recipient,
        bool recipientFlagAllowed
    ) private pure returns (uint256 recipientWords, bool lengthAsserted) {
        uint256 announced = uint256(uint160(recipient)) << 96;
        for (uint256 index = 0; index < layout.length; ++index) {
            uint8 word = layout[index].word;
            uint256 value = layout[index].value;
            if (word == LAYOUT_LENGTH_WORD) {
                if (lengthAsserted) revert DuplicateArgumentWord(word);
                lengthAsserted = true;
                if (data.length != value) {
                    revert BridgeCallDataLengthMismatch(value, data.length);
                }
                continue;
            }
            if (word >= LAYOUT_RECIPIENT_FLAG) {
                if (!recipientFlagAllowed) revert LayoutRecipientFlagForbidden(word);
                if (value != 0) revert BridgeLayoutRecipientEntryInvalid(word);
                word &= LAYOUT_RECIPIENT_FLAG - 1;
                uint256 carried = _argumentWord(data, word);
                if (carried != announced) revert BridgeLayoutWordMismatch(word, announced, carried);
                unchecked {
                    ++recipientWords;
                }
                continue;
            }
            uint256 got = _argumentWord(data, word);
            if (got != value) revert BridgeLayoutWordMismatch(word, value, got);
        }
    }

    /// @dev One 32 byte argument word of a call, counted from 0 after the 4 byte selector.
    function _argumentWord(bytes calldata data, uint8 wordIndex) private pure returns (uint256) {
        uint256 start = 4 + (uint256(wordIndex) * 32);
        uint256 needed = start + 32;
        if (data.length < needed) revert BridgeArgumentMissing(needed, data.length);
        return uint256(bytes32(data[start:needed]));
    }

    /**
     * @dev Writes down one allowance the route just granted, so the route can undo it.
     *
     *      Transient storage rather than memory because the record has to survive the
     *      external call that consumes it and disappear at the end of the transaction. The
     *      count lives in `APPROVAL_LOG_SLOT` and each pair takes the two slots above it,
     *      so a route with n approvals uses 2n + 1 transient slots and nothing persistent.
     */
    function _recordApproval(address token, address spender) private {
        bytes32 countSlot = APPROVAL_LOG_SLOT;
        uint256 count;
        assembly ("memory-safe") {
            count := tload(countSlot)
        }
        bytes32 pairSlot = bytes32(uint256(countSlot) + 1 + (count * 2));
        assembly ("memory-safe") {
            tstore(pairSlot, token)
            tstore(add(pairSlot, 1), spender)
            tstore(countSlot, add(count, 1))
        }
    }

    /**
     * @dev Sets every allowance this route granted back to 0 and clears the log.
     *
     *      This is what makes "no allowance survives a route" a property of the contract
     *      rather than of the route. The final sweep only moves the input token, the output
     *      token and native, so before v1.1 an allowance on any other token stayed behind
     *      with no owner power able to reach it. A token whose `approve` refuses to write a
     *      zero makes the whole route revert, which is the right failure: the route asked
     *      for an allowance it cannot give back.
     */
    function _resetApprovals() private {
        bytes32 countSlot = APPROVAL_LOG_SLOT;
        uint256 count;
        assembly ("memory-safe") {
            count := tload(countSlot)
        }
        for (uint256 index = 0; index < count; ++index) {
            bytes32 pairSlot = bytes32(uint256(countSlot) + 1 + (index * 2));
            uint256 tokenWord;
            uint256 spenderWord;
            assembly ("memory-safe") {
                tokenWord := tload(pairSlot)
                spenderWord := tload(add(pairSlot, 1))
            }
            address token = address(uint160(tokenWord));
            address spender = address(uint160(spenderWord));
            (bool ok, bytes memory data) =
                token.call(abi.encodeWithSelector(SELECTOR_APPROVE, spender, uint256(0)));
            if (!_transferSucceeded(ok, data)) revert ApprovalResetFailed(token, spender);
        }
        assembly ("memory-safe") {
            tstore(countSlot, 0)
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
     *      What such a token cannot do any more is stay reachable: `_resetApprovals` runs
     *      before this and takes the allowance with it.
     *
     *      **Nothing may arrive after the last line.** `_sendNative` forwards all gas, so the
     *      caller's own `receive()` runs inside that transfer, and `receive()` still accepts
     *      native because the reentrancy flag is set until this function returns. A contract
     *      caller could therefore push ETH back into the router after the sweep had already
     *      measured the balance, and it would sit here with no owner power able to move it.
     *      Reverting is the right answer rather than stranding it: the only way to reach this
     *      line is for the caller to have sent the router native it did not ask for, which is
     *      a bug in the caller, and "the router holds nothing between transactions" stays true
     *      by construction rather than by the caller's good behaviour.
     */
    function _sweep(address tokenIn, address tokenOut, address recipient) private {
        uint256 outBalance = _selfBalance(tokenOut);
        if (outBalance != 0) _send(tokenOut, recipient, outBalance);

        uint256 inBalance = _selfBalance(tokenIn);
        if (inBalance != 0) _send(tokenIn, msg.sender, inBalance);

        uint256 nativeLeft = address(this).balance;
        if (nativeLeft != 0) {
            _sendNative(msg.sender, nativeLeft);
            uint256 residue = address(this).balance;
            if (residue != 0) revert NativeResidue(residue);
        }
    }

    // -- Fee levels ----------------------------------------------------------

    /// @dev Which rate slot a pair falls in: the worse of its two classes.
    function _pairSlot(address tokenIn, address tokenOut) private view returns (uint256) {
        TokenClass classIn = tokenClass[tokenIn];
        TokenClass classOut = tokenClass[tokenOut];
        TokenClass worse = classIn <= classOut ? classIn : classOut;
        if (worse == TokenClass.Stable) return RATE_SLOT_STABLE;
        if (worse == TokenClass.Major) return RATE_SLOT_MAJOR;
        return RATE_SLOT_OTHER;
    }

    /// @dev The owner's base rate for one slot.
    function _baseRatePpb(uint256 slot) private view returns (uint32) {
        if (slot == RATE_SLOT_STABLE) return stableFeePpb;
        if (slot == RATE_SLOT_MAJOR) return majorFeePpb;
        if (slot == RATE_SLOT_OTHER) return otherFeePpb;
        return bridgeFeePpb;
    }

    /// @dev `min(base, proven)` when the proof is valid, `base` otherwise. The proof is only
    ///      checked when it would lower the floor, which gives the same answer for less gas.
    function _floorPpb(address account, uint256 slot, LevelProof calldata level)
        private
        view
        returns (uint32 floorPpb)
    {
        floorPpb = _baseRatePpb(slot);
        uint32 proven = level.rates[slot];
        if (proven < floorPpb && levelProofValid(account, level)) floorPpb = proven;
    }

    /**
     * @dev Walks a Merkle proof from `leaf` and returns the root it reaches. Sorted pair
     *      hashing, the same function as OpenZeppelin Contracts 5.6.1
     *      `MerkleProof.processProofCalldata` with `Hashes.commutativeKeccak256`, written out
     *      here because this repository carries no OpenZeppelin dependency for the router and a
     *      flattened vendor file for twelve lines would be the larger review surface.
     *      `scripts/fee-level-root.mjs` builds trees with the same rule (StandardMerkleTree's
     *      layout), and `contracts/test/RouterFeeLevels.t.sol` replays a vector it wrote.
     */
    function _processProof(bytes32[] calldata proof, bytes32 leaf) private pure returns (bytes32 computed) {
        computed = leaf;
        uint256 length = proof.length;
        for (uint256 index = 0; index < length; ++index) {
            bytes32 sibling = proof[index];
            assembly ("memory-safe") {
                switch lt(computed, sibling)
                case 1 {
                    mstore(0x00, computed)
                    mstore(0x20, sibling)
                }
                default {
                    mstore(0x00, sibling)
                    mstore(0x20, computed)
                }
                computed := keccak256(0x00, 0x40)
            }
        }
    }

    // -- Arithmetic and balances ---------------------------------------------

    /**
     * @dev Rounds up, so a dust sized trade still pays something rather than nothing.
     *      `ratePpb` is at most `MAX_FEE_PPB`, far below the denominator, so the result is
     *      always at most `amount`.
     *
     *      Written as a split rather than as `amount * ratePpb` because the product overflows
     *      for a large enough `amount`, and `_pull` measures what actually arrived rather than
     *      what the caller asked for: a token that mints on transfer, or simply one with a
     *      supply above `2^256 / 1e9`, could deliver an amount whose product reverts. The
     *      reverted transaction is not a loss, but it is a route that fails for a reason the
     *      caller cannot read, and the split has no such number in it. The quotient term is
     *      exact, the remainder term is at most `(1e9 - 1) * 1e9` before its own division, and
     *      the two together are the same ceiling the one line version computed.
     */
    function _feeOf(uint256 amount, uint256 ratePpb) private pure returns (uint256) {
        if (ratePpb == 0) return 0;
        return (amount / PPB_DENOMINATOR) * ratePpb
            + ((amount % PPB_DENOMINATOR) * ratePpb + PPB_DENOMINATOR - 1) / PPB_DENOMINATOR;
    }

    /// @dev The per token fee ceiling, applied after rounding. A cap of 0 is no cap, which is
    ///      every token the owner has not opened. The referrer's share is taken out of the
    ///      capped number, so the two parts still cannot exceed what the user actually paid.
    function _capFee(address token, uint256 feeAmount) private view returns (uint256) {
        uint256 cap = feeCapByToken[token];
        if (cap != 0 && feeAmount > cap) return cap;
        return feeAmount;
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

    /// @dev The ABI decoder validates a `bool` and reverts with **zero bytes** when the word is
    ///      neither 0 nor 1, which is a real token behaviour and which threw away the named error
    ///      the three lines above it exist to produce. Reading the word directly keeps
    ///      `TransferFailed` / `TransferFromFailed` reachable, so a dirty return is told apart
    ///      from out of gas and from a pinned target's bare `revert()`.
    function _transferSucceeded(bool ok, bytes memory data) private pure returns (bool) {
        if (!ok) return false;
        if (data.length == 0) return true;
        if (data.length < 32) return false;
        uint256 word;
        assembly ("memory-safe") {
            word := mload(add(data, 0x20))
        }
        return word == 1;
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
