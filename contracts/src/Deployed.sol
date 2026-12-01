// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

// The OpenZeppelin contracts that deploy.sh creates as they are: imported here so that they are part of the build,
// which forge verify-contract needs to publish their source (scripts/verify.sh). Their bytecode does not change.
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
