;; colony-loss-processor
;; Automated claims processing for bee colony collapse and hive mortality
;; Handles policy enrollment, premium collection, and automated payouts

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED u200)
(define-constant ERR_POLICY_NOT_FOUND u201)
(define-constant ERR_INSUFFICIENT_FUNDS u202)
(define-constant ERR_INVALID_CLAIM u203)
(define-constant ERR_CLAIM_ALREADY_PROCESSED u204)
(define-constant ERR_POLICY_EXPIRED u205)
(define-constant ERR_WAITING_PERIOD u206)
(define-constant ERR_INVALID_COVERAGE u207)
(define-constant ERR_HIVE_NOT_ELIGIBLE u208)
(define-constant ERR_PREMIUM_OVERDUE u209)

;; Premium and coverage constants (in microSTX)
(define-constant BASE_PREMIUM_PER_HIVE u100000000) ;; 100 STX base premium
(define-constant MAX_COVERAGE_AMOUNT u10000000000) ;; 10,000 STX max coverage
(define-constant MIN_COVERAGE_AMOUNT u500000000) ;; 500 STX min coverage
(define-constant WAITING_PERIOD_BLOCKS u4320) ;; ~30 days (assuming 10 min blocks)
(define-constant POLICY_DURATION_BLOCKS u52560) ;; ~1 year
(define-constant GRACE_PERIOD_BLOCKS u1440) ;; ~10 days for premium payment

;; Risk factors and multipliers
(define-constant HIGH_RISK_MULTIPLIER u150) ;; 1.5x premium
(define-constant MEDIUM_RISK_MULTIPLIER u120) ;; 1.2x premium
(define-constant LOW_RISK_MULTIPLIER u100) ;; 1.0x premium

;; Claim thresholds
(define-constant TOTAL_LOSS_THRESHOLD u10) ;; Health score below 10 = total loss
(define-constant PARTIAL_LOSS_THRESHOLD u30) ;; Health score 10-30 = partial loss
(define-constant MINIMUM_CLAIM_AMOUNT u50000000) ;; 50 STX minimum claim

;; Policy types
(define-constant BASIC_COVERAGE u1)
(define-constant PREMIUM_COVERAGE u2)
(define-constant COMPREHENSIVE_COVERAGE u3)

;; Data maps and variables
(define-map insurance-policies
  { policy-id: uint }
  {
    policyholder: principal,
    hive-id: uint,
    coverage-type: uint,
    coverage-amount: uint,
    premium-amount: uint,
    start-block: uint,
    expiry-block: uint,
    last-premium-payment: uint,
    active: bool,
    claims-count: uint,
    total-payouts: uint,
    risk-level: uint  ;; 1=low, 2=medium, 3=high
  }
)

(define-map insurance-claims
  { claim-id: uint }
  {
    policy-id: uint,
    hive-id: uint,
    claim-type: (string-ascii 30), ;; "total-loss", "partial-loss", "equipment"
    claim-amount: uint,
    filed-block: uint,
    processed-block: (optional uint),
    status: (string-ascii 20), ;; "pending", "approved", "rejected", "paid"
    health-score-at-claim: uint,
    evidence-data: (string-ascii 200),
    payout-amount: uint
  }
)

(define-map premium-pool
  { pool-id: uint }
  {
    total-collected: uint,
    total-paid: uint,
    active-policies: uint,
    reserve-ratio: uint  ;; Percentage of pool to keep as reserve
  }
)

(define-map risk-assessments
  { hive-id: uint }
  {
    location-risk: uint,     ;; Based on geographical factors
    historical-risk: uint,   ;; Based on past performance
    equipment-risk: uint,    ;; Based on sensor quality/age
    environmental-risk: uint, ;; Based on local conditions
    overall-risk: uint,      ;; Combined risk score 1-100
    last-assessed: uint
  }
)

(define-map authorized-adjusters
  { adjuster: principal }
  {
    name: (string-ascii 50),
    license-number: (string-ascii 30),
    authorized-limit: uint,
    active: bool,
    claims-processed: uint
  }
)

(define-data-var next-policy-id uint u1)
(define-data-var next-claim-id uint u1)
(define-data-var contract-reserves uint u0)
(define-data-var total-active-policies uint u0)
(define-data-var claims-processing-paused bool false)

;; Private functions

