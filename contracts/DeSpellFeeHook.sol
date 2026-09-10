// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @title DeSpellFeeHook
 * @notice DeSpell 콘솔이 실행하는 배치에만 붙는 ERC-7579 훅 모듈(type 4)이다.
 *         이 훅은 수수료를 직접 떼지 않는다. 배치 calldata 안에 "수수료 전송"이 들어 있는지
 *         읽고, 배치가 끝난 뒤 계정 잔액을 다시 읽어 그 수수료가 실제 유출에 비해 충분한지만
 *         확인한다. 모자라면 실행 전체를 되돌린다. 사용자 몰래 돈이 움직이는 경로가 이
 *         컨트랙트에는 없다.
 *
 * ## v2에서 바뀐 것과 그 이유 (2026-09-09 파운더 확정)
 *
 * Kernel v3.3의 카운터팩추얼 계정 주소는 (팩토리, 구현, initData, salt)의 순수 함수다.
 * initData 안에 훅 주소와 hookData가 들어가므로, 훅 주소가 체인마다 다르거나 hookData가
 * 정책값을 담고 있으면 **같은 패스키인데도 체인마다 주소가 갈리고 요율을 바꾸는 순간
 * 기존 사용자의 주소까지 바뀐다.** 저장소 없이 패스키에서 매번 주소를 다시 계산하는
 * 구조라 그 변화는 되돌릴 수 없다. v2는 그 입력을 전부 영구 상수로 만든다.
 *
 *  1. **단위가 ppb다.** 요율을 bps(1/10,000)에서 ppb(1/1,000,000,000)로 바꿨다.
 *     파운더가 정한 요율이 스왑·브릿지 0.25%, 전송·배치 전송 0.00001%,
 *     이더리움 메인넷 명목 0.0000001%인데 bps로는 뒤 두 개를 적을 수 없다.
 *     1 ppb = 0.0000001%. 0.25% = 2,500,000 ppb, 0.00001% = 100 ppb, 0.0000001% = 1 ppb.
 *  2. **정책이 계정별 저장소에서 전역 저장소로 옮겨 갔다.** `feeRecipient`와 `feeRatePpb`는
 *     이제 훅 하나에 한 벌뿐이고 owner만 `setFeePolicy`로 바꾼다. 계정별로 남는 상태는
 *     설치 여부 불리언 하나(`installed`)다. 그래서 hookData가 정확히 `0xff` 1바이트로
 *     굳고, 요율을 바꿔도 수취인을 바꿔도 계정 주소가 움직이지 않는다.
 *  3. **생성자가 인자를 받는다.** 배포를 CREATE2 결정론 프록시로 하면 생성자의
 *     `msg.sender`가 프록시라서 owner를 `msg.sender`로 둘 수 없다. 세 인자를 모든 체인에
 *     같은 값으로 넘기면 creation code가 같아지고 주소도 같아진다.
 *  4. **체인 1에서는 검사하지 않는다.** 이더리움 메인넷은 훅 가스가 수수료보다 크다는
 *     것이 파운더 판단이다. 그렇다고 L1만 훅 없이 계정을 만들면 주소가 갈리므로,
 *     같은 바이트코드·같은 주소를 유지한 채 `preCheck`가 체인 1에서 스스로 빈 hookData를
 *     돌려주고 빠진다. 명목 요율은 존재하되 징수는 하지 않는다.
 *  5. **낸 수수료를 수취인 잔액이 아니라 배치 calldata에서 읽는다.** v1은 수취인 잔액의
 *     증가분을 셌다. 그러면 전송 과세 토큰(fee-on-transfer)에서 수취인이 보낸 양보다 적게
 *     받으므로 정직한 배치가 되돌아간다. 토큰의 세금과 차단 목록은 우리가 감당할 비용이지
 *     사용자의 자금을 묶을 이유가 아니다. 그래서 훅은 배치 안의
 *     `transfer(feeRecipient, amount)` 호출과 수취인에게 직접 보내는 네이티브 value만
 *     합산해 "낸 값"으로 삼는다. 수취인 잔액은 이제 읽지 않는다(탐침도 그만큼 줄었다).
 *
 *  6. **평범한 전송에는 수수료가 없다.** 파운더 확정 사항이다. 배치 안의 모든 호출이
 *     "평범한 전송"이면 훅은 아무것도 검사하지 않고 빈 hookData를 돌려준다. 평범한 전송은
 *     둘뿐이다. calldata가 비어 있는 네이티브 전송, 그리고 정확히
 *     `transfer(address,uint256)` 모양인 ERC-20 전송. 그 밖의 calldata가 붙은 호출은 전부
 *     "상호작용"이고, 상호작용이 하나라도 있으면 배치 전체의 유출이 수수료 기준이 된다.
 *     그래서 전송 100건짜리 멀티센드는 수수료도 훅 가스도 0이고, 스왑(approve + 라우터
 *     호출)·브릿지·예치는 검사를 받는다. 승인(`approve`)은 값을 옮기지 않지만 규칙을
 *     단순하게 두려고 상호작용으로 분류한다. 유출이 0이면 요구액도 0이라 결과는 같다.
 *
 * ## v3에서 더한 것 하나: 신뢰 라우터 규칙 (2026-09-10 파운더 확정 FD6)
 *
 * DeSpell 라우터(`ROUTER-01`)는 스왑·브릿지·예치를 거래 한 건으로 실행하면서 그 거래 안에서
 * 수수료를 먼저 뗀다. 그러면 같은 행동에 훅이 또 수수료를 요구하면 안 된다. 원래 계획은
 * 라우터를 예외 목록(`exempt`)에 올리는 것이었는데 **그 방법은 이 훅에서 동작하지 않는다.**
 * 예외 처리는 예외 대상의 잔액 증가분을 기준에서 빼는 방식인데, 라우터는 같은 트랜잭션 안에서
 * 받은 것을 전부 내보내므로 `exemptPost == exemptPre == 0`이고 빼 줄 것이 없다. 계정이
 * 1,000 USDC를 라우터에 보내고 WETH를 돌려받으면 훅은 `base = 1000`으로 보고 수수료 다리가
 * 없다며 `FeeMissing`으로 배치 전체를 되돌린다.
 *
 * 게다가 이 결함은 배치 모양에 따라 나타났다 사라진다. 훅이 잔액을 재는 토큰은 "배치 안에서
 * 호출 대상으로 등장하면서 `balanceOf`에 답하는 주소"뿐이다. 그래서
 * `[approve(USDC, router), router.swap(...)]`은 USDC가 대상으로 등장해 되돌아가고,
 * allowance를 미리 넣어 둔 `[router.swap(...)]`은 잴 토큰이 없어 통과한다. 우연히 통과하는
 * 시험이 합격 보고를 내는 구조라 규칙을 명시적으로 박는 것 외에 안전한 길이 없다.
 *
 * **규칙.** 배치의 상호작용 호출이 **전부** 다음 둘 중 하나이면 훅은 빈 hookData를 돌려주고
 * 스냅숏도 찍지 않는다.
 *
 *   (가) 대상이 `routerTrusted[target] == true`인 호출
 *   (나) `approve(address,uint256)`(셀렉터 `0x095ea7b3`, calldata 정확히 68바이트)이면서
 *        spender가 신뢰 라우터인 호출
 *
 * **"하나라도"가 아니라 "전부"다.** 아니면 `[router.swap(1 wei), evilDex.swap(전액)]`으로
 * 검사를 통째로 건너뛸 수 있다. 평범한 전송과 네이티브 전송은 애초에 상호작용이 아니므로
 * 같은 배치에 섞여 있어도 규칙을 깨지 않는다. 신뢰 라우터가 아닌 spender에게 주는 approve가
 * 하나라도 있으면 그 배치는 v2와 똑같이 검사받는다.
 *
 * **분업.**
 *
 *  | 경로 | 수수료 징수자 | 훅의 역할 |
 *  |---|---|---|
 *  | 라우터를 지나는 스왑·브릿지·예치(모든 지갑 종류) | 라우터 | 서지 않는다(이 규칙으로 통과) |
 *  | 라우터가 없는 체인·아직 안 덮은 프로토콜과 직접 상호작용 | 배치 안의 수수료 다리 | 보험. 다리가 없으면 되돌린다 |
 *  | 전송·배치 전송·모으기 | 없음(무료) | 검사 자체를 하지 않는다 |
 *  | 이더리움 메인넷 | 없음 | `block.chainid == 1`에서 자진 통과 |
 *
 * **왜 지금인가.** 계정 주소는 (팩토리, 구현, initData, salt)의 순수 함수이고 initData 안에
 * 훅 주소가 들어간다. 훅을 새 주소로 다시 배포하는 순간 기존 사용자 전원의 계정 주소가 바뀐다.
 * 훅은 프록시가 아니다. 메인넷 계정이 하나라도 생기기 전이 이 규칙을 넣을 수 있는 마지막
 * 시점이라 지금 넣는다.
 *
 * **운영.** 라우터를 하나 추가하려면 owner가 **체인마다 한 번씩** `setRouterTrusted`를 불러야
 * 한다. 라우터도 CREATE2로 배포해 주소가 전 체인에서 같으므로, 넘기는 주소는 어느 체인에서나
 * 한 값이고 부르는 횟수만 체인 수만큼이다.
 *
 * ## calldata로 수수료를 세기 때문에 생기는 규칙
 *
 *  - **수수료 다리는 수취인에게 가는 직접 `transfer`여야 한다.** `transferFrom`도, 중개
 *    컨트랙트를 거치는 경로도, 승인 후 당겨 가는 방식도 세지 않는다. 계산이 한 줄로
 *    끝나야 하고, 중개가 끼면 "정말 도착했는가"를 다시 잴 수 없기 때문이다.
 *  - **execType이 기본(0x00)이 아닌 배치는 거부한다.** Kernel의 `try` 모드(0x01)는 실패한
 *    호출을 삼킨다. 그러면 수수료 전송이 실패해도 배치가 성공하고, calldata에는 수수료
 *    다리가 남아 있으니 훅이 속는다. 기본 모드에서는 한 호출이라도 실패하면 배치 전체가
 *    되돌아가므로, calldata에 있는 수수료 다리는 반드시 실행된 것이다.
 *    (ZeroDev SDK의 기본값이 `EXEC_TYPE.DEFAULT`라 우리 클라이언트는 영향이 없다.)
 *  - 남는 구멍 하나를 밝혀 둔다. `transfer`가 되돌리지 않고 `false`만 돌려주는 토큰이
 *    수취인을 차단하면 수수료가 실제로는 옮겨지지 않는데 배치는 통과한다. 그 경우
 *    **손해는 우리 수수료뿐이고 사용자 자금은 안전하다.** 되돌리는 쪽으로 만들면 차단당한
 *    순간 그 토큰을 가진 모든 사용자의 실행이 막히므로 이쪽을 택했다.
 *
 * ## Kernel v3.3(accountId "kernel.advanced.v0.3.3")에서 확인한 사실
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
 *     호출한다. hookData가 정확히 1바이트(`0xff`)이므로 이 컨트랙트의 onInstall이 받는
 *     data는 길이 0이다.
 *  4. preCheck(msgSender, msgValue, msgData)의 msg.sender는 훅을 호출하는 Kernel 계정 자신이다.
 *     첫 인자 msgSender는 Kernel을 호출한 쪽(4337 경로에서는 EntryPoint)이라 신뢰 근거가 되지
 *     않으므로 이 컨트랙트는 쓰지 않는다. 설치 여부는 언제나 installed[msg.sender]에서 읽는다.
 *  5. msgData의 모양은 경로마다 다르다.
 *     - executeUserOp 경로: Kernel이 userOp.callData[4:]를 넘긴다. 즉 execute(bytes32,bytes)
 *       calldata가 자기 셀렉터(0xe9ae5c53)부터 통째로 들어온다.
 *     - executeFromExecutor 경로: Kernel이 msg.data를 그대로 넘긴다. 셀렉터는 0xd691c964.
 *     두 함수의 인자 배치가 (bytes32 mode, bytes executionCalldata)로 같아서 파서 하나로 읽는다.
 *  6. execute도 executeFromExecutor도 아닌 셀렉터는 빈 hookData로 통과한다. 그래서
 *     `uninstallModule`·`changeRootValidator` 같은 관리 호출은 수수료 다리 없이도 지나간다.
 *     훅을 떼어 내고 자금을 빼는 탈출구가 언제나 열려 있다는 뜻이다.
 *  7. preCheck/postCheck는 둘 다 payable이지만 Kernel은 값을 실어 보내지 않는다.
 *
 * ## 관리 키 위험
 *
 * owner가 요율·수취인·예외 목록을 쥔다. 클라이언트는 수취인을 빌드타임 환경 변수에서
 * 읽고 체인에서 읽지 않으므로, **owner 키가 털려도 자금 탈취는 불가능하고 실행 거부(DoS)만
 * 가능하다.** 훅은 어떤 경우에도 자금을 옮기지 않는다. 이 성질을 지키려면 클라이언트가
 * 수취인을 체인에서 읽는 설계로 바꾸지 말아야 한다.
 */
