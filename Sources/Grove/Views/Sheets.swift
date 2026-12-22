import SwiftUI

struct TrashSheet: View {
    @Environment(GroveStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var plan: TrashPlan

    @State private var working = false
    @State private var keepFiles = true

    var body: some View {
        @Bindable var store = store
        let warningCount = plan.warningCount(keepingFiles: keepFiles)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                IconTile(symbol: plan.onlyForgetsMissing ? "questionmark.folder.fill" : "trash.fill",
                         tint: plan.onlyForgetsMissing ? .gray : .red, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title3.weight(.semibold))
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)

            if warningCount > 0 {
                Label {
                    Text("\(store.count(warningCount, "item")) \(warningCount == 1 ? "has" : "have") work that may not exist anywhere else. Check the notes below before continuing.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.orange.opacity(0.1), in: .rect(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            List {
                ForEach(plan.entries) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        IconTile(kind: entry.item.kind, missing: entry.item.isMissing, size: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.item.name).fontWeight(.medium)
                                if let note = entry.note {
                                    Text(note).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let size = entry.item.size, plan.folders.contains(entry.item.path) {
                                    Text(size.bytesLabel).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            Text(entry.item.displayPath)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            ForEach(entry.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            if !entry.keeps.isEmpty {
                                if keepFiles {
                                    Label("Keeps \(store.fileList(entry.keeps)) for when you clone it again", systemImage: "key.fill")
                                        .font(.caption)
                                        .foregroundStyle(.teal)
                                } else {
                                    Label("Ignored files a clone won't bring back: \(store.fileList(entry.keeps))", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds()
            .frame(height: listHeight)
            .padding(.horizontal, 20)

            if !plan.onlyForgetsMissing {
                VStack(alignment: .leading, spacing: 8) {
                    if plan.canKeepFiles {
                        Toggle("Keep ignored files like .env, and offer them back if you clone this again", isOn: $keepFiles)
                    }
                    Toggle(isOn: $store.backupBeforeRemoving) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Save a backup archive first")
                            Text("Code only, without dependencies, build output, or git history. Saved in \(store.backupDisplay).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .font(.callout)
                .disabled(working)
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            HStack {
                if let status = store.backupStatus {
                    ProgressView().controlSize(.small)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if !plan.onlyForgetsMissing {
                    Text("Undo with ⌘Z, or use Put Back in the Trash.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button(role: .destructive) {
                    working = true
                    let backup = store.backupBeforeRemoving && !plan.onlyForgetsMissing
                    Task {
                        await store.performTrash(plan, keepingFiles: keepFiles,
                                                 backingUpTo: backup ? URL(fileURLWithPath: store.backupFolder) : nil)
                    }
                } label: {
                    Text(plan.onlyForgetsMissing ? "Forget" : "Move to Trash")
                        .frame(minWidth: 100)
                }
                .keyboardShortcut(warningCount == 0 ? .defaultAction : nil)
                .buttonStyle(.borderedProminent)
                .tint(plan.onlyForgetsMissing ? .accentColor : .red)
                .disabled(working)
            }
            .padding(20)
        }
        .frame(width: 560)
        // Once a backup starts, the removal follows it; closing the sheet wouldn't stop either.
        .interactiveDismissDisabled(working)
    }

    private var listHeight: CGFloat {
        let rows = plan.entries.reduce(CGFloat(0)) { $0 + 50 + CGFloat($1.warnings.count + ($1.keeps.isEmpty ? 0 : 1)) * 17 }
        return min(340, rows + 8)
    }

    private var title: String {
        let n = plan.entries.count
        if plan.onlyForgetsMissing { return "Forget \(store.count(n, "missing worktree"))?" }
        return n == 1 ? "Move “\(plan.entries[0].item.name)” to the Trash?" : "Move \(n) items to the Trash?"
    }

    private var subtitle: String {
        if plan.onlyForgetsMissing {
            return "Their folders are already gone. Grove clears git's records of them so their branches can be checked out again."
        }
        var text = plan.bytes > 0 ? "This frees \(plan.bytes.bytesLabel) once you empty the Trash." : "You can put everything back from the Trash."
        if plan.entries.contains(where: { $0.note != nil }) {
            text += " Worktrees of a removed repository go with it, since they can't work without it."
        }
        return text
    }
}

struct BranchCleanupSheet: View {
    @Environment(GroveStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var plan: BranchPlan

    @State private var chosen: [String: Set<String>] = [:]
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                IconTile(symbol: "scissors", tint: .purple, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Clean Up Branches").font(.title3.weight(.semibold))
                    Text("These local branches are merged into the default branch, or track a remote branch that was deleted — usually after its pull request was merged. Branches checked out in a worktree aren't listed.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)

            if plan.groups.isEmpty {
                ContentUnavailableView("No Stale Branches", systemImage: "checkmark.circle", description: Text("Every local branch is still in use."))
                    .frame(height: 200)
            } else {
                List {
                    ForEach(plan.groups) { group in
                        Section {
                            ForEach(group.branches) { branch in
                                Toggle(isOn: binding(group.id, branch.name)) {
                                    HStack(spacing: 8) {
                                        Text(branch.name)
                                            .font(.callout.monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        if branch.upstreamGone {
                                            Pill(text: "Remote deleted", symbol: nil, tint: .purple)
                                        } else {
                                            Pill(text: "Merged", symbol: nil, tint: .green)
                                        }
                                        Text(branch.date?.relativeLabel ?? "")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 90, alignment: .trailing)
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                        } header: {
                            HStack {
                                IconTile(kind: .repository, size: 16)
                                Text(group.repository.name)
                                Spacer()
                                Button(allChosen(group) ? "Deselect All" : "Select All") {
                                    chosen[group.id] = allChosen(group) ? [] : Set(group.branches.map(\.name))
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                }
                .listStyle(.bordered)
                .frame(height: min(400, CGFloat(plan.total) * 30 + CGFloat(plan.groups.count) * 40 + 12))
                .padding(.horizontal, 20)
            }

            HStack {
                Text("Undo with ⌘Z. Each branch's last commit is kept so it can be restored.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    working = true
                    Task { await store.deleteBranches(chosen, from: plan) }
                } label: {
                    Text(total == 0 ? "Delete" : "Delete \(store.count(total, "Branch"))")
                        .frame(minWidth: 100)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(total == 0 || working)
            }
            .padding(20)
        }
        .frame(width: 600)
        .onAppear {
            chosen = Dictionary(uniqueKeysWithValues: plan.groups.map { ($0.id, Set($0.branches.map(\.name))) })
        }
    }

    private var total: Int { chosen.values.reduce(0) { $0 + $1.count } }

    private func allChosen(_ group: BranchPlan.Group) -> Bool {
        (chosen[group.id]?.count ?? 0) == group.branches.count
    }

    private func binding(_ repo: String, _ branch: String) -> Binding<Bool> {
        Binding(
            get: { chosen[repo]?.contains(branch) ?? false },
            set: { on in
                var set = chosen[repo] ?? []
                if on { set.insert(branch) } else { set.remove(branch) }
                chosen[repo] = set
            }
        )
    }
}
