// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @title DeSpellFeeHook
 * @notice DeSpell 콘솔이 실행하는 배치에만 붙는 ERC-7579 훅 모듈(type 4)이다.
 *         이 훅은 수수료를 직접 떼지 않는다. 배치가 끝난 뒤 잔액을 다시 읽어
 *         "수수료 전송이 배치 안에 들어 있었는가"만 확인하고, 모자라면 실행 전체를
 *         되돌린다. 사용자 몰래 돈이 움직이는 경로가 이 컨트랙트에는 없다.
 *
 * Kernel v3.3(accountId "kernel.advanced.v0.3.3")에서 확인한 사실:
 *
 *  1. 훅은 단독으로 설치되지 않는다. Kernel.installModule(4, hook, initData)는
 *     hook.onInstall(initData)만 강제 호출하고 어디에도 등록하지 않는다. 그래서
 *     그 경로로만 설치하면 preCheck는 영원히 호출되지 않는다.
 *  2. 훅이 실제로 도는 자리는 셋뿐이다.
 *     - 검증자에 묶인 훅: ValidationStorage.validationConfig[vId].hook
 *     - 실행자에 묶인 훅: executorConfig[executor].hook
 *     - 폴백 셀렉터에 묶인 훅: selectorConfig[selector].hook
 *  3. 검증자에 묶는 방법은 두 가지다.
 *     - 루트 검증자: Kernel.initialize(rootValidator, hook, validatorData, hookData, initConfig)
 *       또는 changeRootValidator(rootValidator, hook, validatorData, hookData).
 *     - 비루트 검증자: installModule(1, validator, initData),
 *       initData = abi.encodePacked(hook20바이트, abi.encode(validatorData, hookData, selectorData)).
 *     두 경로 모두 hookData의 첫 1바이트는 플래그이고 Kernel은 hook.onInstall(hookData[1:])을
 *     호출한다. 그래서 이 컨트랙트의 onInstall이 받는 data는 abi.encode(feeRecipient, feeBps)다.
 *  4. preCheck(msgSender, msgValue, msgData)의 msg.sender는 훅을 호출하는 Kernel 계정 자신이다.
 *     첫 인자 msgSender는 Kernel을 호출한 쪽(4337 경로에서는 EntryPoint)이라 신뢰 근거가 되지
 *     않으므로 이 컨트랙트는 쓰지 않는다. 설정은 언제나 configOf[msg.sender]에서 읽는다.
 *  5. msgData의 모양은 경로마다 다르다.
 *     - executeUserOp 경로: Kernel이 userOp.callData[4:]를 넘긴다. 즉 execute(bytes32,bytes)
 *       calldata가 자기 셀렉터(0xe9ae5c53)부터 통째로 들어온다.
 *     - executeFromExecutor 경로: Kernel이 msg.data를 그대로 넘긴다. 셀렉터는 0xd691c964.
 *     두 함수의 인자 배치가 (bytes32 mode, bytes executionCalldata)로 같아서 파서 하나로 읽는다.
 *  6. preCheck/postCheck는 둘 다 payable이지만 Kernel은 값을 실어 보내지 않는다.
 *
 * 관리 키 위험: exempt 목록과 owner는 배포자가 쥔다. 1차 시험망(Base Sepolia 84532) 한정
 * 운영 장치이고, 소유자가 바뀌어도 사용자 자금에는 손이 닿지 않는다. 소유자가 할 수 있는
 * 최악은 exempt 목록을 비워 수수료 요구를 늘리는 것뿐이며, 그 경우에도 실행은 되돌려질 뿐
 * 돈이 소유자에게 흘러가지 않는다.
 */
