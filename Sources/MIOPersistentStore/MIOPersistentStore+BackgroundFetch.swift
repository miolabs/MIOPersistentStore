//
//  MIOPersistentStore+BackgroundFetch.swift
//
//  Created by MIO Research Labs on 2026.
//

//  The background fetch works the same under Apple's Core Data and under our
//  own (MIOCoreData): nothing here depends on which one is in use.
//

import Foundation
import MIOCore
import MIOCoreData
import MIOCoreLogger

// MARK: - Fetches by object ID

extension MIOPersistentStore
{
    /// Answers a fetch whose predicate is `SELF IN {object IDs}`, or returns
    /// nil for any other fetch.
    ///
    /// Such a fetch already names its rows, so there is no query to run: Core
    /// Data makes it for objects it holds, for instance while it merges the
    /// rows of a background load. The rows the store has are answered as they
    /// are, and the ones it does not have are asked to the server by
    /// identifier, in one request. A row the server does not have is left out.
    ///
    /// It never refreshes a row the store already has: fresh rows come from
    /// fetching the entity with a predicate over its attributes.
    func objectsOfSelfInFetch ( _ fetchRequest: NSFetchRequest<NSManagedObject>, with context: NSManagedObjectContext ) throws -> [Any]? {
        guard let object_ids = _self_in_object_ids( of: fetchRequest.predicate ) else { return nil }

        let missing = _not_cached( object_ids )
        if missing.isEmpty == false {
            let entity = fetchRequest.entity!
            let request = try storeRequest( for: self.fetchRequest( forIdentifiers: missing, entityName: entity.name! ) )
            _ = try load( request, entity: entity, expecting: missing )
        }

        let still_missing = missing.isEmpty ? Set<UUID>() : Set( _not_cached( object_ids ) )
        let found_ids = object_ids.filter { object_id in
            guard let identifier = referenceObject( for: object_id ) as? UUID else { return false }
            return still_missing.contains( identifier ) == false
        }

        switch fetchRequest.resultType {
        case .managedObjectIDResultType: return found_ids
        default: return found_ids.map { context.object( with: $0 ) }
        }
    }

    /// The identifiers of the rows the store has no values for.
    private func _not_cached ( _ object_ids: [NSManagedObjectID] ) -> [UUID] {
        return cacheQueue.sync {
            object_ids.compactMap { object_id in
                guard let identifier = referenceObject( for: object_id ) as? UUID, let entity_name = object_id.entity.name else { return nil }
                if let node = nodesByCacheKey[ MPSCacheKey( entityName: entity_name, id: identifier ) ], node.version > 0 { return nil }
                return identifier
            }
        }
    }

    private func _self_in_object_ids ( of predicate: MPSPredicateFilters.Predicate? ) -> [NSManagedObjectID]? {
        guard let comparison = predicate as? MPSPredicateFilters.Comparison, comparison.predicateOperatorType == .in else { return nil }
        guard comparison.leftExpression.expressionType == .evaluatedObject, comparison.rightExpression.expressionType == .constantValue else { return nil }

        if let object_ids = comparison.rightExpression.constantValue as? [NSManagedObjectID] { return object_ids }
        if let object_ids = comparison.rightExpression.constantValue as? Set<NSManagedObjectID> { return Array( object_ids ) }

        return nil
    }
}

#if !os(WASI) // the background load needs threads

// MARK: - Request type

/// The request type that asks the store to answer without waiting for the server.
///
/// It is a class, not a flag, because SwiftUI copies the request before fetching:
/// the class survives the copy. Any other `NSFetchRequest` stays synchronous, which
/// the code that reads its results on the next line depends on.
public final class MPSBackgroundFetchRequest: NSFetchRequest<NSManagedObject>
{
}

// MARK: - State

struct MPSBackgroundFetchRecord
{
    enum Phase
    {
        case idle
        case loading
        case failed(error: Error, load: MPSBackgroundFailedLoad)
    }

    let entityName: String
    var resultIDs = [NSManagedObjectID]()
    var phase = Phase.idle

    var isLoading: Bool
    {
        if case .loading = phase { return true }
        return false
    }

    var error: Error?
    {
        if case .failed(let error, _) = phase { return error }
        return nil
    }
}

struct MPSBackgroundFailedLoad
{
    let request: MPSFetchRequest
    let entity: NSEntityDescription
    weak var context: NSManagedObjectContext?
}

extension MIOPersistentStore
{
    // MARK: - Fetch activity

