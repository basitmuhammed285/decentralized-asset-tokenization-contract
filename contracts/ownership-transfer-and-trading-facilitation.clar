;; Ownership Transfer and Trading Facilitation Smart Contract
;; This contract manages the secure transfer and trading of tokenized assets
;; NOTE: This implementation avoids cross-contract calls and traits.

;; -----------------------------
;; Constants and Errors
;; -----------------------------
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INVALID-ASSET (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE (err u102))
(define-constant ERR-INVALID-AMOUNT (err u103))
(define-constant ERR-INVALID-PRICE (err u104))
(define-constant ERR-ORDER-NOT-FOUND (err u105))
(define-constant ERR-INSUFFICIENT-PAYMENT (err u106))
(define-constant ERR-ESCROW-NOT-FOUND (err u108))
(define-constant ERR-ESCROW-EXPIRED (err u109))
(define-constant ERR-ESCROW-ALREADY-RELEASED (err u110))

;; -----------------------------
;; Configuration Variables
;; -----------------------------
(define-data-var contract-owner principal tx-sender)
(define-data-var next-order-id uint u1)
(define-data-var next-escrow-id uint u1)
(define-data-var platform-fee-rate uint u250) ;; 2.5% in basis points (250/10000)
(define-data-var min-order-amount uint u1)
(define-data-var max-escrow-duration uint u144) ;; ~24 hours in blocks

;; -----------------------------
;; Storage Maps
;; -----------------------------
(define-map asset-balances 
  { asset-id: (string-ascii 64), owner: principal } 
  { balance: uint })

;; Amount of asset that is locked (reserved) by an open order
(define-map locked-balances
  { asset-id: (string-ascii 64), owner: principal }
  { locked: uint })

(define-map trading-orders
  { order-id: uint }
  {
    asset-id: (string-ascii 64),
    seller: principal,
    amount: uint,
    price-per-unit: uint,
    total-price: uint,
    status: (string-ascii 20),
    created-at: uint,
    expires-at: uint
  })

(define-map escrow-accounts
  { escrow-id: uint }
  {
    buyer: principal,
    seller: principal,
    asset-id: (string-ascii 64),
    amount: uint,
    price: uint,
    status: (string-ascii 20),
    created-at: uint,
    expires-at: uint,
    order-id: uint
  })

(define-map user-order-history
  { user: principal, order-id: uint }
  { order-type: (string-ascii 10), timestamp: uint })

(define-map asset-metadata
  { asset-id: (string-ascii 64) }
  {
    name: (string-ascii 100),
    description: (string-ascii 500),
    total-supply: uint,
    created-by: principal,
    is-active: bool
  })

;; -----------------------------
;; Read-only functions
;; -----------------------------
(define-read-only (get-asset-balance (asset-id (string-ascii 64)) (owner principal))
  (default-to u0 
    (get balance 
      (map-get? asset-balances { asset-id: asset-id, owner: owner }))))

(define-read-only (get-locked-balance (asset-id (string-ascii 64)) (owner principal))
  (default-to u0
    (get locked
      (map-get? locked-balances { asset-id: asset-id, owner: owner }))))

(define-read-only (get-trading-order (order-id uint))
  (map-get? trading-orders { order-id: order-id }))

(define-read-only (get-escrow-account (escrow-id uint))
  (map-get? escrow-accounts { escrow-id: escrow-id }))

(define-read-only (get-platform-fee-rate)
  (var-get platform-fee-rate))

(define-read-only (calculate-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-rate)) u10000))

(define-read-only (get-asset-metadata (asset-id (string-ascii 64)))
  (map-get? asset-metadata { asset-id: asset-id }))

(define-read-only (is-asset-active (asset-id (string-ascii 64)))
  (match (get-asset-metadata asset-id)
    asset-data (get is-active asset-data)
    false))

;; -----------------------------
;; Private utility functions
;; -----------------------------
(define-private (is-valid-asset (asset-id (string-ascii 64)))
  (is-some (get-asset-metadata asset-id)))

(define-private (update-asset-balance (asset-id (string-ascii 64)) (owner principal) (new-balance uint))
  (map-set asset-balances 
    { asset-id: asset-id, owner: owner }
    { balance: new-balance }))

(define-private (set-locked-balance (asset-id (string-ascii 64)) (owner principal) (amt uint))
  (map-set locked-balances { asset-id: asset-id, owner: owner } { locked: amt }))

