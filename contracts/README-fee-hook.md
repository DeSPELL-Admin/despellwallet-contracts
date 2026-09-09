# DeSpellFeeHook 설치 규격 (ACCT-02)

Kernel v3.3(`accountId` = `kernel.advanced.v0.3.3`) 소스에서 직접 확인한 사실만 적는다.
TypeScript 쪽(`lib/account/modules.ts`, `features/account/passkey-account.ts`)이 인코더를
맞출 때 이 문서가 기준이다. 문서 계약상 이 파일은 임시 인계용이며, ACCT-02가 병합되면
내용은 `docs/reference/ENGINEERING.md` 6장으로 옮기고 이 파일은 지운다.

## 1. 훅은 단독 설치로는 절대 돌지 않는다

`Kernel.installModule(4, hook, initData)`는 `IHook(module).onInstall(initData)`만 강제로
부르고 이벤트를 찍는다. 어떤 저장소에도 훅을 등록하지 않는다. Kernel v3.3 `Kernel.sol`의
해당 분기 주석이 직접 그렇게 적어 두었다("kernel does not support independent hook install").
따라서 모듈 타입 4로 설치하는 경로만 태우면 `preCheck`는 영원히 호출되지 않는다.

훅이 실제로 도는 자리는 셋뿐이다.

| 자리 | 저장소 | 언제 도는가 |
| --- | --- | --- |
| 검증자에 묶인 훅 | `ValidationStorage.validationConfig[vId].hook` | 그 검증자로 서명한 UserOperation이 `executeUserOp`로 들어올 때 |
| 실행자에 묶인 훅 | `executorConfig[executor].hook` | 그 실행자가 `executeFromExecutor`를 부를 때 |
| 폴백 셀렉터에 묶인 훅 | `selectorConfig[selector].hook` | 그 셀렉터로 폴백이 탈 때 |

DeSpell은 첫 번째 자리(패스키 검증자)만 쓴다.

## 2. 검증자에 묶는 두 가지 방법

### (a) 루트 검증자에 묶기 (패스키 검증자가 루트인 현재 구조)

계정 생성 calldata가 부르는 함수다.

```solidity
function initialize(
    ValidationId _rootValidator,   // bytes21: 0x01 + validator 주소 20바이트
    IHook hook,                    // 훅 주소. address(0)이면 address(1)로 바뀌어 "훅 없음"
    bytes calldata validatorData,  // 검증자 onInstall 인자
    bytes calldata hookData,       // 1바이트 플래그 + 훅 onInstall 인자
    bytes[] calldata initConfig
) external;
```

이미 배포된 계정이면 다음으로 바꿔 끼운다.

```solidity
function changeRootValidator(
    ValidationId _rootValidator,
    IHook hook,
    bytes calldata validatorData,
    bytes calldata hookData
) external payable onlyEntryPointOrSelfOrRoot;
```

주의: `changeRootValidator`는 `validationConfig[_rootValidator].hook`이 아직 0일 때만
`_installValidation`을 부른다. 즉 **이미 설치된 루트 검증자에 훅만 새로 붙일 수는 없다.**
같은 패스키 검증자를 그대로 두고 훅만 추가하려면 (b)로 가야 한다.

### (b) 비루트 검증자로 설치하며 훅을 함께 묶기

```solidity
Kernel.installModule(1, validator, initData)
```

`initData`의 배치는 다음과 같다(Kernel `Kernel.sol`의 `MODULE_TYPE_VALIDATOR` 분기).

```
initData = abi.encodePacked(
    bytes20(hookAddress),                                   // 앞 20바이트
    abi.encode(validatorData, hookData, selectorData)       // 그 뒤는 표준 ABI 인코딩
)
```

- `validatorData`: 검증자 `onInstall` 인자.
- `hookData`: **첫 1바이트가 플래그**이고 Kernel은 `hook.onInstall(hookData[1:])`을 부른다.
  플래그가 `0xff`이면 이미 초기화됐어도 강제로 다시 부른다. 훅이 초기화되지 않은 상태면
  플래그 값과 무관하게 부른다. `hookData`가 0바이트면 `hookData[1:]`에서 되돌아가므로
  **최소 1바이트는 있어야 한다.**
- `selectorData`: 길이가 정확히 4바이트일 때만 그 셀렉터를 이 검증자에 허용한다.
  훅이 붙은 비루트 검증자는 UserOperation의 `callData`가 반드시
  `executeUserOp(...)`로 시작해야 하고, `callData[4:8]`(안쪽 셀렉터)이 허용 목록에
  있어야 한다. 그러니 `selectorData = 0xe9ae5c53`(`execute(bytes32,bytes)`)을 넣는다.

