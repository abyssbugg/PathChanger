//
//  RateLimiter.swift
//  PathChanger
//
//  Token bucket rate limiter for location injection requests
//  Prevents overwhelming the device with too many location updates
//

import Foundation

// MARK: - Rate Limiter

/// A token bucket rate limiter for controlling location update frequency.
///
/// `RateLimiter` prevents overwhelming iOS devices with excessive location updates
/// by implementing the token bucket algorithm with configurable burst capacity
/// and refill rate.
///
/// ## Overview
///
/// The rate limiter provides:
/// - **Burst handling**: Allow short bursts up to capacity
/// - **Smooth throttling**: Refill tokens at a steady rate
/// - **Minimum interval**: Enforce minimum time between updates
/// - **Statistics tracking**: Monitor allowed and throttled requests
///
/// ## Token Bucket Algorithm
///
/// The algorithm works as follows:
/// 1. Bucket starts with `capacity` tokens
/// 2. Each request consumes 1 token
/// 3. Tokens refill at `refillRate` per second
/// 4. Requests are denied when bucket is empty
///
/// ```
/// ┌─────────────────────┐
/// │ Tokens: 10/10       │ ← Full bucket
/// │ █████████████████   │
/// └─────────────────────┘
///         │
///         ▼ (3 requests)
/// ┌─────────────────────┐
/// │ Tokens: 7/10        │
/// │ ███████████         │
/// └─────────────────────┘
///         │
///         ▼ (time passes, refill)
/// ┌─────────────────────┐
/// │ Tokens: 9/10        │
/// │ ███████████████     │
/// └─────────────────────┘
/// ```
///
/// ## Getting Started
///
/// ```swift
/// let limiter = RateLimiter(
///     capacity: 10,      // Allow burst of 10 requests
///     refillRate: 2.0,   // Refill 2 tokens per second
///     minIntervalMs: 50  // Minimum 50ms between requests
/// )
///
/// if await limiter.checkRequest() {
///     // Request allowed - proceed with location update
///     _ = try await bridge.apply(request)
/// } else {
///     // Request throttled - skip this update
/// }
/// ```
///
/// ## Async Waiting
///
/// Use ``waitForAllowance()`` to block until a request is allowed:
///
/// ```swift
/// // Will wait until rate limit allows
/// await limiter.waitForAllowance()
/// _ = try await bridge.apply(request)
/// ```
///
/// ## Statistics
///
/// Track rate limiting effectiveness:
///
/// ```swift
/// let stats = await limiter.statistics
/// print("Total: \(stats.total)")
/// print("Allowed: \(stats.allowed)")
/// print("Throttled: \(stats.throttled)")
/// print("Throttle Rate: \(stats.throttleRate)%")
/// ```
///
/// ## Thread Safety
///
/// `RateLimiter` is implemented as an actor, making it safe for concurrent access
/// from multiple tasks.
///
/// ## Topics
///
/// ### Rate Limiting
///
/// - ``checkRequest()``
/// - ``waitForAllowance()``
///
/// ### Statistics
///
/// - ``statistics``
/// - ``totalRequests``
/// - ``allowedRequests``
/// - ``throttledRequests``
///
/// ### Management
///
/// - ``reset()``
actor RateLimiter {
    // MARK: Configuration

    /// Maximum burst capacity (tokens available at once)
    private let capacity: Int

    /// Refill rate (tokens per second)
    private let refillRate: Double

    /// Minimum interval between updates (milliseconds)
    private let minIntervalMs: Double

    // MARK: State

    /// Available tokens
    private var tokens: Double

    /// Last refill reading of `now` (AUDIT-12: monotonic, so a wall-clock step never
    /// freezes refill or the minimum interval)
    private var lastRefillTime: ContinuousClock.Instant

    /// Last allowed request reading of `now`
    private var lastRequestTime: ContinuousClock.Instant?

    /// The limiter's clock (injected by tests)
    private let now: @Sendable () -> ContinuousClock.Instant

    // MARK: Statistics

    private(set) var totalRequests: Int = 0
    private(set) var allowedRequests: Int = 0
    private(set) var throttledRequests: Int = 0

    // MARK: Initialization

    /// Create a rate limiter
    /// - Parameters:
    ///   - capacity: Maximum burst capacity (default: AppConstants.RateLimiting.defaultTokenBucketCapacity)
    ///   - refillRate: Tokens per second (default: AppConstants.RateLimiting.defaultTokenRefillRate)
    ///   - minIntervalMs: Minimum milliseconds between updates (default: AppConstants.RateLimiting.defaultMinIntervalMs)
    ///   - now: Monotonic clock reading (default: `ContinuousClock.now`)
    init(
        capacity: Int = AppConstants.RateLimiting.defaultTokenBucketCapacity,
        refillRate: Double = AppConstants.RateLimiting.defaultTokenRefillRate,
        minIntervalMs: Double = AppConstants.RateLimiting.defaultMinIntervalMs,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.capacity = capacity
        self.refillRate = refillRate
        self.minIntervalMs = minIntervalMs
        self.tokens = Double(capacity) // Start with full capacity
        self.now = now
        self.lastRefillTime = now()
    }

    // MARK: Rate Limiting

    /// Check if request is allowed under rate limits
    /// - Returns: True if request is allowed, false if throttled
    func checkRequest() -> Bool {
        totalRequests += 1

        // Refill tokens based on elapsed time
        refillTokens()

        // Check minimum interval
        if let lastRequest = lastRequestTime {
            let elapsedMs = lastRequest.duration(to: now()).timeInterval * 1000
            if elapsedMs < minIntervalMs {
                throttledRequests += 1
                return false
            }
        }

        // Check token availability
        if tokens >= 1.0 {
            tokens -= 1.0
            lastRequestTime = now()
            allowedRequests += 1
            return true
        } else {
            throttledRequests += 1
            return false
        }
    }

    /// Wait until request is allowed (async version)
    /// - Returns: True when request is allowed, false when the waiting task is cancelled
    /// - Throws: Never (always waits until allowed or cancelled)
    func waitForAllowance() async -> Bool {
        while !checkRequest() {
            // F-24: honour cancellation. `try? await Task.sleep` used to swallow the
            // cancellation throw, so a cancelled waiter busy-spun — burning tokens and
            // statistics — until enough time passed for a refill.
            if Task.isCancelled { return false }
            // Calculate wait time until next token
            let waitTimeMs = max(minIntervalMs, (1.0 / refillRate) * 1000)
            do {
                try await Task.sleep(nanoseconds: UInt64(waitTimeMs * 1_000_000))
            } catch {
                // Task.sleep throws on cancellation: report not-allowed promptly.
                return false
            }
        }
        return true
    }

    /// Try to consume tokens for a request
    /// - Parameter count: Number of tokens to consume
    /// - Returns: True if tokens were available and consumed
    func tryConsume(tokens count: Int = 1) -> Bool {
        refillTokens()

        if tokens >= Double(count) {
            tokens -= Double(count)
            lastRequestTime = now()
            allowedRequests += 1
            totalRequests += 1
            return true
        } else {
            throttledRequests += 1
            totalRequests += 1
            return false
        }
    }

    // MARK: Token Management

    /// Refill tokens based on elapsed time since last refill
    private func refillTokens() {
        let current = now()
        // An earlier reading (an injected clock stepping back) adds nothing and never
        // moves the refill point back.
        let elapsed = max(0, lastRefillTime.duration(to: current).timeInterval)
        let tokensToAdd = elapsed * refillRate

        tokens = min(Double(capacity), tokens + tokensToAdd)
        lastRefillTime = max(lastRefillTime, current)
    }

    /// Get current token count
    func availableTokens() -> Double {
        refillTokens()
        return tokens
    }

    /// Get time until next token (milliseconds)
    func timeUntilNextToken() -> Double {
        if tokens >= 1.0 {
            return 0
        }
        return (1.0 / refillRate) * 1000
    }

    // MARK: Statistics

    /// Get throttle rate percentage
    func throttleRate() -> Double {
        guard totalRequests > 0 else { return 0 }
        return Double(throttledRequests) / Double(totalRequests) * 100
    }

    /// Reset statistics
    func resetStats() {
        totalRequests = 0
        allowedRequests = 0
        throttledRequests = 0
    }

    /// Reset limiter state (refill all tokens)
    func reset() {
        tokens = Double(capacity)
        lastRefillTime = now()
        lastRequestTime = nil
        resetStats()
    }
}

