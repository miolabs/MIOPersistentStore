//
//  MPSBackgroundFetchTests.swift
//
//  Created by MIO Research Labs on 2026.
//

#if APPLE_CORE_DATA

import XCTest
import CoreData
@testable import MIOPersistentStore

// MARK: - Server

private struct ServerDown: Error
{
}

private final class BackgroundFetchServer: NSObject, MIOPersistentStoreDelegate, @unchecked Sendable
{
    private let _lock = NSLock()
    private var _rows = [[String: Any]]()
    private var _fails = false
    private var _main_thread_flags = [Bool]()

    var fails: Bool
    {
        get { _lock.withLock { _fails } }
        set { _lock.withLock { _fails = newValue } }
    }

    var requestCount: Int { _lock.withLock { _main_thread_flags.count } }
    var mainThreadFlags: [Bool] { _lock.withLock { _main_thread_flags } }

    func add(_ name: String)
    {
        _lock.withLock { _rows.append(["classname": "BackgroundProduct", "identifier": UUID().uuidString, "name": name]) }
    }

    fileprivate func answer() throws -> [[String: Any]]
    {
        _lock.withLock { _main_thread_flags.append(Thread.isMainThread) }
        Thread.sleep(forTimeInterval: 0.05)

        if fails { throw ServerDown() }
        return _lock.withLock { _rows }
    }

    func store(store: MIOPersistentStore, fetchRequest: NSFetchRequest<NSManagedObject>, identifier: UUID?) -> MPSRequest?
    {
        return BackgroundFetchServerRequest(fetchRequest: fetchRequest, server: self)
    }

    func store(store: MIOPersistentStore, saveRequest: NSSaveChangesRequest) -> MPSRequest? { nil }
    func store(store: MIOPersistentStore, identifierForObject object: NSManagedObject) -> UUID? { object.value(forKey: "identifier") as? UUID }
    func store(store: MIOPersistentStore, identifierFromItem item: [String: Any], fetchEntityName: String) -> UUID? { (item["identifier"] as? String).flatMap { UUID(uuidString: $0) } }
    func store(store: MIOPersistentStore, versionFromItem item: [String: Any], fetchEntityName: String) -> UInt64 { 1 }
}

private final class BackgroundFetchServerRequest: MPSFetchRequest
{
    let server: BackgroundFetchServer

    init(fetchRequest: NSFetchRequest<NSManagedObject>, server: BackgroundFetchServer)
    {
        self.server = server
        super.init(fetchRequest: fetchRequest)
    }

    override func execute() throws
    {
        resultItems = ["entities": try server.answer(), "relationShipEntities": [Any]()]
    }
}

// MARK: - Live list

private final class LiveListDelegate: NSObject, NSFetchedResultsControllerDelegate
{
    func controllerDidChangeContent(_ controller: NSFetchedResultsController<any NSFetchRequestResult>)
    {
    }
}

// MARK: - Tests

final class MPSBackgroundFetchTests: XCTestCase
{
    private var _server: BackgroundFetchServer!
    private var _store: MIOPersistentStore!
    private var _context: NSManagedObjectContext!
    private let _live_list_delegate = LiveListDelegate()

    override func setUpWithError() throws
    {
        let identifier = NSAttributeDescription()
        identifier.name = "identifier"
        identifier.attributeType = .UUIDAttributeType
        identifier.isOptional = true

        let name = NSAttributeDescription()
        name.name = "name"
        name.attributeType = .stringAttributeType
        name.isOptional = true

        let entity = NSEntityDescription()
        entity.name = "BackgroundProduct"
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        entity.properties = [identifier, name]

        let model = NSManagedObjectModel()
        model.entities = [entity]

        NSPersistentStoreCoordinator.registerStoreClass(MIOPersistentStore.self, forStoreType: MIOPersistentStore.storeType)

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let url = try XCTUnwrap(URL(string: "mock://background-fetch/\(UUID().uuidString)"))

        _server = BackgroundFetchServer()
        _server.add("Cola")
        _server.add("Agua")

        _store = try XCTUnwrap(coordinator.addPersistentStore(ofType: MIOPersistentStore.storeType, configurationName: nil, at: url, options: nil) as? MIOPersistentStore)
        _store.delegate = _server

        _context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        _context.persistentStoreCoordinator = coordinator
    }

    override func tearDown()
    {
        _context = nil
        _store = nil
        _server = nil
    }

    // MARK: - Loading

    func testBackgroundRequestReturnsAtOnceAndLoadsOffTheMainThread() throws
    {
        let results = _results_controller()

        try _wait_for_load {
            try results.performFetch()
            XCTAssertEqual(results.fetchedObjects?.count, 0)
            XCTAssertTrue(_store.isFetching(entityName: "BackgroundProduct"))
        }

        XCTAssertEqual(_server.mainThreadFlags, [false])
        XCTAssertFalse(_store.isFetching(entityName: "BackgroundProduct"))
        XCTAssertEqual(_names(of: results.fetchedObjects ?? []), ["Agua", "Cola"])
    }