contract DeSpellFeeHook {
    // ── 상수 ────────────────────────────────────────────────────────────────

    /// @notice ERC-7579 훅 모듈 타입 번호.
    uint256 internal constant MODULE_TYPE_HOOK = 4;

    /// @notice 요율 상한 10,000,000 ppb(1%). G2(수수료 중립성)가 정한 요율의 천장이다.
    uint32 internal constant MAX_FEE_RATE_PPB = 10_000_000;

    /// @notice ppb 분모. 1 ppb = 10억분의 1 = 0.0000001%.
    uint256 internal constant PPB_DENOMINATOR = 1_000_000_000;

    /// @notice 검사를 건너뛰는 체인. 이더리움 메인넷은 훅 가스가 수수료보다 크다.
    ///         주소를 갈라놓지 않으려고 훅은 그대로 결속하되 preCheck가 스스로 빠진다.
    uint256 internal constant ETHEREUM_MAINNET_CHAIN_ID = 1;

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

    /// @dev ERC-20 transfer(address,uint256). 수수료 다리로 인정하는 유일한 호출이다.
    bytes4 internal constant SELECTOR_TRANSFER = 0xa9059cbb;

    /// @dev transfer(address,uint256) calldata의 정확한 길이. 4 + 32 + 32.
    uint256 internal constant TRANSFER_CALLDATA_LENGTH = 68;

    /// @dev ERC-20 approve(address,uint256). 신뢰 라우터 규칙이 인정하는 유일한 승인 모양이다.
    bytes4 internal constant SELECTOR_APPROVE = 0x095ea7b3;

    /// @dev approve(address,uint256) calldata의 정확한 길이. 4 + 32 + 32.
    uint256 internal constant APPROVE_CALLDATA_LENGTH = 68;

    /// @dev ExecMode 첫 바이트(callType). Kernel types/Constants.sol과 같은 값이다.
    bytes1 internal constant CALLTYPE_SINGLE = 0x00;
    bytes1 internal constant CALLTYPE_BATCH = 0x01;
    bytes1 internal constant CALLTYPE_DELEGATECALL = 0xff;

    /// @dev ExecMode 둘째 바이트(execType). 0x00 기본, 0x01 try. try는 거부한다.
    bytes1 internal constant EXECTYPE_DEFAULT = 0x00;

    // ── 자료형 ──────────────────────────────────────────────────────────────

    /// @notice Kernel 배치 원소. Kernel types/Structs.sol의 Execution과 같은 배치다.
    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    /// @notice calldata에서 읽어 낸 대상 목록과 수수료 다리 합계.
    struct Legs {
        /// @dev 중복을 제거한 호출 대상. 최대 MAX_TARGETS개.
        address[] targets;
        /// @dev targets와 같은 길이. 그 토큰으로 수취인에게 간 transfer 금액의 합.
        uint256[] amounts;
        /// @dev 수취인에게 직접 실어 보낸 네이티브 value의 합.
        uint256 native;
        /// @dev 평범한 전송이 아닌 호출이 하나라도 있었는가. 없으면 검사 자체를 하지 않는다.
        bool interaction;
        /// @dev 그 상호작용 중 신뢰 라우터가 아닌 것이 하나라도 있었는가.
        ///      상호작용이 있는데 이 값이 거짓이면 라우터가 이미 수수료를 뗀 배치라 통과시킨다.
        bool nonRouterInteraction;
    }

    /// @notice preCheck가 찍은 토큰 하나의 상태. token이 0이면 네이티브다.
    struct Snapshot {
        address token;
        uint256 accountBalance;
        uint256 exemptBalance;
        uint256 feeLeg;
    }

    // ── 저장소 ──────────────────────────────────────────────────────────────

    /// @notice 수수료를 받는 주소. 훅 전체에 한 벌이다.
    ///         클라이언트가 만드는 수수료 전송의 목적지와 반드시 같아야 한다.
    ///         다르면 훅이 세는 수수료 다리가 0이라 그 체인의 실행이 전부 되돌아간다.
    ///         그래서 수취인 변경에는 안전한 순서가 없고 사실상 영구다.
    address public feeRecipient;

    /// @notice 요율. 1 ppb = 0.0000001%. 0이면 이 훅은 아무것도 검사하지 않는다.
    uint32 public feeRatePpb;

    /// @notice 계정별로 남는 유일한 상태. 이 훅이 그 계정에 설치됐는가.
    ///         정책값을 담지 않으므로 hookData가 상수 1바이트로 굳고 계정 주소가 고정된다.
    mapping(address account => bool active) public installed;

    /// @notice 예외 대상. 여기로 흘러간 금액은 수수료 기준(base)에서 빼 준다.
    ///         DeFi 예치(ERC-4626 금고 등)가 0 수수료인 이유가 이 목록이다.
    mapping(address target => bool allowed) public exempt;

    /// @notice 신뢰 라우터. 배치의 상호작용이 전부 이 목록의 라우터(또는 그 라우터를 spender로
    ///         하는 approve)이면 훅은 검사하지 않는다. 라우터가 거래 안에서 이미 수수료를
    ///         뗐기 때문이다. 체인마다 owner가 한 번씩 등록해야 한다.
    mapping(address router => bool trusted) public routerTrusted;

    /// @notice 정책과 예외 목록의 관리 키. 생성자 인자로 정한다.
    address public owner;

    // ── 이벤트 ──────────────────────────────────────────────────────────────

    event FeeChecked(
        address indexed account, address indexed token, uint256 base, uint256 required, uint256 paid
    );
    event FeePolicyChanged(address feeRecipient, uint32 feeRatePpb);
    event FeeHookInstalled(address indexed account);
    event FeeHookUninstalled(address indexed account);
    event ExemptSet(address indexed target, bool allowed);
    event RouterTrustSet(address indexed router, bool trusted);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ── 오류 ────────────────────────────────────────────────────────────────

    error NotOwner();
    error ZeroAddress();
    error FeeRateTooHigh(uint32 feeRatePpb);
    error InvalidInstallData();
    error AlreadyInstalled();
    error DelegateCallRejected();
    error ExecTypeRejected(bytes1 execType);
    error MalformedExecution();
    error TooManyTargets(uint256 count);
    error HookDataMismatch();
    error FeeMissing(address token, uint256 required, uint256 paid);

    // ── 생성 ────────────────────────────────────────────────────────────────

    /**
     * @notice 세 인자는 모든 체인에 같은 값을 넘겨야 한다. 생성자 인자는 creation code의
     *         일부라 하나라도 다르면 CREATE2 주소가 갈라지고, 훅 주소가 갈라지면 사용자의
     *         계정 주소도 갈라진다.
     * @param initialOwner 정책·예외 목록 관리 키. CREATE2 프록시로 배포하면 msg.sender가
     *        프록시라서 인자로 받아야 한다.
     * @param initialFeeRecipient 수수료 수취 주소.
     * @param initialFeeRatePpb 초기 요율(ppb).
     */
    constructor(address initialOwner, address initialFeeRecipient, uint32 initialFeeRatePpb) {
        if (initialOwner == address(0)) revert ZeroAddress();
        if (initialFeeRecipient == address(0)) revert ZeroAddress();
        if (initialFeeRatePpb > MAX_FEE_RATE_PPB) revert FeeRateTooHigh(initialFeeRatePpb);
        owner = initialOwner;
        feeRecipient = initialFeeRecipient;
        feeRatePpb = initialFeeRatePpb;
        emit OwnershipTransferred(address(0), initialOwner);
        emit FeePolicyChanged(initialFeeRecipient, initialFeeRatePpb);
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

    /**
     * @notice 요율과 수취인을 바꾼다. 계정 주소에는 영향이 없다.
     * @dev 클라이언트가 만드는 수수료 전송과 훅이 요구하는 금액이 어긋나면 그 구간의 실행이
     *      전부 되돌아가므로 순서가 중요하다.
     *      올릴 때: 클라이언트 먼저 배포, 그다음 이 함수. (사용자가 더 많이 내고 훅은 덜 요구)
     *      내릴 때: 이 함수 먼저, 그다음 클라이언트 배포. (훅이 덜 요구하고 사용자는 더 냄)
     *      수취인 변경에는 그런 순서가 없다. 사실상 영구이며, 바꿔야 하는 상황과 절차는
     *      contracts/README-fee-hook.md 「수취인 차단 대응」에 적어 두었다.
     */
    function setFeePolicy(address recipient, uint32 ratePpb) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        if (ratePpb > MAX_FEE_RATE_PPB) revert FeeRateTooHigh(ratePpb);
        feeRecipient = recipient;
        feeRatePpb = ratePpb;
        emit FeePolicyChanged(recipient, ratePpb);
    }

    /// @notice 예외 대상을 넣고 뺀다. 예외 대상으로 흘러간 금액은 수수료 기준에서 빠진다.
    function setExempt(address target, bool allowed) external onlyOwner {
        if (target == address(0)) revert ZeroAddress();
        exempt[target] = allowed;
        emit ExemptSet(target, allowed);
    }

    /**
     * @notice 신뢰 라우터를 넣고 뺀다. 예외 목록(`setExempt`)과는 다른 장치다.
     *         예외 목록은 "그 대상이 받은 금액을 기준에서 뺀다"이고, 이쪽은
     *         "그 배치는 라우터가 이미 수수료를 뗐으니 검사 자체를 하지 않는다"이다.
     *         라우터는 받은 것을 같은 트랜잭션 안에서 전부 내보내므로 예외 목록으로는
     *         뺄 금액이 잡히지 않아 이 장치가 따로 필요하다.
     * @dev 라우터 주소는 CREATE2라 전 체인에서 같지만, 저장소는 체인마다 따로이므로
     *      **체인마다 한 번씩** 불러야 한다.
     */
    function setRouterTrusted(address router, bool trusted) external onlyOwner {
        if (router == address(0)) revert ZeroAddress();
        routerTrusted[router] = trusted;
        emit RouterTrustSet(router, trusted);
    }

    // ── ERC-7579 모듈 규약 ──────────────────────────────────────────────────

    /**
     * @notice 계정 자신이 부른다. 설정값은 받지 않는다.
     * @param data 반드시 길이 0이어야 한다. Kernel이 hook.onInstall(hookData[1:])을 부르고
     *        클라이언트가 보내는 hookData는 정확히 `0xff` 1바이트이므로 여기에는 빈 바이트가
     *        온다. 길이가 0이 아니면 옛 인코더가 남아 있다는 뜻이라 거부한다.
     * @dev 두 번 설치하면 되돌린다. Kernel은 플래그가 0xff면 이미 초기화된 훅에도 다시
     *      onInstall을 부르므로, 이 되돌림은 "이미 계정이 있는데 다시 결속하려 한다"는
     *      신호다. 조용히 통과시키는 대신 실패로 드러낸다.
     */
    function onInstall(bytes calldata data) external payable {
        if (data.length != 0) revert InvalidInstallData();
        if (installed[msg.sender]) revert AlreadyInstalled();
        installed[msg.sender] = true;
        emit FeeHookInstalled(msg.sender);
    }

    function onUninstall(bytes calldata) external payable {
        delete installed[msg.sender];
        emit FeeHookUninstalled(msg.sender);
    }

    function isModuleType(uint256 typeId) external pure returns (bool) {
        return typeId == MODULE_TYPE_HOOK;
    }

    function isInitialized(address account) external view returns (bool) {
        return installed[account];
    }

    // ── 훅 본체 ─────────────────────────────────────────────────────────────

    /**
     * @notice 배치 실행 직전에 계정·예외 대상의 잔액을 찍고 calldata의 수수료 다리를 센다.
     * @dev 첫 인자(Kernel을 호출한 주소)는 쓰지 않는다. 위 주석 4번을 보라.
     * @return hookData 빈 바이트면 postCheck가 아무것도 검사하지 않는다.
     */
    function preCheck(address, uint256, bytes calldata msgData)
        external
        payable
        returns (bytes memory hookData)
    {
        // 설치되지 않은 계정은 검사 대상이 아니다. 훅이 다른 계정에 붙어 있어도 통과시킨다.
        if (!installed[msg.sender]) return "";

        uint32 ratePpb = feeRatePpb;
        // 요율이 0이면 잴 이유가 없다. 정책을 끄는 스위치이기도 하다.
        if (ratePpb == 0) return "";

        // 이더리움 메인넷은 훅 가스가 수수료보다 크다. 같은 바이트코드·같은 주소를 유지한 채
        // 이 한 줄로 L1 검사 비용을 수백 가스로 떨어뜨린다.
        if (block.chainid == ETHEREUM_MAINNET_CHAIN_ID) return "";

        if (msgData.length < 68) return "";

        // execute도 executeFromExecutor도 아니면 값이 움직이지 않는 관리 호출이다.
        // 훅을 떼어 내는 탈출구가 여기로 지나간다.
        bytes4 selector = bytes4(msgData[0:4]);
        if (selector != SELECTOR_EXECUTE && selector != SELECTOR_EXECUTE_FROM_EXECUTOR) return "";

        (bytes32 mode, bytes calldata executionCalldata) = _parseExecuteArguments(msgData);

        // delegatecall은 계정 저장소를 통째로 넘기는 경로라 잔액 비교가 의미를 잃는다. 거부한다.
        if (mode[0] == CALLTYPE_DELEGATECALL) revert DelegateCallRejected();
        // try 모드는 실패한 호출을 삼켜서 calldata와 실제 실행을 어긋나게 만든다. 거부한다.
        if (mode[1] != EXECTYPE_DEFAULT) revert ExecTypeRejected(mode[1]);

        Legs memory legs;
        if (mode[0] == CALLTYPE_SINGLE) {
            legs = _collectSingle(executionCalldata, feeRecipient);
        } else if (mode[0] == CALLTYPE_BATCH) {
            legs = _collectBatch(executionCalldata, feeRecipient);
        } else {
            // static(0xfe) 등 값이 움직이지 않는 모드는 잴 것이 없다.
            return "";
        }

        // 평범한 전송만 들어 있는 배치는 수수료가 없다. 잔액 탐침도 하지 않고 여기서 끝난다.
        if (!legs.interaction) return "";

        // 신뢰 라우터 규칙(v3). 상호작용이 전부 신뢰 라우터 호출이거나 신뢰 라우터를 spender로
        // 하는 approve이면 라우터가 거래 안에서 이미 수수료를 뗀 것이므로 검사하지 않는다.
        // 하나라도 다른 상호작용이 섞이면 v2와 똑같이 배치 전체를 검사한다.
        if (!legs.nonRouterInteraction) return "";

        address[] memory exemptTargets = _exemptSubset(legs.targets);
        return abi.encode(msg.sender, ratePpb, exemptTargets, _snapshot(legs, msg.sender, exemptTargets));
    }

    /**
     * @notice 배치 실행 직후 계정 잔액을 다시 읽어 수수료가 충분했는지 확인한다.
     * @dev 토큰별 산식은 다음과 같다. 음수는 전부 0으로 자른다.
     *      netOut   = accountPre - accountPost          (계정이 실제로 내보낸 양)
     *      feePaid  = preCheck가 calldata에서 센 수수료 다리 합
     *      exemptIn = exemptPost - exemptPre            (예외 대상이 받은 양)
     *      base     = netOut - feePaid - exemptIn
     *      required = ceil(base * feeRatePpb / 1e9)
     *      feePaid < required 이면 되돌린다.
     *      수취인 잔액은 읽지 않는다. 전송 과세 토큰에서 도착액이 보낸 양보다 적어도
     *      정직한 배치가 되돌아가지 않게 하려는 결정이다(위 주석 5번).
     */
    function postCheck(bytes calldata hookData) external payable {
        if (hookData.length == 0) return;

        (
            address account,
            uint32 ratePpb,
            address[] memory exemptTargets,
            Snapshot[] memory snapshots
        ) = abi.decode(hookData, (address, uint32, address[], Snapshot[]));

        if (account != msg.sender) revert HookDataMismatch();

        uint256 length = snapshots.length;
        for (uint256 i = 0; i < length; ++i) {
            _settle(snapshots[i], account, ratePpb, exemptTargets);
        }
    }

    /// @dev 토큰 하나를 정산한다. postCheck에서 떼어 낸 이유는 지역 변수를 한 프레임에
    ///      모으면 solc 0.8.28 레거시 파이프라인에서 스택이 넘치기 때문이다.
    function _settle(
        Snapshot memory pre,
        address account,
        uint32 ratePpb,
        address[] memory exemptTargets
    ) private {
        uint256 base;
        {
            (bool measurable, uint256 accountPost, uint256 exemptPost) =
                _readPair(pre.token, account, exemptTargets);
            // 실행 도중 토큰이 읽히지 않게 됐다면 잴 수 없다. 자금을 가두지 않기 위해 통과시킨다.
            if (!measurable) return;

            base = accountPost >= pre.accountBalance ? 0 : pre.accountBalance - accountPost;
            uint256 exemptIn = exemptPost <= pre.exemptBalance ? 0 : exemptPost - pre.exemptBalance;

            base = base > pre.feeLeg ? base - pre.feeLeg : 0;
            base = base > exemptIn ? base - exemptIn : 0;
        }

        // 올림이다. 요율이 0이 아니면 1단위 유출도 최소 1단위를 요구한다.
        uint256 required =
            base == 0 ? 0 : (base * ratePpb + PPB_DENOMINATOR - 1) / PPB_DENOMINATOR;

        emit FeeChecked(account, pre.token, base, required, pre.feeLeg);
        if (pre.feeLeg < required) revert FeeMissing(pre.token, required, pre.feeLeg);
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
    function _collectSingle(bytes calldata executionCalldata, address recipient)
        private
        view
        returns (Legs memory legs)
    {
        if (executionCalldata.length < 52) revert MalformedExecution();
        address target = address(uint160(_word(executionCalldata, 0) >> 96));
        bytes calldata callData = executionCalldata[52:];

        legs.targets = new address[](1);
        legs.amounts = new uint256[](1);
        legs.targets[0] = target;
        if (!_isPlainTransfer(callData)) {
            legs.interaction = true;
            if (!_isTrustedRouterCall(target, callData)) legs.nonRouterInteraction = true;
        }
        if (target == recipient) legs.native = _word(executionCalldata, 20);
        legs.amounts[0] = _feeLegAmount(callData, recipient);
    }

    /// @dev 배치 모드: abi.encode(Execution[]). 원소마다 target·value·callData를 읽어
    ///      중복을 지운 대상 목록과 대상별 수수료 다리 합을 만든다.
    function _collectBatch(bytes calldata executionCalldata, address recipient)
        private
        view
        returns (Legs memory legs)
    {
        uint256 count = _word(executionCalldata, _word(executionCalldata, 0));
        uint256 headStart = _word(executionCalldata, 0) + 32;

        address[] memory foundTargets = new address[](MAX_TARGETS);
        uint256[] memory foundAmounts = new uint256[](MAX_TARGETS);
        uint256 unique = 0;

        for (uint256 i = 0; i < count; ++i) {
            uint256 body = headStart + _word(executionCalldata, headStart + i * 32);
            bytes calldata callData = _callDataOf(executionCalldata, body);
            address target = address(uint160(_word(executionCalldata, body)));
            if (!_isPlainTransfer(callData)) {
                legs.interaction = true;
                // 이미 신뢰 라우터가 아닌 상호작용을 봤으면 더 볼 이유가 없다. 규칙이 "전부"라
                // 한 번 깨지면 되돌릴 수 없고, 그만큼 저장소 읽기도 아낀다. 라우터를 하나도
                // 등록하지 않은 체인에서는 배치당 저장소 읽기가 딱 한 번이다.
                if (!legs.nonRouterInteraction && !_isTrustedRouterCall(target, callData)) {
                    legs.nonRouterInteraction = true;
                }
            }

            if (target == address(0)) continue;

            if (target == recipient) legs.native += _word(executionCalldata, body + 32);

            uint256 slot = _slotFor(foundTargets, unique, target);
            if (slot == unique) {
                if (unique == MAX_TARGETS) revert TooManyTargets(unique + 1);
                foundTargets[slot] = target;
                unique += 1;
            }
            foundAmounts[slot] += _feeLegAmount(callData, recipient);
        }

        legs.targets = new address[](unique);
        legs.amounts = new uint256[](unique);
        for (uint256 i = 0; i < unique; ++i) {
            legs.targets[i] = foundTargets[i];
            legs.amounts[i] = foundAmounts[i];
        }
    }

    /// @dev 이미 본 대상이면 그 자리, 처음 보는 대상이면 `unique`를 돌려준다.
    function _slotFor(address[] memory found, uint256 unique, address target)
        private
        pure
        returns (uint256)
    {
        for (uint256 i = 0; i < unique; ++i) {
            if (found[i] == target) return i;
        }
        return unique;
    }

    /// @dev 배치 원소 본문(body)에서 callData 슬라이스를 꺼낸다.
    ///      본문 배치는 [+0] target, [+32] value, [+64] callData 오프셋이다.
    function _callDataOf(bytes calldata executionCalldata, uint256 body)
        private
        pure
        returns (bytes calldata callData)
    {
        uint256 offset = body + _word(executionCalldata, body + 64);
        uint256 length = _word(executionCalldata, offset);
        uint256 start = offset + 32;
        if (start + length > executionCalldata.length) revert MalformedExecution();
        callData = executionCalldata[start:start + length];
    }

    /// @dev 평범한 전송인가. calldata가 비어 있는 네이티브 전송과 정확히
    ///      `transfer(address,uint256)` 모양인 ERC-20 전송만 평범한 전송이다. 그 밖의
    ///      calldata가 붙은 호출은 길이와 무관하게 전부 상호작용으로 본다(fail closed).
    function _isPlainTransfer(bytes calldata callData) private pure returns (bool) {
        if (callData.length == 0) return true;
        if (callData.length != TRANSFER_CALLDATA_LENGTH) return false;
        return bytes4(callData[0:4]) == SELECTOR_TRANSFER;
    }

    /// @dev 신뢰 라우터로 인정하는 상호작용인가. 둘 중 하나여야 참이다.
    ///      (가) 대상 자체가 신뢰 라우터.
    ///      (나) 정확히 `approve(address,uint256)` 모양이고 spender가 신뢰 라우터.
    ///      spender 자리는 32바이트 전체를 보므로 상위 12바이트에 쓰레기가 섞인 인코딩은
    ///      신뢰 라우터로 인정하지 않는다(fail closed. 그 배치는 그냥 검사받는다).
    function _isTrustedRouterCall(address target, bytes calldata callData)
        private
        view
        returns (bool)
    {
        if (routerTrusted[target]) return true;
        if (callData.length != APPROVE_CALLDATA_LENGTH) return false;
        if (bytes4(callData[0:4]) != SELECTOR_APPROVE) return false;
        uint256 spender = _word(callData, 4);
        if (spender > type(uint160).max) return false;
        return routerTrusted[address(uint160(spender))];
    }

    /// @dev 수수료 다리로 인정하는 유일한 모양은 `transfer(recipient, amount)`다.
    ///      길이·셀렉터·수취인이 하나라도 어긋나면 0을 돌려준다. 수취인 자리는 32바이트
    ///      전체를 비교하므로 상위 12바이트에 쓰레기가 섞인 인코딩도 통과하지 못한다.
    function _feeLegAmount(bytes calldata callData, address recipient)
        private
        pure
        returns (uint256)
    {
        if (callData.length != TRANSFER_CALLDATA_LENGTH) return 0;
        if (bytes4(callData[0:4]) != SELECTOR_TRANSFER) return 0;
        if (_word(callData, 4) != uint256(uint160(recipient))) return 0;
        return _word(callData, 36);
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

    /// @dev 네이티브 하나 + 토큰으로 판정된 대상들의 잔액과 수수료 다리를 묶는다.
    function _snapshot(Legs memory legs, address account, address[] memory exemptTargets)
        private
        view
        returns (Snapshot[] memory snapshots)
    {
        uint256 length = legs.targets.length;
        Snapshot[] memory buffer = new Snapshot[](length + 1);

        // 네이티브는 언제나 잰다. 대상 목록과 무관하게 값이 움직일 수 있다.
        buffer[0] = Snapshot({
            token: address(0),
            accountBalance: account.balance,
            exemptBalance: _nativeSum(exemptTargets),
            feeLeg: legs.native
        });
        uint256 count = 1;

        for (uint256 i = 0; i < length; ++i) {
            address token = legs.targets[i];
            (bool measurable, uint256 accountBalance, uint256 exemptBalance) =
                _readPair(token, account, exemptTargets);
            if (!measurable) continue;
            buffer[count] = Snapshot({
                token: token,
                accountBalance: accountBalance,
                exemptBalance: exemptBalance,
                feeLeg: legs.amounts[i]
            });
            count += 1;
        }

        snapshots = new Snapshot[](count);
        for (uint256 i = 0; i < count; ++i) {
            snapshots[i] = buffer[i];
        }
    }

    /// @dev 한 토큰에 대해 계정 잔액과 예외 대상 합계를 읽는다.
    ///      token이 0이면 네이티브 잔액이고 언제나 잴 수 있다.
    function _readPair(address token, address account, address[] memory exemptTargets)
        private
        view
        returns (bool measurable, uint256 accountBalance, uint256 exemptBalance)
    {
        if (token == address(0)) {
            return (true, account.balance, _nativeSum(exemptTargets));
        }

        bool ok;
        (ok, accountBalance) = _balanceOf(token, account);
        if (!ok) return (false, 0, 0);

        uint256 length = exemptTargets.length;
        for (uint256 i = 0; i < length; ++i) {
            uint256 balance;
            (ok, balance) = _balanceOf(token, exemptTargets[i]);
            if (!ok) return (false, 0, 0);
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
