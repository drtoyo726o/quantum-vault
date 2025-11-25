;; Quantum Vault - Advanced Time-Locked Savings Protocol
;; A production-ready smart contract for creating time-locked savings goals with rewards

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-still-locked (err u102))
(define-constant err-insufficient-funds (err u103))
(define-constant err-already-completed (err u104))
(define-constant err-invalid-amount (err u105))
(define-constant err-max-goals-reached (err u106))
(define-constant err-invalid-lock-period (err u107))
(define-constant err-contract-paused (err u108))

;; Minimum lock period (144 blocks = ~24 hours)
(define-constant min-lock-period u144)

;; Maximum number of goals per user
(define-constant max-goals-per-user u10)

;; Penalty percentage for early withdrawal (10%)
(define-constant early-withdrawal-penalty u10)

;; Reward percentage for completing goals (5%)
(define-constant completion-reward u5)

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var total-deposited uint u0)
(define-data-var total-goals-completed uint u0)
(define-data-var reward-pool uint u0)

;; Data Maps
(define-map savings-goals 
  { user: principal, goal-id: uint }
  {
    target-amount: uint,
    deposited-amount: uint,
    lock-period: uint,
    created-at: uint,
    is-active: bool
  }
)

(define-map user-goal-count principal uint)

;; Private Functions

(define-private (calculate-percentage (amount uint) (percentage uint))
  (/ (* amount percentage) u100)
)

;; Read-Only Functions

(define-read-only (get-goal (user principal) (goal-id uint))
  (map-get? savings-goals { user: user, goal-id: goal-id })
)

(define-read-only (is-goal-unlocked (user principal) (goal-id uint))
  (match (map-get? savings-goals { user: user, goal-id: goal-id })
    goal
    (let
      (
        (unlock-height (+ (get created-at goal) (get lock-period goal)))
      )
      (>= stacks-block-height unlock-height)
    )
    false
  )
)

(define-read-only (get-user-goal-count (user principal))
  (default-to u0 (map-get? user-goal-count user))
)

(define-read-only (get-contract-stats)
  {
    total-deposited: (var-get total-deposited),
    total-goals-completed: (var-get total-goals-completed),
    reward-pool: (var-get reward-pool),
    is-paused: (var-get contract-paused)
  }
)

(define-read-only (get-time-until-unlock (user principal) (goal-id uint))
  (match (map-get? savings-goals { user: user, goal-id: goal-id })
    goal
    (let
      (
        (unlock-height (+ (get created-at goal) (get lock-period goal)))
      )
      (if (>= stacks-block-height unlock-height)
        (ok u0)
        (ok (- unlock-height stacks-block-height))
      )
    )
    err-not-found
  )
)

;; Public Functions

(define-public (create-goal (target-amount uint) (lock-period uint))
  (let
    (
      (user tx-sender)
      (current-goal-count (get-user-goal-count user))
      (new-goal-id (+ current-goal-count u1))
    )
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (> target-amount u0) err-invalid-amount)
    (asserts! (>= lock-period min-lock-period) err-invalid-lock-period)
    (asserts! (< current-goal-count max-goals-per-user) err-max-goals-reached)
    
    (map-set savings-goals
      { user: user, goal-id: new-goal-id }
      {
        target-amount: target-amount,
        deposited-amount: u0,
        lock-period: lock-period,
        created-at: stacks-block-height,
        is-active: true
      }
    )
    
    (map-set user-goal-count user new-goal-id)
    (ok new-goal-id)
  )
)

(define-public (deposit-to-goal (goal-id uint) (amount uint))
  (let
    (
      (user tx-sender)
      (goal (unwrap! (map-get? savings-goals { user: user, goal-id: goal-id }) err-not-found))
    )
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (get is-active goal) err-already-completed)
    (asserts! (> amount u0) err-invalid-amount)
    
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (let
      (
        (new-deposited (+ (get deposited-amount goal) amount))
      )
      (map-set savings-goals
        { user: user, goal-id: goal-id }
        (merge goal { deposited-amount: new-deposited })
      )
      
      (var-set total-deposited (+ (var-get total-deposited) amount))
      (ok new-deposited)
    )
  )
)

(define-public (withdraw-goal (goal-id uint))
  (let
    (
      (user tx-sender)
      (goal (unwrap! (map-get? savings-goals { user: user, goal-id: goal-id }) err-not-found))
      (deposited (get deposited-amount goal))
    )
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (get is-active goal) err-already-completed)
    (asserts! (is-goal-unlocked user goal-id) err-still-locked)
    (asserts! (> deposited u0) err-insufficient-funds)
    
    (let
      (
        (target-reached (>= deposited (get target-amount goal)))
        (reward-amount (if target-reached
          (calculate-percentage deposited completion-reward)
          u0
        ))
        (total-withdrawal (+ deposited reward-amount))
      )
      ;; Mark goal as completed
      (map-set savings-goals
        { user: user, goal-id: goal-id }
        (merge goal { is-active: false, deposited-amount: u0 })
      )
      
      ;; Update stats
      (if target-reached
        (var-set total-goals-completed (+ (var-get total-goals-completed) u1))
        true
      )
      
      ;; Deduct reward from pool if applicable
      (if (and target-reached (>= (var-get reward-pool) reward-amount))
        (var-set reward-pool (- (var-get reward-pool) reward-amount))
        true
      )
      
      ;; Transfer funds
      (try! (as-contract (stx-transfer? total-withdrawal tx-sender user)))
      
      (ok total-withdrawal)
    )
  )
)

(define-public (emergency-withdraw (goal-id uint))
  (let
    (
      (user tx-sender)
      (goal (unwrap! (map-get? savings-goals { user: user, goal-id: goal-id }) err-not-found))
      (deposited (get deposited-amount goal))
    )
    (asserts! (not (var-get contract-paused)) err-contract-paused)
    (asserts! (get is-active goal) err-already-completed)
    (asserts! (> deposited u0) err-insufficient-funds)
    
    (let
      (
        (penalty-amount (calculate-percentage deposited early-withdrawal-penalty))
        (withdrawal-amount (- deposited penalty-amount))
      )
      ;; Mark goal as completed
      (map-set savings-goals
        { user: user, goal-id: goal-id }
        (merge goal { is-active: false, deposited-amount: u0 })
      )
      
      ;; Add penalty to reward pool
      (var-set reward-pool (+ (var-get reward-pool) penalty-amount))
      
      ;; Transfer funds minus penalty
      (try! (as-contract (stx-transfer? withdrawal-amount tx-sender user)))
      
      (ok withdrawal-amount)
    )
  )
)

;; Admin Functions

(define-public (toggle-pause)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set contract-paused (not (var-get contract-paused)))
    (ok (var-get contract-paused))
  )
)

(define-public (fund-reward-pool (amount uint))
  (begin
    (asserts! (> amount u0) err-invalid-amount)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set reward-pool (+ (var-get reward-pool) amount))
    (ok (var-get reward-pool))
  )
)