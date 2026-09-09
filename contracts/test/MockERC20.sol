// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/**
 * @notice 훅 시험용 최소 ERC-20. 실제 배포 대상이 아니고 tests/fee-hook-contract.test.ts가
 *         인프로세스 EVM 안에서만 쓴다. 승인·전체공급 같은 군더더기는 넣지 않았다.
 */
contract MockERC20 {
    mapping(address holder => uint256 amount) private balances;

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
        uint256 current = balances[msg.sender];
        if (current < amount) revert InsufficientBalance();
        balances[msg.sender] = current - amount;
        balances[to] += amount;
        return true;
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
 */
contract MockSink {
    receive() external payable {}
}
