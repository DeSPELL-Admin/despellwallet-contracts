# DeSpellFeeHook v2 설치 규격 (ACCT-01/02)

Kernel v3.3(`accountId` = `kernel.advanced.v0.3.3`) 소스에서 직접 확인한 사실과
2026-09-09 파운더 확정 사항만 적는다. TypeScript 쪽(`lib/account/modules.ts`,
`lib/account/fee-hook.ts`, `features/account/passkey-account.ts`)이 인코더를 맞출 때 이 문서가
기준이다. 문서 계약상 이 파일은 임시 인계용이며, 병합되면 내용은
`docs/reference/ENGINEERING.md` 6장으로 옮기고 이 파일은 지운다.

## 0. v2가 v1과 다른 다섯 가지

| 항목 | v1 | v2 |
| --- | --- | --- |
| 요율 단위 | `uint16 feeBps` (1/10,000) | `uint32 feeRatePpb` (1/1,000,000,000) |
| 정책 위치 | 계정별 `configOf[account]` | 훅 전역 `feeRecipient` + `feeRatePpb`, owner만 변경 |
| hookData | 65바이트(`0xff` + abi.encode(수취인, bps)) | **정확히 1바이트 `0xff`** |
| 배포 | 배포자 nonce 기반 CREATE | CREATE2 결정론 프록시, 전 체인 같은 주소 |
| 낸 수수료 판정 | 수취인 잔액 증가분 | 배치 calldata의 수수료 다리 합 |

바꾼 이유는 하나로 모인다. **사용자의 계정 주소를 영구히 고정하기 위해서다.**
Kernel v3 계정 주소는 (팩토리, 구현, initData, salt)의 순수 함수이고 initData 안에 훅 주소와
hookData가 들어간다. v1처럼 훅 주소가 체인마다 다르고 hookData가 요율을 담고 있으면,
체인마다 주소가 갈리고 **요율을 한 번 바꾸는 순간 기존 사용자까지 새 주소를 받는다.**
저장소 없이 패스키에서 매번 주소를 다시 계산하는 구조라 되돌릴 수 없는 사고다.
v2에서 계정 주소의 입력은 전부 영구 상수다. 패스키 공개키, 검증자 주소, 훅 주소,
상수 hookData, 팩토리·구현 주소, index 0.

요율은 파운더가 다음으로 정했다. 1 ppb = 0.0000001%.

| 등급 | 요율 | ppb |
| --- | --- | --- |
| 스왑·브릿지·예치(상호작용) | 0.25% | 2,500,000 |
| 평범한 전송·배치 전송 | 수수료 없음 | 훅이 검사 자체를 하지 않는다 |
| 이더리움 메인넷 | 명목 0.0000001% | 1, 다만 체인 1에서는 징수하지 않는다 |

bps로는 0.00001% 같은 값을 적을 수 없어서 단위를 ppb로 바꿨다. 상한은 10,000,000 ppb(1%)다.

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

DeSpell은 첫 번째 자리(패스키 검증자)만 쓰고, **계정을 만드는 순간에만** 묶는다.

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

- `hookData`: **첫 1바이트가 플래그**이고 Kernel은 `hook.onInstall(hookData[1:])`을 부른다.
  플래그가 `0xff`이면 이미 초기화됐어도 강제로 다시 부른다. `hookData`가 0바이트면
  `hookData[1:]`에서 되돌아가므로 **최소 1바이트는 있어야 한다.**
- `selectorData`: 길이가 정확히 4바이트일 때만 그 셀렉터를 이 검증자에 허용한다.
  `selectorData = 0xe9ae5c53`(`execute(bytes32,bytes)`)을 넣는다.

**v2의 hookData는 정확히 `0xff` 1바이트다.**

```ts
const hookData = "0xff";
```

훅의 `onInstall`이 받는 `data`는 길이 0이어야 한다. 0이 아니면 `InvalidInstallData`로
되돌린다(v1 인코더가 남아 있다는 뜻이다). 같은 계정이 두 번 설치하려 하면
`AlreadyInstalled`로 되돌린다.

