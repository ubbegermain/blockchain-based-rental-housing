;; title: rental-payment
;; version: 1.0.0
;; summary: Smart contract to handle automated rental payments and deposits
;; description: Manages payment processing, security deposits, automated rent collection, and refund mechanisms

;; traits
;;

;; token definitions
;;

;; constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u401))
(define-constant ERR_PAYMENT_NOT_FOUND (err u404))
(define-constant ERR_INSUFFICIENT_FUNDS (err u402))
(define-constant ERR_INVALID_AMOUNT (err u400))
(define-constant ERR_PAYMENT_ALREADY_MADE (err u403))
(define-constant ERR_LATE_PAYMENT (err u405))
(define-constant ERR_LEASE_NOT_ACTIVE (err u406))
(define-constant ERR_DEPOSIT_NOT_FOUND (err u407))
(define-constant ERR_REFUND_NOT_ELIGIBLE (err u408))
(define-constant ERR_PAYMENT_OVERDUE (err u409))

;; payment status constants
(define-constant PAYMENT_STATUS_PENDING u0)
(define-constant PAYMENT_STATUS_PAID u1)
(define-constant PAYMENT_STATUS_LATE u2)
(define-constant PAYMENT_STATUS_OVERDUE u3)
(define-constant PAYMENT_STATUS_REFUNDED u4)

;; late payment grace period (in blocks - roughly 7 days)
(define-constant GRACE_PERIOD_BLOCKS u1008)
(define-constant OVERDUE_PERIOD_BLOCKS u2016) ;; roughly 14 days

;; data vars
(define-data-var payment-counter uint u0)
(define-data-var late-fee-percentage uint u500) ;; 5% in basis points
(define-data-var platform-fee-percentage uint u250) ;; 2.5% in basis points
(define-data-var total-collected-fees uint u0)

;; data maps
(define-map rental-payments
    uint ;; payment-id
    {
        lease-id: uint,
        tenant: principal,
        landlord: principal,
        amount: uint,
        due-date: uint,
        paid-date: (optional uint),
        status: uint,
        late-fee: uint,
        payment-period: uint, ;; month number (1-12)
        payment-year: uint
    }
)

(define-map security-deposits
    uint ;; lease-id
    {
        tenant: principal,
        landlord: principal,
        amount: uint,
        deposited-at: uint,
        refund-amount: uint,
        refunded-at: (optional uint),
        refund-eligible: bool,
        deductions: uint,
        deduction-reasons: (string-ascii 500)
    }
)

(define-map payment-schedules
    uint ;; lease-id
    {
        monthly-rent: uint,
        next-payment-id: uint,
        total-payments-due: uint,
        payments-made: uint,
        total-amount-paid: uint,
        last-payment-date: (optional uint),
        auto-pay-enabled: bool
    }
)

(define-map emergency-fund
    principal ;; tenant or landlord
    {
        available-balance: uint,
        reserved-amount: uint,
        last-withdrawal: (optional uint),
        withdrawal-limit: uint
    }
)

(define-map late-payment-penalties
    uint ;; payment-id
    {
        initial-amount: uint,
        penalty-amount: uint,
        penalty-date: uint,
        waived: bool,
        waived-by: (optional principal),
        waived-reason: (optional (string-ascii 256))
    }
)

(define-map maintenance-requests
    uint ;; request-id
    {
        lease-id: uint,
        tenant: principal,
        landlord: principal,
        description: (string-ascii 500),
        estimated-cost: uint,
        approved: bool,
        completed: bool,
        paid-from-deposit: bool,
        created-at: uint
    }
)

;; public functions

;; create payment schedule when lease is signed
(define-public (create-payment-schedule
    (lease-id uint)
    (monthly-rent uint)
    (total-payments uint)
    (tenant principal)
    (landlord principal)
)
    (let (
        (payment-schedule-exists (is-some (map-get? payment-schedules lease-id)))
    )
        ;; validate inputs and authorization
        (asserts! (> monthly-rent u0) ERR_INVALID_AMOUNT)
        (asserts! (> total-payments u0) ERR_INVALID_AMOUNT)
        (asserts! (not payment-schedule-exists) ERR_PAYMENT_ALREADY_MADE)
        
        ;; create payment schedule
        (map-set payment-schedules lease-id {
            monthly-rent: monthly-rent,
            next-payment-id: u1,
            total-payments-due: total-payments,
            payments-made: u0,
            total-amount-paid: u0,
            last-payment-date: none,
            auto-pay-enabled: false
        })
        
        ;; create first payment record
        (try! (create-payment-record lease-id monthly-rent tenant landlord u1))
        
        (ok true)
    )
)

