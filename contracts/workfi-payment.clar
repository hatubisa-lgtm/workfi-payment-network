;; WorkFi Payment Network - Global Freelancer Payment System
;; A comprehensive smart contract for managing freelancer payments with escrow protection,
;; milestone-based payments, dispute resolution, and reputation tracking.

;; Constants and Error Codes
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u401))
(define-constant ERR_INVALID_PROJECT (err u404))
(define-constant ERR_INSUFFICIENT_FUNDS (err u402))
(define-constant ERR_PROJECT_ALREADY_EXISTS (err u409))
(define-constant ERR_INVALID_MILESTONE (err u405))
(define-constant ERR_PROJECT_COMPLETED (err u410))
(define-constant ERR_DISPUTE_ACTIVE (err u411))
(define-constant ERR_INVALID_AMOUNT (err u406))
(define-constant ERR_DEADLINE_PASSED (err u407))
(define-constant ERR_UNAUTHORIZED_RELEASE (err u408))
(define-constant ERR_INVALID_REPUTATION (err u412))
(define-constant ERR_EMERGENCY_ACTIVE (err u413))

;; Platform Configuration
(define-constant PLATFORM_FEE_RATE u250) ;; 2.5% (250 basis points)
(define-constant DISPUTE_TIMEOUT_BLOCKS u1008) ;; ~7 days worth of blocks
(define-constant MIN_PROJECT_AMOUNT u100000) ;; 0.1 STX minimum
(define-constant MAX_MILESTONES u10)
(define-constant REPUTATION_SCALE u100)

;; Data Variables
(define-data-var next-project-id uint u1)
(define-data-var total-platform-fees uint u0)
(define-data-var emergency-mode bool false)
(define-data-var arbitrator principal CONTRACT_OWNER)

;; Project Status Enumeration
(define-constant PROJECT_CREATED u1)
(define-constant PROJECT_FUNDED u2)
(define-constant PROJECT_IN_PROGRESS u3)
(define-constant PROJECT_COMPLETED u4)
(define-constant PROJECT_DISPUTED u5)
(define-constant PROJECT_CANCELLED u6)

;; Data Structures
(define-map Projects
  uint
  {
    client: principal,
    freelancer: principal,
    amount: uint,
    description: (string-ascii 500),
    deadline: uint,
    status: uint,
    milestones-total: uint,
    milestones-completed: uint,
    created-block: uint,
    funded-block: (optional uint),
    dispute-block: (optional uint)
  }
)

(define-map ProjectEscrow
  uint
  {
    total-amount: uint,
    released-amount: uint,
    available-balance: uint,
    platform-fee: uint
  }
)

(define-map ProjectMilestones
  { project-id: uint, milestone-id: uint }
  {
    description: (string-ascii 200),
    amount: uint,
    completed: bool,
    released: bool,
    completion-block: (optional uint)
  }
)

(define-map UserReputation
  principal
  {
    total-projects: uint,
    successful-projects: uint,
    reputation-score: uint,
    last-updated: uint
  }
)

(define-map Disputes
  uint
  {
    raised-by: principal,
    reason: (string-ascii 300),
    status: uint, ;; 1=open, 2=resolved-client, 3=resolved-freelancer
    raised-block: uint,
    resolved-block: (optional uint)
  }
)

;; Platform Statistics
(define-map PlatformStats
  uint ;; Always u0 as key
  {
    total-projects: uint,
    total-volume: uint,
    active-projects: uint,
    completed-projects: uint
  }
)

;; Initialize platform stats
(map-set PlatformStats u0 {
  total-projects: u0,
  total-volume: u0,
  active-projects: u0,
  completed-projects: u0
})

;; Public Functions