    /// Posted on the main queue when a background load starts, ends or fails.
    ///
    /// A view cannot tell "still loading" from "no rows" by looking at an empty
    /// `@FetchRequest`, so it listens to this and asks `isFetching(entityName:)`.
    public static let fetchActivityDidChange = Notification.Name( "MIOPersistentStoreFetchActivityDidChange" )

    /// Whether a background load of that entity is running. Drives the spinner.
    public func isFetching ( entityName: String ) -> Bool {
        return cacheQueue.sync { backgroundFetchRecords.values.contains { $0.entityName == entityName && $0.isLoading } }
    }

    /// The error of the last background load of that entity, until the next one starts.
    ///
    /// A background load fails after `execute` has already returned, so it has no
    /// caller to throw to. This is where the view finds it.
    public func fetchError ( entityName: String ) -> Error? {
        return cacheQueue.sync { backgroundFetchRecords.values.first { $0.entityName == entityName && $0.error != nil }?.error }
    }

    /// Starts again the background loads of that entity that failed.
    ///
    /// After a failure nothing is left running, and a `@FetchRequest` does not
    /// fetch again by itself, so this is what a Retry button calls. The rows
    /// reach the context the same way as in the first load.
    public func retryFailedFetches ( entityName: String ) {
        var loads = [( signature: String, load: MPSBackgroundFailedLoad, context: NSManagedObjectContext )]()

        cacheQueue.sync {
            for ( signature, record ) in backgroundFetchRecords where record.entityName == entityName {
                guard case .failed( _, let load ) = record.phase else { continue }

                guard let context = load.context else {
                    backgroundFetchRecords[ signature ]?.phase = .idle
                    continue
                }

                backgroundFetchRecords[ signature ]?.phase = .loading
                loads.append( ( signature, load, context ) )
            }
        }

        _post_fetch_activity()

        for item in loads {
            _load( item.load.request, entity: item.load.entity, signature: item.signature, into: item.context )
        }
    }

    // MARK: - Entry point from execute

    func backgroundFetchObjects ( fetchRequest: NSFetchRequest<NSManagedObject>, with context: NSManagedObjectContext ) throws -> [Any] {

        let request = try storeRequest( for: fetchRequest )
        let entity = fetchRequest.entity!
        let entity_name = entity.name!
        let signature = _signature( of: fetchRequest )

        var known_ids = [NSManagedObjectID]()
        var starts = false

        cacheQueue.sync {
            var record = backgroundFetchRecords[ signature ] ?? MPSBackgroundFetchRecord( entityName: entity_name )
            known_ids = record.resultIDs

            if record.isLoading == false {
                for ( other_signature, other ) in backgroundFetchRecords where other.entityName == entity_name && other.error != nil {
                    backgroundFetchRecords[ other_signature ]?.phase = .idle
                }

                record.phase = .loading
                starts = true
            }

            backgroundFetchRecords[ signature ] = record
        }

        if starts {
            _post_fetch_activity()
            _load( request, entity: entity, signature: signature, into: context )
        }

        return _cached_objects( known_ids, in: context )
    }

    // MARK: - Loading and merging

    private func _load ( _ request: MPSFetchRequest, entity: NSEntityDescription, signature: String, into context: NSManagedObjectContext ) {

        nonisolated(unsafe) let request = request
        nonisolated(unsafe) let entity = entity
        nonisolated(unsafe) let store = self
        // Weak, so the load does not keep the context alive. On Linux the
        // capture below is an error without the mark, not a warning.
        nonisolated(unsafe) weak let weak_context = context

        DispatchQueue.global( qos: .userInitiated ).async {
            do {
                let object_ids = try store.load( request, entity: entity ).objectIDs

                let last_ids = store.cacheQueue.sync { store.backgroundFetchRecords[ signature ]?.resultIDs ?? [] }
                let left = try store._rows_that_left( last_ids, answer: object_ids, entity: entity )
                let known_ids = Set( last_ids )

                store.cacheQueue.sync {
                    store.backgroundFetchRecords[ signature ]?.resultIDs = object_ids
                    store.backgroundFetchRecords[ signature ]?.phase = .idle
                }

                // After the merge: a context that takes a delete reads the row
                // one last time, and must find it in the store, not ask for it
                if weak_context == nil { store._rows_are_gone( left.deleted ) }

                weak_context?.perform {
                    guard let context = weak_context else { return store._rows_are_gone( left.deleted ) }
                    defer { store._rows_are_gone( left.deleted ) }

                    let changed = Set( store._changed_object_ids( in: object_ids ) )
                    let registered = object_ids.filter { context.registeredObject( for: $0 ) != nil }
                    // A row that left the answer and still exists is reported as
                    // updated, so a live list checks it again against its predicate
                    let updated = registered.filter { changed.contains( $0 ) || known_ids.contains( $0 ) == false }
                                + left.existing.filter { context.registeredObject( for: $0 ) != nil }
                    let inserted = object_ids.filter { context.registeredObject( for: $0 ) == nil }

                    if inserted.isEmpty && updated.isEmpty && left.deleted.isEmpty { return }

                    NSManagedObjectContext.mergeChanges( fromRemoteContextSave: [ NSInsertedObjectsKey: inserted, NSUpdatedObjectsKey: updated, NSDeletedObjectsKey: left.deleted ], into: [ context ] )
                }
            }
            catch {
                Log.error( "MIOPersistentStore: background fetch of \( entity.name ?? "?" ) failed: \( error )" )

                store.cacheQueue.sync {
                    store.backgroundFetchRecords[ signature ]?.phase = .failed( error: error, load: MPSBackgroundFailedLoad( request: request, entity: entity, context: weak_context ) )
                }
            }

            store._post_fetch_activity()
        }
    }

