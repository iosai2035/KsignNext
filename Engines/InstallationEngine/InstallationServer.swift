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
/// with `FileRegion` (kernel sendfile — no whole-file buffering).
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
                         tlsPrivateKeyPKCS8DER: Data, timeout: TimeInterval) async throws -> URL {
        let certificate = try NIOSSLCertificate(bytes: [UInt8](tlsCertificateDER), format: .der)
        let privateKey = try NIOSSLPrivateKey(bytes: [UInt8](tlsPrivateKeyPKCS8DER), format: .der)
        let configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(privateKey))
        let context = try NIOSSLContext(configuration: configuration)
        return try await start(serving: files, timeout: timeout, tls: context, loopback: false)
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
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [registry] channel in
                // One handler instance per channel: a handler may
                // only belong to a single pipeline, and its
                // per-request state must die with its channel.
                let handler = InstallHTTPHandler(registry: registry)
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

        var lastError: Error?
        // The LAN listener binds the LAN IPv4 address itself, not
        // the 0.0.0.0 wildcard: the wildcard bind fails in the iOS
        // Simulator (CI runs #228/#229 — loopback binds fine, the
        // LAN bind never succeeds), while the specific address binds.
        // The advertised URL already carries the LAN IP, so the
        // reachable address is unchanged. Without a LAN address
        // there is no other device to serve — loopback is the honest
        // fallback (lanBaseURL falls back the same way).
        let bindHost = loopback ? "127.0.0.1" : (TLSIdentityService.lanIPv4Address() ?? "127.0.0.1")
        for _ in 0..<20 {
            let port = Int.random(in: 4000...8000)
            do {
                let channel = try await bootstrap.bind(host: bindHost, port: port).get()
                lock.withLock {
                    if loopback { loopbackChannel = channel } else { lanChannel = channel }
                    timeoutTask?.cancel()
                    timeoutTask = group.next().scheduleTask(in: .seconds(Int64(max(timeout, 1)))) { [weak self] in
                        _ = Task { await self?.stop() }
                    }
                }
                guard let base = loopback ? loopbackBaseURL : lanBaseURL else {
                    throw AppError.network(.underlying("The install server started but has no address."))
                }
                return base
            } catch {
                lastError = error
            }
        }
        throw AppError.network(.underlying(
            "The install server could not bind a port after 20 attempts: \(lastError?.localizedDescription ?? "unknown error")"))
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
private final class InstallHTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let registry: FileRegistry

    init(registry: FileRegistry) {
        self.registry = registry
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
        let handle = NIOFileHandle(descriptor: fileDescriptor)
        let size: Int
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            size = Int((attributes[.size] as? NSNumber)?.int64Value ?? 0)
        } catch {
            try? handle.close()
            sendHeadOnly(HTTPResponseHead(version: head.version, status: .internalServerError), context: context)
            return
        }
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: file.contentType)
        headers.add(name: "Content-Length", value: "\(size)")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: .ok, headers: headers))), promise: nil)
        let region = FileRegion(fileHandle: handle, readerIndex: 0, endIndex: size)
        context.writeAndFlush(wrapOutboundOut(.body(.fileRegion(region)))).whenComplete { _ in
            try? handle.close()
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    private func sendHeadOnly(_ head: HTTPResponseHead, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