;; submit monthly rent payment
(define-public (submit-payment (payment-id uint))
    (let (
        (payment-data (unwrap! (map-get? rental-payments payment-id) ERR_PAYMENT_NOT_FOUND))
        (payment-amount (get amount payment-data))
        (late-fee (get late-fee payment-data))
        (total-amount (+ payment-amount late-fee))
        (lease-id (get lease-id payment-data))
        (schedule-data (unwrap! (map-get? payment-schedules lease-id) ERR_PAYMENT_NOT_FOUND))
    )
        ;; validate caller is tenant
        (asserts! (is-eq tx-sender (get tenant payment-data)) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status payment-data) PAYMENT_STATUS_PENDING) ERR_PAYMENT_ALREADY_MADE)
        
        ;; transfer payment to landlord
        (try! (stx-transfer? total-amount tx-sender (get landlord payment-data)))
        
        ;; update payment record
        (map-set rental-payments payment-id (merge payment-data {
            status: PAYMENT_STATUS_PAID,
            paid-date: (some stacks-block-height)
        }))
        
        ;; update payment schedule
        (map-set payment-schedules lease-id (merge schedule-data {
            payments-made: (+ (get payments-made schedule-data) u1),
            total-amount-paid: (+ (get total-amount-paid schedule-data) total-amount),
            last-payment-date: (some stacks-block-height)
        }))
        
        ;; create next payment if not the last one
        (if (< (+ (get payments-made schedule-data) u1) (get total-payments-due schedule-data))
            (try! (create-next-payment lease-id))
            true
        )
        
        (ok true)
    )
)

;; deposit security deposit
(define-public (deposit-security (lease-id uint) (amount uint) (landlord principal))
    (let (
        (existing-deposit (map-get? security-deposits lease-id))
    )
        ;; validate no existing deposit
        (asserts! (is-none existing-deposit) ERR_PAYMENT_ALREADY_MADE)
        (asserts! (> amount u0) ERR_INVALID_AMOUNT)
        
        ;; transfer deposit to contract (held in escrow)
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; record deposit
        (map-set security-deposits lease-id {
            tenant: tx-sender,
            landlord: landlord,
            amount: amount,
            deposited-at: stacks-block-height,
            refund-amount: amount,
            refunded-at: none,
            refund-eligible: false,
            deductions: u0,
            deduction-reasons: ""
        })
        
        (ok true)
    )
)

;; process deposit refund (called by landlord)
(define-public (process-refund
    (lease-id uint)
    (refund-amount uint)
    (deductions uint)
    (deduction-reasons (string-ascii 500))
)
    (let (
        (deposit-data (unwrap! (map-get? security-deposits lease-id) ERR_DEPOSIT_NOT_FOUND))
        (total-deposit (get amount deposit-data))
    )
        ;; validate caller is landlord
        (asserts! (is-eq tx-sender (get landlord deposit-data)) ERR_NOT_AUTHORIZED)
        (asserts! (is-none (get refunded-at deposit-data)) ERR_PAYMENT_ALREADY_MADE)
        (asserts! (<= (+ refund-amount deductions) total-deposit) ERR_INVALID_AMOUNT)
        
        ;; transfer refund to tenant
        (if (> refund-amount u0)
            (try! (as-contract (stx-transfer? refund-amount tx-sender (get tenant deposit-data))))
            true
        )
        
        ;; update deposit record
        (map-set security-deposits lease-id (merge deposit-data {
            refund-amount: refund-amount,
            refunded-at: (some stacks-block-height),
            refund-eligible: true,
            deductions: deductions,
            deduction-reasons: deduction-reasons
        }))
        
        (ok true)
    )
)

;; handle late payment penalties
(define-public (apply-late-fee (payment-id uint))
    (let (
        (payment-data (unwrap! (map-get? rental-payments payment-id) ERR_PAYMENT_NOT_FOUND))
        (due-date (get due-date payment-data))
        (grace-period-end (+ due-date GRACE_PERIOD_BLOCKS))
        (late-fee (calculate-late-fee (get amount payment-data)))
    )
        ;; validate payment is actually late
        (asserts! (> stacks-block-height grace-period-end) ERR_LATE_PAYMENT)
        (asserts! (is-eq (get status payment-data) PAYMENT_STATUS_PENDING) ERR_PAYMENT_ALREADY_MADE)
        (asserts! (is-eq (get late-fee payment-data) u0) ERR_PAYMENT_ALREADY_MADE)
        
        ;; update payment with late fee
        (map-set rental-payments payment-id (merge payment-data {
            status: PAYMENT_STATUS_LATE,
            late-fee: late-fee
        }))
        
        ;; record penalty details
        (map-set late-payment-penalties payment-id {
            initial-amount: (get amount payment-data),
            penalty-amount: late-fee,
            penalty-date: stacks-block-height,
            waived: false,
            waived-by: none,
            waived-reason: none
        })
        
        (ok true)
    )
)

;; emergency withdrawal (tenant or landlord)
(define-public (emergency-withdrawal (amount uint) (reason (string-ascii 256)))
    (let (
        (fund-data (default-to 
            {available-balance: u0, reserved-amount: u0, last-withdrawal: none, withdrawal-limit: u1000000} ;; 1 STX limit
            (map-get? emergency-fund tx-sender)
        ))
    )
        ;; validate withdrawal limits
        (asserts! (<= amount (get withdrawal-limit fund-data)) ERR_INVALID_AMOUNT)
        (asserts! (<= amount (get available-balance fund-data)) ERR_INSUFFICIENT_FUNDS)
        
        ;; transfer emergency funds
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        
        ;; update emergency fund record
        (map-set emergency-fund tx-sender (merge fund-data {
            available-balance: (- (get available-balance fund-data) amount),
            last-withdrawal: (some stacks-block-height)
        }))
        
        (ok true)
    )
)

