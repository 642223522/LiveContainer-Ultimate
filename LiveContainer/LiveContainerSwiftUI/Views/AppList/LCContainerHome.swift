//
//  LCContainerHome.swift
//  LiveContainerSwiftUI
//
//  Custom v10: Gnoix-style container home pieces — categories, icon grid
//  cell, list card, sandbox settings hub. Native SwiftUI + system
//  controls only, no theme engine or resident assets.
//

import SwiftUI
import UIKit

// MARK: - Categories

final class LCCategoryManager: ObservableObject {
    static let shared = LCCategoryManager()

    static let presetCategories = ["社交", "游戏", "工具", "影音", "常用"]

    @Published var customCategories: [String] {
        didSet {
            LCUtils.appGroupUserDefault.set(customCategories, forKey: "LCCustomCategories")
        }
    }
    /// uniqueId (bundleId:relativeBundlePath) -> category name
    @Published var assignments: [String: String] {
        didSet {
            LCUtils.appGroupUserDefault.set(assignments, forKey: "LCAppCategories")
        }
    }

    private init() {
        customCategories = LCUtils.appGroupUserDefault.array(forKey: "LCCustomCategories") as? [String] ?? []
        assignments = LCUtils.appGroupUserDefault.dictionary(forKey: "LCAppCategories") as? [String: String] ?? [:]
    }

    var allCategories: [String] {
        Self.presetCategories + customCategories.filter { !Self.presetCategories.contains($0) }
    }

    static func uniqueId(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        return "\(bundleId):\(relativePath)"
    }

    func category(for app: LCAppModel) -> String? {
        guard let id = Self.uniqueId(for: app) else { return nil }
        return assignments[id]
    }

    func setCategory(_ category: String?, for app: LCAppModel) {
        guard let id = Self.uniqueId(for: app) else { return }
        if let category {
            assignments[id] = category
        } else {
            assignments.removeValue(forKey: id)
        }
    }

    func addCustomCategory(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !allCategories.contains(trimmed) else { return }
        customCategories.append(trimmed)
    }

    func removeCustomCategory(_ name: String) {
        customCategories.removeAll { $0 == name }
        assignments = assignments.filter { $0.value != name }
    }
}

// MARK: - App size cache (for list cards)

final class LCAppSizeCache: ObservableObject {
    static let shared = LCAppSizeCache()
    @Published private(set) var sizes: [String: Int64] = [:]
    private var inFlight: Set<String> = []

    func sizeText(for app: LCAppModel) -> String {
        guard let id = LCCategoryManager.uniqueId(for: app) else { return "" }
        if let size = sizes[id] {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        requestSize(for: app, id: id)
        return "…"
    }

    private func requestSize(for app: LCAppModel, id: String) {
        guard !inFlight.contains(id), let bundlePath = app.appInfo.bundlePath() else { return }
        inFlight.insert(id)
        DispatchQueue.global(qos: .utility).async {
            let size = Self.directorySize(at: URL(fileURLWithPath: bundlePath))
            DispatchQueue.main.async {
                self.inFlight.remove(id)
                self.sizes[id] = size
            }
        }
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}

// MARK: - Grid cell / list card

struct LCAppGridCell: View {
    @ObservedObject var model: LCAppModel
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    var body: some View {
        VStack(spacing: 6) {
            if let icon = model.appInfo.iconIsDarkIcon(darkModeIcon) {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 62, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(uiColor: UIColor.secondarySystemBackground))
                    .frame(width: 62, height: 62)
                    .overlay(
                        Image(systemName: "app")
                            .foregroundStyle(.secondary)
                    )
            }
            Text(model.displayName)
                .font(.system(size: 12))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 30, alignment: .top)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

struct LCAppListCard: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var sizeCache = LCAppSizeCache.shared
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    let onLaunch: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let icon = model.appInfo.iconIsDarkIcon(darkModeIcon) {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(uiColor: UIColor.secondarySystemBackground))
                    .frame(width: 54, height: 54)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                Text("\(model.version) · \(model.bundleIdentifier)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(sizeCache.sizeText(for: model))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onLaunch) {
                Text("启动".loc)
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(Color(uiColor: UIColor.secondarySystemBackground))
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Category chip

struct LCCategoryChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(selected
                        ? Color(uiColor: UIColor.label)
                        : Color(uiColor: UIColor.secondarySystemBackground))
                )
                .foregroundColor(selected
                    ? Color(uiColor: UIColor.systemBackground)
                    : Color(uiColor: UIColor.label))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Category management sheet

struct LCCategoryManageView: View {
    @ObservedObject private var manager = LCCategoryManager.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @State private var newCategoryName = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(manager.allCategories, id: \.self) { category in
                        HStack {
                            Text(category)
                            Spacer()
                            if manager.customCategories.contains(category) {
                                Button(role: .destructive) {
                                    manager.removeCustomCategory(category)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text("预置".loc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack {
                        TextField("新分类名称".loc, text: $newCategoryName)
                        Button("添加".loc) {
                            manager.addCustomCategory(newCategoryName)
                            newCategoryName = ""
                        }
                        .disabled(newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("沙盒分类".loc)
                }

                Section {
                    ForEach(sharedModel.apps, id: \.self) { app in
                        HStack {
                            Text(app.displayName)
                                .lineLimit(1)
                            Spacer()
                            Menu {
                                Button("未分类".loc) {
                                    manager.setCategory(nil, for: app)
                                }
                                ForEach(manager.allCategories, id: \.self) { category in
                                    Button {
                                        manager.setCategory(category, for: app)
                                    } label: {
                                        if manager.category(for: app) == category {
                                            Label(category, systemImage: "checkmark")
                                        } else {
                                            Text(category)
                                        }
                                    }
                                }
                            } label: {
                                Text(manager.category(for: app) ?? "未分类".loc)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("应用归类".loc)
                }
            }
            .navigationTitle("分类管理".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Sandbox settings hub （沙盒设置）

struct LCSandboxSettingsView: View {
    var body: some View {
        Form {
            Section {
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCBackgroundDisplaySettingsView()
                    }
                } label: {
                    Label("后台与显示".loc, systemImage: "bolt.heart")
                }
                if #available(iOS 16.1, *) {
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCMultitaskSettingView()
                        }
                    } label: {
                        Label("多任务与小窗".loc, systemImage: "macwindow")
                    }
                }
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCGameSettingsView()
                    }
                } label: {
                    Label("游戏设置".loc, systemImage: "gamecontroller")
                }
            } header: {
                Text("沙盒设置".loc)
            }
        }
        .navigationTitle("沙盒设置".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}