정리하면 DeSpell이 만들 `hookData`는 이렇다.

```ts
const hookData = concatHex(["0xff", encodeAbiParameters(
  [{ type: "address" }, { type: "uint16" }],
  [feeRecipient, feeBps],
)]);
```

즉 훅의 `onInstall`이 받는 `data`는 `abi.encode(address feeRecipient, uint16 feeBps)`이며
길이가 정확히 64바이트여야 한다(아니면 `InvalidInstallData`).

### 설치 여부 확인

`Kernel.isModuleInstalled(1, validator, "0x")`는 `validationConfig[vId].hook != 0`을 본다.
훅 자체를 물어보려면(`isModuleInstalled(4, hook, ...)`) Kernel v3.3은 언제나 `false`를
돌려준다(그 분기가 없다). 훅 설치 여부는 훅 쪽 `isInitialized(account)`로 확인해야 한다.

## 3. preCheck가 받는 값

```solidity
function preCheck(address msgSender, uint256 msgValue, bytes calldata msgData)
    external payable returns (bytes memory hookData);
function postCheck(bytes calldata hookData) external payable;
```

둘 다 `payable`이다(ERC-7579 `IHook` 원문 그대로). Kernel은 값을 실어 보내지 않는다.

- **훅 입장의 `msg.sender`는 Kernel 계정 자신이다.** 훅은 계정별 설정을
  `configOf[msg.sender]`에서 읽는다.
- **첫 인자 `msgSender`는 Kernel을 호출한 쪽이다.** 4337 경로에서는 EntryPoint이고,
  `executeFromExecutor` 경로에서는 실행자 모듈 주소다. 검증자 주소가 아니다.
  신뢰 근거가 되지 않으므로 `DeSpellFeeHook`은 이 인자를 쓰지 않는다.
- `msgData`의 모양은 경로마다 다르다.
  - `executeUserOp` 경로: Kernel이 `userOp.callData[4:]`를 넘긴다. 바깥
    `executeUserOp` 셀렉터만 벗겨진 상태라 `execute(bytes32,bytes)` calldata가
    자기 셀렉터 `0xe9ae5c53`부터 통째로 들어온다.
  - `executeFromExecutor` 경로: Kernel이 `msg.data`를 그대로 넘긴다. 셀렉터는
    `0xd691c964`.
  - 두 함수의 인자 배치가 `(bytes32 mode, bytes executionCalldata)`로 같아서 훅은
    파서 하나로 읽는다.
- `mode`의 첫 바이트가 callType이다. `0x00` 단건, `0x01` 배치, `0xfe` static,
  `0xff` delegatecall. 훅은 `0xff`를 `DelegateCallRejected`로 되돌리고, `0xfe`는
  값이 움직이지 않으므로 빈 `hookData`로 통과시킨다.

## 4. 훅 ABI (요약)

```
onInstall(bytes data) payable                 data = abi.encode(address feeRecipient, uint16 feeBps)
onUninstall(bytes) payable
isModuleType(uint256 typeId) pure -> bool     4만 true
isInitialized(address account) view -> bool
preCheck(address, uint256, bytes msgData) payable -> bytes hookData
postCheck(bytes hookData) payable
configOf(address account) view -> (address feeRecipient, uint16 feeBps)
exempt(address target) view -> bool
owner() view -> address
setExempt(address target, bool allowed)       owner 전용
transferOwnership(address newOwner)           owner 전용

event FeeChecked(address indexed account, address indexed token, uint256 base, uint256 required, uint256 paid)
event FeeConfigured(address indexed account, address feeRecipient, uint16 feeBps)
event FeeConfigCleared(address indexed account)
event ExemptSet(address indexed target, bool allowed)
event OwnershipTransferred(address indexed previousOwner, address indexed newOwner)

error NotOwner()
error ZeroAddress()
error FeeBpsTooHigh(uint16 feeBps)
error InvalidInstallData()
error DelegateCallRejected()
error MalformedExecution()
error TooManyTargets(uint256 count)
error HookDataMismatch()
error FeeMissing(address token, uint256 required, uint256 paid)
```

`hookData`(preCheck 반환값)의 인코딩은 다음과 같다. postCheck가 그대로 되받는다.

```
abi.encode(
  address account,
  address feeRecipient,
  uint16  feeBps,
  address[] exemptTargets,
  (address token, uint256 accountBalance, uint256 recipientBalance, uint256 exemptBalance)[] snapshots
)
```

