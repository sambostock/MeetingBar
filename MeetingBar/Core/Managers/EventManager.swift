//
//  EventManager.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 12.05.2025.
//  Copyright © 2025 Andrii Leitsius. All rights reserved.
//
import Cocoa
import Combine
import Defaults
import EventKit
import Foundation
import UserNotifications

public enum EventManagerError: Error {
    case eventStoreNotAvailable
    case calendarAccessFailed(Error)
    case eventFetchFailed(Error)
}

private enum FetchOutcome {
    case success([MBCalendar], [MBEvent])
    case failure(Error)
}

@MainActor
public class EventManager: ObservableObject {
    @Published public private(set) var calendars: [MBCalendar] = []
    @Published public private(set) var events: [MBEvent] = []

    /// Timestamp of the last successful refresh. `nil` means we have never
    /// successfully fetched events in this process lifetime.
    @Published public private(set) var lastSuccessfulFetch: Date?

    /// The last refresh error, if the most recent attempt failed. `nil` once a
    /// subsequent attempt succeeds. Drives the menu bar staleness indicator.
    @Published public private(set) var lastFetchError: Error?

    var provider: EventStore
    private let refreshInterval: TimeInterval
    private var cancellables = Set<AnyCancellable>()
    private let refreshSubject = PassthroughSubject<Void, Never>()

    private var storeChangeCancellable: AnyCancellable?

    // MARK: - Initialization

    public init(refreshInterval: TimeInterval = 180) async {
        self.refreshInterval = refreshInterval
        provider = await MainActor.run {
            switch Defaults[.eventStoreProvider] {
            case .macOSEventKit: return EKEventStore.shared
            case .googleCalendar: return GCEventStore.shared
            }
        }
        await configureProvider(Defaults[.eventStoreProvider])
        setupPublishers()
        refreshSubject.send() // initial load
    }

    public func changeEventStoreProvider(_ newProvider: EventStoreProvider, withSignOut: Bool = false) async {
        Defaults[.eventStoreProvider] = newProvider
        Defaults[.selectedCalendarIDs] = []
        // Reset everything tied to the previous provider so the menu doesn't
        // show stale data from a different account/source after the switch.
        calendars = []
        events = []
        lastFetchError = nil
        lastSuccessfulFetch = nil

        if withSignOut {
            await provider.signOut()
        }

        await configureProvider(newProvider)

        // immediately reload everything
        do {
            try await provider.signIn(forcePrompt: false)
            refreshSubject.send()
        } catch {
            NSLog("Error after switching provider: \(error)")
        }
    }

    private func configureProvider(_ providerName: EventStoreProvider) async {
        storeChangeCancellable?.cancel()
        storeChangeCancellable = nil

        switch providerName {
        case .macOSEventKit:
            let store = await MainActor.run { EKEventStore.shared }
            provider = store

            // observe EKEventStoreChanged
            storeChangeCancellable = NotificationCenter.default
                .publisher(for: .EKEventStoreChanged, object: store)
                // we only need the notification to fire; do the actual work in Swift concurrency
                .sink { [weak self] _ in
                    Task {
                        do {
                            try await self?.refreshSources()
                        } catch {
                            NSLog("Failed reloading calendars: \(error)")
                        }
                    }
                }

        case .googleCalendar:
            let store = await MainActor.run { GCEventStore.shared }
            provider = store
        }
    }

    public func refreshSources() async throws {
        await provider.refreshSources()
        refreshSubject.send()
    }

