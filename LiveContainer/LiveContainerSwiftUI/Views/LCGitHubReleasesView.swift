//
//  LCGitHubReleasesView.swift
//  LiveContainerSwiftUI
//
//  Custom v10: GitHub repository source — list release IPA assets,
//  download, then let the user pick 安装 (into container) or 导出
//  (save elsewhere; temp download auto-deleted either way).
//

import SwiftUI
import UIKit

struct GitHubRepoSelection: Identifiable {
    let repo: String
    var id: String { repo }
}

private struct GitHubRelease: Decodable, Identifiable {
    struct Asset: Decodable, Identifiable {
        let name: String
        let size: Int64
        let browserDownloadUrl: String
        var id: String { browserDownloadUrl }

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadUrl = "browser_download_url"
        }
    }

    let tagName: String
    let name: String?
    let publishedAt: String?
    let assets: [Asset]
    var id: String { tagName }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case publishedAt = "published_at"
        case assets
    }

    var ipaAssets: [Asset] {
        assets.filter {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")
        }
    }
}

final class LCIPADownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: Double = 0
    @Published var isDownloading = false
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var destinationName = "download.ipa"

    func download(from url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        cancel()
        self.completion = completion
        destinationName = url.lastPathComponent.isEmpty ? "download.ipa" : url.lastPathComponent
        progress = 0
        isDownloading = true
        let config = URLSessionConfiguration.default
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        task = session?.downloadTask(with: url)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        completion = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-github-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let fileURL = dest.appendingPathComponent(destinationName)
            try FileManager.default.moveItem(at: location, to: fileURL)
            finish(.success(fileURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        isDownloading = false
        let callback = completion
        completion = nil
        session?.finishTasksAndInvalidate()
        session = nil
        task = nil
        callback?(result)
    }
}

struct LCGitHubReleasesView: View {
    let repo: String
    /// Called after 安装 is chosen so callers can close the store sheets.
    var onInstallChosen: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var releases: [GitHubRelease] = []
    @State private var isLoading = true
    @State private var errorMessage: String? = nil
    @StateObject private var downloader = LCIPADownloader()
    @State private var downloadingAssetId: String? = nil
    @State private var downloadedFile: URL? = nil
    @State private var showInstallOrExport = false

    var body: some View {
        NavigationView {
            Group {
                if isLoading {
                    ProgressView("正在拉取发行版…".loc)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试".loc) {
                            Task { await load() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if releases.allSatisfy({ $0.ipaAssets.isEmpty }) {
                    Text("这个仓库的发行版里没有 IPA 安装包。".loc)
                        .foregroundStyle(.secondary)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(releases.filter { !$0.ipaAssets.isEmpty }) { release in
                            Section {
                                ForEach(release.ipaAssets) { asset in
                                    assetRow(asset)
                                }
                            } header: {
                                Text(release.name?.isEmpty == false ? "\(release.tagName) · \(release.name!)" : release.tagName)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(repo)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        downloader.cancel()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .task { await load() }
        .confirmationDialog(
            "下载完成".loc,
            isPresented: $showInstallOrExport,
            titleVisibility: .visible
        ) {
            Button("安装到容器".loc) {
                installDownloaded()
            }
            Button("导出保存".loc) {
                exportDownloaded()
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                discardDownloaded()
            }
        } message: {
            Text(downloadedFile?.lastPathComponent ?? "")
        }
    }

    private func assetRow(_ asset: GitHubRelease.Asset) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(asset.name)
                    .font(.system(size: 14))
                    .lineLimit(2)
                Text(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if downloadingAssetId == asset.id && downloader.isDownloading {
                VStack(spacing: 4) {
                    ProgressView(value: downloader.progress)
                        .frame(width: 70)
                    Text("\(Int(downloader.progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button("下载".loc) {
                    startDownload(asset)
                }
                .buttonStyle(.bordered)
                .disabled(downloader.isDownloading)
            }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=20") else {
            errorMessage = "仓库地址不对".loc
            isLoading = false
            return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "GitHub", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "GitHub API HTTP \(http.statusCode)"])
            }
            releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func startDownload(_ asset: GitHubRelease.Asset) {
        guard let url = URL(string: asset.browserDownloadUrl) else { return }
        downloadingAssetId = asset.id
        downloader.download(from: url) { result in
            downloadingAssetId = nil
            switch result {
            case .success(let fileURL):
                downloadedFile = fileURL
                showInstallOrExport = true
            case .failure(let error):
                if (error as NSError).code != NSURLErrorCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func installDownloaded() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        // Move into Documents/Inbox: the container installer deletes the
        // IPA from Inbox after installing, so no temp copy is left behind.
        let fm = FileManager.default
        let inbox = LCPath.docPath.appendingPathComponent("Inbox", isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        var installURL = inbox.appendingPathComponent(fileURL.lastPathComponent)
        if fm.fileExists(atPath: installURL.path) {
            try? fm.removeItem(at: installURL)
        }
        do {
            try fm.moveItem(at: fileURL, to: installURL)
            try? fm.removeItem(at: fileURL.deletingLastPathComponent())
        } catch {
            installURL = fileURL
        }
        onInstallChosen()
        dismiss()
        DataManager.shared.model.selectedTab = .apps
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: NSNotification.InstallAppNotification,
                                            object: ["url": installURL])
        }
    }

    private func exportDownloaded() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        LCExportPresenter.export(urls: [fileURL]) {
            // Auto-delete the downloaded temp copy after export.
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
    }

    private func discardDownloaded() {
        if let fileURL = downloadedFile {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        downloadedFile = nil
    }
}
