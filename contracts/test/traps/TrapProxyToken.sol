// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// 함정 시험장(DES-531): 교체 가능한 프록시 토큰. EIP-1967 구현 칸을 쓰는 프록시와 그 뒤의 구현 둘(정상, 못 파는 것).
// 관리자가 `upgradeTo`로 구현을 바꾸면 같은 주소의 토큰이 다른 코드가 된다. 로컬 anvil에만 올린다.

/// @notice 구현 바탕. 저장 칸 배치는 두 구현이 같다(교체해도 잔고가 그대로다).
abstract contract TrapProxyTokenBase {
    string public name;
    string public symbol;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address internal issuer;
    bool internal initialized;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function initialize(string calldata name_, string calldata symbol_, uint256 supply, address holder) external {
        require(!initialized, "initialized");
        initialized = true;
        name = name_;
        symbol = symbol_;
        issuer = holder;
        totalSupply = supply;
        balanceOf[holder] = supply;
        emit Transfer(address(0), holder, supply);
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _move(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= value, "allowance");
            allowance[from][msg.sender] = allowed - value;
        }
        _move(from, to, value);
        return true;
    }

    function _move(address from, address to, uint256 value) internal {
        _check(from, to);
        require(balanceOf[from] >= value, "balance");
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
    }

    function _check(address from, address to) internal view virtual {}
}

/// @notice 정상 구현.
contract TrapProxyTokenImpl is TrapProxyTokenBase {}

/// @notice 바꿔 넣는 구현: 발행한 주소 말고는 풀로 팔 수 없다.
contract TrapProxyHoneypotImpl is TrapProxyTokenBase {
    function _check(address from, address to) internal view override {
        require(!(to.code.length > 0 && from != issuer), "no sell");
    }
}

/// @notice EIP-1967 프록시. 관리자만 `upgradeTo`를 부를 수 있고, 나머지 호출은 구현으로 넘긴다.
contract TrapUpgradeableProxy {
    /// @dev bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// @dev bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)
    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    event Upgraded(address indexed implementation);

    constructor(address implementation, bytes memory init) {
        assembly {
            sstore(IMPLEMENTATION_SLOT, implementation)
            sstore(ADMIN_SLOT, caller())
        }
        emit Upgraded(implementation);
        if (init.length > 0) {
            (bool ok,) = implementation.delegatecall(init);
            require(ok, "init");
        }
    }

    function upgradeTo(address implementation) external {
        address admin;
        assembly {
            admin := sload(ADMIN_SLOT)
        }
        require(msg.sender == admin, "admin");
        assembly {
            sstore(IMPLEMENTATION_SLOT, implementation)
        }
        emit Upgraded(implementation);
    }

    fallback() external payable {
        assembly {
            let implementation := sload(IMPLEMENTATION_SLOT)
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), implementation, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}
