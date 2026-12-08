import AppKit
import Foundation
import Observation

enum UpdateState: Sendable {
    case idle
    case checking
    case upToDate(latestVersion: String)
    case updateAvailable(version: String, notes: String, htmlURL: URL, dmgAPIURL: URL?)
    case downloading(progress: Double)
    case readyToInstall(dmgURL: URL)
    case needsAuth
    case error(String)
}

@MainActor
@Observable
final class UpdateChecker {
    var isPresented: Bool = false
    var state: UpdateState = .idle
    var githubToken: String {
        didSet {
            UserDefaults.standard.set(githubToken, forKey: tokenDefaultsKey)
        }
    }

    let repoOwner = "PlasticPrimate"
    let repoName = "AssetManager"
    private let tokenDefaultsKey = "AssetManager.GitHubUpdateToken.v1"

    var releasesPageURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases")!
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
    }

    init() {
        self.githubToken = UserDefaults.standard.string(forKey: tokenDefaultsKey) ?? ""
    }

    func openAndCheck() {
        isPresented = true
        Task { await checkForUpdates() }
    }

    func checkForUpdates() async {
        state = .checking

        let apiURL = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AssetManager/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let trimmedToken = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                state = .error("Invalid response from GitHub.")
                return
            }

            if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 404 {
                // Private repo without a token returns 404 from GitHub API
                state = .needsAuth
                return
            }

            guard (200...299).contains(http.statusCode) else {
                state = .error("GitHub returned HTTP \(http.statusCode).")
                return
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let latestClean = Self.normalizeVersion(release.tagName)
            let currentClean = Self.normalizeVersion(currentVersion)

            if Self.isVersion(latestClean, newerThan: currentClean) {
                let dmgAsset = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
                let dmgAPIURL = dmgAsset.flatMap { URL(string: $0.url) }
                let htmlURL = URL(string: release.htmlURL) ?? releasesPageURL
                state = .updateAvailable(
                    version: release.tagName,
                    notes: release.body ?? "",
                    htmlURL: htmlURL,
                    dmgAPIURL: dmgAPIURL
                )
            } else {
                state = .upToDate(latestVersion: release.tagName)
            }
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func downloadAndOpenDMG(from apiAssetURL: URL, version: String) async {
        state = .downloading(progress: 0.25)

        var request = URLRequest(url: apiAssetURL)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("AssetManager/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let trimmedToken = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (tempURL, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                state = .error("Download failed (HTTP \(http.statusCode)).")
                return
            }

            let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            let cleanVer = Self.normalizeVersion(version)
            let destURL = downloadsDir.appendingPathComponent("AssetManager-\(cleanVer).dmg")
            if FileManager.default.fileExists(atPath: destURL.path) {
                try? FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destURL)

            state = .readyToInstall(dmgURL: destURL)
            NSWorkspace.shared.open(destURL)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func openReleasesInBrowser() {
        NSWorkspace.shared.open(releasesPageURL)
    }

    private static func normalizeVersion(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    private static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlURL: String
    let body: String?
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case assets
    }
}

private struct GitHubAsset: Decodable {
    let name: String
    let url: String
}
