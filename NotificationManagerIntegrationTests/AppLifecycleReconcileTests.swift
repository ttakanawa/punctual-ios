import Foundation
import NotificationManagerApplication
import NotificationManagerDomain
import Testing
@preconcurrency import UserNotifications

@testable import NotificationManager

@Suite("App lifecycle reconciliation")
struct AppLifecycleReconcileTests {
    @MainActor
    @Test func launchAndForegroundRefreshCurrentStateBeforeReconcile() async {
        let trace = LifecycleTraceRecorder()
        let coordinator = makeCoordinator(trace: trace)

        await coordinator.handle(.launch)
        await coordinator.handle(.foreground)

        #expect(
            await trace.events == [
                .deviceStateRefreshed,
                .modelSnapshotRefreshed,
                .reconcile(.foreground),
                .deviceStateRefreshed,
                .modelSnapshotRefreshed,
                .reconcile(.foreground)
            ])
    }

    @MainActor
    @Test func backgroundInvalidatesASuspendedForegroundBeforeItCanReconcile() async {
        let gate = FirstLifecycleDeviceRefreshGate()
        let trace = LifecycleTraceRecorder()
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await trace.record(.reconcile(reason))
            },
            requestForegroundReconcile: { _ in
                await trace.record(.reconcile(.foreground))
            },
            enterBackground: { _ in
                await trace.record(.backgroundEntered)
            },
            refreshDeviceState: {
                await gate.refresh()
            },
            refreshModelSnapshot: {
                await trace.record(.modelSnapshotRefreshed)
            }
        )
        let foreground = Task { @MainActor in
            await coordinator.handle(.foreground)
        }
        await gate.waitForCallCount(1)

        await coordinator.handle(.background)
        await gate.releaseFirstRefresh()
        await foreground.value

        #expect(await trace.events == [.backgroundEntered])
    }

    @MainActor
    @Test func backgroundInvalidatesForegroundWaitingAtWorkerIngress() async {
        let ingressGate = LifecycleForegroundIngressGate()
        let snapshotLoader = LifecycleCountingSnapshotLoader()
        let stateStore = DeviceSchedulingStateStore()
        let worker = makeEmptyWorker(
            snapshotLoader: snapshotLoader,
            stateStore: stateStore
        )
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await worker.requestReconcile(reason)
            },
            requestForegroundReconcile: { permit in
                await ingressGate.wait()
                await worker.requestForegroundReconcile(ifValid: permit)
            },
            enterBackground: { permit in
                await worker.enterBackground(ifValid: permit)
            }
        )
        let foreground = Task { @MainActor in
            await coordinator.handle(.foreground)
        }
        await ingressGate.waitUntilEntered()

        await coordinator.handle(.background)
        await ingressGate.release()
        await foreground.value
        await worker.waitUntilIdle()

        #expect(await snapshotLoader.callCount == 0)
        #expect(await stateStore.snapshot().reconcileInProgressOrQueued == false)
        #expect(
            await worker.timerState()
                == NotificationReconcileTimerState(
                    retryScheduled: false,
                    foregroundReplenishmentScheduled: false,
                    retryAttempt: 0
                ))
    }

    @MainActor
    @Test func newerForegroundEpochInvalidatesOlderRequestWaitingAtWorkerIngress() async {
        let firstIngressGate = LifecycleForegroundIngressGate()
        let snapshotLoader = LifecycleCountingSnapshotLoader()
        let worker = makeEmptyWorker(
            snapshotLoader: snapshotLoader,
            stateStore: DeviceSchedulingStateStore()
        )
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await worker.requestReconcile(reason)
            },
            requestForegroundReconcile: { permit in
                await firstIngressGate.wait()
                await worker.requestForegroundReconcile(ifValid: permit)
            },
            enterBackground: { permit in
                await worker.enterBackground(ifValid: permit)
            }
        )
        let olderForeground = Task { @MainActor in
            await coordinator.handle(.foreground)
        }
        await firstIngressGate.waitUntilEntered()

        await coordinator.handle(.foreground)
        await firstIngressGate.release()
        await olderForeground.value
        await worker.waitUntilIdle()

        #expect(await snapshotLoader.callCount == 1)
    }

    @MainActor
    @Test(arguments: [
        AppLifecycleTrigger.background,
        .backgroundRefresh
    ])
    func newerForegroundMakesOlderBackgroundWorkerIngressANoop(
        trigger: AppLifecycleTrigger
    ) async {
        let backgroundIngressGate = LifecycleBackgroundIngressGate()
        let worker = makeFailingWorker()
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await worker.requestReconcile(reason)
            },
            requestForegroundReconcile: { permit in
                await worker.requestForegroundReconcile(ifValid: permit)
            },
            enterBackground: { permit in
                await backgroundIngressGate.wait()
                await worker.enterBackground(ifValid: permit)
            }
        )
        await coordinator.handle(.foreground)
        await worker.waitUntilIdle()
        let olderBackground = Task { @MainActor in
            await coordinator.handle(trigger)
        }
        await backgroundIngressGate.waitUntilEntered()

        await coordinator.handle(.foreground)
        await worker.waitUntilIdle()
        #expect((await worker.timerState()).retryScheduled)

        await backgroundIngressGate.release()
        await olderBackground.value

        #expect((await worker.timerState()).retryScheduled)
        await worker.enterBackground()
    }

    @MainActor
    @Test(arguments: [
        AppLifecycleTrigger.background,
        .backgroundRefresh
    ])
    func validBackgroundBeforeNewerForegroundLeavesForegroundLatest(
        trigger: AppLifecycleTrigger
    ) async {
        let worker = makeFailingWorker()
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await worker.requestReconcile(reason)
            },
            requestForegroundReconcile: { permit in
                await worker.requestForegroundReconcile(ifValid: permit)
            },
            enterBackground: { permit in
                await worker.enterBackground(ifValid: permit)
            }
        )
        await coordinator.handle(.foreground)
        await worker.waitUntilIdle()

        await coordinator.handle(trigger)
        await worker.waitUntilIdle()
        #expect(!(await worker.timerState()).retryScheduled)

        await coordinator.handle(.foreground)
        await worker.waitUntilIdle()

        #expect((await worker.timerState()).retryScheduled)
        await worker.enterBackground()
    }

    @MainActor
    @Test(arguments: [
        AppLifecycleTrigger.notificationPresentationCompleted,
        .notificationResponseCompleted
    ])
    func backgroundInvalidatesNotificationCompletionWaitingAtWorkerIngress(
        trigger: AppLifecycleTrigger
    ) async {
        let secondIngressGate = LifecycleForegroundIngressGate(blockedCall: 2)
        let snapshotLoader = LifecycleCountingSnapshotLoader()
        let worker = makeEmptyWorker(
            snapshotLoader: snapshotLoader,
            stateStore: DeviceSchedulingStateStore()
        )
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await worker.requestReconcile(reason)
            },
            requestForegroundReconcile: { permit in
                await secondIngressGate.wait()
                await worker.requestForegroundReconcile(ifValid: permit)
            },
            enterBackground: { permit in
                await worker.enterBackground(ifValid: permit)
            }
        )
        await coordinator.handle(.foreground)
        await worker.waitUntilIdle()
        let completion = Task { @MainActor in
            await coordinator.handle(trigger)
        }
        await secondIngressGate.waitUntilEntered()

        await coordinator.handle(.background)
        await secondIngressGate.release()
        await completion.value
        await worker.waitUntilIdle()

        #expect(await snapshotLoader.callCount == 1)
        #expect(!(await worker.timerState()).retryScheduled)
        #expect(!(await worker.timerState()).foregroundReplenishmentScheduled)
    }

    @MainActor
    @Test func notificationCompletionsOnlyReconcileWhileSceneIsForeground() async {
        let trace = LifecycleTraceRecorder()
        let coordinator = makeCoordinator(trace: trace)

        await coordinator.handle(.launch)
        await coordinator.handle(.notificationPresentationCompleted)
        await coordinator.handle(.background)
        await coordinator.handle(.notificationPresentationCompleted)
        await coordinator.handle(.notificationResponseCompleted)
        await coordinator.backgroundRefresh()
        await coordinator.handle(.notificationResponseCompleted)
        await coordinator.handle(.foreground)
        await coordinator.handle(.notificationResponseCompleted)

        #expect(
            await trace.reconcileReasons == [
                .foreground,
                .foreground,
                .modelChanged,
                .foreground,
                .foreground
            ])
    }

    @MainActor
    @Test func launchRunsBeforeDelayedStateObservationSoBackgroundStaysLatest() async {
        let observerGate = LifecycleObserverStartGate()
        let trace = LifecycleTraceRecorder()
        let coordinator = makeCoordinator(trace: trace)
        let startup = Task { @MainActor in
            await AppEnvironmentStartSequence.run(
                startSchedulingStateObservation: {
                    await observerGate.start()
                },
                handleLaunch: {
                    await coordinator.handle(.launch)
                }
            )
        }

        await observerGate.waitUntilStarted()
        await coordinator.handle(.background)
        await observerGate.release()
        await startup.value

        #expect(
            await trace.events == [
                .deviceStateRefreshed,
                .modelSnapshotRefreshed,
                .reconcile(.foreground),
                .backgroundEntered
            ])
    }

    @MainActor
    @Test func newerForegroundInvalidatesAnOlderSuspendedForeground() async {
        let gate = FirstLifecycleDeviceRefreshGate()
        let trace = LifecycleTraceRecorder()
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            requestReconcile: { reason in
                await trace.record(.reconcile(reason))
            },
            requestForegroundReconcile: { _ in
                await trace.record(.reconcile(.foreground))
            },
            enterBackground: { _ in },
            refreshDeviceState: {
                await gate.refresh()
            },
            refreshModelSnapshot: {
                await trace.record(.modelSnapshotRefreshed)
            }
        )
        let older = Task { @MainActor in
            await coordinator.handle(.foreground)
        }
        await gate.waitForCallCount(1)

        await coordinator.handle(.foreground)
        await gate.waitForCallCount(2)
        await gate.releaseFirstRefresh()
        await older.value

        #expect(
            await trace.events == [
                .modelSnapshotRefreshed,
                .reconcile(.foreground)
            ])
    }

    @MainActor
    @Test func everyStateChangingTriggerInvalidatesEligibilityBeforeRefresh() async {
        let reminderID = UUID(
            uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )!
        for trigger in [
            AppLifecycleTrigger.modelSnapshotChanged,
            .significantTimeChanged,
            .timeZoneChanged,
            .localeChanged,
            .authorizationOrPreferenceChanged,
            .backgroundRefresh
        ] {
            let index = ForegroundEligibilityIndexStore()
            index.publish(eligibleReminderIDs: [reminderID])
            let observed = EligibilityObservationRecorder()
            let coordinator = AppLifecycleCoordinator(
                eligibilityIndexStore: index,
                requestReconcile: { _ in },
                requestForegroundReconcile: { _ in },
                enterBackground: { _ in },
                refreshDeviceState: {},
                refreshModelSnapshot: {
                    await observed.record(index.snapshot())
                }
            )

            await coordinator.handle(trigger)

            #expect(await observed.snapshots.count == 1)
            #expect(await observed.snapshots.first?.isStale == true)
        }
    }

    @MainActor
    @Test func triggersMapToExistingWorkerReasonsAndBackgroundCancellation() async {
        let trace = LifecycleTraceRecorder()
        let coordinator = makeCoordinator(trace: trace)

        await coordinator.handle(.foreground)
        await coordinator.handle(.notificationPresentationCompleted)
        await coordinator.handle(.notificationResponseCompleted)
        await coordinator.handle(.modelSnapshotChanged)
        await coordinator.handle(.significantTimeChanged)
        await coordinator.handle(.timeZoneChanged)
        await coordinator.handle(.localeChanged)
        await coordinator.handle(.authorizationOrPreferenceChanged)
        await coordinator.handle(.background)
        await coordinator.backgroundRefresh()

        #expect(
            await trace.reconcileReasons == [
                .foreground,
                .foreground,
                .foreground,
                .modelChanged,
                .modelChanged,
                .modelChanged,
                .modelChanged,
                .deviceSettingsChanged,
                .modelChanged
            ])
        #expect(await trace.backgroundEntryCount == 2)
        #expect(
            await trace.events.suffix(3) == [
                .backgroundEntered,
                .modelSnapshotRefreshed,
                .reconcile(.modelChanged)
            ])
    }

    @MainActor
    @Test func systemAndModelImportNotificationsUseTheSameCoordinatorBoundary() async {
        let center = NotificationCenter()
        let names = AppLifecycleNotificationNames(
            significantTimeChanged: Notification.Name("test.significant-time"),
            timeZoneChanged: Notification.Name("test.time-zone"),
            localeChanged: Notification.Name("test.locale"),
            modelImported: Notification.Name("test.model-import")
        )
        let trace = LifecycleTraceRecorder()
        let coordinator = makeCoordinator(
            trace: trace,
            notificationCenter: center,
            notificationNames: names
        )
        coordinator.startObservingSystemChanges()

        center.post(name: names.significantTimeChanged, object: nil)
        center.post(name: names.timeZoneChanged, object: nil)
        center.post(name: names.localeChanged, object: nil)
        center.post(name: names.modelImported, object: nil)
        await trace.waitForReconcileCount(4)

        #expect(
            await trace.reconcileReasons == [
                .modelChanged,
                .modelChanged,
                .modelChanged,
                .modelChanged
            ])

        coordinator.stopObservingSystemChanges()
        center.post(name: names.modelImported, object: nil)
        await Task.yield()
        #expect(await trace.reconcileReasons.count == 4)
    }

    @MainActor
    @Test func remoteChangeStalesEligibilityWithoutWaitingForTheMainActor() async {
        let center = NotificationCenter()
        let names = AppLifecycleNotificationNames(
            significantTimeChanged: Notification.Name("test.immediate-significant-time"),
            timeZoneChanged: Notification.Name("test.immediate-time-zone"),
            localeChanged: Notification.Name("test.immediate-locale"),
            modelImported: Notification.Name("test.immediate-model-import")
        )
        let reminderID = UUID(
            uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )!
        let index = ForegroundEligibilityIndexStore()
        index.publish(eligibleReminderIDs: [reminderID])
        let coordinator = AppLifecycleCoordinator(
            eligibilityIndexStore: index,
            notificationCenter: center,
            notificationNames: names,
            requestReconcile: { _ in },
            requestForegroundReconcile: { _ in },
            enterBackground: { _ in }
        )
        coordinator.startObservingSystemChanges()

        let posted = DispatchSemaphore(value: 0)
        let beginPosting = DispatchSemaphore(value: 0)
        let name = names.modelImported
        await withCheckedContinuation { ready in
            Thread.detachNewThread {
                ready.resume()
                beginPosting.wait()
                center.post(name: name, object: nil)
                posted.signal()
            }
        }
        beginPosting.signal()
        withExtendedLifetime(coordinator) {
            #expect(posted.wait(timeout: .now() + 10) == .success)
        }
        #expect(index.snapshot().isStale)
        coordinator.stopObservingSystemChanges()
    }

    @MainActor
    @Test func latestSchedulingStateEventuallyRefreshesThePresentationProjection() async {
        let stateStore = DeviceSchedulingStateStore()
        let recorder = SchedulingPresentationRecorder()
        let observer = SchedulingStatePresentationObserver(
            stateStore: stateStore,
            refreshPresentation: { snapshot in
                await recorder.record(snapshot)
            }
        )

        await observer.start()
        await recorder.waitForCount(1)
        await stateStore.setReconcileInProgressOrQueued(true, revision: 1)
        await stateStore.publishFailure(.inventory)
        await stateStore.setReconcileInProgressOrQueued(false, revision: 2)
        await recorder.waitForFinalFailureState()
        observer.stop()

        let snapshots = await recorder.snapshots
        #expect(snapshots.first?.generation == 0)
        #expect(snapshots.last?.generation == 1)
        #expect(snapshots.last?.reconcileInProgressOrQueued == false)
        #expect(snapshots.last?.globalFailure == .inventory)
    }

    @Test func newerIdleStateRejectsDelayedOlderBusyState() async {
        let stateStore = DeviceSchedulingStateStore()
        let olderBusyGate = LifecycleStateWriteGate()
        let olderBusy = Task {
            await olderBusyGate.wait()
            await stateStore.setReconcileInProgressOrQueued(true, revision: 1)
        }
        await olderBusyGate.waitUntilEntered()

        await stateStore.setReconcileInProgressOrQueued(false, revision: 2)
        await olderBusyGate.release()
        await olderBusy.value

        #expect(await stateStore.snapshot().reconcileInProgressOrQueued == false)
    }

    @MainActor
    @Test func modelImportObserverSignalsInitialAndEachChangedFingerprintOnce() async {
        let recorder = ModelImportRecorder()
        let observer = ModelImportChangeObserver<Int> {
            await recorder.recordImport()
        }

        await observer.observe(1)
        await observer.observe(1)
        #expect(await recorder.count == 1)

        await observer.observe(2)
        await observer.observe(3)

        #expect(await recorder.count == 3)
    }

    @MainActor
    @Test func newerPresentationRefreshWinsAndRebuildsTheSavedForm() async {
        let reminderID = UUID(
            uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )!
        let gate = PresentationSnapshotGate<String>()
        let recorder = PresentationProjectionRecorder(reminderID: reminderID)
        recorder.router.register(
            form: lifecycleFormModel(
                reminderID: reminderID,
                title: "Unsaved draft"
            ))

        // A successful save removes the detached editor before its refresh begins.
        recorder.router.reminderFormWasSaved(reminderID)
        #expect(recorder.router.formModel(for: reminderID) == nil)

        let coordinator = LatestPresentationRefreshCoordinator<String, Int>(
            loadSnapshot: {
                await gate.load()
            },
            publish: { snapshot, state in
                recorder.publish(snapshot: snapshot, state: state)
            }
        )
        let saveHookRefresh = Task { @MainActor in
            await coordinator.refresh(state: 1)
        }
        await gate.waitForPendingCount(1)
        let newerStateRefresh = Task { @MainActor in
            await coordinator.refresh(state: 2)
        }
        await gate.waitForPendingCount(2)

        await gate.resolve(attempt: 1, value: "Saved current value")
        _ = await newerStateRefresh.value
        #expect(
            recorder.projections == [
                PresentationProjection(snapshot: "Saved current value", state: 2)
            ])
        #expect(recorder.router.formModel(for: reminderID)?.title == "Saved current value")

        await gate.resolve(attempt: 0, value: "Stale pre-import value")
        _ = await saveHookRefresh.value

        #expect(
            recorder.projections == [
                PresentationProjection(snapshot: "Saved current value", state: 2)
            ])
        #expect(recorder.router.formModel(for: reminderID)?.title == "Saved current value")
    }

    @MainActor
    @Test func repeatingProjectionUsesAuthoritativeOSFireAndFoundationPreview() throws {
        let reminderID = UUID(
            uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )!
        let components = RepeatingTriggerComponents(
            timeZoneIdentifier: "America/New_York",
            hour: 9,
            minute: 30,
            second: 0
        )
        let identifier = try NotificationIdentifierCodec().repeatingIdentifier(
            reminderID: reminderID,
            components: components
        )
        let authoritative = Date(timeIntervalSince1970: 2_230_000_000)
        let preview = Date(timeIntervalSince1970: 2_229_996_400)
        let physical = PhysicalNotificationPresentation(
            alertInstant: preview,
            reasons: [
                PhysicalNotificationReasonPresentation(
                    role: .primary,
                    kind: .main,
                    baseOccurrenceInstant: preview
                )
            ],
            sourceTime: preview,
            deviceLocalTime: preview
        )
        let state = DeviceSchedulingStateSnapshot(
            generation: 1,
            reconcileInProgressOrQueued: false,
            globalFailure: nil,
            deviceNotificationsEnabled: true,
            authorization: NotificationAuthorizationSnapshot(
                state: .allowed,
                diagnostic: nil
            ),
            outcomes: [:],
            scheduledThrough: [:],
            materializedKinds: [identifier: .repeating],
            nextTriggerDates: [identifier: authoritative],
            pendingOrAddedIdentifiers: [identifier]
        )

        let projected = ReminderNextPresentationProjector.project(
            reminderID: reminderID,
            foundationNotifications: [physical],
            state: state
        )

        #expect(
            projected
                == .directOSFire(
                    authoritative: authoritative,
                    foundationPreview: preview
                ))
    }

    @Test func workerPublishesAuthoritativeNextOSFireIntoPresentationState() async throws {
        let reminderID = UUID(
            uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )!
        let components = RepeatingTriggerComponents(
            timeZoneIdentifier: "America/New_York",
            hour: 9,
            minute: 30,
            second: 0
        )
        let identifier = try NotificationIdentifierCodec().repeatingIdentifier(
            reminderID: reminderID,
            components: components
        )
        let groupID = AlertGroupID(
            reminderID: reminderID,
            baseOccurrenceInstant: Date(timeIntervalSince1970: 2_229_996_400)
        )
        let request = LogicalNotificationRequest(
            identifier: identifier,
            reminderID: reminderID,
            payload: .repeating(
                components: components,
                contributors: [
                    RepeatingTriggerContributor(
                        kind: .main,
                        sourceComponents: components
                    )
                ]
            ),
            contributingGroupIDs: [groupID]
        )
        let reminder = ReminderSnapshot(
            id: reminderID,
            title: "Direct",
            notes: nil,
            urlString: nil,
            enabled: true,
            schedule: .corrupt(originalData: Data([0xff])),
            tagIDs: [],
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
        let stateStore = DeviceSchedulingStateStore()
        let authoritative = Date(timeIntervalSince1970: 2_230_000_000)
        let worker = NotificationReconcileWorker(
            snapshotLoader: LifecycleSnapshotLoader(
                snapshot: CompleteReminderSnapshot(
                    reminders: [reminder],
                    tags: []
                )),
            preferenceStore: LifecyclePreferenceStore(),
            authorizationProvider: LifecycleAuthorizationProvider(),
            notificationCenter: LifecycleNotificationCenter(),
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            stateStore: stateStore,
            planner: LifecycleNotificationPlanner(
                plan: LogicalPlan(
                    requests: [request],
                    outcomes: [groupID: .scheduled],
                    selectedGroupIDs: [groupID],
                    scheduledThrough: [:],
                    reminderStatuses: [:]
                )),
            materializer: LifecycleNotificationMaterializer(),
            clock: NotificationReconcileClock(
                now: { Date(timeIntervalSince1970: 2_200_000_000) },
                sleep: { _ in }
            ),
            retryDelays: [],
            triggerInspector: { _ in
                NotificationTriggerInspection(
                    repeats: true,
                    nextTriggerDate: authoritative
                )
            }
        )

        await worker.requestReconcile(.foreground)
        await worker.waitUntilIdle()

        let state = await stateStore.snapshot()
        #expect(state.materializedKinds[identifier] == .repeating)
        #expect(state.nextTriggerDates == [identifier: authoritative])
        #expect(state.pendingOrAddedIdentifiers == [identifier])
    }

    @MainActor
    private func makeCoordinator(
        trace: LifecycleTraceRecorder,
        notificationCenter: NotificationCenter = NotificationCenter(),
        notificationNames: AppLifecycleNotificationNames = .system
    ) -> AppLifecycleCoordinator {
        AppLifecycleCoordinator(
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            notificationCenter: notificationCenter,
            notificationNames: notificationNames,
            requestReconcile: { reason in
                await trace.record(.reconcile(reason))
            },
            requestForegroundReconcile: { _ in
                await trace.record(.reconcile(.foreground))
            },
            enterBackground: { _ in
                await trace.record(.backgroundEntered)
            },
            refreshDeviceState: {
                await trace.record(.deviceStateRefreshed)
            },
            refreshModelSnapshot: {
                await trace.record(.modelSnapshotRefreshed)
            }
        )
    }

    private func makeEmptyWorker(
        snapshotLoader: any CompleteSchedulingSnapshotLoading,
        stateStore: DeviceSchedulingStateStore
    ) -> NotificationReconcileWorker {
        NotificationReconcileWorker(
            snapshotLoader: snapshotLoader,
            preferenceStore: LifecyclePreferenceStore(),
            authorizationProvider: LifecycleAuthorizationProvider(),
            notificationCenter: LifecycleNotificationCenter(),
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            stateStore: stateStore,
            planner: LifecycleNotificationPlanner(
                plan: LogicalPlan(
                    requests: [],
                    outcomes: [:],
                    selectedGroupIDs: [],
                    scheduledThrough: [:],
                    reminderStatuses: [:]
                )),
            retryDelays: []
        )
    }

    private func makeFailingWorker() -> NotificationReconcileWorker {
        NotificationReconcileWorker(
            snapshotLoader: LifecycleFailingSnapshotLoader(),
            preferenceStore: LifecyclePreferenceStore(),
            authorizationProvider: LifecycleAuthorizationProvider(),
            notificationCenter: LifecycleNotificationCenter(),
            eligibilityIndexStore: ForegroundEligibilityIndexStore(),
            stateStore: DeviceSchedulingStateStore(),
            clock: NotificationReconcileClock(
                now: { Date(timeIntervalSince1970: 2_200_000_000) },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
            ),
            retryDelays: [1]
        )
    }

    @MainActor
    private func lifecycleFormModel(
        reminderID: UUID,
        title: String
    ) -> ReminderFormModel {
        let model = ReminderFormModel(
            newReminderID: reminderID,
            now: Date(timeIntervalSince1970: 1),
            actions: ReminderFormActions(
                save: { draft, _, _ in .saved(draft.id) },
                delete: { _ in }
            )
        )
        model.title = title
        return model
    }
}

