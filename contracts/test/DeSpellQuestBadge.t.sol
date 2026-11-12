// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellQuestBadge} from "../DeSpellQuestBadge.sol";
import {
    IERC1155,
    IERC1155Errors,
    IERC1155MetadataURI,
    IERC1155Receiver,
    IERC165,
    Ownable
} from "../vendor/openzeppelin-quest-badge-v5.6.1.sol";

/**
 * @notice 퀘스트 배지(DES-348) 시험의 바탕. 라우터 시험과 같은 이유로 forge-std `Test.sol` 대신
 *         StdAssertions·StdUtils와 치트코드 주소만 쓴다(`contracts/vendor/forge-std/PROVENANCE.txt`).
 * @dev 서명 다이제스트는 컨트랙트의 `_hashTypedDataV4`를 부르지 않고 여기서 EIP-712 규칙대로 따로 만든다.
 *      컨트랙트가 도메인이나 타입 해시를 잘못 만들면 두 값이 갈려 시험이 멈춘다.
 */
abstract contract QuestBadgeTestBase is StdAssertions, StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev 시험 실행기에 이 컨트랙트가 시험임을 알린다.
    bool public constant IS_TEST = true;

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant CLAIM_TYPEHASH = keccak256("Claim(address player,uint256 id,uint256 deadline)");
    /// @dev secp256k1 군의 위수. 높은 s 서명(가단성)을 만드는 데 쓴다.
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    uint256 internal constant SIGNER_KEY = 0xA11CE;
    uint256 internal constant OTHER_SIGNER_KEY = 0xB0B;
    address internal SIGNER;
    address internal OWNER;
    address internal TREASURY;
    address internal PLAYER;
    address internal OTHER;

    uint128 internal constant PRICE = 0.0005 ether;
    uint256 internal constant NOW = 1_790_000_000;
    string internal constant BASE_URI = "https://app.despell.io/quests/metadata/{id}.json";
    string internal constant COLLECTION_URI = "https://app.despell.io/quests/metadata/collection.json";

    DeSpellQuestBadge internal badge;

    event TransferSingle(address indexed operator, address indexed from, address indexed to, uint256 id, uint256 value);
    event TaskSet(uint256 indexed id, uint128 price, uint64 startsAt, uint64 endsAt, bool active);
    event SignerSet(address indexed newSigner);
    event PausedSet(bool isPaused);
    event BaseURISet(string newURI);
    event ContractURIUpdated();
    event Withdrawn(address indexed to, uint256 amount);

    function _baseSetUp() internal {
        SIGNER = vm.addr(SIGNER_KEY);
        OWNER = vm.addr(0x0E);
        TREASURY = vm.addr(0x7E);
        PLAYER = vm.addr(0x91);
        OTHER = vm.addr(0x92);
        vm.label(SIGNER, "signer");
        vm.label(OWNER, "owner");
        vm.label(TREASURY, "treasury");
        vm.label(PLAYER, "player");
        vm.label(OTHER, "other");
        vm.warp(NOW);
        vm.deal(PLAYER, 10 ether);
        vm.deal(OTHER, 10 ether);

        badge = new DeSpellQuestBadge(OWNER, SIGNER, TREASURY, BASE_URI, COLLECTION_URI);
        vm.prank(OWNER);
        badge.setTask(1, PRICE, 0, 0, true);
    }

    function _digest(address verifyingContract, address player, uint256 id, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        bytes32 domainSeparator = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes("DeSpell Quest Badge")),
                keccak256(bytes("1")),
                block.chainid,
                verifyingContract
            )
        );
        bytes32 structHash = keccak256(abi.encode(CLAIM_TYPEHASH, player, id, deadline));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function _sign(uint256 key, address player, uint256 id, uint256 deadline) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _digest(address(badge), player, id, deadline));
        return abi.encodePacked(r, s, v);
    }

    function _permit(address player, uint256 id) internal view returns (uint256 deadline, bytes memory signature) {
        deadline = block.timestamp + 600;
        signature = _sign(SIGNER_KEY, player, id, deadline);
    }

    function _mintAs(address player, uint256 id, uint256 value) internal {
        (uint256 deadline, bytes memory signature) = _permit(player, id);
        vm.prank(player);
        badge.mint{value: value}(id, deadline, signature);
    }

    function _setTask(uint256 id, uint128 price, uint64 startsAt, uint64 endsAt, bool active) internal {
        vm.prank(OWNER);
        badge.setTask(id, price, startsAt, endsAt, active);
    }
}

