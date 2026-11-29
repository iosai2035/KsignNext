import Foundation

/// The signing backend contract. The ONLY production implementation
/// is `ZsignBridgeBackend` (the vendored zsign C bridge). There is
/// deliberately NO fallback backend: a link failure is a build
/// failure, not a runtime fallback, and a non-zero backend result is
/// always reported as a signing failure — never as success.
public protocol ZsignBackend: Sendable {
    func sign(appPath: String, provisionPath: String?, p12Path: String?, p12Password: String?,
              entitlementsPath: String?, bundleIdentifier: String?, bundleName: String?,
              bundleVersion: String?, adhoc: Bool) async throws
    func removeDylibs(appExecutable: String, dylibNames: [String]) async throws
    func injectDylib(appExecutable: String, dylibPath: String) async throws
    func changeDylibPath(appExecutable: String, oldPath: String, newPath: String) async throws
}

/// Thin adapter over a `ZsignBackend`. Every method maps a failure
/// to the specific `AppError.signing` case; the adapter never returns
/// success for a non-zero backend code.
public struct ZsignAdapter: Sendable {
    public let backend: any ZsignBackend

    public init(backend: any ZsignBackend) {
        self.backend = backend
    }

    public func sign(appPath: String, provisionPath: String? = nil, p12Path: String? = nil,
                     p12Password: String? = nil, entitlementsPath: String? = nil,
                     bundleIdentifier: String? = nil, bundleName: String? = nil,
                     bundleVersion: String? = nil, adhoc: Bool = false) async throws {
        try await backend.sign(appPath: appPath, provisionPath: provisionPath, p12Path: p12Path,
                               p12Password: p12Password, entitlementsPath: entitlementsPath,
                               bundleIdentifier: bundleIdentifier, bundleName: bundleName,
                               bundleVersion: bundleVersion, adhoc: adhoc)
    }

    /// No-op when the list is empty (nothing to remove is not an error).
    public func removeDylibs(appExecutable: String, dylibNames: [String]) async throws {
        guard !dylibNames.isEmpty else { return }
        try await backend.removeDylibs(appExecutable: appExecutable, dylibNames: dylibNames)
    }

    public func injectDylib(appExecutable: String, dylibPath: String) async throws {
        try await backend.injectDylib(appExecutable: appExecutable, dylibPath: dylibPath)
    }

    public func changeDylibPath(appExecutable: String, oldPath: String, newPath: String) async throws {
        try await backend.changeDylibPath(appExecutable: appExecutable, oldPath: oldPath, newPath: newPath)
    }
}

/// The real backend: calls the vendored zsign C bridge
/// (`ZsignBridge.h`). Every C call runs on a detached background
/// task — signing blocks for seconds and must never run on the main
/// actor. Strings are passed with `withCString` inside the scope of
/// the call (the bridge copies them into `std::string` immediately,
/// so no pointer outlives its call).
public struct ZsignBridgeBackend: ZsignBackend, Sendable {
    public init() {}

    public func sign(appPath: String, provisionPath: String?, p12Path: String?, p12Password: String?,
                     entitlementsPath: String?, bundleIdentifier: String?, bundleName: String?,
                     bundleVersion: String?, adhoc: Bool) async throws {
        let code = await Task.detached(priority: .userInitiated) {
            withCStrings([appPath, provisionPath, p12Path, p12Password, entitlementsPath,
                          bundleIdentifier, bundleName, bundleVersion]) { pointers in
                ksignnext_zsign_sign(pointers[0], pointers[1], pointers[2], pointers[3], pointers[4],
                                     pointers[5], pointers[6], pointers[7], adhoc ? 1 : 0)
            }
        }.value
        guard code == 0 else {
            throw AppError.signing(.signingFailed(
                reason: "Stage signing: file “\(URL(fileURLWithPath: appPath).lastPathComponent)”: backend returned code \(code)."))
        }
    }

    public func removeDylibs(appExecutable: String, dylibNames: [String]) async throws {
        let code = await Task.detached(priority: .userInitiated) {
            withCStrings(dylibNames) { pointers in
                pointers.withUnsafeBufferPointer { buffer in
                    ksignnext_zsign_remove_dylibs(appExecutable, buffer.baseAddress, CInt(dylibNames.count))
                }
            }
        }.value
        guard code == 0 else {
            throw AppError.signing(.signingFailed(
                reason: "Stage remove-dylibs: file “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”: backend returned code \(code)."))
        }
    }

    public func injectDylib(appExecutable: String, dylibPath: String) async throws {
        let code = await Task.detached(priority: .userInitiated) {
            withCStrings([appExecutable, dylibPath]) { pointers in
                ksignnext_zsign_inject_dylib(pointers[0], pointers[1])
            }
        }.value
        guard code == 0 else {
            throw AppError.signing(.signingFailed(
                reason: "Stage inject-dylib: file “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”: backend returned code \(code)."))
        }
    }

    public func changeDylibPath(appExecutable: String, oldPath: String, newPath: String) async throws {
        let code = await Task.detached(priority: .userInitiated) {
            withCStrings([appExecutable, oldPath, newPath]) { pointers in
                ksignnext_zsign_change_dylib_path(pointers[0], pointers[1], pointers[2])
            }
        }.value
        switch code {
        case 0:
            return
        case 4:
            throw AppError.signing(.signingFailed(
                reason: "Stage change-dylib-path: old install name “\(oldPath)” was not found in “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”."))
        case 5:
            throw AppError.signing(.signingFailed(
                reason: "Stage change-dylib-path: new install name “\(newPath)” does not fit in “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”."))
        default:
            throw AppError.signing(.signingFailed(
                reason: "Stage change-dylib-path: file “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”: backend returned code \(code)."))
        }
    }
}

/// Nests `withCString` over every string so all C pointers are alive
/// for exactly the duration of `body` — no pointer ever escapes its
/// call. `nil` entries become NULL pointers (the bridge treats them
/// as "not applicable").
private func withCStrings(_ strings: [String?], _ body: ([UnsafePointer<CChar>?]) -> CInt) -> CInt {
    guard let first = strings.first else { return body([]) }
    if let first {
        return first.withCString { firstPointer in
            withCStrings(Array(strings.dropFirst())) { rest in
                body([firstPointer] + rest)
            }
        }
    } else {
        return withCStrings(Array(strings.dropFirst())) { rest in
            body([nil] + rest)
        }
    }
}
