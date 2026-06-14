// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {MyToken} from "../src/MyToken.sol";
import {MyOneWayVaultHook} from "../src/MyOneWayVaultHook.sol";
import {MyOneWaySwapRouter} from "../src/MyOneWaySwapRouter.sol";
import {MyLPShareToken} from "../src/MyLPShareToken.sol";

contract Deploy is Script {
    uint256 constant MAX_SUPPLY_MY = 1_000_000_000 ether;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function run() external {
        address poolManagerAddr = vm.envAddress("POOL_MANAGER");
        address admin = vm.envAddress("ADMIN");

        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );

        vm.startBroadcast();

        // 1. Deploy MY Token
        MyToken myToken = new MyToken(MAX_SUPPLY_MY);
        console.log("MyToken deployed at:", address(myToken));

        // 2. Mine and deploy hook
        IPoolManager poolManager = IPoolManager(poolManagerAddr);
        bytes memory constructorArgs = abi.encode(poolManager, myToken, MAX_SUPPLY_MY, admin);
        (address hookAddress, bytes32 salt) = mineSalt(
            address(this), flags, type(MyOneWayVaultHook).creationCode, constructorArgs
        );

        MyOneWayVaultHook hook =
            new MyOneWayVaultHook{salt: salt}(poolManager, myToken, MAX_SUPPLY_MY, admin);
        require(address(hook) == hookAddress, "HOOK_ADDRESS_MISMATCH");
        console.log("Hook deployed at:", address(hook));

        // 3. Deploy LP Share Token
        MyLPShareToken lpShareToken = new MyLPShareToken(address(hook));
        hook.setLPShareToken(lpShareToken);
        console.log("LPShareToken deployed at:", address(lpShareToken));

        // 4. Deploy Router
        MyOneWaySwapRouter router = new MyOneWaySwapRouter(poolManager);
        console.log("Router deployed at:", address(router));

        // 5. Configure
        hook.setTrustedSwapRouter(address(router));

        // 6. Create pool key and set on router
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(myToken)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        router.setPoolKey(key);

        // 7. Initialize pool
        poolManager.initialize(key, SQRT_PRICE_1_1);
        console.log("Pool initialized");

        vm.stopBroadcast();
    }

    function mineSalt(address deployer, uint160 flags, bytes memory creationCode, bytes memory constructorArgs)
        internal
        pure
        returns (address, bytes32)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(creationCode, constructorArgs));
        for (uint256 salt = 0; salt < 10000; salt++) {
            bytes32 saltBytes = bytes32(salt);
            address predicted = computeCreate2Address(deployer, saltBytes, initCodeHash);
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == flags) {
                return (predicted, saltBytes);
            }
        }
        revert("SALT_NOT_FOUND");
    }

    function computeCreate2Address(address deployer, bytes32 salt, bytes32 initCodeHash)
        internal
        pure
        returns (address)
    {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
    }
}