// MARK: - Queue Processing Strategy

/// Strategy for processing queued location requests
///
/// ## Strategies
///
/// - `sequential`: Process all queued requests in order (FIFO within priority).
///   Best for route simulation where every point matters.
///
/// - `latestWins`: Keep only the most recent request per device, dropping intermediate
///   updates. Best for joystick mode where responsiveness matters more than every point.
///
/// ## Usage
///
/// ```swift
/// // For joystick mode - drop stale updates
/// await queueManager.setStrategy(.latestWins)
///
/// // For route simulation - process all points
/// await queueManager.setStrategy(.sequential)
/// ```
enum QueueProcessingStrategy: String, CaseIterable, Hashable {
    /// Process all queued requests in order (default for routes)
    case sequential

    /// Keep only latest request per device, drop intermediate (best for joystick)
    case latestWins

    var description: String {
        switch self {
        case .sequential:
            return "Sequential (process all requests in order)"
        case .latestWins:
            return "Latest-Wins (drop stale requests, keep most recent)"
        }
    }
}

// MARK: - Queue Lag Metrics

/// Metrics for tracking queue lag and responsiveness
struct QueueLagMetrics {
    /// Average time requests spend in queue (milliseconds)
    var averageQueueTimeMs: Double = 0

    /// Maximum observed queue time (milliseconds)
    var maxQueueTimeMs: Double = 0

