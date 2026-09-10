// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @notice 훅 시험용 최소 ERC-20. 실제 배포 대상이 아니고 tests/fee-hook-contract.test.ts가
 *         인프로세스 EVM 안에서만 쓴다. 전체공급 같은 군더더기는 넣지 않았다.
 */
contract MockERC20 {
    mapping(address holder => uint256 amount) private balances;
    mapping(address holder => mapping(address spender => uint256 amount)) private allowances;

    /// @notice true면 balanceOf가 되돌려진다. postCheck가 잴 수 없는 토큰을 건너뛰는지 본다.
    bool public balanceBroken;

    error InsufficientBalance();
    error InsufficientAllowance();
    error BalanceUnavailable();

    function mint(address to, uint256 amount) external {
        balances[to] += amount;
    }

    function breakBalance(bool broken) external {
        balanceBroken = broken;
    }

    function balanceOf(address holder) external view returns (uint256) {
        if (balanceBroken) revert BalanceUnavailable();
        return balances[holder];
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    /// @notice 승인. 값을 옮기지 않으므로 훅이 재는 유출은 0이다. 스왑 배치의 첫 호출을
    ///         흉내 내려고 둔다.
    function approve(address spender, uint256 amount) external returns (bool) {
        allowances[msg.sender][spender] = amount;
        return true;
    }

    function allowance(address holder, address spender) external view returns (uint256) {
        return allowances[holder][spender];
    }

    /// @notice 승인 한도를 깎으며 옮긴다. 라우터가 계정에서 입력 토큰을 당겨 가는 자리를
    ///         흉내 내려고 둔다.
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowances[from][msg.sender];
        if (allowed < amount) revert InsufficientAllowance();
        allowances[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    /// @notice transfer와 같은 일을 하지만 셀렉터가 다르다. 훅이 "상호작용"으로 분류하는
    ///         호출(스왑 라우터·브릿지·금고 예치 등)을 한 줄로 흉내 내려고 둔다.
    function swapOut(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 current = balances[from];
        if (current < amount) revert InsufficientBalance();
        balances[from] = current - amount;
        balances[to] += amount;
    }
}

/**
 * @notice balanceOf가 32바이트가 아닌 것을 돌려주는 가짜 토큰. 훅이 토큰 아님으로
 *         건너뛰는지 확인한다.
 */
contract MockShortReturn {
    // 어떤 호출에도 8바이트만 돌려준다. 타입 있는 반환값은 solc가 32바이트로 채우기 때문에
    // "32바이트가 아닌 반환"을 만들려면 어셈블리로 직접 길이를 정해야 한다.
    fallback() external {
        assembly {
            mstore(0x00, 1)
            return(0x00, 8)
        }
    }
}

/**
 * @notice 예외 대상 자리에 세우는 최소 금고. 토큰과 네이티브를 받기만 한다.
 *         `deposit()`은 calldata가 붙은 네이티브 이동, 즉 훅이 "상호작용"으로 보는 호출이다.
 */
contract MockSink {
    receive() external payable {}

    function deposit() external payable {}
}

/**
 * @notice 전송에 세금이 붙는 ERC-20. 보낸 사람 잔액은 amount만큼 줄지만 받는 사람은
 *         amount의 99%만 받는다(나머지는 태운다). 수수료를 수취인 잔액 증가분으로 세면
 *         정직한 배치가 되돌아간다는 것을 보이려고 만든 목이다. 훅 v2는 배치 calldata의
 *         transfer 금액을 세므로 이 토큰에서도 통과해야 한다.
 */
contract MockFeeOnTransferERC20 {
    mapping(address holder => uint256 amount) private balances;

    /// @notice 전송 세율 1%.
    uint256 public constant TAX_BPS = 100;

    error InsufficientBalance();

    function mint(address to, uint256 amount) external {
        balances[to] += amount;
    }

    function balanceOf(address holder) external view returns (uint256) {
        return balances[holder];
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function swapOut(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 current = balances[from];
        if (current < amount) revert InsufficientBalance();
        balances[from] = current - amount;
        balances[to] += amount - (amount * TAX_BPS) / 10_000;
    }
}

/**
 * @notice 신뢰 라우터 자리에 세우는 최소 라우터. DeSpell 라우터의 성질 셋을 흉내 낸다.
 *         ① 입력 토큰을 allowance로 당겨 온다.
 *         ② **받은 것을 같은 호출 안에서 전부 내보낸다.** 입력은 DEX로, 출력은 사용자에게.
 *            그래서 호출이 끝나면 라우터의 잔액은 두 토큰 모두 0이다. 훅의 예외 목록
 *            (`setExempt`)이 라우터에는 소용없다는 사실이 이 성질에서 나온다.
 *         ③ `balanceOf`가 없다. 훅의 잔액 탐침이 이 주소를 토큰으로 보지 않는 것이 맞다.
 *         수수료는 이 목이 떼지 않는다. 훅이 이 배치를 검사하지 않는지만 보는 시험용이다.
 */
contract MockRouter {
    /// @notice 유동성을 대는 상대. 입력 토큰은 여기로 가고 출력 토큰은 여기서 온다.
    address public dex;

    function setDex(address value) external {
        dex = value;
    }

    function swap(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut)
        external
        returns (bool)
    {
        MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        MockERC20(tokenIn).transfer(dex, amountIn);
        MockERC20(tokenOut).transferFrom(dex, address(this), amountOut);
        MockERC20(tokenOut).transfer(msg.sender, amountOut);
        return true;
    }
}