(define-private (available-balance (asset-id (string-ascii 64)) (owner principal))
  (let ((bal (get-asset-balance asset-id owner))
        (lock (get-locked-balance asset-id owner)))
    (if (>= bal lock) (- bal lock) u0)))

(define-private (transfer-asset-internal (asset-id (string-ascii 64)) (from principal) (to principal) (amount uint))
  (let ((from-balance (get-asset-balance asset-id from))
        (from-locked (get-locked-balance asset-id from))
        (to-balance (get-asset-balance asset-id to)))
    (if (and (>= amount u1) (>= from-balance (+ from-locked amount)))
      (begin
        (update-asset-balance asset-id from (- from-balance amount))
        (update-asset-balance asset-id to (+ to-balance amount))
        (ok true))
      ERR-INSUFFICIENT-BALANCE)))

(define-private (generate-order-id)
  (let ((current-id (var-get next-order-id)))
    (var-set next-order-id (+ current-id u1))
    current-id))

(define-private (generate-escrow-id)
  (let ((current-id (var-get next-escrow-id)))
    (var-set next-escrow-id (+ current-id u1))
    current-id))

(define-private (only-owner)
  (begin
    (asserts! (is-eq tx-sender (var-get contract-owner)) ERR-NOT-AUTHORIZED)
    (ok true)))

;; -----------------------------
;; Public functions
;; -----------------------------
(define-public (register-asset (asset-id (string-ascii 64)) (name (string-ascii 100)) 
                              (description (string-ascii 500)) (total-supply uint))
  (if (is-none (get-asset-metadata asset-id))
    (begin
      (map-set asset-metadata
        { asset-id: asset-id }
        {
          name: name,
          description: description,
          total-supply: total-supply,
          created-by: tx-sender,
          is-active: true
        })
      (update-asset-balance asset-id tx-sender total-supply)
      (set-locked-balance asset-id tx-sender u0)
      (ok asset-id))
    ERR-INVALID-ASSET))

(define-public (create-sell-order (asset-id (string-ascii 64)) (amount uint) (price-per-unit uint))
  (let ((order-id (generate-order-id))
        (total-price (* amount price-per-unit))
        (current-block-height block-height)
        (expires-at (+ block-height u1440)))
    (asserts! (is-valid-asset asset-id) ERR-INVALID-ASSET)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (> price-per-unit u0) ERR-INVALID-PRICE)
    (asserts! (>= (available-balance asset-id tx-sender) amount) ERR-INSUFFICIENT-BALANCE)

    ;; Reserve (lock) seller's tokens
    (let ((current-locked (get-locked-balance asset-id tx-sender)))
      (set-locked-balance asset-id tx-sender (+ current-locked amount)))

    (map-set trading-orders
      { order-id: order-id }
      {
        asset-id: asset-id,
        seller: tx-sender,
        amount: amount,
        price-per-unit: price-per-unit,
        total-price: total-price,
        status: "active",
        created-at: current-block-height,
        expires-at: expires-at
      })

    (map-set user-order-history
      { user: tx-sender, order-id: order-id }
      { order-type: "sell", timestamp: current-block-height })

    (ok order-id)))

(define-public (execute-buy-order (order-id uint) (payment uint))
  (let ((order-data (unwrap! (get-trading-order order-id) ERR-ORDER-NOT-FOUND))
        (escrow-id (generate-escrow-id))
        (current-block-height block-height))
    (asserts! (is-eq (get status order-data) "active") ERR-ORDER-NOT-FOUND)
    (asserts! (<= current-block-height (get expires-at order-data)) ERR-ORDER-NOT-FOUND)
    (asserts! (>= payment (get total-price order-data)) ERR-INSUFFICIENT-PAYMENT)

    ;; Create escrow account (payment accounting is abstracted; no token transfers here)
    (map-set escrow-accounts
      { escrow-id: escrow-id }
      {
        buyer: tx-sender,
        seller: (get seller order-data),
        asset-id: (get asset-id order-data),
        amount: (get amount order-data),
        price: (get total-price order-data),
        status: "pending",
        created-at: current-block-height,
        expires-at: (+ current-block-height (var-get max-escrow-duration)),
        order-id: order-id
      })

    ;; Update order status -> in-escrow
    (map-set trading-orders
      { order-id: order-id }
      (merge order-data { status: "in-escrow" }))

    (map-set user-order-history
      { user: tx-sender, order-id: order-id }
      { order-type: "buy", timestamp: current-block-height })

    (ok escrow-id)))