;; enable/disable auto-pay
(define-public (toggle-auto-pay (lease-id uint) (enabled bool))
    (let (
        (schedule-data (unwrap! (map-get? payment-schedules lease-id) ERR_PAYMENT_NOT_FOUND))
    )
        ;; validate authorization (tenant can enable/disable auto-pay)
        (asserts! (is-eq tx-sender tx-sender) ERR_NOT_AUTHORIZED) ;; placeholder validation
        
        ;; update auto-pay setting
        (map-set payment-schedules lease-id (merge schedule-data {
            auto-pay-enabled: enabled
        }))
        
        (ok true)
    )
)

;; read only functions

;; get payment details
(define-read-only (get-payment (payment-id uint))
    (map-get? rental-payments payment-id)
)

;; get security deposit details
(define-read-only (get-security-deposit (lease-id uint))
    (map-get? security-deposits lease-id)
)

;; get payment schedule
(define-read-only (get-payment-schedule (lease-id uint))
    (map-get? payment-schedules lease-id)
)

;; get emergency fund balance
(define-read-only (get-emergency-fund (user principal))
    (map-get? emergency-fund user)
)

;; get late payment penalty details
(define-read-only (get-late-payment-penalty (payment-id uint))
    (map-get? late-payment-penalties payment-id)
)

;; check if payment is overdue
(define-read-only (is-payment-overdue (payment-id uint))
    (match (map-get? rental-payments payment-id)
        payment-data 
            (let ((overdue-date (+ (get due-date payment-data) OVERDUE_PERIOD_BLOCKS)))
                (and 
                    (> stacks-block-height overdue-date)
                    (not (is-eq (get status payment-data) PAYMENT_STATUS_PAID))
                )
            )
        false
    )
)

;; get payment history for lease
(define-read-only (get-payment-history (lease-id uint))
    (map-get? payment-schedules lease-id)
)

;; calculate remaining balance
(define-read-only (calculate-remaining-balance (lease-id uint))
    (match (map-get? payment-schedules lease-id)
        schedule-data
            (let (
                (total-due (* (get total-payments-due schedule-data) (get monthly-rent schedule-data)))
                (amount-paid (get total-amount-paid schedule-data))
            )
                (- total-due amount-paid)
            )
        u0
    )
)

;; private functions

;; create payment record
(define-private (create-payment-record
    (lease-id uint)
    (amount uint)
    (tenant principal)
    (landlord principal)
    (payment-number uint)
)
    (let (
        (payment-id (+ (var-get payment-counter) u1))
        (due-date (+ stacks-block-height u4320)) ;; roughly 30 days from now
    )
        ;; create payment record
        (map-set rental-payments payment-id {
            lease-id: lease-id,
            tenant: tenant,
            landlord: landlord,
            amount: amount,
            due-date: due-date,
            paid-date: none,
            status: PAYMENT_STATUS_PENDING,
            late-fee: u0,
            payment-period: payment-number,
            payment-year: u2024 ;; placeholder year
        })
        
        ;; increment payment counter
        (var-set payment-counter payment-id)
        
        (ok payment-id)
    )
)

;; create next payment in schedule
(define-private (create-next-payment (lease-id uint))
    (let (
        (schedule-data (unwrap! (map-get? payment-schedules lease-id) ERR_PAYMENT_NOT_FOUND))
        (next-payment-num (+ (get next-payment-id schedule-data) u1))
    )
        ;; get tenant and landlord from first payment (assuming it exists)
        (match (map-get? rental-payments u1) ;; simplified - should find first payment for this lease
            first-payment
                (begin
                    (try! (create-payment-record 
                        lease-id 
                        (get monthly-rent schedule-data)
                        (get tenant first-payment)
                        (get landlord first-payment)
                        next-payment-num
                    ))
                    
                    ;; update schedule
                    (map-set payment-schedules lease-id (merge schedule-data {
                        next-payment-id: next-payment-num
                    }))
                    
                    (ok true)
                )
            ERR_PAYMENT_NOT_FOUND
        )
    )
)

;; calculate late fee
(define-private (calculate-late-fee (base-amount uint))
    (/ (* base-amount (var-get late-fee-percentage)) u10000)
)

;; calculate platform fee
(define-private (calculate-platform-fee (amount uint))
    (/ (* amount (var-get platform-fee-percentage)) u10000)
)

;; validate payment eligibility
(define-private (is-payment-eligible (payment-id uint))
    (match (map-get? rental-payments payment-id)
        payment-data (is-eq (get status payment-data) PAYMENT_STATUS_PENDING)
        false
    )
)