# Patron Pools: Architecture

## Concept

Patron Pools is a protocol built on Uniswap v4 that allows liquidity providers to automatically redirect their trading fee revenue to a cause or beneficiary of their choice. LPs provide liquidity through the standard Uniswap interface with zero additional friction — no custom frontend, no approvals, no extra transactions. Every swap that passes through a Patron Pool automatically streams fees to the designated beneficiary.

This is only possible because of Uniswap v4's hook system, which allows custom logic to execute on every swap within a pool. Prior to v4, redirecting LP fees would have required a custodial wrapper contract, forcing LPs off the standard Uniswap UI and into a trust relationship with a third-party protocol. Patron Pools eliminates that friction entirely.

---

## How It Works

### The Core Mechanism

Each Patron Pool is a standard Uniswap v4 liquidity pool initialized as a **dynamic fee pool** (fee = `0x800000`). The hook controls the fee mechanism in two steps:

1. **`beforeSwap` forces the LP fee to zero.** The hook returns `0 | OVERRIDE_FEE_FLAG`, overriding the pool's LP fee to zero for that swap. LPs provide liquidity and bear impermanent loss as normal, but no trading fees accumulate in their positions.

2. **`afterSwap` charges a hook fee and accrues it for the beneficiary.** The hook computes a fee on the swap output, calls `poolManager.take()` to extract the tokens to the hook contract, and records the amount in an internal ledger. The beneficiary (or anyone on their behalf) can call `collectFees()` at any time to withdraw accumulated fees.

From the trader's perspective, the pool behaves identically to any other Uniswap v4 pool at the same effective fee tier. From the LP's perspective, they are providing liquidity knowing their fee revenue goes to a cause instead of to themselves.

### Fee Collection Flow

```
Trader initiates swap
        │
        ▼
beforeSwap hook fires
        │
        └── Returns 0 | OVERRIDE_FEE_FLAG (LP fee forced to zero)
        │
        ▼
PoolManager executes swap (LP fee = 0, no fees accrue to positions)
        │
        ▼
afterSwap hook fires
        │
        ├── Computes fee on swap output
        ├── Calls poolManager.take() to extract fee tokens to the hook
        ├── Returns int128 delta (charges fee to the swapper)
        ├── Credits accrued fees to the beneficiary in internal ledger
        └── Emits FeesRedirected event
        │
        ▼
Swap completes. Trader paid the fee. Hook holds the tokens. Beneficiary can collect anytime.
```

### Fee Collection: Pull, Not Push

Fees are **not** transferred to the beneficiary on every swap. Instead, the hook accumulates fees in an internal ledger:

```solidity
mapping(address beneficiary => mapping(Currency => uint256)) public accruedFees;
```

The beneficiary (or anyone acting on their behalf) calls `collectFees(currency)` to withdraw. This design:

- **Eliminates reentrancy risk.** No external calls to unknown addresses during swap execution. The `afterSwap` callback only interacts with the trusted PoolManager.
- **Reduces per-swap gas.** An ERC-20 transfer (~25k gas) on every swap is replaced by a storage update (~5k gas for a warm slot).
- **Batches naturally.** For a DAO treasury or charity wallet, periodic collection is preferable to receiving dust on every swap.

---

## System Components

### 1. Hook Contract (PatronPoolHook)

Each hook contract is deployed with an immutable beneficiary address and an immutable fee percentage, set as constructor parameters:

```solidity
constructor(IPoolManager _poolManager, address _beneficiary, uint24 _fee)
```

A hook address represents a specific (beneficiary, fee tier) combination. The hook implements:

- **`beforeSwap`** — Returns `0 | OVERRIDE_FEE_FLAG` on every swap, forcing the LP fee to zero.
- **`afterSwap`** — Computes the hook fee on the swap output, calls `poolManager.take()` to extract tokens to the hook contract, returns the correct `int128` delta to charge the swapper, and credits the fee to the beneficiary's internal ledger. Emits a `FeesRedirected` event.
- **`afterSwapReturnDelta`** — Enabled so the hook can return a delta that charges the fee to the swapper via v4's accounting system.
- **`beforeInitialize`** — Validates that the pool is being created with the dynamic fee flag (`0x800000`). Reverts otherwise.
- **`collectFees(Currency currency)`** — Permissionless function that transfers all accrued fees for the beneficiary in the given currency. Callable by anyone.

**Fee Calculation:** The fee is taken on the unspecified currency (output for exact-input swaps, input for exact-output swaps). For exact-input swaps, `params.amountSpecified` is negative and `swapDelta.amount1()` (or `amount0()` depending on direction) gives the output. For exact-output swaps, the unspecified amount is the input. The fee is computed as a percentage of the actual amount transferred, handling both swap directions correctly.