    /// Number of requests dropped due to latest-wins strategy
    var droppedRequests: Int = 0

    /// Number of requests processed
    var processedRequests: Int = 0

    /// Total requests enqueued
    var totalEnqueued: Int = 0

    /// Current queue depth (snapshot)
    var currentDepth: Int = 0

    /// Throughput (requests processed per second over last window)
    var throughputPerSecond: Double = 0

    /// Drop rate percentage
    var dropRate: Double {
        guard totalEnqueued > 0 else { return 0 }
        return Double(droppedRequests) / Double(totalEnqueued) * 100
    }

    /// Whether queue is responsive (low lag)
    var isResponsive: Bool {
        averageQueueTimeMs < 200 // Less than 200ms average
    }

    /// Whether queue is experiencing lag
    var isLagging: Bool {
        averageQueueTimeMs > 500 // More than 500ms average
    }

    /// Reset metrics
    mutating func reset() {
        averageQueueTimeMs = 0
        maxQueueTimeMs = 0
        droppedRequests = 0
        processedRequests = 0
        totalEnqueued = 0
        currentDepth = 0
        throughputPerSecond = 0
    }
}

// MARK: - Queued Request

/// Represents a queued location update request
struct QueuedLocationRequest {
    let id = UUID()
    let coordinate: LocationCoordinate
    let device: Device
    let timestamp: Date
    let priority: RequestPriority

    enum RequestPriority: Int, Comparable, CaseIterable, Hashable {
        case low = 0
        case normal = 1
        case high = 2