;; Create a new freelance project
(define-public (create-project 
  (freelancer principal) 
  (amount uint) 
  (description (string-ascii 500))
  (deadline uint)
  (milestones-count uint))
  (let 
    (
      (project-id (var-get next-project-id))
      (current-block stacks-block-height)
    )
    (asserts! (not (var-get emergency-mode)) ERR_EMERGENCY_ACTIVE)
    (asserts! (>= amount MIN_PROJECT_AMOUNT) ERR_INVALID_AMOUNT)
    (asserts! (> deadline current-block) ERR_DEADLINE_PASSED)
    (asserts! (<= milestones-count MAX_MILESTONES) ERR_INVALID_MILESTONE)
    (asserts! (> milestones-count u0) ERR_INVALID_MILESTONE)
    
    ;; Create project record
    (map-set Projects project-id {
      client: tx-sender,
      freelancer: freelancer,
      amount: amount,
      description: description,
      deadline: deadline,
      status: PROJECT_CREATED,
      milestones-total: milestones-count,
      milestones-completed: u0,
      created-block: current-block,
      funded-block: none,
      dispute-block: none
    })
    
    ;; Initialize escrow
    (map-set ProjectEscrow project-id {
      total-amount: u0,
      released-amount: u0,
      available-balance: u0,
      platform-fee: (/ (* amount PLATFORM_FEE_RATE) u10000)
    })
    
    ;; Update platform stats
    (update-platform-stats-project-created)
    
    ;; Increment project counter
    (var-set next-project-id (+ project-id u1))
    
    (print {
      event: "project-created",
      project-id: project-id,
      client: tx-sender,
      freelancer: freelancer,
      amount: amount
    })
    
    (ok project-id)
  )
)

;; Set milestones for a project
(define-public (set-project-milestone
  (project-id uint)
  (milestone-id uint)
  (description (string-ascii 200))
  (amount uint))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
    )
    (asserts! (is-eq (get client project) tx-sender) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq (get status project) PROJECT_CREATED) ERR_INVALID_PROJECT)
    (asserts! (<= milestone-id (get milestones-total project)) ERR_INVALID_MILESTONE)
    (asserts! (> amount u0) ERR_INVALID_AMOUNT)
    
    (map-set ProjectMilestones 
      { project-id: project-id, milestone-id: milestone-id }
      {
        description: description,
        amount: amount,
        completed: false,
        released: false,
        completion-block: none
      }
    )
    
    (print {
      event: "milestone-set",
      project-id: project-id,
      milestone-id: milestone-id,
      amount: amount
    })
    
    (ok true)
  )
)

;; Fund project escrow
(define-public (fund-escrow (project-id uint))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
      (escrow (unwrap! (map-get? ProjectEscrow project-id) ERR_INVALID_PROJECT))
      (amount (get amount project))
      (platform-fee (get platform-fee escrow))
      (total-required (+ amount platform-fee))
    )
    (asserts! (is-eq (get client project) tx-sender) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq (get status project) PROJECT_CREATED) ERR_INVALID_PROJECT)
    (asserts! (not (var-get emergency-mode)) ERR_EMERGENCY_ACTIVE)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? total-required tx-sender (as-contract tx-sender)))
    
    ;; Update escrow balance
    (map-set ProjectEscrow project-id {
      total-amount: amount,
      released-amount: u0,
      available-balance: amount,
      platform-fee: platform-fee
    })
    
    ;; Update project status
    (map-set Projects project-id 
      (merge project {
        status: PROJECT_FUNDED,
        funded-block: (some stacks-block-height)
      })
    )
    
    ;; Update platform fee accumulator
    (var-set total-platform-fees (+ (var-get total-platform-fees) platform-fee))
    
    ;; Update platform stats
    (update-platform-stats-project-funded amount)
    
    (print {
      event: "escrow-funded",
      project-id: project-id,
      amount: amount,
      platform-fee: platform-fee
    })
    
    (ok true)
  )
)

