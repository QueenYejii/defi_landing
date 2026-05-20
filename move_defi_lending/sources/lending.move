/// DeFi Lending Protocol — over-collateralized borrow/lend on Aptos
/// Inspired by Aave/Compound: deposit APT to earn interest, borrow against collateral,
/// repay loans, and liquidate underwater positions.
module lending_addr::lending_protocol {
    use std::signer;
    use std::error;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::event;
    use aptos_framework::timestamp;

    // ====== Protocol Parameters ======
    /// Minimum collateral ratio: 150% (borrow up to 66.6% of collateral)
    const MIN_COLLATERAL_RATIO_BPS: u64 = 15000;
    /// Liquidation threshold: 120%
    const LIQUIDATION_THRESHOLD_BPS: u64 = 12000;
    /// Liquidation bonus rewarded to liquidators: 5%
    const LIQUIDATION_BONUS_BPS: u64  = 500;
    /// Annual interest rate: 8%
    const INTEREST_RATE_BPS_PER_YEAR: u64 = 800;
    const BPS: u64 = 10000;
    const SECONDS_PER_YEAR: u64 = 31_536_000;

    // ====== Error Codes ======
    const EINSUFFICIENT_COLLATERAL: u64 = 1;
    const EINSUFFICIENT_LIQUIDITY: u64  = 2;
    const ENO_LOAN: u64                 = 3;
    const ELOAN_HEALTHY: u64            = 4;
    const EOVERPAYMENT: u64             = 5;
    const EINVALID_AMOUNT: u64          = 6;

    // ====== Structs ======

    /// Global liquidity pool, stored at the admin address
    struct LendingPool has key {
        total_deposits: u64,
        total_borrowed: u64,
        reserve: Coin<AptosCoin>,
        admin: address,
    }

    /// Per-user borrowing position
    struct UserPosition has key {
        collateral: u64,       // APT locked as collateral (octas)
        debt: u64,             // APT owed including accrued interest (octas)
        last_debt_update: u64, // Unix timestamp for interest calculation
    }

    // ====== Events ======

    #[event]
    struct DepositEvent has drop, store { user: address, amount: u64 }

    #[event]
    struct WithdrawEvent has drop, store { user: address, amount: u64 }

    #[event]
    struct BorrowEvent has drop, store {
        user: address,
        collateral: u64,
        amount: u64,
    }

    #[event]
    struct RepayEvent has drop, store {
        user: address,
        amount_repaid: u64,
        remaining_debt: u64,
    }

    #[event]
    struct LiquidationEvent has drop, store {
        liquidator: address,
        borrower: address,
        debt_repaid: u64,
        collateral_seized: u64,
    }

    // ====== Admin ======

    public entry fun initialize(admin: &signer) {
        let addr = signer::address_of(admin);
        move_to(admin, LendingPool {
            total_deposits: 0,
            total_borrowed: 0,
            reserve: coin::zero<AptosCoin>(),
            admin: addr,
        });
    }

    // ====== Lender Actions ======