### 설치 여부 확인

`Kernel.isModuleInstalled(1, validator, "0x")`는 `validationConfig[vId].hook != 0`을 본다.
훅 자체를 물어보려면(`isModuleInstalled(4, hook, ...)`) Kernel v3.3은 언제나 `false`를
돌려준다(그 분기가 없다). 훅 설치 여부는 훅 쪽 `isInitialized(account)` 또는
`installed(account)`로 확인해야 한다.

## 3. preCheck가 받는 값

```solidity
function preCheck(address msgSender, uint256 msgValue, bytes calldata msgData)
    external payable returns (bytes memory hookData);
function postCheck(bytes calldata hookData) external payable;
```

둘 다 `payable`이다(ERC-7579 `IHook` 원문 그대로). Kernel은 값을 실어 보내지 않는다.

- **훅 입장의 `msg.sender`는 Kernel 계정 자신이다.** 훅은 설치 여부를
  `installed[msg.sender]`에서 읽는다.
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
- `mode`의 첫 바이트가 callType(`0x00` 단건, `0x01` 배치, `0xfe` static, `0xff` delegatecall),
  둘째 바이트가 execType(`0x00` 기본, `0x01` try)이다.

## 4. v2 판정 규칙 전체

`preCheck`는 위에서 아래로 다음 순서를 따른다. 앞선 줄에서 걸리면 **빈 hookData**를 돌려주고
`postCheck`는 빈 hookData를 받으면 아무것도 하지 않는다.

| # | 조건 | 결과 | 이유 |
| --- | --- | --- | --- |
| 1 | `installed[msg.sender] == false` | 통과(빈 hookData) | 이 훅이 붙지 않은 계정 |
| 2 | `feeRatePpb == 0` | 통과 | 정책을 끄는 스위치 |
| 3 | `block.chainid == 1` | 통과 | 이더리움 메인넷은 훅 가스가 수수료보다 크다 |
| 4 | `msgData.length < 68` | 통과 | 파싱할 것이 없다 |
| 5 | 셀렉터가 `execute`도 `executeFromExecutor`도 아님 | 통과 | 관리 호출(탈출구). 9절 참고 |
| 6 | callType이 `0xff`(delegatecall) | **되돌림** `DelegateCallRejected` | 계정 저장소를 통째로 넘기는 경로라 잔액 비교가 무의미 |
| 7 | execType이 `0x00`이 아님 | **되돌림** `ExecTypeRejected` | `try` 모드는 실패한 호출을 삼켜 calldata와 실제 실행을 어긋나게 만든다 |
| 8 | callType이 단건·배치가 아님(`0xfe` 등) | 통과 | 값이 움직이지 않는다 |
| 9 | 서로 다른 대상이 21개째 | **되돌림** `TooManyTargets` | 조용히 자르면 21번째 대상으로 수수료를 피할 수 있다 |
| 10 | 배치에 **상호작용 호출이 하나도 없음** | 통과 | 평범한 전송에는 수수료가 없다 |
| 11 | 그 밖 | 스냅숏을 찍고 `postCheck`가 검사 | |

### 4.1 무엇이 "평범한 전송"이고 무엇이 "상호작용"인가

호출 하나를 그 `callData`만으로 분류한다.

- **평범한 전송**: `callData`가 비었거나(네이티브 전송), 정확히 68바이트이면서 셀렉터가
  `0xa9059cbb`(`transfer(address,uint256)`)인 호출.
- **상호작용**: 그 밖의 `callData`가 붙은 모든 호출. 길이가 4바이트 미만이어도 상호작용으로
  본다(fail closed). `approve`(`0x095ea7b3`)도 상호작용으로 분류한다. 규칙을 단순하게
  두려는 선택이고, 승인은 값을 옮기지 않으므로 유출이 0이면 요구액도 0이라 결과는 같다.