;; Mark milestone as completed (by freelancer)
(define-public (complete-milestone (project-id uint) (milestone-id uint))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
      (milestone (unwrap! (map-get? ProjectMilestones 
        { project-id: project-id, milestone-id: milestone-id }) ERR_INVALID_MILESTONE))
    )
    (asserts! (is-eq (get freelancer project) tx-sender) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq (get status project) PROJECT_FUNDED) ERR_INVALID_PROJECT)
    (asserts! (not (get completed milestone)) ERR_INVALID_MILESTONE)
    (asserts! (< stacks-block-height (get deadline project)) ERR_DEADLINE_PASSED)
    
    ;; Update milestone
    (map-set ProjectMilestones
      { project-id: project-id, milestone-id: milestone-id }
      (merge milestone {
        completed: true,
        completion-block: (some stacks-block-height)
      })
    )
    
    ;; Update project milestones completed count
    (let ((current-completed (get milestones-completed project)))
      (map-set Projects project-id
        (merge project {
          milestones-completed: (+ current-completed u1),
          status: (if (is-eq (+ current-completed u1) (get milestones-total project))
                    PROJECT_COMPLETED
                    PROJECT_IN_PROGRESS)
        })
      )
    )
    
    (print {
      event: "milestone-completed",
      project-id: project-id,
      milestone-id: milestone-id,
      freelancer: tx-sender
    })
    
    (ok true)
  )
)

;; Release milestone payment (by client or auto-release after completion)
(define-public (release-milestone-payment (project-id uint) (milestone-id uint))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
      (milestone (unwrap! (map-get? ProjectMilestones 
        { project-id: project-id, milestone-id: milestone-id }) ERR_INVALID_MILESTONE))
      (escrow (unwrap! (map-get? ProjectEscrow project-id) ERR_INVALID_PROJECT))
      (milestone-amount (get amount milestone))
    )
    (asserts! (or 
      (is-eq (get client project) tx-sender)
      (is-eq (var-get arbitrator) tx-sender)) ERR_NOT_AUTHORIZED)
    (asserts! (get completed milestone) ERR_INVALID_MILESTONE)
    (asserts! (not (get released milestone)) ERR_INVALID_MILESTONE)
    (asserts! (<= milestone-amount (get available-balance escrow)) ERR_INSUFFICIENT_FUNDS)
    (asserts! (not (is-eq (get status project) PROJECT_DISPUTED)) ERR_DISPUTE_ACTIVE)
    
    ;; Transfer payment to freelancer
    (try! (as-contract (stx-transfer? milestone-amount tx-sender (get freelancer project))))
    
    ;; Update milestone as released
    (map-set ProjectMilestones
      { project-id: project-id, milestone-id: milestone-id }
      (merge milestone { released: true })
    )
    
    ;; Update escrow balance
    (map-set ProjectEscrow project-id
      (merge escrow {
        released-amount: (+ (get released-amount escrow) milestone-amount),
        available-balance: (- (get available-balance escrow) milestone-amount)
      })
    )
    
    ;; Update reputation on project completion
    (if (is-eq (get status project) PROJECT_COMPLETED)
      (begin
        (unwrap-panic (update-user-reputation (get client project) true))
        (unwrap-panic (update-user-reputation (get freelancer project) true))
        (update-platform-stats-project-completed)
        true
      )
      false
    )
    
    (print {
      event: "milestone-payment-released",
      project-id: project-id,
      milestone-id: milestone-id,
      amount: milestone-amount,
      freelancer: (get freelancer project)
    })
    
    (ok true)
  )
)