`token`이 `address(0)`인 스냅숏이 네이티브이며 언제나 0번 자리에 들어간다.

## 5. 산식

토큰마다 아래를 계산한다. 음수는 전부 0으로 자른다.

```
netOut   = accountPre - accountPost
feePaid  = recipientPost - recipientPre
exemptIn = Σ(exemptPost - exemptPre)
base     = netOut - feePaid - exemptIn
required = ceil(base * feeBps / 10000)
feePaid < required 이면 FeeMissing(token, required, feePaid)로 실행 전체를 되돌린다.
```

TypeScript의 `feeAmountFor(outflow, feeBps)`는 같은 올림을 써야 한다.
`(outflow * BigInt(feeBps) + 9999n) / 10000n`.

## 6. 상한과 판정 규칙

- 요율 상한 100bps(1%). `onInstall`이 넘는 값을 `FeeBpsTooHigh`로 거부한다.
- 한 배치에서 서로 다른 대상 주소는 최대 20개. 21개째에서 `TooManyTargets`로
  되돌린다. 조용히 잘라내면 21번째 대상으로 수수료를 피할 수 있어서 자른다.
- 토큰 판정은 `balanceOf(address)` staticcall이다. 실패하거나 반환이 32바이트가
  아니면 토큰이 아닌 것으로 보고 건너뛴다. 탐침 한 번당 가스를 100,000으로 묶어
  악의적 대상이 배치 전체의 가스를 태우지 못하게 했다.
- postCheck 시점에 잔액을 못 읽게 된 토큰은 되돌리지 않고 건너뛴다. 자금을 가두는
  쪽보다 수수료를 놓치는 쪽이 낫다.
- 설정이 없는 계정(`isInitialized == false`)은 검사 자체를 하지 않고 통과한다.

## 7. 빌드와 배포

- 빌드: `node scripts/build-fee-hook.mjs` -> `contracts/artifacts/DeSpellFeeHook.json`
  (abi, bytecode, deployedBytecode, metadataHash, bytecodeScan, testContracts).
- solc 0.8.28, optimizer runs 200, **evmVersion cancun**, metadata.bytecodeHash ipfs.
  `contracts/artifacts/DeSpellTestVault4626.json`(dev/structured-intent 브랜치)과 같은
  설정이다.
  cancun을 고른 두 번째 이유는 `tests/fee-hook-contract.test.ts`가 `@ethereumjs/evm` 10을
  `Hardfork.Cancun`으로 띄워 이 바이트코드를 그대로 돌리기 때문이다. PUSH0을 포함해
  cancun 명령어 집합을 그 VM이 전부 해석하므로 하드포크를 낮출 필요가 없었다.
- 배포: `node --experimental-strip-types scripts/deploy-fee-hook.mjs <chainId>`.
  키는 `FEE_HOOK_DEPLOYER_KEY`. 1차는 Base Sepolia(84532)만 쓴다. 이더리움 메인넷(1)은
  가스 때문에 훅을 설치하지 않기로 했으므로 스크립트가 막는다. 배포는 파운더가 돌린다.

## 8. 가스 실측 (@ethereumjs/evm 10, cancun, `EVM.runCall` 실행 가스)

호출 자체의 21,000 고정비와 calldata 비용은 빠진 값이다. 배치는 토큰마다
"거래 전송 + 수수료 전송" 두 호출로 구성했다.

| 서로 다른 토큰 대상 | preCheck | postCheck | 합계 |
| --- | --- | --- | --- |
| 1 | 23,773 | 12,685 | 36,458 |
| 3 | 49,835 | 26,847 | 76,682 |
| 5 | 77,125 | 41,015 | 118,140 |

토큰 하나가 늘 때마다 약 20,400가스가 붙는다. 상한인 20개 대상이면 대략 430,000가스다.
Base 계열에서는 감당할 수준이고, 이더리움 메인넷에서 훅을 쓰지 않기로 한 근거가 이 값이다.

## 9. 관리 키 위험 (1차 시험망 한정)

`owner`(배포자)가 `exempt` 목록을 쥔다. 소유자가 할 수 있는 최악은 예외 목록을 비워
수수료 요구를 늘리는 것이고, 그때도 실행은 되돌려질 뿐 돈이 소유자에게 흘러가지 않는다.
훅은 어떤 경우에도 자금을 옮기지 않는다. 그래도 메인넷으로 넘어가기 전에 소유권을
다중서명으로 옮기거나 예외 목록을 불변으로 굳혀야 한다.
