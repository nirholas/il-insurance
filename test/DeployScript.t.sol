// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

import {ILInsuranceHook} from "src/hooks/ILInsuranceHook.sol";
import {DeployILInsurance} from "script/Deploy.s.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @notice The deploy script must hand the hook constructor the terms it was asked for. The premium, the coverage and
/// the vesting term cannot change after deployment, and a script that deployed with zeros built a pool that charges
/// no premium and pays no claim.
contract DeployScriptTest is ForgeTest {
    uint160 internal constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    DeployILInsurance internal script;

    function setUp() public {
        setUpForge();
        script = new DeployILInsurance();
    }

    /// @dev Process environment variables are shared by every test Foundry runs in parallel, so exactly one test
    /// touches the environment.
    function test_readsTheTermsFromTheEnvironmentAndTheHookAcceptsThem() public {
        vm.setEnv("PREMIUM_BPS", "5000");
        vm.setEnv("COVERAGE_BPS", "8000");
        vm.setEnv("FULL_COVER_AFTER", "2592000");

        (uint24 premium, uint32 coverage, uint32 fullCoverAfter) = script.termsFromEnv();
        assertEq(premium, 5000);
        assertEq(coverage, 8000);
        assertEq(fullCoverAfter, 30 days);

        ILInsuranceHook hook = ILInsuranceHook(
            deployHookTo(
                "src/hooks/ILInsuranceHook.sol:ILInsuranceHook",
                FLAGS,
                abi.encode(address(manager), premium, coverage, fullCoverAfter)
            )
        );
        assertEq(hook.premiumBps(), 5000);
        assertEq(hook.coverageBps(), 8000);
        assertEq(hook.fullCoverAfter(), 30 days);

        // A value that does not fit the constructor's type is refused, not silently truncated.
        vm.setEnv("PREMIUM_BPS", "16777216");
        vm.expectRevert(bytes("PREMIUM_BPS does not fit in 24 bits"));
        script.termsFromEnv();
    }
}
