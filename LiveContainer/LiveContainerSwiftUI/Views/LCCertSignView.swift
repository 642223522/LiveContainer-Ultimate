//
//  LCCertSignView.swift
//  LiveContainerSwiftUI
//
//  Custom v32: p12 certificate signing tab （证书签名）, phase 1.
//  Import a purchased/shared p12 + mobileprovision, pick an IPA
//  (file, or handed over from the store download dialog), edit
//  app name / Bundle ID, sign in the embedded SideStore guest
//  (SideSign engine), then install to the home screen via the
//  minimuxer AFC pipeline, install into the container as a
//  guest, or export the signed IPA. 仅修改配置（不签名） skips
//  signing. Certificates and passwords live only in the device
//  keychain; nothing is logged or uploaded. No sources here:
//  downloads come from the existing store.
//

import SwiftUI
import UIKit
import Security
import UniformTypeIdentifiers
import Compression
import SideStoreSupport

extension Notification.Name {
    /// Store download dialog 移动到p12签名 hands an IPA over.
    static let LCCertSignImportIPA = Notification.Name("LCCertSignImportIPA")
}

// MARK: - Certificate model + keychain store

struct LCCertSignCertificate: Identifiable {
    var id: String
    var name: String
    var teamName: String
    var teamIdentifier: String
    var provisionName: String
    var provisionBundleID: String
    var provisionExpiry: Date?
    var certExpiry: Date?
    var p12Data: Data
    var provisionData: Data
    var password: String

    var isWildcard: Bool { provisionBundleID.contains("*") }
}

enum LCCertSignKeychain {
    private static let service = "com.kdt.livecontainer.certsign"

    private struct Stored: Codable {
        var name: String
        var teamName: String
        var teamIdentifier: String
        var provisionName: String
        var provisionBundleID: String
        var provisionExpiry: TimeInterval?
        var certExpiry: TimeInterval?
        var p12Base64: String
        var provisionBase64: String
        var password: String
    }

    static func loadAll() -> [LCCertSignCertificate] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let p12 = Data(base64Encoded: stored.p12Base64),
                  let provision = Data(base64Encoded: stored.provisionBase64) else {
                return nil
            }
            return LCCertSignCertificate(
                id: account,
                name: stored.name,
                teamName: stored.teamName,
                teamIdentifier: stored.teamIdentifier,
                provisionName: stored.provisionName,
                provisionBundleID: stored.provisionBundleID,
                provisionExpiry: stored.provisionExpiry.map { Date(timeIntervalSince1970: $0) },
                certExpiry: stored.certExpiry.map { Date(timeIntervalSince1970: $0) },
                p12Data: p12,
                provisionData: provision,
                password: stored.password
            )
        }.sorted { $0.name < $1.name }
    }

    @discardableResult
    static func save(_ cert: LCCertSignCertificate) -> Bool {
        let stored = Stored(
            name: cert.name,
            teamName: cert.teamName,
            teamIdentifier: cert.teamIdentifier,
            provisionName: cert.provisionName,
            provisionBundleID: cert.provisionBundleID,
            provisionExpiry: cert.provisionExpiry?.timeIntervalSince1970,
            certExpiry: cert.certExpiry?.timeIntervalSince1970,
            p12Base64: cert.p12Data.base64EncodedString(),
            provisionBase64: cert.provisionData.base64EncodedString(),
            password: cert.password
        )
        guard let data = try? JSONEncoder().encode(stored) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: cert.id,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - mobileprovision parsing (host side, display only)

enum LCCertSignProvision {
    struct Info {
        var name: String
        var teamName: String
        var teamIdentifier: String
        var bundleID: String
        var expiry: Date?
    }

    static func parse(_ data: Data) -> Info? {
        // CMS-signed plist: the XML plist sits inside the blob.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else {
            return nil
        }
        let plistData = data[start.lowerBound..<end.upperBound]
        guard let object = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = object as? [String: Any] else {
            return nil
        }
        let entitlements = dict["Entitlements"] as? [String: Any] ?? [:]
        var bundleID = ""
        if let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            bundleID = String(appID[appID.index(after: dot)...])
        }
        return Info(
            name: dict["Name"] as? String ?? "",
            teamName: dict["TeamName"] as? String ?? "",
            teamIdentifier: (dict["TeamIdentifier"] as? [String])?.first ?? "",
            bundleID: bundleID,
            expiry: dict["ExpirationDate"] as? Date
        )
    }
}

