;; DAO Treasury Payment Automation Contract
;; Uses epoch-based scheduling without block height dependency

;; Contract Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED (err u401))
(define-constant ERR_INSUFFICIENT_FUNDS (err u402))
(define-constant ERR_PAYMENT_NOT_FOUND (err u404))
(define-constant ERR_PAYMENT_ALREADY_EXECUTED (err u405))
(define-constant ERR_PAYMENT_NOT_DUE (err u406))
(define-constant ERR_INVALID_AMOUNT (err u407))
(define-constant ERR_INVALID_RECIPIENT (err u408))
(define-constant ERR_VOTING_IN_PROGRESS (err u409))
(define-constant ERR_INSUFFICIENT_VOTES (err u410))

;; Data Variables
(define-data-var next-payment-id uint u1)
(define-data-var treasury-balance uint u0)
(define-data-var min-voting-threshold uint u3) ;; Minimum votes required
(define-data-var voting-period uint u604800) ;; 7 days in seconds

;; Data Maps
(define-map dao-members principal bool)
(define-map scheduled-payments
  uint
  {
    recipient: principal,
    amount: uint,
    description: (string-ascii 256),
    due-timestamp: uint,
    executed: bool,
    created-by: principal,
    created-at: uint,
    recurring: bool,
    interval: uint ;; seconds between payments for recurring
  }
)

(define-map payment-votes
  {payment-id: uint, voter: principal}
  {approved: bool, voted-at: uint}
)

(define-map payment-vote-counts
  uint
  {approve-count: uint, reject-count: uint, voting-ends: uint}
)

(define-map member-permissions
  principal
  {can-propose: bool, can-vote: bool, can-execute: bool}
)

;; Public Functions

;; Initialize DAO member
(define-public (add-dao-member (member principal) (permissions {can-propose: bool, can-vote: bool, can-execute: bool}))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (map-set dao-members member true)
    (map-set member-permissions member permissions)
    (ok true)
  )
)

;; Deposit funds to treasury
(define-public (deposit-to-treasury (amount uint))
  (begin
    (asserts! (> amount u0) ERR_INVALID_AMOUNT)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set treasury-balance (+ (var-get treasury-balance) amount))
    (ok true)
  )
)

;; Propose a new payment
(define-public (propose-payment 
  (recipient principal) 
  (amount uint) 
  (description (string-ascii 256))
  (due-timestamp uint)
  (recurring bool)
  (interval uint))
  (let
    ((current-payment-id (var-get next-payment-id))
     (current-time (unwrap! (get-stacks-block-info? time u0) (err u500)))
     (permissions (default-to {can-propose: false, can-vote: false, can-execute: false} 
                              (map-get? member-permissions tx-sender))))
    (begin
      (asserts! (get can-propose permissions) ERR_UNAUTHORIZED)
      (asserts! (default-to false (map-get? dao-members tx-sender)) ERR_UNAUTHORIZED)
      (asserts! (> amount u0) ERR_INVALID_AMOUNT)
      (asserts! (> due-timestamp current-time) ERR_PAYMENT_NOT_DUE)
      
      ;; Create payment record
      (map-set scheduled-payments current-payment-id
        {
          recipient: recipient,
          amount: amount,
          description: description,
          due-timestamp: due-timestamp,
          executed: false,
          created-by: tx-sender,
          created-at: current-time,
          recurring: recurring,
          interval: interval
        }
      )
      
      ;; Initialize voting
      (map-set payment-vote-counts current-payment-id
        {
          approve-count: u0,
          reject-count: u0,
          voting-ends: (+ current-time (var-get voting-period))
        }
      )
      
      (var-set next-payment-id (+ current-payment-id u1))
      (ok current-payment-id)
    )
  )
)

;; Vote on a payment proposal
(define-public (vote-on-payment (payment-id uint) (approve bool))
  (let
    ((payment (unwrap! (map-get? scheduled-payments payment-id) ERR_PAYMENT_NOT_FOUND))
     (vote-counts (unwrap! (map-get? payment-vote-counts payment-id) ERR_PAYMENT_NOT_FOUND))
     (current-time (unwrap! (get-stacks-block-info? time u0) (err u500)))
     (permissions (default-to {can-propose: false, can-vote: false, can-execute: false} 
                              (map-get? member-permissions tx-sender))))
    (begin
      (asserts! (get can-vote permissions) ERR_UNAUTHORIZED)
      (asserts! (default-to false (map-get? dao-members tx-sender)) ERR_UNAUTHORIZED)
      (asserts! (< current-time (get voting-ends vote-counts)) ERR_VOTING_IN_PROGRESS)
      (asserts! (not (get executed payment)) ERR_PAYMENT_ALREADY_EXECUTED)
      
      ;; Record vote
      (map-set payment-votes {payment-id: payment-id, voter: tx-sender}
        {approved: approve, voted-at: current-time}
      )
      
      ;; Update vote counts
      (if approve
        (map-set payment-vote-counts payment-id
          (merge vote-counts {approve-count: (+ (get approve-count vote-counts) u1)})
        )
        (map-set payment-vote-counts payment-id
          (merge vote-counts {reject-count: (+ (get reject-count vote-counts) u1)})
        )
      )
      
      (ok true)
    )
  )
)