        static func < (lhs: RequestPriority, rhs: RequestPriority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }
}

// MARK: - In-Flight Waiter

/// A parked waiter for an in-flight queue request finish (F-24).
///
/// The old code stored raw `CheckedContinuation`s: a waiter whose own task was
/// cancelled leaked the continuation and hung forever, and waiters stranded by a
/// superseded in-flight slot were never resumed. This box resumes exactly once —
/// from the actor (`resume`, on finish or supersede) or from the waiting task's
/// cancellation handler (`cancel`).
private final class InFlightWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelled = false

    /// Install the continuation. If cancellation already won the race, resume now.
    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// Resume the waiter exactly once (actor finish/supersede path).
    func resume() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    /// The waiting task was cancelled: release it and mark so a late install
    /// resumes immediately instead of parking forever.
    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

// MARK: - Queue Errors

/// Errors that can occur during queue operations
enum QueueError: Error, LocalizedError {
    case queueFull
    case priorityLimitExceeded(QueuedLocationRequest.RequestPriority)
    case rateLimitExceeded(QueuedLocationRequest.RequestPriority)

    var errorDescription: String? {
        switch self {
        case .queueFull:
            return "Request queue is full. Try again later."
        case .priorityLimitExceeded(let priority):
            return "Too many \(priority) priority requests queued. Please wait."
        case .rateLimitExceeded(let priority):
            return "Rate limit exceeded for \(priority) priority requests. Slow down."
        }
    }
}

// MARK: - Queue Health Metrics

/// Metrics for monitoring queue health
struct QueueHealthMetrics {
    let totalSize: Int
    let maxSize: Int
    let sizeByPriority: [QueuedLocationRequest.RequestPriority: Int]
    let utilizationPercent: Double

    var isHealthy: Bool {
        utilizationPercent < 80.0
    }

    var isWarning: Bool {
        utilizationPercent >= 80.0 && utilizationPercent < 95.0
    }

    var isCritical: Bool {
        utilizationPercent >= 95.0
    }
}

// MARK: - Request Queue Manager

/// Manages queued location requests with priority ordering and rate limiting
/// Security: Implements per-priority rate limits and queue size limits to prevent DoS
actor RequestQueueManager {
    private var queue: [QueuedLocationRequest] = []
    private let maxQueueSize: Int
    private var isProcessing = false
    private var inFlightRequest: (id: UUID, deviceID: String)?
    private var completionWaiters: [UUID: [InFlightWaiter]] = [:]

    // MARK: Strategy & Metrics

    /// Current queue processing strategy
    private var strategy: QueueProcessingStrategy = .sequential

    /// Lag metrics tracking
    private var lagMetrics = QueueLagMetrics()

    /// Timestamp tracking for throughput calculation
    private var throughputWindow: [ContinuousClock.Instant] = []
    private let throughputWindowDuration: TimeInterval = 5.0 // 5 second window

    // MARK: Per-Priority Configuration

    /// Maximum queue slots per priority level (security: prevents priority flooding)
    private let queueLimitsPerPriority: [QueuedLocationRequest.RequestPriority: Int] = [
        .high: AppConstants.PriorityLimits.highPriorityQueueLimit,
        .normal: AppConstants.PriorityLimits.normalPriorityQueueLimit,
        .low: AppConstants.PriorityLimits.lowPriorityQueueLimit
    ]

    /// Per-priority rate limits (requests per second)
    private let rateLimitsPerPriority: [QueuedLocationRequest.RequestPriority: Double] = [
        .high: AppConstants.PriorityLimits.highPriorityRateLimit,
        .normal: AppConstants.PriorityLimits.normalPriorityRateLimit,
        .low: AppConstants.PriorityLimits.lowPriorityRateLimit
    ]

    /// Tracks enqueue timestamps per priority for rate limiting
    private var enqueueHistory: [QueuedLocationRequest.RequestPriority: [ContinuousClock.Instant]] = [
        .high: [],
        .normal: [],
        .low: []
    ]

    /// Rate limiting window duration (1 second)
    private let rateLimitWindowSeconds: TimeInterval = 1.0

    /// The queue's monotonic clock for its rate and throughput windows (injected by tests)
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        maxQueueSize: Int = AppConstants.RateLimiting.defaultMaxQueueSize,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.maxQueueSize = maxQueueSize
        self.now = now
    }