contract DeSpellFeeHook {
    // ── 상수 ────────────────────────────────────────────────────────────────

    /// @notice ERC-7579 훅 모듈 타입 번호.
    uint256 internal constant MODULE_TYPE_HOOK = 4;

    /// @notice 요율 상한 100bps(1%). G2(수수료 중립성)가 정한 균일 요율의 천장이다.
    uint16 internal constant MAX_FEE_BPS = 100;

    /// @notice bps 분모.
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @notice 한 배치에서 잔액을 읽을 서로 다른 대상 주소의 최대 개수.
    ///         넘으면 되돌린다. 조용히 잘라내면 21번째 대상으로 수수료를 피할 수 있다.
    uint256 internal constant MAX_TARGETS = 20;

    /// @notice balanceOf 탐침 한 번에 허용하는 가스. 악의적 대상이 배치 전체의 가스를
    ///         태우지 못하게 막는다. 탐침이 실패하면 그 대상은 토큰이 아닌 것으로 본다.
    uint256 internal constant BALANCE_PROBE_GAS = 100_000;

    /// @dev Kernel v3.3 execute(bytes32,bytes).
    bytes4 internal constant SELECTOR_EXECUTE = 0xe9ae5c53;

    /// @dev Kernel v3.3 executeFromExecutor(bytes32,bytes).
    bytes4 internal constant SELECTOR_EXECUTE_FROM_EXECUTOR = 0xd691c964;

    /// @dev ERC-20 balanceOf(address).
    bytes4 internal constant SELECTOR_BALANCE_OF = 0x70a08231;

    /// @dev ExecMode 첫 바이트(callType). Kernel types/Constants.sol과 같은 값이다.
    bytes1 internal constant CALLTYPE_SINGLE = 0x00;
    bytes1 internal constant CALLTYPE_BATCH = 0x01;
    bytes1 internal constant CALLTYPE_DELEGATECALL = 0xff;

    // ── 자료형 ──────────────────────────────────────────────────────────────

    /// @notice 계정별 수수료 설정. feeRecipient가 0이면 설치되지 않은 계정이다.
    struct Config {
        address feeRecipient;
        uint16 feeBps;
    }

    /// @notice Kernel 배치 원소. Kernel types/Structs.sol의 Execution과 같은 배치다.
    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    /// @notice preCheck가 찍은 토큰 하나의 잔액 스냅숏. token이 0이면 네이티브다.
    struct Snapshot {
        address token;
        uint256 accountBalance;
        uint256 recipientBalance;
        uint256 exemptBalance;
    }

    // ── 저장소 ──────────────────────────────────────────────────────────────

    /// @notice 계정별 수수료 설정.
    mapping(address account => Config config) public configOf;

    /// @notice 예외 대상. 여기로 흘러간 금액은 수수료 기준(base)에서 빼 준다.
    ///         DeFi 예치(ERC-4626 금고 등)가 0 수수료인 이유가 이 목록이다.
    mapping(address target => bool allowed) public exempt;

    /// @notice exempt 목록 관리 키. 배포자가 첫 소유자다.
    address public owner;

    // ── 이벤트 ──────────────────────────────────────────────────────────────

    event FeeChecked(
        address indexed account, address indexed token, uint256 base, uint256 required, uint256 paid
    );
    event FeeConfigured(address indexed account, address feeRecipient, uint16 feeBps);
    event FeeConfigCleared(address indexed account);
    event ExemptSet(address indexed target, bool allowed);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ── 오류 ────────────────────────────────────────────────────────────────

    error NotOwner();
    error ZeroAddress();
    error FeeBpsTooHigh(uint16 feeBps);
    error InvalidInstallData();
    error DelegateCallRejected();
    error MalformedExecution();
    error TooManyTargets(uint256 count);
    error HookDataMismatch();
    error FeeMissing(address token, uint256 required, uint256 paid);

    // ── 소유자 ──────────────────────────────────────────────────────────────

    constructor() {
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// @notice 예외 대상을 넣고 뺀다. 예외 대상으로 흘러간 금액은 수수료 기준에서 빠진다.
    function setExempt(address target, bool allowed) external onlyOwner {
        if (target == address(0)) revert ZeroAddress();
        exempt[target] = allowed;
        emit ExemptSet(target, allowed);
    }

    // ── ERC-7579 모듈 규약 ──────────────────────────────────────────────────

    /// @param data abi.encode(address feeRecipient, uint16 feeBps).
    ///        같은 계정이 다시 부르면 설정을 덮어쓴다. 계정 자신만 자기 설정을 바꿀 수 있고
    ///        되돌리기보다 갱신이 실행 경로를 단순하게 만든다.
    function onInstall(bytes calldata data) external payable {
        if (data.length != 64) revert InvalidInstallData();
        (address feeRecipient, uint16 feeBps) = abi.decode(data, (address, uint16));
        if (feeRecipient == address(0)) revert ZeroAddress();
        if (feeBps > MAX_FEE_BPS) revert FeeBpsTooHigh(feeBps);
        configOf[msg.sender] = Config({feeRecipient: feeRecipient, feeBps: feeBps});
        emit FeeConfigured(msg.sender, feeRecipient, feeBps);
    }

    function onUninstall(bytes calldata) external payable {
        delete configOf[msg.sender];
        emit FeeConfigCleared(msg.sender);
    }

    function isModuleType(uint256 typeId) external pure returns (bool) {
        return typeId == MODULE_TYPE_HOOK;
    }

    function isInitialized(address account) external view returns (bool) {
        return configOf[account].feeRecipient != address(0);
    }

    // ── 훅 본체 ─────────────────────────────────────────────────────────────

    /**
     * @notice 배치 실행 직전에 관련 잔액을 찍는다.
     * @dev 첫 인자(Kernel을 호출한 주소)는 쓰지 않는다. 위 주석 4번을 보라.
     * @return hookData 빈 바이트면 postCheck가 아무것도 검사하지 않는다.
     */
    function preCheck(address, uint256, bytes calldata msgData)
        external
        payable
        returns (bytes memory hookData)
    {
        Config memory config = configOf[msg.sender];
        // 설정이 없는 계정은 검사 대상이 아니다. 훅이 다른 계정에 붙어 있어도 통과시킨다.
        if (config.feeRecipient == address(0)) return "";
        if (msgData.length < 68) return "";

        bytes4 selector = bytes4(msgData[0:4]);
        if (selector != SELECTOR_EXECUTE && selector != SELECTOR_EXECUTE_FROM_EXECUTOR) return "";

        (bytes32 mode, bytes calldata executionCalldata) = _parseExecuteArguments(msgData);
        bytes1 callType = bytes1(mode);

        // delegatecall은 계정 저장소를 통째로 넘기는 경로라 잔액 비교가 의미를 잃는다. 거부한다.
        if (callType == CALLTYPE_DELEGATECALL) revert DelegateCallRejected();

        address[] memory targets;
        if (callType == CALLTYPE_SINGLE) {
            targets = _singleTarget(executionCalldata);
        } else if (callType == CALLTYPE_BATCH) {
            targets = _batchTargets(executionCalldata);
        } else {
            // static(0xfe) 등 값이 움직이지 않는 모드는 잴 것이 없다.
            return "";
        }

        address[] memory exemptTargets = _exemptSubset(targets);
        Snapshot[] memory snapshots =
            _snapshot(targets, msg.sender, config.feeRecipient, exemptTargets);

        return abi.encode(msg.sender, config.feeRecipient, config.feeBps, exemptTargets, snapshots);
    }

    /**
     * @notice 배치 실행 직후 같은 잔액을 다시 읽어 수수료가 들어왔는지 확인한다.
     * @dev 토큰별 산식은 다음과 같다. 음수는 전부 0으로 자른다.
     *      netOut   = accountPre - accountPost
     *      feePaid  = recipientPost - recipientPre
     *      exemptIn = exemptPost - exemptPre
     *      base     = netOut - feePaid - exemptIn
     *      required = ceil(base * feeBps / 10000)
     *      feePaid < required 이면 되돌린다.
     */
    function postCheck(bytes calldata hookData) external payable {
        if (hookData.length == 0) return;

        (
            address account,
            address feeRecipient,
            uint16 feeBps,
            address[] memory exemptTargets,
            Snapshot[] memory snapshots
        ) = abi.decode(hookData, (address, address, uint16, address[], Snapshot[]));

        if (account != msg.sender) revert HookDataMismatch();

        uint256 length = snapshots.length;
        for (uint256 i = 0; i < length; ++i) {
            _settle(snapshots[i], account, feeRecipient, feeBps, exemptTargets);
        }
    }

    /// @dev 토큰 하나를 정산한다. postCheck에서 떼어 낸 이유는 지역 변수를 한 프레임에
    ///      모으면 solc 0.8.28 레거시 파이프라인에서 스택이 넘치기 때문이다.
    function _settle(
        Snapshot memory pre,
        address account,
        address feeRecipient,
        uint16 feeBps,
        address[] memory exemptTargets
    ) private {
        uint256 base;
        uint256 feePaid;
        {
            (bool measurable, uint256 accountPost, uint256 recipientPost, uint256 exemptPost) =
                _readTriple(pre.token, account, feeRecipient, exemptTargets);
            // 실행 도중 토큰이 읽히지 않게 됐다면 잴 수 없다. 자금을 가두지 않기 위해 통과시킨다.
            if (!measurable) return;

            base = accountPost >= pre.accountBalance ? 0 : pre.accountBalance - accountPost;
            feePaid = recipientPost <= pre.recipientBalance ? 0 : recipientPost - pre.recipientBalance;
            uint256 exemptIn = exemptPost <= pre.exemptBalance ? 0 : exemptPost - pre.exemptBalance;

            base = base > feePaid ? base - feePaid : 0;
            base = base > exemptIn ? base - exemptIn : 0;
        }

        uint256 required =
            base == 0 || feeBps == 0 ? 0 : (base * feeBps + BPS_DENOMINATOR - 1) / BPS_DENOMINATOR;

        emit FeeChecked(account, pre.token, base, required, feePaid);
        if (feePaid < required) revert FeeMissing(pre.token, required, feePaid);
    }

    // ── calldata 파서 ───────────────────────────────────────────────────────

    /// @dev execute(bytes32,bytes)와 executeFromExecutor(bytes32,bytes)의 인자 배치는 같다.
    ///      [4:36] mode, [36:68] bytes 인자의 오프셋, 그 자리에 길이 32바이트 + 본문.
    function _parseExecuteArguments(bytes calldata msgData)
        private
        pure
        returns (bytes32 mode, bytes calldata executionCalldata)
    {
        mode = bytes32(_word(msgData, 4));
        uint256 tail = 4 + _word(msgData, 36);
        uint256 length = _word(msgData, tail);
        uint256 start = tail + 32;
        if (start + length > msgData.length) revert MalformedExecution();
        executionCalldata = msgData[start:start + length];
    }

    /// @dev 단건 모드: abi.encodePacked(address target, uint256 value, bytes callData).
    function _singleTarget(bytes calldata executionCalldata)
        private
        pure
        returns (address[] memory targets)
    {
        if (executionCalldata.length < 52) revert MalformedExecution();
        targets = new address[](1);
        targets[0] = address(uint160(_word(executionCalldata, 0) >> 96));
    }

    /// @dev 배치 모드: abi.encode(Execution[]). callData 본문은 복사하지 않고 target 자리만 읽는다.
    function _batchTargets(bytes calldata executionCalldata)
        private
        pure
        returns (address[] memory targets)
    {
        uint256 arrayOffset = _word(executionCalldata, 0);
        uint256 count = _word(executionCalldata, arrayOffset);
        uint256 headStart = arrayOffset + 32;

        address[] memory found = new address[](MAX_TARGETS);
        uint256 unique = 0;

        for (uint256 i = 0; i < count; ++i) {
            uint256 elementOffset = _word(executionCalldata, headStart + i * 32);
            address target = address(uint160(_word(executionCalldata, headStart + elementOffset)));
            if (target == address(0)) continue;

            bool seen = false;
            for (uint256 j = 0; j < unique; ++j) {
                if (found[j] == target) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (unique == MAX_TARGETS) revert TooManyTargets(unique + 1);
            found[unique] = target;
            unique += 1;
        }

        targets = new address[](unique);
        for (uint256 i = 0; i < unique; ++i) {
            targets[i] = found[i];
        }
    }

    /// @dev 대상 목록에서 예외 대상만 추린다.
    function _exemptSubset(address[] memory targets)
        private
        view
        returns (address[] memory exemptTargets)
    {
        uint256 length = targets.length;
        address[] memory found = new address[](length);
        uint256 count = 0;
        for (uint256 i = 0; i < length; ++i) {
            if (exempt[targets[i]]) {
                found[count] = targets[i];
                count += 1;
            }
        }
        exemptTargets = new address[](count);
        for (uint256 i = 0; i < count; ++i) {
            exemptTargets[i] = found[i];
        }
    }

    /// @dev 네이티브 하나 + 토큰으로 판정된 대상들의 잔액을 찍는다.
    function _snapshot(
        address[] memory targets,
        address account,
        address feeRecipient,
        address[] memory exemptTargets
    ) private view returns (Snapshot[] memory snapshots) {
        uint256 length = targets.length;
        Snapshot[] memory buffer = new Snapshot[](length + 1);
        uint256 count = 0;

        // 네이티브는 언제나 잰다. 대상 목록과 무관하게 값이 움직일 수 있다.
        buffer[0] = Snapshot({
            token: address(0),
            accountBalance: account.balance,
            recipientBalance: feeRecipient.balance,
            exemptBalance: _nativeSum(exemptTargets)
        });
        count = 1;

        for (uint256 i = 0; i < length; ++i) {
            address token = targets[i];
            (bool measurable, uint256 accountBalance, uint256 recipientBalance, uint256 exemptBalance)
            = _readTriple(token, account, feeRecipient, exemptTargets);
            if (!measurable) continue;
            buffer[count] = Snapshot({
                token: token,
                accountBalance: accountBalance,
                recipientBalance: recipientBalance,
                exemptBalance: exemptBalance
            });
            count += 1;
        }

        snapshots = new Snapshot[](count);
        for (uint256 i = 0; i < count; ++i) {
            snapshots[i] = buffer[i];
        }
    }

    /// @dev 한 토큰에 대해 계정·수취인·예외 대상 합계를 한 번에 읽는다.
    ///      token이 0이면 네이티브 잔액이고 언제나 잴 수 있다.
    function _readTriple(
        address token,
        address account,
        address feeRecipient,
        address[] memory exemptTargets
    )
        private
        view
        returns (bool measurable, uint256 accountBalance, uint256 recipientBalance, uint256 exemptBalance)
    {
        if (token == address(0)) {
            return (true, account.balance, feeRecipient.balance, _nativeSum(exemptTargets));
        }

        bool ok;
        (ok, accountBalance) = _balanceOf(token, account);
        if (!ok) return (false, 0, 0, 0);
        (ok, recipientBalance) = _balanceOf(token, feeRecipient);
        if (!ok) return (false, 0, 0, 0);

        uint256 length = exemptTargets.length;
        for (uint256 i = 0; i < length; ++i) {
            uint256 balance;
            (ok, balance) = _balanceOf(token, exemptTargets[i]);
            if (!ok) return (false, 0, 0, 0);
            exemptBalance += balance;
        }
        measurable = true;
    }

    function _nativeSum(address[] memory accounts) private view returns (uint256 total) {
        uint256 length = accounts.length;
        for (uint256 i = 0; i < length; ++i) {
            total += accounts[i].balance;
        }
    }

    /// @dev balanceOf(address) staticcall. 실패하거나 32바이트가 아닌 것을 돌려주면 토큰이 아니다.
    function _balanceOf(address token, address holder) private view returns (bool ok, uint256 balance) {
        (bool success, bytes memory returned) =
            token.staticcall{gas: BALANCE_PROBE_GAS}(abi.encodeWithSelector(SELECTOR_BALANCE_OF, holder));
        if (!success || returned.length != 32) return (false, 0);
        return (true, abi.decode(returned, (uint256)));
    }

    /// @dev calldata의 offset 자리에서 32바이트를 읽는다. 범위를 넘으면 되돌린다.
    function _word(bytes calldata data, uint256 offset) private pure returns (uint256 value) {
        if (offset + 32 > data.length) revert MalformedExecution();
        assembly {
            value := calldataload(add(data.offset, offset))
        }
    }
}
