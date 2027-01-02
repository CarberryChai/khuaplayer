import SwiftUI

struct SettingsView: View {
    let libraryStore: LocalLibraryStore
    let appLockController: AppLockController
    let onOpenUSBImport: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Label("私密媒体总大小", systemImage: "internaldrive")
                        Spacer()
                        Text(
                            ByteCountFormatter.string(
                                fromByteCount: libraryStore.storageFootprint.totalAllocatedBytes,
                                countStyle: .file
                            )
                        )
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }

                    HStack {
                        Label("视频数量", systemImage: "film")
                        Spacer()
                        Text("\(libraryStore.storageFootprint.videoCount) 个")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    HStack {
                        Label("图片数量", systemImage: "photo")
                        Spacer()
                        Text("\(libraryStore.storageFootprint.imageCount) 个")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } header: {
                    Text("存储空间")
                } footer: {
                    Text("本地导入的视频和图片存储在 App 私有目录，不会显示在系统「文件」App，也不会计入 iCloud 备份。")
                }

                Section {
                    Toggle(
                        isOn: Binding(
                            get: { appLockController.isLockEnabled },
                            set: { next in
                                Task {
                                    await appLockController.setLockEnabled(next)
                                }
                            }
                        )
                    ) {
                        Label("\(appLockController.biometryDisplayName)解锁", systemImage: "faceid")
                    }
                    .disabled(appLockController.isAuthenticating)

                    if let authError = appLockController.lastAuthError {
                        Text(authError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("隐私与安全")
                } footer: {
                    Text("开启后，切到后台立即上锁，识别失败可回退设备密码；锁屏时自动停止播放并隐藏锁屏媒体信息。")
                }

                Section {
                    Button {
                        onOpenUSBImport()
                    } label: {
                        Label("从 Mac 数据线导入", systemImage: "cable.connector")
                    }
                } header: {
                    Text("导入视频")
                } footer: {
                    Text("通过 USB 数据线直连 Mac 传输视频，传输过程不经过 iCloud 或「文件」App。")
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                Task {
                    await libraryStore.refreshInBackground()
                }
            }
        }
    }
}
