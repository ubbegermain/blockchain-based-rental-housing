;; title: lease-agreement
;; version: 1.0.0
;; summary: Smart contract to register rental agreements and conditions
;; description: Manages rental property leases, tenant applications, and agreement lifecycle

;; traits
;;

;; token definitions
;;

;; constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u401))
(define-constant ERR_LEASE_NOT_FOUND (err u404))
(define-constant ERR_LEASE_EXISTS (err u409))
(define-constant ERR_INVALID_AMOUNT (err u400))
(define-constant ERR_LEASE_EXPIRED (err u410))
(define-constant ERR_INSUFFICIENT_DEPOSIT (err u402))
(define-constant ERR_LEASE_ALREADY_SIGNED (err u403))
(define-constant ERR_LEASE_NOT_ACTIVE (err u405))
(define-constant ERR_INVALID_STATUS (err u406))

;; lease status constants
(define-constant LEASE_STATUS_DRAFT u0)
(define-constant LEASE_STATUS_PENDING u1)
(define-constant LEASE_STATUS_ACTIVE u2)
(define-constant LEASE_STATUS_TERMINATED u3)
(define-constant LEASE_STATUS_EXPIRED u4)
(define-constant LEASE_STATUS_DISPUTED u5)

;; data vars
(define-data-var lease-counter uint u0)
(define-data-var platform-fee-percentage uint u250) ;; 2.5% in basis points

;; data maps
(define-map leases
    uint ;; lease-id
    {
        landlord: principal,
        tenant: (optional principal),
        property-address: (string-ascii 256),
        monthly-rent: uint,
        security-deposit: uint,
        lease-start: uint,
        lease-end: uint,
        status: uint,
        created-at: uint,
        signed-at: (optional uint),
        terms-hash: (buff 32)
    }
)

(define-map property-details
    uint ;; lease-id
    {
        bedrooms: uint,
        bathrooms: uint,
        square-footage: uint,
        property-type: (string-ascii 50),
        amenities: (string-ascii 500),
        description: (string-ascii 1000)
    }
)

(define-map lease-applications
    {lease-id: uint, applicant: principal}
    {
        application-date: uint,
        deposit-amount: uint,
        background-check: bool,
        income-verification: bool,
        references: (string-ascii 500),
        status: uint ;; 0: pending, 1: approved, 2: rejected
    }
)

(define-map dispute-records
    uint ;; lease-id
    {
        initiated-by: principal,
        dispute-type: (string-ascii 100),
        description: (string-ascii 1000),
        created-at: uint,
        resolved-at: (optional uint),
        resolution: (optional (string-ascii 500))
    }
)

;; landlord properties mapping
(define-map landlord-properties
    principal ;; landlord
    (list 50 uint) ;; list of lease-ids
)

;; tenant lease history
(define-map tenant-history
    principal ;; tenant
    (list 20 uint) ;; list of lease-ids
)

;; public functions

;; create a new lease agreement
(define-public (create-lease
    (property-address (string-ascii 256))
    (monthly-rent uint)
    (security-deposit uint)
    (lease-duration-months uint)
    (terms-hash (buff 32))
    (bedrooms uint)
    (bathrooms uint)
    (square-footage uint)
    (property-type (string-ascii 50))
    (amenities (string-ascii 500))
    (description (string-ascii 1000))
)
    (let (
        (lease-id (+ (var-get lease-counter) u1))
        (current-block stacks-block-height)
        (lease-end (+ current-block (* lease-duration-months u4320))) ;; ~30 days per month
        (existing-properties (default-to (list) (map-get? landlord-properties tx-sender)))
    )
        ;; validate inputs
        (asserts! (> monthly-rent u0) ERR_INVALID_AMOUNT)
        (asserts! (> security-deposit u0) ERR_INVALID_AMOUNT)
        (asserts! (> lease-duration-months u0) ERR_INVALID_AMOUNT)
        
        ;; create lease record
        (map-set leases lease-id {
            landlord: tx-sender,
            tenant: none,
            property-address: property-address,
            monthly-rent: monthly-rent,
            security-deposit: security-deposit,
            lease-start: current-block,
            lease-end: lease-end,
            status: LEASE_STATUS_DRAFT,
            created-at: current-block,
            signed-at: none,
            terms-hash: terms-hash
        })
        
        ;; store property details
        (map-set property-details lease-id {
            bedrooms: bedrooms,
            bathrooms: bathrooms,
            square-footage: square-footage,
            property-type: property-type,
            amenities: amenities,
            description: description
        })
        
        ;; update landlord properties list
        (map-set landlord-properties tx-sender 
            (unwrap-panic (as-max-len? (append existing-properties lease-id) u50))
        )
        
        ;; increment counter
        (var-set lease-counter lease-id)
        
        (ok lease-id)
    )
)

;; tenant applies for a lease
(define-public (apply-for-lease
    (lease-id uint)
    (references (string-ascii 500))
)
    (let (
        (lease-data (unwrap! (map-get? leases lease-id) ERR_LEASE_NOT_FOUND))
        (deposit-required (get security-deposit lease-data))
    )
        ;; validate lease exists and is available
        (asserts! (is-eq (get status lease-data) LEASE_STATUS_DRAFT) ERR_INVALID_STATUS)
        (asserts! (is-none (get tenant lease-data)) ERR_LEASE_EXISTS)
        
        ;; check if already applied
        (asserts! (is-none (map-get? lease-applications {lease-id: lease-id, applicant: tx-sender})) ERR_LEASE_EXISTS)
        
        ;; store application
        (map-set lease-applications {lease-id: lease-id, applicant: tx-sender} {
            application-date: stacks-block-height,
            deposit-amount: u0,
            background-check: false,
            income-verification: false,
            references: references,
            status: u0 ;; pending
        })
        
        (ok true)
    )
)

