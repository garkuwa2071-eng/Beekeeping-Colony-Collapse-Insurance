;; hive-health-oracle
;; Bee colony population, temperature, and activity monitoring oracle
;; Provides data validation and health scoring for insurance claims

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED u100)
(define-constant ERR_HIVE_NOT_FOUND u101)
(define-constant ERR_INVALID_DATA u102)
(define-constant ERR_INSUFFICIENT_DATA u103)
(define-constant ERR_SENSOR_OFFLINE u104)
(define-constant ERR_CALIBRATION_REQUIRED u105)
(define-constant ERR_DATA_TOO_OLD u106)

;; Temperature thresholds for bee health (in Celsius * 100 for precision)
(define-constant MIN_HEALTHY_TEMP u3200) ;; 32C
(define-constant MAX_HEALTHY_TEMP u3700) ;; 37C
(define-constant CRITICAL_LOW_TEMP u2000) ;; 20C
(define-constant CRITICAL_HIGH_TEMP u4500) ;; 45C

;; Population thresholds
(define-constant MIN_HEALTHY_POPULATION u20000) ;; 20,000 bees
(define-constant CRITICAL_POPULATION_DROP u5000) ;; 5,000 bees (colony collapse)

;; Activity thresholds (entries per hour)
(define-constant MIN_HEALTHY_ACTIVITY u100)
(define-constant CRITICAL_LOW_ACTIVITY u10)

;; Data validation constants
(define-constant MAX_DATA_AGE_HOURS u24) ;; 24 hours
(define-constant MIN_DATA_POINTS u96) ;; 96 readings (4 per hour * 24 hours)
(define-constant CALIBRATION_INTERVAL_DAYS u30) ;; 30 days

;; Data maps and variables
(define-map hive-registry
  { hive-id: uint }
  { 
    owner: principal,
    location: (string-ascii 100),
    installation-date: uint,
    sensor-types: (list 10 (string-ascii 20)),
    active: bool,
    last-calibration: uint
  }
)

(define-map sensor-data
  { hive-id: uint, timestamp: uint }
  {
    temperature: uint,        ;; Temperature in Celsius * 100
    population: uint,         ;; Estimated bee population
    activity-level: uint,     ;; Bee entries/exits per hour
    humidity: uint,           ;; Humidity percentage * 100
    weight: uint,             ;; Hive weight in grams
    sound-frequency: uint,    ;; Average sound frequency in Hz
    data-source: (string-ascii 50),
    validated: bool
  }
)

(define-map hive-health-scores
  { hive-id: uint }
  {
    current-score: uint,      ;; Health score 0-100
    temperature-score: uint,  ;; Individual metric scores
    population-score: uint,
    activity-score: uint,
    trend-score: uint,
    last-updated: uint,
    data-points-count: uint
  }
)

(define-map authorized-sensors
  { sensor-id: (string-ascii 50) }
  { 
    manufacturer: (string-ascii 50),
    model: (string-ascii 50),
    calibration-interval: uint,
    accuracy-rating: uint,    ;; 1-100 scale
    active: bool
  }
)

(define-map colony-alerts
  { hive-id: uint, alert-type: (string-ascii 30) }
  {
    severity: uint,           ;; 1-5 scale
    timestamp: uint,
    description: (string-ascii 200),
    resolved: bool,
    resolution-timestamp: (optional uint)
  }
)

(define-data-var next-hive-id uint u1)
(define-data-var total-registered-hives uint u0)
(define-data-var contract-paused bool false)

;; Private functions

;; Calculate temperature score based on hive temperature
(define-private (calculate-temperature-score (temperature uint))
  (if (and (>= temperature MIN_HEALTHY_TEMP) (<= temperature MAX_HEALTHY_TEMP))
    u100  ;; Perfect score for healthy range
    (if (or (<= temperature CRITICAL_LOW_TEMP) (>= temperature CRITICAL_HIGH_TEMP))
      u0   ;; Critical temperature - zero score
      (if (< temperature MIN_HEALTHY_TEMP)
        (/ (* (- temperature CRITICAL_LOW_TEMP) u100) (- MIN_HEALTHY_TEMP CRITICAL_LOW_TEMP))
        (/ (* (- CRITICAL_HIGH_TEMP temperature) u100) (- CRITICAL_HIGH_TEMP MAX_HEALTHY_TEMP))
      )
    )
  )
)

;; Calculate population score
(define-private (calculate-population-score (population uint))
  (if (>= population MIN_HEALTHY_POPULATION)
    u100
    (if (<= population CRITICAL_POPULATION_DROP)
      u0
      (/ (* population u100) MIN_HEALTHY_POPULATION)
    )
  )
)