/// @notice 받는 쪽 훅을 갖춘 컨트랙트 지갑. 서명은 이 컨트랙트 주소에 묶여 있다.
contract QuestBadgeReceiver is IERC1155Receiver {
    function mint(DeSpellQuestBadge badge, uint256 id, uint256 deadline, bytes calldata signature) external payable {
        badge.mint{value: msg.value}(id, deadline, signature);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

/// @notice 훅 안에서 같은 서명으로 `mint`를 한 번 더 부르는 컨트랙트 지갑. 되돌림 내용을 적어 두고 받아 준다.
contract QuestBadgeReentrantReceiver is IERC1155Receiver {
    DeSpellQuestBadge internal badge;
    uint256 internal id;
    uint256 internal deadline;
    bytes internal signature;
    uint256 internal price;
    bool internal entered;
    bytes public reentryRevertData;
    bool public reentrySucceeded;

    function mint(DeSpellQuestBadge badge_, uint256 id_, uint256 deadline_, bytes calldata signature_) external payable {
        badge = badge_;
        id = id_;
        deadline = deadline_;
        signature = signature_;
        price = msg.value;
        badge_.mint{value: msg.value}(id_, deadline_, signature_);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4) {
        if (!entered) {
            entered = true;
            try badge.mint{value: price}(id, deadline, signature) {
                reentrySucceeded = true;
            } catch (bytes memory reason) {
                reentryRevertData = reason;
            }
        }
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

/// @notice 훅이 없는 컨트랙트 지갑. ERC-1155 규칙대로 받지 못한다.
contract QuestBadgeNoHookWallet {
    function mint(DeSpellQuestBadge badge, uint256 id, uint256 deadline, bytes calldata signature) external payable {
        badge.mint{value: msg.value}(id, deadline, signature);
    }
}

/// @notice ETH를 받지 않는 금고. `withdraw`가 `WithdrawFailed`로 끝나는지 본다.
contract QuestBadgeRejectingTreasury {}

/// @notice 내부 `_burn`·`_safeTransferFrom`을 꺼내 `_update` 덮개가 공개 함수 없이도 막는지 본다.
contract QuestBadgeInternalHarness is DeSpellQuestBadge {
    constructor(address owner_, address signer_, address treasury_)
        DeSpellQuestBadge(owner_, signer_, treasury_, "", "")
    {}

    function burnFor(address from, uint256 id) external {
        _burn(from, id, 1);
    }

    function moveFor(address from, address to, uint256 id) external {
        _safeTransferFrom(from, to, id, 1, "");
    }

    function mintRaw(address to, uint256 id) external {
        _mint(to, id, 1, "");
    }
}

contract DeSpellQuestBadgeTest is QuestBadgeTestBase {
    function setUp() public {
        _baseSetUp();
    }

    // ── 받기 ──────────────────────────────────────────────────────────────────

    function test_MintHappyPathEmitsTransferSingleFromZero() public {
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectEmit(true, true, true, true, address(badge));
        emit TransferSingle(PLAYER, address(0), PLAYER, 1, 1);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);

        assertEq(badge.balanceOf(PLAYER, 1), 1);
        assertTrue(badge.minted(1, PLAYER));
        assertEq(address(badge).balance, PRICE);
        assertEq(PLAYER.balance, 10 ether - PRICE);
    }

    function test_WrongPriceLessAndMore() public {
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.WrongPrice.selector, PRICE, PRICE - 1));
        vm.prank(PLAYER);
        badge.mint{value: PRICE - 1}(1, deadline, signature);

        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.WrongPrice.selector, PRICE, PRICE + 1));
        vm.prank(PLAYER);
        badge.mint{value: PRICE + 1}(1, deadline, signature);

        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.WrongPrice.selector, PRICE, 0));
        vm.prank(PLAYER);
        badge.mint(1, deadline, signature);
        assertFalse(badge.minted(1, PLAYER));
    }

    function testFuzz_WrongPriceReverts(uint256 sent) public {
        sent = bound(sent, 0, 10 ether);
        vm.assume(sent != PRICE);
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.WrongPrice.selector, PRICE, sent));
        vm.prank(PLAYER);
        badge.mint{value: sent}(1, deadline, signature);
    }

    function test_ExpiredPermitReverts() public {
        uint256 deadline = block.timestamp - 1;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, 1, deadline);
        vm.expectRevert(DeSpellQuestBadge.PermitExpired.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);
    }

    function test_PermitValidAtExactDeadline() public {
        uint256 deadline = block.timestamp;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, 1, deadline);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_SignatureByWrongKeyReverts() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(OTHER_SIGNER_KEY, PLAYER, 1, deadline);
        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);
    }

    function test_SignatureForAnotherPlayerReverts() public {
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(OTHER);
        badge.mint{value: PRICE}(1, deadline, signature);
        assertFalse(badge.minted(1, OTHER));
    }

    function test_SignatureForAnotherIdOrDeadlineReverts() public {
        _setTask(2, PRICE, 0, 0, true);
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(2, deadline, signature);

        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline + 1, signature);
    }

    function test_MalleableAndShortSignaturesRevert() public {
        uint256 deadline = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, _digest(address(badge), PLAYER, 1, deadline));
        // 같은 서명의 높은 s 짝. ecrecover는 같은 주소를 내지만 OpenZeppelin ECDSA가 거절한다.
        bytes32 highS = bytes32(SECP256K1_N - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;
        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, abi.encodePacked(r, highS, flippedV));

        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, abi.encodePacked(r, s));

        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, "");
    }

    function test_SecondMintRevertsAlreadyMinted() public {
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);

        // 같은 서명을 다시 써도, 새 서명을 받아 와도 두 번째는 없다.
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.AlreadyMinted.selector, 1, PLAYER));
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);

        vm.warp(block.timestamp + 1);
        (uint256 freshDeadline, bytes memory freshSignature) = _permit(PLAYER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.AlreadyMinted.selector, 1, PLAYER));
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, freshDeadline, freshSignature);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_InactiveTaskReverts() public {
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 2);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.TaskInactive.selector, 2));
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(2, deadline, signature);

        _setTask(1, PRICE, 0, 0, false);
        (deadline, signature) = _permit(PLAYER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.TaskInactive.selector, 1));
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);
    }

    function test_BeforeStartsAtReverts() public {
        _setTask(1, PRICE, uint64(NOW + 100), 0, true);
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.OutsideWindow.selector, 1));
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);

        vm.warp(NOW + 100);
        _mintAs(PLAYER, 1, PRICE);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_AfterEndsAtReverts() public {
        _setTask(1, PRICE, 0, uint64(NOW + 100), true);
        vm.warp(NOW + 100);
        _mintAs(PLAYER, 1, PRICE);

        vm.warp(NOW + 101);
        (uint256 deadline, bytes memory signature) = _permit(OTHER, 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.OutsideWindow.selector, 1));
        vm.prank(OTHER);
        badge.mint{value: PRICE}(1, deadline, signature);
    }

    function test_EndsAtZeroMeansNoEnd() public {
        vm.warp(NOW + 3650 days);
        _mintAs(PLAYER, 1, PRICE);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_PausedRevertsBeforeEveryOtherCheck() public {
        vm.expectEmit(false, false, false, true, address(badge));
        emit PausedSet(true);
        vm.prank(OWNER);
        badge.setPaused(true);
        assertTrue(badge.paused());

        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 1);
        vm.expectRevert(DeSpellQuestBadge.QuestBadgePaused.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);

        // 꺼진 번호, 틀린 금액이어도 멈춤이 먼저 답한다.
        vm.expectRevert(DeSpellQuestBadge.QuestBadgePaused.selector);
        vm.prank(PLAYER);
        badge.mint(9, deadline, signature);

        vm.prank(OWNER);
        badge.setPaused(false);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, signature);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_FreeTaskMintsWithZeroValue() public {
        _setTask(5, 0, 0, 0, true);
        (uint256 deadline, bytes memory signature) = _permit(PLAYER, 5);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.WrongPrice.selector, 0, 1));
        vm.prank(PLAYER);
        badge.mint{value: 1}(5, deadline, signature);

        vm.prank(PLAYER);
        badge.mint(5, deadline, signature);
        assertEq(badge.balanceOf(PLAYER, 5), 1);
        assertEq(address(badge).balance, 0);
    }

    function test_SeveralIdsPerWallet() public {
        _setTask(2, PRICE, 0, 0, true);
        _setTask(3, 0, 0, 0, true);
        _mintAs(PLAYER, 1, PRICE);
        _mintAs(PLAYER, 2, PRICE);
        _mintAs(PLAYER, 3, 0);
        _mintAs(OTHER, 1, PRICE);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
        assertEq(badge.balanceOf(PLAYER, 2), 1);
        assertEq(badge.balanceOf(PLAYER, 3), 1);
        assertEq(badge.balanceOf(OTHER, 1), 1);
        assertEq(badge.balanceOf(OTHER, 2), 0);
        assertEq(address(badge).balance, uint256(PRICE) * 3);
    }

    function test_SignerRotationKillsOldSignatures() public {
        (uint256 deadline, bytes memory oldSignature) = _permit(PLAYER, 1);
        address newSigner = vm.addr(OTHER_SIGNER_KEY);
        vm.expectEmit(true, false, false, false, address(badge));
        emit SignerSet(newSigner);
        vm.prank(OWNER);
        badge.setSigner(newSigner);
        assertEq(badge.signer(), newSigner);

        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, oldSignature);

        bytes memory newSignature = _sign(OTHER_SIGNER_KEY, PLAYER, 1, deadline);
        vm.prank(PLAYER);
        badge.mint{value: PRICE}(1, deadline, newSignature);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    // ── 컨트랙트 지갑 ─────────────────────────────────────────────────────────

    function test_ContractWalletWithReceiverHookMints() public {
        QuestBadgeReceiver wallet = new QuestBadgeReceiver();
        (uint256 deadline, bytes memory signature) = _permit(address(wallet), 1);
        wallet.mint{value: PRICE}(badge, 1, deadline, signature);
        assertEq(badge.balanceOf(address(wallet), 1), 1);
        assertTrue(badge.minted(1, address(wallet)));
    }

    function test_ContractWalletWithoutHookCannotReceive() public {
        QuestBadgeNoHookWallet wallet = new QuestBadgeNoHookWallet();
        (uint256 deadline, bytes memory signature) = _permit(address(wallet), 1);
        vm.expectRevert(abi.encodeWithSelector(IERC1155Errors.ERC1155InvalidReceiver.selector, address(wallet)));
        wallet.mint{value: PRICE}(badge, 1, deadline, signature);
        assertFalse(badge.minted(1, address(wallet)));
    }

    function test_ReentryFromReceiverHookHitsAlreadyMinted() public {
        QuestBadgeReentrantReceiver wallet = new QuestBadgeReentrantReceiver();
        vm.deal(address(wallet), PRICE);
        (uint256 deadline, bytes memory signature) = _permit(address(wallet), 1);
        wallet.mint{value: PRICE}(badge, 1, deadline, signature);

        assertFalse(wallet.reentrySucceeded());
        assertEq(
            wallet.reentryRevertData(),
            abi.encodeWithSelector(DeSpellQuestBadge.AlreadyMinted.selector, 1, address(wallet))
        );
        assertEq(badge.balanceOf(address(wallet), 1), 1);
        assertEq(address(badge).balance, PRICE);
        assertEq(address(wallet).balance, PRICE);
    }

    // ── 양도 불가 ─────────────────────────────────────────────────────────────

    function test_TransfersAndApprovalsRevertSoulbound() public {
        _mintAs(PLAYER, 1, PRICE);

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(PLAYER);
        badge.safeTransferFrom(PLAYER, OTHER, 1, 1, "");

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(OTHER);
        badge.safeTransferFrom(PLAYER, OTHER, 1, 1, "");

        uint256[] memory ids = new uint256[](1);
        uint256[] memory values = new uint256[](1);
        ids[0] = 1;
        values[0] = 1;
        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(PLAYER);
        badge.safeBatchTransferFrom(PLAYER, OTHER, ids, values, "");

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(PLAYER);
        badge.setApprovalForAll(OTHER, true);

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(PLAYER);
        badge.setApprovalForAll(OTHER, false);

        assertFalse(badge.isApprovedForAll(PLAYER, OTHER));
        assertEq(badge.balanceOf(PLAYER, 1), 1);
        assertEq(badge.balanceOf(OTHER, 1), 0);
    }

    function testFuzz_TransferAlwaysRevertsSoulbound(address caller, address to, uint256 id, uint256 value) public {
        _mintAs(PLAYER, 1, PRICE);
        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        vm.prank(caller);
        badge.safeTransferFrom(PLAYER, to, id, value, "");
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_NoBurnEntryPoint() public {
        _mintAs(PLAYER, 1, PRICE);
        uint256[] memory ids = new uint256[](1);
        uint256[] memory values = new uint256[](1);
        ids[0] = 1;
        values[0] = 1;
        vm.startPrank(PLAYER);
        (bool burned, ) =
            address(badge).call(abi.encodeWithSignature("burn(address,uint256,uint256)", PLAYER, 1, 1));
        (bool batchBurned, ) = address(badge).call(
            abi.encodeWithSignature("burnBatch(address,uint256[],uint256[])", PLAYER, ids, values)
        );
        vm.stopPrank();
        assertFalse(burned);
        assertFalse(batchBurned);
        assertEq(badge.balanceOf(PLAYER, 1), 1);
    }

    function test_InternalBurnAndMoveAreBlockedByUpdate() public {
        QuestBadgeInternalHarness harness = new QuestBadgeInternalHarness(OWNER, SIGNER, TREASURY);
        harness.mintRaw(PLAYER, 1);
        assertEq(harness.balanceOf(PLAYER, 1), 1);

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        harness.burnFor(PLAYER, 1);

        vm.expectRevert(DeSpellQuestBadge.Soulbound.selector);
        harness.moveFor(PLAYER, OTHER, 1);
        assertEq(harness.balanceOf(PLAYER, 1), 1);
    }

    // ── 메타데이터와 인터페이스 ───────────────────────────────────────────────

    function test_SupportsInterface() public view {
        assertTrue(badge.supportsInterface(type(IERC165).interfaceId));
        assertTrue(badge.supportsInterface(type(IERC1155).interfaceId));
        assertTrue(badge.supportsInterface(type(IERC1155MetadataURI).interfaceId));
        assertEq(type(IERC165).interfaceId, bytes4(0x01ffc9a7));
        assertEq(type(IERC1155).interfaceId, bytes4(0xd9b67a26));
        assertEq(type(IERC1155MetadataURI).interfaceId, bytes4(0x0e89341c));
        assertFalse(badge.supportsInterface(0xffffffff));
        assertFalse(badge.supportsInterface(type(IERC1155Receiver).interfaceId));
    }

    function test_UriKeepsIdPlaceholderAndContractUri() public {
        // ERC-1155 규칙: 모든 번호가 같은 문자열을 받고, `{id}`는 읽는 쪽이 바꾼다.
        assertEq(badge.uri(1), BASE_URI);
        assertEq(badge.uri(42), BASE_URI);
        assertEq(badge.contractURI(), COLLECTION_URI);

        string memory nextBase = "ipfs://bafy-quest/{id}.json";
        vm.expectEmit(false, false, false, true, address(badge));
        emit BaseURISet(nextBase);
        vm.prank(OWNER);
        badge.setURI(nextBase);
        assertEq(badge.uri(7), nextBase);

        vm.expectEmit(false, false, false, true, address(badge));
        emit ContractURIUpdated();
        vm.prank(OWNER);
        badge.setContractURI("ipfs://bafy-quest/collection.json");
        assertEq(badge.contractURI(), "ipfs://bafy-quest/collection.json");
    }

    function test_NameAndSymbolForExplorers() public view {
        assertEq(badge.name(), "DeSpell Quest Badges");
        assertEq(badge.symbol(), "DSQB");
    }

    function test_Eip712DomainMatchesSharedConstants() public view {
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            badge.eip712Domain();
        assertEq(name, "DeSpell Quest Badge");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(verifyingContract, address(badge));
        assertEq(badge.CLAIM_TYPEHASH(), CLAIM_TYPEHASH);
    }

    // ── owner ────────────────────────────────────────────────────────────────

    function test_SetTaskStoresAndEmits() public {
        vm.expectEmit(true, false, false, true, address(badge));
        emit TaskSet(7, 123, 10, 20, true);
        _setTask(7, 123, 10, 20, true);
        (uint128 price, uint64 startsAt, uint64 endsAt, bool active) = badge.tasks(7);
        assertEq(price, 123);
        assertEq(startsAt, 10);
        assertEq(endsAt, 20);
        assertTrue(active);

        (price, startsAt, endsAt, active) = badge.tasks(8);
        assertEq(price, 0);
        assertEq(startsAt, 0);
        assertEq(endsAt, 0);
        assertFalse(active);
    }

    function test_SetTaskRefusesInvertedWindow() public {
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBadge.InvalidWindow.selector, 7));
        vm.prank(OWNER);
        badge.setTask(7, PRICE, 20, 10, true);

        // 끝이 없는 번호(0)와 한 초짜리 기간은 받는다.
        _setTask(7, PRICE, 20, 0, true);
        _setTask(7, PRICE, 20, 20, true);
    }

    function test_EverySetterIsOwnerOnly() public {
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OTHER);
        vm.startPrank(OTHER);
        vm.expectRevert(unauthorized);
        badge.setTask(1, 0, 0, 0, true);
        vm.expectRevert(unauthorized);
        badge.setSigner(OTHER);
        vm.expectRevert(unauthorized);
        badge.setPaused(true);
        vm.expectRevert(unauthorized);
        badge.setURI("x");
        vm.expectRevert(unauthorized);
        badge.setContractURI("x");
        vm.expectRevert(unauthorized);
        badge.transferOwnership(OTHER);
        vm.stopPrank();

        assertEq(badge.signer(), SIGNER);
        assertFalse(badge.paused());
        assertEq(badge.owner(), OWNER);
    }

    function test_RenounceOwnershipIsDisabled() public {
        // owner가 불러도, 남이 불러도 같은 오류다. owner는 그대로 남아 서명 키 교체와 멈춤을 계속 쥔다.
        vm.expectRevert(DeSpellQuestBadge.RenounceDisabled.selector);
        vm.prank(OWNER);
        badge.renounceOwnership();

        vm.expectRevert(DeSpellQuestBadge.RenounceDisabled.selector);
        vm.prank(OTHER);
        badge.renounceOwnership();

        assertEq(badge.owner(), OWNER);
        vm.prank(OWNER);
        badge.setPaused(true);
        assertTrue(badge.paused());
    }

    function test_SetSignerRefusesZero() public {
        vm.expectRevert(DeSpellQuestBadge.ZeroAddress.selector);
        vm.prank(OWNER);
        badge.setSigner(address(0));
    }

    function test_TwoStepOwnership() public {
        address nextOwner = vm.addr(0x5AFE);
        vm.prank(OWNER);
        badge.transferOwnership(nextOwner);
        assertEq(badge.owner(), OWNER);
        assertEq(badge.pendingOwner(), nextOwner);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OTHER));
        vm.prank(OTHER);
        badge.acceptOwnership();

        vm.prank(nextOwner);
        badge.acceptOwnership();
        assertEq(badge.owner(), nextOwner);
        assertEq(badge.pendingOwner(), address(0));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OWNER));
        vm.prank(OWNER);
        badge.setPaused(true);

        vm.prank(nextOwner);
        badge.setPaused(true);
        assertTrue(badge.paused());
    }

    // ── 대금 ──────────────────────────────────────────────────────────────────

    function test_WithdrawByAnyoneMovesWholeBalanceToTreasury() public {
        _mintAs(PLAYER, 1, PRICE);
        _mintAs(OTHER, 1, PRICE);
        uint256 amount = uint256(PRICE) * 2;
        assertEq(address(badge).balance, amount);

        address stranger = vm.addr(0xD00D);
        vm.expectEmit(true, false, false, true, address(badge));
        emit Withdrawn(TREASURY, amount);
        vm.prank(stranger);
        badge.withdraw();

        assertEq(address(badge).balance, 0);
        assertEq(TREASURY.balance, amount);
        assertEq(stranger.balance, 0);
        assertEq(badge.treasury(), TREASURY);
    }

    function test_WithdrawRevertsWhenTreasuryRefuses() public {
        QuestBadgeRejectingTreasury refusing = new QuestBadgeRejectingTreasury();
        DeSpellQuestBadge stuck = new DeSpellQuestBadge(OWNER, SIGNER, address(refusing), BASE_URI, COLLECTION_URI);
        vm.deal(address(stuck), 1 ether);
        vm.expectRevert(DeSpellQuestBadge.WithdrawFailed.selector);
        stuck.withdraw();
        assertEq(address(stuck).balance, 1 ether);
    }

    function test_PlainEthSendReverts() public {
        vm.prank(PLAYER);
        (bool sent, ) = address(badge).call{value: 1 ether}("");
        assertFalse(sent);
        vm.prank(PLAYER);
        (bool sentWithData, ) = address(badge).call{value: 1 ether}(hex"deadbeef");
        assertFalse(sentWithData);
        assertEq(address(badge).balance, 0);
    }

    // ── 생성자 ────────────────────────────────────────────────────────────────

    function test_ConstructorRefusesZeroAddresses() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new DeSpellQuestBadge(address(0), SIGNER, TREASURY, BASE_URI, COLLECTION_URI);

        vm.expectRevert(DeSpellQuestBadge.ZeroAddress.selector);
        new DeSpellQuestBadge(OWNER, address(0), TREASURY, BASE_URI, COLLECTION_URI);

        vm.expectRevert(DeSpellQuestBadge.ZeroAddress.selector);
        new DeSpellQuestBadge(OWNER, SIGNER, address(0), BASE_URI, COLLECTION_URI);
    }

    function test_ConstructorSetsState() public view {
        assertEq(badge.owner(), OWNER);
        assertEq(badge.signer(), SIGNER);
        assertEq(badge.treasury(), TREASURY);
        assertFalse(badge.paused());
        assertEq(badge.pendingOwner(), address(0));
    }

    function test_RuntimeCodeHasNoDelegateCall() public view {
        bytes memory code = address(badge).code;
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

    /// @dev `scripts/build-quest-badge.mjs`와 같은 자리에서 멈춘다(CBOR 메타데이터는 명령어가 아니다).
    function _metadataStart(bytes memory code) internal pure returns (uint256) {
        if (code.length < 3) return code.length;
        uint256 declared = (uint256(uint8(code[code.length - 2])) << 8) | uint256(uint8(code[code.length - 1]));
        if (declared + 2 >= code.length) return code.length;
        uint256 start = code.length - 2 - declared;
        uint8 marker = uint8(code[start]);
        if (marker != 0xa2 && marker != 0xa3) return code.length;
        return start;
    }
}

