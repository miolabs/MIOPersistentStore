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
            _ = try loadObjectIDs( request, entity: entity )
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

/// A weak reference to a context that can cross into a background block.
final class MPSWeakContext: @unchecked Sendable
{
    weak var context: NSManagedObjectContext?

    init ( _ context: NSManagedObjectContext ) {
        self.context = context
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
        // The load must not keep the context alive. The box carries the weak
        // reference into the background block: it is only read there, and
        // the context is only used on its own queue.
        let weak_context = MPSWeakContext( context )

        DispatchQueue.global( qos: .userInitiated ).async {
            do {
                let object_ids = try store.loadObjectIDs( request, entity: entity )

                let known_ids = store.cacheQueue.sync {
                    let known_ids = Set( store.backgroundFetchRecords[ signature ]?.resultIDs ?? [] )
                    store.backgroundFetchRecords[ signature ]?.resultIDs = object_ids
                    store.backgroundFetchRecords[ signature ]?.phase = .idle
                    return known_ids
                }

                weak_context.context?.perform {
                    guard let context = weak_context.context else { return }

                    let changed = Set( store._changed_object_ids( in: object_ids ) )
                    let registered = object_ids.filter { context.registeredObject( for: $0 ) != nil }
                    let updated = registered.filter { changed.contains( $0 ) || known_ids.contains( $0 ) == false }
                    let inserted = object_ids.filter { context.registeredObject( for: $0 ) == nil }

                    if inserted.isEmpty && updated.isEmpty { return }

                    NSManagedObjectContext.mergeChanges( fromRemoteContextSave: [ NSInsertedObjectsKey: inserted, NSUpdatedObjectsKey: updated ], into: [ context ] )
                }
            }
            catch {
                Log.error( "MIOPersistentStore: background fetch of \( entity.name ?? "?" ) failed: \( error )" )

                store.cacheQueue.sync {
                    store.backgroundFetchRecords[ signature ]?.phase = .failed( error: error, load: MPSBackgroundFailedLoad( request: request, entity: entity, context: weak_context.context ) )
                }
            }

            store._post_fetch_activity()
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