**Fee Cap:** The hook enforces `MAX_FEE = 10000` (1%) at deployment time. This prevents misconfigured hooks from overcharging traders.

**Delta Accounting:** When the hook calls `poolManager.take(outputCurrency, address(this), feeAmount)`, it creates a debt. The hook returns `int128(uint128(feeAmount))` as the afterSwap delta for the unspecified currency. This delta is charged to the swapper, balancing the PoolManager's accounting. The invariant `sum(deltas) == 0` is maintained.

### 2. Hook Factory (PatronPoolFactory)

A factory contract that deploys PatronPoolHook instances via CREATE2. Because Uniswap v4 encodes hook permissions in the contract address's least-significant bits, deployment requires a mined salt that produces a valid address.

**Deployment Flow:**

1. User provides a beneficiary address and desired fee percentage.
2. The factory (or an off-chain script) mines a CREATE2 salt that produces a hook address with the correct flag bits.
3. The factory deploys the hook via CREATE2.
4. The factory emits a `HookDeployed(hook, beneficiary, fee)` event.
5. The hook address is returned.

**Required Flag Bits:** `BEFORE_SWAP_FLAG`, `BEFORE_INITIALIZE_FLAG`, `AFTER_SWAP_FLAG`, and `AFTER_SWAP_RETURNS_DELTA_FLAG`.

**Registry:** The factory maintains an on-chain registry (`mapping(address => HookInfo)`) of all deployed hooks, their beneficiaries, and fee tiers. This allows anyone to verify that a hook address is a legitimate Patron Pool hook and identify which cause it supports.

**Salt Mining:** With 4 permission flags, salt mining is computationally feasible (seconds to minutes per deployment). The `HookMiner` utility from v4-periphery provides this functionality. Salts can be pre-mined off-chain and passed to the factory.

### 3. Frontend (Informational Only)

The Patron Pools frontend is **not required** for LP or trading interactions. Its role is:

- **Hook Deployment:** Enter a beneficiary address and fee tier, deploy a hook. This is the only action that requires the Patron Pools frontend (one-time per beneficiary/fee combination). Can also be done via Etherscan.
- **Cause Directory:** Browse registered beneficiaries and their hook addresses.
- **Fee Collection:** Trigger `collectFees()` for a beneficiary. Can also be done via Etherscan.
- **Leaderboard & Attribution:** Off-chain indexing of on-chain events to show which LPs contributed how much to each cause (see Attribution section).
- **Pool Discovery:** Show which pools exist for each cause, with TVL and volume stats.

---

## User Journeys

### Beneficiary / Cause Registration

1. Visit the Patron Pools frontend (or call the factory contract directly).
2. Enter the beneficiary wallet address and desired fee tier.
3. Submit one transaction to deploy the hook.
4. Receive the hook address. Share it publicly.

After this step, no further interaction with the Patron Pools protocol is needed. Everything else happens on Uniswap.

**Multiple fee tiers:** If a beneficiary wants pools at different fee tiers (e.g., 0.05% for ETH/USDC and 0.30% for a volatile pair), they deploy one hook per fee tier. Each deployment is a single transaction.

### Pool Creation

1. Go to the Uniswap web app.
2. Select Pool → New.
3. Choose the token pair.
4. Select "Add a hook" and paste the Patron Pool hook address.
5. Acknowledge the hook risk warning.
6. The pool is created as a dynamic fee pool. The hook validates this in `beforeInitialize`.

**Anyone** can create pools with a given hook address — the beneficiary, a supporter, or a third party. Multiple pools can share the same hook, so ETH/USDC, WBTC/ETH, ARB/USDC, etc. can all flow fees to the same cause at the same fee tier.

**No hookData required.** `PoolManager.initialize()` does not accept a `hookData` parameter — the beneficiary and fee are baked into the hook contract at deployment. Pool creation on the Uniswap UI works with zero extra steps.

### LP Patronage

1. Find the pool on Uniswap (via search, a shared link, or the Patron Pools directory).
2. Add liquidity at whatever tick range they choose.
3. That's it.

No approvals, no custom frontend interaction, no extra transactions. The LP holds a standard Uniswap v4 position NFT. They can adjust, rebalance, add, or remove liquidity through the Uniswap UI exactly as they would with any other pool.

**Important:** The Uniswap frontend does not pass `hookData` for liquidity operations (it always sends empty bytes). The hook must not require `hookData` for any swap or liquidity callback. Patron Pools satisfies this — no routine operation depends on `hookData`.