;; Raise a dispute
(define-public (raise-dispute (project-id uint) (reason (string-ascii 300)))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
    )
    (asserts! (or 
      (is-eq (get client project) tx-sender)
      (is-eq (get freelancer project) tx-sender)) ERR_NOT_AUTHORIZED)
    (asserts! (not (is-eq (get status project) PROJECT_COMPLETED)) ERR_PROJECT_COMPLETED)
    (asserts! (not (is-eq (get status project) PROJECT_DISPUTED)) ERR_DISPUTE_ACTIVE)
    
    ;; Create dispute record
    (map-set Disputes project-id {
      raised-by: tx-sender,
      reason: reason,
      status: u1, ;; Open
      raised-block: stacks-block-height,
      resolved-block: none
    })
    
    ;; Update project status
    (map-set Projects project-id
      (merge project {
        status: PROJECT_DISPUTED,
        dispute-block: (some stacks-block-height)
      })
    )
    
    (print {
      event: "dispute-raised",
      project-id: project-id,
      raised-by: tx-sender,
      reason: reason
    })
    
    (ok true)
  )
)

;; Resolve dispute (arbitrator only)
(define-public (resolve-dispute (project-id uint) (decision uint))
  (let
    (
      (project (unwrap! (map-get? Projects project-id) ERR_INVALID_PROJECT))
      (dispute (unwrap! (map-get? Disputes project-id) ERR_INVALID_PROJECT))
      (escrow (unwrap! (map-get? ProjectEscrow project-id) ERR_INVALID_PROJECT))
    )
    (asserts! (is-eq tx-sender (var-get arbitrator)) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq (get status project) PROJECT_DISPUTED) ERR_INVALID_PROJECT)
    (asserts! (is-eq (get status dispute) u1) ERR_INVALID_PROJECT) ;; Must be open
    (asserts! (or (is-eq decision u2) (is-eq decision u3)) ERR_INVALID_PROJECT) ;; Valid decision
    
    ;; Execute decision
    (if (is-eq decision u2) ;; Favor client
      ;; Refund remaining balance to client
      (try! (as-contract (stx-transfer? (get available-balance escrow) tx-sender (get client project))))
      ;; Favor freelancer - release remaining balance
      (try! (as-contract (stx-transfer? (get available-balance escrow) tx-sender (get freelancer project))))
    )
    
    ;; Update dispute
    (map-set Disputes project-id
      (merge dispute {
        status: decision,
        resolved-block: (some stacks-block-height)
      })
    )
    
    ;; Update project
    (map-set Projects project-id
      (merge project { status: PROJECT_CANCELLED })
    )
    
    ;; Clear escrow
    (map-set ProjectEscrow project-id
      (merge escrow {
        released-amount: (get total-amount escrow),
        available-balance: u0
      })
    )
    
    (print {
      event: "dispute-resolved",
      project-id: project-id,
      decision: decision,
      arbitrator: tx-sender
    })
    
    (ok true)
  )
)

;; Emergency functions (admin only)

;; Set emergency mode
(define-public (set-emergency-mode (enabled bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set emergency-mode enabled)
    (print { event: "emergency-mode-set", enabled: enabled })
    (ok true)
  )
)

;; Emergency release funds
(define-public (emergency-release-funds (project-id uint) (recipient principal))
  (let
    (
      (escrow (unwrap! (map-get? ProjectEscrow project-id) ERR_INVALID_PROJECT))
      (balance (get available-balance escrow))
    )
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (asserts! (var-get emergency-mode) ERR_EMERGENCY_ACTIVE)
    (asserts! (> balance u0) ERR_INSUFFICIENT_FUNDS)
    
    ;; Transfer funds
    (try! (as-contract (stx-transfer? balance tx-sender recipient)))
    
    ;; Update escrow
    (map-set ProjectEscrow project-id
      (merge escrow {
        released-amount: (+ (get released-amount escrow) balance),
        available-balance: u0
      })
    )
    
    (print {
      event: "emergency-release",
      project-id: project-id,
      amount: balance,
      recipient: recipient
    })
    
    (ok true)
  )
)

;; Set arbitrator
(define-public (set-arbitrator (new-arbitrator principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set arbitrator new-arbitrator)
    (print { event: "arbitrator-updated", new-arbitrator: new-arbitrator })
    (ok true)
  )
)