배치에 상호작용이 **하나도 없으면** 훅은 잔액 탐침을 한 번도 하지 않고 빠진다.
그래서 전송 100건짜리 멀티센드는 수수료가 0이고 훅 비용도 calldata를 훑는 값만 든다.
반대로 상호작용이 하나라도 있으면 **그 배치의 유출 전부**가 수수료 기준이 된다.
전송 두 건과 스왑 한 건을 한 배치에 담으면 전송분까지 기준에 들어간다.

### 4.2 낸 수수료는 배치 calldata에서 센다

v1은 수취인 잔액 증가분을 셌다. 전송 과세 토큰(fee-on-transfer)에서는 수취인이 보낸 양보다
적게 받으므로 정직한 배치가 통째로 되돌아간다. **토큰의 세금과 차단 목록은 우리가 감당할
비용이지 사용자의 자금을 묶을 이유가 아니다.** 그래서 v2는 배치 calldata를 읽어 다음 둘만
합산한다.

- 토큰 `t`에 대한 수수료 다리: 대상이 `t`이고 `callData`가 정확히
  `transfer(feeRecipient, amount)`인 호출의 `amount` 합.
- 네이티브 수수료 다리: 대상이 `feeRecipient`인 호출의 `value` 합.

**수수료 다리는 수취인에게 가는 직접 `transfer`여야 한다.** `transferFrom`도, 중개 컨트랙트를
거치는 경로도, 승인 후 당겨 가는 방식도 세지 않는다. 클라이언트는 이 모양만 만들어야 한다.

calldata를 믿는 대신 지켜야 할 조건이 하나 붙는다. 위 표의 7번, **execType이 기본(`0x00`)이
아닌 배치를 거부하는 것**이다. 기본 모드에서는 한 호출이라도 실패하면 배치 전체가
되돌아가므로, calldata에 있는 수수료 다리는 반드시 실행된 것이다. ZeroDev SDK의 기본값이
`EXEC_TYPE.DEFAULT`라 우리 클라이언트는 영향받지 않는다.

남는 구멍 하나를 밝혀 둔다. `transfer`가 되돌리지 않고 `false`만 돌려주는 토큰이 수취인을
차단하면 수수료가 실제로는 옮겨지지 않는데 배치는 통과한다. 그 경우 **손해는 우리 수수료뿐이고
사용자 자금은 안전하다.** 되돌리는 쪽으로 만들면 차단당한 순간 그 토큰을 가진 모든 사용자의
실행이 막히므로 이쪽을 택했다.

## 5. 산식

토큰마다 아래를 계산한다. 음수는 전부 0으로 자른다.

```
netOut   = accountPre - accountPost            (계정이 실제로 내보낸 양)
feePaid  = preCheck가 calldata에서 센 수수료 다리 합
exemptIn = Σ(exemptPost - exemptPre)           (예외 대상이 받은 양)
base     = netOut - feePaid - exemptIn
required = ceil(base * feeRatePpb / 1e9)
feePaid < required 이면 FeeMissing(token, required, feePaid)로 실행 전체를 되돌린다.
```

TypeScript의 수수료 계산기는 같은 올림을 써야 한다.
`(outflow * BigInt(feeRatePpb) + 999_999_999n) / 1_000_000_000n`.

요율이 0이 아니면 1단위 유출도 최소 1단위를 요구한다(올림이므로). 예시.

| 요율 | 기준(base) | 요구액 |
| --- | --- | --- |
| 2,500,000 ppb (0.25%) | 400,000 | 1,000 |
| 2,500,000 ppb | 1,000 | 3 (2.5의 올림) |
| 100 ppb (0.00001%) | 30,000,000 | 3 |
| 100 ppb | 1 | 1 |

## 6. 상한과 판정 규칙

- 요율 상한 10,000,000 ppb(1%). 생성자와 `setFeePolicy`가 넘는 값을 `FeeRateTooHigh`로 거부한다.
- 한 배치에서 서로 다른 대상 주소는 최대 20개. 21개째에서 `TooManyTargets`로 되돌린다.
- 토큰 판정은 `balanceOf(address)` staticcall이다. 실패하거나 반환이 32바이트가 아니면
  토큰이 아닌 것으로 보고 건너뛴다. 탐침 한 번당 가스를 100,000으로 묶어 악의적 대상이
  배치 전체의 가스를 태우지 못하게 했다.
