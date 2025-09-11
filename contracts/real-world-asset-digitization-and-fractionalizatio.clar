;; Real-World Asset Digitization and Fractionalization Smart Contract
;; This contract handles the conversion of physical assets into digital tokens
;; and enables fractional ownership through token subdivision

;; -----------------------------
;; Constants and Errors
;; -----------------------------
(define-constant ERR-NOT-AUTHORIZED (err u200))
(define-constant ERR-ASSET-NOT-FOUND (err u201))
(define-constant ERR-INSUFFICIENT-SHARES (err u202))
(define-constant ERR-INVALID-AMOUNT (err u203))
(define-constant ERR-INVALID-ASSET (err u204))
(define-constant ERR-ASSET-ALREADY-EXISTS (err u205))
(define-constant ERR-ASSET-NOT-ACTIVE (err u206))
(define-constant ERR-VALUATION-NOT-FOUND (err u207))
(define-constant ERR-INVALID-PRICE (err u208))
(define-constant ERR-REDEMPTION-NOT-ALLOWED (err u209))
(define-constant ERR-INSUFFICIENT-FUNDS (err u210))

;; -----------------------------
;; Configuration Variables
;; -----------------------------
(define-data-var contract-owner principal tx-sender)
(define-data-var next-asset-id uint u1)
(define-data-var next-valuation-id uint u1)
(define-data-var next-redemption-id uint u1)
(define-data-var platform-fee-rate uint u100) ;; 1% in basis points
(define-data-var min-share-amount uint u1)
(define-data-var valuation-validity-period uint u2880) ;; ~48 hours in blocks

;; -----------------------------
;; Storage Maps
;; -----------------------------
(define-map digital-assets
  { asset-id: uint }
  {
    name: (string-ascii 100),
    description: (string-ascii 500),
    asset-type: (string-ascii 50),
    physical-location: (string-ascii 200),
    total-shares: uint,
    share-price: uint,
    created-by: principal,
    creation-date: uint,
    last-valuation: uint,
    status: (string-ascii 20),
    metadata-uri: (string-ascii 200)
  })

(define-map asset-ownership
  { asset-id: uint, owner: principal }
  { shares: uint })

(define-map asset-valuations
  { valuation-id: uint }
  {
    asset-id: uint,
    valuation-amount: uint,
    valuator: principal,
    valuation-date: uint,
    confidence-score: uint,
    methodology: (string-ascii 100),
    is-active: bool
  })

(define-map redemption-requests
  { redemption-id: uint }
  {
    asset-id: uint,
    requester: principal,
    shares-amount: uint,
    requested-at: uint,
    status: (string-ascii 20),
    redemption-price: uint
  })

(define-map buyout-offers
  { asset-id: uint, offeror: principal }
  {
    offer-price: uint,
    shares-target: uint,
    offer-expiry: uint,
    status: (string-ascii 20)
  })

(define-map asset-dividends
  { asset-id: uint, distribution-id: uint }
  {
    total-amount: uint,
    per-share-amount: uint,
    distribution-date: uint,
    distributor: principal
  })

;; -----------------------------
;; Read-only functions
;; -----------------------------
(define-read-only (get-digital-asset (asset-id uint))
  (map-get? digital-assets { asset-id: asset-id }))

(define-read-only (get-asset-ownership (asset-id uint) (owner principal))
  (default-to u0
    (get shares
      (map-get? asset-ownership { asset-id: asset-id, owner: owner }))))

(define-read-only (get-asset-valuation (valuation-id uint))
  (map-get? asset-valuations { valuation-id: valuation-id }))

(define-read-only (get-redemption-request (redemption-id uint))
  (map-get? redemption-requests { redemption-id: redemption-id }))

(define-read-only (get-buyout-offer (asset-id uint) (offeror principal))
  (map-get? buyout-offers { asset-id: asset-id, offeror: offeror }))

(define-read-only (calculate-share-value (asset-id uint) (shares uint))
  (match (get-digital-asset asset-id)
    asset-data (* shares (get share-price asset-data))
    u0))

(define-read-only (get-total-asset-value (asset-id uint))
  (match (get-digital-asset asset-id)
    asset-data (* (get total-shares asset-data) (get share-price asset-data))
    u0))

