import Foundation

/// Dependency injection container for the Phase 1 rebuild.
///
/// Wiring only — no business logic lives here. Every resolver throws
/// (W-5): callers handle failure explicitly instead of silently
/// receiving `nil`. There are no login / session objects
/// anywhere in this container (the sign-in stack was deleted in the
/// rebuild; see `Documentation/Rebuild-2026-11-28.md` §10).
///
/// Engines and repositories are built once, in `init`, and shared by
/// every tab through the `AppCoordinator`. Tests override them through
/// the initialiser.
public final class DependencyContainer {

    // MARK: - Core services (built once)

    public let persistence: PersistenceController
    public let keychain: KeychainService
    public let files: FileSystemManager
    public let httpClient: HTTPClient
    public let taskRegistry: TaskRegistry

    // MARK: - Engines (constructed by default; injectable for tests)

    public var certificateEngine: CertificateEngineProtocol
    public var provisioningEngine: ProvisioningEngineProtocol

    // MARK: - Phase 2 engines (real implementations only — no
    // fallback backends exist anywhere in this app)

    public var signingEngine: SigningEngineProtocol
    public var ipaEngine: IPAEngineProtocol
    public var verificationEngine: VerificationEngineProtocol
    public var tlsIdentityService: TLSIdentityServiceProtocol
    public var installationServer: InstallationServerProtocol
    public var installationEngine: InstallationEngineProtocol

    public init(
        persistence: PersistenceController = .shared,
        keychain: KeychainService = .shared,
        files: FileSystemManager = .shared,
        httpClient: HTTPClient = .shared,
        taskRegistry: TaskRegistry,
        certificateEngine: CertificateEngineProtocol? = nil,
        provisioningEngine: ProvisioningEngineProtocol? = nil,
        signingEngine: SigningEngineProtocol? = nil,
        ipaEngine: IPAEngineProtocol? = nil,
        verificationEngine: VerificationEngineProtocol? = nil,
        tlsIdentityService: TLSIdentityServiceProtocol? = nil,
        installationServer: InstallationServerProtocol? = nil,
        installationEngine: InstallationEngineProtocol? = nil
    ) {
        self.persistence = persistence
        self.keychain = keychain
        self.files = files
        self.httpClient = httpClient
        self.taskRegistry = taskRegistry
        self.certificateEngine = certificateEngine ?? CertificateEngine(keychain: keychain, fileManager: files)
        self.provisioningEngine = provisioningEngine ?? ProvisioningEngine(keychain: keychain, fileManager: files)
        self.ipaEngine = ipaEngine ?? IPAEngine()
        self.verificationEngine = verificationEngine ?? VerificationEngine()
        self.tlsIdentityService = tlsIdentityService ?? TLSIdentityService(keychain: keychain)
        self.installationServer = installationServer ?? NIOInstallationServer()
        self.installationEngine = installationEngine ?? InstallationEngine(
            server: self.installationServer, tlsIdentity: self.tlsIdentityService)
        // The signing engine's resolvers close over the repositories
        // and the certificate engine (password via storedPassword).
        // Only Sendable values are captured, so the @Sendable
        // resolver closures stay valid under strict concurrency.
        // The repositories are built as locals first and assigned to
        // plain stored properties (not lazy: assigning to a lazy var
        // in init is itself a use of self before all stored
        // properties are initialized — run #223), so the closures
        // capture the locals and the container shares the same
        // instances with the rest of the app.
        let certificateRepository = CoreDataCertificateRepository(persistence: persistence)
        let provisioningProfileRepository = CoreDataProvisioningProfileRepository(persistence: persistence)
        self.certificateRepository = certificateRepository
        self.provisioningProfileRepository = provisioningProfileRepository
        self.signingEngine = signingEngine ?? SigningEngine(
            adapter: ZsignAdapter(backend: ZsignBridgeBackend()),
            certificateEngine: self.certificateEngine,
            provisioningEngine: self.provisioningEngine,
            certificateResolver: { [repository = certificateRepository] id in
                try? await repository.fetch(id: id)
            },
            provisioningResolver: { [repository = provisioningProfileRepository] id in
                try? await repository.fetch(id: id)
            },
            passwordResolver: { [repository = certificateRepository, engine = self.certificateEngine] id in
                guard let model = try? await repository.fetch(id: id) else { return nil }
                return try? engine.storedPassword(for: model)
            })
    }

