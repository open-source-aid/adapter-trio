import Foundation
import HealthKit
@preconcurrency import LoopKit
import PumpHostKit

// LoopKit's calls, as `Command` values.
//
// Three rules run through every one of them and they are not negotiable:
//
// 1. **Round down, twice.** Units to whole milliunits with `NSDecimalRound(.down)`,
//    then milliunits to the device grid with `Bounds::floor`. The pump is
//    never handed more than was asked for.
// 2. **Whole minutes.** Trio's durations are minutes, so seconds are floored
//    to a minute boundary before the device's own duration grid is applied.
//    `Limits` carries whole minutes for every supported pump.
// 3. **Never retry.** Nothing in this file resubmits anything. A `refused`
//    outcome is handed back to the caller as safe to change and resubmit; an
//    `unknown` outcome is handed back as uncertain and is never sent again by
//    this adapter under any circumstances.

public extension TrioPumpManager {
    // MARK: - Bolus

    func enactBolus(
        decisionId: UUID?,
        units: Double,
        activationType: BolusActivationType,
        completion: @escaping (PumpManagerError?) -> Void
    ) {
        let completion = UncheckedSendable(completion)
        guard let snapshot = preflight(.bolus, completion: { completion.value($0) }) else { return }

        // Exact decimal first, then whole milliunits at or below it, then the
        // device's own grid. `2.37 U` becomes 2370 mU becomes whatever the
        // pump's step allows at or below 2370 — never above.
        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: units))
        guard let bounds = snapshot.limits?.bolus else {
            finish(.notSubmitted(.noActiveBasalProfile), completion: { completion.value($0) })
            return
        }
        guard let milliunits = DeviceGrid.bolus(flooring: requested, in: bounds), milliunits > 0 else {
            finish(.notSubmitted(.belowSupportedMinimum), completion: { completion.value($0) })
            return
        }

        setBolusState(.initiating)
        // Minted here, before anything is sent, and carried unchanged for the
        // life of the dose — through every re-report, through a cancellation
        // and across a relaunch. Nothing that changes while the pump is
        // delivering goes into it.
        let dose = TrioPumpManagerState.CommandedDose(
            identifier: snapshot.state.mintDoseIdentifier(),
            startDate: Date(),
            requestedMilliunits: milliunits,
            automatic: activationType.isAutomatic
        )
        // LoopKit is owed an answer when the bolus has *started*, not when it
        // has finished: the command runs for the whole of the delivery, and a
        // caller that waits for it blocks its UI for minutes on a dose that is
        // already running. Progress is the evidence; the outcome still closes
        // the dose afterwards.
        let answered = AnswerOnce()
        onDeliveryStarted { if answered.claim() { completion.value(nil) } }
        runDelivering(.bolus(milliunits: milliunits), dose: dose) { [weak self] result in
            self?.clearDeliveryStartedHook()
            self?.setBolusState(.noBolus)
            if answered.claim() { completion.value(result.pumpManagerError) }
        }
    }

    /// `pump-shared` has no `CancelBolus` command: stopping is
    /// `Engine::stop()`, which is never refused and never queued behind the
    /// bolus it is cancelling (rule E4). That is what `emergencyStop` drives.
    ///
    /// The stop's own outcome carries no amount — it finishes `Report.done`.
    /// The amount is on the finish of the command that was *delivering*,
    /// which the stop ends: `Report.delivered(_)`, or
    /// `Approximation.bolus(requested:delivered:duration:)`. That is what is
    /// taken here, and the dose in flight is closed with it under the identity
    /// it was registered with. When no amount came back the dose stays
    /// mutable and this returns nil — LoopKit's "cancelled bolus information
    /// is not available" — and pump history finalizes it on the next sync.
    func cancelBolus(completion: @escaping (PumpManagerResult<DoseEntry?>) -> Void) {
        let completion = UncheckedSendable(completion)
        setBolusState(.canceling)
        lock.withLock { isCancelling = true }
        let session = hostSession
        Task { [weak self] in
            await self?.bindPumpAddress()
            let run = await session.emergencyStop()
            guard let self else { return }
            defer { self.lock.withLock { self.isCancelling = false } }
            self.applyOutcome(events: run.events)
            self.setBolusState(.noBolus)
            if let error = run.result.pumpManagerError {
                // A stop that did not report its own outcome still did its
                // job if the dose it was stopping has finished. The evidence
                // that delivery ended is the delivering command's own finish,
                // not the stop's acknowledgement — and telling the user the
                // cancellation failed, when the insulin has stopped, sends
                // them to the pump to cancel something that is already over.
                guard let delivered = Self.deliveredMilliunits(
                    inFinishedEvents: run.events,
                    excluding: run.id
                ) else {
                    self.complete { completion.value(.failure(error)) }
                    return
                }
                let dose = await self.finalizeInFlightDose(
                    deliveredMilliunits: delivered,
                    endDate: Date()
                )
                self.complete { completion.value(.success(dose)) }
                return
            }
            guard let delivered = Self.deliveredMilliunits(inFinishedEvents: run.events, excluding: run.id) else {
                self.complete { completion.value(.success(nil)) }
                return
            }
            let dose = await self.finalizeInFlightDose(deliveredMilliunits: delivered, endDate: Date())
            self.complete { completion.value(.success(dose)) }
        }
    }

    // MARK: - Temp basal

    func enactTempBasal(
        decisionId: UUID?,
        unitsPerHour: Double,
        for duration: TimeInterval,
        completion: @escaping (PumpManagerError?) -> Void
    ) {
        let completion = UncheckedSendable(completion)

        // Duration 0 is LoopKit's spelling of "cancel", and it maps to a
        // command of its own — a stop path, which survives a build without
        // `delivery`.
        guard duration > 0 else {
            guard preflight(.cancelTempBasal, completion: { completion.value($0) }) != nil else { return }
            setBasalDeliveryState(.cancelingTempBasal)
            run(.cancelTempBasal, automatic: true) { [weak self] result in
                // Say the schedule is running again. Without this the state
                // stays `cancelingTempBasal` until the next status read, and
                // Loop compares a stale live state against pump history.
                if result.succeeded {
                    self?.setBasalDeliveryState(.active(Date()))
                    // The window is shortened, not dropped: it is still how
                    // the emulation's own extended-bolus records are told
                    // apart from a bolus the user set on the pump.
                    self?.store { state in
                        guard let index = state.commandedTempBasals.indices.last,
                              state.commandedTempBasals[index].endDate > Date()
                        else { return }
                        let started = state.commandedTempBasals[index].startDate
                        state.commandedTempBasals[index].seconds =
                            UInt64(max(0, Date().timeIntervalSince(started)))
                    }
                }
                completion.value(result.pumpManagerError)
            }
            return
        }

        guard let snapshot = preflight(.tempBasal, completion: { completion.value($0) }) else { return }
        guard let limits = snapshot.limits else {
            finish(.notSubmitted(.noActiveBasalProfile), completion: { completion.value($0) })
            return
        }

        guard let seconds = DeviceGrid.duration(
            flooringSeconds: UInt64(max(0, duration)),
            in: limits.tempBasalDuration
        ), seconds > 0 else {
            finish(.notSubmitted(.belowSupportedMinimum), completion: { completion.value($0) })
            return
        }

        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: unitsPerHour))

        let rate: TempBasalRate
        if let absolute = limits.tempBasalAbsolute {
            guard let milliunitsPerHour = DeviceGrid.basalRate(flooring: requested, in: absolute) else {
                finish(.notSubmitted(.belowSupportedMinimum), completion: { completion.value($0) })
                return
            }
            rate = .absolute(milliunitsPerHour: milliunitsPerHour)
        } else if let percentBounds = limits.tempBasalPercent {
            // A percent-only pump. LoopKit only ever asks for an absolute
            // rate, so the percentage has to be computed against the profile
            // running right now — and floored, so the pump is never asked for
            // more than the absolute rate requested.
            guard let percent = TempBasalResolution.percent(
                forAbsoluteMilliunitsPerHour: requested,
                profile: snapshot.state.basalProfile,
                at: Date(),
                timeZone: snapshot.state.timeZone,
                bounds: percentBounds
            ) else {
                finish(.notSubmitted(.noActiveBasalProfile), completion: { completion.value($0) })
                return
            }
            rate = .percent(percent: percent)
        } else {
            finish(.notSubmitted(.unsupported(.tempBasal)), completion: { completion.value($0) })
            return
        }

        // Asked locally first: a rate outside the pump's limits is refused
        // without a round trip, and a refusal means nothing was sent.
        guard limitsAllowTempBasal(limits: limits, rate: rate, seconds: seconds) else {
            // Loop chose this rate off the grid published by this same
            // judgement, so arriving here means the grid and the command
            // disagree. Say so, and refuse rather than substitute: what the
            // pump can deliver is the driver's to decide, not this adapter's.
            Self.hostLog(
                "temp basal \(unitsPerHour) U/h over \(seconds) s is not deliverable, "
                    + "yet the published grid starts at "
                    + "\(supportedBasalRates.first.map { "\($0)" } ?? "nothing")"
            )
            finish(.refused(.outOfLimits), completion: { completion.value($0) })
            return
        }

        setBasalDeliveryState(.initiatingTempBasal)
        let commanded = TrioPumpManagerState.CommandedTempBasal(
            identifier: snapshot.state.mintDoseIdentifier(),
            startDate: Date(),
            milliunitsPerHour: TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: unitsPerHour)),
            seconds: seconds
        )
        run(.tempBasal(rate: rate, seconds: seconds), automatic: true) { [weak self] result in
            if result.succeeded {
                self?.store { state in
                    state.commandedTempBasals.append(commanded)
                    let cutoff = Date().addingTimeInterval(-Self.doseRecordRetention)
                    state.commandedTempBasals.removeAll { $0.endDate < cutoff }
                }
                Task { [weak self] in
                    guard let self, let event = self.tempBasalEvent(for: commanded) else { return }
                    _ = await self.deliver(events: [event], lastReconciliation: nil, replacePendingEvents: false)
                }
            }
            if case .refused = result {
                // The published grid is meant to make this unreachable: Loop
                // only ever picks a rate the driver says it can deliver. One
                // arriving here means the two disagree, which is worth
                // knowing about.
                Self.hostLog("temp basal \(unitsPerHour) U/h over \(seconds) s refused: \(result)")
            }
            completion.value(result.pumpManagerError)
        }
    }

    // MARK: - Suspend and resume

    func suspendDelivery(completion: @escaping (Error?) -> Void) {
        let completion = UncheckedSendable(completion)
        guard preflight(.suspend, completion: { completion.value($0) }) != nil else { return }
        setBasalDeliveryState(.suspending)
        run(.suspend, automatic: false) { result in completion.value(result.error) }
    }

    func resumeDelivery(completion: @escaping (Error?) -> Void) {
        let completion = UncheckedSendable(completion)
        // Resuming *starts* delivery, so it is gated by the `delivery`
        // feature while suspending is not.
        guard preflight(.resume, completion: { completion.value($0) }) != nil else { return }
        setBasalDeliveryState(.resuming)
        run(.resume, automatic: false) { result in completion.value(result.error) }
    }

    // MARK: - Schedules and limits

    func syncBasalRateSchedule(
        items scheduleItems: [RepeatingScheduleValue<Double>],
        completion: @escaping (Result<BasalRateSchedule, Error>) -> Void
    ) {
        let completion = UncheckedSendable(completion)
        guard let snapshot = preflight(.setBasalProfile, completion: { error in
            completion.value(.failure(error ?? TrioPumpAdapterError.unsupported(.setBasalProfile)))
        }) else { return }

        guard let bounds = snapshot.limits?.basal else {
            completion.value(.failure(TrioPumpAdapterError.noActiveBasalProfile))
            return
        }

        var segments: [BasalSegment] = []
        for item in scheduleItems {
            let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: item.value))
            guard let milliunitsPerHour = DeviceGrid.basalRate(flooring: requested, in: bounds) else {
                completion.value(.failure(TrioPumpAdapterError.belowSupportedMinimum))
                return
            }
            segments.append(BasalSegment(
                startSecs: UInt64(max(0, item.startTime)),
                milliunitsPerHour: milliunitsPerHour
            ))
        }

        let profile = segments
        guard profile.isWellFormedBasalProfile else {
            completion.value(.failure(TrioPumpAdapterError.refused(.outOfLimits)))
            return
        }

        // A pump that holds one slot per hour cannot take a segment starting
        // anywhere else, and says so only after the write. Caught here the
        // user is told which entry is at fault instead of "refused".
        if let offHour = profile.first(where: { $0.startSecs % 3600 != 0 }) {
            Self.hostLog(
                "basal profile not sent: the entry at \(offHour.startSecs) s is not on an hour boundary, "
                    + "and this pump holds one rate per hour"
            )
            completion.value(.failure(TrioPumpAdapterError.refused(.outOfLimits)))
            return
        }

        let timeZone = snapshot.state.timeZone
        Self.hostLog(
            "writing basal profile: "
                + profile.map { "\($0.startSecs)s=\($0.milliunitsPerHour)mU/h" }.joined(separator: ", ")
                + "; device basal bounds min \(bounds.min) max \(bounds.max) "
                + "tiers \(bounds.tiers.map { "from \($0.from) step \($0.step)" }.joined(separator: "/"))"
        )
        run(.setBasalProfile(profile: profile), automatic: false) { [weak self] result in
            guard result.succeeded else {
                Self.hostLog("basal profile refused: \(result)")
                completion.value(.failure(result.error ?? TrioPumpAdapterError.failed(.host)))
                return
            }
            self?.store(basalProfile: profile)
            // The rate written back is the one the pump accepted, not the one
            // that was asked for.
            let items = profile.map {
                RepeatingScheduleValue(
                    startTime: TimeInterval($0.startSecs),
                    value: TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: $0.milliunitsPerHour)
                )
            }
            guard let schedule = BasalRateSchedule(dailyItems: items, timeZone: timeZone) else {
                completion.value(.failure(TrioPumpAdapterError.refused(.outOfLimits)))
                return
            }
            completion.value(.success(schedule))
        }
    }

    func syncDeliveryLimits(
        limits deliveryLimits: DeliveryLimits,
        completion: @escaping (Result<DeliveryLimits, Error>) -> Void
    ) {
        let completion = UncheckedSendable(completion)
        let snapshot = currentSnapshot()

        // A pump that cannot be told its limits is not an error: LoopKit asks
        // for the limits back unchanged.
        guard snapshot.capability.supports(.setDeliveryLimits) else {
            completion.value(.success(deliveryLimits))
            return
        }
        guard snapshot.pairing.isPaired else {
            completion.value(.failure(TrioPumpAdapterError.notPaired))
            return
        }

        let maxBolus = deliveryLimits.maximumBolus.map {
            TrioInsulin.milliunits(
                flooring: TrioInsulin
                    .decimalUnits(fromLoopKit: $0.doubleValue(for: .internationalUnit))
            )
        } ?? 0
        let maxBasal = deliveryLimits.maximumBasalRate.map {
            TrioInsulin.milliunits(
                flooring: TrioInsulin
                    .decimalUnits(fromLoopKit: $0.doubleValue(for: .internationalUnitsPerHour))
            )
        } ?? 0

        run(
            .setDeliveryLimits(maxBolusMilliunits: maxBolus, maxBasalMilliunitsPerHour: maxBasal),
            automatic: false
        ) { result in
            if let error = result.error {
                completion.value(.failure(error))
            } else {
                completion.value(.success(deliveryLimits))
            }
        }
    }

    // MARK: - Status and history

    /// The half of the adapter that works on a build with `delivery` off, and
    /// the half guideline 13 says to pilot first.
    func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        let completion = UncheckedSendable(completion)
        let session = hostSession
        Task { [weak self] in
            guard let self else { return }
            await self.bindPumpAddress()
            await self.refreshPairingState()
            guard self.pumpPairingState.isPaired else {
                let lastSync = self.lastSync
                self.complete { completion.value?(lastSync) }
                return
            }

            // The quick pass: what the loop needs to decide anything at all —
            // therapy state, battery, reservoir. It is one short exchange.
            let statusRun = await session.submit(.status)
            self.applyOutcome(events: statusRun.events)
            guard case let .completed(.status(status)) = statusRun.result else {
                // The pump did not answer. Saying "current as of now" here
                // would tell Loop that a stale therapy state — a suspension
                // the user has since cleared, above all — is this instant's
                // truth, and every delivery would be refused on it.
                Self.hostLog("status did not complete: \(statusRun.result)")
                let lastSync = self.lastSync
                self.complete { completion.value?(lastSync) }
                self.syncHistoryIfIdle(session: session)
                return
            }
            self.apply(pumpStatus: status)
            let now = Date()
            self.store { $0.lastSync = now }
            self.complete { completion.value?(now) }

            await self.syncClockIfDue(session: session, status: statusRun.result)

            // History is a different job on a different timescale: a pump
            // being adopted has a whole record to walk, which takes minutes.
            // Loop is not made to wait on it, and a second request while one
            // is running does not start a second walk.
            self.syncHistoryIfIdle(session: session)
        }
    }

    /// Put the pump's clock to the app's, at most hourly.
    ///
    /// The driver owns the decision: `syncClock` reads the pump's clock, does
    /// nothing when it is already within tolerance, and otherwise waits for a
    /// second boundary before setting it. This only paces the asking, and
    /// reports the drift the status had already shown.
    func syncClockIfDue(session: PumpHostSession, status: CommandResult?) async {
        guard deliveryCapability.supports(.syncClock) else { return }
        let snapshot = currentSnapshot()
        let now = Date()
        if let last = snapshot.state.lastClockSync, now.timeIntervalSince(last) < Self.clockSyncInterval {
            return
        }
        let drift: TimeInterval?
        if case let .completed(.status(pumpStatus)) = status, let local = pumpStatus.clockLocalSeconds {
            let expected = now.timeIntervalSince1970 + Double(snapshot.state.timeZone.secondsFromGMT(for: now))
            drift = Double(local) - expected
        } else {
            drift = nil
        }

        Self.hostLog("clock sync offered, drift \(drift.map { String(format: "%.1f s", $0) } ?? "unknown")")
        let run = await session.submit(.syncClock)
        apply(events: run.events)
        guard case .completed = run.result else {
            Self.hostLog("clock sync did not complete: \(run.result)")
            return
        }
        store { $0.lastClockSync = now }
        if let drift, abs(drift) >= 5 {
            complete { [weak self] in
                guard let self else { return }
                self.delegate?.pumpManager(self, didAdjustPumpClockBy: -drift)
            }
        }
    }

    /// Read history and report what it found, unless that is already running.
    func syncHistoryIfIdle(session: PumpHostSession) {
        guard deliveryCapability.supports(.readHistory) else { return }
        let started: Bool = lock.withLock {
            guard historyTask == nil else { return false }
            historyTask = Task { [weak self] in
                Self.hostLog("history sync started")
                await self?.syncHistory(session: session)
                Self.hostLog("history sync finished")
                self?.lock.withLock { self?.historyTask = nil }
            }
            return true
        }
        guard started else { return }
    }

    /// Read the pump's event log right through, for the pump log alone.
    ///
    /// The routine walk stops at the cursor, so a record the cursor has
    /// already passed is never read again. The pump's own daily totals sit
    /// there — one per day, written at the day's end — and they are the only
    /// figure independent of this adapter for how much insulin actually left
    /// the pump. This pass asks for the log from its beginning and does
    /// nothing with it but write the totals down: no event reaches Trio, no
    /// dose is matched, the cursor does not move.
    ///
    /// Asked for, never automatic: it is a long read — thousands of
    /// exchanges, minutes of them — and it holds the command queue while it
    /// runs, so delivery waits behind it.
    ///
    /// - Returns: a sentence for the screen.
    public func scanPumpLog() async -> String {
        guard deliveryCapability.supports(.readHistory) else {
            return String(localized: "This pump does not serve its log.")
        }
        let mine: Bool = lock.withLock {
            guard !logScanRunning else { return false }
            logScanRunning = true
            return true
        }
        guard mine else { return String(localized: "Already syncing.") }
        defer { lock.withLock { logScanRunning = false } }

        let run = await session.submit(.readHistory(after: 0, limit: Self.logScanRecords))
        guard case let .completed(.history(entries, _)) = run.result else {
            Self.hostLog("pump log scan did not complete: \(run.result)")
            return String(localized: "The pump did not answer.")
        }
        var totals = 0
        for entry in entries {
            guard case let .dailyTotal(day, milliunits) = entry.event else { continue }
            totals += 1
            Self.hostLog(
                "pump daily total: \(TrioInsulin.decimalUnits(milliunits: milliunits)) U "
                    + "for pump-day \(day), recorded \(HistoryMapping.date(ofEntry: entry))"
            )
        }
        Self.hostLog("pump log scan: \(entries.count) records read, \(totals) daily totals found")
        return String(localized: "\(entries.count) records, \(totals) daily totals")
    }

    private func syncHistory(session: PumpHostSession) async {
        // Unbounded once there is a cursor. The pump serves its record
        // newest-first and the driver stops on the record the cursor names,
        // so an unbounded read is exactly "everything since last time" — no
        // window to fall out of, and no gap to detect.
        //
        // A bounded read cannot be made safe here. It returns the newest N,
        // and the cursor is then set to the newest of those: everything
        // between the old cursor and the page's oldest record is stepped
        // over and never offered again.
        //
        // The first sync is the one case with no cursor to stop at, so the
        // walk would be the pump's whole record — minutes of it, every time,
        // for records older than `doseRecordStart` that are no business of
        // Trio's. That one is bounded.
        let cursor = currentSnapshot().state.lastHistorySequence
        let history = await readHistory(session: session, limit: cursor > 0 ? nil : Self.firstSyncRecords)

        // One batch, carrying the whole of pending delivery: the history just
        // read, plus the dose this adapter has in flight — either still
        // mutable, or closed by a record of it in that history.
        var events = history.events
        // Re-asserted in the batch that replaces pending events, or the row
        // standing for the temp basal now running would be deleted by it.
        if let temp = currentSnapshot().state.runningTempBasal(at: Date()),
           let event = tempBasalEvent(for: temp)
        {
            events.append(event)
        }
        let unaccounted: TrioPumpManagerState.CommandedDose?
        if let finalized = history.finalizedInFlight {
            events.append(finalized.event)
            unaccounted = nil
        } else if let dose = currentSnapshot().state.inFlightDose {
            events.append(pendingEvent(for: dose))
            unaccounted = dose
        } else {
            unaccounted = nil
        }

        let now = Date()
        // Published on every sync, with no new doses as readily as with them:
        // the advancing date is how Loop learns delivery is accounted for up
        // to this instant. It advances here and nowhere else, because only a
        // history read can account for anything.
        let reconciliation = reconciliationDate(at: now, unaccounted: unaccounted)
        let error = await deliver(
            events: events,
            lastReconciliation: reconciliation,
            replacePendingEvents: true
        )
        store {
            // A record of what this adapter commanded is only worth keeping
            // while pump history can still be read against it.
            $0.commandedDoses.removeAll { dose in
                dose.finishedDate.map { now.timeIntervalSince($0) > Self.doseRecordRetention } ?? false
            }
            if $0.doseRecordStart == nil { $0.doseRecordStart = now }
            guard error == nil else { return }
            $0.lastReconciliation = reconciliation
            if let highest = history.highestSequence {
                $0.lastHistorySequence = max($0.lastHistorySequence, highest)
            }
            // Closed by the pump's own record of it, under the identity it
            // was opened with, with the pump's own milliunits.
            if let finalized = history.finalizedInFlight,
               let index = $0.commandedDoses.firstIndex(where: { $0.identifier == finalized.identifier })
            {
                $0.commandedDoses[index].deliveredMilliunits = finalized.deliveredMilliunits
                $0.commandedDoses[index].finishedDate = finalized.endDate
            }
        }
    }
}
