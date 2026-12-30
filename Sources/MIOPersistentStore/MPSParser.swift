//
//  File.swift
//  
//
//  Created by Javier Segura Perez on 28/8/23.
//

import Foundation
import MIOCoreData
import MIOCore

/// When the MPS_VALIDATE_VALUES environment variable is set to a truthy
/// value ("1", "true", "yes"), every row is converted eagerly at ingest so
/// malformed values (bad JSON, invalid UUID/date strings) surface at fetch
/// time. Off by default: conversion is deferred until the object is
/// faulted. Read once at startup.
let MPSValidateValuesOnIngest: Bool = MIOCoreBoolValue( MCEnvironmentVar( "MPS_VALIDATE_VALUES" ) ) ?? false

// MARK: - Ingest

/// What one server answer changed in the store.
struct MPSIngestResult
{
    /// The rows of the fetched entity, in the server's order.
    var objectIDs = [NSManagedObjectID]()
    /// Rows, related ones included, the store had no values for.
    var inserted = [NSManagedObjectID]()
    /// Rows, related ones included, that arrived with a higher version.
    var updated = [NSManagedObjectID]()
    /// Rows asked for by identifier that the server does not have.
    var deleted = [NSManagedObjectID]()
}

extension MIOPersistentStore
{
    /// Every server answer enters the store here.
    ///
    /// A row the store does not have gets a node. A row it has is replaced
    /// only by a higher version. When the answer was asked for by identifier
    /// (`identifiers`), a row that did not come back does not exist in the
    /// server any more: see cacheNode(rowIsGoneAtIdentifier:entity:).
    func ingest(_ answer:[String:Any]?, entity:NSEntityDescription, expecting identifiers:[UUID]? = nil) throws -> MPSIngestResult {

        guard let entities = answer?["entities"] as? [Any] else { throw MIOPersistentStoreError.invalidRequest("ESQUEMA AQUI")}

        guard let related_entities = answer?["relationShipEntities"] as? [Any] else { throw MIOPersistentStoreError.invalidRequest("ESQUEMA AQUI")}

        var result = MPSIngestResult()
        result.objectIDs.reserveCapacity( entities.count )

        for item in entities {
            result.objectIDs.append( try ingest( row: item as! [String : Any], fetchEntity: entity, into: &result ) )
        }

        for item in related_entities {
            _ = try ingest( row: item as! [String : Any], fetchEntity: entity, into: &result )
        }

        if let identifiers {
            let found = Set( result.objectIDs.compactMap { referenceObject( for: $0 ) as? UUID } )
            for identifier in identifiers where found.contains( identifier ) == false {
                if let object_id = try cacheNode( rowIsGoneAtIdentifier: identifier, entity: entity ) { result.deleted.append( object_id ) }
            }
        }

        return result
    }

    private func ingest(row values:[String:Any], fetchEntity:NSEntityDescription, into result:inout MPSIngestResult) throws -> NSManagedObjectID {

        var entity = fetchEntity
        let entityName = values["classname"] as! String // ?? fetchEntity.name!
        if entityName != fetchEntity.name {
            entity = fetchEntity.managedObjectModel.entitiesByName[entityName]!
        }

        guard let identifier = identifierForItem( values, entityName: fetchEntity.name! ) else {
            throw MIOPersistentStoreError.identifierIsNull()
        }

        let version = versionForItem( values, entityName: fetchEntity.name! )

        // The node keeps the values as received; conversion to Core Data
        // values happens lazily when the object is faulted.
        var node = try cacheNode( withIdentifier: identifier, entity: entity )
        if node == nil {
            node = try cacheNode( newNodeWithValues: values, identifier: identifier, version: version, entity: entity, objectID: nil )
            result.inserted.append( node!.objectID )
        }
        else if version > node!.version {
            // Version 0 is a node without values: a fault, or an invalidated row
            let had_values = node!.version > 0
            try cacheNode( updateNodeWithValues: values, identifier: identifier, version: version, entity: entity )
            if had_values { result.updated.append( node!.objectID ) }
            else { result.inserted.append( node!.objectID ) }
        }

        if MPSValidateValuesOnIngest {
            try node!.validateValues()
        }

        return node!.objectID
    }
}
