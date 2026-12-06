import SwiftUI

struct USBTransferSheet: View {
    let libraryStore: LocalLibraryStore
    let appLockController: AppLockController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var receiver: USBTransferReceiver
    @State private var startError: String?

    init(libraryStore: LocalLibraryStore, appLockController: AppLockController) {
        self.libraryStore = libraryStore
        self.appLockController = appLockController
        _receiver = State(initialValue: USBTransferReceiver(libraryStore: libraryStore))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("接收状态") {
                    HStack {
                        Image(systemName: receiver.isListening ? "cable.connector" : "exclamationmark.triangle")
                            .foregroundStyle(receiver.isListening ? Color.green : Color.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(receiver.isListening ? "等待 Mac 数据线传输" : "接收服务未启动")
                                .font(.headline)
                            Text("本地隧道端口 127.0.0.1:\(receiver.listeningPort)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let startError {
                        Text(startError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let lastError = receiver.lastError {
                        Text(lastError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if let activeName = receiver.activeFilename, receiver.totalBytes > 0 {
                    Section("正在接收") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(activeName)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            ProgressView(
                                value: Double(receiver.bytesReceived),
                                total: Double(receiver.totalBytes)
                            )
                            Text(
                                "\(ByteCountFormatter.string(fromByteCount: receiver.bytesReceived, countStyle: .file)) / " +
                                "\(ByteCountFormatter.string(fromByteCount: receiver.totalBytes, countStyle: .file))"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("Mac 端操作方式") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. 用 USB 数据线连接 iPhone 与 Mac，并保持本页面打开。")
                        Text("2. 在 Mac 版 Khua 菜单点击「文件 -> 通过数据线发送到 iPhone…」。")
                        Text("3. 或在 Mac 终端运行 Scripts/khua_usb_send.py 发送视频，导入后仅存在 App 私密目录，不会出现在系统「文件」App。")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                if !receiver.receivedFiles.isEmpty {
                    Section("本次已导入 (\(receiver.receivedFiles.count))") {
                        ForEach(receiver.receivedFiles, id: \.self) { name in
                            Label(name, systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle("Mac 数据线导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            startReceiver()
        }
        .onDisappear {
            receiver.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                receiver.stop()
                dismiss()
            }
        }
        .onChange(of: appLockController.isLocked) { _, locked in
            if locked {
                receiver.stop()
                dismiss()
            }
        }
    }

    private func startReceiver() {
        do {
            try receiver.start()
            startError = nil
        } catch {
            startError = error.localizedDescription
        }
    }
}