private enum LifecycleTraceEvent: Sendable, Equatable {
    case deviceStateRefreshed
    case modelSnapshotRefreshed
    case backgroundEntered
    case reconcile(ReconcileReason)
}

private actor LifecycleTraceRecorder {
    private(set) var events: [LifecycleTraceEvent] = []

    var reconcileReasons: [ReconcileReason] {
        events.compactMap { event in
            guard case .reconcile(let reason) = event else { return nil }
            return reason
        }
    }

    var backgroundEntryCount: Int {
        events.filter { $0 == .backgroundEntered }.count
    }

    func record(_ event: LifecycleTraceEvent) {
        events.append(event)
    }

    func waitForReconcileCount(_ count: Int) async {
        while reconcileReasons.count < count {
            await Task.yield()
        }
    }
}

private actor EligibilityObservationRecorder {
    private(set) var snapshots: [ForegroundEligibilityIndex] = []

    func record(_ snapshot: ForegroundEligibilityIndex) {
        snapshots.append(snapshot)
    }
}

private actor FirstLifecycleDeviceRefreshGate {
    private var callCount = 0
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var firstRelease: CheckedContinuation<Void, Never>?

    func refresh() async {
        callCount += 1
        let ready = callWaiters.filter { callCount >= $0.0 }
        callWaiters.removeAll { callCount >= $0.0 }
        for waiter in ready {
            waiter.1.resume()
        }
        guard callCount == 1 else { return }
        await withCheckedContinuation { continuation in
            firstRelease = continuation
        }
    }

    func waitForCallCount(_ count: Int) async {
        guard callCount < count else { return }
        await withCheckedContinuation { continuation in
            callWaiters.append((count, continuation))
        }
    }

    func releaseFirstRefresh() {
        firstRelease?.resume()
        firstRelease = nil
    }
}

