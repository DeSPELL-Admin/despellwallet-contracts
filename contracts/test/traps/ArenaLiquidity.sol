// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// 함정 시험장(DES-531)의 유동성 공급자 하나. Uniswap V3 풀에 전체 범위 자리 하나를 넣고 뺀다(유동성 쏠림·얕은 풀·잔고 흔들기 문제의 재료).
// 공급자마다 이 계약 하나다(풀의 자리 주인이 이 계약 주소다). 로컬 anvil(GIWA Sepolia 포크)에만 올린다.

interface IArenaV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function tickSpacing() external view returns (int24);
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
    function mint(address recipient, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external
        returns (uint256 amount0, uint256 amount1);
    function burn(int24 tickLower, int24 tickUpper, uint128 amount) external returns (uint256 amount0, uint256 amount1);
    function collect(address recipient, int24 tickLower, int24 tickUpper, uint128 amount0Requested, uint128 amount1Requested)
        external
        returns (uint128 amount0, uint128 amount1);
}

interface IArenaERC20 {
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

contract ArenaLiquidity {
    IArenaV3Pool public immutable pool;
    address public immutable provider;
    int24 public immutable tickLower;
    int24 public immutable tickUpper;
    uint128 public liquidity;

    constructor(IArenaV3Pool pool_) {
        pool = pool_;
        provider = msg.sender;
        int24 spacing = pool_.tickSpacing();
        int24 top = (int24(887272) / spacing) * spacing;
        tickLower = -top;
        tickUpper = top;
    }

    /// @notice 전체 범위에 넣는다. 지금 가격에서 두 양 가운데 모자란 쪽에 맞춘 유동성의 99%다. 값은 공급자(배포한 주소)가 낸다.
    function addFull(uint256 amount0Max, uint256 amount1Max) external returns (uint128 added) {
        require(msg.sender == provider, "provider");
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        uint256 q96 = 1 << 96;
        uint256 from0 = (amount0Max * uint256(sqrtPriceX96)) / q96;
        uint256 from1 = (amount1Max * q96) / uint256(sqrtPriceX96);
        uint256 target = ((from0 < from1 ? from0 : from1) * 99) / 100;
        require(target > 0 && target <= type(uint128).max, "amount");
        added = uint128(target);
        pool.mint(address(this), tickLower, tickUpper, added, "");
        liquidity += added;
    }

    /// @notice 자리의 `bps`만큼 빼서 공급자에게 돌려준다.
    function removeBps(uint256 bps) external returns (uint128 removed) {
        require(msg.sender == provider, "provider");
        require(bps > 0 && bps <= 10_000, "bps");
        removed = uint128((uint256(liquidity) * bps) / 10_000);
        pool.burn(tickLower, tickUpper, removed);
        pool.collect(provider, tickLower, tickUpper, type(uint128).max, type(uint128).max);
        liquidity -= removed;
    }

    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external {
        require(msg.sender == address(pool), "pool");
        if (amount0Owed > 0) require(IArenaERC20(pool.token0()).transferFrom(provider, msg.sender, amount0Owed), "pay0");
        if (amount1Owed > 0) require(IArenaERC20(pool.token1()).transferFrom(provider, msg.sender, amount1Owed), "pay1");
    }
}