(define-read-only (is-asset-active (asset-id uint))
  (match (get-digital-asset asset-id)
    asset-data (is-eq (get status asset-data) "active")
    false))

;; -----------------------------
;; Private utility functions
;; -----------------------------
(define-private (is-valid-asset (asset-id uint))
  (is-some (get-digital-asset asset-id)))

(define-private (update-share-ownership (asset-id uint) (owner principal) (new-shares uint))
  (map-set asset-ownership
    { asset-id: asset-id, owner: owner }
    { shares: new-shares }))

(define-private (transfer-shares-internal (asset-id uint) (from principal) (to principal) (amount uint))
  (let ((from-shares (get-asset-ownership asset-id from))
        (to-shares (get-asset-ownership asset-id to)))
    (if (and (>= from-shares amount) (> amount u0))
      (begin
        (update-share-ownership asset-id from (- from-shares amount))
        (update-share-ownership asset-id to (+ to-shares amount))
        (ok true))
      ERR-INSUFFICIENT-SHARES)))

(define-private (generate-asset-id)
  (let ((current-id (var-get next-asset-id)))
    (var-set next-asset-id (+ current-id u1))
    current-id))

(define-private (generate-valuation-id)
  (let ((current-id (var-get next-valuation-id)))
    (var-set next-valuation-id (+ current-id u1))
    current-id))

(define-private (generate-redemption-id)
  (let ((current-id (var-get next-redemption-id)))
    (var-set next-redemption-id (+ current-id u1))
    current-id))

(define-private (only-owner)
  (begin
    (asserts! (is-eq tx-sender (var-get contract-owner)) ERR-NOT-AUTHORIZED)
    (ok true)))

(define-private (only-asset-owner-or-admin (asset-id uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND)))
    (asserts! (or (is-eq tx-sender (get created-by asset-data))
                  (is-eq tx-sender (var-get contract-owner))) ERR-NOT-AUTHORIZED)
    (ok true)))

;; -----------------------------
;; Core digitization functions
;; -----------------------------
(define-public (digitize-asset (name (string-ascii 100))
                              (description (string-ascii 500))
                              (asset-type (string-ascii 50))
                              (physical-location (string-ascii 200))
                              (total-shares uint)
                              (initial-share-price uint)
                              (metadata-uri (string-ascii 200)))
  (let ((asset-id (generate-asset-id))
        (current-block-height block-height))
    (asserts! (> total-shares u0) ERR-INVALID-AMOUNT)
    (asserts! (> initial-share-price u0) ERR-INVALID-PRICE)
    
    ;; Create the digital asset record
    (map-set digital-assets
      { asset-id: asset-id }
      {
        name: name,
        description: description,
        asset-type: asset-type,
        physical-location: physical-location,
        total-shares: total-shares,
        share-price: initial-share-price,
        created-by: tx-sender,
        creation-date: current-block-height,
        last-valuation: current-block-height,
        status: "active",
        metadata-uri: metadata-uri
      })
    
    ;; Assign all initial shares to the creator
    (update-share-ownership asset-id tx-sender total-shares)
    
    (ok asset-id)))

(define-public (fractionalize-shares (asset-id uint) (additional-shares uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND))
        (current-owner-shares (get-asset-ownership asset-id tx-sender)))
    (asserts! (is-asset-active asset-id) ERR-ASSET-NOT-ACTIVE)
    (try! (only-asset-owner-or-admin asset-id))
    (asserts! (> additional-shares u0) ERR-INVALID-AMOUNT)
    
    (let ((new-total-shares (+ (get total-shares asset-data) additional-shares))
          (adjusted-share-price (/ (* (get share-price asset-data) (get total-shares asset-data)) new-total-shares)))
      
      ;; Update asset with new total shares and adjusted price
      (map-set digital-assets
        { asset-id: asset-id }
        (merge asset-data {
          total-shares: new-total-shares,
          share-price: adjusted-share-price
        }))
      
      ;; Add new shares to the creator
      (update-share-ownership asset-id tx-sender (+ current-owner-shares additional-shares))
      
      (ok new-total-shares))))

