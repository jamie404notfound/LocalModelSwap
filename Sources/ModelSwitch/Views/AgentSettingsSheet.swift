import AppKit
import ModelSwitchCore
import SwiftUI

/// Direct provider/model/context rewrite for the agent configs, without a
/// server load or verification (the verified path is the switch flow). The
/// provider's URL/key/timeout come from the provider record and never change
/// here; each touched file is backed up first and unrelated keys preserved.
struct AgentSettingsSheet: View {
    @Environment(AppModel.self) private var model

    @State private var providerID: String = ""
    @State private var modelID: String = ""
    @State private var contextTokens: String = ""
    @State private var selectedTargets: Set<AgentTarget> = Set(AgentTarget.allCases)
    @State private var results: [AgentApplyResult]?
    @State private var errorMessage: String?

    private var provider: ProviderConfiguration? {
        model.provider(id: providerID)
    }

    private var orderedSelection: [AgentTarget] {
        AgentTarget.allCases.filter { selectedTargets.contains($0) }
    }

    private var knownModelIDs: [String] {
        var ids = model.scannedModelIDs(providerID: providerID)
        for id in provider?.knownModelIDs ?? [] where !ids.contains(id) {
            ids.append(id)
        }
        if let active = model.activeSettings,
           model.provider(id: providerID)?.normalizedBaseURL == active.normalizedBaseURL,
           !active.model.isEmpty,
           !ids.contains(active.model) {
            ids.append(active.model)
        }
        return ids
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Settings").font(.title2.weight(.semibold))
            Text("Points the selected agents at a provider's model right now — no load, no verify. Backups first; other keys preserved.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if model.providersList.isEmpty {
                Text("Add a provider in Manage Providers… first.")
                    .foregroundStyle(.orange)
            } else {
                Picker("Provider", selection: $providerID) {
                    ForEach(model.providersList) { item in
                        Text(item.name).tag(item.id)
                    }
                }
                .onChange(of: providerID) { _, _ in
                    applyProviderDefaults()
                }

                if let provider {
                    LabeledContent("Base URL", value: provider.normalizedBaseURL)
                        .font(.callout)
                    LabeledContent("API key", value: provider.maskedAPIKey)
                        .font(.callout)

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Model id").font(.caption).foregroundStyle(.secondary)
                            TextField("model id", text: $modelID)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }
                        Menu {
                            ForEach(knownModelIDs, id: \.self) { id in
                                Button(id) {
                                    modelID = id
                                    contextTokens = provider.contextTokens(for: id)
                                }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .help("Choose a scanned or manual model")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Context window (tokens)").font(.caption).foregroundStyle(.secondary)
                        TextField(provider.normalizedDefaultContext, text: $contextTokens)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 240)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Apply to").font(.caption).foregroundStyle(.secondary)
                        ForEach(AgentTarget.allCases, id: \.self) { target in
                            targetRow(target, provider: provider)
                        }
                    }

                    Text("Claude: env block. Pi/OpenCode: providers.localswap-* block + default model. A not-detected tool's config is created fresh.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }

                    if let results, !results.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Saved settings.")
                                .font(.callout)
                                .foregroundStyle(.green)
                            ForEach(Array(results.enumerated()), id: \.offset) { _, result in
                                Text("\(result.target.label): \(result.writtenFiles.map(\.path).joined(separator: ", ")) · backup \(result.backups.last?.lastPathComponent ?? "—")")
                                    .font(.caption2)
                                    .monospaced()
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            RestartReminder()
                        }
                    }

                    HStack {
                        Button("Copy reminder") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(model.restartReminder, forType: .string)
                        }
                        Spacer()
                        Button("Close") { model.dismissSheet() }
                            .keyboardShortcut(.cancelAction)
                        Button("Save settings") { save() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || selectedTargets.isEmpty
                                      || model.isBusy)
                    }
                }
            }

            if model.providersList.isEmpty {
                HStack {
                    Spacer()
                    Button("Close") { model.dismissSheet() }
                }
            }
        }
        .padding(22)
        .frame(width: 580)
        .onAppear {
            let initial = model.selectedProvider ?? model.activeProvider ?? model.providersList.first
            providerID = initial?.id ?? ""
            selectedTargets = Set(model.enabledTargets)
            applyProviderDefaults()
        }
    }

    @ViewBuilder
    private func targetRow(_ target: AgentTarget, provider: ProviderConfiguration) -> some View {
        let status = model.agentStatus[target]
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { selectedTargets.contains(target) },
                set: { on in
                    if on { selectedTargets.insert(target) } else { selectedTargets.remove(target) }
                    results = nil
                    errorMessage = nil
                }
            )) {
                Text(target.label).font(.callout)
            }
            .toggleStyle(.checkbox)

            Spacer(minLength: 4)

            if status?.installed == false && status?.binaryFound == false {
                Text("tool not found — config will be created")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if status?.installed == false {
                Text("no config yet — will be created")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let snapshot = status?.snapshot, !snapshot.model.isEmpty {
                Text(snapshot.model)
                    .font(.caption2)
                    .monospaced()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("not configured")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .help(target.scopeNote(toolProviderID: target == .claude ? nil : AgentProviderID.id(for: provider)))
    }

    private func save() {
        do {
            results = try model.applyAgentSettings(
                providerID: providerID,
                modelID: modelID,
                contextTokens: contextTokens,
                targets: orderedSelection
            )
            errorMessage = nil
        } catch {
            results = nil
            errorMessage = (error as? APIError)?.message
                ?? (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func applyProviderDefaults() {
        guard let provider else {
            modelID = ""
            contextTokens = ""
            return
        }

        let fallbackModel = model.selectedProvider?.id == provider.id
            ? model.selectedModel?.modelID
            : nil
        let modelCandidate = fallbackModel
            ?? (model.activeProvider?.id == provider.id ? model.activeSettings?.model : nil)
            ?? provider.knownModelIDs.first
            ?? ""

        modelID = modelCandidate
        contextTokens = modelCandidate.isEmpty ? provider.normalizedDefaultContext : provider.contextTokens(for: modelCandidate)
        results = nil
        errorMessage = nil
    }
}