// MARK: - IPA Info.plist peek (central directory, no full unzip)

enum LCCertSignIPAPeek {
    struct Info {
        var appName: String
        var bundleID: String
        var version: String
    }

    static func peek(_ url: URL) -> Info? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return nil }

        // End of central directory record (last 64KB + 22).
        let tailLength = min(fileSize, 65557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)), tail.count >= 22 else { return nil }
        var eocdOffset: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else { return nil }
        func u16(_ offset: Int) -> Int { Int(tail[offset]) | (Int(tail[offset + 1]) << 8) }
        func u32(_ offset: Int) -> UInt64 {
            UInt64(tail[offset]) | (UInt64(tail[offset + 1]) << 8) |
            (UInt64(tail[offset + 2]) << 16) | (UInt64(tail[offset + 3]) << 24)
        }
        let entryCount = u16(eocd + 10)
        let cdOffset = u32(eocd + 16)
        guard entryCount > 0, cdOffset < fileSize else { return nil }

        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(min(fileSize - cdOffset, 16 * 1024 * 1024))) else { return nil }
        func cdU16(_ offset: Int) -> Int { Int(cd[offset]) | (Int(cd[offset + 1]) << 8) }
        func cdU32(_ offset: Int) -> UInt64 {
            UInt64(cd[offset]) | (UInt64(cd[offset + 1]) << 8) |
            (UInt64(cd[offset + 2]) << 16) | (UInt64(cd[offset + 3]) << 24)
        }

        var pos = 0
        var found: (method: Int, compressed: UInt64, uncompressed: UInt64, localOffset: UInt64)? = nil
        for _ in 0..<entryCount {
            guard pos + 46 <= cd.count,
                  cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let method = cdU16(pos + 10)
            let compressed = cdU32(pos + 20)
            let uncompressed = cdU32(pos + 24)
            let nameLength = cdU16(pos + 28)
            let extraLength = cdU16(pos + 30)
            let commentLength = cdU16(pos + 32)
            let localOffset = cdU32(pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let name = String(decoding: cd[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            // Payload/<App>.app/Info.plist exactly (not nested).
            let parts = name.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload",
               parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                found = (method, compressed, uncompressed, localOffset)
                break
            }
            pos = nameStart + nameLength + extraLength + commentLength
        }
        guard let entry = found, entry.uncompressed > 0, entry.uncompressed < 4 * 1024 * 1024 else { return nil }

        try? handle.seek(toOffset: entry.localOffset)
        guard let local = try? handle.read(upToCount: 30), local.count == 30,
              local[0] == 0x50, local[1] == 0x4B, local[2] == 0x03, local[3] == 0x04 else { return nil }
        let localName = Int(local[26]) | (Int(local[27]) << 8)
        let localExtra = Int(local[28]) | (Int(local[29]) << 8)
        try? handle.seek(toOffset: entry.localOffset + 30 + UInt64(localName + localExtra))
        guard let payload = try? handle.read(upToCount: Int(entry.compressed)),
              payload.count == Int(entry.compressed) else { return nil }

        let plistData: Data?
        if entry.method == 0 {
            plistData = payload
        } else if entry.method == 8 {
            plistData = inflate(payload, expected: Int(entry.uncompressed))
        } else {
            plistData = nil
        }
        guard let plistData,
              let object = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = object as? [String: Any] else { return nil }
        return Info(
            appName: (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String) ?? "",
            bundleID: dict["CFBundleIdentifier"] as? String ?? "",
            version: dict["CFBundleShortVersionString"] as? String ?? ""
        )
    }

    private static func inflate(_ data: Data, expected: Int) -> Data? {
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(dstBase, expected, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expected else { return nil }
        return output
    }
}

// MARK: - Model

@MainActor
final class LCCertSignModel: ObservableObject {
    @Published var certificates: [LCCertSignCertificate] = []
    @Published var selectedCertID: String? = nil  // nil = 仅修改配置（不签名）
    @Published var projectURL: URL? = nil
    @Published var projectInfo: LCCertSignIPAPeek.Info? = nil
    @Published var appName: String = ""
    @Published var bundleID: String = ""
    @Published var stage: String? = nil
    @Published var resultMessage: String? = nil

    var selectedCert: LCCertSignCertificate? {
        certificates.first { $0.id == selectedCertID }
    }

    var isBusy: Bool { stage != nil }

    func reloadCertificates() {
        certificates = LCCertSignKeychain.loadAll()
        if let selectedCertID, !certificates.contains(where: { $0.id == selectedCertID }) {
            self.selectedCertID = nil
        }
        if selectedCertID == nil, certificates.count == 1 {
            selectedCertID = certificates[0].id
        }
    }

    func setProject(_ url: URL) {
        projectURL = url
        projectInfo = LCCertSignIPAPeek.peek(url)
        appName = projectInfo?.appName ?? ""
        bundleID = projectInfo?.bundleID ?? ""
    }

    func clearProject() {
        if let projectURL {
            try? FileManager.default.removeItem(at: projectURL)
        }
        projectURL = nil
        projectInfo = nil
        appName = ""
        bundleID = ""
    }

    /// Store hand-over: newest file in Documents/CertSignInbox
    /// becomes the project (moved out of the inbox).
    func adoptStoreInboxIfNeeded() {
        let inbox = LCPath.docPath.appendingPathComponent("CertSignInbox", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: [.contentModificationDateKey]),
              !items.isEmpty else { return }
        let newest = items.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        guard let newest else { return }
        let projectDir = LCPath.docPath.appendingPathComponent("CertSignProject", isDirectory: true)
        try? FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let destination = projectDir.appendingPathComponent(newest.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: newest, to: destination)
            setProject(destination)
        } catch {
            setProject(newest)
        }
    }

    enum Action: String {
        case installDesktop
        case installContainer
        case export
    }

    func run(action: Action) async {
        guard let projectURL, !isBusy else { return }
        let fm = FileManager.default

        // Space check: unzip + sign + zip needs roughly 3x IPA.
        if let size = ((try? fm.attributesOfItem(atPath: projectURL.path))?[.size] as? NSNumber)?.int64Value,
           let available = try? projectURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
               .volumeAvailableCapacityForImportantUsage,
           available < size * 3 {
            resultMessage = "存储空间不足：签名大约需要 IPA 大小的 3 倍可用空间"
            return
        }

        stage = "准备文件…"
        defer { stage = nil }

        let guestInbox = LCPath.docPath
            .appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LCCertSignInbox", isDirectory: true)
        let guestOutbox = LCPath.docPath
            .appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LCCertSignOutbox", isDirectory: true)

        var copied: [URL] = []
        defer { copied.forEach { try? fm.removeItem(at: $0) } }

        do {
            try fm.createDirectory(at: guestInbox, withIntermediateDirectories: true)
            let ipaName = projectURL.lastPathComponent
            let ipaCopy = guestInbox.appendingPathComponent(ipaName)
            try? fm.removeItem(at: ipaCopy)
            try fm.copyItem(at: projectURL, to: ipaCopy)
            copied.append(ipaCopy)

            var options: [String: Any] = [
                "ipa": ipaName,
                "action": action == .installDesktop ? "installDesktop" : "export",
                "output": outputName(for: projectURL),
            ]
            if !appName.isEmpty, appName != projectInfo?.appName {
                options["appName"] = appName
            }
            if !bundleID.isEmpty, bundleID != projectInfo?.bundleID {
                options["bundleID"] = bundleID
            }
            if let cert = selectedCert {
                let p12URL = guestInbox.appendingPathComponent("cert.p12")
                let provisionURL = guestInbox.appendingPathComponent("cert.mobileprovision")
                try cert.p12Data.write(to: p12URL, options: .atomic)
                try cert.provisionData.write(to: provisionURL, options: .atomic)
                copied.append(p12URL)
                copied.append(provisionURL)
                options["p12"] = "cert.p12"
                options["provision"] = "cert.mobileprovision"
                options["password"] = cert.password
            }

            let optionsData = try JSONSerialization.data(withJSONObject: options)
            let optionsJSON = String(decoding: optionsData, as: UTF8.self)
            let resultJSON = try await LCSideStoreAppsClient.certSign(optionsJSON: optionsJSON) { stage in
                Task { @MainActor in self.stage = stage }
            }
            guard let resultData = resultJSON.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: resultData)) as? [String: Any] else {
                resultMessage = "签名失败：客人返回结果无法解析"
                return
            }
            guard result["ok"] as? Bool == true else {
                resultMessage = "失败：\(result["error"] as? String ?? "未知错误")"
                return
            }

            switch action {
            case .installDesktop:
                resultMessage = "已安装到桌面：\(result["bundleID"] as? String ?? "")"
            case .export, .installContainer:
                guard let output = result["output"] as? String else {
                    resultMessage = "失败：客人没有返回签名后的 IPA"
                    return
                }
                let signedURL = guestOutbox.appendingPathComponent((output as NSString).lastPathComponent)
                guard fm.fileExists(atPath: signedURL.path) else {
                    resultMessage = "失败：签名后的 IPA 不存在"
                    return
                }
                if action == .export {
                    stage = "导出保存…"
                    let exportURL = fm.temporaryDirectory.appendingPathComponent(signedURL.lastPathComponent)
                    try? fm.removeItem(at: exportURL)
                    try fm.moveItem(at: signedURL, to: exportURL)
                    LCExportPresenter.export(urls: [exportURL]) {
                        try? FileManager.default.removeItem(at: exportURL)
                    }
                    resultMessage = "签名完成，已导出保存"
                } else {
                    stage = "安装到容器…"
                    let inbox = LCPath.docPath.appendingPathComponent("Inbox", isDirectory: true)
                    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
                    let installURL = inbox.appendingPathComponent(signedURL.lastPathComponent)
                    try? fm.removeItem(at: installURL)
                    try fm.moveItem(at: signedURL, to: installURL)
                    DataManager.shared.model.selectedTab = .apps
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        NotificationCenter.default.post(name: NSNotification.InstallAppNotification,
                                                        object: ["url": installURL])
                    }
                    resultMessage = "签名完成，正在安装到容器"
                }
            }
        } catch {
            resultMessage = "失败：\(error.localizedDescription)"
        }
    }

    private func outputName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        return "\(base)-signed.ipa"
    }
}

