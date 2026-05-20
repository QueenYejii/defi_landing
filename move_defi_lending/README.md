# MoveDeFiLending 💰

Over-collateralized DeFi lending protocol in Move for Aptos — inspired by Aave/Compound.

## Features
- 🏦 Deposit APT into the pool to earn interest
- 🔒 Borrow APT by locking collateral (150% collateral ratio)
- 💳 Repay loans; collateral auto-returned when debt = 0
- ⚡ Liquidate underwater positions and earn a 5% bonus
- 📈 On-chain interest accrual (8% APY, linear approximation)

## Protocol Parameters

| Parameter              | Value |
|------------------------|-------|
| Min Collateral Ratio   | 150%  |
| Liquidation Threshold  | 120%  |
| Liquidation Bonus      | 5%    |
| Annual Interest Rate   | 8%    |

## User Flows

```
Lender   → deposit(amount)            earn passive yield
Lender   → withdraw(amount)           reclaim liquidity

Borrower → borrow(collateral, amount) lock collateral, receive APT
Borrower → repay(amount)              pay back debt; collateral returned at 0

Liquidator → liquidate(borrower)      repay bad debt, seize collateral + bonus
```

## View Functions

```bash
# Check a user's current debt (with interest)
aptos move view --function-id <addr>::lending_protocol::user_debt \
  --args address:<user>

# Pool utilization rate in BPS (e.g. 5000 = 50%)
aptos move view --function-id <addr>::lending_protocol::utilization_bps \
  --args address:<pool>
```

## Quick Start

```bash
aptos move compile
aptos move test
aptos move publish
```
