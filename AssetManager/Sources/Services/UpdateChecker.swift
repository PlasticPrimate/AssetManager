import AppKit
import Foundation
import Observation

enum UpdateState: Sendable {
    case idle
    case checking
    case upToDate(latestVersion: String)
    case updateAvailable(version: String, notes: String, htmlURL: URL, zipURL: URL?, dmgURL: URL?)
    case installing(status: String)
    case error(String)
}

@MainActor
@Observable
final class UpdateChecker {
    var isPresented: Bool = false
    var state: UpdateState = .idle

    let repoOwner = "PlasticPrimate"
    let repoName = "AssetManager"

    var releasesPageURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases")!
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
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

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                state = .error("Invalid response from GitHub.")
                return
            }

            guard (200...299).contains(http.statusCode) else {
                state = .error("Could not reach GitHub Releases (HTTP \(http.statusCode)).")
                return
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let latestClean = Self.normalizeVersion(release.tagName)
            let currentClean = Self.normalizeVersion(currentVersion)

            if Self.isVersion(latestClean, newerThan: currentClean) {
                let zipAsset = release.assets.first { $0.name.lowercased().hasSuffix(".zip") }
                let dmgAsset = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
                let zipURL = zipAsset.flatMap { URL(string: $0.browserDownloadURL) }
                let dmgURL = dmgAsset.flatMap { URL(string: $0.browserDownloadURL) }
                let htmlURL = URL(string: release.htmlURL) ?? releasesPageURL
                state = .updateAvailable(
                    version: release.tagName,
                    notes: release.body ?? "",
                    htmlURL: htmlURL,
                    zipURL: zipURL,
                    dmgURL: dmgURL
                )
            } else {
                state = .upToDate(latestVersion: release.tagName)
            }
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Seamless 1-click self-update: downloads AssetManager.app.zip, unzips, strips quarantine,
    /// swaps the running .app bundle in place, and relaunches automatically.
    func updateAndRelaunch(zipURL: URL?, dmgURL: URL?, version: String) async {
        guard let zipURL else {
            if let dmgURL {
                NSWorkspace.shared.open(dmgURL)
                isPresented = false
            }
            return
        }

        let currentAppURL = Bundle.main.bundleURL
        guard currentAppURL.pathExtension == "app" else {
            state = .error("Self-update only works from an installed .app bundle.")
            return
        }

        state = .installing(status: "Downloading AssetManager \(version)...")

        do {
            let (tempZip, response) = try await URLSession.shared.download(from: zipURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                state = .error("Download failed (HTTP \(http.statusCode)).")
                return
            }

            state = .installing(status: "Extracting update...")

            let fm = FileManager.default
            let stagingDir = fm.temporaryDirectory.appendingPathComponent("AssetManagerUpdate-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-xk", tempZip.path, stagingDir.path]
            try unzip.run()
            unzip.waitUntilExit()

            let extractedApp = stagingDir.appendingPathComponent("AssetManager.app")
            guard fm.fileExists(atPath: extractedApp.path) else {
                state = .error("AssetManager.app not found in downloaded update.")
                return
            }

            // Clear quarantine so macOS relaunches cleanly without a Gatekeeper prompt
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-dr", "com.apple.quarantine", extractedApp.path]
            xattr.standardOutput = Pipe()
            xattr.standardError = Pipe()
            try? xattr.run()
            xattr.waitUntilExit()

            state = .installing(status: "Installing & relaunching...")

            // Spawn detached updater shell script that waits for this PID to quit, swaps the .app, and reopens it
            let pid = ProcessInfo.processInfo.processIdentifier
            let targetPath = currentAppURL.path
            let sourcePath = extractedApp.path
            let stagingPath = stagingDir.path

            let script = """
            while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
            rm -rf \(Self.shellQuote(targetPath))
            mv \(Self.shellQuote(sourcePath)) \(Self.shellQuote(targetPath))
            rm -rf \(Self.shellQuote(stagingPath))
            open -n \(Self.shellQuote(targetPath))
            """

            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher.arguments = ["-c", script]
            try launcher.run()

            // Give UI a beat to show status, then quit so the swap completes
            try? await Task.sleep(for: .milliseconds(250))
            NSApplication.shared.terminate(nil)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func openReleasesInBrowser() {
        NSWorkspace.shared.open(releasesPageURL)
    }

    private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}
