import Foundation
import NIO
import NIOHTTP1
import NIOSSL

/// The local install server: TWO listeners on ONE shared
/// event-loop group (a single port can never be both HTTP and
/// HTTPS — TLS negotiates before any HTTP is visible, blueprint
/// §6). Loopback HTTP on 127.0.0.1 for this device; LAN HTTPS on
/// the LAN IPv4 address with the per-device TLS identity for
/// another device.
/// Each listener binds a DIFFERENT random port in 4000–8000.
///
/// Only this file imports NIO / NIOHTTP1 / NIOSSL.
///
/// Serving rules: only registered routes are served (anything else
/// is 404), GET only (anything else is 405), files are streamed
/// with `FileRegion` (kernel sendfile — no whole-file buffering)
/// on the loopback listener; on the TLS listener the file is
/// streamed as `ByteBuffer` chunks instead, because
/// `NIOSSLHandler` only accepts `ByteBuffer` writes — a
/// `FileRegion` traps with `fatalError` in `unwrapOutboundIn`
/// (run #233: the first real TLS fetch killed the test host).
/// There is no shared per-request state map: request state lives
/// in the per-channel handler instance, so closing a channel drops
/// it — the R-L3 leak (a `pendingHeads` map never cleaned on
/// channel close) cannot recur.
public final class NIOInstallationServer: InstallationServerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var group: MultiThreadedEventLoopGroup?
    private var loopbackChannel: Channel?
    private var lanChannel: Channel?
    private var timeoutTask: Scheduled<Void>?
    private let registry = FileRegistry()

    public init() {}

    // MARK: - State

    public var isRunning: Bool {
        lock.withLock { loopbackChannel != nil || lanChannel != nil }
    }

    public var loopbackBaseURL: URL? {
        lock.withLock {
            guard let port = loopbackChannel?.localAddress?.port else { return nil }
            return URL(string: "http://127.0.0.1:\(port)")
        }
    }

    public var lanBaseURL: URL? {
        lock.withLock {
            guard let port = lanChannel?.localAddress?.port else { return nil }
            // The listener binds the LAN IPv4 address; the URL other
            // devices use carries that same address. Without Wi-Fi
            // there is no LAN IP — the loopback address is the honest
            // fallback (the engine refuses `.anotherDevice` when
            // there is no LAN).
            let host = TLSIdentityService.lanIPv4Address() ?? "127.0.0.1"
            return URL(string: "https://\(host):\(port)")
        }
    }

    // MARK: - Starting / stopping

    public func startLoopback(serving files: [InstallationServerFile], timeout: TimeInterval) async throws -> URL {
        try await start(serving: files, timeout: timeout, tls: nil, loopback: true)
    }

    public func startLAN(serving files: [InstallationServerFile], tlsCertificateDER: Data,
                         tlsPrivateKeySEC1DER: Data, timeout: TimeInterval) async throws -> URL {
        let context = try buildTLSContext(certificateDER: tlsCertificateDER, privateKeyDER: tlsPrivateKeySEC1DER)
        return try await start(serving: files, timeout: timeout, tls: context, loopback: false)
    }

    /// The NIOSSL setup step of `startLAN`, extracted so the LAN
    /// diagnostic tests can run it without binding.
    func buildTLSContext(certificateDER: Data, privateKeyDER: Data) throws -> NIOSSLContext {
        let certificate = try NIOSSLCertificate(bytes: [UInt8](certificateDER), format: .der)
        let privateKey = try NIOSSLPrivateKey(bytes: [UInt8](privateKeyDER), format: .der)
        let configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(privateKey))
        return try NIOSSLContext(configuration: configuration)
    }

    /// Test-only entry point: runs the NIOSSL setup step of `startLAN`
    /// and discards the context, so the LAN diagnostic tests can call
    /// it without naming the NIOSSLContext type (the test target does
    /// not link NIOSSL).
    func validateTLSSetup(certificateDER: Data, privateKeyDER: Data) throws {
        _ = try buildTLSContext(certificateDER: certificateDER, privateKeyDER: privateKeyDER)
    }

    /// Test-only entry points: ONE sub-step of the NIOSSL setup each
    /// (fix #20). The CI log prints no assertion detail, so the
    /// pass/fail PATTERN of the step tests names the failing
    /// sub-step: certificate parse, private-key parse, or the full
    /// context creation in `validateTLSSetup`.
    func validateCertificateDER(_ certificateDER: Data) throws {
        _ = try NIOSSLCertificate(bytes: [UInt8](certificateDER), format: .der)
    }

    func validatePrivateKeyDER(_ privateKeyDER: Data) throws {
        _ = try NIOSSLPrivateKey(bytes: [UInt8](privateKeyDER), format: .der)
    }

    /// Test-only entry point: binds the LAN listener WITHOUT TLS and
    /// WITHOUT the 0.0.0.0 fallback, so the diagnostic tests can tell
    /// a LAN-IP bind failure apart from a TLS-setup failure. Serves
    /// nothing; the caller must stop the server. The returned URL uses
    /// the LAN URL form, but the listener itself is plain HTTP here —
    /// only the bind is under test.
    func bindLANListenerForDiagnostics(timeout: TimeInterval) async throws -> URL {
        let group = eventLoopGroup()
        let bootstrap = makeBootstrap(group: group, tls: nil)
        guard let lanIP = TLSIdentityService.lanIPv4Address() else {
            throw AppError.network(.underlying("No LAN IPv4 address for the diagnostic LAN bind."))
        }
        let channel = try await bindListener(bootstrap: bootstrap, host: lanIP)
        registerListener(channel, loopback: false, group: group, timeout: timeout)
        guard let base = lanBaseURL else {
            throw AppError.network(.underlying("The install server started but has no address."))
        }
        return base
    }

    public func serve(file: InstallationServerFile) async throws {
        guard FileManager.default.fileExists(atPath: file.fileURL.path) else {
            throw AppError.ipa(.fileNotFound(path: file.fileURL.path))
        }
        registry.set(file)
    }

    public func stop() async {
        let (loopback, lan, task): (Channel?, Channel?, Scheduled<Void>?) = lock.withLock {
            let pair = (loopbackChannel, lanChannel, timeoutTask)
            loopbackChannel = nil
            lanChannel = nil
            timeoutTask = nil
            return pair
        }
        task?.cancel()
        if let loopback { try? await loopback.close().get() }
        if let lan { try? await lan.close().get() }
    }

    /// Shuts down the shared event-loop group. Tests call this in
    /// tearDown; the app-lifetime server never calls it (the process
    /// exit cleans the group up).
    public func shutdownGroup() async {
        let groupToStop: MultiThreadedEventLoopGroup? = lock.withLock {
            let group = group
            self.group = nil
            return group
        }
        if let groupToStop { try? await groupToStop.shutdownGracefully() }
    }

    // MARK: - Internals

    private func eventLoopGroup() -> MultiThreadedEventLoopGroup {
        lock.withLock {
            if let group { return group }
            let created = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            group = created
            return created
        }
    }

    private func start(serving files: [InstallationServerFile], timeout: TimeInterval,
                       tls: NIOSSLContext?, loopback: Bool) async throws -> URL {
        if loopback, self.loopbackBaseURL != nil {
            throw AppError.network(.underlying("The loopback install server is already running."))
        }
        if !loopback, self.lanBaseURL != nil {
            throw AppError.network(.underlying("The LAN install server is already running."))
        }
        for file in files { try await serve(file: file) }
        let group = eventLoopGroup()
        let bootstrap = makeBootstrap(group: group, tls: tls)
        // The LAN listener tries the specific LAN IPv4 address first
        // (precise — it only answers on the address clients use),
        // then the 0.0.0.0 wildcard: binding the specific address can
        // fail in the iOS Simulator while the wildcard binds (CI runs
        // #229/#230), and the advertised URL still carries the LAN IP,
        // so clients are unaffected. Without a LAN address there is no
        // other device to serve — loopback is the honest fallback
        // (lanBaseURL falls back the same way).
        let bindHosts = loopback ? ["127.0.0.1"] : lanBindHosts()
        var lastError: Error?
        for bindHost in bindHosts {
            do {
                let channel = try await bindListener(bootstrap: bootstrap, host: bindHost)
                registerListener(channel, loopback: loopback, group: group, timeout: timeout)
                guard let base = loopback ? loopbackBaseURL : lanBaseURL else {
                    throw AppError.network(.underlying("The install server started but has no address."))
                }
                return base
            } catch {
                lastError = error
            }
        }
        throw AppError.network(.underlying(
            "The install server could not bind a port (tried \(bindHosts.joined(separator: ", "))): \(lastError?.localizedDescription ?? "unknown error")"))
    }

    /// Hosts the LAN listener tries, in order: the specific LAN IPv4
    /// address, then the 0.0.0.0 wildcard as a fallback.
    private func lanBindHosts() -> [String] {
        if let lanIP = TLSIdentityService.lanIPv4Address(), lanIP != "127.0.0.1" {
            return [lanIP, "0.0.0.0"]
        }
        return ["127.0.0.1"]
    }

    /// The shared server bootstrap: backlog, reuse-address, and the
    /// per-channel pipeline (TLS first when a context is given, then
    /// the HTTP server pipeline and the route handler).
    private func makeBootstrap(group: MultiThreadedEventLoopGroup, tls: NIOSSLContext?) -> ServerBootstrap {
        ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [registry] channel in
                // One handler instance per channel: a handler may
                // only belong to a single pipeline, and its
                // per-request state must die with its channel.
                // FileRegion (sendfile) works on the loopback
                // listener only; the TLS pipeline cannot encrypt a
                // FileRegion (NIOSSLHandler traps on it), so the
                // LAN handler streams ByteBuffer chunks instead.
                let handler = InstallHTTPHandler(registry: registry, supportsFileRegion: tls == nil)
                if let tls {
                    return channel.pipeline.addHandler(NIOSSLServerHandler(context: tls)).flatMap {
                        channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true)
                    }.flatMap {
                        channel.pipeline.addHandler(handler)
                    }
                }
                return channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMap {
                    channel.pipeline.addHandler(handler)
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
    }

    /// Binds one host on up to 20 random ports in 4000–8000; returns
    /// the bound channel, or throws the last bind error.
    private func bindListener(bootstrap: ServerBootstrap, host: String) async throws -> Channel {
        var lastError: Error?
        for _ in 0..<20 {
            let port = Int.random(in: 4000...8000)
            do {
                return try await bootstrap.bind(host: host, port: port).get()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? AppError.network(.underlying("The install server could not bind \(host)."))
    }

    /// Records a bound listener and (re)arms the idle-stop timeout.
    private func registerListener(_ channel: Channel, loopback: Bool,
                                  group: MultiThreadedEventLoopGroup, timeout: TimeInterval) {
        lock.withLock {
            if loopback { loopbackChannel = channel } else { lanChannel = channel }
            timeoutTask?.cancel()
            timeoutTask = group.next().scheduleTask(in: .seconds(Int64(max(timeout, 1)))) { [weak self] in
                _ = Task { await self?.stop() }
            }
        }
    }
}

// MARK: - Route registry (lock-guarded; shared by both listeners)

private final class FileRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: InstallationServerFile] = [:]

    func set(_ file: InstallationServerFile) {
        lock.withLock { files[file.route] = file }
    }

    func file(for route: String) -> InstallationServerFile? {
        lock.withLock { files[route] }
    }
}

