import CoreData
import Foundation

/// Managed-object ↔ `SigningOperationModel` mapping. Lives in Data,
/// not Domain: Domain never imports Core Data. The store uses generic
/// `NSManagedObject` (no generated subclasses); all field access goes
/// through `value(forKey:)` / `setValue(_:forKey:)` here, so a model
/// change touches exactly one file.
///
/// `outputSizeBytes` is stored as an optional NSNumber (the v3
/// attribute is optional, `usesScalarValueType="NO"`), so a nil
/// size round-trips as nil.
public enum SigningOperationMapper {
    public static let entityName = "SigningOperation"

    /// Builds a model from a managed object, or `nil` when the row
    /// has no `id` or an unparseable `status` (a corrupt row is
    /// dropped by the caller's `compactMap`, never thrown).
    public static func toModel(_ object: NSManagedObject) -> SigningOperationModel? {
        guard let id = object.value(forKey: "id") as? UUID,
              let statusRaw = object.value(forKey: "status") as? String,
              let status = SigningOperationStatus(rawValue: statusRaw) else { return nil }
        return SigningOperationModel(
            id: id,
            status: status,
            startDate: object.value(forKey: "startDate") as? Date ?? Date(),
            endDate: object.value(forKey: "endDate") as? Date,
            errorMessage: object.value(forKey: "errorMessage") as? String,
            outputPath: object.value(forKey: "outputPath") as? String,
            outputSHA256: object.value(forKey: "outputSHA256") as? String,
            outputSizeBytes: (object.value(forKey: "outputSizeBytes") as? NSNumber)?.int64Value,
            bundleIdentifier: object.value(forKey: "bundleIdentifier") as? String,
            certificateID: object.value(forKey: "certificateID") as? UUID,
            provisioningProfileID: object.value(forKey: "provisioningProfileID") as? UUID
        )
    }

    /// Writes every model field into an existing managed object
    /// (inserted or fetched by the repository). Relationships are
    /// linked by the repository, not here.
    public static func apply(_ model: SigningOperationModel, to object: NSManagedObject) {
        object.setValue(model.id, forKey: "id")
        object.setValue(model.status.rawValue, forKey: "status")
        object.setValue(model.startDate, forKey: "startDate")
        object.setValue(model.endDate, forKey: "endDate")
        object.setValue(model.errorMessage, forKey: "errorMessage")
        object.setValue(model.outputPath, forKey: "outputPath")
        object.setValue(model.outputSHA256, forKey: "outputSHA256")
        object.setValue(model.outputSizeBytes.map(NSNumber.init(value:)), forKey: "outputSizeBytes")
        object.setValue(model.bundleIdentifier, forKey: "bundleIdentifier")
        object.setValue(model.certificateID, forKey: "certificateID")
        object.setValue(model.provisioningProfileID, forKey: "provisioningProfileID")
    }
}
