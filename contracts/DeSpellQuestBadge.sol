// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA, EIP712, ERC1155, Ownable, Ownable2Step} from "./vendor/openzeppelin-quest-badge-v5.6.1.sol";

/**
 * @title DeSpellQuestBadge
 * @notice 파트너 퀘스트(DES-346)를 마친 지갑이 받는 양도 불가 ERC-1155 배지다. Base에 한 번 배포한다.
 *         퀘스트 하나가 번호(`id`) 하나이고, 한 지갑은 한 번호를 한 장만 받는다. 받은 배지는 옮길 수도,
 *         태울 수도, 남에게 맡길 수도 없다.
 *
 * @dev ## 누가 무엇을 정하나(신뢰 경계)
 *
 *      - **서버 서명 키(`signer`)**: "이 지갑은 이 번호를 받아도 된다"는 EIP-712 한 장을 만든다. 서명에는
 *        받는 지갑(`player`)·번호·만료 시각만 들어 있고 가격은 없다. 서명이 지갑에 묶여 있어 다른 지갑이
 *        가져다 쓸 수 없고, 같은 지갑은 `minted`가 두 번째를 막는다. 키가 새면 owner가 `setSigner`로 바꾸고
 *        그동안은 `setPaused(true)`로 멈춘다. 새 키로 바꾸는 순간 옛 키의 서명은 모두 무효다.
 *      - **owner(운영은 Safe)**: 번호마다 가격·기간·켜짐을 정하고(`setTask`), 서명 키와 멈춤, 메타데이터
 *        주소를 바꾼다. owner도 남의 배지를 옮기거나 지울 수 없고, 모인 ETH를 다른 곳으로 보낼 수 없다.
 *        넘기기는 두 단계다(`transferOwnership` 뒤 받는 쪽이 `acceptOwnership`). 버리기(`renounceOwnership`)는
 *        없다. owner가 사라지면 서명 키 교체와 멈춤이 영영 막히기 때문이다.
 *      - **금고(`treasury`)**: 생성자에서 정하고 바꿀 수 없다. 민팅 대금은 이 컨트랙트에 쌓이고,
 *        `withdraw()`는 누가 부르든 잔액 전부를 이 주소로만 보낸다. 부르는 사람이 받는 길은 없다.
 *
 *      ## mint가 확인하는 순서
 *
 *      멈춤 -> 번호 켜짐 -> 기간 -> 서명 만료 -> 금액 -> 첫 수령 -> 서명. 값싼 확인을 앞에 두고 서명 복원
 *      (`ecrecover`)을 맨 뒤에 둔다. 기간은 `startsAt <= now`이고 `endsAt`이 0이 아니면 `now <= endsAt`이다
 *      (끝 시각도 포함). 서명 만료도 같은 쪽이다(`now <= deadline`이면 통과). 금액은 정확히 같아야 하며
 *      많이 보내도 거절한다. 거스름을 돌려주는 코드를 두지 않으려는 것이다.
 *
 *      `minted`를 `_mint`보다 먼저 쓴다. 받는 쪽이 컨트랙트이면 `_mint`가 그 컨트랙트의
 *      `onERC1155Received`를 부르고, 그 안에서 `mint`를 다시 부르면 두 번째 호출은 `AlreadyMinted`로 끝난다.
 *
 *      ## 양도 불가
 *
 *      `safeTransferFrom`·`safeBatchTransferFrom`·`setApprovalForAll`은 늘 `Soulbound()`로 되돌린다. 그 위에
 *      `_update`가 보내는 쪽이 0 주소가 아닌 움직임(전송과 소각)을 모두 거절해, 공개 함수를 거치지 않는
 *      길이 생기더라도 배지가 움직이지 않는다. 맡기기가 없으므로 `isApprovedForAll`은 늘 false다.
 *
 *      ## 이 컨트랙트에 없는 것
 *
 *      프록시·업그레이드·`receive`/`fallback`(그냥 보낸 ETH는 되돌아간다)·DELEGATECALL·CALLCODE. 마지막 둘은
 *      배포하는 바이트에서 `scripts/build-quest-badge.mjs`가 훑어 아티팩트에 적는다.
 *
 *      화면·서버와 함께 쓰는 ABI 조각과 EIP-712 이름·판본은 `lib/contracts/quest-badge.ts`에 있고,
 *      `tests/quest-badge-abi.test.ts`가 이 컨트랙트의 아티팩트와 글자까지 대조한다.
 */