;; Execute approved payment
(define-public (execute-payment (payment-id uint))
  (let
    ((payment (unwrap! (map-get? scheduled-payments payment-id) ERR_PAYMENT_NOT_FOUND))
     (vote-counts (unwrap! (map-get? payment-vote-counts payment-id) ERR_PAYMENT_NOT_FOUND))
     (current-time (unwrap! (get-stacks-block-info? time u0) (err u500)))
     (permissions (default-to {can-propose: false, can-vote: false, can-execute: false} 
                              (map-get? member-permissions tx-sender))))
    (begin
      (asserts! (get can-execute permissions) ERR_UNAUTHORIZED)
      (asserts! (default-to false (map-get? dao-members tx-sender)) ERR_UNAUTHORIZED)
      (asserts! (not (get executed payment)) ERR_PAYMENT_ALREADY_EXECUTED)
      (asserts! (>= current-time (get due-timestamp payment)) ERR_PAYMENT_NOT_DUE)
      (asserts! (>= current-time (get voting-ends vote-counts)) ERR_VOTING_IN_PROGRESS)
      (asserts! (>= (get approve-count vote-counts) (var-get min-voting-threshold)) ERR_INSUFFICIENT_VOTES)
      (asserts! (> (get approve-count vote-counts) (get reject-count vote-counts)) ERR_INSUFFICIENT_VOTES)
      (asserts! (>= (var-get treasury-balance) (get amount payment)) ERR_INSUFFICIENT_FUNDS)
      
      ;; Execute payment
      (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get recipient payment))))
      (var-set treasury-balance (- (var-get treasury-balance) (get amount payment)))
      
      ;; Mark as executed
      (map-set scheduled-payments payment-id
        (merge payment {executed: true})
      )
      
      ;; Handle recurring payments
      (if (get recurring payment)
        (let ((new-recurring-id (var-get next-payment-id)))
          (map-set scheduled-payments new-recurring-id
            (merge payment 
              {
                due-timestamp: (+ (get due-timestamp payment) (get interval payment)),
                executed: false,
                created-at: current-time
              }
            )
          )
          (map-set payment-vote-counts new-recurring-id
            {
              approve-count: u0,
              reject-count: u0,
              voting-ends: (+ current-time (var-get voting-period))
            }
          )
          (var-set next-payment-id (+ new-recurring-id u1))
          (ok {executed: true, next-recurring-id: (some new-recurring-id)})
        )
        (ok {executed: true, next-recurring-id: none})
      )
    )
  )
)

;; Batch execute multiple payments
(define-public (batch-execute-payments (payment-ids (list 10 uint)))
  (begin
    (asserts! (default-to false (map-get? dao-members tx-sender)) ERR_UNAUTHORIZED)
    (ok (map execute-single-payment payment-ids))
  )
)

;; Emergency withdrawal (only contract owner)
(define-public (emergency-withdraw (amount uint) (recipient principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (asserts! (>= (var-get treasury-balance) amount) ERR_INSUFFICIENT_FUNDS)
    (try! (as-contract (stx-transfer? amount tx-sender recipient)))
    (var-set treasury-balance (- (var-get treasury-balance) amount))
    (ok true)
  )
)

;; Update voting threshold
(define-public (update-voting-threshold (new-threshold uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (var-set min-voting-threshold new-threshold)
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-payment-details (payment-id uint))
  (map-get? scheduled-payments payment-id)
)

(define-read-only (get-vote-counts (payment-id uint))
  (map-get? payment-vote-counts payment-id)
)

(define-read-only (get-treasury-balance)
  (var-get treasury-balance)
)

(define-read-only (get-member-vote (payment-id uint) (member principal))
  (map-get? payment-votes {payment-id: payment-id, voter: member})
)

(define-read-only (is-dao-member (member principal))
  (default-to false (map-get? dao-members member))
)

(define-read-only (get-member-permissions (member principal))
  (map-get? member-permissions member)
)

(define-read-only (get-current-time)
  (get-stacks-block-info? time u0)
)

(define-read-only (get-pending-payments-count)
  (- (var-get next-payment-id) u1)
)

;; Private functions

(define-private (execute-single-payment (payment-id uint))
  (match (execute-payment payment-id)
    success true
    error false
  )
)

;; Get payments due for execution
(define-read-only (get-due-payments (current-timestamp uint))
  ;; This would need to be implemented with a list iteration
  ;; For now, returns the next payment ID to check
  (var-get next-payment-id)
)

;; Contract initialization
(begin
  (map-set dao-members CONTRACT_OWNER true)
  (map-set member-permissions CONTRACT_OWNER 
    {can-propose: true, can-vote: true, can-execute: true}
  )
)