    // MARK: - Repositories (plain stored properties, assigned in
    // init from the same locals the signing resolvers capture, so
    // the whole app shares one instance of each)

    public var certificateRepository: CertificateRepository

    public var provisioningProfileRepository: ProvisioningProfileRepository

    public lazy var signingOperationRepository: SigningOperationRepositoryProtocol =
        CoreDataSigningOperationRepository(persistence: persistence)

    // MARK: - Throwing resolvers (W-5)

    /// Returns the certificate engine. The `throws` is call-site
    /// discipline (W-5): a resolver that can fail must be handled,
    /// never silently nilled. Nothing in `init` can leave this unset.
    public func resolveCertificateEngine() throws -> CertificateEngineProtocol {
        certificateEngine
    }

    public func resolveProvisioningEngine() throws -> ProvisioningEngineProtocol {
        provisioningEngine
    }

    public func resolveCertificateRepository() throws -> CertificateRepository {
        certificateRepository
    }

    public func resolveProvisioningProfileRepository() throws -> ProvisioningProfileRepository {
        provisioningProfileRepository
    }

    public func resolveKeychain() throws -> KeychainService {
        keychain
    }

    public func resolveFileSystem() throws -> FileSystemManager {
        files
    }

    public func resolveSigningEngine() throws -> SigningEngineProtocol {
        signingEngine
    }

    public func resolveIPAEngine() throws -> IPAEngineProtocol {
        ipaEngine
    }

    public func resolveVerificationEngine() throws -> VerificationEngineProtocol {
        verificationEngine
    }

    public func resolveTLSIdentityService() throws -> TLSIdentityServiceProtocol {
        tlsIdentityService
    }

    public func resolveInstallationServer() throws -> InstallationServerProtocol {
        installationServer
    }

    public func resolveInstallationEngine() throws -> InstallationEngineProtocol {
        installationEngine
    }

    public func resolveSigningOperationRepository() throws -> SigningOperationRepositoryProtocol {
        signingOperationRepository
    }

    // MARK: - Use-case factories

    public func makeImportCertificateUseCase() throws -> ImportCertificateUseCase {
        ImportCertificateUseCase(
            engine: try resolveCertificateEngine(),
            repository: try resolveCertificateRepository(),
            keychain: keychain,
            fileSystem: files,
            logger: AppLogger.shared
        )
    }

    public func makeImportProvisioningProfileUseCase() throws -> ImportProvisioningProfileUseCase {
        ImportProvisioningProfileUseCase(
            engine: try resolveProvisioningEngine(),
            repository: try resolveProvisioningProfileRepository(),
            fileSystem: files,
            logger: AppLogger.shared
        )
    }

    public func makeDeleteCertificateUseCase() throws -> DeleteCertificateUseCase {
        DeleteCertificateUseCase(
            repository: try resolveCertificateRepository(),
            keychain: keychain,
            fileSystem: files,
            logger: AppLogger.shared
        )
    }

    public func makeDeleteProvisioningProfileUseCase() throws -> DeleteProvisioningProfileUseCase {
        DeleteProvisioningProfileUseCase(
            repository: try resolveProvisioningProfileRepository(),
            fileSystem: files,
            logger: AppLogger.shared
        )
    }

    public func makeFetchExpiringProfilesUseCase() throws -> FetchExpiringProfilesUseCase {
        FetchExpiringProfilesUseCase(
            repository: try resolveProvisioningProfileRepository(),
            engine: try resolveProvisioningEngine()
        )
    }

    public func makeSignApplicationUseCase() throws -> SignApplicationUseCase {
        SignApplicationUseCase(
            engine: try resolveSigningEngine(),
            certificateRepository: try resolveCertificateRepository(),
            provisioningRepository: try resolveProvisioningProfileRepository(),
            certificateEngine: try resolveCertificateEngine(),
            operationRepository: try resolveSigningOperationRepository(),
            fileSystem: files,
            logger: AppLogger.shared
        )
    }
}