;; Withdraw platform fees
(define-public (withdraw-platform-fees (recipient principal))
  (let
    (
      (fees (var-get total-platform-fees))
    )
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (asserts! (> fees u0) ERR_INSUFFICIENT_FUNDS)
    
    ;; Transfer fees
    (try! (as-contract (stx-transfer? fees tx-sender recipient)))
    
    ;; Reset fee counter
    (var-set total-platform-fees u0)
    
    (print {
      event: "platform-fees-withdrawn",
      amount: fees,
      recipient: recipient
    })
    
    (ok fees)
  )
)

;; Private Functions

;; Update user reputation
(define-private (update-user-reputation (user principal) (successful bool))
  (let
    (
      (current-rep (default-to 
        { total-projects: u0, successful-projects: u0, reputation-score: u50, last-updated: u0 }
        (map-get? UserReputation user)
      ))
    )
    (map-set UserReputation user {
      total-projects: (+ (get total-projects current-rep) u1),
      successful-projects: (+ (get successful-projects current-rep) (if successful u1 u0)),
      reputation-score: (calculate-reputation-score 
        (+ (get total-projects current-rep) u1)
        (+ (get successful-projects current-rep) (if successful u1 u0))
      ),
      last-updated: stacks-block-height
    })
    (ok true)
  )
)

;; Calculate reputation score
(define-private (calculate-reputation-score (total uint) (successful uint))
  (if (is-eq total u0)
    u50 ;; Default score
    (/ (* successful REPUTATION_SCALE) total)
  )
)

;; Update platform statistics
(define-private (update-platform-stats-project-created)
  (let
    (
      (current-stats (unwrap-panic (map-get? PlatformStats u0)))
    )
    (map-set PlatformStats u0
      (merge current-stats {
        total-projects: (+ (get total-projects current-stats) u1)
      })
    )
  )
)

(define-private (update-platform-stats-project-funded (amount uint))
  (let
    (
      (current-stats (unwrap-panic (map-get? PlatformStats u0)))
    )
    (map-set PlatformStats u0
      (merge current-stats {
        total-volume: (+ (get total-volume current-stats) amount),
        active-projects: (+ (get active-projects current-stats) u1)
      })
    )
  )
)

(define-private (update-platform-stats-project-completed)
  (let
    (
      (current-stats (unwrap-panic (map-get? PlatformStats u0)))
    )
    (map-set PlatformStats u0
      (merge current-stats {
        active-projects: (- (get active-projects current-stats) u1),
        completed-projects: (+ (get completed-projects current-stats) u1)
      })
    )
  )
)

;; Read-only Functions

;; Get project details
(define-read-only (get-project-details (project-id uint))
  (map-get? Projects project-id)
)

;; Get escrow balance
(define-read-only (get-escrow-balance (project-id uint))
  (map-get? ProjectEscrow project-id)
)

;; Get milestone details
(define-read-only (get-milestone-details (project-id uint) (milestone-id uint))
  (map-get? ProjectMilestones { project-id: project-id, milestone-id: milestone-id })
)

;; Get user reputation
(define-read-only (get-user-reputation (user principal))
  (map-get? UserReputation user)
)

;; Get dispute details
(define-read-only (get-dispute-details (project-id uint))
  (map-get? Disputes project-id)
)

;; Get platform statistics
(define-read-only (get-platform-stats)
  (map-get? PlatformStats u0)
)

;; Get platform configuration
(define-read-only (get-platform-config)
  {
    platform-fee-rate: PLATFORM_FEE_RATE,
    dispute-timeout: DISPUTE_TIMEOUT_BLOCKS,
    min-project-amount: MIN_PROJECT_AMOUNT,
    max-milestones: MAX_MILESTONES,
    emergency-mode: (var-get emergency-mode),
    arbitrator: (var-get arbitrator),
    total-platform-fees: (var-get total-platform-fees)
  }
)

;; title: workfi-payment
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

