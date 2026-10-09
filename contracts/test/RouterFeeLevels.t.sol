// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellRouterV13} from "../DeSpellRouterV13.sol";
import {RouterTestBase} from "./DeSpellRouter.t.sol";
import {MockERC20} from "./MockERC20.sol";
import {MockRouterDex, MockRouterVault, MockTokenMessenger} from "./RouterMocks.sol";

/**
 * @notice Router v1.3 (`FEE-04`): owner-set base rates and the fee level Merkle root.
 * @dev v1.3 is v1.2 with two changes, so this file tests those two changes and replays the
 *      v1.2 fee properties against the new rate source. Everything else (pins, caps, layout,
 *      bootstrap, guardian) is the same code and stays covered by the v1.2 suites.
 *
 *      Rates used below are the `G45` proposal: `L0` = 100,000 / 500,000 / 1,500,000 / 100,000
 *      ppb, and `L1` = 80,000 / 400,000 / 1,200,000 / 80,000 ppb.
 */
abstract contract RouterV13Fixture is RouterTestBase {
    DeSpellRouterV13 internal router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;
    MockRouterDex internal dex;
    MockRouterVault internal vault;
    MockTokenMessenger internal messenger;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GUARDIAN = address(0x6A6D);
    address internal constant FEE_RECIPIENT = address(0xFEE5);
    address internal constant REFERRER = address(0xBEEF);
    address internal constant USER = address(0xB0B);
    address internal constant OTHER_USER = address(0xA11);
    address internal constant THIRD_USER = address(0xC40);
    address internal constant RECIPIENT = address(0xCAFE);

    uint256 internal constant PPB = 1_000_000_000;
    uint32 internal constant DESTINATION_DOMAIN = 6;
    uint8 internal constant CCTP_DOMAIN_WORD = 1;
    uint8 internal constant CCTP_RECIPIENT_WORD = 2;

    uint32 internal constant L0_STABLE = 100_000;
    uint32 internal constant L0_MAJOR = 500_000;
    uint32 internal constant L0_OTHER = 1_500_000;
    uint32 internal constant L0_BRIDGE = 100_000;

    uint32 internal constant L1_STABLE = 80_000;
    uint32 internal constant L1_MAJOR = 400_000;
    uint32 internal constant L1_OTHER = 1_200_000;
    uint32 internal constant L1_BRIDGE = 80_000;

    function _deployFixture() internal {
        router = new DeSpellRouterV13(OWNER, FEE_RECIPIENT, GUARDIAN);
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        dex = new MockRouterDex();
        vault = new MockRouterVault(address(tokenIn));
        messenger = new MockTokenMessenger();

        vm.startPrank(OWNER);
        router.setPin(
            address(dex), MockRouterDex.swap.selector, true, false, NO_WORD, NO_WORD, address(dex).codehash, bytes32(0), address(0)
        );
        router.setPin(
            address(dex), APPROVE_SELECTOR, true, false, NO_WORD, NO_WORD, address(dex).codehash, bytes32(0), address(dex)
        );
        router.setPin(
            address(vault), MockRouterVault.deposit.selector, true, true, NO_WORD, NO_WORD, address(vault).codehash, bytes32(0), address(0)
        );
        router.setPin(
            address(vault), APPROVE_SELECTOR, true, true, NO_WORD, NO_WORD, address(vault).codehash, bytes32(0), address(vault)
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
            address(messenger), APPROVE_SELECTOR, true, false, NO_WORD, NO_WORD, address(messenger).codehash, bytes32(0), address(messenger)
        );
        router.setReferrer(REFERRER, true);
        router.setInputCap(address(tokenIn), type(uint256).max);
        router.setInputCap(address(tokenOut), type(uint256).max);
        vm.stopPrank();

        tokenOut.mint(address(dex), 1e45);
    }

    function _setL0() internal {
        vm.prank(OWNER);
        router.setFeeRates(L0_STABLE, L0_MAJOR, L0_OTHER, L0_BRIDGE);
    }

    // -- level trees ---------------------------------------------------------

    function _rates(uint32 stable, uint32 major, uint32 other, uint32 bridgeRate)
        internal
        pure
        returns (uint32[4] memory rates)
    {
        rates[0] = stable;
        rates[1] = major;
        rates[2] = other;
        rates[3] = bridgeRate;
    }

    function _l1() internal pure returns (uint32[4] memory) {
        return _rates(L1_STABLE, L1_MAJOR, L1_OTHER, L1_BRIDGE);
    }

    /// @dev The leaf exactly as the contract and `scripts/fee-level-root.mjs` build it, for a
    ///      chosen chain and router, so a test can build a leaf for the wrong one on purpose.
    function _leafFor(address account, uint32[4] memory rates, uint256 chainId, address routerAddress)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(
                keccak256(abi.encode(account, rates[0], rates[1], rates[2], rates[3], chainId, routerAddress))
            )
        );
    }

    function _leaf(address account, uint32[4] memory rates) internal view returns (bytes32) {
        return _leafFor(account, rates, block.chainid, address(router));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev A two leaf tree: `account` with `rates`, plus a filler leaf. Returns the root and
    ///      the proof for `account`.
    function _twoLeafTree(bytes32 leaf) internal pure returns (bytes32 root, bytes32[] memory proof) {
        bytes32 filler = keccak256("filler leaf");
        proof = new bytes32[](1);
        proof[0] = filler;
        root = _hashPair(leaf, filler);
    }

    /// @dev Publishes a root for `account` at `rates`, valid for 8 days, and returns the proof.
    function _publish(address account, uint32[4] memory rates)
        internal
        returns (DeSpellRouterV13.LevelProof memory level)
    {
        (bytes32 root, bytes32[] memory proof) = _twoLeafTree(_leaf(account, rates));
        vm.prank(OWNER);
        router.setLevelRoot(root, uint64(block.timestamp + 8 days));
        level = DeSpellRouterV13.LevelProof({rates: rates, proof: proof});
    }

    function _noLevel() internal pure returns (DeSpellRouterV13.LevelProof memory level) {
        level.proof = new bytes32[](0);
    }

    // -- route builders ------------------------------------------------------

    function _approveAndSwap(uint256 amountIn) internal view returns (DeSpellRouterV13.Call[] memory calls) {
        calls = new DeSpellRouterV13.Call[](2);
        calls[0] = DeSpellRouterV13.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amountIn),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        calls[1] = DeSpellRouterV13.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.swap.selector, address(tokenIn), amountIn, address(tokenOut)),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
    }

    function _approveAndBurn(uint256 amount) internal view returns (DeSpellRouterV13.Call[] memory calls) {
        calls = new DeSpellRouterV13.Call[](2);
        calls[0] = DeSpellRouterV13.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amount),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        calls[1] = DeSpellRouterV13.Call({
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (amount, DESTINATION_DOMAIN, bytes32(uint256(uint160(RECIPIENT))), address(tokenIn), bytes32(0), 0, 2000)
            ),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
    }

    function _approveAndDeposit(uint256 amount) internal view returns (DeSpellRouterV13.Call[] memory calls) {
        calls = new DeSpellRouterV13.Call[](2);
        calls[0] = DeSpellRouterV13.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(vault), amount),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        calls[1] = DeSpellRouterV13.Call({
            target: address(vault),
            value: 0,
            data: abi.encodeWithSelector(MockRouterVault.deposit.selector, amount, address(router)),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
    }

    function _bridgeSpec() internal view returns (DeSpellRouterV13.BridgeSpec memory) {
        return DeSpellRouterV13.BridgeSpec({
            destinationDomainOrChainId: DESTINATION_DOMAIN,
            bridgeTarget: address(messenger),
            recipient: RECIPIENT,
            nativeFeeBudget: 0,
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
    }

    function _fee(uint32 ratePpb, address referrer, uint32 sharePpb)
        internal
        pure
        returns (DeSpellRouterV13.FeeSpec memory)
    {
        return DeSpellRouterV13.FeeSpec({ratePpb: ratePpb, referrer: referrer, referrerSharePpb: sharePpb});
    }

    function _out(address token, uint256 minAmount) internal pure returns (DeSpellRouterV13.OutSpec memory) {
        return DeSpellRouterV13.OutSpec({
            token: token, recipient: RECIPIENT, minAmount: minAmount, baselineAmount: minAmount, surplusSharePpb: 0
        });
    }

    function _pull(address token, uint256 amount) internal pure returns (DeSpellRouterV13.Pull memory) {
        return DeSpellRouterV13.Pull({token: token, amount: amount});
    }

    function _ceilFee(uint256 amount, uint256 ratePpb) internal pure returns (uint256) {
        if (ratePpb == 0) return 0;
        return (amount / PPB) * ratePpb + ((amount % PPB) * ratePpb + PPB - 1) / PPB;
    }

    /// @dev Swaps `amount` of `tokenIn` as `caller` with `level` and returns the fee taken,
    ///      read as the fee recipient's and referrer's balance growth.
    function _swapAs(
        address caller,
        uint256 amount,
        uint32 requestedPpb,
        DeSpellRouterV13.LevelProof memory level
    ) internal returns (uint256 feeTaken) {
        uint256 before = tokenIn.balanceOf(FEE_RECIPIENT) + tokenIn.balanceOf(REFERRER);
        uint256 quoted = router.quoteSwapFee(caller, amount, requestedPpb, address(tokenIn), address(tokenOut), level);
        tokenIn.mint(caller, amount);
        vm.startPrank(caller);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(amount - quoted),
            _fee(requestedPpb, address(0), 0),
            _out(address(tokenOut), amount - quoted),
            level
        );
        vm.stopPrank();
        feeTaken = tokenIn.balanceOf(FEE_RECIPIENT) + tokenIn.balanceOf(REFERRER) - before;
        assertEq(feeTaken, quoted, "the quote and the charge disagree");
    }

    function _assertRouterEmpty() internal view {
        assertEq(tokenIn.balanceOf(address(router)), 0, "router keeps input token");
        assertEq(tokenOut.balanceOf(address(router)), 0, "router keeps output token");
        assertEq(vault.balanceOf(address(router)), 0, "router keeps vault shares");
        assertEq(address(router).balance, 0, "router keeps native");
    }
}

contract RouterFeeLevelsTest is RouterV13Fixture {
    function setUp() public {
        _deployFixture();
    }

    // -- base rates ----------------------------------------------------------

    function test_constructorRatesAreZero() public view {
        assertEq(router.VERSION(), "v1.3", "version");
        assertEq(router.stableFeePpb(), 0, "stable");
        assertEq(router.majorFeePpb(), 0, "major");
        assertEq(router.otherFeePpb(), 0, "other");
        assertEq(router.bridgeFeePpb(), 0, "bridge");
        assertEq(router.levelRoot(), bytes32(0), "no root");
        assertEq(router.levelValidUntil(), 0, "no expiry");
        assertEq(router.classRatePpb(address(tokenIn), address(tokenOut)), 0, "class rate");
    }

    function test_setFeeRatesOnlyOwner() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouterV13.NotOwner.selector);
        router.setFeeRates(1, 2, 3, 4);
        vm.prank(GUARDIAN);
        vm.expectRevert(DeSpellRouterV13.NotOwner.selector);
        router.setFeeRates(1, 2, 3, 4);
    }

    function test_setFeeRatesWritesAllFourAndEmits() public {
        vm.expectEmit(false, false, false, true, address(router));
        emit DeSpellRouterV13.FeeRatesSet(L0_STABLE, L0_MAJOR, L0_OTHER, L0_BRIDGE);
        _setL0();
        assertEq(router.stableFeePpb(), L0_STABLE, "stable");
        assertEq(router.majorFeePpb(), L0_MAJOR, "major");
        assertEq(router.otherFeePpb(), L0_OTHER, "other");
        assertEq(router.bridgeFeePpb(), L0_BRIDGE, "bridge");

        // Back to the beta stage: 0 is a legal value on every slot.
        vm.prank(OWNER);
        router.setFeeRates(0, 0, 0, 0);
        assertEq(router.otherFeePpb(), 0, "other back to zero");
    }

    function test_setFeeRatesRejectsAboveMax() public {
        uint32 max = router.MAX_FEE_PPB();
        vm.startPrank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouterV13.FeeRateTooHigh.selector, max + 1));
        router.setFeeRates(max + 1, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouterV13.FeeRateTooHigh.selector, max + 1));
        router.setFeeRates(0, max + 1, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouterV13.FeeRateTooHigh.selector, max + 1));
        router.setFeeRates(0, 0, max + 1, 0);
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouterV13.FeeRateTooHigh.selector, max + 1));
        router.setFeeRates(0, 0, 0, max + 1);
        router.setFeeRates(max, max, max, max);
        vm.stopPrank();
        assertEq(router.bridgeFeePpb(), max, "the ceiling itself is allowed");
    }

    function test_classRateFollowsOwnerRates() public {
        _setL0();
        MockERC20 usdc = new MockERC20();
        MockERC20 weth = new MockERC20();
        vm.startPrank(OWNER);
        router.setTokenClass(address(usdc), DeSpellRouterV13.TokenClass.Stable);
        router.setTokenClass(address(tokenIn), DeSpellRouterV13.TokenClass.Stable);
        router.setTokenClass(address(weth), DeSpellRouterV13.TokenClass.Major);
        vm.stopPrank();
        assertEq(router.classRatePpb(address(tokenIn), address(usdc)), L0_STABLE, "stable pair");
        assertEq(router.classRatePpb(address(tokenIn), address(weth)), L0_MAJOR, "major takes the worse class");
        assertEq(router.classRatePpb(address(weth), address(tokenOut)), L0_OTHER, "unclassified is other");
    }

    function test_zeroRateChargesNothing() public {
        uint256 amount = 1_000e18;
        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 out = router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(amount),
            _fee(0, REFERRER, 500_000_000),
            _out(address(tokenOut), amount),
            _noLevel()
        );
        vm.stopPrank();
        assertEq(out, amount, "the whole input was routed");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "no fee");
        assertEq(tokenIn.balanceOf(REFERRER), 0, "no referrer share of nothing");
        _assertRouterEmpty();
    }

    // -- the level proof -----------------------------------------------------

    function test_noProofUsesBase() public {
        _setL0();
        _publish(USER, _l1());
        uint256 fee = _swapAs(USER, 1_000e18, 0, _noLevel());
        assertEq(fee, _ceilFee(1_000e18, L0_OTHER), "base other rate");
        _assertRouterEmpty();
    }

    function test_validProofLowersFloor() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        assertTrue(router.levelProofValid(USER, level), "proof valid");
        uint256 fee = _swapAs(USER, 1_000e18, 0, level);
        assertEq(fee, _ceilFee(1_000e18, L1_OTHER), "L1 other rate");
        assertEq(fee, 1.2e18, "0.12 percent of 1,000e18");
        _assertRouterEmpty();
    }

    function test_proofCannotRaiseAboveBase() public {
        _setL0();
        // A leaf that claims a rate above the base on every class. The proof is valid, and the
        // floor is still the base: min(base, proven).
        uint32[4] memory high = _rates(9_000_000, 9_000_000, 9_000_000, 9_000_000);
        DeSpellRouterV13.LevelProof memory level = _publish(USER, high);
        assertTrue(router.levelProofValid(USER, level), "proof valid");
        assertEq(
            router.effectiveSwapRatePpb(USER, 0, address(tokenIn), address(tokenOut), level), L0_OTHER, "swap floor"
        );
        assertEq(router.effectiveBridgeRatePpb(USER, 0, level), L0_BRIDGE, "bridge floor");

        // And at the beta stage a proof cannot make a free route paid.
        vm.prank(OWNER);
        router.setFeeRates(0, 0, 0, 0);
        assertEq(router.effectiveSwapRatePpb(USER, 0, address(tokenIn), address(tokenOut), level), 0, "beta stays 0");
    }

    function test_wrongProofUsesBase() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());

        // Rates edited after the root was built.
        DeSpellRouterV13.LevelProof memory edited = level;
        edited.rates = _rates(0, 0, 0, 0);
        assertFalse(router.levelProofValid(USER, edited), "edited rates");
        assertEq(router.effectiveSwapRatePpb(USER, 0, address(tokenIn), address(tokenOut), edited), L0_OTHER, "base");

        // A wrong sibling.
        DeSpellRouterV13.LevelProof memory forged =
            DeSpellRouterV13.LevelProof({rates: _l1(), proof: new bytes32[](1)});
        forged.proof[0] = keccak256("not the sibling");
        assertFalse(router.levelProofValid(USER, forged), "forged sibling");
        uint256 fee = _swapAs(USER, 1_000e18, 0, forged);
        assertEq(fee, _ceilFee(1_000e18, L0_OTHER), "a forged proof pays the base");
    }

    function test_expiredRootUsesBase() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        uint256 validUntil = router.levelValidUntil();

        vm.warp(validUntil);
        assertTrue(router.levelProofValid(USER, level), "valid through validUntil inclusive");

        vm.warp(validUntil + 1);
        assertFalse(router.levelProofValid(USER, level), "expired one second later");
        uint256 fee = _swapAs(USER, 1_000e18, 0, level);
        assertEq(fee, _ceilFee(1_000e18, L0_OTHER), "expired root pays the base");
    }

    function test_zeroRootDisablesLevels() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        vm.prank(OWNER);
        router.setLevelRoot(bytes32(0), type(uint64).max);
        assertFalse(router.levelProofValid(USER, level), "no root, no level");
    }

    function test_proofForOtherSenderFails() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        assertFalse(router.levelProofValid(OTHER_USER, level), "USER's proof for another account");
        uint256 fee = _swapAs(OTHER_USER, 1_000e18, 0, level);
        assertEq(fee, _ceilFee(1_000e18, L0_OTHER), "someone else's proof pays the base");
    }

    function test_proofForOtherChainFails() public {
        _setL0();
        uint32[4] memory rates = _l1();
        (bytes32 root, bytes32[] memory proof) = _twoLeafTree(_leafFor(USER, rates, 8453, address(router)));
        vm.prank(OWNER);
        router.setLevelRoot(root, uint64(block.timestamp + 8 days));
        DeSpellRouterV13.LevelProof memory level = DeSpellRouterV13.LevelProof({rates: rates, proof: proof});
        assertFalse(router.levelProofValid(USER, level), "a Base leaf on this chain");
        vm.chainId(8453);
        assertTrue(router.levelProofValid(USER, level), "the same leaf on Base");
    }

    function test_proofForOtherRouterFails() public {
        _setL0();
        DeSpellRouterV13 other = new DeSpellRouterV13(OWNER, FEE_RECIPIENT, GUARDIAN);
        uint32[4] memory rates = _l1();
        (bytes32 root, bytes32[] memory proof) = _twoLeafTree(_leafFor(USER, rates, block.chainid, address(other)));
        vm.prank(OWNER);
        router.setLevelRoot(root, uint64(block.timestamp + 8 days));
        vm.prank(OWNER);
        other.setLevelRoot(root, uint64(block.timestamp + 8 days));
        DeSpellRouterV13.LevelProof memory level = DeSpellRouterV13.LevelProof({rates: rates, proof: proof});
        assertFalse(router.levelProofValid(USER, level), "a leaf for another router");
        assertTrue(other.levelProofValid(USER, level), "valid on the router it names");
    }

    function test_requestedRateAboveFloorStillCharged() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        uint256 fee = _swapAs(USER, 1_000e18, 3_000_000, level);
        assertEq(fee, _ceilFee(1_000e18, 3_000_000), "the caller may pay more than the floor");
        vm.expectRevert(abi.encodeWithSelector(DeSpellRouterV13.FeeRateTooHigh.selector, uint32(10_000_001)));
        router.effectiveSwapRatePpb(USER, 10_000_001, address(tokenIn), address(tokenOut), level);
    }

    function test_ethereumMainnetStillChargesNothing() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        vm.chainId(1);
        assertEq(router.effectiveSwapRatePpb(USER, router.MAX_FEE_PPB(), address(tokenIn), address(tokenOut), level), 0, "swap");
        assertEq(router.effectiveBridgeRatePpb(USER, router.MAX_FEE_PPB(), level), 0, "bridge");
    }

    function test_bridgeUsesBridgeRateAndProof() public {
        _setL0();
        uint256 amount = 1_000e18;

        // Without a proof: the base bridge rate.
        uint256 fee = router.quoteBridgeFee(USER, amount, 0, address(tokenIn), _noLevel());
        assertEq(fee, _ceilFee(amount, L0_BRIDGE), "base bridge quote");

        // With a proof: the proven bridge rate, charged on chain.
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        fee = router.quoteBridgeFee(USER, amount, 0, address(tokenIn), level);
        assertEq(fee, _ceilFee(amount, L1_BRIDGE), "L1 bridge quote");

        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 bridged = router.bridge(
            _pull(address(tokenIn), amount), _approveAndBurn(amount - fee), _fee(0, address(0), 0), _bridgeSpec(), level
        );
        vm.stopPrank();
        assertEq(bridged, amount - fee, "bridged amount");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee, "L1 bridge fee arrived");
        assertEq(messenger.burned(), amount - fee, "messenger took the rest");
        _assertRouterEmpty();
    }

    function test_depositStaysFeeFree() public {
        _setL0();
        // A live level changes nothing here: `deposit` takes no level and no fee at any base rate.
        _publish(USER, _l1());
        uint256 amount = 1_000e18;
        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        uint256 shares =
            router.deposit(_pull(address(tokenIn), amount), _approveAndDeposit(amount), _out(address(vault), amount));
        vm.stopPrank();
        assertEq(shares, amount, "every unit deposited");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), 0, "no fee on deposit");
        _assertRouterEmpty();
    }

    function test_setLevelRootOnlyOwner() public {
        vm.prank(USER);
        vm.expectRevert(DeSpellRouterV13.NotOwner.selector);
        router.setLevelRoot(bytes32(uint256(1)), 1);
        vm.prank(GUARDIAN);
        vm.expectRevert(DeSpellRouterV13.NotOwner.selector);
        router.setLevelRoot(bytes32(uint256(1)), 1);

        vm.expectEmit(true, false, false, true, address(router));
        emit DeSpellRouterV13.LevelRootSet(bytes32(uint256(7)), 99);
        vm.prank(OWNER);
        router.setLevelRoot(bytes32(uint256(7)), 99);
        assertEq(router.levelRoot(), bytes32(uint256(7)), "root");
        assertEq(router.levelValidUntil(), 99, "validUntil");
    }

    function test_referrerSplitUnchangedUnderLevel() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        uint256 amount = 1_000e18;
        uint256 fee = _ceilFee(amount, L1_OTHER);
        tokenIn.mint(USER, amount);
        vm.startPrank(USER);
        tokenIn.approve(address(router), amount);
        router.swap(
            _pull(address(tokenIn), amount),
            _approveAndSwap(amount - fee),
            _fee(0, REFERRER, 500_000_000),
            _out(address(tokenOut), amount - fee),
            level
        );
        vm.stopPrank();
        uint256 referrerShare = (fee * 500_000_000) / PPB;
        assertEq(tokenIn.balanceOf(REFERRER), referrerShare, "referrer takes half of the levelled fee");
        assertEq(tokenIn.balanceOf(FEE_RECIPIENT), fee - referrerShare, "recipient takes the rest");
    }

    function test_feeCapStillAppliesUnderLevel() public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        vm.prank(OWNER);
        router.setFeeCap(address(tokenIn), 5e17);
        assertEq(
            router.quoteSwapFee(USER, 1_000e18, 0, address(tokenIn), address(tokenOut), level), 5e17, "cap after level"
        );
    }

    /**
     * @notice The vector `scripts/fee-level-root.mjs` wrote for three accounts, replayed here.
     * @dev Generated with
     *      `--chain-id 31337 --router 0x5615dEB798BB3E4dFa0139dFa1b3D433Cc23b72f --as-of 2026-10-12`
     *      over USER (L1), OTHER_USER (L2) and THIRD_USER (L3). The router address is the first
     *      contract this test deploys, so the vector only holds while `_deployFixture` creates the
     *      router first; the first assertion says so if that ever changes. `tests/fee-level-root.test.ts`
     *      checks the same numbers on the script side.
     */
    function test_scriptVectorVerifies() public {
        assertEq(address(router), 0x5615dEB798BB3E4dFa0139dFa1b3D433Cc23b72f, "fixture router address moved");
        assertEq(block.chainid, 31337, "vector chain");
        bytes32 root = 0xbf14319996d8db28bcab6012cdc58d5c791346277da3850ea5f64ee7ff2dc15d;
        vm.warp(1791763200);
        vm.prank(OWNER);
        router.setLevelRoot(root, 1792454400);

        DeSpellRouterV13.LevelProof memory user =
            DeSpellRouterV13.LevelProof({rates: _l1(), proof: new bytes32[](1)});
        user.proof[0] = 0x92d772ce44fbcfeaef7b4535b1255d621296e16453881f4c6fb96c9998cb3e41;
        assertEq(_leaf(USER, _l1()), 0xe1564f663e62ef6611246ffac7414a89d09196d28cb6a21476dd5659dbf7c484, "USER leaf");
        assertTrue(router.levelProofValid(USER, user), "USER proof");

        DeSpellRouterV13.LevelProof memory other =
            DeSpellRouterV13.LevelProof({rates: _rates(60_000, 300_000, 900_000, 60_000), proof: new bytes32[](2)});
        other.proof[0] = 0x6aa908880fd6b1f0bad34d5a9d26382119e1b2f062344f2fd88a8fb9230c2488;
        other.proof[1] = 0xe1564f663e62ef6611246ffac7414a89d09196d28cb6a21476dd5659dbf7c484;
        assertTrue(router.levelProofValid(OTHER_USER, other), "OTHER_USER proof");

        DeSpellRouterV13.LevelProof memory third =
            DeSpellRouterV13.LevelProof({rates: _rates(40_000, 200_000, 600_000, 40_000), proof: new bytes32[](2)});
        third.proof[0] = 0x9b5ad337c4c183359358b15d82d7b63b12333d2e56ae4ddcf28b697786bf45d9;
        third.proof[1] = 0xe1564f663e62ef6611246ffac7414a89d09196d28cb6a21476dd5659dbf7c484;
        assertTrue(router.levelProofValid(THIRD_USER, third), "THIRD_USER proof");

        _setL0();
        uint256 fee = _swapAs(THIRD_USER, 1_000e18, 0, third);
        assertEq(fee, _ceilFee(1_000e18, 600_000), "L3 other rate from the script's tree");
        assertFalse(router.levelProofValid(USER, third), "THIRD_USER's proof for USER");
    }

    // -- bytecode ------------------------------------------------------------

    function test_runtimeCodeFitsAndHasNoDelegateCall() public view {
        bytes memory code = address(router).code;
        assertLe(code.length, 24_576, "EIP-170");
        _assertNoDelegateCall(code);
    }

    // -- fuzz ----------------------------------------------------------------

    /// @notice The floor is min(base, proven) with a valid proof and base without one, for
    ///         every pair of numbers, and a request above the floor always wins.
    function testFuzz_floorIsMinOfBaseAndProof(uint32 baseSeed, uint32 provenSeed, uint32 requestSeed, bool prove)
        public
    {
        uint32 max = router.MAX_FEE_PPB();
        uint32 base = uint32(bound(baseSeed, 0, max));
        uint32 proven = uint32(bound(provenSeed, 0, max));
        uint32 requested = uint32(bound(requestSeed, 0, max));
        vm.prank(OWNER);
        router.setFeeRates(base, base, base, base);
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _rates(proven, proven, proven, proven));
        if (!prove) level.proof[0] = bytes32(uint256(level.proof[0]) ^ 1);

        uint32 floorPpb = prove && proven < base ? proven : base;
        uint256 expected = requested < floorPpb ? floorPpb : requested;
        assertEq(router.effectiveSwapRatePpb(USER, requested, address(tokenIn), address(tokenOut), level), expected, "swap");
        assertEq(router.effectiveBridgeRatePpb(USER, requested, level), expected, "bridge");
        assertLe(expected, uint256(max), "never above the ceiling");
        if (requested == 0) assertLe(expected, uint256(base), "a proof never raises the floor");
    }

    function testFuzz_feeMatchesTheCeilingForEveryAmount(uint256 amount, uint32 rateSeed) public {
        _setL0();
        DeSpellRouterV13.LevelProof memory level = _publish(USER, _l1());
        uint32 requested = uint32(uint256(rateSeed) % (uint256(router.MAX_FEE_PPB()) + 1));
        uint256 effective = router.effectiveSwapRatePpb(USER, requested, address(tokenIn), address(tokenOut), level);
        uint256 fee = router.quoteSwapFee(USER, amount, requested, address(tokenIn), address(tokenOut), level);
        uint256 expected = _ceilFee(amount, effective);
        assertEq(fee, expected, "fee");
        assertLe(fee, amount, "the fee never exceeds the amount");
    }
}

