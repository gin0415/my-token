// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MyOneWayVaultHook} from "./MyOneWayVaultHook.sol";

contract MyOneWaySwapRouter is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using CurrencyLibrary for Currency;

    IPoolManager public immutable poolManager;
    PoolKey public poolKey;
    bool public poolKeySet;

    error ZeroAmount();
    error ZeroAddress();
    error PoolKeyNotSet();
    error OnlyPoolManager();

    struct SwapCallbackData {
        address payer;
        address recipient;
        uint256 myAmountIn;
        uint256 minEthOut;
    }

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    function setPoolKey(PoolKey memory _poolKey) external {
        require(!poolKeySet, "ALREADY_SET");
        poolKey = _poolKey;
        poolKeySet = true;
    }

    function swapExactMYForETH(
        uint256 myAmountIn,
        uint256 minEthOut,
        address payable recipient
    ) external nonReentrant returns (uint256 ethOut) {
        if (myAmountIn == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (!poolKeySet) revert PoolKeyNotSet();

        bytes memory result = poolManager.unlock(
            abi.encode(
                SwapCallbackData({
                    payer: msg.sender,
                    recipient: recipient,
                    myAmountIn: myAmountIn,
                    minEthOut: minEthOut
                })
            )
        );

        ethOut = abi.decode(result, (uint256));
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();

        SwapCallbackData memory cbData = abi.decode(data, (SwapCallbackData));

        // Pre-calculate expected ethOut (before vaultETH changes)
        MyOneWayVaultHook hook = MyOneWayVaultHook(payable(address(poolKey.hooks)));
        uint256 ethOut = hook.quoteETHOut(cbData.myAmountIn);

        // Step 1: Settle MY tokens to PoolManager BEFORE the swap
        // The hook will take these MY tokens during beforeSwap
        Currency myCurrency = poolKey.currency1;
        address myTokenAddr = Currency.unwrap(myCurrency);

        poolManager.sync(myCurrency);
        IERC20(myTokenAddr).safeTransferFrom(cbData.payer, address(poolManager), cbData.myAmountIn);
        poolManager.settle();

        // Step 2: Execute the swap
        bytes memory hookData = abi.encode(cbData.payer, cbData.recipient, cbData.minEthOut);

        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: false,
            amountSpecified: -int256(cbData.myAmountIn),
            sqrtPriceLimitX96: MAX_SQRT_PRICE_LIMIT
        });

        poolManager.swap(poolKey, params, hookData);

        // Step 3: After swap, the hook handled ETH output directly.
        // Router's MY delta: +myAmountIn (from settle) + (-myAmountIn from swapDelta) = 0
        // Router's ETH delta: 0
        // All deltas should be zero now.

        return abi.encode(ethOut);
    }

    uint160 internal constant MAX_SQRT_PRICE_LIMIT = 1461446703485210103287273052203988822378723970342 - 1;
}
