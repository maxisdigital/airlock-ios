import SwiftUI
import UIKit
import AEPCore
import AEPAssurance

struct ContentView: View {
    @StateObject private var log = EventLog.shared
    @State private var customStateName = "testapp:home"
    @State private var customActionName = "button_tap"
    @State private var customContextKey = "screen_type"
    @State private var customContextValue = "main"
    @State private var assuranceURL = ""
    @State private var showAssuranceSheet = false
    @State private var showPayloadSheet = false
    @State private var payloadText = ""
    @State private var payloadJustSent = false
    @State private var logHeight: CGFloat = 96
    @GestureState private var dragDelta: CGFloat = 0

    private var effectiveLogHeight: CGFloat {
        max(48, logHeight - dragDelta)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controlPanel
                eventLogView
                    .frame(height: effectiveLogHeight)
            }
            .navigationTitle("Airlock Test Harness")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Assurance") { showAssuranceSheet = true }
                        .font(.caption)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Payload") { showPayloadSheet = true }
                        .font(.caption)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil
                        )
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
            }
            .sheet(isPresented: $showAssuranceSheet) {
                assuranceSheet
            }
            .sheet(isPresented: $showPayloadSheet) {
                payloadSheet
            }
        }
    }

    // MARK: - Control Panel

    private var controlPanel: some View {
        ScrollView {
            VStack(spacing: 16) {
                customFieldsSection
                trackStateSection
                trackActionSection
                lifecycleSection
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
    }

    private var customFieldsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom Values")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            HStack(spacing: 8) {
                HistoryTextField(label: "State name", placeholder: "State",
                                 text: $customStateName, historyKey: "stateName")
                HistoryTextField(label: "Action name", placeholder: "Action",
                                 text: $customActionName, historyKey: "actionName")
            }
            HStack(spacing: 8) {
                HistoryTextField(label: "Context key", placeholder: "Key",
                                 text: $customContextKey, historyKey: "contextKey")
                HistoryTextField(label: "Context value", placeholder: "Value",
                                 text: $customContextValue, historyKey: "contextValue")
            }
        }
    }

    private var trackStateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ActionButton(title: "trackState (custom)", color: .blue) {
                    saveHistory(key: "stateName", value: customStateName)
                    saveHistory(key: "contextKey", value: customContextKey)
                    saveHistory(key: "contextValue", value: customContextValue)
                    let data = contextData()
                    MobileCore.track(state: customStateName, data: data)
                    log.add("trackState: \(customStateName) \(formatData(data))")
                }
                ActionButton(title: "trackState (empty)", color: .blue) {
                    MobileCore.track(state: "testapp:empty", data: nil)
                    log.add("trackState: testapp:empty (no data)")
                }
            }
        }
    }

    private var trackActionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ActionButton(title: "trackAction (custom)", color: .green) {
                    saveHistory(key: "actionName", value: customActionName)
                    saveHistory(key: "contextKey", value: customContextKey)
                    saveHistory(key: "contextValue", value: customContextValue)
                    let data = contextData()
                    MobileCore.track(action: customActionName, data: data)
                    log.add("trackAction: \(customActionName) \(formatData(data))")
                }
                ActionButton(title: "trackAction (empty)", color: .green) {
                    MobileCore.track(action: "test_action", data: nil)
                    log.add("trackAction: test_action (no data)")
                }
            }
        }
    }

    private var lifecycleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ActionButton(title: "lifecycleStart", color: .orange) {
                    MobileCore.lifecycleStart(additionalContextData: ["manual": "true"])
                    log.add("lifecycleStart (manual)")
                }
                ActionButton(title: "lifecyclePause", color: .orange) {
                    MobileCore.lifecyclePause()
                    log.add("lifecyclePause")
                }
            }

            ActionButton(title: "Clear Cache & Quit", color: .red) {
                (UIApplication.shared.delegate as? AppDelegate)?.clearAdobeCache()
                exit(0)
            }
        }
    }

    // MARK: - Event Log

    private var isLogCollapsed: Bool { effectiveLogHeight <= 48 }

    private var eventLogView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Drag handle header
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 36, height: 4)
                    .padding(.top, 6)
                    .padding(.bottom, 4)

                HStack {
                    Text("Event Log")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Spacer()
                    Text("\(log.entries.count) events")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Button {
                        log.clear()
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 4)
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .background(Color(.systemBackground))
            .gesture(
                DragGesture()
                    .updating($dragDelta) { value, state, _ in
                        state = value.translation.height
                    }
                    .onEnded { value in
                        let newHeight = max(48, logHeight - value.translation.height)
                        withAnimation(.spring(response: 0.25)) {
                            logHeight = newHeight < 80 ? 48 : newHeight
                        }
                    }
            )
            .onTapGesture {
                if isLogCollapsed {
                    withAnimation(.spring(response: 0.3)) {
                        logHeight = 220
                    }
                }
            }

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(log.entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.timeString)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(entry.message)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .clipped()
    }

    // MARK: - Assurance

    private var assuranceSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("Paste the Assurance session URL (from the Assurance UI or QR code):")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                TextField("griffon://?adb_validation_sessionid=...", text: $assuranceURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal)

                Button("Connect") {
                    if let url = URL(string: assuranceURL) {
                        Assurance.startSession(url: url)
                        log.add("Assurance session started")
                    }
                    showAssuranceSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(assuranceURL.isEmpty)

                Spacer()
            }
            .padding(.top, 24)
            .navigationTitle("Adobe Assurance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAssuranceSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - Payload

    private var payloadSheet: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("Paste a JSON event payload with an \"action\" or \"state\" key and a \"contextdata\" dictionary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)

                JSONTextEditor(text: $payloadText)
                    .frame(maxHeight: .infinity)
                    .padding(8)
                    .background(Color(.systemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal)

                Button(payloadJustSent ? "Sent ✓" : "Track") {
                    if sendPayload() {
                        payloadJustSent = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            payloadJustSent = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(payloadText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.horizontal)
                .padding(.bottom)
            }
            .padding(.top, 16)
            .navigationTitle("Event Payload")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showPayloadSheet = false }
                }
            }
            .onAppear {
                if payloadText.isEmpty {
                    payloadText = """
                    {
                      "action": "only action",
                      "state": "or state",
                      "contextdata": {
                        "key": "value"
                      }
                    }
                    """
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Helpers

    private func contextData() -> [String: String] {
        var data: [String: String] = [:]
        if !customContextKey.isEmpty && !customContextValue.isEmpty {
            data[customContextKey] = customContextValue
        }
        return data
    }

    private func formatData(_ data: [String: String]) -> String {
        if data.isEmpty { return "(no data)" }
        return data.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }

    private func saveHistory(key: String, value: String) {
        guard !value.isEmpty else { return }
        var list = UserDefaults.standard.stringArray(forKey: "tf_history_\(key)") ?? []
        list.removeAll { $0 == value }
        list.insert(value, at: 0)
        UserDefaults.standard.set(Array(list.prefix(5)), forKey: "tf_history_\(key)")
    }

    /// Returns true if a track call was dispatched, false otherwise (used to
    /// gate the "Sent ✓" feedback flash on the Track button).
    private func sendPayload() -> Bool {
        guard let data = payloadText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            log.add("Payload: invalid JSON")
            return false
        }
        let rawContext = json["contextdata"] as? [String: Any]
                      ?? json["contextData"] as? [String: Any]
                      ?? [:]
        let contextData = rawContext.compactMapValues { $0 as? String }
        if let action = json["action"] as? String, !action.isEmpty {
            MobileCore.track(action: action, data: contextData.isEmpty ? nil : contextData)
            log.add("trackAction: \(action) from payload")
            return true
        } else if let state = json["state"] as? String, !state.isEmpty {
            MobileCore.track(state: state, data: contextData.isEmpty ? nil : contextData)
            log.add("trackState: \(state) from payload")
            return true
        } else {
            log.add("Payload: missing 'action' or 'state' key")
            return false
        }
    }
}

// MARK: - JSON Text Editor

/// SwiftUI's `TextEditor` doesn't expose the iOS smart-punctuation toggles, so
/// pasting/typing `"` gets auto-converted to `"` `"` — which then breaks
/// `JSONSerialization`. Wrap a UITextView so we can disable smart quotes,
/// smart dashes, and smart insert/delete explicitly.
struct JSONTextEditor: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.spellCheckingType = .no
        tv.keyboardType = .asciiCapable
        tv.backgroundColor = .clear
        tv.delegate = context.coordinator
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: JSONTextEditor
        init(_ parent: JSONTextEditor) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }
    }
}

// MARK: - History Text Field

struct HistoryTextField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    let historyKey: String

    private var history: [String] {
        UserDefaults.standard.stringArray(forKey: "tf_history_\(historyKey)") ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !history.isEmpty {
                    Menu {
                        ForEach(history, id: \.self) { value in
                            Button(value) { text = value }
                        }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - Reusable Button

struct ActionButton: View {
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .fontWeight(.medium)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .tint(color)
    }
}
