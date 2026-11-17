// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA, EIP712, Ownable, Ownable2Step} from "./vendor/openzeppelin-quest-badge-v5.6.1.sol";

/**
 * @title DeSpellQuestBoard
 * @notice 퀘스트 완료를 체인에 남기는 기록판이다(DES-487). 토큰을 만들지 않는다. GIWA Sepolia에 한 번 배포한다.
 *         퀘스트 하나가 번호(`questId`) 하나이고, 한 지갑은 한 번호를 한 번만 완료한다. 완료는 사용자가 직접
 *         보내는 거래 하나이고, 그 거래가 `QuestCompleted` 이벤트를 남긴다. 그래서 탐색기에서 누구나 완료 수와
 *         고유 지갑 수를 셀 수 있다.
 *
 * @dev ## 누가 무엇을 정하나(신뢰 경계)
 *
 *      - **서버 서명 키(`signer`)**: 퀘스트 조건(어느 체인에서 무엇을 몇 번)을 서버가 판정하고, 채운 지갑에만
 *        "이 지갑은 이 번호를 완료해도 된다"는 EIP-712 한 장을 준다. 서명에는 지갑(`player`)·번호·만료 시각이
 *        들어 있고, 도메인에 체인 번호와 이 계약 주소가 들어 있다. 그래서 다른 지갑·다른 체인·다른 계약에서는
 *        쓰지 못하고, 같은 지갑의 두 번째는 `completed`가 막는다. 조건은 계약에 없으므로 퀘스트 목록이 바뀌어도
 *        다시 배포하지 않는다.
 *      - **owner**: 번호마다 기간·켜짐을 정하고(`setQuest`), 서명 키와 멈춤을 바꾼다. owner도 남의 완료 기록을
 *        지우거나 대신 남길 수 없다. 넘기기는 두 단계이고 버리기는 없다(배지 계약과 같은 이유).
 *
 *      ## 번호
 *
 *      서버 퀘스트 규칙의 문자열 id(예: `giwa_bridge_in`)를 `uint256(keccak256(bytes(id)))`로 바꾼 값이다.
 *      바꾸는 함수는 `lib/contracts/quest-board.ts`의 `questBoardId`다. 계약은 이 규칙을 모르고 번호만 본다.
 *
 *      ## complete가 확인하는 순서
 *
 *      멈춤 -> 번호 켜짐 -> 기간 -> 서명 만료 -> 첫 완료 -> 서명. 기간은 `startsAt <= now`이고 `endsAt`이 0이
 *      아니면 `now <= endsAt`이다. 서명 만료도 `now <= deadline`이면 통과다. `complete`는 payable이 아니어서
 *      ETH를 붙이면 되돌아간다.
 *
 *      ## 이 컨트랙트에 없는 것
 *
 *      토큰·전송·대금·프록시·업그레이드·`receive`/`fallback`·DELEGATECALL·CALLCODE. 마지막 둘은 배포하는
 *      바이트에서 `scripts/build-quest-badge.mjs board`가 훑어 아티팩트에 적는다.
 */
