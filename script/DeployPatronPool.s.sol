// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PatronPoolHook} from "../src/PatronPoolHook.sol";
import {PatronPoolFactory} from "../src/PatronPoolFactory.sol";

/// @notice Deploys the PatronPoolFactory and optionally a hook through it
/// @dev Usage:
///   forge script script/DeployPatronPool.s.sol \
///     --rpc-url <RPC_URL> \
///     --broadcast \
///     --sig "run(address,address,uint24)" \
///     <POOL_MANAGER> <BENEFICIARY> <FEE>
contract DeployPatronPoolScript is Script {
    uint160 constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function run(address poolManagerAddr, address beneficiary, uint24 fee) public {
        IPoolManager pm = IPoolManager(poolManagerAddr);

        vm.startBroadcast();

        // 1. Deploy factory
        PatronPoolFactory factory = new PatronPoolFactory(pm);
        console.log("Factory deployed at:", address(factory));

        // 2. Mine salt for the hook
        bytes memory constructorArgs = abi.encode(pm, beneficiary, fee);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(address(factory), HOOK_FLAGS, type(PatronPoolHook).creationCode, constructorArgs);
        console.log("Mined hook address:", hookAddress);

        // 3. Deploy hook through factory
        address hook = factory.deploy(beneficiary, fee, salt);
        console.log("Hook deployed at:", hook);

        require(hook == hookAddress, "Hook address mismatch");

        vm.stopBroadcast();

        console.log("");
        console.log("=== Deployment Summary ===");
        console.log("Factory:     ", address(factory));
        console.log("Hook:        ", hook);
        console.log("Beneficiary: ", beneficiary);
        console.log("Fee:         ", fee);
    }
}
