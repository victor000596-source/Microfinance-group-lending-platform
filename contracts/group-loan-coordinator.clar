;; title: group-loan-coordinator
;; version: 1.0.0
;; summary: Manages group lending with peer accountability and automated repayment tracking
;; description: Manages group formation and guarantor relationships, disburses funds upon group approval,
;;              tracks individual repayments affecting group access, and escalates defaults to group resolution

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-group-full (err u104))
(define-constant err-insufficient-approvals (err u105))
(define-constant err-loan-active (err u106))
(define-constant err-payment-too-low (err u107))
(define-constant err-not-member (err u108))
(define-constant err-group-ineligible (err u109))
(define-constant err-loan-not-disbursed (err u110))

(define-constant min-group-size u5)
(define-constant max-group-size u10)
(define-constant repayment-threshold u80) ;; 80% repayment required for good standing

;; data vars
(define-data-var group-id-nonce uint u0)
(define-data-var loan-id-nonce uint u0)
(define-data-var default-interest-rate uint u15) ;; 15% annual interest
(define-data-var grace-period-blocks uint u4320) ;; ~30 days at 10 min blocks

;; data maps
(define-map lending-groups
  { group-id: uint }
  {
    leader: principal,
    name: (string-ascii 50),
    member-count: uint,
    total-borrowed: uint,
    total-repaid: uint,
    compliance-score: uint,
    active-loan-id: (optional uint),
    created-at: uint
  }
)

(define-map group-members
  { group-id: uint, member: principal }
  {
    joined-at: uint,
    guarantor: (optional principal),
    individual-borrowed: uint,
    individual-repaid: uint,
    is-active: bool
  }
)

(define-map group-loans
  { loan-id: uint }
  {
    group-id: uint,
    amount: uint,
    interest-rate: uint,
    term-blocks: uint,
    disbursed: bool,
    approvals: uint,
    required-approvals: uint,
    outstanding-balance: uint,
    disbursed-at: (optional uint),
    due-at: (optional uint),
    status: (string-ascii 20)
  }
)

(define-map loan-approvals
  { loan-id: uint, member: principal }
  { approved: bool }
)

(define-map repayment-records
  { loan-id: uint, member: principal }
  {
    total-paid: uint,
    last-payment-at: uint,
    payments-count: uint
  }
)

(define-map member-defaults
  { loan-id: uint, member: principal }
  {
    defaulted: bool,
    default-amount: uint,
    escalated-to-group: bool,
    resolved: bool
  }
)

;; private functions
(define-private (is-group-leader (group-id uint) (user principal))
  (match (map-get? lending-groups { group-id: group-id })
    group (is-eq (get leader group) user)
    false
  )
)

(define-private (is-group-member (group-id uint) (user principal))
  (match (map-get? group-members { group-id: group-id, member: user })
    member (get is-active member)
    false
  )
)

(define-private (calculate-interest (principal-amount uint) (rate uint) (term-blocks uint))
  (let
    (
      (annual-blocks u52560) ;; approximate blocks per year
      (interest (/ (* (* principal-amount rate) term-blocks) (* u100 annual-blocks)))
    )
    interest
  )
)

(define-private (update-group-compliance (group-id uint))
  (let
    (
      (group (unwrap! (map-get? lending-groups { group-id: group-id }) err-not-found))
      (repayment-ratio (if (> (get total-borrowed group) u0)
        (/ (* (get total-repaid group) u100) (get total-borrowed group))
        u100
      ))
    )
    (map-set lending-groups
      { group-id: group-id }
      (merge group { compliance-score: repayment-ratio })
    )
    (ok repayment-ratio)
  )
)

