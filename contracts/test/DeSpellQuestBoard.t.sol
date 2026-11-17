// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdAssertions} from "forge-std/StdAssertions.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {DeSpellQuestBoard} from "../DeSpellQuestBoard.sol";
import {Ownable} from "../vendor/openzeppelin-quest-badge-v5.6.1.sol";

/**
 * @notice 퀘스트 기록판(DES-487) 시험의 바탕. 배지 시험(`DeSpellQuestBadge.t.sol`)과 같은 이유로 forge-std `Test.sol`
 *         대신 StdAssertions·StdUtils와 치트코드 주소만 쓴다.
 * @dev 서명 다이제스트는 컨트랙트의 `_hashTypedDataV4`를 부르지 않고 여기서 EIP-712 규칙대로 따로 만든다.
 */
abstract contract QuestBoardTestBase is StdAssertions, StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bool public constant IS_TEST = true;

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant COMPLETE_TYPEHASH =
        keccak256("Complete(address player,uint256 questId,uint256 deadline)");
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    uint256 internal constant SIGNER_KEY = 0xA11CE;
    uint256 internal constant OTHER_SIGNER_KEY = 0xB0B;
    address internal SIGNER;
    address internal OWNER;
    address internal PLAYER;
    address internal OTHER;

    uint256 internal constant NOW = 1_790_000_000;
    uint256 internal QUEST;

    DeSpellQuestBoard internal board;

    event QuestCompleted(uint256 indexed questId, address indexed player, uint256 number);
    event QuestSet(uint256 indexed questId, uint64 startsAt, uint64 endsAt, bool active);
    event SignerSet(address indexed newSigner);
    event PausedSet(bool isPaused);

    function _baseSetUp() internal {
        SIGNER = vm.addr(SIGNER_KEY);
        OWNER = vm.addr(0x0E);
        PLAYER = vm.addr(0x91);
        OTHER = vm.addr(0x92);
        QUEST = uint256(keccak256(bytes("giwa_bridge_in")));
        vm.warp(NOW);
        vm.deal(PLAYER, 10 ether);

        board = new DeSpellQuestBoard(OWNER, SIGNER);
        vm.prank(OWNER);
        board.setQuest(QUEST, 0, 0, true);
    }

    function _digest(address verifyingContract, address player, uint256 questId, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        bytes32 domainSeparator = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes("DeSpell Quest Board")),
                keccak256(bytes("1")),
                block.chainid,
                verifyingContract
            )
        );
        bytes32 structHash = keccak256(abi.encode(COMPLETE_TYPEHASH, player, questId, deadline));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function _sign(uint256 key, address player, uint256 questId, uint256 deadline)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _digest(address(board), player, questId, deadline));
        return abi.encodePacked(r, s, v);
    }

    function _completeAs(address player, uint256 questId) internal {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, player, questId, deadline);
        vm.prank(player);
        board.complete(questId, deadline, signature);
    }

    function _setQuest(uint256 questId, uint64 startsAt, uint64 endsAt, bool active) internal {
        vm.prank(OWNER);
        board.setQuest(questId, startsAt, endsAt, active);
    }
}

