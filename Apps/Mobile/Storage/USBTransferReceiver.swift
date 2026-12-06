import Darwin
import Foundation
import Observation

enum KhuaUSBTransferProtocol {
    static let defaultPort: UInt16 = 23456
    static let requestMagic = Data("KHUAUSB1".utf8)
    static let responseMagic = Data("KRES".utf8)
    static let maxFilenameBytes = 4096
    static let maxFileSizeBytes: UInt64 = 64 * 1024 * 1024 * 1024

    enum Status: UInt8 {
        case ok = 0
        case rejected = 1
        case invalidRequest = 2
        case ioError = 3
    }
}

private final class ListenerState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested = false
    private var socketFD: Int32 = -1

    func begin(fd: Int32) {
        lock.lock()
        stopRequested = false
        socketFD = fd
        lock.unlock()
    }

    func markStopped() -> Int32 {
        lock.lock()
        stopRequested = true
        let fd = socketFD
        socketFD = -1
        lock.unlock()
        return fd
    }

    var isStopped: Bool {
        lock.lock()
        let v = stopRequested
        lock.unlock()
        return v
    }

    var currentFD: Int32 {
        lock.lock()
        let fd = socketFD
        lock.unlock()
        return fd
    }
}

@MainActor
@Observable
final class USBTransferReceiver {
    private(set) var isListening = false
    private(set) var listeningPort: UInt16 = KhuaUSBTransferProtocol.defaultPort
    private(set) var activeFilename: String?
    private(set) var bytesReceived: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var receivedFiles: [String] = []
    private(set) var lastError: String?

    @ObservationIgnored private let libraryStore: LocalLibraryStore
    @ObservationIgnored private let requestedPort: UInt16
    @ObservationIgnored private let listenerState = ListenerState()
    @ObservationIgnored private let queue = DispatchQueue(label: "khua.mobile.usb-receiver", qos: .userInitiated)

    init(libraryStore: LocalLibraryStore, port: UInt16 = KhuaUSBTransferProtocol.defaultPort) {
        self.libraryStore = libraryStore
        self.requestedPort = port
    }

    func start() throws {
        guard !isListening else { return }
        lastError = nil

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE
            Darwin.close(fd)
            throw POSIXError(err)
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        if nameResult == 0 {
            listeningPort = UInt16(bigEndian: boundAddr.sin_port)
        } else {
            listeningPort = requestedPort
        }

        guard Darwin.listen(fd, 4) == 0 else {
            let err = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(fd)
            throw POSIXError(err)
        }

        listenerState.begin(fd: fd)
        isListening = true

        let state = listenerState
        let stagingURL = libraryStore.stagingURL
        queue.async { [weak self] in
            Self.runAcceptLoop(state: state, stagingURL: stagingURL, owner: self)
        }
    }

    func stop() {
        let fd = listenerState.markStopped()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        isListening = false
        activeFilename = nil
        bytesReceived = 0
        totalBytes = 0
    }

    private nonisolated static func runAcceptLoop(
        state: ListenerState,
        stagingURL: URL,
        owner: USBTransferReceiver?
    ) {
        while !state.isStopped {
            let listenFD = state.currentFD
            if listenFD < 0 { break }

            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let pollRes = Darwin.poll(&pfd, 1, 200)
            if pollRes < 0 {
                if errno == EINTR { continue }
                break
            }
            if pollRes == 0 { continue }
            if state.isStopped { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }

            var noSigPipe: Int32 = 1
            Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            handleClient(clientFD: clientFD, state: state, stagingURL: stagingURL, owner: owner)
            Darwin.close(clientFD)
        }
    }

    private nonisolated static func handleClient(
        clientFD: Int32,
        state: ListenerState,
        stagingURL: URL,
        owner: USBTransferReceiver?
    ) {
        guard let header = readExact(fd: clientFD, count: 20, state: state) else {
            return
        }
        guard header.prefix(8) == KhuaUSBTransferProtocol.requestMagic else {
            sendResponse(fd: clientFD, status: .invalidRequest, message: "Invalid protocol magic")
            return
        }

        let nameLen = Int(readUInt32BE(header, offset: 8))
        let fileSize = readUInt64BE(header, offset: 12)
        guard nameLen > 0, nameLen <= KhuaUSBTransferProtocol.maxFilenameBytes,
              fileSize > 0, fileSize <= KhuaUSBTransferProtocol.maxFileSizeBytes
        else {
            sendResponse(fd: clientFD, status: .invalidRequest, message: "Invalid filename or size")
            return
        }

        guard let nameData = readExact(fd: clientFD, count: nameLen, state: state),
              let rawName = String(data: nameData, encoding: .utf8)
        else {
            sendResponse(fd: clientFD, status: .invalidRequest, message: "Invalid UTF-8 filename")
            return
        }

        let safeName = sanitizedLeafFilename(rawName)
        let partURL = stagingURL.appendingPathComponent("\(UUID().uuidString)-\(safeName).part")

        guard FileManager.default.createFile(
            atPath: partURL.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.complete]
        ),
        let fileHandle = try? FileHandle(forWritingTo: partURL)
        else {
            sendResponse(fd: clientFD, status: .ioError, message: "Unable to create staging file")
            return
        }

