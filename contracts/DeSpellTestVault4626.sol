// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20, ERC4626, IERC20} from "./vendor/openzeppelin-erc4626-v5.6.1.sol";

/**
 * @title DeSpellTestVault4626
 * @notice A deliberately minimal ERC-4626 vault deployed on Base Sepolia (chain 84532)
 *         so that the DeSpell descriptor, manifest pin, live verifier and route
 *         assembler can be proven end to end on a testnet before any mainnet vault
 *         address is reviewed.
 *
 * @dev What this vault is FOR
 *      Public ERC-4626 vaults are scarce on testnets, and the ones that exist are
 *      normally sitting behind an upgradeable proxy. The DeSpell live verifier pins
 *      keccak256(runtime code) and rejects any contract whose runtime bytecode carries
 *      DELEGATECALL (0xf4) or CALLCODE (0xf2), because a pinned code hash does not pin
 *      behaviour once the contract can borrow code from somewhere else. A proxied vault
 *      therefore cannot be used to rehearse the pipeline. This contract exists to give
 *      the pipeline a target that passes that gate by construction.
 *
 *      The testnet stage proves OUR pipeline, not this vault's economics. Nothing here
 *      is a yield strategy: deposited assets simply sit in the vault, so the share price
 *      stays flat and the realized APY we measure from it is zero by design.
 *
 * @dev What this vault deliberately does NOT have
 *      - No upgradeability. No proxy, no initializer, no admin slot. Constructor only.
 *      - No DELEGATECALL and no CALLCODE anywhere in the runtime bytecode. This is
 *        asserted against the compiled bytes in tests/test-vault-artifact.test.ts with
 *        the PUSH-aware scanner already used by the live verifier.
 *      - No Multicall. OpenZeppelin's Multicall extension compiles a delegatecall into
 *        the runtime code and would fail the gate on its own.
 *      - No fees. No entry fee, no exit fee, no performance fee, so a deposit followed
 *        immediately by a redeem loses at most the standard ERC-4626 rounding wei and
 *        stays inside the round-trip loss budget the vault verifier enforces.
 *      - No timelock and no withdrawal queue. redeem() settles in the same transaction,
 *        so the ERC-7540 async selectors that the verifier treats as disqualifying are
 *        absent.
 *      - No pause, no blacklist, no allowlist, no owner. maxDeposit() answers the same
 *        number for every address, which is what makes the verifier's permissioned-vault
 *        probe pass.
 *      - No mintable test asset of our own. The underlying asset is the canonical
 *        Base Sepolia WETH9 predeploy at 0x4200000000000000000000000000000000000006,
 *        which this repository has already reviewed and pinned for the WETH9 descriptor.
 *        WETH9 is wrap-only rather than mintable, and that is enough: the deployer wraps
 *        Base Sepolia ETH to get the asset. Shipping a second ERC-20 with a public mint()
 *        would add an unaudited token to the repository for no gain.
 *
 * @dev Everything callable on this contract is inherited straight from OpenZeppelin's
 *      ERC4626 and ERC20. There is no privileged entry point of any kind, which is why
 *      the body below is empty.
 */
contract DeSpellTestVault4626 is ERC4626 {
    /**
     * @param asset_ The underlying ERC-20. On Base Sepolia this is the WETH9 predeploy
     *               0x4200000000000000000000000000000000000006.
     * @param name_ ERC-20 name of the share token.
     * @param symbol_ ERC-20 symbol of the share token.
     */
    constructor(
        IERC20 asset_,
        string memory name_,
        string memory symbol_
    ) ERC20(name_, symbol_) ERC4626(asset_) {}
}