### Beneficiary Fee Collection

Fees accumulate in the hook contract. The beneficiary (or anyone) calls `collectFees(currency)` to withdraw. This can be done through:

- The Patron Pools frontend (a simple "Collect" button)
- Etherscan (call `collectFees` directly)
- A script or bot for periodic automated collection

There is no minimum collection threshold. Uncollected fees remain safe in the hook contract indefinitely.

---

## Fee Tier Selection

### Why Fees Are Set at Deployment, Not Per Pool

`PoolManager.initialize()` does not accept a `hookData` parameter. The `beforeInitialize` and `afterInitialize` hook callbacks also do not receive `hookData`. This is a deliberate v4 design decision — unlike `swap()` and `modifyLiquidity()`, initialization cannot carry arbitrary data to the hook.

This means the hook cannot receive configuration (beneficiary, fee) at pool creation time. The cleanest solution is to bake both into the hook contract as immutable constructor parameters.

### Choosing the Right Fee Tier

Uniswap's smart order router splits swaps across multiple pools to minimize total cost for the trader. A Patron Pool doesn't need to be the cheapest — it needs to be at a competitive fee tier with meaningful liquidity. The router will naturally route a share of volume proportional to the pool's liquidity.

Recommended fee tiers by pair type:

| Pair Type | Recommended Fee | Rationale |
|---|---|---|
| Stablecoin/stablecoin (USDC/USDT) | 0.01% (100) | Standard tier captures 85-95% of stablecoin volume |
| Blue-chip majors (ETH/USDC) | 0.05% (500) | Dominant tier for major pairs by volume |
| Mid-cap altcoins | 0.30% (3000) | Natural fee tier for volatile pairs |
| Exotic / long-tail | 1.00% (10000) | Compensates for higher impermanent loss |

**For most causes, a single hook at 0.05% supporting an ETH/USDC pool will generate the most fee revenue**, because that pair has the highest volume and the 0.05% tier captures the majority of it.

---

## Donation Attribution

### The Challenge

Because the LP fee is overridden to zero on every swap and fees are collected as hook fees, Uniswap v4's internal per-position fee accounting does not track which positions contributed to which fees. The hook sees the aggregate swap delta but not the per-tick-range breakdown.

### The Solution: Off-Chain Attribution from On-Chain Data

All data needed for precise per-LP attribution exists on-chain and can be computed off-chain by an indexer.

**Data emitted on-chain:**

- **`FeesRedirected` events from the hook** — emitted on every swap, containing the fee amount, pool ID, and swap parameters (including the active tick at swap time).
- **`ModifyLiquidity` events from v4 core** — emitted whenever any LP adds, removes, or adjusts liquidity, containing the pool ID, tick range, liquidity delta, and sender address.
- **Pool state** — the current tick, total liquidity, and tick-level liquidity distribution are readable from the PoolManager.

**Attribution computation:**

For each swap, the indexer reconstructs which positions were in-range (their tick range spans the active tick) and their relative liquidity contribution. Each in-range LP's share of the fee is proportional to their liquidity as a fraction of the total active liquidity. For swaps that cross multiple ticks, the indexer replays the full tick-crossing path to correctly attribute fees at each tick level.

This is the same math v4 uses internally for fee growth accounting, replicated off-chain from event data. The computation is deterministic, so anyone can independently verify the attribution.

### Position NFT as Proof of Patronage

The Uniswap v4 PositionManager mints an ERC-721 NFT for each liquidity position. By calling `getPoolAndPositionInfo(tokenId)`, anyone can read the `PoolKey` which includes the hook address. Since each hook address maps to a known beneficiary (via the factory registry), a Uniswap v4 position NFT with a Patron Pool hook address is verifiable on-chain proof of patronage.

---

## Security Considerations

### Permission Flags and Risk

| Permission | Risk Level | Purpose in Patron Pools |
|---|---|---|
| `beforeInitialize` | LOW | Validates dynamic fee flag |
| `beforeSwap` | HIGH | Overrides LP fee to zero |
| `afterSwap` | MEDIUM | Computes and collects hook fee |
| `afterSwapReturnDelta` | HIGH | Returns delta to charge swapper |

The hook does **not** enable `beforeSwapReturnDelta` (the CRITICAL-risk NoOp attack vector), `beforeRemoveLiquidity` (cannot trap LP funds), or any liquidity return delta flags.

### PoolManager Verification

All hook callbacks inherit from `BaseHook`, which verifies `msg.sender == address(poolManager)`. Direct calls to hook functions by external contracts will revert.

### Reentrancy

