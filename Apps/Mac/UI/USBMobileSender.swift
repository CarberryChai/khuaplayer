#if !SP_APP_STORE
import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

enum USBMuxBridgeError: LocalizedError {
    case daemonUnavailable
    case noUSBDeviceFound
    case connectRefused
    case protocolFailure(String)

    var errorDescription: String? {
        switch self {
        case .daemonUnavailable:
            return "Unable to reach Apple USB device service (/var/run/usbmuxd)."
        case .noUSBDeviceFound:
            return "No USB-connected iPhone or iPad found. Plug in via cable, unlock iPhone, and tap Trust."
        case .connectRefused:
            return "iPhone is not listening yet. Open Khua -> Settings -> Mac USB Import on iPhone first."
        case .protocolFailure(let msg):
            return msg
        }
    }
}

struct ConnectedUSBDevice: Sendable {
    let deviceID: Int
    let serialNumber: String
}

private enum USBMuxClient {
    static let socketPath = "/var/run/usbmuxd"
    static let transferPort: UInt16 = 23456
    static let protoPlist: UInt32 = 1
    static let msgPlist: UInt32 = 8

    static func listUSBDevices() throws -> [ConnectedUSBDevice] {
        let fd = try connectUnixSocket()
        defer { Darwin.close(fd) }

        let req: [String: Any] = [
            "MessageType": "ListDevices",
            "ClientVersionString": "khua-mac",
            "ProgName": "KhuaPlayer",
            "kLibUSBMuxVersion": 3
        ]
        try sendPlistPacket(fd: fd, payload: req, tag: 1)
        let resp = try readPlistPacket(fd: fd)
        guard let list = resp["DeviceList"] as? [[String: Any]] else {
            return []
        }

        var result: [ConnectedUSBDevice] = []
        for entry in list {
            guard let deviceID = entry["DeviceID"] as? Int,
                  let props = entry["Properties"] as? [String: Any],
                  (props["ConnectionType"] as? String) == "USB"
            else { continue }
            let serial = (props["SerialNumber"] as? String) ?? ""
            result.append(ConnectedUSBDevice(deviceID: deviceID, serialNumber: serial))
        }
        return result
    }

    static func openTunnel(deviceID: Int, port: UInt16 = transferPort) throws -> Int32 {
        let fd = try connectUnixSocket()
        let req: [String: Any] = [
            "MessageType": "Connect",
            "DeviceID": deviceID,
            "PortNumber": Int(port.bigEndian),
            "ClientVersionString": "khua-mac",
            "ProgName": "KhuaPlayer",
            "kLibUSBMuxVersion": 3
        ]
        do {
            try sendPlistPacket(fd: fd, payload: req, tag: 2)
            let resp = try readPlistPacket(fd: fd)
            let code = (resp["Number"] as? Int) ?? -1
            if code != 0 {
                Darwin.close(fd)
                if code == 3 {
                    throw USBMuxBridgeError.connectRefused
                }
                throw USBMuxBridgeError.protocolFailure("usbmuxd Connect failed (\(code)).")
            }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func streamFile(
        url: URL,
        to fd: Int32,
        onProgress: @Sendable (Int64, Int64) -> Void
    ) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else {
            throw USBMuxBridgeError.protocolFailure("Empty file cannot be transferred.")
        }

        let nameData = Data(url.lastPathComponent.utf8)
        var header = Data("KHUAUSB1".utf8)
        var beNameLen = UInt32(nameData.count).bigEndian
        var beFileSize = fileSize.bigEndian
        withUnsafeBytes(of: &beNameLen) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &beFileSize) { header.append(contentsOf: $0) }
        header.append(nameData)
        try writeAll(fd: fd, data: header)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var sent: Int64 = 0
        let total = Int64(fileSize)
        onProgress(0, total)

        while true {
            let chunk = try handle.read(upToCount: 65536) ?? Data()
            if chunk.isEmpty { break }
            try writeAll(fd: fd, data: chunk)
            sent += Int64(chunk.count)
            onProgress(sent, total)
        }

        let respHdr = try readExact(fd: fd, count: 9)
        guard respHdr.prefix(4) == Data("KRES".utf8) else {
            throw USBMuxBridgeError.protocolFailure("Unexpected response from iPhone.")
        }
        let status = respHdr[4]
        let msgLen = Int(readUInt32BE(respHdr, offset: 5))
        let msgData = msgLen > 0 ? (try readExact(fd: fd, count: msgLen)) : Data()
        let msg = String(data: msgData, encoding: .utf8) ?? ""
        guard status == 0 else {
            throw USBMuxBridgeError.protocolFailure(msg.isEmpty ? "iPhone rejected file (\(status))." : msg)
        }
        return msg.isEmpty ? url.lastPathComponent : msg
    }