    /// Fetches events for the selected calendars within the specified date range
    private func fetchEvents(fromCalendars: [MBCalendar]) async throws -> [MBEvent] {
        let dateFrom = Calendar.current.startOfDay(for: Date())
        var dateTo: Date

        switch Defaults[.showEventsForPeriod] {
        case .today:
            dateTo = Calendar.current.date(byAdding: .day, value: 1, to: dateFrom)!
        case .today_n_tomorrow:
            dateTo = Calendar.current.date(byAdding: .day, value: 2, to: dateFrom)!
        }

        let selectedCalendars = fromCalendars.filter { Defaults[.selectedCalendarIDs].contains($0.id) }

        let rawEvents: [MBEvent]
        do {
            rawEvents = try await provider.fetchEventsForDateRange(for: selectedCalendars,
                                                                   from: dateFrom,
                                                                   to: dateTo)
        } catch {
            throw EventManagerError.eventFetchFailed(error)
        }

        // Update dismissed events in case the event end date has changed.
        if !Defaults[.dismissedEvents].isEmpty {
            var dismissedEvents: [ProcessedEvent] = []
            for dismissedEvent in Defaults[.dismissedEvents] {
                if let event = rawEvents.first(where: { $0.id == dismissedEvent.id }), event.endDate.timeIntervalSinceNow > 0 {
                    dismissedEvents.append(ProcessedEvent(id: event.id, eventEndDate: event.endDate))
                }
            }
            Defaults[.dismissedEvents] = dismissedEvents
        }
        return rawEvents.filtered().sorted { $0.startDate < $1.startDate }
    }

    private func setupPublishers() {
        // A) Defaults changes as an “empty” trigger
        let defaultsPub = Defaults.publisher(keys:
            .selectedCalendarIDs,
            .showEventsForPeriod,
            .customRegexes,
            .declinedEventsAppereance,
            .showPendingEvents,
            .showTentativeEvents,
            .allDayEvents,
            .nonAllDayEvents, options: []).map { _ in () }.eraseToAnyPublisher()

        // B) Periodic timer trigger
        let timerPub: AnyPublisher<Void, Never>
        if refreshInterval > 0 {
            timerPub = Timer
                .publish(every: refreshInterval, on: .main, in: .common)
                .autoconnect()
                .map { _ in () }
                .eraseToAnyPublisher()
        } else {
            timerPub = Empty().eraseToAnyPublisher()
        }

        // C) Manual trigger
        let manualPub = refreshSubject.eraseToAnyPublisher()

        // D) Merge them all
        let trigger = Publishers.Merge3(defaultsPub, timerPub, manualPub)

        // E) When any fires, fetch calendars & events
        trigger
            .flatMap { [weak self] _ -> AnyPublisher<FetchOutcome, Never> in
                guard let self = self else {
                    return Just(.failure(EventManagerError.eventStoreNotAvailable))
                        .eraseToAnyPublisher()
                }
                return Deferred {
                    Future<FetchOutcome, Never> { promise in
                        Task {
                            do {
                                let cals = try await self.provider.fetchAllCalendars()
                                let evts = try await self.fetchEvents(fromCalendars: cals)
                                promise(.success(.success(cals, evts)))
                            } catch {
                                NSLog("EventManager refresh failed: \(error)")
                                promise(.success(.failure(error)))
                            }
                        }
                    }
                }
                .eraseToAnyPublisher()
            }
            // **important: hop back to the main run-loop before assigning**
            .receive(on: RunLoop.main)
            .sink { [weak self] outcome in
                guard let self = self else { return }
                switch outcome {
                case let .success(cals, evts):
                    // Successful refresh — replace data and clear any stale flag.
                    self.calendars = cals
                    self.events = evts
                    self.lastSuccessfulFetch = Date()
                    self.lastFetchError = nil
                case let .failure(error):
                    // Preserve previous calendars/events so the menu doesn't
                    // go blank on a transient failure (post-wake network blip,
                    // brief Google 5xx, etc.). The staleness flag drives a UI
                    // indicator so users still see something is wrong.
                    //
                    // BUT: if the user just toggled `selectedCalendarIDs` and
                    // the resulting refresh failed, we'd otherwise still show
                    // events from calendars they just unchecked. Filter the
                    // preserved events against the current selection so the
                    // toggle is honored even during the failure window.
                    let stillSelected = Set(Defaults[.selectedCalendarIDs])
                    self.events = self.events.filter { stillSelected.contains($0.calendar.id) }
                    self.lastFetchError = error
                }
            }
            .store(in: &cancellables)
    }

    #if DEBUG
        /// Test-only initializer: inject your own store and skip
        /// the async system-store configuration.
        public init(provider: EventStore,
                    refreshInterval: TimeInterval = 0) {
            self.refreshInterval = refreshInterval
            self.provider = provider
            // no storeChangeCancellable for real notifications
            setupPublishers()
            refreshSubject.send()
        }
    #endif
}