/**
 * @notice 서버(DES-349)가 viem `signTypedData`로 만든 서명을 이 컨트랙트가 그대로 받는지 본다.
 * @dev 아래 서명은 `lib/contracts/quest-badge.ts`의 이름·판본·`QUEST_BADGE_CLAIM_TYPES`로 viem이 만든 값이다.
 *      서명 키는 anvil 기본 니모닉("test test ... junk")의 1번 계정(공개된 개발용 키)이고, 도메인은 Base(8453)와
 *      고정 주소 `FIXTURE_BADGE`다. 그래서 그 주소에 그 체인 번호로 배지를 세운다. `tests/quest-badge-abi.test.ts`가
 *      같은 입력으로 viem 서명을 다시 만들어 이 파일의 글자와 대조하므로, 한쪽만 바뀌면 그 시험이 멈춘다.
 */
contract DeSpellQuestBadgeViemFixtureTest is QuestBadgeTestBase {
    address internal constant FIXTURE_BADGE = 0xBad6e00000000000000000000000000000000348;
    address internal constant FIXTURE_SIGNER = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address internal constant FIXTURE_PLAYER = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    uint256 internal constant FIXTURE_CHAIN_ID = 8453;
    uint256 internal constant FIXTURE_ID = 1;
    uint256 internal constant FIXTURE_DEADLINE = 1_800_000_000;
    bytes32 internal constant FIXTURE_DIGEST = 0x829179ca88fb0a6877f317f7cf997081623b56c77303edc76817d304fcf367f8;
    bytes internal constant FIXTURE_SIGNATURE =
        hex"323f23a8e0aee8a0b9873d47323c9b386e84dbcf2024f0d484ed77f6f52b4a0e62c5b1a5fd8246b015f23914200712bf3ba6a1e874c484a26843e7cdd8f33b991b";

    function setUp() public {
        OWNER = vm.addr(0x0E);
        TREASURY = vm.addr(0x7E);
        vm.chainId(FIXTURE_CHAIN_ID);
        vm.warp(NOW);

        // forge-std `deployCodeTo`와 같은 일: 생성 코드를 그 주소에서 돌리고 돌려받은 런타임을 심는다.
        vm.etch(
            FIXTURE_BADGE,
            abi.encodePacked(
                type(DeSpellQuestBadge).creationCode,
                abi.encode(OWNER, FIXTURE_SIGNER, TREASURY, BASE_URI, COLLECTION_URI)
            )
        );
        (bool deployed, bytes memory runtime) = FIXTURE_BADGE.call("");
        require(deployed, "fixture constructor reverted");
        vm.etch(FIXTURE_BADGE, runtime);
        badge = DeSpellQuestBadge(FIXTURE_BADGE);

        vm.prank(OWNER);
        badge.setTask(FIXTURE_ID, PRICE, 0, 0, true);
        vm.deal(FIXTURE_PLAYER, 1 ether);
    }

    function test_ViemDigestMatchesSolidityDigest() public view {
        assertEq(_digest(FIXTURE_BADGE, FIXTURE_PLAYER, FIXTURE_ID, FIXTURE_DEADLINE), FIXTURE_DIGEST);
        assertEq(badge.signer(), FIXTURE_SIGNER);
        assertEq(badge.owner(), OWNER);
        (, , , uint256 chainId, address verifyingContract,,) = badge.eip712Domain();
        assertEq(chainId, FIXTURE_CHAIN_ID);
        assertEq(verifyingContract, FIXTURE_BADGE);
    }

    function test_ViemSignatureMints() public {
        vm.expectEmit(true, true, true, true, FIXTURE_BADGE);
        emit TransferSingle(FIXTURE_PLAYER, address(0), FIXTURE_PLAYER, FIXTURE_ID, 1);
        vm.prank(FIXTURE_PLAYER);
        badge.mint{value: PRICE}(FIXTURE_ID, FIXTURE_DEADLINE, FIXTURE_SIGNATURE);
        assertEq(badge.balanceOf(FIXTURE_PLAYER, FIXTURE_ID), 1);
        assertTrue(badge.minted(FIXTURE_ID, FIXTURE_PLAYER));
    }

    function test_ViemSignatureRefusedOnAnotherChain() public {
        vm.chainId(84532);
        vm.expectRevert(DeSpellQuestBadge.BadSignature.selector);
        vm.prank(FIXTURE_PLAYER);
        badge.mint{value: PRICE}(FIXTURE_ID, FIXTURE_DEADLINE, FIXTURE_SIGNATURE);
    }
}