    /// Inserts after the last request of equal or higher priority: high priority first,
    /// then arrival order. AUDIT-12: the old sort ordered equal priorities by their wall-
    /// clock `timestamp`, so a request stamped before a clock step back jumped the queue.
    private func insertInArrivalOrder(_ request: QueuedLocationRequest) {
        let index = queue.lastIndex(where: { $0.priority >= request.priority }).map { $0 + 1 } ?? 0
        queue.insert(request, at: index)
    }

    // MARK: Queue Operations with Security

    /// Enqueue a location request with rate limiting and priority limits
    /// Security: Prevents DoS via queue flooding
    /// - Returns: Success or specific error reason
    func enqueue(_ request: QueuedLocationRequest) -> Result<Bool, QueueError> {
        // Security: Check per-priority rate limit
        if !checkPriorityRateLimit(request.priority) {
            Logger.debug("Rate limit exceeded for \(request.priority) priority", category: .security)
            return .failure(.rateLimitExceeded(request.priority))
        }

        // Security: Check per-priority queue limit
        let currentPriorityCount = countByPriority()[request.priority] ?? 0
        let priorityLimit = queueLimitsPerPriority[request.priority] ?? 10

        if currentPriorityCount >= priorityLimit {
            Logger.debug("Priority limit exceeded: \(request.priority) has \(currentPriorityCount)/\(priorityLimit)", category: .security)
            return .failure(.priorityLimitExceeded(request.priority))
        }

        // Check total queue capacity
        if queue.count >= maxQueueSize {
            // Queue full - try to drop oldest low-priority request
            if let lowPriorityIndex = queue.firstIndex(where: { $0.priority == .low }) {
                queue.remove(at: lowPriorityIndex)
                Logger.debug("Dropped low-priority request to make room", category: .device)
            } else {
                Logger.debug("Queue full, no low-priority requests to drop", category: .security)
                return .failure(.queueFull)
            }
        }

        // Record enqueue for rate limiting
        recordEnqueue(request.priority)

        insertInArrivalOrder(request)

        // Log queue health if approaching limits
        let metrics = getHealthMetrics()
        if metrics.isWarning {
            Logger.info("Queue utilization warning: \(Int(metrics.utilizationPercent))%", category: .device)
        }

        return .success(true)
    }

    /// Legacy enqueue method for backward compatibility
    /// - Returns: True if enqueued, false if rejected
    func enqueueCompat(_ request: QueuedLocationRequest) -> Bool {
        switch enqueue(request) {
        case .success:
            return true
        case .failure:
            return false
        }
    }

    // MARK: Strategy Management

    /// Set the queue processing strategy
    /// - Parameter newStrategy: The processing strategy to use
    func setStrategy(_ newStrategy: QueueProcessingStrategy) {
        if strategy != newStrategy {
            Logger.info("Queue strategy changed: \(strategy.rawValue) -> \(newStrategy.rawValue)", category: .device)
            strategy = newStrategy
        }
    }

    /// Get current processing strategy
    func currentStrategy() -> QueueProcessingStrategy {
        strategy
    }

    /// Enqueue with strategy - applies latest-wins logic if strategy is set
    /// - Returns: Success or specific error reason
    func enqueueWithStrategy(_ request: QueuedLocationRequest) -> Result<Bool, QueueError> {
        lagMetrics.totalEnqueued += 1
        lagMetrics.currentDepth = queue.count

        if strategy == .latestWins {
            return enqueueLatestWins(request)
        } else {
            return enqueue(request)
        }
    }