;; -----------------------------
;; Trading and transfer functions
;; -----------------------------
(define-public (transfer-shares (asset-id uint) (to principal) (amount uint))
  (begin
    (asserts! (is-valid-asset asset-id) ERR-ASSET-NOT-FOUND)
    (asserts! (is-asset-active asset-id) ERR-ASSET-NOT-ACTIVE)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (transfer-shares-internal asset-id tx-sender to amount)))

(define-public (create-buyout-offer (asset-id uint) (offer-price uint) (shares-target uint) (expiry-blocks uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND))
        (offer-expiry (+ block-height expiry-blocks)))
    (asserts! (is-asset-active asset-id) ERR-ASSET-NOT-ACTIVE)
    (asserts! (> offer-price u0) ERR-INVALID-PRICE)
    (asserts! (> shares-target u0) ERR-INVALID-AMOUNT)
    (asserts! (<= shares-target (get total-shares asset-data)) ERR-INVALID-AMOUNT)
    
    (map-set buyout-offers
      { asset-id: asset-id, offeror: tx-sender }
      {
        offer-price: offer-price,
        shares-target: shares-target,
        offer-expiry: offer-expiry,
        status: "active"
      })
    
    (ok true)))

(define-public (accept-buyout-offer (asset-id uint) (offeror principal) (shares-to-sell uint))
  (let ((offer-data (unwrap! (get-buyout-offer asset-id offeror) ERR-ASSET-NOT-FOUND))
        (seller-shares (get-asset-ownership asset-id tx-sender))
        (current-block-height block-height))
    (asserts! (is-eq (get status offer-data) "active") ERR-ASSET-NOT-FOUND)
    (asserts! (<= current-block-height (get offer-expiry offer-data)) ERR-ASSET-NOT-FOUND)
    (asserts! (>= seller-shares shares-to-sell) ERR-INSUFFICIENT-SHARES)
    (asserts! (<= shares-to-sell (get shares-target offer-data)) ERR-INVALID-AMOUNT)
    
    ;; Transfer shares to the buyer
    (try! (transfer-shares-internal asset-id tx-sender offeror shares-to-sell))
    
    ;; Update the offer to reduce target shares
    (let ((remaining-target (- (get shares-target offer-data) shares-to-sell)))
      (if (is-eq remaining-target u0)
        ;; Complete the offer if target reached
        (map-set buyout-offers
          { asset-id: asset-id, offeror: offeror }
          (merge offer-data { status: "completed" }))
        ;; Update remaining target
        (map-set buyout-offers
          { asset-id: asset-id, offeror: offeror }
          (merge offer-data { shares-target: remaining-target }))))
    
    (ok shares-to-sell)))

;; -----------------------------
;; Valuation functions
;; -----------------------------
(define-public (submit-asset-valuation (asset-id uint) (valuation-amount uint) (confidence-score uint) (methodology (string-ascii 100)))
  (let ((valuation-id (generate-valuation-id))
        (current-block-height block-height))
    (asserts! (is-valid-asset asset-id) ERR-ASSET-NOT-FOUND)
    (asserts! (> valuation-amount u0) ERR-INVALID-PRICE)
    (asserts! (<= confidence-score u100) ERR-INVALID-AMOUNT)
    
    (map-set asset-valuations
      { valuation-id: valuation-id }
      {
        asset-id: asset-id,
        valuation-amount: valuation-amount,
        valuator: tx-sender,
        valuation-date: current-block-height,
        confidence-score: confidence-score,
        methodology: methodology,
        is-active: true
      })
    
    (ok valuation-id)))

(define-public (update-asset-price (asset-id uint) (new-price uint) (valuation-id uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND))
        (valuation-data (unwrap! (get-asset-valuation valuation-id) ERR-VALUATION-NOT-FOUND)))
    (try! (only-asset-owner-or-admin asset-id))
    (asserts! (is-eq (get asset-id valuation-data) asset-id) ERR-INVALID-ASSET)
    (asserts! (get is-active valuation-data) ERR-VALUATION-NOT-FOUND)
    (asserts! (> new-price u0) ERR-INVALID-PRICE)
    
    ;; Update the asset's share price
    (map-set digital-assets
      { asset-id: asset-id }
      (merge asset-data {
        share-price: new-price,
        last-valuation: block-height
      }))
    
    (ok true)))

