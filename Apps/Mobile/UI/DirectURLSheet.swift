import SwiftUI

struct DirectURLSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onOpen: (String, SPMediaSource) -> Void

    @State private var urlText = ""
    @State private var userAgentText = ""
    @State private var authHeaderText = ""
    @State private var validationError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Stream URL") {
                    TextField("https://example.com/video.mp4", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section("Optional HTTP Headers") {
                    TextField("Authorization (e.g. Basic ... or Bearer ...)", text: $authHeaderText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("User-Agent", text: $userAgentText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Open URL")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Play") {
                        openEnteredURL()
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func openEnteredURL() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            validationError = "Please enter a valid http:// or https:// URL."
            return
        }

        var headers: [String: String] = [:]
        let auth = authHeaderText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !auth.isEmpty { headers["Authorization"] = auth }
        let ua = userAgentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ua.isEmpty { headers["User-Agent"] = ua }

        guard let source = SPMediaSource.httpURL(url, headers: headers.isEmpty ? nil : headers) else {
            validationError = "Could not create network source for this URL."
            return
        }
        let title = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
        dismiss()
        onOpen(title, source)
    }
}