- postCheck 시점에 잔액을 못 읽게 된 토큰은 되돌리지 않고 건너뛴다. 자금을 가두는 쪽보다
  수수료를 놓치는 쪽이 낫다.
- 예외 대상(`exempt`)으로 흘러간 금액은 기준에서 빠진다. DeFi 예치가 0 수수료인 이유가
  이 목록이며, owner가 `setExempt(address,bool)`로 관리한다.

## 7. 훅 ABI

```
onInstall(bytes data) payable                 data는 길이 0이어야 한다
onUninstall(bytes) payable
isModuleType(uint256 typeId) pure -> bool     4만 true
isInitialized(address account) view -> bool
preCheck(address, uint256, bytes msgData) payable -> bytes hookData
postCheck(bytes hookData) payable

feeRecipient() view -> address
feeRatePpb() view -> uint32
installed(address account) view -> bool
exempt(address target) view -> bool
owner() view -> address

constructor(address initialOwner, address initialFeeRecipient, uint32 initialFeeRatePpb)
setFeePolicy(address recipient, uint32 ratePpb)   owner 전용
setExempt(address target, bool allowed)           owner 전용
transferOwnership(address newOwner)               owner 전용

event FeeChecked(address indexed account, address indexed token, uint256 base, uint256 required, uint256 paid)
event FeePolicyChanged(address feeRecipient, uint32 feeRatePpb)
event FeeHookInstalled(address indexed account)
event FeeHookUninstalled(address indexed account)
event ExemptSet(address indexed target, bool allowed)
event OwnershipTransferred(address indexed previousOwner, address indexed newOwner)

error NotOwner()
error ZeroAddress()
error FeeRateTooHigh(uint32 feeRatePpb)
error InvalidInstallData()
error AlreadyInstalled()
error DelegateCallRejected()
error ExecTypeRejected(bytes1 execType)
error MalformedExecution()
error TooManyTargets(uint256 count)
error HookDataMismatch()
error FeeMissing(address token, uint256 required, uint256 paid)
```

`hookData`(preCheck 반환값)의 인코딩은 다음과 같다. postCheck가 그대로 되받는다.

```
abi.encode(
  address account,
  uint32  feeRatePpb,
  address[] exemptTargets,
  (address token, uint256 accountBalance, uint256 exemptBalance, uint256 feeLeg)[] snapshots
)
```

`token`이 `address(0)`인 스냅숏이 네이티브이며 언제나 0번 자리에 들어간다.
수취인 주소와 수취인 잔액은 더 이상 들어가지 않는다(4.2절).

## 8. CREATE2 주소 결정성

훅은 Arachnid 결정론 배포 프록시 `0x4e59b44847b379578588920cA78FbF26c0B4956C`로 배포한다.
프록시에 보내는 트랜잭션은 다음 한 가지 모양이다.

```
to   = 0x4e59b44847b379578588920cA78FbF26c0B4956C
data = salt(32바이트) ++ creationCode ++ abi.encode(initialOwner, initialFeeRecipient, initialFeeRatePpb)
```

주소는 배포 전에 계산된다.

```
address = keccak256(0xff ++ 프록시주소 ++ salt ++ keccak256(initcode))[12:]
```

- 기본 salt는 `keccak256("despell-fee-hook-v2")` =
  `0x7ac7988b4a64bc132f94cf8da4a4557a28435aa595890101e11d3d6aa5a1880c`.
  배포 스크립트가 실행할 때마다 이 값을 화면에 찍는다.
- **생성자 인자도 initcode의 일부다.** owner·수취인·요율 중 하나라도 체인마다 다르면 주소가
  갈라지고, 훅 주소가 갈라지면 사용자의 계정 주소도 갈라진다.
  `tests/fee-hook-contract.test.ts`의 "생성자 인자가 하나라도 다르면 예측 주소가 갈라진다"가
  그 성질을 못 박는다.