;; Calculate premium based on coverage and risk factors
(define-private (calculate-premium (coverage-amount uint) (risk-level uint) (coverage-type uint))
  (let (
    (base-premium (/ (* coverage-amount BASE_PREMIUM_PER_HIVE) MAX_COVERAGE_AMOUNT))
    (risk-multiplier (if (is-eq risk-level u1)
                      LOW_RISK_MULTIPLIER
                      (if (is-eq risk-level u2)
                        MEDIUM_RISK_MULTIPLIER
                        HIGH_RISK_MULTIPLIER)))
    (coverage-multiplier (if (is-eq coverage-type BASIC_COVERAGE)
                          u80  ;; 0.8x for basic
                          (if (is-eq coverage-type PREMIUM_COVERAGE)
                            u120  ;; 1.2x for premium
                            u150))) ;; 1.5x for comprehensive
  )
    (/ (* (* base-premium risk-multiplier) coverage-multiplier) u10000)
  )
)

;; Assess risk level for a hive
(define-private (assess-hive-risk (hive-id uint) (location-risk uint) (equipment-age uint))
  (let (
    ;; Simplified risk calculation - in practice would be more complex
    (location-score (if (< location-risk u40) location-risk u40))
    (equipment-score (if (> equipment-age u365) u30 u10))  ;; Higher score for older equipment
    (historical-score u20)  ;; Would calculate from historical data
    (total-risk (+ location-score equipment-score historical-score))
  )
    (if (<= total-risk u30)
      u1  ;; Low risk
      (if (<= total-risk u60)
        u2  ;; Medium risk
        u3  ;; High risk
      )
    )
  )
)

;; Determine claim payout amount
(define-private (calculate-payout (coverage-amount uint) (health-score uint) (coverage-type uint))
  (let (
    (loss-percentage (if (<= health-score TOTAL_LOSS_THRESHOLD)
                       u100  ;; 100% loss
                       (if (<= health-score PARTIAL_LOSS_THRESHOLD)
                         (- u100 (* health-score u3))  ;; Sliding scale
                         u0)))
  )
    (if (is-eq coverage-type COMPREHENSIVE_COVERAGE)
      ;; Comprehensive covers full calculated amount
      (/ (* coverage-amount loss-percentage) u100)
      ;; Basic and Premium have caps
      (let ((full-payout (/ (* coverage-amount loss-percentage) u100))
            (cap-amount (if (is-eq coverage-type PREMIUM_COVERAGE)
                          (/ coverage-amount u2)  ;; 50% cap for premium
                          (/ coverage-amount u3)  ;; 33% cap for basic
                        )))
        (if (< full-payout cap-amount) full-payout cap-amount)
      )
    )
  )
)

;; Validate policy eligibility
(define-private (validate-policy-active (policy-id uint))
  (match (map-get? insurance-policies { policy-id: policy-id })
    policy-info
    (and
      (get active policy-info)
      (< stacks-block-height (get expiry-block policy-info))
      (< (- stacks-block-height (get last-premium-payment policy-info)) GRACE_PERIOD_BLOCKS)
    )
    false
  )
)

;; Check if sufficient funds available for payout
(define-private (sufficient-reserves (payout-amount uint))
  (>= (var-get contract-reserves) payout-amount)
)

;; Update contract reserves
(define-private (update-reserves (amount uint) (add bool))
  (if add
    (var-set contract-reserves (+ (var-get contract-reserves) amount))
    (var-set contract-reserves (- (var-get contract-reserves) amount))
  )
)

;; Public functions

