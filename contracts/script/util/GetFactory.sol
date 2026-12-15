// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.30;

import {Vm} from "@forge-std/Vm.sol";
import {DeterministicDeployment} from "@script/util/DeterministicDeployment.sol";

using DeterministicDeployment for DeterministicDeployment.Factory;

/**
 * @notice Returns the CREATE2 factory a deploy script should use: the EIP-7997 deterministic deployment factory.
 * @dev The Safe singleton factory is no longer supported: it is deployed to each new network with a transaction
 *      signed by a secp256k1 key, so whoever controls (or can forge signatures for) that key can deploy different
 *      code to the expected addresses. This function reverts unless the code at the EIP-7997 factory address is the
 *      runtime code EIP-7997 requires. It never deploys the factory itself, since its keyless deployment transaction
 *      is also signed with secp256k1, so only deploy to networks where the factory is a predeploy or already exists.
 * @param vm The Foundry cheatcode VM.
 * @return The EIP-7997 deterministic deployment factory.
 */
function getFactory(Vm vm) view returns (DeterministicDeployment.Factory) {
    vm;
    require(
        DeterministicDeployment.CANONICAL.addr().codehash == DeterministicDeployment.CANONICAL_CODEHASH,
        "EIP-7997 factory not found"
    );
    return DeterministicDeployment.CANONICAL;
}