;; -----------------------------
;; Redemption functions
;; -----------------------------
(define-public (request-redemption (asset-id uint) (shares-amount uint))
  (let ((redemption-id (generate-redemption-id))
        (user-shares (get-asset-ownership asset-id tx-sender))
        (asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND))
        (redemption-price (* shares-amount (get share-price asset-data))))
    (asserts! (is-asset-active asset-id) ERR-ASSET-NOT-ACTIVE)
    (asserts! (>= user-shares shares-amount) ERR-INSUFFICIENT-SHARES)
    (asserts! (> shares-amount u0) ERR-INVALID-AMOUNT)
    
    (map-set redemption-requests
      { redemption-id: redemption-id }
      {
        asset-id: asset-id,
        requester: tx-sender,
        shares-amount: shares-amount,
        requested-at: block-height,
        status: "pending",
        redemption-price: redemption-price
      })
    
    (ok redemption-id)))

(define-public (approve-redemption (redemption-id uint))
  (let ((redemption-data (unwrap! (get-redemption-request redemption-id) ERR-ASSET-NOT-FOUND))
        (asset-id (get asset-id redemption-data))
        (requester (get requester redemption-data))
        (shares-amount (get shares-amount redemption-data)))
    (try! (only-asset-owner-or-admin asset-id))
    (asserts! (is-eq (get status redemption-data) "pending") ERR-REDEMPTION-NOT-ALLOWED)
    
    ;; Remove shares from the requester (burn them)
    (let ((current-shares (get-asset-ownership asset-id requester)))
      (asserts! (>= current-shares shares-amount) ERR-INSUFFICIENT-SHARES)
      (update-share-ownership asset-id requester (- current-shares shares-amount)))
    
    ;; Update total shares in the asset
    (let ((asset-data (unwrap-panic (get-digital-asset asset-id))))
      (map-set digital-assets
        { asset-id: asset-id }
        (merge asset-data { total-shares: (- (get total-shares asset-data) shares-amount) })))
    
    ;; Mark redemption as approved
    (map-set redemption-requests
      { redemption-id: redemption-id }
      (merge redemption-data { status: "approved" }))
    
    (ok true)))

;; -----------------------------
;; Dividend distribution functions
;; -----------------------------
(define-public (distribute-dividends (asset-id uint) (distribution-id uint) (total-amount uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND))
        (per-share-amount (/ total-amount (get total-shares asset-data))))
    (try! (only-asset-owner-or-admin asset-id))
    (asserts! (> total-amount u0) ERR-INVALID-AMOUNT)
    
    (map-set asset-dividends
      { asset-id: asset-id, distribution-id: distribution-id }
      {
        total-amount: total-amount,
        per-share-amount: per-share-amount,
        distribution-date: block-height,
        distributor: tx-sender
      })
    
    (ok per-share-amount)))

;; -----------------------------
;; Admin functions
;; -----------------------------
(define-public (set-platform-fee-rate (new-rate uint))
  (begin
    (try! (only-owner))
    (asserts! (<= new-rate u500) ERR-INVALID-AMOUNT) ;; Max 5%
    (var-set platform-fee-rate new-rate)
    (ok true)))

(define-public (deactivate-asset (asset-id uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND)))
    (try! (only-asset-owner-or-admin asset-id))
    (map-set digital-assets
      { asset-id: asset-id }
      (merge asset-data { status: "inactive" }))
    (ok true)))

(define-public (emergency-pause-asset (asset-id uint))
  (let ((asset-data (unwrap! (get-digital-asset asset-id) ERR-ASSET-NOT-FOUND)))
    (try! (only-owner))
    (map-set digital-assets
      { asset-id: asset-id }
      (merge asset-data { status: "paused" }))
    (ok true)))

(define-public (transfer-contract-ownership (new-owner principal))
  (begin
    (try! (only-owner))
    (var-set contract-owner new-owner)
    (ok true)))
