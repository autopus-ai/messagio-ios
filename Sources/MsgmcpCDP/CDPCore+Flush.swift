import Foundation

/// One request's worth of work, decided from the queue right before sending.
struct FlushPlan {
    var dropIds: Set<String> = []
    var entries: [QueuedEvent] = []
    var wireItems: [JSONValue] = []
    var identityToken: String?
    var sentAt = ""
}

extension CDPCore {
    static let clientMaxItems = 100
    static let clientMaxBytes = 65_536

    func scheduleInterval() {
        intervalWork?.cancel()
        let trigger = self.trigger
        intervalWork = deps.scheduler.schedule(after: config.flushIntervalSeconds) { trigger(.interval) }
    }

    func cancelTimers() {
        intervalWork?.cancel()
        intervalWork = nil
        retryWork?.cancel()
        retryWork = nil
    }

    /// Sends the queue in contract-sized batches until it is empty, a batch must be retried,
    /// or consent is not granted. Automatic triggers respect an active backoff window; an
    /// explicit flush (for example from the background hook) does not.
    func flush(_ trigger: FlushTrigger) async {
        guard consent == .granted else { return }
        if trigger == .interval { scheduleInterval() }
        if (trigger == .interval || trigger == .threshold) && nowMs < backoffUntil { return }
        retryWork?.cancel()
        retryWork = nil
        while !clears.blocked {
            let snapshot = await queue.snapshot()
            if snapshot.isEmpty { return }
            let plan = makePlan(snapshot)
            await queue.remove(ids: plan.dropIds)
            if plan.entries.isEmpty { continue }
            guard !clears.blocked else { return }
            let outcome = await uploader.send(items: plan.wireItems, sentAt: plan.sentAt, identityToken: plan.identityToken)
            guard !clears.blocked, await apply(outcome, to: plan) else { return }
        }
    }

    /// Applies one response. Returns false when the loop must stop and wait for a retry.
    private func apply(_ outcome: UploadOutcome, to plan: FlushPlan) async -> Bool {
        let ids = Set(plan.entries.map(\.id))
        switch outcome {
        case .accepted(let rejected):
            attempt = 0
            backoffUntil = 0
            await queue.remove(ids: ids)
            // Rejected items are never retried. Quiet codes are logged once per code; the rest
            // are surfaced as rejections.
            for code in Set(rejected.map(\.code)).intersection(ItemOutcome.quietCodes).sorted()
            where !quietCodesReported.contains(code) {
                quietCodesReported.insert(code)
                report(.serverDropped(code: code))
            }
            let surfaced = rejected.filter { !ItemOutcome.quietCodes.contains($0.code) }
            if !surfaced.isEmpty {
                report(.itemsRejected(surfaced.map { entry in
                    ServerRejection(eventId: plan.entries.indices.contains(entry.index) ? plan.entries[entry.index].id : nil, code: entry.code)
                }))
            }
        case .tokenRejected:
            report(.identityTokenRejected)
            token = nil
            do { try deps.tokenStore.deleteToken() } catch { report(.storageFailure("token delete failed: \(error)")) }
            // Re-queue once without identity so the events still reach the anonymous profile.
            let retried = plan.entries.filter(\.tokenRetried).map(\.id)
            await queue.remove(ids: Set(retried))
            let requeued = plan.entries.filter { !$0.tokenRetried }.map { entry -> QueuedEvent in
                QueuedEvent(item: Self.strippingIdentity(entry.item), tokenRetried: true)
            }
            await queue.replace(requeued)
        case .retry(let retryAfter):
            let delay = RetryPolicy.delayMs(attempt: attempt, retryAfterSeconds: retryAfter, random: deps.random.nextUnit())
            attempt += 1
            backoffUntil = nowMs + Int64(delay)
            report(.retryScheduled(attempt: attempt, delayMs: delay))
            let trigger = self.trigger
            retryWork = deps.scheduler.schedule(after: delay / 1000) { trigger(.retry) }
            return false
        case let .drop(status, code):
            await queue.remove(ids: ids)
            report(.batchDropped(status: status, code: code, count: ids.count))
        }
        return true
    }

    static func strippingIdentity(_ item: [String: JSONValue]) -> [String: JSONValue] {
        var copy = item
        copy["user_id"] = nil
        copy["traits"] = nil
        return copy
    }

    /// Prepares the next batch: drops what the server could only reject (too old, invalid,
    /// oversize), strips identity the current token cannot vouch for, and cuts the first chunk.
    func makePlan(_ snapshot: [QueuedEvent]) -> FlushPlan {
        var plan = FlushPlan()
        let now = nowMs
        let identity = sendableIdentity()
        var candidates: [(QueuedEvent, JSONValue)] = []
        for entry in snapshot {
            var item = entry.item
            if let user = item["user_id"]?.stringValue, user != identity?.sub {
                item = Self.strippingIdentity(item)
            } else if item["user_id"] == nil {
                item["traits"] = nil
            }
            // An identify left with nothing to say after stripping is not worth a request.
            if item["type"] == "identify" && item["traits"] == nil && item["consent"] == nil && item["user_id"] == nil {
                plan.dropIds.insert(entry.id)
                continue
            }
            if let ts = item["timestamp"]?.stringValue.flatMap(Timestamp.parse),
               ClockSkew.isStale(now: now, timestamp: ts) {
                plan.dropIds.insert(entry.id)
                report(.droppedTooOld(eventId: entry.id))
                continue
            }
            if let code = ItemValidator.validate(.object(item), mode: .client, hasIdentityToken: identity != nil) {
                plan.dropIds.insert(entry.id)
                report(.itemInvalid(eventId: entry.id, code: code))
                continue
            }
            candidates.append((entry, .object(item)))
        }
        plan.sentAt = Timestamp.format(now)
        let needsToken = candidates.contains { $0.1.objectValue?["user_id"] != nil }
        plan.identityToken = needsToken ? identity?.token : nil
        let overhead = JSONWriter.byteCount(Uploader.envelope(items: [], sentAt: plan.sentAt, identityToken: plan.identityToken))
        let split = BatchSplitter.split(
            sizes: candidates.map { JSONWriter.byteCount($0.1) },
            maxItems: Self.clientMaxItems, maxBytes: Self.clientMaxBytes, overhead: overhead
        )
        for index in split.oversize {
            plan.dropIds.insert(candidates[index].0.id)
            report(.itemTooLarge(eventId: candidates[index].0.id))
        }
        for index in split.chunks.first ?? [] {
            plan.entries.append(candidates[index].0)
            plan.wireItems.append(candidates[index].1)
        }
        return plan
    }
}
