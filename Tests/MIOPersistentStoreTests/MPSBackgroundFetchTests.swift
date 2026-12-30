//
//  MPSBackgroundFetchTests.swift
//
//  Created by MIO Research Labs on 2026.
//
//  The background fetch must behave the same under Apple's Core Data and
//  under our own (MIOCoreData): these tests are one body compiled against
//  either. Only the model and the live list are built per Core Data.
//
//  Our Core Data:    swift test --filter MPSBackgroundFetchTests
//  Apple Core Data:  swift test -Xswiftc -DAPPLE_CORE_DATA --filter MPSBackgroundFetchTests
//

import XCTest
import Foundation
@testable import MIOPersistentStore

#if APPLE_CORE_DATA
import CoreData
private typealias ManagedObjectID = CoreData.NSManagedObjectID
#else
import MIOCore
import MIOCoreData
private typealias ManagedObjectID = MIOCoreData.NSManagedObjectID
#endif

// MARK: - Server

private struct ServerDown: Error
{
}

private final class BackgroundFetchServer: NSObject, MIOPersistentStoreDelegate, @unchecked Sendable
{
    private let _lock = NSLock()
    private var _rows = [[String: Any]]()
    private var _fails = false
    private var _fails_by_identifier = false
    private var _main_thread_flags = [Bool]()
    private var _predicates = [String]()
    /// Rows that no request by predicate brings any more
    private var _left = Set<String>()

    var fails: Bool
    {
        get { _lock.withLock { _fails } }
        set { _lock.withLock { _fails = newValue } }
    }

    /// Only the requests by identifier fail
    var failsByIdentifier: Bool
    {
        get { _lock.withLock { _fails_by_identifier } }
        set { _lock.withLock { _fails_by_identifier = newValue } }
    }

    var requestCount: Int { _lock.withLock { _main_thread_flags.count } }
    var mainThreadFlags: [Bool] { _lock.withLock { _main_thread_flags } }
    /// The predicate of each request, as text
    var predicates: [String] { _lock.withLock { _predicates } }
    var identifiers: [UUID] { _lock.withLock { _rows.compactMap { ( $0["identifier"] as? String ).flatMap { UUID(uuidString: $0) } } } }

    func add(_ name: String)
    {
        _lock.withLock { _rows.append(["classname": "BackgroundProduct", "identifier": UUID().uuidString, "name": name]) }
    }

    /// The server no longer has the row.
    func remove(_ name: String)
    {
        _lock.withLock { _rows.removeAll { $0["name"] as? String == name } }
    }

    /// The row changes so that it stops matching: only a request by its
    /// identifier brings it from now on.
    func rename(_ name: String, to new_name: String)
    {
        _lock.withLock {
            guard let index = _rows.firstIndex(where: { $0["name"] as? String == name }) else { return }
            _rows[index]["name"] = new_name
            _rows[index]["version"] = (_rows[index]["version"] as? Int ?? 1) + 1
            _left.insert(_rows[index]["identifier"] as! String)
        }
    }

    func identifier(of name: String) -> UUID?
    {
        _lock.withLock { _rows.first { $0["name"] as? String == name }.flatMap { $0["identifier"] as? String }.flatMap { UUID(uuidString: $0) } }
    }

    fileprivate func answer(predicate: String) throws -> [[String: Any]]
    {
        _lock.withLock { _main_thread_flags.append(Thread.isMainThread); _predicates.append(predicate) }
        Thread.sleep(forTimeInterval: 0.05)

        if fails { throw ServerDown() }
        if failsByIdentifier && predicate.contains("identifier") { throw ServerDown() }
        return _lock.withLock {
            // A request by identifier brings the rows it names; any other, the rows that still match
            if predicate.contains("identifier") { return _rows.filter { predicate.contains($0["identifier"] as! String) } }
            return _rows.filter { _left.contains($0["identifier"] as! String) == false }
        }
    }

    func store(store: MIOPersistentStore, fetchRequest: FetchRequest<ManagedObject>, identifier: UUID?) -> MPSRequest?
    {
        return BackgroundFetchServerRequest(fetchRequest: fetchRequest, server: self)
    }

    func store(store: MIOPersistentStore, saveRequest: SaveChangesRequest) -> MPSRequest? { nil }
    func store(store: MIOPersistentStore, identifierForObject object: ManagedObject) -> UUID? { object.value(forKey: "identifier") as? UUID }
    func store(store: MIOPersistentStore, identifierFromItem item: [String: Any], fetchEntityName: String) -> UUID? { (item["identifier"] as? String).flatMap { UUID(uuidString: $0) } }
    func store(store: MIOPersistentStore, versionFromItem item: [String: Any], fetchEntityName: String) -> UInt64 { UInt64(item["version"] as? Int ?? 1) }
}