;; Calculate activity score
(define-private (calculate-activity-score (activity uint))
  (if (>= activity MIN_HEALTHY_ACTIVITY)
    u100
    (if (<= activity CRITICAL_LOW_ACTIVITY)
      u0
      (/ (* activity u100) MIN_HEALTHY_ACTIVITY)
    )
  )
)

;; Calculate overall health score
(define-private (calculate-overall-health-score (temp-score uint) (pop-score uint) (activity-score uint) (trend-score uint))
  (/ (+ (* temp-score u3) (* pop-score u3) (* activity-score u2) (* trend-score u2)) u10)
)

;; Check if sensor calibration is required
(define-private (calibration-required (hive-id uint))
  (match (map-get? hive-registry { hive-id: hive-id })
    hive-info
    (let ((days-since-calibration (/ (- stacks-block-height (get last-calibration hive-info)) u144)))
      (> days-since-calibration CALIBRATION_INTERVAL_DAYS)
    )
    false
  )
)

;; Validate sensor data integrity
(define-private (validate-sensor-data (hive-id uint) (temperature uint) (population uint) (activity uint))
  (and
    ;; Check reasonable temperature range (0-60C)
    (and (> temperature u0) (< temperature u6000))
    ;; Check reasonable population range (0-100,000)
    (and (>= population u0) (< population u100000))
    ;; Check reasonable activity range (0-1000 per hour)
    (and (>= activity u0) (< activity u1000))
  )
)

;; Generate alert for critical conditions
(define-private (check-and-generate-alerts (hive-id uint) (health-score uint) (temp-score uint) (pop-score uint) (activity-score uint))
  (begin
    ;; Critical overall health alert
    (if (< health-score u20)
      (map-set colony-alerts
        { hive-id: hive-id, alert-type: "critical-health" }
        {
          severity: u5,
          timestamp: stacks-block-height,
          description: "Colony health critically low - immediate attention required",
          resolved: false,
          resolution-timestamp: none
        }
      )
      true
    )
    
    ;; Temperature alerts
    (if (< temp-score u10)
      (map-set colony-alerts
        { hive-id: hive-id, alert-type: "temperature-critical" }
        {
          severity: u4,
          timestamp: stacks-block-height,
          description: "Hive temperature outside safe range",
          resolved: false,
          resolution-timestamp: none
        }
      )
      true
    )
    
    ;; Population collapse alert
    (if (< pop-score u10)
      (map-set colony-alerts
        { hive-id: hive-id, alert-type: "colony-collapse" }
        {
          severity: u5,
          timestamp: stacks-block-height,
          description: "Potential colony collapse detected",
          resolved: false,
          resolution-timestamp: none
        }
      )
      true
    )
    
    true
  )
)

;; Public functions

;; Register a new hive with the oracle system
(define-public (register-hive (owner principal) (location (string-ascii 100)) (sensor-types (list 10 (string-ascii 20))))
  (let ((hive-id (var-get next-hive-id)))
    (begin
      (asserts! (not (var-get contract-paused)) (err ERR_UNAUTHORIZED))
      
      (map-set hive-registry
        { hive-id: hive-id }
        {
          owner: owner,
          location: location,
          installation-date: stacks-block-height,
          sensor-types: sensor-types,
          active: true,
          last-calibration: stacks-block-height
        }
      )
      
      ;; Initialize health scores
      (map-set hive-health-scores
        { hive-id: hive-id }
        {
          current-score: u50,  ;; Default neutral score
          temperature-score: u50,
          population-score: u50,
          activity-score: u50,
          trend-score: u50,
          last-updated: stacks-block-height,
          data-points-count: u0
        }
      )
      
      (var-set next-hive-id (+ hive-id u1))
      (var-set total-registered-hives (+ (var-get total-registered-hives) u1))
      
      (ok hive-id)
    )
  )
)