;; public functions
(define-public (create-lending-group (group-name (string-ascii 50)))
  (let
    (
      (new-group-id (+ (var-get group-id-nonce) u1))
    )
    (map-set lending-groups
      { group-id: new-group-id }
      {
        leader: tx-sender,
        name: group-name,
        member-count: u1,
        total-borrowed: u0,
        total-repaid: u0,
        compliance-score: u100,
        active-loan-id: none,
        created-at: stacks-block-height
      }
    )
    (map-set group-members
      { group-id: new-group-id, member: tx-sender }
      {
        joined-at: stacks-block-height,
        guarantor: none,
        individual-borrowed: u0,
        individual-repaid: u0,
        is-active: true
      }
    )
    (var-set group-id-nonce new-group-id)
    (ok new-group-id)
  )
)

(define-public (join-group (group-id uint) (guarantor-member principal))
  (let
    (
      (group (unwrap! (map-get? lending-groups { group-id: group-id }) err-not-found))
    )
    (asserts! (< (get member-count group) max-group-size) err-group-full)
    (asserts! (is-group-member group-id guarantor-member) err-not-member)
    (asserts! (is-none (map-get? group-members { group-id: group-id, member: tx-sender })) err-already-exists)
    (map-set group-members
      { group-id: group-id, member: tx-sender }
      {
        joined-at: stacks-block-height,
        guarantor: (some guarantor-member),
        individual-borrowed: u0,
        individual-repaid: u0,
        is-active: true
      }
    )
    (map-set lending-groups
      { group-id: group-id }
      (merge group { member-count: (+ (get member-count group) u1) })
    )
    (ok true)
  )
)

(define-public (request-group-loan (group-id uint) (amount uint) (term-blocks uint))
  (let
    (
      (group (unwrap! (map-get? lending-groups { group-id: group-id }) err-not-found))
      (new-loan-id (+ (var-get loan-id-nonce) u1))
      (interest (calculate-interest amount (var-get default-interest-rate) term-blocks))
      (total-due (+ amount interest))
    )
    (asserts! (is-group-leader group-id tx-sender) err-unauthorized)
    (asserts! (is-none (get active-loan-id group)) err-loan-active)
    (asserts! (>= (get compliance-score group) repayment-threshold) err-group-ineligible)
    (map-set group-loans
      { loan-id: new-loan-id }
      {
        group-id: group-id,
        amount: amount,
        interest-rate: (var-get default-interest-rate),
        term-blocks: term-blocks,
        disbursed: false,
        approvals: u0,
        required-approvals: (get member-count group),
        outstanding-balance: total-due,
        disbursed-at: none,
        due-at: none,
        status: "pending"
      }
    )
    (var-set loan-id-nonce new-loan-id)
    (ok new-loan-id)
  )
)

(define-public (approve-loan (loan-id uint))
  (let
    (
      (loan (unwrap! (map-get? group-loans { loan-id: loan-id }) err-not-found))
      (group-id (get group-id loan))
      (existing-approval (default-to { approved: false } 
        (map-get? loan-approvals { loan-id: loan-id, member: tx-sender })))
    )
    (asserts! (is-group-member group-id tx-sender) err-not-member)
    (asserts! (not (get approved existing-approval)) err-already-exists)
    (map-set loan-approvals
      { loan-id: loan-id, member: tx-sender }
      { approved: true }
    )
    (map-set group-loans
      { loan-id: loan-id }
      (merge loan { approvals: (+ (get approvals loan) u1) })
    )
    (ok true)
  )
)

