import DockhandAPI
import SwiftUI

struct StackTag: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var color: String

    static func normalized(_ raw: String) -> String? {
        let value = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard (1...32).contains(value.count), value.wholeMatch(of: /[a-zA-Z0-9 _.\/-]+/) != nil else { return nil }
        return value
    }

    static let palette: [String: Int] = [
        "slate": 0x64748b,
        "graphite": 0x334155,
        "ruby": 0xe11d48,
        "red": 0xef4444,
        "coral": 0xfb7185,
        "orange": 0xf97316,
        "amber": 0xf59e0b,
        "gold": 0xeab308,
        "lime": 0x84cc16,
        "green": 0x22c55e,
        "emerald": 0x10b981,
        "forest": 0x15803d,
        "teal": 0x14b8a6,
        "cyan": 0x06b6d4,
        "sky": 0x0ea5e9,
        "blue": 0x3b82f6,
        "indigo": 0x6366f1,
        "royal": 0x4338ca,
        "violet": 0x8b5cf6,
        "purple": 0xa855f7,
        "grape": 0x7e22ce,
        "fuchsia": 0xd946ef,
        "magenta": 0xc026d3,
        "pink": 0xec4899,
    ]

    static func tint(_ key: String) -> Color {
        let rgb = palette[key] ?? 0x64748b
        return Color(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct StackTags: Sendable {
    struct Catalog: Decodable { let tags: [StackTag] }
    var catalog: [StackTag] = []
    var assignments: [String: [Int]] = [:]

    func visible(on stack: Components.Schemas.StackSummary) -> [StackTag] {
        let ids = Set(assignments[stack.name] ?? [])
        var result = catalog.filter { ids.contains($0.id) }
        for label in stack.labelTags ?? [] {
            guard !result.contains(where: { $0.name.caseInsensitiveCompare(label.name) == .orderedSame }) else { continue }
            let known = catalog.first { $0.name.caseInsensitiveCompare(label.name) == .orderedSame }
            result.append(known ?? StackTag(id: -result.count - 1, name: label.name, color: label.color ?? "slate"))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

extension DockhandService {
    func stackTags(environmentID: Int) async throws -> StackTags {
        async let catalog = stackResource(StackTags.Catalog.self, path: "api/tags")
        async let assignments = stackResource([String: [Int]].self, path: "api/stack-tags", environmentID: environmentID)
        return try await StackTags(catalog: catalog.tags.sorted { $0.name.lowercased() < $1.name.lowercased() },
                                   assignments: assignments)
    }

    func saveTag(_ tag: StackTag, delete: Bool = false) async throws {
        struct Change: Encodable { let name: String; let color: String }
        struct Response: Decodable { let success: Bool }
        let body = try JSONEncoder().encode(Change(name: tag.name, color: tag.color))
        if tag.id == 0 && !delete {
            _ = try await stackResource(StackTag.self, path: "api/tags", method: "POST", body: body)
        } else {
            guard tag.id > 0 else { throw DockhandServiceError.invalidResponse }
            let result = try await stackResource(Response.self, path: "api/tags/\(tag.id)",
                                                 method: delete ? "DELETE" : "PUT", body: delete ? nil : body)
            guard result.success else { throw DockhandServiceError.invalidResponse }
        }
    }

    func setTag(_ id: Int, assigned: Bool, stack: String, environmentID: Int,
                current: @MainActor @Sendable () -> Bool) async throws {
        struct Assignment: Codable { var tagIds: [Int] }
        guard !stack.isEmpty, !stack.contains("/"), stack != ".", stack != "..", id > 0 else {
            throw DockhandServiceError.invalidResponse
        }
        let path = "api/stacks/\(stack)/tags"
        let snapshot = try await stackResource(Assignment.self, path: path, environmentID: environmentID)
        var ids = Set(snapshot.tagIds)
        if assigned { ids.insert(id) } else { ids.remove(id) }
        guard ids != Set(snapshot.tagIds) else { return }
        try Task.checkCancellation()
        guard await current() else { throw CancellationError() }
        let saved = try await stackResource(Assignment.self, path: path, environmentID: environmentID,
                                            method: "PUT", body: JSONEncoder().encode(Assignment(tagIds: ids.sorted())))
        guard Set(saved.tagIds) == ids else { throw DockhandServiceError.invalidResponse }
    }
}

struct StackTagBadges: View {
    let tags: [StackTag]
    var body: some View {
        if !tags.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack { badges }.fixedSize()
                VStack(alignment: .leading) { badges }
            }
        }
    }

    private var badges: some View {
        ForEach(tags, id: \.name) { tag in
            let tint = StackTag.tint(tag.color)
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(tag.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.15), in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct StackTagManager: View {
    let appModel: AppModel
    let store: StacksStore
    let scope: DockhandConnectionScope
    var stack: Components.Schemas.StackSummary?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: StackTag?
    @State private var deletion: StackTag?
    @State private var busy = false
    @State private var message: String?
    @State private var tags = StackTags()
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List {
                if let message { Text(message).foregroundStyle(.red) }
                if let labels = stack?.labelTags, !labels.isEmpty {
                    Section {
                        ForEach(labels, id: \.name) { Text($0.name) }
                    } header: { Text("Compose labels") } footer: {
                        Text("Edit dockhand.tags in Compose to change these labels.")
                    }
                }
                Section {
                    ForEach(tags.catalog) { tag in
                        HStack {
                            if let stack {
                                let assigned = tags.assignments[stack.name]?.contains(tag.id) == true
                                Button {
                                    run { service, env in
                                        try await service.setTag(tag.id, assigned: !assigned, stack: stack.name,
                                                                 environmentID: env) { appModel.isCurrentScope(scope) }
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        tagName(tag)
                                        Spacer()
                                        Image(systemName: assigned ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(assigned ? Color.accentColor : Color.secondary)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(assigned ? .isSelected : [])
                            } else {
                                tagName(tag)
                                Spacer()
                            }
                            Menu {
                                Button("Edit", systemImage: "pencil") { draft = tag }
                                Button("Delete", systemImage: "trash", role: .destructive) { deletion = tag }
                            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44) }
                            .accessibilityLabel(tag.name)
                        }
                    }
                    if loaded {
                        Button("New tag", systemImage: "plus") { draft = StackTag(id: 0, name: "", color: "blue") }
                    } else if !busy {
                        Button("Retry") { run() }
                    }
                } header: { Text("Server tags") } footer: {
                    Text("Editing or deleting a tag affects all stacks and containers on this server.")
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle(stack?.name ?? String(localized: "Tags"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(busy) }
            .sheet(item: $draft) { item in
                TagEditor(tag: item, catalog: tags.catalog) { updated in
                    run { service, _ in try await service.saveTag(updated) }
                }
            }
            .alert("Delete server tag?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                   presenting: deletion) { tag in
                Button("Delete", role: .destructive) {
                    Task {
                        guard await AppLock.shared.authorizeSensitiveAction() else { return }
                        run { service, _ in try await service.saveTag(tag, delete: true) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { tag in
                Text("Delete “\(tag.name)” from the entire server?")
            }
        }
        .interactiveDismissDisabled(busy)
        .onAppear { if !loaded { run() } }
        .onChange(of: appModel.connectionScope) { dismiss() }
    }

    private func tagName(_ tag: StackTag) -> some View {
        HStack(spacing: 12) {
            Circle().fill(StackTag.tint(tag.color)).frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(tag.name).font(.body).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func run(_ change: ((DockhandService, Int) async throws -> Void)? = nil) {
        guard !busy, let url = appModel.normalizedBaseURL, let env = scope.environmentID,
              appModel.isCurrentScope(scope) else { return }
        let service = appModel.service(baseURL: url)
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            guard appModel.isCurrentScope(scope) else { return }
            do {
                try await change?(service, env)
                guard appModel.isCurrentScope(scope) else { return }
                tags = try await service.stackTags(environmentID: env)
                loaded = true
            } catch {
                message = error.dockhandUserFacingMessage
                loaded = false
                tags = StackTags()
            }
            if change != nil && appModel.isCurrentScope(scope) { await store.load(appModel: appModel) }
        }
    }
}

private struct TagEditor: View {
    @State var tag: StackTag
    let catalog: [StackTag]
    let save: (StackTag) -> Void
    @Environment(\.dismiss) private var dismiss

    private var validName: String? {
        guard let value = StackTag.normalized(tag.name),
              !catalog.contains(where: { $0.id != tag.id && $0.name.caseInsensitiveCompare(value) == .orderedSame })
        else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $tag.name).autocorrectionDisabled()
                } footer: {
                    Text("Use a unique name with up to 32 letters (A–Z), digits, spaces or _ . / -")
                }
                Section("Color") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 42))]) {
                        ForEach(StackTag.palette.keys.sorted(), id: \.self) { key in
                            Button {
                                tag.color = key
                            } label: {
                                Circle().fill(StackTag.tint(key)).frame(width: 36, height: 36)
                                    .overlay { if key == tag.color { Image(systemName: "checkmark").foregroundStyle(.white) } }
                            }.buttonStyle(.plain).accessibilityLabel(key)
                        }
                    }
                }
            }
            .navigationTitle(tag.id == 0 ? String(localized: "New tag") : String(localized: "editTag.title", defaultValue: "Edit tag"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let validName else { return }
                        tag.name = validName
                        save(tag)
                        dismiss()
                    }.disabled(validName == nil)
                }
            }
        }
    }
}
