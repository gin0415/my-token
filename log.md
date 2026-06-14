# Build Log: Uniswap V4 One-Way MY→ETH Vault Hook

## Project Overview

A Uniswap V4 hooked pool where:
- Pool pair: ETH / MY
- Users can swap MY → ETH
- Users cannot swap ETH → MY
- Only whitelisted addresses can provide liquidity
- ETH backing is deposited into a vault controlled by the hook
- Swap price: `ethOut = myAmountIn * vaultETH / maxSupplyMY`
- MY tokens are burned after redemption
- LP accounting uses proportional share tokens

## Architecture

```
User → approves MY to Router
     → calls MyOneWaySwapRouter.swapExactMYForETH()
     → router calls PoolManager.unlock()
     → router settles MY to PoolManager (sync + transferFrom + settle)
     → router calls PoolManager.swap()
     → PoolManager calls MyOneWayVaultHook.beforeSwap()
     → hook blocks ETH → MY (reverts if zeroForOne)
     → hook takes MY from PoolManager, burns it
     → hook settles ETH to PoolManager from vault
     → hook takes ETH from PoolManager to recipient
     → hook returns toBeforeSwapDelta(myAmountIn, 0)
     → AMM receives 0 input, does nothing
     → all deltas net to zero
     → user receives ETH
```

## Contracts

| File | Description |
|------|-------------|
| `src/MyToken.sol` | ERC20Burnable + AccessControl. 1B max supply. |
| `src/MyLPShareToken.sol` | ERC20 share token for proportional LP accounting. Only vault can mint/burn. |
| `src/MyOneWayVaultHook.sol` | V4 hook implementing IHooks. Manages vault ETH, whitelist, pricing, one-way swap enforcement, custom accounting via beforeSwapReturnDelta. |
| `src/MyOneWaySwapRouter.sol` | Trusted router exposing only `swapExactMYForETH`. Implements IUnlockCallback for V4 settlement flow. |
| `script/Deploy.s.sol` | Deployment script with CREATE2 hook address mining for correct permission flags. |
| `test/MyOneWayVaultHook.t.sol` | 26 Foundry tests covering all requirements. |

## V4 Settlement Flow (Key Design Decision)

The core challenge was correctly implementing V4's delta accounting system for custom accounting. The solution:

1. **Router settles MY BEFORE the swap** — transfers MY from user to PoolManager via `sync` + `transferFrom` + `settle`. This gives the router a positive MY delta.

2. **Hook takes MY during beforeSwap** — calls `poolManager.take(myCurrency, hook, myAmountIn)`. This gives the hook a negative MY delta. Hook then burns the MY tokens.

3. **Hook handles ETH output** — calls `poolManager.settle{value: ethOut}()` (sends ETH from vault to PM, positive ETH delta for hook) then `poolManager.take(ethCurrency, recipient, ethOut)` (PM sends ETH to recipient, negative ETH delta for hook). Net hook ETH delta = 0.

4. **Hook returns `toBeforeSwapDelta(myAmountIn, 0)`** — this causes:
   - AMM receives `adjustedAmount = -myAmountIn + myAmountIn = 0`, returns immediately (Pool.sol line 320)
   - hookDelta processing gives hook +myAmountIn MY delta (cancels the -myAmountIn from take)
   - swapDelta gives router -myAmountIn MY delta (cancels the +myAmountIn from pre-settle)

5. **All deltas zero at end of unlock** ✓

## Hook Permissions

```
beforeAddLiquidity      = true  (block normal V4 liquidity)
beforeRemoveLiquidity   = true  (block normal V4 liquidity)
beforeSwap              = true  (enforce direction + custom pricing)
beforeSwapReturnDelta   = true  (bypass AMM, custom accounting)
```

Hook address must be deployed via CREATE2 to an address where the lowest 14 bits encode these flags.

## LP Share Math

```
Deposit:
  if totalShares == 0: shares = ethDeposited
  else: shares = ethDeposited * totalShares / vaultETH

Withdraw:
  ethOut = shares * vaultETH / totalShares
```

## Configuration

- Solidity 0.8.26
- EVM target: Cancun (required for V4 transient storage)
- Dependencies: v4-core, v4-periphery, openzeppelin-contracts, forge-std

## Test Results

```
26 tests passed, 0 failed, 0 skipped
```

Coverage:
- Deployment: hook flags, configuration
- Whitelist: deposit/reject, admin controls
- Liquidity: vault tracking, share math, withdrawal limits
- Pricing: getPrice(), quoteETHOut(), price decrease after swap
- Swaps: MY→ETH success, ETH→MY revert, slippage, zero input, vault drain protection
- Router: untrusted router rejection, recipient receives ETH
- Security: pause blocks swaps/deposits
- Token: MY burned after swap

## Deployment Sequence

1. Deploy MyToken (1B supply)
2. Mine hook address with correct permission flags via CREATE2
3. Deploy MyOneWayVaultHook with salt
4. Deploy MyLPShareToken (vault = hook address)
5. Deploy MyOneWaySwapRouter
6. Configure: set trusted router, set LP share token, whitelist LPs
7. Create PoolKey (ETH/MY/3000fee/60tickSpacing/hook)
8. Set pool key on router
9. Initialize V4 pool
10. LP deposits ETH via `hook.addLiquidityETH{value: ...}()`

## PoolManager Addresses

- Ethereum Mainnet: `0x000000000004444c5dc75cB358380D2e3dE08A90`
- Sepolia Testnet: `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543`