    /// Deposit APT into the pool as a liquidity provider
    public entry fun deposit(
        lender: &signer,
        pool_addr: address,
        amount: u64,
    ) acquires LendingPool {
        assert!(amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let lender_addr = signer::address_of(lender);
        let payment = coin::withdraw<AptosCoin>(lender, amount);
        let pool = borrow_global_mut<LendingPool>(pool_addr);
        coin::merge(&mut pool.reserve, payment);
        pool.total_deposits = pool.total_deposits + amount;
        event::emit(DepositEvent { user: lender_addr, amount });
    }

    /// Withdraw APT from the pool (no LP token in this simplified version)
    public entry fun withdraw(
        lender: &signer,
        pool_addr: address,
        amount: u64,
    ) acquires LendingPool {
        assert!(amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let lender_addr = signer::address_of(lender);
        let pool = borrow_global_mut<LendingPool>(pool_addr);
        assert!(coin::value(&pool.reserve) >= amount, error::resource_exhausted(EINSUFFICIENT_LIQUIDITY));
        let payout = coin::extract(&mut pool.reserve, amount);
        coin::deposit(lender_addr, payout);
        if (pool.total_deposits >= amount) { pool.total_deposits = pool.total_deposits - amount };
        event::emit(WithdrawEvent { user: lender_addr, amount });
    }

    // ====== Borrower Actions ======

    /// Lock collateral and borrow APT — collateral must be >= 150% of borrow amount
    public entry fun borrow(
        borrower: &signer,
        pool_addr: address,
        collateral_amount: u64,
        borrow_amount: u64,
    ) acquires LendingPool, UserPosition {
        assert!(collateral_amount > 0 && borrow_amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let borrower_addr = signer::address_of(borrower);

        // Enforce 150% collateral ratio
        let required = (borrow_amount * MIN_COLLATERAL_RATIO_BPS) / BPS;
        assert!(collateral_amount >= required, error::invalid_argument(EINSUFFICIENT_COLLATERAL));

        let collateral = coin::withdraw<AptosCoin>(borrower, collateral_amount);
        let pool = borrow_global_mut<LendingPool>(pool_addr);
        assert!(coin::value(&pool.reserve) >= borrow_amount, error::resource_exhausted(EINSUFFICIENT_LIQUIDITY));

        coin::merge(&mut pool.reserve, collateral);
        let loan = coin::extract(&mut pool.reserve, borrow_amount);
        coin::deposit(borrower_addr, loan);
        pool.total_borrowed = pool.total_borrowed + borrow_amount;

        if (!exists<UserPosition>(borrower_addr)) {
            move_to(borrower, UserPosition {
                collateral: collateral_amount,
                debt: borrow_amount,
                last_debt_update: timestamp::now_seconds(),
            });
        } else {
            let pos = borrow_global_mut<UserPosition>(borrower_addr);
            pos.debt = accrue_interest(pos.debt, pos.last_debt_update) + borrow_amount;
            pos.collateral = pos.collateral + collateral_amount;
            pos.last_debt_update = timestamp::now_seconds();
        };

        event::emit(BorrowEvent { user: borrower_addr, collateral: collateral_amount, amount: borrow_amount });
    }

    /// Repay debt; if fully repaid, collateral is returned automatically
    public entry fun repay(
        borrower: &signer,
        pool_addr: address,
        repay_amount: u64,
    ) acquires LendingPool, UserPosition {
        assert!(repay_amount > 0, error::invalid_argument(EINVALID_AMOUNT));
        let borrower_addr = signer::address_of(borrower);
        assert!(exists<UserPosition>(borrower_addr), error::not_found(ENO_LOAN));

        let pos = borrow_global_mut<UserPosition>(borrower_addr);
        let owed = accrue_interest(pos.debt, pos.last_debt_update);
        assert!(repay_amount <= owed, error::invalid_argument(EOVERPAYMENT));

        let payment = coin::withdraw<AptosCoin>(borrower, repay_amount);
        let pool = borrow_global_mut<LendingPool>(pool_addr);
        coin::merge(&mut pool.reserve, payment);

        pos.debt = owed - repay_amount;
        pos.last_debt_update = timestamp::now_seconds();
        if (pool.total_borrowed >= repay_amount) {
            pool.total_borrowed = pool.total_borrowed - repay_amount;
        };

        // Return collateral when fully repaid
        if (pos.debt == 0 && pos.collateral > 0) {
            let back = coin::extract(&mut pool.reserve, pos.collateral);
            coin::deposit(borrower_addr, back);
            pos.collateral = 0;
        };

        event::emit(RepayEvent { user: borrower_addr, amount_repaid: repay_amount, remaining_debt: pos.debt });
    }

    /// Liquidate an underwater position (collateral < 120% of debt)
    /// Liquidator repays the debt and receives collateral + 5% bonus
    public entry fun liquidate(
        liquidator: &signer,
        pool_addr: address,
        borrower_addr: address,
    ) acquires LendingPool, UserPosition {
        let liquidator_addr = signer::address_of(liquidator);
        assert!(exists<UserPosition>(borrower_addr), error::not_found(ENO_LOAN));

        let pos = borrow_global_mut<UserPosition>(borrower_addr);
        let debt = accrue_interest(pos.debt, pos.last_debt_update);

        // Position is liquidatable when collateral < 120% of debt
        let min_healthy_collateral = (debt * LIQUIDATION_THRESHOLD_BPS) / BPS;
        assert!(pos.collateral < min_healthy_collateral, error::invalid_state(ELOAN_HEALTHY));

        let payment = coin::withdraw<AptosCoin>(liquidator, debt);
        let pool = borrow_global_mut<LendingPool>(pool_addr);
        coin::merge(&mut pool.reserve, payment);

        // Seize collateral + bonus (capped at available collateral)
        let bonus = (debt * LIQUIDATION_BONUS_BPS) / BPS;
        let seize_amount = if (pos.collateral < debt + bonus) { pos.collateral } else { debt + bonus };
        let seized = coin::extract(&mut pool.reserve, seize_amount);
        coin::deposit(liquidator_addr, seized);

        if (pool.total_borrowed >= debt) { pool.total_borrowed = pool.total_borrowed - debt };
        pos.debt = 0;
        pos.collateral = pos.collateral - seize_amount;

        event::emit(LiquidationEvent {
            liquidator: liquidator_addr,
            borrower: borrower_addr,
            debt_repaid: debt,
            collateral_seized: seize_amount,
        });
    }

    // ====== View Functions ======

    #[view]
    public fun user_debt(user: address): u64 acquires UserPosition {
        if (!exists<UserPosition>(user)) return 0;
        let pos = borrow_global<UserPosition>(user);
        accrue_interest(pos.debt, pos.last_debt_update)
    }

    #[view]
    public fun user_collateral(user: address): u64 acquires UserPosition {
        if (!exists<UserPosition>(user)) return 0;
        borrow_global<UserPosition>(user).collateral
    }

    #[view]
    public fun pool_liquidity(pool_addr: address): u64 acquires LendingPool {
        coin::value(&borrow_global<LendingPool>(pool_addr).reserve)
    }

    #[view]
    public fun utilization_bps(pool_addr: address): u64 acquires LendingPool {
        let pool = borrow_global<LendingPool>(pool_addr);
        if (pool.total_deposits == 0) return 0;
        (pool.total_borrowed * BPS) / pool.total_deposits
    }

    // ====== Internal ======

    fun accrue_interest(principal: u64, last_update: u64): u64 {
        let elapsed = timestamp::now_seconds() - last_update;
        let interest = (principal * INTEREST_RATE_BPS_PER_YEAR * elapsed) / (BPS * SECONDS_PER_YEAR);
        principal + interest
    }
}
