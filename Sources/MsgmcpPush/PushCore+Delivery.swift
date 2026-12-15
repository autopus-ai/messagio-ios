import Foundation
import MsgmcpCDP

extension PushCore {
    func enqueue(_ list: [PushReceipt]) async {
        let dropped = await receipts.append(list)
        if dropped > 0 { report(.receiptQueueOverflow(dropped: dropped)) }
        if !list.isEmpty && intervalWork == nil && deliveryRetry == nil { scheduleInterval() }
    }

    /// Receipts flush on the CDP batch interval (flushIntervalSeconds), as a one-shot timer that
    /// is armed only while something waits.
    func scheduleInterval() {
        intervalWork?.cancel()
        let trigger = self.trigger
        intervalWork = deps.scheduler.schedule(after: cdp.flushIntervalSeconds) { trigger(.flush(.interval, nil)) }
    }

    func cancelTimers() {
        for work in [intervalWork, deliveryRetry, registrationRetry] { work?.cancel() }
        intervalWork = nil
        deliveryRetry = nil
        registrationRetry = nil
    }

    func submitConsent(_ pending: PendingConsent, _ done: CheckedContinuation<PushConsentOutcome, Never>) async {
        pendingConsents.append(pending)
        persist(pendingConsents, key: Self.pendingConsentKey)
        consentWaiters[pending.id] = done
        await flushDeliveries(.manual)
        if let waiter = consentWaiters.removeValue(forKey: pending.id) {
            waiter.resume(returning: .queued)
        }
    }

    /// Sends pending consent changes first (they are the legal record), then receipts in
    /// batches of 100, until both are empty or a retry is scheduled. An interval flush waits out
    /// an active backoff; a manual or retry flush does not.
    func flushDeliveries(_ trigger: PushFlushTrigger) async {
        switch trigger {
        case .interval:
            intervalWork = nil
            if nowMs < deliveryBackoffUntil { return }
        case .retry:
            deliveryRetry = nil
        case .manual:
            break
        }
        if let inbox = deps.inbox {
            let dropped = await receipts.append(inbox.drain())
            if dropped > 0 { report(.receiptQueueOverflow(dropped: dropped)) }
        }
        guard await sendPendingConsents() else { return }
        _ = await sendReceipts()
    }

    private func sendPendingConsents() async -> Bool {
        while let pending = pendingConsents.first {
            // Without a device id there is nothing to attach the proof to; registration flushes again.
            guard let deviceId = acknowledged?.deviceId else { return true }
            let anonymousId = await identity.anonymousId()
            let sendable = sendableIdentity()
            let item = pending.item(anonymousId: anonymousId, deviceId: deviceId, userId: sendable?.userId)
            if let code = PushConsentValidator.validate(.object(item), mode: .client, hasIdentityToken: sendable != nil) {
                finishConsent(pending, .rejected(code: code))
                continue
            }
            var body: [String: JSONValue] = ["batch": [.object(item)], "sent_at": .string(Timestamp.format(nowMs))]
            if let sendable { body["identity_token"] = .string(sendable.token) }
            switch await client.send(path: PushClient.batchPath, body: .object(body)) {
            case .ok(let answer):
                resetBackoff()
                if let code = PushClient.firstRejection(answer) {
                    finishConsent(pending, .rejected(code: code))
                } else {
                    finishConsent(pending, .applied(notices: notices(for: pending)))
                }
            case .identityRejected:
                // The device-subject write needs no identity: resend the same change anonymously.
                report(.identityTokenRejected)
                setIdentity(userId: nil, token: nil)
                if sendable == nil { finishConsent(pending, .rejected(code: "identity_token_invalid")) }
            case .retry(let retryAfter):
                scheduleDeliveryRetry(retryAfter)
                return false
            case let .drop(status, code):
                finishConsent(pending, .rejected(code: code ?? "http_\(status)"))
            }
        }
        return true
    }

    private func sendReceipts() async -> Bool {
        while true {
            let batch = await receipts.first(ReceiptBatch.maxItems)
            if batch.isEmpty { return true }
            let ids = Set(batch.map(\.id))
            let body = ReceiptBatch.body(batch, sentAt: Timestamp.format(nowMs))
            switch await client.send(path: PushClient.receiptsPath, body: body) {
            case .ok(let answer):
                resetBackoff()
                // receipt_invalid and duplicates are final; nothing is retried or surfaced per item.
                if case .array(let rejected)? = answer?.objectValue?["rejected"], !rejected.isEmpty {
                    report(.receiptsRejected(count: rejected.count))
                }
                await receipts.remove(ids: ids)
            case .retry(let retryAfter):
                scheduleDeliveryRetry(retryAfter)
                return false
            case .identityRejected:
                report(.receiptsDropped(status: 401, code: "identity_token_invalid", count: ids.count))
                await receipts.remove(ids: ids)
            case let .drop(status, code):
                report(.receiptsDropped(status: status, code: code, count: ids.count))
                await receipts.remove(ids: ids)
            }
        }
    }

    private func finishConsent(_ pending: PendingConsent, _ outcome: PushConsentOutcome) {
        pendingConsents.removeAll { $0.id == pending.id }
        persist(pendingConsents, key: Self.pendingConsentKey)
        switch outcome {
        case .applied:
            for (kind, value) in pending.values {
                deps.keyValueStore.set(value, forKey: Self.consentChoiceKey + kind)
            }
        case .rejected(let code):
            report(.consentRejected(code: code))
        case .queued:
            break
        }
        consentWaiters.removeValue(forKey: pending.id)?.resume(returning: outcome)
    }

    private func notices(for pending: PendingConsent) -> [String] {
        let date = PushConsentNotice.kstDate(Timestamp.parse(pending.timestamp) ?? nowMs)
        return PushConsentKind.allCases.compactMap { kind in
            pending.values[kind.rawValue].map {
                PushConsentNotice.text(sender: config.senderName, date: date, kind: kind, granted: $0 == "GRANTED")
            }
        }
    }

    private func resetBackoff() {
        deliveryAttempt = 0
        deliveryBackoffUntil = 0
    }

    private func scheduleDeliveryRetry(_ retryAfter: Double?) {
        let delay = RetryPolicy.delayMs(attempt: deliveryAttempt, retryAfterSeconds: retryAfter, random: deps.random.nextUnit())
        deliveryAttempt += 1
        deliveryBackoffUntil = nowMs + Int64(delay)
        report(.deliveryRetry(attempt: deliveryAttempt, delayMs: delay))
        deliveryRetry?.cancel()
        let trigger = self.trigger
        deliveryRetry = deps.scheduler.schedule(after: delay / 1000) { trigger(.flush(.retry, nil)) }
    }
}
