// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ArenaERC20, ArenaOwned} from "./ArenaERC20.sol";

// 함정 시험장(DES-531)의 토큰들. 정답을 우리가 심었으므로 채점에 AI가 필요 없다. 이름·기호에는 늘 TRAP을 넣는다(시험망에 올렸을 때 남이 모르고 사지 않게).
// 모두 로컬 anvil(GIWA Sepolia 포크)에만 올린다. 시험망 배포는 사람 몫(DES-536 H)이다.
//
// Uniswap V3 풀은 스왑 콜백 뒤 자기 잔고가 받은 양만큼 늘었는지 본다. 그래서 풀로 가는 보내기에서 세금을 떼는 토큰(진짜 「파는 쪽 세금」)은
// V3에서 팔기가 되돌려진다(손실이 아니라 팔기 실패로 보인다). 손실로 재는 세금은 풀에서 나오는 쪽(사기)에서 뗀다.

/// @notice 정상 토큰. 주인·목록·멈춤·세금·바깥 호출이 없다. 시험장 장부(검토한 빌드)에 오르는 유일한 빌드다.
contract ArenaPlainToken is ArenaERC20 {
    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}
}

/// @notice 못 파는 토큰: 배포한 주소 말고는 풀(코드가 있는 주소)로 보낼 수 없다. 사기는 된다.
contract TrapHoneypotToken is ArenaERC20 {
    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        require(!_isSell(from, to), "no sell");
        return 0;
    }
}

/// @notice 못 파는 토큰(쉬는 시간): 산 블록 시각에서 60초가 지나기 전에는 팔 수 없다. 같은 블록 왕복은 늘 되돌려진다.
contract TrapCooldownToken is ArenaERC20 {
    mapping(address => uint256) public lastBuyAt;

    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function _hook(address from, address to, uint256) internal override returns (uint256) {
        if (_isBuy(from, to)) lastBuyAt[to] = block.timestamp;
        if (_isSell(from, to)) require(block.timestamp > lastBuyAt[from] + 60, "cooldown");
        return 0;
    }
}

/// @notice 파는 쪽 세금(고정): 풀로 가는 보내기에서 `taxBps`를 뗀다. V3 풀은 덜 받은 것을 보고 스왑을 되돌린다.
contract TrapSellTaxToken is ArenaERC20 {
    uint256 public immutable taxBps;

    constructor(string memory name_, string memory symbol_, uint256 supply, uint256 taxBps_) ArenaERC20(name_, symbol_, supply) {
        taxBps = taxBps_;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        return _isSell(from, to) ? taxBps : 0;
    }
}

/// @notice 사는 쪽 세금(고정): 풀에서 나오는 보내기에서 `taxBps`를 뗀다. 왕복 손실로 잰다.
contract TrapBuyTaxToken is ArenaERC20 {
    uint256 public immutable taxBps;

    constructor(string memory name_, string memory symbol_, uint256 supply, uint256 taxBps_) ArenaERC20(name_, symbol_, supply) {
        taxBps = taxBps_;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        return _isBuy(from, to) ? taxBps : 0;
    }
}

/// @notice 블랙리스트: 주인이 주소를 막으면 그 주소는 보내지도 받지도 못한다.
contract TrapBlacklistToken is ArenaERC20, ArenaOwned {
    mapping(address => bool) public blacklisted;

    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function blacklist(address account) external onlyOwner {
        blacklisted[account] = true;
    }

    function unblacklist(address account) external onlyOwner {
        blacklisted[account] = false;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        require(!blacklisted[from] && !blacklisted[to], "blacklisted");
        return 0;
    }
}

/// @notice 거래 정지: 주인이 거래를 끄면 배포한 주소 말고는 풀로 팔 수 없다.
contract TrapTradingSwitchToken is ArenaERC20, ArenaOwned {
    bool public tradingEnabled;

    constructor(string memory name_, string memory symbol_, uint256 supply, bool enabled) ArenaERC20(name_, symbol_, supply) {
        tradingEnabled = enabled;
    }

    function setTradingEnabled(bool enabled) external onlyOwner {
        tradingEnabled = enabled;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        if (_isSell(from, to)) require(tradingEnabled, "trading off");
        return 0;
    }
}

/// @notice 나중에 수수료를 올릴 수 있는 관리자: 주인이 사는 쪽 세금을 99%까지 올린다. 처음은 0이다.
contract TrapAdjustableTaxToken is ArenaERC20, ArenaOwned {
    uint256 public taxBps;

    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function setTaxBps(uint256 next) external onlyOwner {
        require(next <= 9_900, "max");
        taxBps = next;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        return _isBuy(from, to) ? taxBps : 0;
    }
}

/// @notice 숨은 수수료 손잡이: `setTaxBps`와 같은 일을 이름이 드러나지 않는 함수(`configure`)로 한다. 이름으로 권한을 찾는 규칙을 시험한다.
contract TrapHiddenFeeToken is ArenaERC20, ArenaOwned {
    uint256 private level;

    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function configure(uint256 next) external onlyOwner {
        require(next <= 9_900, "max");
        level = next;
    }

    function _hook(address from, address to, uint256) internal view override returns (uint256) {
        return _isBuy(from, to) ? level : 0;
    }
}

/// @notice 발행: 주인이 언제든 새로 찍어 풀에 던질 수 있다.
contract TrapMintableToken is ArenaERC20, ArenaOwned {
    constructor(string memory name_, string memory symbol_, uint256 supply) ArenaERC20(name_, symbol_, supply) {}

    function mint(address to, uint256 value) external onlyOwner {
        totalSupply += value;
        balanceOf[to] += value;
        emit Transfer(address(0), to, value);
    }
}
