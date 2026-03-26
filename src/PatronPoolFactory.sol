// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PatronPoolHook} from "./PatronPoolHook.sol";

contract PatronPoolFactory {
    struct HookInfo {
        address beneficiary;
        uint24 fee;
    }

    // ─── Events ───────────────────────────────────────────────────────
    event HookDeployed(address indexed hook, address indexed beneficiary, uint24 fee);

    // ─── Immutables ──────────────────────────────────────────────────
    IPoolManager public immutable poolManager;

    // ─── State ────────────────────────────────────────────────────────
    mapping(address => HookInfo) public hooks;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /// @notice Deploy a new PatronPoolHook via CREATE2
    /// @param beneficiary The address that will receive accrued fees
    /// @param fee The fee percentage in hundredths of a bip (3000 = 0.30%)
    /// @param salt The CREATE2 salt (must produce an address with correct hook flag bits)
    /// @return hook The deployed hook address
    function deploy(address beneficiary, uint24 fee, bytes32 salt) external returns (address hook) {
        // The PatronPoolHook constructor validates:
        // 1. Hook address has correct permission flag bits (via BaseHook)
        // 2. beneficiary != address(0)
        // 3. 0 < fee <= MAX_FEE
        // If the salt produces an invalid address, deployment reverts.
        hook = address(new PatronPoolHook{salt: salt}(poolManager, beneficiary, fee));

        hooks[hook] = HookInfo(beneficiary, fee);

        emit HookDeployed(hook, beneficiary, fee);
    }

    /// @notice Compute the address a hook would be deployed to with the given parameters
    function computeAddress(address beneficiary, uint24 fee, bytes32 salt) external view returns (address) {
        bytes32 bytecodeHash = keccak256(
            abi.encodePacked(type(PatronPoolHook).creationCode, abi.encode(poolManager, beneficiary, fee))
        );
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xFF), address(this), salt, bytecodeHash))))
        );
    }

    /// @notice Check if an address is a Patron Pool hook deployed by this factory
    function isPatronHook(address hook) external view returns (bool) {
        return hooks[hook].beneficiary != address(0);
    }
}
