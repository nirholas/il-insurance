// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

import {Chains} from "src/libraries/Chains.sol";
import {IHookMetadata} from "src/interfaces/IHookMetadata.sol";
import {ILInsuranceHook} from "src/hooks/ILInsuranceHook.sol";

/**
 * @title DeployILInsurance
 * @notice Deploys ILInsurance deterministically to any chain with a Uniswap v4 `PoolManager`.
 *
 * @dev A v4 hook only works at an address whose low fourteen bits spell out the callbacks it implements, so the
 * deployment starts by mining a CREATE2 salt. Mining against `Chains.CREATE2_DEPLOYER` makes the result
 * reproducible: anyone can re-run this script and derive the same address without trusting a published one.
 *
 * The address is not the same on every chain, because the hook takes its `PoolManager` as a constructor argument
 * and that changes the init code. What is guaranteed is that the address is a pure function of (source, compiler
 * settings, chain).
 *
 * Usage:
 *
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL                       # dry run, sends nothing
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify  # for real
 *
 * Salt mining is a view loop that never reaches the chain, but it does consume script gas; some chains need
 * `--gas-limit 30000000000` or it fails with `EvmError: OutOfGas` inside the miner.
 *
 * Requires `PREMIUM_BPS`, `COVERAGE_BPS` and `FULL_COVER_AFTER` in the environment: the premium, the coverage and the
 * vesting term are constructor arguments that cannot change afterwards. For example:
 *
 *   PREMIUM_BPS=5000 COVERAGE_BPS=8000 FULL_COVER_AFTER=2592000
 *
 * Also requires `PRIVATE_KEY` in the environment (or `--account` / `--ledger`). Re-running is safe: a hook already
 * deployed at its mined address is reported and skipped rather than redeployed.
 */
contract DeployILInsurance is Script {
    uint160 internal constant FLAGS = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG);

    /// @notice Reads the pool's terms from `PREMIUM_BPS` (the slice of each swap that funds the cover, in hundredths of
    /// a bip, so 5000 is 0.5%, at most 100000), `COVERAGE_BPS` (the share of a measured loss the fund pays, in basis
    /// points, at most 10000) and `FULL_COVER_AFTER` (seconds a position must be held for cover to vest fully).
    /// @dev These are part of what the pool is and cannot change after deployment, so they are supplied by whoever
    /// deploys rather than baked into the script. The hook's constructor enforces the bounds on premium and coverage.
    function termsFromEnv() public view returns (uint24 premium, uint32 coverage, uint32 fullCoverAfter) {
        uint256 premiumValue = vm.envUint("PREMIUM_BPS");
        uint256 coverageValue = vm.envUint("COVERAGE_BPS");
        uint256 vestingValue = vm.envUint("FULL_COVER_AFTER");
        require(premiumValue <= type(uint24).max, "PREMIUM_BPS does not fit in 24 bits");
        require(coverageValue <= type(uint32).max, "COVERAGE_BPS does not fit in 32 bits");
        require(vestingValue <= type(uint32).max, "FULL_COVER_AFTER does not fit in 32 bits");
        // The three requires above bound each value to its target type.
        // forge-lint: disable-next-line(unsafe-typecast)
        premium = uint24(premiumValue);
        // forge-lint: disable-next-line(unsafe-typecast)
        coverage = uint32(coverageValue);
        // forge-lint: disable-next-line(unsafe-typecast)
        fullCoverAfter = uint32(vestingValue);
    }

    function run() external {
        IPoolManager manager = Chains.poolManager(block.chainid);
        require(address(manager) != address(0), "no Uniswap v4 PoolManager known for this chain");

        (uint24 premium, uint32 coverage, uint32 fullCoverAfter) = termsFromEnv();

        bytes memory creationCode = type(ILInsuranceHook).creationCode;
        bytes memory constructorArgs = abi.encode(manager, premium, coverage, fullCoverAfter);

        (address predicted, bytes32 salt) =
            HookMiner.find(Chains.CREATE2_DEPLOYER, FLAGS, creationCode, constructorArgs);

        console2.log("chain          ", block.chainid);
        console2.log("PoolManager    ", address(manager));
        console2.log("ILInsurance ", predicted);

        if (predicted.code.length > 0) {
            console2.log("already deployed; nothing to do");
            return;
        }

        vm.startBroadcast();
        ILInsuranceHook hook = new ILInsuranceHook{salt: salt}(manager, premium, coverage, fullCoverAfter);
        vm.stopBroadcast();

        require(address(hook) == predicted, "mined address did not match the deployment");
        // A hook that cannot say what it is defeats the point of the catalogue, so prove it answers before finishing.
        require(
            keccak256(bytes(IHookMetadata(address(hook)).hookName())) == keccak256(bytes("ILInsurance")),
            "deployed hook does not identify itself"
        );

        console2.log("deployed and verified self-description");
    }
}
