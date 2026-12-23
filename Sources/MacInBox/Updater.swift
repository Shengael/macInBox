import AppKit
import ApplicationServices
import Foundation
import Security
import ServiceManagement

struct AppVersion: Comparable, Equatable, CustomStringConvertible, Sendable {
    let core: [Int]
    let prerelease: String?

    init?(_ string: String) {
        var trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let pre = String(parts[1])
            guard !pre.isEmpty else { return nil }
            self.prerelease = pre
        } else {
            self.prerelease = nil
        }

        let coreParts = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty else { return nil }
        var parsedCore: [Int] = []
        parsedCore.reserveCapacity(coreParts.count)
        for segment in coreParts {
            guard !segment.isEmpty,
                  segment.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(segment) else { return nil }
            parsedCore.append(number)
        }
        self.core = parsedCore
    }

    var description: String {
        let base = core.map(String.init).joined(separator: ".")
        if let prerelease { return "\(base)-\(prerelease)" }
        return base
    }

    private static func compareCore(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func comparePrerelease(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case (.some(let a), .some(let b)):
            if a == b { return .orderedSame }
            let lhsParts = a.split(separator: ".", omittingEmptySubsequences: false)
            let rhsParts = b.split(separator: ".", omittingEmptySubsequences: false)
            for index in 0..<min(lhsParts.count, rhsParts.count) {
                let lp = lhsParts[index]
                let rp = rhsParts[index]
                if lp == rp { continue }
                let li = lp.allSatisfy { $0.isASCII && $0.isNumber } ? Int(lp) : nil
                let ri = rp.allSatisfy { $0.isASCII && $0.isNumber } ? Int(rp) : nil
                switch (li, ri) {
                case (.some(let ln), .some(let rn)):
                    return ln < rn ? .orderedAscending : .orderedDescending
                case (.some, nil):
                    return .orderedAscending
                case (nil, .some):
                    return .orderedDescending
                case (nil, nil):
                    return lp.compare(rp, options: .literal)
                }
            }
            return lhsParts.count < rhsParts.count ? .orderedAscending : .orderedDescending
        }
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compareCore(lhs.core, rhs.core) == .orderedSame &&
            comparePrerelease(lhs.prerelease, rhs.prerelease) == .orderedSame
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let coreOrder = compareCore(lhs.core, rhs.core)
        if coreOrder != .orderedSame { return coreOrder == .orderedAscending }
        return comparePrerelease(lhs.prerelease, rhs.prerelease) == .orderedAscending
    }
}

enum AppLocation {
    static let defaultInstallURL = URL(fileURLWithPath: "/Applications/MacInBox.app", isDirectory: true)

    static func isInApplications(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let resolved = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathExtension == "app" else { return false }
        let parentPath = resolved.deletingLastPathComponent().path
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return parentPath == "/Applications" || parentPath == userApps
    }

    static func shouldPromptInstallOnLaunch(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        guard bundleURL.pathExtension == "app", !isInApplications(bundleURL) else { return false }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        return path.contains("/Downloads/") || path.contains("/AppTranslocation/")
    }

    static func targetInstallURL(for currentURL: URL = Bundle.main.bundleURL) -> URL {
        if isInApplications(currentURL) {
            return currentURL.resolvingSymlinksInPath().standardizedFileURL
        }
        return defaultInstallURL
    }
}

enum LoginItemManager {
    enum State: Equatable {
        case enabled
        case disabled
        case requiresApproval
    }

    static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .disabled
        @unknown default: return .disabled
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

enum UpdaterError: LocalizedError, Equatable {
    case rateLimited
    case httpError(Int)
    case invalidResponse
    case untrustedDownloadHost(String)
    case missingAsset
    case destinationNotWritable(String)
    case archiveExtractionFailed
    case missingAppBundle
    case invalidBundle(String)
    case signatureInvalid(String)
    case identifierMismatch(expected: String, actual: String)
    case teamMismatch(expected: String, actual: String)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "Limite de requêtes GitHub atteinte. Réessaie plus tard."
        case .httpError(let code):
            return "GitHub a répondu avec le code HTTP \(code)."
        case .invalidResponse:
            return "Réponse invalide reçue de GitHub."
        case .untrustedDownloadHost(let host):
            return "Hôte de téléchargement non approuvé : \(host)."
        case .missingAsset:
            return "Aucune archive .zip n’est attachée à cette version GitHub."
        case .destinationNotWritable(let path):
            return "Impossible d’écrire dans \(path)."
        case .archiveExtractionFailed:
            return "Impossible de décompresser l’archive téléchargée."
        case .missingAppBundle:
            return "MacInBox.app est introuvable dans l’archive."
        case .invalidBundle(let detail):
            return "Paquet d’application invalide : \(detail)."
        case .signatureInvalid(let detail):
            return "La signature de la mise à jour est invalide : \(detail)."
        case .identifierMismatch(let expected, let actual):
            return "Identifiant d’application inattendu (\(actual) au lieu de \(expected))."
        case .teamMismatch(let expected, let actual):
            return "Équipe de signature différente (\(actual) au lieu de \(expected))."
        case .launchFailed(let detail):
            return "Impossible de lancer l’installation : \(detail)."
        }
    }
}