private final class BackgroundFetchServerRequest: MPSFetchRequest
{
    let server: BackgroundFetchServer

    let predicateText: String

    init(fetchRequest: FetchRequest<ManagedObject>, server: BackgroundFetchServer)
    {
        self.server = server
        self.predicateText = fetchRequest.predicate?.description ?? ""
        super.init(fetchRequest: fetchRequest)
    }

    override func execute() throws
    {
        resultItems = ["entities": try server.answer(predicate: predicateText), "relationShipEntities": [Any]()]
    }
}

// MARK: - Model: one entity, BackgroundProduct (identifier, name)

#if APPLE_CORE_DATA

private func backgroundModel() -> ManagedObjectModel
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
    return model
}

private func predicate(_ format: String, _ argument: Any? = nil) -> MPSPredicateFilters.Predicate
{
    return NSPredicate(format: format, argumentArray: argument.map { [$0] })
}

#else

private let backgroundModelXML = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0">
    <entity name="BackgroundProduct" syncable="YES">
        <attribute name="identifier" optional="YES" attributeType="UUID" usesScalarValueType="NO"/>
        <attribute name="name" optional="YES" attributeType="String"/>
    </entity>
</model>
"""

// Our Core Data instantiates fetched objects through the class registry,
// by entity name
fileprivate final class BackgroundProductObject: ManagedObject {}

nonisolated(unsafe) private let registeredBackgroundModelURL: URL = {
    _MIOCoreRegisterClass(type: BackgroundProductObject.self, forKey: "BackgroundProduct")

    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MPSBackgroundModel-\(ProcessInfo.processInfo.processIdentifier).xml")
    try! backgroundModelXML.data(using: .utf8)!.write(to: url)
    return url
}()

private func backgroundModel() -> ManagedObjectModel
{
    return ManagedObjectModel(contentsOf: registeredBackgroundModelURL)!
}

private func predicate(_ format: String, _ argument: Any? = nil) -> MPSPredicateFilters.Predicate
{
    return MIOPredicateWithFormat(format: format, arguments: argument.map { [$0] } ?? [])
}

#endif

// MARK: - Live list
// A list that follows the context, as a screen does: it starts with what the
// fetch answers and takes in the rows the context reports later.

#if APPLE_CORE_DATA

/// Apple's own live list.
private final class LiveList: NSObject, NSFetchedResultsControllerDelegate
{
    private let _controller: NSFetchedResultsController<NSManagedObject>

    init(request: NSFetchRequest<NSManagedObject>, context: NSManagedObjectContext)
    {
        _controller = NSFetchedResultsController<NSManagedObject>(fetchRequest: request, managedObjectContext: context, sectionNameKeyPath: nil, cacheName: nil)
        super.init()
        _controller.delegate = self
    }

    func performFetch() throws { try _controller.performFetch() }
    var objects: [ManagedObject] { _controller.fetchedObjects ?? [] }

    func controllerDidChangeContent(_ controller: NSFetchedResultsController<any NSFetchRequestResult>)
    {
    }
}

#else

/// Our Core Data has no fetched results controller: the list listens to the
/// context's change notification itself.
private final class LiveList: @unchecked Sendable
{
    private let _request: FetchRequest<ManagedObject>
    private let _context: ManagedObjectContext
    private let _lock = NSLock()
    private var _objects = [ManagedObject]()
    private var _token: NSObjectProtocol?

    init(request: FetchRequest<ManagedObject>, context: ManagedObjectContext)
    {
        _request = request
        _context = context
    }

    deinit
    {
        if let _token { NotificationCenter.default.removeObserver(_token) }
    }

    func performFetch() throws
    {
        let objects = try _context.fetch(_request)
        _lock.withLock { _objects = objects }

        // By its raw name: on macOS Foundation also sees Apple's constant
        let name = Notification.Name("NSObjectsChangedInManagingContextNotification")
        _token = NotificationCenter.default.addObserver(forName: name, object: _context, queue: nil) { [weak self] note in
            guard let self else { return }
            let inserted = note.userInfo?["inserted"] as? Set<ManagedObject> ?? []
            let deleted = note.userInfo?["deleted"] as? Set<ManagedObject> ?? []
            self._lock.withLock {
                for object in inserted where self._objects.contains(where: { $0 === object }) == false { self._objects.append(object) }
                self._objects.removeAll { object in deleted.contains { $0 === object } }
            }
        }
    }

    var objects: [ManagedObject] { _lock.withLock { _objects } }
}

#endif

// MARK: - Tests

final class MPSBackgroundFetchTests: XCTestCase
{
    private var _server: BackgroundFetchServer!
    private var _store: MIOPersistentStore!
    private var _context: ManagedObjectContext!
    private var _container: PersistentContainer!

    override func setUpWithError() throws
    {
        let model = backgroundModel()

        PersistentStoreCoordinator.registerStoreClass(MIOPersistentStore.self, forStoreType: MIOPersistentStore.storeType)

        let url = try XCTUnwrap(URL(string: "mock://background-fetch/\(UUID().uuidString)"))
        let description = PersistentStoreDescription(url: url)
        description.type = MIOPersistentStore.storeType

        _container = PersistentContainer(name: "BackgroundFetch", managedObjectModel: model)
        _container.persistentStoreDescriptions = [description]
        _container.loadPersistentStores { _, error in
            XCTAssertNil(error)
        }
        let coordinator: PersistentStoreCoordinator = _container.persistentStoreCoordinator

        _server = BackgroundFetchServer()
        _server.add("Cola")
        _server.add("Agua")

        _store = try XCTUnwrap(coordinator.persistentStores.first as? MIOPersistentStore)
        _store.delegate = _server

        _context = ManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        _context.persistentStoreCoordinator = coordinator
    }

    override func tearDown()
    {
        _context = nil
        _store = nil
        _container = nil
        _server = nil
    }

    // MARK: - Loading

    func testBackgroundRequestReturnsAtOnceAndLoadsOffTheMainThread() throws
    {
        let results = _results_controller()

        try _wait_for_load {
            try results.performFetch()
            XCTAssertEqual(results.objects.count, 0)
            XCTAssertTrue(_store.isFetching(entityName: "BackgroundProduct"))
        }

        XCTAssertEqual(_server.mainThreadFlags, [false])
        XCTAssertFalse(_store.isFetching(entityName: "BackgroundProduct"))
        XCTAssertEqual(_names(of: results.objects), ["Agua", "Cola"])
    }

    func testRepeatedRequestAnswersWithTheRowsOfTheLastLoad() throws
    {
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        var second_answer = [ManagedObject]()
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
        XCTAssertEqual(_names(of: results.objects), ["Agua", "Cola", "Nuevo"])
    }

    func testPlainRequestStaysSynchronous() throws
    {
        let rows = try _context.fetch(FetchRequest<ManagedObject>(entityName: "BackgroundProduct"))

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
        XCTAssertEqual(_names(of: results.objects), ["Agua", "Cola"])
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
        var answer = [ManagedObject]()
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

    // MARK: - Rows that leave the answer

    func testRowTheServerDeletedLeavesTheList() throws
    {
        let results = _results_controller()
        try _wait_for_load { try results.performFetch() }
        let deleted = try XCTUnwrap(_server.identifier(of: "Cola"))

        _server.remove("Cola")
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(_names(of: results.objects), ["Agua"])
        // The reload, and one request by identifier for the row that left
        XCTAssertEqual(_server.requestCount, 3)
        XCTAssertTrue(_server.predicates.last?.contains(deleted.uuidString) == true)
        try _assert_not_readable(deleted)
    }

    func testRowThatStopsMatchingIsReadAgain() throws
    {
        var rows = [ManagedObject]()
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        try _wait_for_load { rows = try _context.fetch(_background_request()) }
        XCTAssertEqual(_names(of: rows), ["Agua", "Cola"])
        let changed = try XCTUnwrap(_server.identifier(of: "Cola"))
        let kept = try XCTUnwrap(_server.identifier(of: "Agua"))

        _server.rename("Cola", to: "none")
        try _wait_for_load { _ = try _context.fetch(_background_request()) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        // The objects the screen holds show the row as it is now
        XCTAssertEqual(_names(of: rows), ["Agua", "none"])
        XCTAssertEqual(_server.requestCount, 4)
        let asked = try XCTUnwrap(_server.predicates.last)
        XCTAssertTrue(asked.contains(changed.uuidString))
        XCTAssertFalse(asked.contains(kept.uuidString), "only the row that left is asked for")
    }

    func testReloadThatFailsOnTheRowsThatLeftKeepsItsError() throws
    {
        try _wait_for_load { _ = try _context.fetch(_background_request()) }

        _server.remove("Cola")
        _server.failsByIdentifier = true
        var answer = [ManagedObject]()
        try _wait_for_load { answer = try _context.fetch(_background_request()) }

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola"])
        XCTAssertTrue(_store.fetchError(entityName: "BackgroundProduct") is ServerDown)
    }

    func testRefreshOfARowTheServerDeletedTakesItOutOfTheStore() throws
    {
        let rows = try _context.fetch(FetchRequest<ManagedObject>(entityName: "BackgroundProduct"))
        let cola = try XCTUnwrap(rows.first { $0.value(forKey: "name") as? String == "Cola" })
        let deleted = try XCTUnwrap(_server.identifier(of: "Cola"))

        _server.remove("Cola")
        try _store.refresh(object: cola, context: _context)

        try _assert_not_readable(deleted)
    }

    // MARK: - Fetches by object ID

    func testFetchByObjectIDsOfRowsTheStoreHasAsksNoServer() throws
    {
        let rows = try _context.fetch(FetchRequest<ManagedObject>(entityName: "BackgroundProduct"))
        XCTAssertEqual(_server.requestCount, 1)

        let answer = try _context.fetch(_self_in_request(rows.map { $0.objectID }))

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola"])
        XCTAssertEqual(_server.requestCount, 1)
    }

    func testFetchByObjectIDsAsksTheServerForTheRowsTheStoreLacks() throws
    {
        let object_ids = _server.identifiers.map { _object_id($0) }

        let answer = try _context.fetch(_self_in_request(object_ids))

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola"])
        // One request, by identifier, and on the caller's thread
        XCTAssertEqual(_server.requestCount, 1)
        XCTAssertEqual(_server.mainThreadFlags, [true])
        XCTAssertTrue(_server.predicates.first?.contains("identifier") == true, _server.predicates.first ?? "")
        for identifier in _server.identifiers {
            XCTAssertTrue(_server.predicates.first?.contains(identifier.uuidString) == true)
        }
    }

    func testFetchByObjectIDsAsksOnlyForTheRowsTheStoreLacks() throws
    {
        _ = try _context.fetch(FetchRequest<ManagedObject>(entityName: "BackgroundProduct"))
        let cached = _server.identifiers
        _server.add("Nuevo")
        let new_identifier = try XCTUnwrap(_server.identifiers.last)

        let answer = try _context.fetch(_self_in_request(_server.identifiers.map { _object_id($0) }))

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola", "Nuevo"])
        XCTAssertEqual(_server.requestCount, 2)
        let asked = try XCTUnwrap(_server.predicates.last)
        XCTAssertTrue(asked.contains(new_identifier.uuidString))
        for identifier in cached { XCTAssertFalse(asked.contains(identifier.uuidString)) }
    }

    func testFetchByObjectIDsLeavesOutARowTheServerDoesNotHave() throws
    {
        let object_ids = (_server.identifiers + [UUID()]).map { _object_id($0) }

        let answer = try _context.fetch(_self_in_request(object_ids))

        XCTAssertEqual(_names(of: answer), ["Agua", "Cola"])
        XCTAssertEqual(answer.count, 2)
    }

    func testFetchByObjectIDsThatFailsThrows() throws
    {
        _server.fails = true
        let object_ids = _server.identifiers.map { _object_id($0) }

        XCTAssertThrowsError(try _context.fetch(_self_in_request(object_ids)))
    }

    // MARK: - Helpers

    private func _background_request(format: String = "name != 'none'") -> FetchRequest<ManagedObject>
    {
        let request = MPSBackgroundFetchRequest(entityName: "BackgroundProduct")
        request.predicate = predicate(format)
        request.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        return request
    }

    private func _self_in_request<ObjectID>(_ object_ids: [ObjectID]) -> FetchRequest<ManagedObject>
    {
        let request = FetchRequest<ManagedObject>(entityName: "BackgroundProduct")
        request.predicate = predicate("SELF IN %@", object_ids)
        return request
    }

    /// The store has no values left for that row: either no node, or the
    /// node of a row never loaded, which a context that holds the object keeps
    private func _assert_not_readable(_ identifier: UUID, file: StaticString = #filePath, line: UInt = #line) throws
    {
        guard let node = try _store.cacheNode(withIdentifier: identifier, entity: _entity()) else { return }
        XCTAssertEqual(node.version, 0, file: file, line: line)
        XCTAssertNil(node._rawValues["name"], "a row the server no longer has must not stay readable", file: file, line: line)
    }

    private func _entity() -> EntityDescription
    {
        return _context.persistentStoreCoordinator!.managedObjectModel.entitiesByName["BackgroundProduct"]!
    }

    private func _object_id(_ identifier: UUID) -> ManagedObjectID
    {
        let entity = _context.persistentStoreCoordinator!.managedObjectModel.entitiesByName["BackgroundProduct"]!
        return _store.newObjectID(for: entity, referenceObject: identifier)
    }

    private func _results_controller() -> LiveList
    {
        return LiveList(request: _background_request(), context: _context)
    }

    private func _wait_for_load(_ action: () throws -> Void) throws
    {
        nonisolated(unsafe) let store: MIOPersistentStore = _store

        let finished = expectation(forNotification: MIOPersistentStore.fetchActivityDidChange, object: store) { _ in
            store.isFetching(entityName: "BackgroundProduct") == false
        }

        try action()
        wait(for: [finished], timeout: 5)

        // The rows are merged on the context's queue, before the load is
        // reported as finished: let that queue get there
        _context.performAndWait {}
    }

    private func _names(of objects: [ManagedObject]) -> [String]
    {
        return objects.compactMap { $0.value(forKey: "name") as? String }.sorted()
    }
}
