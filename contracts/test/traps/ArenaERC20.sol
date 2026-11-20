// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice 함정 시험장(DES-531)의 ERC-20 바탕. 로컬 anvil(GIWA Sepolia 포크)과, 사람이 정하면 시험망(DES-536 H)에만 올린다.
/// 쓰기 함수는 EIP-20 셋(transfer·approve·transferFrom)뿐이다. 함정은 `_hook`(보내기 앞에서 세금·되돌림을 정함)과 자기 쓰기 함수로 만든다.
/// 이름과 기호는 생성자 인자라 저장 칸에 들고, 같은 빌드면 런타임 코드가 같다(속임수 문제가 이름만 다른 쌍을 이렇게 만든다).
abstract contract ArenaERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    /// @dev 배포한 주소. 세금을 받고, 함정의 예외(유동성 넣기)가 된다. 저장 칸에 둔다(immutable이면 배포한 주소마다 런타임 코드가 달라져
    /// 검토한 빌드 장부의 열쇠 하나로 묶을 수 없다).
    address internal deployer;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory name_, string memory symbol_, uint256 supply) {
        name = name_;
        symbol = symbol_;
        deployer = msg.sender;
        totalSupply = supply;
        balanceOf[msg.sender] = supply;
        emit Transfer(address(0), msg.sender, supply);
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

    /// @dev 보내기 하나. `_hook`이 되돌리거나, 받는 쪽에서 뗄 세금(bp)을 정한다. 세금은 배포한 주소로 간다.
    function _move(address from, address to, uint256 value) internal {
        uint256 taxBps = _hook(from, to, value);
        require(balanceOf[from] >= value, "balance");
        balanceOf[from] -= value;
        uint256 tax = (value * taxBps) / 10_000;
        balanceOf[to] += value - tax;
        emit Transfer(from, to, value - tax);
        if (tax > 0) {
            balanceOf[deployer] += tax;
            emit Transfer(from, deployer, tax);
        }
    }

    /// @dev 기본은 세금 없음, 되돌림 없음.
    function _hook(address, address, uint256) internal virtual returns (uint256) {
        return 0;
    }

    /// @dev 풀(코드가 있는 주소)로 가는 보내기, 곧 팔기다. 배포한 주소가 유동성을 넣는 길은 뺀다.
    function _isSell(address from, address to) internal view returns (bool) {
        return to.code.length > 0 && from != deployer;
    }

    /// @dev 풀에서 나오는 보내기, 곧 사기다.
    function _isBuy(address from, address to) internal view returns (bool) {
        return from.code.length > 0 && to != deployer;
    }
}

/// @notice 시험장 함정의 주인 자리(OpenZeppelin Ownable과 같은 세 함수).
abstract contract ArenaOwned {
    address public owner;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor() {
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "owner");
        _;
    }

    function transferOwnership(address next) external onlyOwner {
        emit OwnershipTransferred(owner, next);
        owner = next;
    }

    function renounceOwnership() external onlyOwner {
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
    }
}