- 재현성. 같은 solc 버전·최적화 설정·메타데이터여야 바이트가 같다. 아티팩트
  `contracts/artifacts/DeSpellFeeHook.json` 하나를 그대로 전 체인에 쓴다.
- **한 방법을 전 체인에 통일해야 한다.** 섞으면 주소가 갈라져 목적 자체를 잃는다. 프록시가
  없는 체인이 있으면 그 체인에 프록시를 먼저 올리거나(Arachnid는 누구나 보낼 수 있는 무열쇠
  트랜잭션이 있다. 다만 EIP-155 이전 형식을 거부하는 체인이 있다) 그 체인을 열지 않는다.
  배포 스크립트가 프록시 코드 유무를 먼저 확인하고 없으면 그 자리에서 멈춘다.

### 파운더 배포 절차 (체인 하나마다)

1. 배포 키 하나(`FEE_HOOK_DEPLOYER_KEY`)를 만들고 대상 체인에 가스를 넣는다.
   배포자는 owner가 되지 않는다. owner는 인자로 정한다.
2. `FEE_HOOK_OWNER`를 정한다. **전 체인에 같은 값을 넣는다.** 이 키가 요율·수취인·예외
   목록을 쥔다.
3. `node scripts/build-fee-hook.mjs`로 아티팩트를 만든다(이미 커밋되어 있으면 생략).
4. 체인마다 한 줄.
   ```
   FEE_HOOK_DEPLOYER_KEY=<key> FEE_HOOK_OWNER=<addr> node scripts/deploy-fee-hook.mjs <chainId>
   ```
   스크립트는 배포 전에 예상 주소를 찍고, 이미 코드가 있으면 "already deployed"로 끝내며,
   배포 뒤에는 런타임 코드와 `owner()`·`feeRecipient()`·`feeRatePpb()`를 대조해 하나라도
   다르면 실패로 끝낸다.
5. 전 체인을 마치면 `FEE_HOOK_OWNER=<addr> node scripts/verify-fee-hook.mjs`로 표를 찍어
   전 체인의 값이 같은지 확인한다. 인자로 체인 번호를 주면 그 체인만 본다.
6. `NEXT_PUBLIC_FEE_HOOK_ADDRESS_<chainId>`에 주소를 넣는다. 전 체인이 같은 값이다.
7. 예외 대상(ERC-4626 금고 등)을 `setExempt(address,bool)`로 등록한다.

#### GIWA Sepolia(91342)도 위 절차를 그대로 쓴다

2026-09-10 확인 결과 이 체인은 스크립트에 손댈 곳이 없다.

- 체인 표에 `giwaSepolia` viem 정의와 공개 RPC `https://sepolia-rpc.giwa.io`가 이미 있어
  `serverRpcUrls(91342)`가 주소를 만들어 준다(운영자 override는 `SERVER_RPC_URL_91342`).
- Arachnid 결정론 배포 프록시 `0x4e59b448...`가 그 체인에 이미 배포돼 있다(69바이트).
- `verify-fee-hook.mjs`의 기본 체인 목록은 체인 표에서 파생하므로 91342가 이미 들어 있다.

그러므로 `FEE_HOOK_DEPLOYER_KEY=<key> FEE_HOOK_OWNER=<addr> node scripts/deploy-fee-hook.mjs
91342` 한 줄이면 다른 체인과 **같은 주소**에 올라간다. 다만 이 체인에는 패스키 검증자가
없으므로 훅만 올려서는 계정이 만들어지지 않는다. 같은 체인에서 `deploy-passkey-validator.mjs`도
함께 돌리고 번들러 주소를 채워야 한다(순서와 전체 그림은
`docs/reference/ENGINEERING.md` 6장 「GIWA 계정 스택 자체 배포(GIWA-ACCT-01)」).

