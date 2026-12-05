import SwiftUI

struct ConnectServerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let serverStore: ServerStore

    @State private var serverProtocol: ServerProtocol = .smb
    @State private var name: String
    @State private var host: String
    @State private var portText = ""
    @State private var useTLS = true
    @State private var basePath = "/"
    @State private var isGuest = true
    @State private var username = ""
    @State private var password = ""
    @State private var domain = ""

    @State private var isTesting = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    init(initialName: String = "", initialHost: String = "", serverStore: ServerStore) {
        self.serverStore = serverStore
        _name = State(initialValue: initialName)
        _host = State(initialValue: initialHost)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Protocol") {
                    Picker("Protocol", selection: $serverProtocol) {
                        ForEach(ServerProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Server") {
                    TextField("Name (Optional)", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField(
                        serverProtocol == .smb ? "Host or IP (e.g. nas.local)" : "Host or URL (e.g. dav.example.com)",
                        text: $host
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                    TextField("Port (Optional)", text: $portText)
                        .keyboardType(.numberPad)

                    if serverProtocol == .webdav {
                        Toggle("Use HTTPS", isOn: $useTLS)
                        TextField("Path (e.g. /dav)", text: $basePath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("Authentication") {
                    Picker("Connect As", selection: $isGuest) {
                        Text("Guest").tag(true)
                        Text("Registered User").tag(false)
                    }
                    .pickerStyle(.segmented)

                    if !isGuest {
                        TextField("Username", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                        if serverProtocol == .smb {
                            TextField("Domain / Workgroup (Optional)", text: $domain)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }

                Section {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(statusIsError ? .red : .green)
                    }
                }
            }
            .navigationTitle("Connect to Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let (server, creds) = buildServerAndCredentials()
                        serverStore.save(server, credentials: creds)
                        dismiss()
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func buildServerAndCredentials() -> (SavedServer, ServerCredentials) {
        let parsed = ServerStore.normalizeConnectionInput(host, fallbackProtocol: serverProtocol)
        let explicitPort = Int(portText.trimmingCharacters(in: .whitespaces))
        let chosenPort = explicitPort ?? parsed.port
        let effectiveProto = host.contains("://") ? parsed.serverProtocol : serverProtocol
        let effectiveTLS = host.contains("://") ? parsed.useTLS : useTLS
        let effectivePath = host.contains("://") && parsed.basePath != "/" ? parsed.basePath : basePath

        let creds = isGuest
            ? ServerCredentials()
            : ServerCredentials(username: username, password: password, domain: domain)

        let server = SavedServer(
            name: name.isEmpty ? parsed.host : name,
            serverProtocol: effectiveProto,
            host: parsed.host,
            port: chosenPort,
            useTLS: effectiveTLS,
            basePath: effectivePath,
            username: creds.username
        )
        return (server, creds)
    }

    private func testConnection() async {
        isTesting = true
        statusMessage = nil
        defer { isTesting = false }

        let (server, creds) = buildServerAndCredentials()
        do {
            switch server.serverProtocol {
            case .smb:
                let shares = try await Smb2DirectoryClient().listShares(server: server, credentials: creds)
                statusIsError = false
                statusMessage = "Connected (\(shares.count) share(s) visible)."
            case .webdav:
                guard let url = server.webDAVBaseURL else {
                    throw WebDAVError.invalidURL
                }
                let entries = try await WebDAVDirectoryClient().listDirectory(url: url, credentials: creds)
                statusIsError = false
                statusMessage = "Connected (\(entries.count) item(s) listed)."
            }
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }
}