enum BundleVerificationResult: Equatable, Sendable {
    case valid(teamID: String?)
    case requiresAdhocConfirmation(currentTeamID: String)
}

enum BundleVerifier {
    static func evaluateTeamTransition(currentTeamID: String?, candidateTeamID: String?) throws -> BundleVerificationResult {
        if let current = currentTeamID, let candidate = candidateTeamID, current != candidate {
            throw UpdaterError.teamMismatch(expected: current, actual: candidate)
        }
        if let current = currentTeamID, candidateTeamID == nil {
            return .requiresAdhocConfirmation(currentTeamID: current)
        }
        return .valid(teamID: candidateTeamID)
    }

    static func signingInfo(at bundleURL: URL) throws -> (identifier: String, teamID: String?) {
        let values = try bundleURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw UpdaterError.invalidBundle(bundleURL.lastPathComponent)
        }
        guard let executableURL = Bundle(url: bundleURL)?.executableURL,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw UpdaterError.invalidBundle("exécutable introuvable")
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw UpdaterError.signatureInvalid("code \(createStatus)")
        }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var validationError: Unmanaged<CFError>?
        let validStatus = SecStaticCodeCheckValidityWithErrors(staticCode, flags, nil, &validationError)
        guard validStatus == errSecSuccess else {
            let detail = validationError?.takeRetainedValue().localizedDescription ?? "code \(validStatus)"
            throw UpdaterError.signatureInvalid(detail)
        }

        var infoRef: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef)
        guard infoStatus == errSecSuccess,
              let info = infoRef as? [String: Any],
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              !identifier.isEmpty else {
            throw UpdaterError.signatureInvalid("informations de signature illisibles")
        }

        let rawTeamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let teamID = (rawTeamID?.isEmpty == false) ? rawTeamID : nil
        return (identifier: identifier, teamID: teamID)
    }

    static func verifyCandidate(_ candidateURL: URL, expectedBundleID: String, currentTeamID: String?) throws -> BundleVerificationResult {
        guard let bundleID = Bundle(url: candidateURL)?.bundleIdentifier else {
            throw UpdaterError.invalidBundle("CFBundleIdentifier absent")
        }
        guard bundleID == expectedBundleID else {
            throw UpdaterError.identifierMismatch(expected: expectedBundleID, actual: bundleID)
        }
        let info = try signingInfo(at: candidateURL)
        guard info.identifier == expectedBundleID else {
            throw UpdaterError.identifierMismatch(expected: expectedBundleID, actual: info.identifier)
        }
        return try evaluateTeamTransition(currentTeamID: currentTeamID, candidateTeamID: info.teamID)
    }
}

struct ReleaseUpdate: Equatable, Sendable {
    let version: AppVersion
    let tagName: String
    let notes: String
    let htmlURL: URL
    let assetURL: URL?
    let assetName: String?
}