contract DeSpellQuestBoard is Ownable2Step, EIP712 {
    /// @notice 번호 하나의 설정. `endsAt == 0`은 끝이 없다는 뜻이다.
    struct Quest {
        uint64 startsAt;
        uint64 endsAt;
        bool active;
    }

    /// @notice 서버가 서명하는 한 장의 모양. `lib/contracts/quest-board.ts`의 `QUEST_BOARD_COMPLETE_TYPES`와 같다.
    bytes32 public constant COMPLETE_TYPEHASH = keccak256("Complete(address player,uint256 questId,uint256 deadline)");

    /// @notice 지금 유효한 서버 서명 주소.
    address public signer;

    /// @notice true이면 `complete`가 첫 줄에서 되돌아간다. 다른 함수는 그대로다.
    bool public paused;

    /// @notice 모든 번호를 합친 완료 수.
    uint256 public totalCompletions;

    /// @notice 번호별 완료 수.
    mapping(uint256 questId => uint256) public completions;

    mapping(uint256 questId => Quest) private _quests;
    mapping(uint256 questId => mapping(address player => bool)) private _completed;

    /// @notice 완료 하나. `number`는 그 번호의 몇 번째 완료인지(1부터).
    event QuestCompleted(uint256 indexed questId, address indexed player, uint256 number);
    event QuestSet(uint256 indexed questId, uint64 startsAt, uint64 endsAt, bool active);
    event SignerSet(address indexed newSigner);
    event PausedSet(bool isPaused);

    error QuestBoardPaused();
    error QuestInactive(uint256 questId);
    error OutsideWindow(uint256 questId);
    error PermitExpired();
    error AlreadyCompleted(uint256 questId, address player);
    error BadSignature();
    error ZeroAddress();
    error InvalidWindow(uint256 questId);
    error RenounceDisabled();

    /**
     * @param initialOwner 설정을 쥘 주소. 0 주소이면 OpenZeppelin `Ownable`이 `OwnableInvalidOwner(0)`으로 거절한다.
     * @param signer_ 서버 서명 주소. 0 주소는 `ZeroAddress()`.
     */
    constructor(address initialOwner, address signer_) Ownable(initialOwner) EIP712("DeSpell Quest Board", "1") {
        if (signer_ == address(0)) revert ZeroAddress();
        signer = signer_;
        emit SignerSet(signer_);
    }

    // ── 완료 ──────────────────────────────────────────────────────────────────

    /**
     * @notice 서버 서명 한 장으로 번호 `questId`를 부른 지갑의 완료로 남긴다.
     * @param questId 퀘스트 번호.
     * @param deadline 서명 만료(unix 초).
     * @param signature `Complete(player = msg.sender, questId, deadline)`에 대한 65바이트 서명.
     */
    function complete(uint256 questId, uint256 deadline, bytes calldata signature) external {
        if (paused) revert QuestBoardPaused();
        Quest memory quest = _quests[questId];
        if (!quest.active) revert QuestInactive(questId);
        if (block.timestamp < quest.startsAt || (quest.endsAt != 0 && block.timestamp > quest.endsAt)) {
            revert OutsideWindow(questId);
        }
        if (block.timestamp > deadline) revert PermitExpired();
        address player = msg.sender;
        if (_completed[questId][player]) revert AlreadyCompleted(questId, player);

        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(COMPLETE_TYPEHASH, player, questId, deadline)));
        (address recovered, ECDSA.RecoverError recoverError, ) = ECDSA.tryRecoverCalldata(digest, signature);
        if (recoverError != ECDSA.RecoverError.NoError || recovered != signer) revert BadSignature();

        _completed[questId][player] = true;
        uint256 number = completions[questId] + 1;
        completions[questId] = number;
        totalCompletions += 1;
        emit QuestCompleted(questId, player, number);
    }

    // ── 읽기 ──────────────────────────────────────────────────────────────────

    /// @notice 번호 `questId`의 설정. 없는 번호는 모두 0과 false다.
    function quests(uint256 questId) external view returns (uint64 startsAt, uint64 endsAt, bool active) {
        Quest memory quest = _quests[questId];
        return (quest.startsAt, quest.endsAt, quest.active);
    }

    /// @notice `player`가 번호 `questId`를 이미 완료했는가.
    function completed(uint256 questId, address player) external view returns (bool) {
        return _completed[questId][player];
    }

    // ── owner 설정 ────────────────────────────────────────────────────────────

    /// @notice 번호 하나를 만들거나 고친다. 끝 시각이 있으면 시작 시각보다 앞일 수 없다.
    function setQuest(uint256 questId, uint64 startsAt, uint64 endsAt, bool active) external onlyOwner {
        if (endsAt != 0 && endsAt < startsAt) revert InvalidWindow(questId);
        _quests[questId] = Quest({startsAt: startsAt, endsAt: endsAt, active: active});
        emit QuestSet(questId, startsAt, endsAt, active);
    }

    /// @notice 서버 서명 주소를 바꾼다. 옛 주소의 서명은 이 거래부터 통하지 않는다.
    function setSigner(address newSigner) external onlyOwner {
        if (newSigner == address(0)) revert ZeroAddress();
        signer = newSigner;
        emit SignerSet(newSigner);
    }

    /// @notice 완료를 멈추거나 다시 연다.
    function setPaused(bool isPaused) external onlyOwner {
        paused = isPaused;
        emit PausedSet(isPaused);
    }

    /// @notice owner 버리기는 없다. 넘기기(`transferOwnership`·`acceptOwnership`)만 있다.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }
}
