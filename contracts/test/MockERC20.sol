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