contract DeSpellQuestBadge is ERC1155, Ownable2Step, EIP712 {
    /// @notice 번호 하나의 설정. `endsAt == 0`은 끝이 없다는 뜻이고, `price == 0`은 무료 배지다.
    struct Task {
        uint128 price;
        uint64 startsAt;
        uint64 endsAt;
        bool active;
    }

    /// @notice 서버가 서명하는 한 장의 모양. `lib/contracts/quest-badge.ts`의 `QUEST_BADGE_CLAIM_TYPES`와 같다.
    bytes32 public constant CLAIM_TYPEHASH = keccak256("Claim(address player,uint256 id,uint256 deadline)");

    /// @notice 민팅 대금이 가는 곳. 바꿀 수 없다.
    address public immutable treasury;

    /// @notice 지금 유효한 서버 서명 주소.
    address public signer;

    /// @notice true이면 `mint`가 첫 줄에서 되돌아간다. 다른 함수는 그대로다.
    bool public paused;

    mapping(uint256 id => Task) private _tasks;
    mapping(uint256 id => mapping(address player => bool)) private _minted;
    string private _contractURI;

    event TaskSet(uint256 indexed id, uint128 price, uint64 startsAt, uint64 endsAt, bool active);
    event SignerSet(address indexed newSigner);
    event PausedSet(bool isPaused);
    event BaseURISet(string newURI);
    /// @dev ERC-7572의 이벤트. 마켓이 컬렉션 메타데이터를 다시 읽게 한다.
    event ContractURIUpdated();
    event Withdrawn(address indexed to, uint256 amount);

    error QuestBadgePaused();
    error TaskInactive(uint256 id);
    error OutsideWindow(uint256 id);
    error WrongPrice(uint256 expected, uint256 sent);
    error PermitExpired();
    error AlreadyMinted(uint256 id, address player);
    error BadSignature();
    error Soulbound();
    error ZeroAddress();
    error InvalidWindow(uint256 id);
    error WithdrawFailed();
    error RenounceDisabled();

    /**
     * @param initialOwner 설정을 쥘 주소(운영은 Safe). 0 주소이면 OpenZeppelin `Ownable`이
     *        `OwnableInvalidOwner(0)`으로 거절한다.
     * @param signer_ 서버 서명 주소. 0 주소는 `ZeroAddress()`.
     * @param treasury_ 대금을 받을 주소. 0 주소는 `ZeroAddress()`.
     * @param uri_ ERC-1155 메타데이터 주소. `{id}`는 지갑·마켓이 64자리 16진수 번호로 바꿔 읽는다.
     * @param contractURI_ 컬렉션 메타데이터 주소(ERC-7572 `contractURI()`).
     */
    constructor(
        address initialOwner,
        address signer_,
        address treasury_,
        string memory uri_,
        string memory contractURI_
    ) ERC1155(uri_) Ownable(initialOwner) EIP712("DeSpell Quest Badge", "1") {
        if (signer_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        signer = signer_;
        _contractURI = contractURI_;
        emit SignerSet(signer_);
    }

    // ── 받기 ──────────────────────────────────────────────────────────────────

    /**
     * @notice 서버 서명 한 장으로 번호 `id`의 배지를 부른 지갑에 한 장 준다.
     * @param id 퀘스트 번호.
     * @param deadline 서명 만료(unix 초). 서버는 지금부터 `QUEST_PERMIT_TTL_SECONDS` 뒤로 정한다.
     * @param signature `Claim(player = msg.sender, id, deadline)`에 대한 65바이트 서명.
     */
    function mint(uint256 id, uint256 deadline, bytes calldata signature) external payable {
        if (paused) revert QuestBadgePaused();
        Task memory task = _tasks[id];
        if (!task.active) revert TaskInactive(id);
        if (block.timestamp < task.startsAt || (task.endsAt != 0 && block.timestamp > task.endsAt)) {
            revert OutsideWindow(id);
        }
        if (block.timestamp > deadline) revert PermitExpired();
        if (msg.value != task.price) revert WrongPrice(task.price, msg.value);
        address player = msg.sender;
        if (_minted[id][player]) revert AlreadyMinted(id, player);

        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(CLAIM_TYPEHASH, player, id, deadline)));
        (address recovered, ECDSA.RecoverError recoverError, ) = ECDSA.tryRecoverCalldata(digest, signature);
        if (recoverError != ECDSA.RecoverError.NoError || recovered != signer) revert BadSignature();

        // 받는 쪽 훅이 다시 들어와도 두 번째가 막히도록 기록을 먼저 쓴다.
        _minted[id][player] = true;
        _mint(player, id, 1, "");
    }

    // ── 읽기 ──────────────────────────────────────────────────────────────────

    /// @notice 번호 `id`의 설정. 없는 번호는 모두 0과 false다.
    function tasks(uint256 id) external view returns (uint128 price, uint64 startsAt, uint64 endsAt, bool active) {
        Task memory task = _tasks[id];
        return (task.price, task.startsAt, task.endsAt, task.active);
    }

    /// @notice `player`가 번호 `id`를 이미 받았는가.
    function minted(uint256 id, address player) external view returns (bool) {
        return _minted[id][player];
    }

    /// @notice 컬렉션 메타데이터 주소(ERC-7572).
    function contractURI() external view returns (string memory) {
        return _contractURI;
    }

    /// @notice 탐색기가 보여 줄 이름. ERC-1155 표준 밖이지만 Basescan·마켓이 읽는다.
    function name() external pure returns (string memory) {
        return "DeSpell Quest Badges";
    }

    /// @notice 탐색기가 보여 줄 기호.
    function symbol() external pure returns (string memory) {
        return "DSQB";
    }

    // ── owner 설정 ────────────────────────────────────────────────────────────

    /// @notice 번호 하나를 만들거나 고친다. 끝 시각이 있으면 시작 시각보다 앞일 수 없다.
    function setTask(uint256 id, uint128 price, uint64 startsAt, uint64 endsAt, bool active) external onlyOwner {
        if (endsAt != 0 && endsAt < startsAt) revert InvalidWindow(id);
        _tasks[id] = Task({price: price, startsAt: startsAt, endsAt: endsAt, active: active});
        emit TaskSet(id, price, startsAt, endsAt, active);
    }

    /// @notice 서버 서명 주소를 바꾼다. 옛 주소의 서명은 이 거래부터 통하지 않는다.
    function setSigner(address newSigner) external onlyOwner {
        if (newSigner == address(0)) revert ZeroAddress();
        signer = newSigner;
        emit SignerSet(newSigner);
    }

    /// @notice 민팅을 멈추거나 다시 연다.
    function setPaused(bool isPaused) external onlyOwner {
        paused = isPaused;
        emit PausedSet(isPaused);
    }

    /// @notice ERC-1155 메타데이터 주소를 바꾼다. 모든 번호가 같은 주소를 쓰고 `{id}`로 갈린다.
    function setURI(string calldata newURI) external onlyOwner {
        _setURI(newURI);
        emit BaseURISet(newURI);
    }

    /// @notice 컬렉션 메타데이터 주소를 바꾼다.
    function setContractURI(string calldata newContractURI) external onlyOwner {
        _contractURI = newContractURI;
        emit ContractURIUpdated();
    }

    /// @notice owner 버리기는 없다. 넘기기(`transferOwnership`·`acceptOwnership`)만 있다.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ── 대금 ──────────────────────────────────────────────────────────────────

    /// @notice 쌓인 대금 전부를 `treasury`로 보낸다. 누구나 부를 수 있고, 받는 곳은 늘 `treasury`다.
    function withdraw() external {
        uint256 amount = address(this).balance;
        (bool sent, ) = treasury.call{value: amount}("");
        if (!sent) revert WithdrawFailed();
        emit Withdrawn(treasury, amount);
    }

    // ── 양도 불가 ─────────────────────────────────────────────────────────────

    /// @notice 배지는 옮길 수 없다.
    function safeTransferFrom(address, address, uint256, uint256, bytes memory) public pure override {
        revert Soulbound();
    }

    /// @notice 배지는 옮길 수 없다.
    function safeBatchTransferFrom(
        address,
        address,
        uint256[] memory,
        uint256[] memory,
        bytes memory
    ) public pure override {
        revert Soulbound();
    }

    /// @notice 맡길 것이 없으므로 맡기기도 없다.
    function setApprovalForAll(address, bool) public pure override {
        revert Soulbound();
    }

    /// @dev 새로 만드는 것(보내는 쪽이 0 주소)만 통과한다. 전송·소각은 공개 함수가 막기 전에 여기서도 막힌다.
    function _update(address from, address to, uint256[] memory ids, uint256[] memory values) internal override {
        if (from != address(0)) revert Soulbound();
        super._update(from, to, ids, values);
    }
}