    private static func connectUnixSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw USBMuxBridgeError.daemonUnavailable
        }
        var noSigPipe: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            throw USBMuxBridgeError.daemonUnavailable
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            bytes.withUnsafeBytes { srcPtr in
                rawPtr.copyMemory(from: srcPtr)
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw USBMuxBridgeError.daemonUnavailable
        }
        return fd
    }

    private static func sendPlistPacket(fd: Int32, payload: [String: Any], tag: UInt32) throws {
        let body = try PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
        var packet = Data()
        var leLength = UInt32(16 + body.count).littleEndian
        var leProto = protoPlist.littleEndian
        var leMsg = msgPlist.littleEndian
        var leTag = tag.littleEndian
        withUnsafeBytes(of: &leLength) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &leProto) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &leMsg) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &leTag) { packet.append(contentsOf: $0) }
        packet.append(body)
        try writeAll(fd: fd, data: packet)
    }

    private static func readPlistPacket(fd: Int32) throws -> [String: Any] {
        let hdr = try readExact(fd: fd, count: 16)
        let length = Int(readUInt32LE(hdr, offset: 0))
        guard length >= 16 else {
            throw USBMuxBridgeError.protocolFailure("Malformed usbmuxd reply.")
        }
        let body = try readExact(fd: fd, count: length - 16)
        guard let plist = try PropertyListSerialization.propertyList(from: body, options: [], format: nil) as? [String: Any] else {
            throw USBMuxBridgeError.protocolFailure("Non-dictionary usbmuxd reply.")
        }
        return plist
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw USBMuxBridgeError.protocolFailure("USB connection closed unexpectedly.")
                }
                sent += n
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        var result = Data(count: count)
        var offset = 0
        try result.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < count {
                let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw USBMuxBridgeError.protocolFailure("USB connection closed while reading response.")
                }
                offset += n
            }
        }
        return result
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        var val: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &val) { data.copyBytes(to: $0, from: offset..<(offset + 4)) }
        return UInt32(littleEndian: val)
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        var val: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &val) { data.copyBytes(to: $0, from: offset..<(offset + 4)) }
        return UInt32(bigEndian: val)
    }
}

@MainActor
final class USBMobileSenderController {
    static let shared = USBMobileSenderController()

    private var progressPanel: NSPanel?
    private var statusField: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var isTransferring = false

    private init() {}

    func presentSendPanel() {
        guard !isTransferring else {
            progressPanel?.makeKeyAndOrderFront(nil)
            return
        }

        let devices: [ConnectedUSBDevice]
        do {
            devices = try USBMuxClient.listUSBDevices()
        } catch {
            showAlert(title: "USB Transfer Unavailable", message: error.localizedDescription)
            return
        }

        guard let targetDevice = devices.first else {
            showAlert(
                title: "No iPhone Found",
                message: USBMuxBridgeError.noUSBDeviceFound.localizedDescription
            )
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .audiovisualContent, .mpeg4Movie, .quickTimeMovie]
        panel.prompt = "Send to iPhone"
        panel.message = "Select video files to send over USB to Khua on iPhone (\(targetDevice.serialNumber))."

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        startTransfer(urls: panel.urls, device: targetDevice)
    }

    private func startTransfer(urls: [URL], device: ConnectedUSBDevice) {
        isTransferring = true
        showProgressWindow(initialStatus: "Connecting to iPhone over USB...")

        let sender = self
        Task.detached(priority: .userInitiated) {
            var importedNames: [String] = []
            do {
                for (index, url) in urls.enumerated() {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    let fd = try USBMuxClient.openTunnel(deviceID: device.deviceID)
                    defer { Darwin.close(fd) }

                    let savedName = try USBMuxClient.streamFile(url: url, to: fd) { sent, total in
                        let fraction = total > 0 ? Double(sent) / Double(total) : 0
                        let status = "(\(index + 1)/\(urls.count)) \(url.lastPathComponent)"
                        Task { @MainActor in
                            sender.updateProgressWindow(status: status, fraction: fraction)
                        }
                    }
                    importedNames.append(savedName)
                }

                await MainActor.run {
                    sender.closeProgressWindow()
                    sender.isTransferring = false
                    sender.showAlert(
                        title: "Transfer Complete",
                        message: "Imported \(importedNames.count) video(s) into Khua private vault on iPhone:\n" + importedNames.joined(separator: "\n")
                    )
                }
            } catch {
                await MainActor.run {
                    sender.closeProgressWindow()
                    sender.isTransferring = false
                    sender.showAlert(title: "USB Transfer Failed", message: error.localizedDescription)
                }
            }
        }
    }

    private func showProgressWindow(initialStatus: String) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Send to iPhone via USB"
        panel.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 110))
        let label = NSTextField(labelWithString: initialStatus)
        label.frame = NSRect(x: 20, y: 66, width: 340, height: 22)
        label.lineBreakMode = .byTruncatingMiddle

        let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 34, width: 340, height: 20))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = 0

        content.addSubview(label)
        content.addSubview(bar)
        panel.contentView = content
        panel.makeKeyAndOrderFront(nil)

        self.progressPanel = panel
        self.statusField = label
        self.progressBar = bar
    }

    private func updateProgressWindow(status: String, fraction: Double) {
        statusField?.stringValue = status
        progressBar?.doubleValue = fraction
    }

    private func closeProgressWindow() {
        progressPanel?.close()
        progressPanel = nil
        statusField = nil
        progressBar = nil
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
#endif