    func testRepeatedRequestAnswersWithTheRowsOfTheLastLoad() throws
    {
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        var second_answer = [NSManagedObject]()
        try _wait_for_load { second_answer = try _context.fetch(_background_request()) }

        XCTAssertEqual(_names(of: second_answer), ["Agua", "Cola"])
        XCTAssertEqual(_server.requestCount, 2)
    }

    func testSameRequestWhileLoadingSharesOneServerCall() throws
    {
        try _wait_for_load {
            _ = try _context.fetch(_background_request())
            _ = try _context.fetch(_background_request())
        }

        XCTAssertEqual(_server.requestCount, 1)
    }

    func testMergeMakesNoExtraServerRequest() throws
    {
        let results = _results_controller()
        try _wait_for_load { try results.performFetch() }

        _server.add("Nuevo")
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(_server.requestCount, 2)
        XCTAssertEqual(_names(of: results.fetchedObjects ?? []), ["Agua", "Cola", "Nuevo"])
    }

    func testPlainRequestStaysSynchronous() throws
    {
        let rows = try _context.fetch(NSFetchRequest<NSManagedObject>(entityName: "BackgroundProduct"))

        XCTAssertEqual(_names(of: rows), ["Agua", "Cola"])
        XCTAssertEqual(_server.mainThreadFlags, [true])
        XCTAssertFalse(_store.isFetching(entityName: "BackgroundProduct"))
    }

    // MARK: - Failing and retrying

    func testFailedLoadKeepsItsError() throws
    {
        _server.fails = true
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        XCTAssertTrue(_store.fetchError(entityName: "BackgroundProduct") is ServerDown)
        XCTAssertFalse(_store.isFetching(entityName: "BackgroundProduct"))
        XCTAssertTrue(_context.registeredObjects.isEmpty)
    }

    func testRetryLoadsTheRowsAndClearsTheError() throws
    {
        let results = _results_controller()

        _server.fails = true
        try _wait_for_load { try results.performFetch() }

        _server.fails = false
        try _wait_for_load { _store.retryFailedFetches(entityName: "BackgroundProduct") }

        XCTAssertNil(_store.fetchError(entityName: "BackgroundProduct"))
        XCTAssertEqual(_server.requestCount, 2)
        XCTAssertEqual(_server.mainThreadFlags, [false, false])
        XCTAssertEqual(_names(of: results.fetchedObjects ?? []), ["Agua", "Cola"])
    }

    func testRetryThatFailsKeepsTheError() throws
    {
        _server.fails = true
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        try _wait_for_load { _store.retryFailedFetches(entityName: "BackgroundProduct") }

        XCTAssertTrue(_store.fetchError(entityName: "BackgroundProduct") is ServerDown)
        XCTAssertEqual(_server.requestCount, 2)
    }

    func testRetryWithNothingFailedMakesNoRequest() throws
    {
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        try _wait_for_load { _store.retryFailedFetches(entityName: "BackgroundProduct") }

        XCTAssertEqual(_server.requestCount, 1)
    }

    func testFailedReloadKeepsTheRows() throws
    {
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        _server.fails = true
        var answer = [NSManagedObject]()
        try _wait_for_load { answer = try _context.fetch(_background_request()) }

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola"])
        XCTAssertTrue(_store.fetchError(entityName: "BackgroundProduct") is ServerDown)
    }

    func testAnotherRequestOfTheEntityClearsTheError() throws
    {
        _server.fails = true
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        _server.fails = false
        try _wait_for_load { _ = try _context.fetch(_background_request(format: "name != nil")) }

        XCTAssertNil(_store.fetchError(entityName: "BackgroundProduct"))

        try _wait_for_load { _store.retryFailedFetches(entityName: "BackgroundProduct") }

        XCTAssertEqual(_server.requestCount, 2)
    }

    // MARK: - Helpers

    private func _background_request(format: String = "name != 'none'") -> NSFetchRequest<NSManagedObject>
    {
        let request = MPSBackgroundFetchRequest(entityName: "BackgroundProduct")
        request.predicate = NSPredicate(format: format)
        request.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        return request
    }

    private func _results_controller() -> NSFetchedResultsController<NSManagedObject>
    {
        let controller = NSFetchedResultsController<NSManagedObject>(fetchRequest: _background_request(), managedObjectContext: _context, sectionNameKeyPath: nil, cacheName: nil)
        controller.delegate = _live_list_delegate
        return controller
    }

    private func _wait_for_load(_ action: () throws -> Void) throws
    {
        nonisolated(unsafe) let store: MIOPersistentStore = _store

        let finished = expectation(forNotification: MIOPersistentStore.fetchActivityDidChange, object: store) { _ in
            store.isFetching(entityName: "BackgroundProduct") == false
        }

        try action()
        wait(for: [finished], timeout: 5)
    }

    private func _names(of objects: [NSManagedObject]) -> [String]
    {
        return objects.compactMap { $0.value(forKey: "name") as? String }.sorted()
    }
}

#endif