;; Purchase an insurance policy for a hive
(define-public (purchase-policy 
    (hive-id uint)
    (coverage-type uint)
    (coverage-amount uint)
    (location-risk uint)
    (equipment-age uint)
  )
  (let (
    (policy-id (var-get next-policy-id))
    (risk-level (assess-hive-risk hive-id location-risk equipment-age))
    (premium (calculate-premium coverage-amount risk-level coverage-type))
  )
    (begin
      (asserts! (not (var-get claims-processing-paused)) (err ERR_UNAUTHORIZED))
      (asserts! (and (>= coverage-amount MIN_COVERAGE_AMOUNT) (<= coverage-amount MAX_COVERAGE_AMOUNT)) (err ERR_INVALID_COVERAGE))
      (asserts! (and (>= coverage-type u1) (<= coverage-type u3)) (err ERR_INVALID_COVERAGE))
      
      ;; Transfer premium from policyholder
      (try! (stx-transfer? premium tx-sender (as-contract tx-sender)))
      
      ;; Create policy record
      (map-set insurance-policies
        { policy-id: policy-id }
        {
          policyholder: tx-sender,
          hive-id: hive-id,
          coverage-type: coverage-type,
          coverage-amount: coverage-amount,
          premium-amount: premium,
          start-block: stacks-block-height,
          expiry-block: (+ stacks-block-height POLICY_DURATION_BLOCKS),
          last-premium-payment: stacks-block-height,
          active: true,
          claims-count: u0,
          total-payouts: u0,
          risk-level: risk-level
        }
      )
      
      ;; Store risk assessment
      (map-set risk-assessments
        { hive-id: hive-id }
        {
          location-risk: location-risk,
          historical-risk: u20,  ;; Default for new policies
          equipment-risk: (if (< equipment-age u40) equipment-age u40),
          environmental-risk: u15,  ;; Default environmental risk
          overall-risk: (* risk-level u25),  ;; Scale to 1-75
          last-assessed: stacks-block-height
        }
      )
      
      ;; Update contract state
      (update-reserves premium true)
      (var-set next-policy-id (+ policy-id u1))
      (var-set total-active-policies (+ (var-get total-active-policies) u1))
      
      (ok policy-id)
    )
  )
)

;; File an insurance claim
(define-public (file-claim 
    (policy-id uint)
    (claim-type (string-ascii 30))
    (health-score uint)
    (evidence-data (string-ascii 200))
  )
  (let (
    (claim-id (var-get next-claim-id))
    (policy-info (unwrap! (map-get? insurance-policies { policy-id: policy-id }) (err ERR_POLICY_NOT_FOUND)))
  )
    (begin
      (asserts! (validate-policy-active policy-id) (err ERR_POLICY_EXPIRED))
      (asserts! (is-eq tx-sender (get policyholder policy-info)) (err ERR_UNAUTHORIZED))
      (asserts! (> (- stacks-block-height (get start-block policy-info)) WAITING_PERIOD_BLOCKS) (err ERR_WAITING_PERIOD))
      
      ;; Calculate potential claim amount
      (let ((potential-payout (calculate-payout (get coverage-amount policy-info) health-score (get coverage-type policy-info))))
        (asserts! (>= potential-payout MINIMUM_CLAIM_AMOUNT) (err ERR_INVALID_CLAIM))
        
        ;; Create claim record
        (map-set insurance-claims
          { claim-id: claim-id }
          {
            policy-id: policy-id,
            hive-id: (get hive-id policy-info),
            claim-type: claim-type,
            claim-amount: potential-payout,
            filed-block: stacks-block-height,
            processed-block: none,
            status: "pending",
            health-score-at-claim: health-score,
            evidence-data: evidence-data,
            payout-amount: u0
          }
        )
        
        (var-set next-claim-id (+ claim-id u1))
        
        (ok claim-id)
      )
    )
  )
)

;; Process and approve a claim (automated based on health score)
(define-public (process-claim (claim-id uint))
  (let (
    (claim-info (unwrap! (map-get? insurance-claims { claim-id: claim-id }) (err ERR_INVALID_CLAIM)))
    (policy-info (unwrap! (map-get? insurance-policies { policy-id: (get policy-id claim-info) }) (err ERR_POLICY_NOT_FOUND)))
  )
    (begin
      (asserts! (is-eq (get status claim-info) "pending") (err ERR_CLAIM_ALREADY_PROCESSED))
      (asserts! (validate-policy-active (get policy-id claim-info)) (err ERR_POLICY_EXPIRED))
      
      ;; Auto-approve if health score indicates clear loss
      (let (
        (approved (or 
                    (<= (get health-score-at-claim claim-info) TOTAL_LOSS_THRESHOLD)
                    (and (<= (get health-score-at-claim claim-info) PARTIAL_LOSS_THRESHOLD)
                         (is-eq (get claim-type claim-info) "partial-loss"))))
        (payout-amount (if approved (get claim-amount claim-info) u0))
      )
        
        (if approved
          (begin
            ;; Check if sufficient reserves available
            (asserts! (sufficient-reserves payout-amount) (err ERR_INSUFFICIENT_FUNDS))
            
            ;; Process payout
            (try! (as-contract (stx-transfer? payout-amount tx-sender (get policyholder policy-info))))
            
            ;; Update claim status
            (map-set insurance-claims
              { claim-id: claim-id }
              (merge claim-info {
                processed-block: (some stacks-block-height),
                status: "paid",
                payout-amount: payout-amount
              })
            )
            
            ;; Update policy statistics
            (map-set insurance-policies
              { policy-id: (get policy-id claim-info) }
              (merge policy-info {
                claims-count: (+ (get claims-count policy-info) u1),
                total-payouts: (+ (get total-payouts policy-info) payout-amount)
              })
            )
            
            ;; Update reserves
            (update-reserves payout-amount false)
            
            (ok payout-amount)
          )
          ;; Claim rejected
          (begin
            (map-set insurance-claims
              { claim-id: claim-id }
              (merge claim-info {
                processed-block: (some stacks-block-height),
                status: "rejected"
              })
            )
            
            (ok u0)
          )
        )
      )
    )
  )
)