;; Submit sensor data for a hive
(define-public (submit-sensor-data 
    (hive-id uint)
    (temperature uint)
    (population uint)
    (activity-level uint)
    (humidity uint)
    (weight uint)
    (sound-frequency uint)
    (data-source (string-ascii 50))
  )
  (let (
    (timestamp stacks-block-height)
    (temp-score (calculate-temperature-score temperature))
    (pop-score (calculate-population-score population))
    (activity-score (calculate-activity-score activity-level))
    (trend-score u50) ;; Simplified - would calculate from historical data
  )
    (begin
      (asserts! (not (var-get contract-paused)) (err ERR_UNAUTHORIZED))
      (asserts! (is-some (map-get? hive-registry { hive-id: hive-id })) (err ERR_HIVE_NOT_FOUND))
      (asserts! (validate-sensor-data hive-id temperature population activity-level) (err ERR_INVALID_DATA))
      (asserts! (not (calibration-required hive-id)) (err ERR_CALIBRATION_REQUIRED))
      
      ;; Store sensor data
      (map-set sensor-data
        { hive-id: hive-id, timestamp: timestamp }
        {
          temperature: temperature,
          population: population,
          activity-level: activity-level,
          humidity: humidity,
          weight: weight,
          sound-frequency: sound-frequency,
          data-source: data-source,
          validated: true
        }
      )
      
      ;; Update health scores
      (let ((overall-score (calculate-overall-health-score temp-score pop-score activity-score trend-score)))
        (map-set hive-health-scores
          { hive-id: hive-id }
          {
            current-score: overall-score,
            temperature-score: temp-score,
            population-score: pop-score,
            activity-score: activity-score,
            trend-score: trend-score,
            last-updated: timestamp,
            data-points-count: (+ (default-to u0 (get data-points-count (map-get? hive-health-scores { hive-id: hive-id }))) u1)
          }
        )
        
        ;; Generate alerts if necessary
        (check-and-generate-alerts hive-id overall-score temp-score pop-score activity-score)
        
        (ok overall-score)
      )
    )
  )
)

;; Get current health score for a hive
(define-read-only (get-hive-health-score (hive-id uint))
  (map-get? hive-health-scores { hive-id: hive-id })
)

;; Get hive registration details
(define-read-only (get-hive-info (hive-id uint))
  (map-get? hive-registry { hive-id: hive-id })
)

;; Get latest sensor data for a hive
(define-read-only (get-latest-sensor-data (hive-id uint) (timestamp uint))
  (map-get? sensor-data { hive-id: hive-id, timestamp: timestamp })
)

;; Get active alerts for a hive
(define-read-only (get-hive-alerts (hive-id uint) (alert-type (string-ascii 30)))
  (map-get? colony-alerts { hive-id: hive-id, alert-type: alert-type })
)

;; Check if hive has sufficient data for insurance claims
(define-read-only (has-sufficient-data (hive-id uint))
  (match (map-get? hive-health-scores { hive-id: hive-id })
    health-info
    (and
      (>= (get data-points-count health-info) MIN_DATA_POINTS)
      (<= (- stacks-block-height (get last-updated health-info)) (* MAX_DATA_AGE_HOURS u6)) ;; Assuming ~6 blocks per hour
    )
    false
  )
)

;; Authorize a new sensor type
(define-public (authorize-sensor (sensor-id (string-ascii 50)) (manufacturer (string-ascii 50)) (model (string-ascii 50)) (accuracy uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    
    (map-set authorized-sensors
      { sensor-id: sensor-id }
      {
        manufacturer: manufacturer,
        model: model,
        calibration-interval: CALIBRATION_INTERVAL_DAYS,
        accuracy-rating: accuracy,
        active: true
      }
    )
    
    (ok true)
  )
)

;; Update hive calibration status
(define-public (update-calibration (hive-id uint))
  (let ((hive-info (unwrap! (map-get? hive-registry { hive-id: hive-id }) (err ERR_HIVE_NOT_FOUND))))
    (begin
      (asserts! (or (is-eq tx-sender (get owner hive-info)) (is-eq tx-sender CONTRACT_OWNER)) (err ERR_UNAUTHORIZED))
      
      (map-set hive-registry
        { hive-id: hive-id }
        (merge hive-info { last-calibration: stacks-block-height })
      )
      
      (ok true)
    )
  )
)

;; Resolve an alert
(define-public (resolve-alert (hive-id uint) (alert-type (string-ascii 30)))
  (let ((alert-info (unwrap! (map-get? colony-alerts { hive-id: hive-id, alert-type: alert-type }) (err ERR_HIVE_NOT_FOUND))))
    (begin
      (map-set colony-alerts
        { hive-id: hive-id, alert-type: alert-type }
        (merge alert-info { 
          resolved: true,
          resolution-timestamp: (some stacks-block-height)
        })
      )
      
      (ok true)
    )
  )
)

;; Emergency pause contract (owner only)
(define-public (pause-contract)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    (var-set contract-paused true)
    (ok true)
  )
)

;; Resume contract operations
(define-public (resume-contract)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) (err ERR_UNAUTHORIZED))
    (var-set contract-paused false)
    (ok true)
  )
)