    /// Latest-wins enqueue - replaces existing request for same device
    /// Only keeps the most recent location for each device
    private func enqueueLatestWins(_ request: QueuedLocationRequest) -> Result<Bool, QueueError> {
        // Security: Check per-priority rate limit
        if !checkPriorityRateLimit(request.priority) {
            Logger.debug("Rate limit exceeded for \(request.priority) priority", category: .security)
            return .failure(.rateLimitExceeded(request.priority))
        }

        // Find and remove existing request for same device
        let existingCount = queue.filter { $0.device.id == request.device.id }.count
        if existingCount > 0 {
            queue.removeAll { $0.device.id == request.device.id }
            lagMetrics.droppedRequests += existingCount
            // F-09: device.id is the UDID — truncate before it reaches the log.
            Logger.debug("Latest-wins: Dropped \(existingCount) stale request(s) for device \(LogRedaction.redactingDeviceIdentifiers(request.device.id))", category: .device)
        }

        // Record enqueue for rate limiting
        recordEnqueue(request.priority)

        insertInArrivalOrder(request)

        return .success(true)
    }

    // MARK: Lag Metrics

    /// Record that a request was processed (call when dequeuing)
    /// - Parameter queuedAt: The timestamp when the request was enqueued
    func recordProcessed(queuedAt: Date) {
        // `queuedAt` is a wall-clock stamp; a clock step back must not record negative lag.
        let queueTimeMs = max(0, Date().timeIntervalSince(queuedAt) * 1000)

        lagMetrics.processedRequests += 1
        lagMetrics.maxQueueTimeMs = max(lagMetrics.maxQueueTimeMs, queueTimeMs)

        // Update rolling average (exponential moving average)
        let alpha = 0.1
        lagMetrics.averageQueueTimeMs = lagMetrics.averageQueueTimeMs * (1 - alpha) + queueTimeMs * alpha

        // Track throughput
        throughputWindow.append(now())
        updateThroughput()
    }

    /// Update throughput calculation
    private func updateThroughput() {
        let cutoff = now().advanced(by: .seconds(-throughputWindowDuration))
        throughputWindow = throughputWindow.filter { $0 > cutoff }
        lagMetrics.throughputPerSecond = Double(throughputWindow.count) / throughputWindowDuration
    }

    /// Get current lag metrics
    func getLagMetrics() -> QueueLagMetrics {
        var metrics = lagMetrics
        metrics.currentDepth = queue.count
        updateThroughput()
        metrics.throughputPerSecond = lagMetrics.throughputPerSecond
        return metrics
    }

    /// Reset lag metrics
    func resetLagMetrics() {
        lagMetrics.reset()
        throughputWindow.removeAll()
    }

    // MARK: Rate Limiting

    /// Check if enqueue is allowed under per-priority rate limit
    private func checkPriorityRateLimit(_ priority: QueuedLocationRequest.RequestPriority) -> Bool {
        cleanupOldHistory(priority)

        let currentCount = enqueueHistory[priority]?.count ?? 0
        let limit = rateLimitsPerPriority[priority] ?? 5.0

        return Double(currentCount) < limit
    }

    /// Record an enqueue operation for rate limiting
    private func recordEnqueue(_ priority: QueuedLocationRequest.RequestPriority) {
        if enqueueHistory[priority] == nil {
            enqueueHistory[priority] = []
        }
        enqueueHistory[priority]?.append(now())
    }

    /// Remove enqueue records older than rate limit window
    private func cleanupOldHistory(_ priority: QueuedLocationRequest.RequestPriority) {
        let cutoff = now().advanced(by: .seconds(-rateLimitWindowSeconds))
        enqueueHistory[priority] = enqueueHistory[priority]?.filter { $0 > cutoff } ?? []
    }

    // MARK: Queue Information

    /// Count requests by priority level
    func countByPriority() -> [QueuedLocationRequest.RequestPriority: Int] {
        var counts: [QueuedLocationRequest.RequestPriority: Int] = [:]
        for priority in QueuedLocationRequest.RequestPriority.allCases {
            counts[priority] = queue.filter { $0.priority == priority }.count
        }
        return counts
    }