**순서가 중요하다.** Kernel의 `_installHook`은 `IHook(module).onInstall(...)`을 고수준 호출로
부르므로 코드가 없는 주소에 부르면 되돌아간다. 즉 어떤 체인이든 **훅이 배포되기 전에는 그
체인의 첫 UserOperation이 실패한다.** 계정 주소 자체는 훅 배포 여부와 무관하게 이미 정해지므로
주소를 먼저 보여 주고 나중에 배포해도 주소는 변하지 않는다. 규칙은 하나,
**훅 배포 -> 그 체인 열기.**

## 9. 정책 변경 절차와 탈출구

### 9.1 요율 변경 순서

클라이언트가 만드는 수수료 전송과 훅이 요구하는 금액이 어긋나면 그 구간의 실행이 전부
되돌아간다. 안전한 순서가 방향마다 다르다.

- **올릴 때**: 클라이언트 먼저 배포 -> 그다음 `setFeePolicy`.
  (사용자가 더 많이 내고 훅은 아직 적게 요구하므로 통과한다.)
- **내릴 때**: `setFeePolicy` 먼저 -> 그다음 클라이언트 배포.
  (훅이 덜 요구하고 사용자는 아직 더 내므로 통과한다.)

순서를 지키면 실행이 멈추는 구간이 없다. 반대로 하면 그 구간의 실행이 전부 되돌아간다.

### 9.2 수취인은 사실상 영구다

수취인에는 그런 순서가 없다. 클라이언트가 A로 보내는데 훅이 B로 가는 다리만 세면
`feePaid = 0`이라 전부 되돌아간다. 그러니 수취인은 처음에 정하고 바꾸지 않는다.

### 9.3 수취인이 어떤 토큰에서 차단당했을 때 (런북)

USDC·USDT처럼 차단 목록이 있는 토큰이 수취인 주소를 막으면, 그 토큰이 든 배치의 수수료
전송이 되돌아가면서 **그 토큰의 상호작용 배치가 전부 실패한다.** 평범한 전송은 훅이 검사하지
않으므로 그대로 돈다. 대응은 다음 순서다.

1. 새 수취인 주소를 만든다.
2. owner 키로 전 체인에서 `setFeePolicy(새 수취인, 같은 요율)`을 부른다.
   이 구간부터 **옛 수취인으로 다리를 만드는 클라이언트의 상호작용 배치가 전부 실패한다.**
3. 곧바로 새 수취인이 담긴 클라이언트를 배포한다(빌드타임 환경 변수).
4. `verify-fee-hook.mjs`로 전 체인이 새 수취인을 가리키는지 확인한다.

정지 구간은 2번과 3번 사이뿐이고, 그 사이에도 **평범한 전송과 훅 해제는 계속 된다.**
급하면 2번 대신 `setFeePolicy(옛 수취인, 0)`으로 요율을 0으로 내려 수수료를 끄고(전 실행이
통과한다) 여유 있게 3번을 준비해도 된다.

### 9.4 탈출구: 훅을 떼고 자금을 뺀다

`execute`·`executeFromExecutor`가 아닌 셀렉터는 훅이 검사하지 않는다(4절 5번). 그래서
`uninstallModule`·`changeRootValidator` 같은 관리 호출은 **수수료 다리 없이도 지나간다.**
정책이 무엇이든 사용자는 훅을 떼어 낸 뒤 자금을 옮길 수 있다. 훅이 사용자 자금을 가두지
못한다는 성질이 이 한 줄에서 나온다.

## 10. 빌드와 배포

- 빌드: `node scripts/build-fee-hook.mjs` -> `contracts/artifacts/DeSpellFeeHook.json`
  (abi, bytecode, deployedBytecode, metadataHash, bytecodeScan, testContracts).
- solc 0.8.28, optimizer runs 200, **evmVersion cancun**, metadata.bytecodeHash ipfs.
  v1에서 컴파일러 설정을 하나도 바꾸지 않았다. cancun을 고른 두 번째 이유는
  `tests/fee-hook-contract.test.ts`가 `@ethereumjs/evm` 10을 `Hardfork.Cancun`으로 띄워 이
  바이트코드를 그대로 돌리기 때문이다. PUSH0을 포함해 cancun 명령어 집합을 그 VM이 전부
  해석하므로 하드포크를 낮출 필요가 없었다.