(define-public (disburse-loan (loan-id uint))
  (let
    (
      (loan (unwrap! (map-get? group-loans { loan-id: loan-id }) err-not-found))
      (group (unwrap! (map-get? lending-groups { group-id: (get group-id loan) }) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (>= (get approvals loan) (get required-approvals loan)) err-insufficient-approvals)
    (asserts! (not (get disbursed loan)) err-already-exists)
    (try! (stx-transfer? (get amount loan) tx-sender (get leader group)))
    (map-set group-loans
      { loan-id: loan-id }
      (merge loan { 
        disbursed: true,
        disbursed-at: (some stacks-block-height),
        due-at: (some (+ stacks-block-height (get term-blocks loan))),
        status: "active"
      })
    )
    (map-set lending-groups
      { group-id: (get group-id loan) }
      (merge group { 
        active-loan-id: (some loan-id),
        total-borrowed: (+ (get total-borrowed group) (get amount loan))
      })
    )
    (ok true)
  )
)

(define-public (make-repayment (loan-id uint) (payment-amount uint))
  (let
    (
      (loan (unwrap! (map-get? group-loans { loan-id: loan-id }) err-not-found))
      (group-id (get group-id loan))
      (group (unwrap! (map-get? lending-groups { group-id: group-id }) err-not-found))
      (member-record (unwrap! (map-get? group-members { group-id: group-id, member: tx-sender }) err-not-member))
      (repayment-record (default-to 
        { total-paid: u0, last-payment-at: u0, payments-count: u0 }
        (map-get? repayment-records { loan-id: loan-id, member: tx-sender })))
    )
    (asserts! (get disbursed loan) err-loan-not-disbursed)
    (asserts! (> payment-amount u0) err-payment-too-low)
    (try! (stx-transfer? payment-amount tx-sender contract-owner))
    (map-set repayment-records
      { loan-id: loan-id, member: tx-sender }
      {
        total-paid: (+ (get total-paid repayment-record) payment-amount),
        last-payment-at: stacks-block-height,
        payments-count: (+ (get payments-count repayment-record) u1)
      }
    )
    (map-set group-members
      { group-id: group-id, member: tx-sender }
      (merge member-record { 
        individual-repaid: (+ (get individual-repaid member-record) payment-amount)
      })
    )
    (let
      (
        (new-balance (if (>= payment-amount (get outstanding-balance loan))
          u0
          (- (get outstanding-balance loan) payment-amount)))
        (new-status (if (is-eq new-balance u0) "completed" "active"))
      )
      (map-set group-loans
        { loan-id: loan-id }
        (merge loan { 
          outstanding-balance: new-balance,
          status: new-status
        })
      )
      (map-set lending-groups
        { group-id: group-id }
        (merge group { 
          total-repaid: (+ (get total-repaid group) payment-amount),
          active-loan-id: (if (is-eq new-balance u0) none (get active-loan-id group))
        })
      )
    )
    (unwrap! (update-group-compliance group-id) err-not-found)
    (ok true)
  )
)

(define-public (escalate-default (loan-id uint) (defaulting-member principal))
  (let
    (
      (loan (unwrap! (map-get? group-loans { loan-id: loan-id }) err-not-found))
      (group-id (get group-id loan))
    )
    (asserts! (is-group-leader group-id tx-sender) err-unauthorized)
    (asserts! (is-group-member group-id defaulting-member) err-not-member)
    (map-set member-defaults
      { loan-id: loan-id, member: defaulting-member }
      {
        defaulted: true,
        default-amount: u0,
        escalated-to-group: true,
        resolved: false
      }
    )
    (ok true)
  )
)

(define-public (update-interest-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set default-interest-rate new-rate)
    (ok true)
  )
)

;; read only functions
(define-read-only (get-group-details (group-id uint))
  (ok (map-get? lending-groups { group-id: group-id }))
)

(define-read-only (get-member-info (group-id uint) (member principal))
  (ok (map-get? group-members { group-id: group-id, member: member }))
)

(define-read-only (get-loan-details (loan-id uint))
  (ok (map-get? group-loans { loan-id: loan-id }))
)

(define-read-only (get-repayment-record (loan-id uint) (member principal))
  (ok (map-get? repayment-records { loan-id: loan-id, member: member }))
)

(define-read-only (get-default-status (loan-id uint) (member principal))
  (ok (map-get? member-defaults { loan-id: loan-id, member: member }))
)

(define-read-only (get-loan-approval (loan-id uint) (member principal))
  (ok (map-get? loan-approvals { loan-id: loan-id, member: member }))
)

(define-read-only (get-current-interest-rate)
  (ok (var-get default-interest-rate))
)

(define-read-only (get-total-groups)
  (ok (var-get group-id-nonce))
)

(define-read-only (get-total-loans)
  (ok (var-get loan-id-nonce))
)