    /// Get queue health metrics
    func getHealthMetrics() -> QueueHealthMetrics {
        let total = queue.count
        let utilization = maxQueueSize > 0 ? (Double(total) / Double(maxQueueSize)) * 100.0 : 0.0

        return QueueHealthMetrics(
            totalSize: total,
            maxSize: maxQueueSize,
            sizeByPriority: countByPriority(),
            utilizationPercent: utilization
        )
    }

    /// Request identities currently retained by the queue.
    func queuedRequestIDs() -> Set<UUID> {
        Set(queue.map(\.id))
    }

    /// Drop every queued request (the device connection was stopped).
    func removeAllRequests() -> Set<UUID> {
        let removed = Set(queue.map(\.id))
        guard !removed.isEmpty else { return [] }
        queue.removeAll()
        lagMetrics.droppedRequests += removed.count
        lagMetrics.currentDepth = 0
        return removed
    }

    /// Remove queued requests for one stable device without disturbing other devices.
    /// - Returns: The request identities removed by the cancellation barrier.
    func removeRequests(forDeviceID stableDeviceID: String) -> Set<UUID> {
        let removed = Set(queue.lazy.filter { $0.device.id == stableDeviceID }.map(\.id))
        guard !removed.isEmpty else { return [] }
        queue.removeAll { removed.contains($0.id) }
        lagMetrics.droppedRequests += removed.count
        lagMetrics.currentDepth = queue.count
        return removed
    }

    /// Dequeue next request and atomically mark it in flight.
    func dequeue() -> QueuedLocationRequest? {
        guard !queue.isEmpty else { return nil }
        let request = queue.removeFirst()
        if let previous = inFlightRequest, previous.id != request.id {
            // F-24: superseding an in-flight request abandons it — release its
            // waiters rather than letting them hang on a slot that moved on.
            let abandoned = completionWaiters.removeValue(forKey: previous.id) ?? []
            abandoned.forEach { $0.resume() }
        }
        inFlightRequest = (id: request.id, deviceID: request.device.id)
        return request
    }

    /// Return the in-flight request for one stable device, if any.
    func inFlightRequestID(forDeviceID stableDeviceID: String) -> UUID? {
        guard inFlightRequest?.deviceID == stableDeviceID else { return nil }
        return inFlightRequest?.id
    }

    /// Suspend only until the specified in-flight request completes.
    /// Returns promptly when the waiting task is cancelled (F-24).
    func waitForInFlightRequest(_ requestID: UUID) async {
        guard inFlightRequest?.id == requestID else { return }
        let waiter = InFlightWaiter()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.install(continuation)
                completionWaiters[requestID, default: []].append(waiter)
            }
        } onCancel: {
            waiter.cancel()
        }
    }

    /// Complete the current request and release only its waiters.
    func finishInFlightRequest(_ requestID: UUID) {
        // F-24: always drain this request's waiters — even when the in-flight slot
        // already moved on. Gating the drain on the current slot stranded waiters
        // of superseded requests forever.
        let waiters = completionWaiters.removeValue(forKey: requestID) ?? []
        waiters.forEach { $0.resume() }
        if inFlightRequest?.id == requestID {
            inFlightRequest = nil
        }
    }

    /// Peek at next request without removing
    func peek() -> QueuedLocationRequest? {
        queue.first
    }

    /// Get current queue size
    func size() -> Int {
        queue.count
    }

    /// Clear all queued requests
    func clear() {
        queue.removeAll()
        // Also clear rate limit history
        for priority in QueuedLocationRequest.RequestPriority.allCases {
            enqueueHistory[priority] = []
        }
    }

    /// Check if currently processing
    func processing() -> Bool {
        isProcessing
    }

    /// Set processing state
    func setProcessing(_ processing: Bool) {
        isProcessing = processing
    }
}

extension Duration {
    /// The duration in seconds (negative for a negative duration).
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