contract DeSpellQuestBoardTest is QuestBoardTestBase {
    function setUp() public {
        _baseSetUp();
    }

    function test_CompleteRecordsCountsAndEmits() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectEmit(true, true, true, true, address(board));
        emit QuestCompleted(QUEST, PLAYER, 1);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);

        assertTrue(board.completed(QUEST, PLAYER));
        assertFalse(board.completed(QUEST, OTHER));
        assertEq(board.completions(QUEST), 1);
        assertEq(board.totalCompletions(), 1);
    }

    function test_CountsAcrossWalletsAndQuests() public {
        uint256 second = uint256(keccak256(bytes("giwa_swap")));
        _setQuest(second, 0, 0, true);

        _completeAs(PLAYER, QUEST);
        vm.expectEmit(true, true, true, true, address(board));
        emit QuestCompleted(QUEST, OTHER, 2);
        _completeAs(OTHER, QUEST);
        _completeAs(PLAYER, second);

        assertEq(board.completions(QUEST), 2);
        assertEq(board.completions(second), 1);
        assertEq(board.totalCompletions(), 3);
    }

    function test_SecondCompleteReverts() public {
        _completeAs(PLAYER, QUEST);
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.AlreadyCompleted.selector, QUEST, PLAYER));
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
        assertEq(board.completions(QUEST), 1);
    }

    function test_ExpiredPermitReverts() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.warp(deadline + 1);
        vm.expectRevert(DeSpellQuestBoard.PermitExpired.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
    }

    function test_PermitValidAtExactDeadline() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.warp(deadline);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
        assertTrue(board.completed(QUEST, PLAYER));
    }

    function test_SignatureByWrongKeyReverts() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(OTHER_SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
    }

    function test_SignatureForAnotherPlayerReverts() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(OTHER);
        board.complete(QUEST, deadline, signature);
    }

    function test_SignatureForAnotherQuestOrDeadlineReverts() public {
        uint256 second = uint256(keccak256(bytes("giwa_swap")));
        _setQuest(second, 0, 0, true);
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);

        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(second, deadline, signature);

        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline + 1, signature);
    }

    function test_SignatureForAnotherChainReverts() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.chainId(block.chainid + 1);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
    }

    function test_SignatureForAnotherBoardReverts() public {
        DeSpellQuestBoard otherBoard = new DeSpellQuestBoard(OWNER, SIGNER);
        vm.prank(OWNER);
        otherBoard.setQuest(QUEST, 0, 0, true);
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        otherBoard.complete(QUEST, deadline, signature);
    }

    function test_MalleableAndShortSignaturesRevert() public {
        uint256 deadline = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, _digest(address(board), PLAYER, QUEST, deadline));
        bytes32 highS = bytes32(SECP256K1_N - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, abi.encodePacked(r, highS, flippedV));

        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, abi.encodePacked(r, s));

        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, "");
    }

    function test_InactiveOrUnknownQuestReverts() public {
        uint256 unknown = uint256(keccak256(bytes("not_set")));
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, unknown, deadline);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.QuestInactive.selector, unknown));
        vm.prank(PLAYER);
        board.complete(unknown, deadline, signature);

        _setQuest(QUEST, 0, 0, false);
        signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.QuestInactive.selector, QUEST));
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
    }

    function test_OutsideWindowReverts() public {
        uint64 startsAt = uint64(NOW + 100);
        uint64 endsAt = uint64(NOW + 1_000);
        _setQuest(QUEST, startsAt, endsAt, true);
        uint256 deadline = NOW + 10_000;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);

        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.OutsideWindow.selector, QUEST));
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);

        vm.warp(endsAt + 1);
        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.OutsideWindow.selector, QUEST));
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);

        vm.warp(endsAt);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, signature);
        assertTrue(board.completed(QUEST, PLAYER));
    }

    function test_PausedRevertsBeforeEveryOtherCheck() public {
        vm.prank(OWNER);
        board.setPaused(true);
        vm.expectRevert(DeSpellQuestBoard.QuestBoardPaused.selector);
        vm.prank(PLAYER);
        board.complete(uint256(keccak256(bytes("not_set"))), 0, "");

        vm.prank(OWNER);
        board.setPaused(false);
        _completeAs(PLAYER, QUEST);
        assertTrue(board.completed(QUEST, PLAYER));
    }

    function test_EthCannotBeAttached() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.prank(PLAYER);
        (bool ok, ) = address(board).call{value: 1}(
            abi.encodeCall(DeSpellQuestBoard.complete, (QUEST, deadline, signature))
        );
        assertFalse(ok);

        vm.prank(PLAYER);
        (bool plain, ) = address(board).call{value: 1}("");
        assertFalse(plain);
        assertEq(address(board).balance, 0);
    }

    function test_SignerRotationKillsOldSignatures() public {
        uint256 deadline = block.timestamp + 600;
        bytes memory oldSignature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        address newSigner = vm.addr(OTHER_SIGNER_KEY);
        vm.expectEmit(true, true, true, true, address(board));
        emit SignerSet(newSigner);
        vm.prank(OWNER);
        board.setSigner(newSigner);

        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, oldSignature);

        bytes memory newSignature = _sign(OTHER_SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.prank(PLAYER);
        board.complete(QUEST, deadline, newSignature);
        assertTrue(board.completed(QUEST, PLAYER));
    }

    function test_SetQuestStoresEmitsAndRefusesInvertedWindow() public {
        uint256 id = uint256(keccak256(bytes("later")));
        vm.expectEmit(true, true, true, true, address(board));
        emit QuestSet(id, 10, 20, true);
        _setQuest(id, 10, 20, true);
        (uint64 startsAt, uint64 endsAt, bool active) = board.quests(id);
        assertEq(startsAt, 10);
        assertEq(endsAt, 20);
        assertTrue(active);

        vm.expectRevert(abi.encodeWithSelector(DeSpellQuestBoard.InvalidWindow.selector, id));
        vm.prank(OWNER);
        board.setQuest(id, 20, 10, true);
    }

    function test_EverySetterIsOwnerOnly() public {
        bytes4 unauthorized = Ownable.OwnableUnauthorizedAccount.selector;
        vm.startPrank(PLAYER);
        vm.expectRevert(abi.encodeWithSelector(unauthorized, PLAYER));
        board.setQuest(QUEST, 0, 0, false);
        vm.expectRevert(abi.encodeWithSelector(unauthorized, PLAYER));
        board.setSigner(PLAYER);
        vm.expectRevert(abi.encodeWithSelector(unauthorized, PLAYER));
        board.setPaused(true);
        vm.stopPrank();
    }

    function test_RenounceDisabledAndTwoStepOwnership() public {
        vm.expectRevert(DeSpellQuestBoard.RenounceDisabled.selector);
        vm.prank(OWNER);
        board.renounceOwnership();

        vm.prank(OWNER);
        board.transferOwnership(OTHER);
        assertEq(board.owner(), OWNER);
        vm.prank(OTHER);
        board.acceptOwnership();
        assertEq(board.owner(), OTHER);
    }

    function test_ConstructorRefusesZeroAndSetsState() public {
        vm.expectRevert(DeSpellQuestBoard.ZeroAddress.selector);
        new DeSpellQuestBoard(OWNER, address(0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new DeSpellQuestBoard(address(0), SIGNER);
        vm.expectRevert(DeSpellQuestBoard.ZeroAddress.selector);
        vm.prank(OWNER);
        board.setSigner(address(0));

        assertEq(board.owner(), OWNER);
        assertEq(board.signer(), SIGNER);
        assertFalse(board.paused());
        assertEq(board.totalCompletions(), 0);
    }

    function test_Eip712Domain() public view {
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            board.eip712Domain();
        assertEq(name, "DeSpell Quest Board");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(verifyingContract, address(board));
        assertEq(board.COMPLETE_TYPEHASH(), COMPLETE_TYPEHASH);
    }

    function testFuzz_OnlySignedPlayerCompletes(address caller) public {
        vm.assume(caller != PLAYER && caller != address(0));
        uint256 deadline = block.timestamp + 600;
        bytes memory signature = _sign(SIGNER_KEY, PLAYER, QUEST, deadline);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(caller);
        board.complete(QUEST, deadline, signature);
    }

    function test_RuntimeCodeHasNoDelegateCall() public view {
        bytes memory code = address(board).code;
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
 * @notice 서버가 viem `signTypedData`로 만든 서명을 기록판이 그대로 받는지 본다.
 * @dev 아래 서명은 `lib/contracts/quest-board.ts`의 이름·판본·`QUEST_BOARD_COMPLETE_TYPES`와 `questBoardId("giwa_bridge_in")`로
 *      viem이 만든 값이다. 서명 키는 anvil 기본 니모닉의 1번 계정(공개된 개발용 키), 도메인은 GIWA Sepolia(91342)와 고정 주소
 *      `FIXTURE_BOARD`다. `tests/quest-board-abi.test.ts`가 같은 입력으로 viem 서명을 다시 만들어 이 파일의 글자와 대조한다.
 */
contract DeSpellQuestBoardViemFixtureTest is QuestBoardTestBase {
    address internal constant FIXTURE_BOARD = 0xB0A4D00000000000000000000000000000000487;
    address internal constant FIXTURE_SIGNER = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address internal constant FIXTURE_PLAYER = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    uint256 internal constant FIXTURE_CHAIN_ID = 91342;
    string internal constant FIXTURE_RULE_ID = "giwa_bridge_in";
    uint256 internal constant FIXTURE_DEADLINE = 1_800_000_000;
    bytes32 internal constant FIXTURE_DIGEST = 0x07f6aa179e79236d72ae1d31335de8d7a594fe090f4c37f028787d4e73aa0109;
    bytes internal constant FIXTURE_SIGNATURE =
        hex"c83aa67fcf6806248ac998469538c4682eae5669e19f7062c994a3d368da0e69316b65470a789a2d1f47523892c4b4fe5aa3013a202341208423b5ff9101b8331b";

    uint256 internal fixtureQuest;

    function setUp() public {
        OWNER = vm.addr(0x0E);
        fixtureQuest = uint256(keccak256(bytes(FIXTURE_RULE_ID)));
        vm.chainId(FIXTURE_CHAIN_ID);
        vm.warp(NOW);

        // forge-std `deployCodeTo`와 같은 일: 생성 코드를 그 주소에서 돌리고 돌려받은 런타임을 심는다.
        vm.etch(
            FIXTURE_BOARD,
            abi.encodePacked(type(DeSpellQuestBoard).creationCode, abi.encode(OWNER, FIXTURE_SIGNER))
        );
        (bool deployed, bytes memory runtime) = FIXTURE_BOARD.call("");
        require(deployed, "fixture constructor reverted");
        vm.etch(FIXTURE_BOARD, runtime);
        board = DeSpellQuestBoard(FIXTURE_BOARD);

        vm.prank(OWNER);
        board.setQuest(fixtureQuest, 0, 0, true);
    }

    function test_ViemDigestMatchesSolidityDigest() public view {
        assertEq(fixtureQuest, 0xc130cc1755b6fe8d91faed7dec1baabcd1211259e898f2b8d72c94947d816dca);
        assertEq(_digest(FIXTURE_BOARD, FIXTURE_PLAYER, fixtureQuest, FIXTURE_DEADLINE), FIXTURE_DIGEST);
        assertEq(board.signer(), FIXTURE_SIGNER);
    }

    function test_ViemSignatureCompletes() public {
        vm.expectEmit(true, true, true, true, FIXTURE_BOARD);
        emit QuestCompleted(fixtureQuest, FIXTURE_PLAYER, 1);
        vm.prank(FIXTURE_PLAYER);
        board.complete(fixtureQuest, FIXTURE_DEADLINE, FIXTURE_SIGNATURE);
        assertTrue(board.completed(fixtureQuest, FIXTURE_PLAYER));
    }

    function test_ViemSignatureRefusedOnAnotherChain() public {
        vm.chainId(11155111);
        vm.expectRevert(DeSpellQuestBoard.BadSignature.selector);
        vm.prank(FIXTURE_PLAYER);
        board.complete(fixtureQuest, FIXTURE_DEADLINE, FIXTURE_SIGNATURE);
    }
}