The pull-based fee collection design means `afterSwap` makes **no external calls** to unknown addresses. The only external interaction is `poolManager.take()`, which is a call to the trusted PoolManager singleton. The `collectFees()` function, which does transfer tokens to the beneficiary, is a separate entry point outside the swap execution path and should use a reentrancy guard.

### Delta Accounting

The hook's afterSwap must maintain the invariant `sum(deltas) == 0`:

1. `poolManager.take(currency, address(this), feeAmount)` creates a debt of `feeAmount` on the hook.
2. The hook returns `int128(uint128(feeAmount))` as the afterSwap delta.
3. This delta is applied to the swapper's balance, settling the debt.

A bounds check (`require(feeAmount <= uint256(type(int128).max))`) prevents overflow in the cast.

### Fee-on-Transfer Tokens

If the output token charges a fee on transfer, `poolManager.take()` will deliver fewer tokens to the hook than the computed fee amount, but the delta accounting will reflect the full amount. This creates a persistent accounting shortfall. Fee-on-transfer tokens should be documented as unsupported — pools with such tokens will still function, but `accruedFees` may overstate the actual balance held by the hook. The `collectFees()` function should transfer `min(accruedFees, actualBalance)` to handle this gracefully.

### Immutability as a Trust Guarantee

The hook has no admin functions, no upgrade mechanism, and no mutable configuration. The beneficiary address and fee percentage are set at deployment and cannot be changed. This provides a hard guarantee to LPs that their fee revenue will always go where they expect. If a beneficiary needs to change their receiving address, a new hook must be deployed.

### Pre-Deployment Requirements

| Check | Status |
|---|---|
| All callbacks verify msg.sender == poolManager (via BaseHook) | Required |
| No unbounded loops | Required |
| Reentrancy guard on collectFees() | Required |
| Delta accounting sums to zero (fuzz tested) | Required |
| Fee calculation handles both swap directions (fuzz tested) | Required |
| Fee bounded by MAX_FEE constant | Required |
| Static analysis (Slither/Mythril) | Required |
| Professional audit | Recommended |

---

## Technical Details

### Dynamic Fee Mechanism

Pools must be initialized with fee = `0x800000` (the dynamic fee flag). The hook enforces this in `beforeInitialize`. On every swap, `beforeSwap` returns `0 | OVERRIDE_FEE_FLAG`, explicitly setting the LP fee to zero. The hook fee charged in `afterSwap` replaces the LP fee entirely.

From the trader's perspective, the effective fee is whatever the hook charges. From the Uniswap UI's perspective, the pool appears as a "dynamic fee" pool.

### Hook Address Mining

Uniswap v4 encodes hook permissions in the contract address's least-significant bits. The Patron Pool hook requires 4 flag bits set: `BEFORE_INITIALIZE`, `BEFORE_SWAP`, `AFTER_SWAP`, and `AFTER_SWAP_RETURNS_DELTA`. Deployment uses CREATE2 with a brute-force salt search via the `HookMiner` utility.

### Multi-Chain Deployment

The factory can be deployed on any chain with Uniswap v4. Using CREATE2 with the deterministic deployment proxy (`0x4e59b44847b379578588920cA78FbF26c0B4956C`), the same hook address can be produced on multiple chains for the same beneficiary/fee combination, simplifying cross-chain discovery.

### Gas Budget

| Callback | Operations | Expected Gas |
|---|---|---|
| `beforeInitialize` | One storage read, one comparison | ~5,000 |
| `beforeSwap` | Return constant | ~2,000 |
| `afterSwap` | Fee math, `take()`, storage write, event | ~45,000 |
| `collectFees` (separate tx) | Storage read, token transfer, storage write | ~35,000 |

The per-swap overhead (~47,000 gas from `beforeSwap` + `afterSwap`) is within acceptable bounds for v4 hook callbacks.

---

## Summary

| Component | Description | Who Interacts |
|---|---|---|
| Hook Contract | One per (beneficiary, fee tier), immutable | Called by PoolManager on every swap |
| Hook Factory | Deploys hooks via CREATE2, maintains registry | Beneficiaries (one-time) |
| Pool Creation | Standard Uniswap UI, paste hook address | Anyone |
| Liquidity Provision | Standard Uniswap UI, no hookData needed | LP patrons |
| Fee Streaming | Automatic accrual on every swap | No one — it just happens |
| Fee Collection | `collectFees()` on the hook contract | Beneficiary (periodic) |
| Attribution | Off-chain indexer + frontend | Anyone curious |
| Patronage Verification | On-chain (position NFT + hook registry) | Wallets, social platforms, anyone |
