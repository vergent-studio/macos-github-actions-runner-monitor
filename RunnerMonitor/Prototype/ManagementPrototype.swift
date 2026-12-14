// Throwaway feasibility prototype. Live discovery and GitHub reads, with in-memory edit previews.
import AppKit
import Foundation
import SwiftUI

private struct GitHubInventory: Sendable {
    var login = ""
    var organizations: [String] = []
    var repositories: [String] = []

    static func load() throws -> Self {
        guard let executable = ProcessInfo.processInfo.environment["RUNNER_MANAGEMENT_GH"] ?? CommandLine.arguments.dropFirst().first else {
            throw NSError(domain: "Prototype", code: 1, userInfo: [NSLocalizedDescriptionKey: "Run the prototype using its launch script to locate GitHub CLI."])
        }
        func query(_ arguments: [String]) throws -> Data {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "GitHub", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: SecretRedactor.redact(String(decoding: data, as: UTF8.self))])
            }
            return data
        }
        let login = String(decoding: try query(["api", "user", "--jq", ".login"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let organizations = String(decoding: try query(["api", "--paginate", "user/orgs", "--jq", ".[].login"]), as: UTF8.self).split(separator: "\n").map(String.init)
        let repositories = String(decoding: try query(["api", "--paginate", "user/repos?per_page=100", "--jq", ".[] | select(.permissions.admin == true) | .full_name"]), as: UTF8.self).split(separator: "\n").map(String.init)
        return Self(login: login, organizations: organizations, repositories: repositories)
    }
}

@main
private struct ManagementPrototypeApp: App {
    @State private var appState = AppState(autoStartLoop: false)
    var body: some Scene {
        WindowGroup("Manage Runners — Prototype") {
            ManagementPrototypeView(appState: appState)
                .frame(minWidth: 940, minHeight: 640)
        }
        .defaultSize(width: 1100, height: 780)
    }
}

private struct ManagementPrototypeView: View {
    @Bindable var appState: AppState
    @State private var inventory = GitHubInventory()
    @State private var selectedID: String?
    @State private var scope = "Organization"
    @State private var target = ""
    @State private var name = ""
    @State private var labels = ""
    @State private var group = ""
    @State private var installation = ""
    @State private var work = ""
    @State private var runAtLoad = true
    @State private var keepAlive = true
    @State private var throttle = 30
    @State private var loading = false
    @State private var feedback = ""
    @State private var preview = ""
    @State private var adding = false

    private var selected: Runner? { appState.runners.first { $0.id == selectedID } }
    private var targets: [String] { scope == "Organization" ? inventory.organizations : inventory.repositories }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Local runners").font(.title2.bold())
                    Spacer()
                    Button { newRunner() } label: { Image(systemName: "plus") }.help("Preview a new runner")
                }
                List(appState.runners, selection: $selectedID) { runner in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(runner.displayName).fontWeight(.medium)
                        Text(runner.status.displayTitle).foregroundStyle(.secondary)
                        Text(runner.registration?.repositoryDisplayName ?? runner.directoryName).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 7)
                    .tag(runner.id)
                }
                Text("Live local discovery").font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(minWidth: 270, idealWidth: 310, maxWidth: 400)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(adding ? "Add runner" : "Edit runner").font(.largeTitle.bold())
                    Text("Prototype · Live inventory · Edits previewed in memory")
                        .font(.callout).foregroundStyle(.secondary)
                    GroupBox("GitHub account and registration") {
                        Form {
                            LabeledContent("Account", value: inventory.login.isEmpty ? "Loading…" : inventory.login)
                            Picker("Scope", selection: $scope) {
                                Text("Organization").tag("Organization")
                                Text("Repository").tag("Repository")
                            }
                            Picker("Target", selection: $target) {
                                Text("Choose a target").tag("")
                                ForEach(targets, id: \.self) { Text($0).tag($0) }
                            }
                            TextField("Runner name", text: $name)
                            TextField("Custom labels", text: $labels, prompt: Text("Read from GitHub during implementation"))
                            TextField("Runner group", text: $group, prompt: Text("Available groups require target permission"))
                        }.padding(10)
                    }
                    GroupBox("Local installation") {
                        Form {
                            TextField("Installation directory", text: $installation)
                            TextField("Work directory", text: $work)
                            Toggle("Start at login", isOn: $runAtLoad)
                            Toggle("Keep runner service running", isOn: $keepAlive)
                            Stepper("Restart throttle · \(throttle) seconds", value: $throttle, in: 1...300)
                        }.padding(10)
                    }
                    HStack {
                        Button("Preview changes") { makePreview(removal: false) }.buttonStyle(.borderedProminent)
                        Button("Preview removal", role: .destructive) { makePreview(removal: true) }.disabled(adding || selected == nil)
                        Spacer()
                        if loading { ProgressView().controlSize(.small) }
                        Button("Refresh live data") { Task { await refresh() } }.disabled(loading)
                    }
                    Text(feedback).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    if !preview.isEmpty {
                        GroupBox("Operation preview") {
                            Text(preview).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10)
                        }
                    }
                }.padding(24)
            }
        }
        .onChange(of: selectedID) { _, _ in loadSelection() }
        .onChange(of: scope) { _, _ in target = "" }
        .task { await refresh() }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        await appState.performRefresh()
        if selectedID == nil { selectedID = appState.runners.first?.id; loadSelection() }
        do {
            inventory = try await Task.detached { try GitHubInventory.load() }.value
            feedback = "Read \(appState.runners.count) local runners, \(inventory.organizations.count) organizations and \(inventory.repositories.count) administrable repositories. Account · \(inventory.login)."
        } catch {
            feedback = "Local discovery completed. GitHub read failed · \(error.localizedDescription)"
        }
    }

    private func loadSelection() {
        guard let runner = selected else { return }
        adding = false
        name = runner.displayName
        installation = runner.directoryURL.path
        let workFolder = runner.registration?.workFolder ?? "_work"
        work = workFolder.hasPrefix("/") ? workFolder : runner.directoryURL.appendingPathComponent(workFolder).path
        let registrationTarget = runner.registration?.repositoryDisplayName ?? ""
        scope = registrationTarget.contains("/") ? "Repository" : "Organization"
        target = registrationTarget
        runAtLoad = runner.serviceConfig?.runAtLoad ?? false
        keepAlive = runner.serviceConfig?.keepAlive ?? false
        throttle = runner.serviceConfig?.throttleInterval ?? 30
        labels = ""
        group = ""
        preview = ""
    }

    private func newRunner() {
        selectedID = nil
        adding = true
        name = ""
        installation = URL(fileURLWithPath: (appState.discoveryRootPath as NSString).expandingTildeInPath).appendingPathComponent("runner-new").path
        work = URL(fileURLWithPath: installation).appendingPathComponent("_work").path
        target = ""
        labels = ""
        group = ""
        runAtLoad = true
        keepAlive = true
        throttle = 30
        preview = ""
    }

    private func makePreview(removal: Bool) {
        if removal {
            preview = "Remove \(name)\nGitHub target · \(selected?.registration?.repositoryDisplayName ?? target)\nLocal installation · \(installation)\nWork files · \(work)\nRegistration, service and file removal choices require individual confirmation in the full implementation."
            return
        }
        guard !target.isEmpty, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            preview = "Choose a target and enter the runner name."
            return
        }
        let busy = selected?.status == .busy
        preview = "\(adding ? "Install and register" : "Update") · \(name)\nAccount · \(inventory.login)\n\(scope) · \(target)\nInstallation · \(installation)\nWork directory · \(work)\nCustom labels · \(labels.isEmpty ? "Awaiting remote metadata" : labels)\nGroup · \(group.isEmpty ? "Awaiting remote metadata" : group)\nRunAtLoad · \(runAtLoad)\nKeepAlive · \(keepAlive)\nThrottle · \(throttle)s\nActivity · \(busy ? "Current job must finish before disruptive changes" : "Recheck before applying")\nPreview completed."
    }
}