@MainActor
final class AppUpdater: ObservableObject {
    static let repository = "Shengael/macInBox"
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    private static let autoCheckInterval: TimeInterval = 24 * 3600
    private static let lastCheckKey = "lastUpdateCheck"
    static let hadAccessibilityKey = "hadAccessibilityBeforeUpdate"
    static let updatedFromVersionKey = "updatedFromVersion"

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseUpdate)
        case installing
        case error(String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var availableUpdate: ReleaseUpdate?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var currentVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    static func isTrustedAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return host == "github.com" ||
            host == "objects.githubusercontent.com" ||
            host.hasSuffix(".github.com") ||
            host.hasSuffix(".githubusercontent.com")
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case assets
        }
    }

    static func evaluateRelease(data: Data, statusCode: Int, currentVersion: String) throws -> ReleaseUpdate? {
        if statusCode == 404 { return nil }
        if statusCode == 403 || statusCode == 429 { throw UpdaterError.rateLimited }
        guard (200...299).contains(statusCode) else { throw UpdaterError.httpError(statusCode) }

        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        guard let remoteVersion = AppVersion(release.tagName),
              let localVersion = AppVersion(currentVersion),
              remoteVersion > localVersion else { return nil }

        let asset = release.assets.first(where: { $0.name.caseInsensitiveCompare("MacInBox.zip") == .orderedSame })
            ?? release.assets.first(where: {
                let lower = $0.name.lowercased()
                return lower.hasSuffix(".zip") && lower.contains("macinbox")
            })
            ?? release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })

        if let asset, !isTrustedAssetURL(asset.browserDownloadURL) {
            throw UpdaterError.untrustedDownloadHost(asset.browserDownloadURL.host ?? "")
        }

        return ReleaseUpdate(
            version: remoteVersion,
            tagName: release.tagName,
            notes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            htmlURL: release.htmlURL,
            assetURL: asset?.browserDownloadURL,
            assetName: asset?.name
        )
    }

    func checkAutomaticallyIfNeeded(enabled: Bool) {
        guard enabled else { return }
        let lastCheck = defaults.double(forKey: Self.lastCheckKey)
        if lastCheck > 0, Date().timeIntervalSince1970 - lastCheck < Self.autoCheckInterval {
            return
        }
        checkForUpdates(interactive: false)
    }

    func checkForUpdates(interactive: Bool) {
        guard status != .checking, status != .installing else { return }
        status = .checking

        var request = URLRequest(url: Self.latestReleaseURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("MacInBox/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        let currentVersion = currentVersionString
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw UpdaterError.invalidResponse }
                let update = try Self.evaluateRelease(data: data, statusCode: http.statusCode, currentVersion: currentVersion)
                if (200...299).contains(http.statusCode) || http.statusCode == 404 {
                    defaults.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                }
                availableUpdate = update
                if let update {
                    status = .available(update)
                    if interactive { promptToInstall(update) }
                } else {
                    status = .upToDate
                    if interactive {
                        showAlert(
                            "MacInBox est à jour",
                            "Tu utilises la dernière version disponible (\(currentVersion))."
                        )
                    }
                }
            } catch {
                let message = error.localizedDescription
                status = .error(message)
                if interactive {
                    showAlert("Impossible de vérifier les mises à jour", message)
                }
            }
        }
    }

    func promptToInstall(_ update: ReleaseUpdate) {
        let alert = NSAlert()
        alert.messageText = "Mise à jour disponible : MacInBox \(update.version)"
        let header = "Version installée : \(currentVersionString)."
        if !update.notes.isEmpty {
            let truncated = update.notes.count > 600
                ? String(update.notes.prefix(600)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                : update.notes
            alert.informativeText = "\(header)\n\n\(truncated)"
        } else {
            alert.informativeText = header
        }

        if update.assetURL != nil {
            alert.addButton(withTitle: "Installer et relancer")
            alert.addButton(withTitle: "Voir sur GitHub")
            alert.addButton(withTitle: "Plus tard")
            NSApp.activate()
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                installUpdate(update)
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(update.htmlURL)
            default:
                break
            }
        } else {
            alert.addButton(withTitle: "Ouvrir sur GitHub")
            alert.addButton(withTitle: "Fermer")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(update.htmlURL)
            }
        }
    }

    func installUpdate(_ update: ReleaseUpdate) {
        guard status != .installing else { return }
        guard let assetURL = update.assetURL else {
            NSWorkspace.shared.open(update.htmlURL)
            return
        }
        guard Self.isTrustedAssetURL(assetURL) else {
            let message = UpdaterError.untrustedDownloadHost(assetURL.host ?? "").localizedDescription
            status = .error(message)
            showAlert("Mise à jour annulée", message)
            return
        }

        let targetURL = AppLocation.targetInstallURL()
        let parentURL = targetURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentURL.path) else {
            let message = UpdaterError.destinationNotWritable(parentURL.path).localizedDescription
            status = .error(message)
            showAlert("Mise à jour impossible", message)
            return
        }

        status = .installing
        let expectedBundleID = Bundle.main.bundleIdentifier ?? "local.macinbox.app"
        let currentBundleURL = Bundle.main.bundleURL

        Task {
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("macinbox-update-\(UUID().uuidString)", isDirectory: true)
            var handedOff = false
            defer {
                if !handedOff { try? FileManager.default.removeItem(at: workDir) }
            }

            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                var request = URLRequest(url: assetURL, timeoutInterval: 120)
                request.setValue("MacInBox/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

                let (downloadedURL, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse else { throw UpdaterError.invalidResponse }
                guard (200...299).contains(http.statusCode) else { throw UpdaterError.httpError(http.statusCode) }
                if let finalURL = http.url, !Self.isTrustedAssetURL(finalURL) {
                    throw UpdaterError.untrustedDownloadHost(finalURL.host ?? "")
                }

                let zipURL = workDir.appendingPathComponent("MacInBox.zip")
                try FileManager.default.moveItem(at: downloadedURL, to: zipURL)

                let extractedURL = workDir.appendingPathComponent("extracted", isDirectory: true)
                let (stagedApp, verification) = try await Task.detached(priority: .userInitiated) {
                    () throws -> (URL, BundleVerificationResult) in
                    try FileManager.default.createDirectory(at: extractedURL, withIntermediateDirectories: true)
                    let ditto = Process()
                    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    ditto.arguments = ["-x", "-k", zipURL.path, extractedURL.path]
                    ditto.standardOutput = FileHandle.nullDevice
                    ditto.standardError = FileHandle.nullDevice
                    try ditto.run()
                    ditto.waitUntilExit()
                    guard ditto.terminationStatus == 0 else {
                        throw UpdaterError.archiveExtractionFailed
                    }

                    guard let appURL = Self.findAppBundle(in: extractedURL) else {
                        throw UpdaterError.missingAppBundle
                    }
                    let currentTeamID = (try? BundleVerifier.signingInfo(at: currentBundleURL))?.teamID
                    let result = try BundleVerifier.verifyCandidate(
                        appURL,
                        expectedBundleID: expectedBundleID,
                        currentTeamID: currentTeamID
                    )
                    return (appURL, result)
                }.value

                if case .requiresAdhocConfirmation(let currentTeamID) = verification {
                    let confirm = NSAlert()
                    confirm.alertStyle = .warning
                    confirm.messageText = "Signature ad hoc détectée"
                    confirm.informativeText = "La version installée est signée par l’équipe \(currentTeamID), mais la mise à jour téléchargée est signée en ad hoc. Si tu continues, macOS pourra demander de réautoriser l’Accessibilité et l’Enregistrement de l’écran."
                    confirm.addButton(withTitle: "Installer quand même")
                    confirm.addButton(withTitle: "Annuler")
                    NSApp.activate()
                    guard confirm.runModal() == .alertFirstButtonReturn else {
                        status = .available(update)
                        return
                    }
                }

                defaults.set(AXIsProcessTrusted(), forKey: Self.hadAccessibilityKey)
                defaults.set(currentVersionString, forKey: Self.updatedFromVersionKey)
                try Self.spawnAtomicInstaller(sourceApp: stagedApp, targetApp: targetURL, cleanupDir: workDir)
                handedOff = true
                NSApp.terminate(nil)
            } catch {
                let message = error.localizedDescription
                status = .error(message)
                showAlert("Échec de la mise à jour", message)
            }
        }
    }

    func installCurrentBundleToApplications() throws {
        let currentURL = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        guard !AppLocation.isInApplications(currentURL) else { return }
        let targetURL = AppLocation.defaultInstallURL
        let parentURL = targetURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentURL.path) else {
            throw UpdaterError.destinationNotWritable(parentURL.path)
        }
        _ = try BundleVerifier.signingInfo(at: currentURL)
        try Self.spawnAtomicInstaller(sourceApp: currentURL, targetApp: targetURL, cleanupDir: nil)
        NSApp.terminate(nil)
    }

    nonisolated private static func findAppBundle(in directory: URL) -> URL? {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent("MacInBox.app", isDirectory: true)
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator {
            if url.pathComponents.contains("__MACOSX") {
                enumerator.skipDescendants()
                continue
            }
            if url.lastPathComponent == "MacInBox.app" {
                return url
            }
            if url.pathExtension == "app" {
                enumerator.skipDescendants()
            }
        }
        return nil
    }

    private static func spawnAtomicInstaller(sourceApp: URL, targetApp: URL, cleanupDir: URL?) throws {
        let script = """
        set -eu
        pid="$1"
        src="$2"
        target="$3"
        cleanup="$4"
        dest_dir=$(dirname "$target")
        stage_dir=$(mktemp -d "$dest_dir/.MacInBox.stage.XXXXXX")
        backup=""
        cleanup_on_exit() {
            if [ -n "$backup" ] && [ -d "$backup" ] && [ ! -e "$target" ]; then
                mv "$backup" "$target" || true
            fi
            rm -rf "$stage_dir"
            if [ -n "$cleanup" ]; then rm -rf "$cleanup"; fi
        }
        trap cleanup_on_exit EXIT
        i=0
        while [ "$i" -lt 150 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            exit 1
        fi
        /usr/bin/ditto "$src" "$stage_dir/MacInBox.app"
        /usr/bin/codesign --verify --strict "$stage_dir/MacInBox.app"
        if [ -e "$target" ]; then
            backup="$dest_dir/.MacInBox.backup.$$.app"
            rm -rf "$backup"
            mv "$target" "$backup"
        fi
        mv "$stage_dir/MacInBox.app" "$target"
        if [ -n "$backup" ] && [ -d "$backup" ]; then
            rm -rf "$backup"
            backup=""
        fi
        /usr/bin/open "$target"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", script, "macinbox-install",
            String(ProcessInfo.processInfo.processIdentifier),
            sourceApp.path,
            targetApp.path,
            cleanupDir?.path ?? ""
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UpdaterError.launchFailed(error.localizedDescription)
        }
    }

    private func showAlert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }
}