- 배포: `node scripts/deploy-fee-hook.mjs <chainId>` (8절).
- 검증: `node scripts/verify-fee-hook.mjs [chainId ...]` (읽기 전용).
- 두 스크립트 모두 RPC는 저장소 관례를 그대로 쓴다. `lib/rpc/server-rpc.ts`의
  `serverRpcUrls(chainId)`이며 우선순위는 `SERVER_RPC_URL_<chainId>` -> Alchemy
  (`ALCHEMY_API_KEY`) -> viem 공개 기본값이다. 그래서 `--env-file=.env.local`을 붙이면
  운영자 지정 RPC가 그대로 쓰이고, 없어도 공개 기본값으로 돈다.

## 11. 가스 실측 (@ethereumjs/evm 10, cancun, `EVM.runCall` 실행 가스)

호출 자체의 21,000 고정비와 calldata 비용은 빠진 값이다. 상호작용 배치는 토큰마다
"라우터 호출 + 수수료 전송" 두 호출로 구성했다.

| 배치 | preCheck | postCheck | 합계 |
| --- | --- | --- | --- |
| 상호작용, 토큰 대상 1개 | 23,014 | 10,811 | 33,825 |
| 상호작용, 토큰 대상 3개 | 50,839 | 21,699 | 72,538 |
| 상호작용, 토큰 대상 5개 | 79,886 | 32,589 | 112,475 |
| 평범한 전송 5건(상호작용 없음) | 19,818 | 0 | 19,818 |
| 체인 1(전 체인 공통 바이트코드) | 1,236 | 0 | 1,236 |

토큰 하나가 늘 때마다 약 19,700가스가 붙는다. 상한인 20개 대상이면 대략 410,000가스다.
v1(토큰 1개 36,458 / 3개 76,682 / 5개 118,140)보다 조금 싸졌다. 수취인 잔액을 더 이상
읽지 않아 토큰마다 `balanceOf` 탐침이 pre·post 각각 한 번씩 줄었기 때문이다.

전송만 든 배치는 잔액 탐침을 한 번도 하지 않지만 calldata를 훑는 값과 저장소 읽기
세 번(`installed`, `feeRatePpb`, `feeRecipient`)은 든다. 그래서 0이 아니라 약 2만 가스다.
체인 1은 저장소 두 번만 읽고 빠지므로 1,236가스다. L2에서 상호작용에 3만~11만 가스를
더 쓰는 것은 감당할 수준이고, 이더리움 메인넷에서 징수하지 않기로 한 근거가 이 표다.

**아직 재지 않은 값 하나.** 훅 플러그인을 넘기면 SDK가 모든 UserOperation의 callData를
`executeUserOp`으로 감싸고, 그 포장은 chainid와 무관하게 항상 켜진다. 포장 자체의 추가
가스(추정 수천 가스)는 아직 실측하지 않았다. 이더리움 메인넷을 열기 전에 재야 한다.

## 12. 관리 키 위험

owner가 요율·수취인·예외 목록을 쥔다. 클라이언트는 수취인을 빌드타임 환경 변수에서 읽고
체인에서 읽지 않으므로, **owner 키가 털려도 자금 탈취는 불가능하고 실행 거부(DoS)만 가능하다.**
최악의 경우 공격자가 요율을 1%로 올리거나 수취인을 자기 주소로 바꿔 상호작용 배치를 전부
되돌리게 만들 수 있다. 그때도 사용자는 평범한 전송으로 자금을 옮길 수 있고(수수료 없음),
훅을 떼는 관리 호출도 그대로 지나간다(9.4절). 훅은 어떤 경우에도 자금을 옮기지 않는다.

이 성질을 지키려면 **클라이언트가 수취인을 체인에서 읽는 설계로 바꾸지 말아야 한다.**
그리고 메인넷 운영 규모가 커지면 owner를 다중서명으로 옮긴다.