        updateUIProgress(owner: owner, filename: safeName, received: 0, total: Int64(fileSize))

        var remaining = fileSize
        var received: Int64 = 0
        var lastProgressTick = CFAbsoluteTimeGetCurrent()
        let chunkSize = 65536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var transferFailedMessage: String?

        while remaining > 0 {
            if state.isStopped {
                transferFailedMessage = "Receiver stopped"
                break
            }
            let toRead = Int(min(UInt64(chunkSize), remaining))
            let n = buffer.withUnsafeMutableBytes { rawBuf in
                Darwin.recv(clientFD, rawBuf.baseAddress, toRead, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                transferFailedMessage = "Socket read error"
                break
            }
            if n == 0 {
                transferFailedMessage = "Unexpected EOF"
                break
            }

            do {
                try fileHandle.write(contentsOf: Data(bytesNoCopy: &buffer, count: n, deallocator: .none))
            } catch {
                transferFailedMessage = error.localizedDescription
                break
            }

            remaining -= UInt64(n)
            received += Int64(n)

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastProgressTick >= 0.1 || remaining == 0 {
                lastProgressTick = now
                updateUIProgress(owner: owner, filename: safeName, received: received, total: Int64(fileSize))
            }
        }

        try? fileHandle.close()

        if let failMsg = transferFailedMessage {
            try? FileManager.default.removeItem(at: partURL)
            updateUIFinished(owner: owner, savedName: nil, errorMessage: failMsg)
            sendResponse(fd: clientFD, status: .ioError, message: failMsg)
            return
        }

        let group = DispatchGroup()
        let box = IngestResultBox()
        group.enter()
        Task { @MainActor [weak owner] in
            defer { group.leave() }
            guard let owner else {
                box.set(name: nil, error: "Receiver released")
                return
            }
            do {
                let item = try owner.libraryStore.ingestMove(from: partURL, preferredFilename: safeName)
                owner.receivedFiles.append(item.name)
                owner.activeFilename = nil
                owner.bytesReceived = 0
                owner.totalBytes = 0
                owner.lastError = nil
                box.set(name: item.name, error: nil)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                owner.activeFilename = nil
                owner.bytesReceived = 0
                owner.totalBytes = 0
                owner.lastError = error.localizedDescription
                box.set(name: nil, error: error.localizedDescription)
            }
        }
        group.wait()

        let (ingestedName, ingestErrorMsg) = box.get()
        if let ingestedName {
            sendResponse(fd: clientFD, status: .ok, message: ingestedName)
        } else {
            sendResponse(fd: clientFD, status: .ioError, message: ingestErrorMsg ?? "Ingest failed")
        }
    }

    private final class IngestResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ingestedName: String?
        private var errorMessage: String?

        func set(name: String?, error: String?) {
            lock.lock()
            ingestedName = name
            errorMessage = error
            lock.unlock()
        }

        func get() -> (String?, String?) {
            lock.lock()
            let res = (ingestedName, errorMessage)
            lock.unlock()
            return res
        }
    }

    private nonisolated static func updateUIProgress(
        owner: USBTransferReceiver?,
        filename: String,
        received: Int64,
        total: Int64
    ) {
        Task { @MainActor [weak owner] in
            guard let owner else { return }
            owner.activeFilename = filename
            owner.bytesReceived = received
            owner.totalBytes = total
        }
    }

    private nonisolated static func updateUIFinished(
        owner: USBTransferReceiver?,
        savedName: String?,
        errorMessage: String?
    ) {
        Task { @MainActor [weak owner] in
            guard let owner else { return }
            if let savedName {
                owner.receivedFiles.append(savedName)
            }
            owner.activeFilename = nil
            owner.bytesReceived = 0
            owner.totalBytes = 0
            if let errorMessage {
                owner.lastError = errorMessage
            }
        }
    }

    private nonisolated static func sanitizedLeafFilename(_ raw: String) -> String {
        let leaf = URL(fileURLWithPath: raw).lastPathComponent
        if leaf.isEmpty || leaf == "." || leaf == ".." || leaf == "/" {
            return "usb-import-\(Int(Date().timeIntervalSince1970)).mp4"
        }
        return leaf
    }

    private nonisolated static func readExact(fd: Int32, count: Int, state: ListenerState) -> Data? {
        var result = Data(count: count)
        var offset = 0
        let ok = result.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < count {
                if state.isStopped { return false }
                let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        return ok ? result : nil
    }

    private nonisolated static func sendResponse(fd: Int32, status: KhuaUSBTransferProtocol.Status, message: String) {
        let msgData = Data(message.utf8)
        var payload = Data()
        payload.append(KhuaUSBTransferProtocol.responseMagic)
        payload.append(status.rawValue)
        var beLen = UInt32(msgData.count).bigEndian
        withUnsafeBytes(of: &beLen) { payload.append(contentsOf: $0) }
        payload.append(msgData)

        _ = payload.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.send(fd, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
            return sent
        }
    }

    private nonisolated static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        var val: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &val) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(bigEndian: val)
    }

    private nonisolated static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        var val: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &val) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 8))
        }
        return UInt64(bigEndian: val)
    }
}