/**
 * @notice Drives swaps and bridges with and without level proofs while the owner moves the base
 *         rates and the root underneath them.
 * @dev Every route computes, independently of the router, the floor the route must pay at least
 *      and the base rate a zero request may pay at most, and counts any route that breaks either.
 *      Like the v1.2 handler, every call is wrapped so the handler itself never reverts.
 */
contract RouterV13Handler is StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;
    uint256 internal constant PPB = 1_000_000_000;

    DeSpellRouterV13 internal immutable router;
    MockERC20 internal immutable tokenIn;
    MockERC20 internal immutable tokenOut;
    MockRouterDex internal immutable dex;
    MockTokenMessenger internal immutable messenger;
    address internal immutable recipient;
    address internal immutable referrer;

    bytes32 internal filler = keccak256("filler leaf");
    uint32[4] internal provenRates;

    uint256 public routed;
    uint256 public rejected;
    uint256 public feesPaid;
    uint256 public feeBelowFloor;
    uint256 public feeAboveBase;

    constructor(
        DeSpellRouterV13 router_,
        MockERC20 tokenIn_,
        MockERC20 tokenOut_,
        MockRouterDex dex_,
        MockTokenMessenger messenger_,
        address recipient_,
        address referrer_
    ) {
        router = router_;
        tokenIn = tokenIn_;
        tokenOut = tokenOut_;
        dex = dex_;
        messenger = messenger_;
        recipient = recipient_;
        referrer = referrer_;
    }

    /// @dev Targeted like every other function here, so a second call must be a no-op rather
    ///      than a revert (`fail_on_revert`).
    function acceptOwnership() external {
        if (router.pendingOwner() != address(this)) return;
        router.acceptOwnership();
    }

    function _leaf(uint32[4] memory rates) internal view returns (bytes32) {
        return keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(address(this), rates[0], rates[1], rates[2], rates[3], block.chainid, address(router))
                )
            )
        );
    }

    function _root(bytes32 leaf) internal view returns (bytes32) {
        return leaf < filler ? keccak256(abi.encode(leaf, filler)) : keccak256(abi.encode(filler, leaf));
    }

    function setRates(uint32 a, uint32 b, uint32 c, uint32 d) external {
        uint32 max = router.MAX_FEE_PPB();
        router.setFeeRates(uint32(bound(a, 0, max)), uint32(bound(b, 0, max)), uint32(bound(c, 0, max)), uint32(bound(d, 0, max)));
    }

    function publishLevel(uint32 a, uint32 b, uint32 c, uint32 d, uint32 lifetime) external {
        uint32 max = router.MAX_FEE_PPB();
        provenRates = [
            uint32(bound(a, 0, max)),
            uint32(bound(b, 0, max)),
            uint32(bound(c, 0, max)),
            uint32(bound(d, 0, max))
        ];
        router.setLevelRoot(_root(_leaf(provenRates)), uint64(block.timestamp + bound(lifetime, 0, 16 days)));
    }

    function passTime(uint32 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 0, 4 days));
    }

    function _level(bool prove) internal view returns (DeSpellRouterV13.LevelProof memory level) {
        level.rates = provenRates;
        level.proof = new bytes32[](1);
        level.proof[0] = prove ? filler : bytes32(uint256(filler) ^ 1);
    }

    function _proofLive(bool prove) internal view returns (bool) {
        return prove && router.levelRoot() == _root(_leaf(provenRates))
            && block.timestamp <= router.levelValidUntil();
    }

    function _ceil(uint256 amount, uint256 ratePpb) internal pure returns (uint256) {
        if (ratePpb == 0) return 0;
        return (amount / PPB) * ratePpb + ((amount % PPB) * ratePpb + PPB - 1) / PPB;
    }

    function _judge(uint256 amount, uint256 fee, uint32 requested, uint32 base, uint32 proven, bool live) internal {
        uint32 floorPpb = live && proven < base ? proven : base;
        uint256 expectedRate = requested < floorPpb ? floorPpb : requested;
        if (fee < _ceil(amount, expectedRate)) feeBelowFloor += 1;
        if (requested == 0 && fee > _ceil(amount, base)) feeAboveBase += 1;
    }

    function swap(uint96 amountSeed, uint32 rateSeed, bool prove, bool askZero) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 requested = askZero ? 0 : uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        DeSpellRouterV13.LevelProof memory level = _level(prove);
        bool live = _proofLive(prove);
        uint32 base = router.otherFeePpb();
        uint256 quoted = router.quoteSwapFee(address(this), amount, requested, address(tokenIn), address(tokenOut), level);

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);
        DeSpellRouterV13.Call[] memory calls = new DeSpellRouterV13.Call[](2);
        calls[0] = DeSpellRouterV13.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(dex), amount - quoted),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        calls[1] = DeSpellRouterV13.Call({
            target: address(dex),
            value: 0,
            data: abi.encodeWithSelector(MockRouterDex.swap.selector, address(tokenIn), amount - quoted, address(tokenOut)),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        uint256 before = tokenIn.balanceOf(router.feeRecipient()) + tokenIn.balanceOf(referrer);
        try router.swap(
            DeSpellRouterV13.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouterV13.FeeSpec({ratePpb: requested, referrer: referrer, referrerSharePpb: 250_000_000}),
            DeSpellRouterV13.OutSpec({
                token: address(tokenOut), recipient: recipient, minAmount: 0, baselineAmount: 0, surplusSharePpb: 0
            }),
            level
        ) {
            routed += 1;
            uint256 fee = tokenIn.balanceOf(router.feeRecipient()) + tokenIn.balanceOf(referrer) - before;
            feesPaid += fee;
            _judge(amount, fee, requested, base, provenRates[2], live);
        } catch {
            rejected += 1;
            tokenIn.approve(address(router), 0);
        }
    }

    function bridge(uint96 amountSeed, uint32 rateSeed, bool prove) external {
        uint256 amount = bound(amountSeed, 1, 1e24);
        uint32 requested = uint32(bound(rateSeed, 0, router.MAX_FEE_PPB()));
        DeSpellRouterV13.LevelProof memory level = _level(prove);
        bool live = _proofLive(prove);
        uint32 base = router.bridgeFeePpb();
        uint256 quoted = router.quoteBridgeFee(address(this), amount, requested, address(tokenIn), level);
        if (quoted == amount) return;

        tokenIn.mint(address(this), amount);
        tokenIn.approve(address(router), amount);
        DeSpellRouterV13.Call[] memory calls = new DeSpellRouterV13.Call[](2);
        calls[0] = DeSpellRouterV13.Call({
            target: address(tokenIn),
            value: 0,
            data: abi.encodeWithSelector(APPROVE_SELECTOR, address(messenger), amount - quoted),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        calls[1] = DeSpellRouterV13.Call({
            target: address(messenger),
            value: 0,
            data: abi.encodeCall(
                MockTokenMessenger.depositForBurn,
                (amount - quoted, 6, bytes32(uint256(uint160(recipient))), address(tokenIn), bytes32(0), 0, 2000)
            ),
            layout: new DeSpellRouterV13.LayoutWord[](0)
        });
        uint256 before = tokenIn.balanceOf(router.feeRecipient()) + tokenIn.balanceOf(referrer);
        try router.bridge(
            DeSpellRouterV13.Pull({token: address(tokenIn), amount: amount}),
            calls,
            DeSpellRouterV13.FeeSpec({ratePpb: requested, referrer: address(0), referrerSharePpb: 0}),
            DeSpellRouterV13.BridgeSpec({
                destinationDomainOrChainId: 6,
                bridgeTarget: address(messenger),
                recipient: recipient,
                nativeFeeBudget: 0,
                layout: new DeSpellRouterV13.LayoutWord[](0)
            }),
            level
        ) {
            routed += 1;
            uint256 fee = tokenIn.balanceOf(router.feeRecipient()) + tokenIn.balanceOf(referrer) - before;
            feesPaid += fee;
            _judge(amount, fee, requested, base, provenRates[3], live);
        } catch {
            rejected += 1;
            tokenIn.approve(address(router), 0);
        }
    }
}

/// @notice The v1.2 fee invariants, restated for owner-set rates and level proofs.
contract RouterFeeLevelsInvariantTest is RouterV13Fixture {
    RouterV13Handler internal handler;

    function setUp() public {
        _deployFixture();
        _setL0();
        handler = new RouterV13Handler(router, tokenIn, tokenOut, dex, messenger, RECIPIENT, REFERRER);
        vm.prank(OWNER);
        router.transferOwnership(address(handler));
        handler.acceptOwnership();
        targetContract(address(handler));
    }

    /// @notice Security claim 1, unchanged: the router holds nothing between transactions.
    function invariant_routerHoldsNothing() public view {
        _assertRouterEmpty();
    }

    /// @notice "A caller can ask to pay more and never less": no route paid less than
    ///         max(requested, min(base, proven when valid, else base)).
    function invariant_feeNeverFallsBelowTheLevelFloor() public view {
        assertEq(handler.feeBelowFloor(), 0, "a route paid less than its floor");
    }

    /// @notice "A proof can never raise what anybody pays": a zero request never paid more
    ///         than the base rate, whatever proof it carried.
    function invariant_proofNeverRaisesTheFee() public view {
        assertEq(handler.feeAboveBase(), 0, "a proof raised a fee above the base rate");
    }

    /// @notice Every route the handler builds is legal, so none may be refused, and at least
    ///         one ran. Without this the three invariants above could hold over routes that all
    ///         reverted.
    function afterInvariant() public view {
        assertEq(handler.rejected(), 0, "a legal route was refused");
        assertGt(handler.routed(), 0, "no route ran in this sequence");
    }

    /// @notice The fee split creates and destroys nothing.
    function invariant_feeSplitIsConserved() public view {
        assertEq(
            tokenIn.balanceOf(FEE_RECIPIENT) + tokenIn.balanceOf(REFERRER), handler.feesPaid(), "fee split lost or made money"
        );
    }
}