private actor LifecycleForegroundIngressGate {
    private let blockedCall: Int
    private var callCount = 0
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(blockedCall: Int = 1) {
        precondition(blockedCall > 0)
        self.blockedCall = blockedCall
    }

    func wait() async {
        callCount += 1
        guard callCount == blockedCall else { return }
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor LifecycleBackgroundIngressGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor LifecycleStateWriteGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor LifecycleObserverStartGate {
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func start() async {
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor SchedulingPresentationRecorder {
    private(set) var snapshots: [DeviceSchedulingStateSnapshot] = []

    func record(_ snapshot: DeviceSchedulingStateSnapshot) {
        snapshots.append(snapshot)
    }

    func waitForCount(_ count: Int) async {
        while snapshots.count < count {
            await Task.yield()
        }
    }

    func waitForFinalFailureState() async {
        while snapshots.last?.generation != 1
            || snapshots.last?.reconcileInProgressOrQueued != false
            || snapshots.last?.globalFailure != .inventory
        {
            await Task.yield()
        }
    }
}

private actor ModelImportRecorder {
    private(set) var count = 0

    func recordImport() {
        count += 1
    }
}

private struct PresentationProjection: Sendable, Equatable {
    let snapshot: String
    let state: Int
}

@MainActor
private final class PresentationProjectionRecorder {
    let router: AppRouter
    private(set) var projections: [PresentationProjection] = []

    private let reminderID: UUID

    init(reminderID: UUID) {
        self.reminderID = reminderID
        router = AppRouter(
            actions: ReminderActionCoordinator(
                handlers: ReminderActionHandlers(
                    setEnabled: { command in .saved(command.reminderID) },
                    delete: { _ in }
                )
            ))
    }

    func publish(snapshot: String, state: Int) {
        projections.append(PresentationProjection(snapshot: snapshot, state: state))
        let form = ReminderFormModel(
            newReminderID: reminderID,
            now: Date(timeIntervalSince1970: 1),
            actions: ReminderFormActions(
                save: { draft, _, _ in .saved(draft.id) },
                delete: { _ in }
            )
        )
        form.title = snapshot
        router.registerFormIfAbsent(form)
    }
}

private actor PresentationSnapshotGate<Value: Sendable> {
    private var nextAttempt = 0
    private var pending: [Int: CheckedContinuation<Value, Never>] = [:]

    func load() async -> Value {
        let attempt = nextAttempt
        nextAttempt += 1
        return await withCheckedContinuation { continuation in
            pending[attempt] = continuation
        }
    }

    func waitForPendingCount(_ count: Int) async {
        while pending.count < count {
            await Task.yield()
        }
    }

    func resolve(attempt: Int, value: Value) {
        pending.removeValue(forKey: attempt)?.resume(returning: value)
    }
}

private struct LifecycleSnapshotLoader: CompleteSchedulingSnapshotLoading {
    let snapshot: CompleteReminderSnapshot

    func loadCompleteSnapshot() async throws -> CompleteReminderSnapshot {
        snapshot
    }
}

private actor LifecycleCountingSnapshotLoader: CompleteSchedulingSnapshotLoading {
    private(set) var callCount = 0

    func loadCompleteSnapshot() async throws -> CompleteReminderSnapshot {
        callCount += 1
        return CompleteReminderSnapshot(reminders: [], tags: [])
    }
}

private struct LifecycleFailingSnapshotLoader: CompleteSchedulingSnapshotLoading {
    func loadCompleteSnapshot() async throws -> CompleteReminderSnapshot {
        throw CompleteSchedulingSnapshotLoadError.fetch
    }
}

private actor LifecyclePreferenceStore: DeviceNotificationPreferenceStore {
    func isEnabled() -> Bool { true }
    func setEnabled(_ enabled: Bool) {}
}

private struct LifecycleAuthorizationProvider: NotificationAuthorizationProviding {
    func currentAuthorization() async -> NotificationAuthorizationSnapshot {
        NotificationAuthorizationSnapshot(state: .allowed, diagnostic: nil)
    }
}

private final class LifecycleNotificationCenter: NotificationCenterClient,
    @unchecked Sendable
{
    func pendingNotificationInventory() async throws -> [NotificationInventoryItem] { [] }
    func deliveredNotificationInventory() async -> [NotificationInventoryItem] { [] }
    func add(_ request: UNNotificationRequest) async throws {}
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) async {}
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) async {}
}

private struct LifecycleNotificationPlanner: NotificationPlanning {
    let plan: LogicalPlan
    func makePlan(_ input: PlannerInput) throws -> LogicalPlan { plan }
}

private struct LifecycleNotificationMaterializer: NotificationRequestMaterializing {
    func makeRequest(
        _ logical: LogicalNotificationRequest,
        input: MaterializationInput
    ) throws -> UNNotificationRequest {
        UNNotificationRequest(
            identifier: logical.identifier,
            content: UNMutableNotificationContent(),
            trigger: nil
        )
    }
}