;; Renew policy by paying premium
(define-public (renew-policy (policy-id uint))
  (let (
    (policy-info (unwrap! (map-get? insurance-policies { policy-id: policy-id }) (err ERR_POLICY_NOT_FOUND)))
    (premium (get premium-amount policy-info))
  )
    (begin
      (asserts! (is-eq tx-sender (get policyholder policy-info)) (err ERR_UNAUTHORIZED))
      (asserts! (get active policy-info) (err ERR_POLICY_EXPIRED))
      
      ;; Transfer premium
      (try! (stx-transfer? premium tx-sender (as-contract tx-sender)))
      
      ;; Update policy
      (map-set insurance-policies
        { policy-id: policy-id }
        (merge policy-info {
          last-premium-payment: stacks-block-height,
          expiry-block: (+ stacks-block-height POLICY_DURATION_BLOCKS)
        })
      )
      
      ;; Update reserves
      (update-reserves premium true)
      
      (ok true)
    )
  )
)

;; Get policy information
(define-read-only (get-policy-info (policy-id uint))
  (map-get? insurance-policies { policy-id: policy-id })
)

;; Get claim information
(define-read-only (get-claim-info (claim-id uint))
  (map-get? insurance-claims { claim-id: claim-id })
)

;; Get risk assessment for a hive
(define-read-only (get-risk-assessment (hive-id uint))
  (map-get? risk-assessments { hive-id: hive-id })
)

;; Calculate premium quote
(define-read-only (get-premium-quote (coverage-amount uint) (risk-level uint) (coverage-type uint))
  (ok (calculate-premium coverage-amount risk-level coverage-type))
)

;; Check policy status
(define-read-only (get-policy-status (policy-id uint))
  (match (map-get? insurance-policies { policy-id: policy-id })
    policy-info
    (ok {
      active: (validate-policy-active policy-id),
      expires-in: (- (get expiry-block policy-info) stacks-block-height),
      premium-due: (> (- stacks-block-height (get last-premium-payment policy-info)) 
                     (- POLICY_DURATION_BLOCKS GRACE_PERIOD_BLOCKS))
    })
    (err ERR_POLICY_NOT_FOUND)
  )
)

;; Get contract reserves and statistics
(define-read-only (get-contract-stats)
  (ok {
    total-reserves: (var-get contract-reserves),
    active-policies: (var-get total-active-policies),
    next-policy-id: (var-get next-policy-id),
    next-claim-id: (var-get next-claim-id)
  })
)

;; Admin functions

;; Add authorized adjuster
(define-public (add-adjuster (adjuster principal) (name (string-ascii 50)) (license (string-ascii 30)) (limit uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    
    (map-set authorized-adjusters
      { adjuster: adjuster }
      {
        name: name,
        license-number: license,
        authorized-limit: limit,
        active: true,
        claims-processed: u0
      }
    )
    
    (ok true)
  )
)

;; Emergency pause claims processing
(define-public (pause-claims-processing)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    (var-set claims-processing-paused true)
    (ok true)
  )
)

;; Resume claims processing
(define-public (resume-claims-processing)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    (var-set claims-processing-paused false)
    (ok true)
  )
)

;; Withdraw excess reserves (owner only)
(define-public (withdraw-reserves (amount uint) (recipient principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    (asserts! (>= (var-get contract-reserves) amount) (err ERR_INSUFFICIENT_FUNDS))
    ;; Ensure minimum reserves remain (20% of total)
    (asserts! (>= (- (var-get contract-reserves) amount) 
                  (/ (var-get contract-reserves) u5)) (err ERR_INSUFFICIENT_FUNDS))
    
    (try! (as-contract (stx-transfer? amount tx-sender recipient)))
    (update-reserves amount false)
    
    (ok true)
  )
)