;; landlord approves a tenant application and activates lease
(define-public (approve-application
    (lease-id uint)
    (tenant principal)
)
    (let (
        (lease-data (unwrap! (map-get? leases lease-id) ERR_LEASE_NOT_FOUND))
        (application-data (unwrap! (map-get? lease-applications {lease-id: lease-id, applicant: tenant}) ERR_LEASE_NOT_FOUND))
        (existing-tenant-history (default-to (list) (map-get? tenant-history tenant)))
    )
        ;; validate caller is landlord
        (asserts! (is-eq tx-sender (get landlord lease-data)) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status lease-data) LEASE_STATUS_DRAFT) ERR_INVALID_STATUS)
        
        ;; update lease with tenant and status
        (map-set leases lease-id (merge lease-data {
            tenant: (some tenant),
            status: LEASE_STATUS_PENDING,
            signed-at: (some stacks-block-height)
        }))
        
        ;; update application status
        (map-set lease-applications {lease-id: lease-id, applicant: tenant}
            (merge application-data {status: u1}) ;; approved
        )
        
        ;; add to tenant history
        (map-set tenant-history tenant 
            (unwrap-panic (as-max-len? (append existing-tenant-history lease-id) u20))
        )
        
        (ok true)
    )
)

;; tenant confirms and activates lease by paying security deposit
(define-public (sign-lease (lease-id uint))
    (let (
        (lease-data (unwrap! (map-get? leases lease-id) ERR_LEASE_NOT_FOUND))
        (deposit-amount (get security-deposit lease-data))
    )
        ;; validate caller is approved tenant
        (asserts! (is-eq (some tx-sender) (get tenant lease-data)) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status lease-data) LEASE_STATUS_PENDING) ERR_INVALID_STATUS)
        
        ;; transfer security deposit to contract
        (try! (stx-transfer? deposit-amount tx-sender (as-contract tx-sender)))
        
        ;; activate lease
        (map-set leases lease-id (merge lease-data {
            status: LEASE_STATUS_ACTIVE
        }))
        
        (ok true)
    )
)

;; terminate lease (can be called by landlord or tenant)
(define-public (terminate-lease (lease-id uint) (reason (string-ascii 256)))
    (let (
        (lease-data (unwrap! (map-get? leases lease-id) ERR_LEASE_NOT_FOUND))
    )
        ;; validate caller is landlord or tenant
        (asserts! (or 
            (is-eq tx-sender (get landlord lease-data))
            (is-eq (some tx-sender) (get tenant lease-data))
        ) ERR_NOT_AUTHORIZED)
        
        (asserts! (is-eq (get status lease-data) LEASE_STATUS_ACTIVE) ERR_LEASE_NOT_ACTIVE)
        
        ;; update lease status
        (map-set leases lease-id (merge lease-data {
            status: LEASE_STATUS_TERMINATED
        }))
        
        (ok true)
    )
)

;; initiate dispute
(define-public (initiate-dispute 
    (lease-id uint)
    (dispute-type (string-ascii 100))
    (description (string-ascii 1000))
)
    (let (
        (lease-data (unwrap! (map-get? leases lease-id) ERR_LEASE_NOT_FOUND))
    )
        ;; validate caller is landlord or tenant
        (asserts! (or 
            (is-eq tx-sender (get landlord lease-data))
            (is-eq (some tx-sender) (get tenant lease-data))
        ) ERR_NOT_AUTHORIZED)
        
        (asserts! (is-eq (get status lease-data) LEASE_STATUS_ACTIVE) ERR_LEASE_NOT_ACTIVE)
        
        ;; create dispute record
        (map-set dispute-records lease-id {
            initiated-by: tx-sender,
            dispute-type: dispute-type,
            description: description,
            created-at: stacks-block-height,
            resolved-at: none,
            resolution: none
        })
        
        ;; update lease status to disputed
        (map-set leases lease-id (merge lease-data {
            status: LEASE_STATUS_DISPUTED
        }))
        
        (ok true)
    )
)

;; read only functions

;; get lease details
(define-read-only (get-lease (lease-id uint))
    (map-get? leases lease-id)
)

;; get property details
(define-read-only (get-property-details (lease-id uint))
    (map-get? property-details lease-id)
)

;; get application details
(define-read-only (get-application (lease-id uint) (applicant principal))
    (map-get? lease-applications {lease-id: lease-id, applicant: applicant})
)

;; get dispute details
(define-read-only (get-dispute (lease-id uint))
    (map-get? dispute-records lease-id)
)

;; get landlord properties
(define-read-only (get-landlord-properties (landlord principal))
    (map-get? landlord-properties landlord)
)

;; get tenant history
(define-read-only (get-tenant-history (tenant principal))
    (map-get? tenant-history tenant)
)

;; get current lease counter
(define-read-only (get-lease-counter)
    (var-get lease-counter)
)

;; check if lease is active
(define-read-only (is-lease-active (lease-id uint))
    (match (map-get? leases lease-id)
        lease-data (is-eq (get status lease-data) LEASE_STATUS_ACTIVE)
        false
    )
)

;; private functions

;; calculate platform fee
(define-private (calculate-platform-fee (amount uint))
    (/ (* amount (var-get platform-fee-percentage)) u10000)
)

;; validate lease expiry
(define-private (is-lease-expired (lease-end uint))
    (> stacks-block-height lease-end)
)