// MARK: - View

struct LCCertSignView: View {
    @StateObject private var model = LCCertSignModel()
    @State private var choosingIPA = false
    @State private var showCertManager = false
    @State private var showInstallDestination = false

    var body: some View {
        NavigationView {
            List {
                projectSection
                certificateSection
                actionSection
            }
            .navigationTitle("证书签名")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if let stage = model.stage {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(stage)
                            .font(.subheadline)
                    }
                    .padding(24)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemBackground)))
                    .shadow(radius: 8)
                }
            }
            .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { urls in
                guard let url = urls.first else { return }
                let projectDir = LCPath.docPath.appendingPathComponent("CertSignProject", isDirectory: true)
                try? FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
                let destination = projectDir.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: destination)
                if (try? FileManager.default.copyItem(at: url, to: destination)) != nil {
                    model.setProject(destination)
                } else {
                    model.setProject(url)
                }
            }, onDismiss: {
                choosingIPA = false
            })
            .sheet(isPresented: $showCertManager, onDismiss: {
                model.reloadCertificates()
            }) {
                LCCertSignManagerView()
            }
            .confirmationDialog("安装到哪里？", isPresented: $showInstallDestination, titleVisibility: .visible) {
                Button("安装到桌面") {
                    Task { await model.run(action: .installDesktop) }
                }
                Button("安装到容器") {
                    Task { await model.run(action: .installContainer) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(model.selectedCert == nil
                     ? "仅修改配置（不签名）装到桌面会被系统拒绝，装到容器没问题。"
                     : "桌面是系统主屏幕（需要回环 VPN 在线），容器是装进 LiveContainer 当客人。")
            }
            .alert("证书签名", isPresented: Binding(
                get: { model.resultMessage != nil },
                set: { if !$0 { model.resultMessage = nil } }
            )) {
                Button("好") { model.resultMessage = nil }
            } message: {
                Text(model.resultMessage ?? "")
            }
            .onAppear {
                model.reloadCertificates()
                model.adoptStoreInboxIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: .LCCertSignImportIPA)) { _ in
                model.adoptStoreInboxIfNeeded()
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var projectSection: some View {
        Section("项目") {
            if let projectURL = model.projectURL {
                HStack(spacing: 12) {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(projectURL.lastPathComponent)
                            .font(.system(size: 14))
                            .lineLimit(2)
                        if let info = model.projectInfo, !info.version.isEmpty {
                            Text("v\(info.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("移除", role: .destructive) {
                        model.clearProject()
                    }
                    .font(.caption)
                }
                HStack {
                    Text("应用名称")
                    Spacer()
                    TextField("保持原样", text: $model.appName)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                }
                HStack {
                    Text("Bundle ID")
                    Spacer()
                    TextField("保持原样", text: $model.bundleID)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if let cert = model.selectedCert, !cert.isWildcard {
                    Button("使用证书的 Bundle ID") {
                        model.bundleID = cert.provisionBundleID
                    }
                }
                Button("重新选择 IPA") { choosingIPA = true }
            } else {
                Button {
                    choosingIPA = true
                } label: {
                    Label("选择 IPA 文件", systemImage: "doc.badge.plus")
                }
                Text("也可以在商店下载完成后选「移动到p12签名」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var certificateSection: some View {
        Section("签名证书") {
            Menu {
                Button {
                    model.selectedCertID = nil
                } label: {
                    if model.selectedCertID == nil {
                        Label("仅修改配置（不签名）", systemImage: "checkmark")
                    } else {
                        Text("仅修改配置（不签名）")
                    }
                }
                ForEach(model.certificates) { cert in
                    Button {
                        model.selectedCertID = cert.id
                    } label: {
                        if model.selectedCertID == cert.id {
                            Label(cert.name, systemImage: "checkmark")
                        } else {
                            Text(cert.name)
                        }
                    }
                }
            } label: {
                HStack {
                    Text(model.selectedCert?.name ?? "仅修改配置（不签名）")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let cert = model.selectedCert {
                detailRow("团队", cert.teamName.isEmpty ? cert.teamIdentifier : "\(cert.teamName)（\(cert.teamIdentifier)）")
                detailRow("描述文件", cert.provisionName)
                detailRow("Bundle ID", cert.isWildcard ? "通配符 \(cert.provisionBundleID)" : cert.provisionBundleID)
                if let expiry = cert.provisionExpiry {
                    detailRow("描述文件到期", Self.dateText(expiry))
                }
                if let expiry = cert.certExpiry {
                    detailRow("证书到期", Self.dateText(expiry))
                }
            }
            Button("管理证书") { showCertManager = true }
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                showInstallDestination = true
            } label: {
                Label(model.selectedCert == nil ? "修改并安装" : "签名并安装", systemImage: "arrow.down.app")
            }
            .disabled(model.projectURL == nil || model.isBusy)
            Button {
                Task { await model.run(action: .export) }
            } label: {
                Label(model.selectedCert == nil ? "修改并导出保存" : "签名并导出保存", systemImage: "square.and.arrow.up")
            }
            .disabled(model.projectURL == nil || model.isBusy)
        } footer: {
            Text("证书和密码只存在这台手机的钥匙串里。买的共享证书可能被苹果吊销，签名成功也可能装不上。")
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let days = Int(ceil(date.timeIntervalSinceNow / 86400))
        return "\(formatter.string(from: date))（\(days) 天）"
    }
}

// MARK: - Certificate manager

struct LCCertSignManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var certificates: [LCCertSignCertificate] = []
    @State private var choosingP12 = false
    @State private var choosingProvision = false
    @State private var p12Data: Data? = nil
    @State private var p12Name: String = ""
    @State private var provisionData: Data? = nil
    @State private var provisionName: String = ""
    @State private var password: String = ""
    @State private var certName: String = ""
    @State private var errorMessage: String? = nil

    var body: some View {
        NavigationView {
            List {
                Section("导入证书") {
                    Button {
                        choosingP12 = true
                    } label: {
                        HStack {
                            Text("p12 证书文件")
                            Spacer()
                            Text(p12Name.isEmpty ? "选择" : p12Name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Button {
                        choosingProvision = true
                    } label: {
                        HStack {
                            Text("描述文件")
                            Spacer()
                            Text(provisionName.isEmpty ? "选择" : provisionName)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    SecureField("证书密码", text: $password)
                    TextField("证书名称（可空）", text: $certName)
                        .autocorrectionDisabled()
                    Button("导入") { importCertificate() }
                        .disabled(p12Data == nil || provisionData == nil)
                }
                Section("已导入") {
                    if certificates.isEmpty {
                        Text("还没有证书")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(certificates) { cert in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(cert.name)
                            Text("\(cert.teamName) · \(cert.isWildcard ? "通配符" : cert.provisionBundleID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let expiry = cert.provisionExpiry {
                                Text("描述文件到期 \(LCCertSignView.dateText(expiry))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            LCCertSignKeychain.delete(id: certificates[index].id)
                        }
                        certificates = LCCertSignKeychain.loadAll()
                    }
                }
            }
            .navigationTitle("管理证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .betterFileImporter(isPresented: $choosingP12,
                                types: [UTType(filenameExtension: "p12") ?? .data],
                                multiple: false, callback: { urls in
                guard let url = urls.first else { return }
                p12Data = try? Data(contentsOf: url)
                p12Name = url.lastPathComponent
            }, onDismiss: { choosingP12 = false })
            .betterFileImporter(isPresented: $choosingProvision,
                                types: [UTType(filenameExtension: "mobileprovision") ?? .data],
                                multiple: false, callback: { urls in
                guard let url = urls.first else { return }
                provisionData = try? Data(contentsOf: url)
                provisionName = url.lastPathComponent
            }, onDismiss: { choosingProvision = false })
            .alert("导入证书", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                certificates = LCCertSignKeychain.loadAll()
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func importCertificate() {
        guard let p12Data, let provisionData else { return }
        guard let provision = LCCertSignProvision.parse(provisionData) else {
            errorMessage = "描述文件解析失败，确认选的是 .mobileprovision 文件"
            return
        }
        // Validate p12 + password with the host PKCS12 parser.
        var certExpiry: Date? = nil
        do {
            let wrapper = try LCCertWrapper.certificate(withPKCS12Data: p12Data, password: password)
            certExpiry = wrapper.notValidAfter
        } catch {
            errorMessage = "p12 解析失败，密码可能不对：\(error.localizedDescription)"
            return
        }
        let name = certName.isEmpty
            ? (provision.teamName.isEmpty ? provision.name : provision.teamName)
            : certName
        let cert = LCCertSignCertificate(
            id: UUID().uuidString,
            name: name,
            teamName: provision.teamName,
            teamIdentifier: provision.teamIdentifier,
            provisionName: provision.name,
            provisionBundleID: provision.bundleID,
            provisionExpiry: provision.expiry,
            certExpiry: certExpiry,
            p12Data: p12Data,
            provisionData: provisionData,
            password: password
        )
        guard LCCertSignKeychain.save(cert) else {
            errorMessage = "存入钥匙串失败"
            return
        }
        certificates = LCCertSignKeychain.loadAll()
        self.p12Data = nil
        self.provisionData = nil
        p12Name = ""
        provisionName = ""
        password = ""
        certName = ""
    }
}
