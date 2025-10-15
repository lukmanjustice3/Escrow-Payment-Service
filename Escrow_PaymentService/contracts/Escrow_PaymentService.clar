;; Escrow Payment Service Smart Contract
;; A secure escrow system for peer-to-peer transactions

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-already-exists (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-invalid-amount (err u106))

;; Escrow Status
(define-constant status-pending u0)
(define-constant status-completed u1)
(define-constant status-refunded u2)
(define-constant status-disputed u3)

;; Data Variables
(define-data-var escrow-counter uint u0)
(define-data-var platform-fee-percentage uint u2) ;; 2% fee

;; Data Maps
(define-map escrows
    uint
    {
        buyer: principal,
        seller: principal,
        amount: uint,
        status: uint,
        arbiter: (optional principal),
        description: (string-ascii 256)
    }
)

(define-map escrow-ownership
    { escrow-id: uint, user: principal }
    bool
)

;; Read-only functions

(define-read-only (get-escrow (escrow-id uint))
    (map-get? escrows escrow-id)
)

(define-read-only (get-escrow-counter)
    (var-get escrow-counter)
)

(define-read-only (get-platform-fee-percentage)
    (var-get platform-fee-percentage)
)

(define-read-only (calculate-platform-fee (amount uint))
    (/ (* amount (var-get platform-fee-percentage)) u100)
)

(define-read-only (is-participant (escrow-id uint) (user principal))
    (match (map-get? escrows escrow-id)
        escrow-data (or 
            (is-eq user (get buyer escrow-data))
            (is-eq user (get seller escrow-data))
            (match (get arbiter escrow-data)
                arbiter-principal (is-eq user arbiter-principal)
                false
            )
        )
        false
    )
)

;; Private functions

(define-private (increment-escrow-counter)
    (let ((current-count (var-get escrow-counter)))
        (var-set escrow-counter (+ current-count u1))
        current-count
    )
)

;; Public functions

;; Create a new escrow
(define-public (create-escrow 
    (seller principal) 
    (amount uint) 
    (arbiter (optional principal))
    (description (string-ascii 256))
)
    (let 
        (
            (escrow-id (increment-escrow-counter))
            (buyer tx-sender)
        )
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (not (is-eq buyer seller)) err-unauthorized)
        
        ;; Transfer funds to contract
        (try! (stx-transfer? amount buyer (as-contract tx-sender)))
        
        ;; Create escrow record
        (map-set escrows escrow-id {
            buyer: buyer,
            seller: seller,
            amount: amount,
            status: status-pending,
            arbiter: arbiter,
            description: description
        })
        
        ;; Set ownership mapping
        (map-set escrow-ownership { escrow-id: escrow-id, user: buyer } true)
        (map-set escrow-ownership { escrow-id: escrow-id, user: seller } true)
        
        (ok escrow-id)
    )
)

;; Release funds to seller (buyer confirms delivery)
(define-public (release-funds (escrow-id uint))
    (let 
        (
            (escrow-data (unwrap! (map-get? escrows escrow-id) err-not-found))
            (buyer (get buyer escrow-data))
            (seller (get seller escrow-data))
            (amount (get amount escrow-data))
            (current-status (get status escrow-data))
            (platform-fee (calculate-platform-fee amount))
            (seller-amount (- amount platform-fee))
        )
        ;; Only buyer can release funds
        (asserts! (is-eq tx-sender buyer) err-unauthorized)
        ;; Must be in pending status
        (asserts! (is-eq current-status status-pending) err-invalid-status)
        
        ;; Update status
        (map-set escrows escrow-id 
            (merge escrow-data { status: status-completed })
        )
        
        ;; Transfer funds to seller (minus fee)
        (try! (as-contract (stx-transfer? seller-amount tx-sender seller)))
        
        ;; Transfer platform fee to contract owner
        (try! (as-contract (stx-transfer? platform-fee tx-sender contract-owner)))
        
        (ok true)
    )
)

;; Refund to buyer (seller cancels or fails to deliver)
(define-public (refund-buyer (escrow-id uint))
    (let 
        (
            (escrow-data (unwrap! (map-get? escrows escrow-id) err-not-found))
            (buyer (get buyer escrow-data))
            (seller (get seller escrow-data))
            (amount (get amount escrow-data))
            (current-status (get status escrow-data))
        )
        ;; Only seller can initiate refund
        (asserts! (is-eq tx-sender seller) err-unauthorized)
        ;; Must be in pending status
        (asserts! (is-eq current-status status-pending) err-invalid-status)
        
        ;; Update status
        (map-set escrows escrow-id 
            (merge escrow-data { status: status-refunded })
        )
        
        ;; Transfer funds back to buyer
        (try! (as-contract (stx-transfer? amount tx-sender buyer)))
        
        (ok true)
    )
)

;; Raise dispute (either party can dispute)
(define-public (raise-dispute (escrow-id uint))
    (let 
        (
            (escrow-data (unwrap! (map-get? escrows escrow-id) err-not-found))
            (current-status (get status escrow-data))
        )
        ;; Must be buyer or seller
        (asserts! (is-participant escrow-id tx-sender) err-unauthorized)
        ;; Must be in pending status
        (asserts! (is-eq current-status status-pending) err-invalid-status)
        ;; Must have an arbiter
        (asserts! (is-some (get arbiter escrow-data)) err-unauthorized)
        
        ;; Update status to disputed
        (map-set escrows escrow-id 
            (merge escrow-data { status: status-disputed })
        )
        
        (ok true)
    )
)

;; Resolve dispute (arbiter decides who gets the funds)
(define-public (resolve-dispute (escrow-id uint) (release-to-seller bool))
    (let 
        (
            (escrow-data (unwrap! (map-get? escrows escrow-id) err-not-found))
            (buyer (get buyer escrow-data))
            (seller (get seller escrow-data))
            (amount (get amount escrow-data))
            (current-status (get status escrow-data))
            (arbiter-principal (unwrap! (get arbiter escrow-data) err-unauthorized))
            (platform-fee (calculate-platform-fee amount))
            (net-amount (- amount platform-fee))
        )
        ;; Only arbiter can resolve
        (asserts! (is-eq tx-sender arbiter-principal) err-unauthorized)
        ;; Must be in disputed status
        (asserts! (is-eq current-status status-disputed) err-invalid-status)
        
        ;; Update status based on resolution
        (if release-to-seller
            (begin
                (map-set escrows escrow-id 
                    (merge escrow-data { status: status-completed })
                )
                ;; Transfer to seller (minus fee)
                (try! (as-contract (stx-transfer? net-amount tx-sender seller)))
                (try! (as-contract (stx-transfer? platform-fee tx-sender contract-owner)))
            )
            (begin
                (map-set escrows escrow-id 
                    (merge escrow-data { status: status-refunded })
                )
                ;; Full refund to buyer (no fee on refund)
                (try! (as-contract (stx-transfer? amount tx-sender buyer)))
            )
        )
        
        (ok true)
    )
)

;; Update platform fee (owner only)
(define-public (set-platform-fee (new-fee uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= new-fee u10) err-invalid-amount) ;; Max 10%
        (var-set platform-fee-percentage new-fee)
        (ok true)
    )
)