// MARK: - Per-channel HTTP handler

/// One instance per channel: all request state lives here, so a
/// closed channel drops its state with it (the R-L3 fix).
/// `supportsFileRegion` is false on the TLS listener: NIOSSLHandler
/// accepts `ByteBuffer` writes only, and a `FileRegion` written
/// into its pipeline traps with `fatalError` in `unwrapOutboundIn`
/// (swift-nio-ssl 2.37.8 `NIOSSLHandler.write` -> `bufferWrite(data:
/// ByteBuffer, ...)`), killing the process — so the TLS handler
/// streams the file as `ByteBuffer` chunks instead.
private final class InstallHTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let registry: FileRegistry
    private let supportsFileRegion: Bool

    init(registry: FileRegistry, supportsFileRegion: Bool) {
        self.registry = registry
        self.supportsFileRegion = supportsFileRegion
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            handleHead(head, context: context)
        case .body:
            break // request bodies are ignored (GET only)
        case .end:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func handleHead(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard head.method == .GET else {
            var headers = HTTPHeaders()
            headers.add(name: "Allow", value: "GET")
            sendHeadOnly(HTTPResponseHead(version: head.version, status: .methodNotAllowed, headers: headers),
                         context: context)
            return
        }
        let route = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        guard let file = registry.file(for: route) else {
            sendHeadOnly(HTTPResponseHead(version: head.version, status: .notFound), context: context)
            return
        }
        serveFile(file, head: head, context: context)
    }

    private func serveFile(_ file: InstallationServerFile, head: HTTPRequestHead, context: ChannelHandlerContext) {
        let path = file.fileURL.path
        let fileDescriptor = open(path, O_RDONLY)
        guard fileDescriptor >= 0 else {
            sendHeadOnly(HTTPResponseHead(version: head.version, status: .notFound), context: context)
            return
        }
        let size: Int
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            size = Int((attributes[.size] as? NSNumber)?.int64Value ?? 0)
        } catch {
            close(fileDescriptor)
            sendHeadOnly(HTTPResponseHead(version: head.version, status: .internalServerError), context: context)
            return
        }
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: file.contentType)
        headers.add(name: "Content-Length", value: "\(size)")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: .ok, headers: headers))), promise: nil)
        if supportsFileRegion {
            // Loopback: kernel sendfile, no whole-file buffering.
            let handle = NIOFileHandle(descriptor: fileDescriptor)
            let region = FileRegion(fileHandle: handle, readerIndex: 0, endIndex: size)
            context.writeAndFlush(wrapOutboundOut(.body(.fileRegion(region)))).whenComplete { _ in
                try? handle.close()
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        } else {
            // TLS: stream the file as 64 KiB ByteBuffer chunks.
            // A FileRegion here would trap (fatalError) inside
            // NIOSSLHandler, killing the process (run #233).
            let fileHandle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: true)
            defer { try? fileHandle.close() }
            var remaining = size
            while remaining > 0 {
                let count = min(64 * 1024, remaining)
                guard let chunk = try? fileHandle.read(upToCount: count), !chunk.isEmpty else {
                    // A short/failed read mid-body: close the channel;
                    // the Content-Length mismatch tells the client the
                    // body is incomplete.
                    context.close(promise: nil)
                    return
                }
                var buffer = context.channel.allocator.buffer(capacity: chunk.count)
                buffer.writeBytes(chunk)
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
                remaining -= chunk.count
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }

    private func sendHeadOnly(_ head: HTTPResponseHead, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
