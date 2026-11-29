import CoreData
import Foundation

/// Core Data implementation of `SigningOperationRepositoryProtocol`.
/// Stores the record of every signing attempt — `.succeeded` only
/// when the signed IPA was proven to exist and pass verification.
///
/// Core Data errors are mapped to `AppError.storage` at this
/// boundary: errors already typed as `AppError` (e.g. `.notFound`
/// from a missing delete) pass through untouched; any other error
/// from a fetch becomes `.loadFailed`, from a save `.saveFailed`,
/// from a delete `.deleteFailed`. This repository never touches the
/// Keychain or the filesystem.
///
/// Two initializers: the production one takes the shared
/// `PersistenceController`; the context one is for tests against an
/// in-memory store (the Phase 1 repositories lacked it, which broke
/// their test target — this one has it from the start).
public final class CoreDataSigningOperationRepository: SigningOperationRepositoryProtocol, @unchecked Sendable {
    private let persistence: PersistenceController?
    private let context: NSManagedObjectContext?

    public init(persistence: PersistenceController = .shared) {
        self.persistence = persistence
        self.context = nil
    }

    public init(context: NSManagedObjectContext) {
        self.persistence = nil
        self.context = context
    }

    public func fetchAll() async throws -> [SigningOperationModel] {
        do {
            return try await perform { context in
                let request = NSFetchRequest<NSManagedObject>(entityName: SigningOperationMapper.entityName)
                request.sortDescriptors = [NSSortDescriptor(key: "startDate", ascending: false)]
                return try context.fetch(request).compactMap(SigningOperationMapper.toModel)
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.storage(.loadFailed(reason: error.localizedDescription))
        }
    }

    public func fetch(id: UUID) async throws -> SigningOperationModel? {
        do {
            return try await perform { context in
                guard let object = try Self.find(id: id, in: context) else { return nil }
                return SigningOperationMapper.toModel(object)
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.storage(.loadFailed(reason: error.localizedDescription))
        }
    }

    public func save(_ operation: SigningOperationModel) async throws {
        do {
            try await perform { context in
                let object = try Self.find(id: operation.id, in: context)
                    ?? NSEntityDescription.insertNewObject(forEntityName: SigningOperationMapper.entityName, into: context)
                SigningOperationMapper.apply(operation, to: object)
                // Link the relationships when the related rows exist
                // in this store; the UUID attributes still preserve
                // the link when they do not. The link is skipped
                // (never a failure) when the model has no such entity
                // — the programmatic test model names the v2 entities
                // "CertificateEntity" / "ProvisioningProfileEntity"
                // while the mappers use "Certificate" /
                // "ProvisioningProfile" (a Phase 1 defect, see the
                // build log); the production v3 model has the real
                // entities and links normally.
                if let certificateID = operation.certificateID {
                    object.setValue(try Self.linkIfPresent(entityName: "Certificate", id: certificateID, in: context),
                                    forKey: "certificate")
                }
                if let profileID = operation.provisioningProfileID {
                    object.setValue(try Self.linkIfPresent(entityName: "ProvisioningProfile", id: profileID, in: context),
                                    forKey: "profile")
                }
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.storage(.saveFailed(reason: error.localizedDescription))
        }
    }

    public func delete(id: UUID) async throws {
        do {
            try await perform { context in
                guard let object = try Self.find(id: id, in: context) else {
                    throw AppError.storage(.notFound(id: id.uuidString))
                }
                context.delete(object)
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.storage(.deleteFailed(reason: error.localizedDescription))
        }
    }

    private static func find(id: UUID, in context: NSManagedObjectContext) throws -> NSManagedObject? {
        try find(entityName: SigningOperationMapper.entityName, id: id, in: context)
    }

    private static func find(entityName: String, id: UUID, in context: NSManagedObjectContext) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    /// The related row, or nil when the model has no such entity or
    /// the row is missing. A missing link never fails the save.
    private static func linkIfPresent(entityName: String, id: UUID, in context: NSManagedObjectContext) throws -> NSManagedObject? {
        guard context.persistentStoreCoordinator?.managedObjectModel.entitiesByName[entityName] != nil else {
            return nil
        }
        return try find(entityName: entityName, id: id, in: context)
    }

    private func perform<T>(_ work: @escaping (NSManagedObjectContext) throws -> T) async throws -> T {
        if let persistence {
            return try await persistence.performBackground(work)
        }
        guard let context else {
            throw AppError.storage(.unavailable(reason: "No data store is configured."))
        }
        return try await context.perform {
            let result = try work(context)
            if context.hasChanges {
                try context.save()
            }
            return result
        }
    }
}