(define-public (release-escrow (escrow-id uint))
  (let ((escrow-data (unwrap! (get-escrow-account escrow-id) ERR-ESCROW-NOT-FOUND))
        (current-block-height block-height)
        (seller (get seller escrow-data))
        (buyer (get buyer escrow-data))
        (aid (get asset-id escrow-data))
        (amt (get amount escrow-data)))
    (asserts! (is-eq (get status escrow-data) "pending") ERR-ESCROW-ALREADY-RELEASED)
    (asserts! (<= current-block-height (get expires-at escrow-data)) ERR-ESCROW-EXPIRED)
    (asserts! (or (is-eq tx-sender buyer) (is-eq tx-sender seller) (is-eq tx-sender (var-get contract-owner))) ERR-NOT-AUTHORIZED)

    ;; Unlock seller tokens and transfer to buyer
    (let ((current-locked (get-locked-balance aid seller)))
      (asserts! (>= current-locked amt) ERR-INSUFFICIENT-BALANCE)
      (set-locked-balance aid seller (- current-locked amt)))

    (try! (transfer-asset-internal aid seller buyer amt))

    ;; Complete escrow and order
    (map-set escrow-accounts { escrow-id: escrow-id } (merge escrow-data { status: "completed" }))
    (let ((order-id (get order-id escrow-data))
          (od (unwrap-panic (get-trading-order (get order-id escrow-data)))))
      (map-set trading-orders { order-id: order-id } (merge od { status: "completed" })))

    (ok true)))

(define-public (cancel-order (order-id uint))
  (let ((od (unwrap! (get-trading-order order-id) ERR-ORDER-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get seller od)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status od) "active") ERR-ORDER-NOT-FOUND)

    ;; Unlock the reserved amount
    (let ((aid (get asset-id od))
          (amt (get amount od))
          (locked (get-locked-balance (get asset-id od) (get seller od))))
      (asserts! (>= locked amt) ERR-INSUFFICIENT-BALANCE)
      (set-locked-balance aid (get seller od) (- locked amt)))

    ;; Update order status
    (map-set trading-orders { order-id: order-id } (merge od { status: "cancelled" }))

    (ok true)))

(define-public (transfer-asset (asset-id (string-ascii 64)) (to principal) (amount uint))
  (begin
    (asserts! (is-valid-asset asset-id) ERR-INVALID-ASSET)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (transfer-asset-internal asset-id tx-sender to amount)))

;; -----------------------------
;; Admin functions
;; -----------------------------
(define-public (set-platform-fee-rate (new-rate uint))
  (begin
    (try! (only-owner))
    (asserts! (<= new-rate u1000) ERR-INVALID-AMOUNT) ;; Max 10%
    (var-set platform-fee-rate new-rate)
    (ok true)))

(define-public (set-min-order-amount (new-amount uint))
  (begin
    (try! (only-owner))
    (var-set min-order-amount new-amount)
    (ok true)))

(define-public (deactivate-asset (asset-id (string-ascii 64)))
  (let ((asset-data (unwrap! (get-asset-metadata asset-id) ERR-INVALID-ASSET)))
    (asserts! (or (is-eq tx-sender (var-get contract-owner)) 
                  (is-eq tx-sender (get created-by asset-data))) ERR-NOT-AUTHORIZED)
    (map-set asset-metadata
      { asset-id: asset-id }
      (merge asset-data { is-active: false }))
    (ok true)))

;; -----------------------------
;; Emergency functions
;; -----------------------------
(define-public (emergency-pause-asset (asset-id (string-ascii 64)))
  (begin (try! (only-owner)) (deactivate-asset asset-id)))

(define-public (emergency-release-escrow (escrow-id uint))
  (let ((escrow-data (unwrap! (get-escrow-account escrow-id) ERR-ESCROW-NOT-FOUND)))
    (try! (only-owner))
    (let ((aid (get asset-id escrow-data))
          (seller (get seller escrow-data))
          (amt (get amount escrow-data))
          (locked (get-locked-balance (get asset-id escrow-data) (get seller escrow-data))))
      (asserts! (>= locked amt) ERR-INSUFFICIENT-BALANCE)
      (set-locked-balance aid seller (- locked amt)))
    (map-set escrow-accounts { escrow-id: escrow-id } (merge escrow-data { status: "emergency-cancelled" }))
    (ok true)))
