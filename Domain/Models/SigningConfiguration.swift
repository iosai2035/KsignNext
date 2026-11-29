import Foundation

/// Options for one signing operation. Value type: the wizard edits a
/// copy, the engine receives an immutable snapshot.
public struct SigningConfiguration: Codable, Equatable, Sendable {
    public var bundleIdentifier: String
    public var displayName: String?
    public var version: String?
    public var certificateID: UUID?
    public var provisioningProfileID: UUID?
    public var entitlementsURL: URL?
    public var doAdhocSigning: Bool
    public var removeProvisioning: Bool
    public var removeOriginalSignature: Bool
    public var verifyAfterSigning: Bool

    public init(
        bundleIdentifier: String,
        displayName: String? = nil,
        version: String? = nil,
        certificateID: UUID? = nil,
        provisioningProfileID: UUID? = nil,
        entitlementsURL: URL? = nil,
        doAdhocSigning: Bool = false,
        removeProvisioning: Bool = false,
        removeOriginalSignature: Bool = true,
        verifyAfterSigning: Bool = true
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.version = version
        self.certificateID = certificateID
        self.provisioningProfileID = provisioningProfileID
        self.entitlementsURL = entitlementsURL
        self.doAdhocSigning = doAdhocSigning
        self.removeProvisioning = removeProvisioning
        self.removeOriginalSignature = removeOriginalSignature
        self.verifyAfterSigning = verifyAfterSigning
    }
}