    /// The rows of the last answer that this one does not bring are asked by
    /// identifier, in one request: the ones the server does not have were
    /// deleted, the others changed and no longer match the request.
    private func _rows_that_left ( _ last_ids: [NSManagedObjectID], answer object_ids: [NSManagedObjectID], entity: NSEntityDescription ) throws -> ( existing: [NSManagedObjectID], deleted: [NSManagedObjectID] ) {
        let answered = Set( object_ids )
        let identifiers = last_ids.filter { answered.contains( $0 ) == false }.compactMap { referenceObject( for: $0 ) as? UUID }
        if identifiers.isEmpty { return ( [], [] ) }

        // Not marked as asked by identifier: the nodes of the deleted rows
        // stay until the context has merged the delete (_rows_are_gone)
        let request = try storeRequest( for: fetchRequest( forIdentifiers: identifiers, entityName: entity.name! ) )
        let existing = Set( try load( request, entity: entity ).objectIDs )

        return ( Array( existing ), last_ids.filter { answered.contains( $0 ) == false && existing.contains( $0 ) == false } )
    }

    private func _rows_are_gone ( _ object_ids: [NSManagedObjectID] ) {
        for object_id in object_ids {
            guard let identifier = referenceObject( for: object_id ) as? UUID else { continue }
            _ = try? cacheNode( rowIsGoneAtIdentifier: identifier, entity: object_id.entity )
        }
    }

    private func _changed_object_ids ( in object_ids: [NSManagedObjectID] ) -> [NSManagedObjectID] {
        return object_ids.filter { object_id in
            guard let identifier = referenceObject( for: object_id ) as? UUID else { return false }
            guard let node = try? cacheNode( withIdentifier: identifier, entity: object_id.entity ) else { return false }

            return cacheQueue.sync {
                let is_changed = node.mergedVersion != node.version
                node.mergedVersion = node.version
                return is_changed
            }
        }
    }

    // MARK: - Helpers

    private func _post_fetch_activity () {
        nonisolated(unsafe) let store = self

        DispatchQueue.main.async {
            NotificationCenter.default.post( name: MIOPersistentStore.fetchActivityDidChange, object: store )
        }
    }

    private func _cached_objects ( _ object_ids: [NSManagedObjectID], in context: NSManagedObjectContext ) -> [NSManagedObject] {
        return object_ids.compactMap { object_id in
            guard let identifier = referenceObject( for: object_id ) as? UUID else { return nil }
            guard let node = try? cacheNode( withIdentifier: identifier, entity: object_id.entity ), node.version > 0 else { return nil }
            return context.object( with: object_id )
        }
    }

    private func _signature ( of fetchRequest: NSFetchRequest<NSManagedObject> ) -> String {
        let sort = ( fetchRequest.sortDescriptors ?? [] ).map { "\( $0.key ?? "" ):\( $0.ascending )" }.joined( separator: "," )
        let relationships = ( fetchRequest.relationshipKeyPathsForPrefetching ?? [] ).joined( separator: "," )

        // The predicate's description is its format in both Core Datas
        return "\( fetchRequest.entityName ?? "" )|\( fetchRequest.predicate?.description ?? "" )|\( sort )|\( relationships )|\( fetchRequest.fetchLimit )|\( fetchRequest.fetchOffset )"
    }
}

#endif
