import AppKit
import Observation
import Security
import UniformTypeIdentifiers

// MARK: - Apple Account

/// Transporter signs in with the real Apple Account password through private AuthKit, which needs Apple's
/// `com.apple.authkit.client.private` entitlement. altool's equivalent is an app-specific password.
enum Auth {
    /// No `-p`: altool then reads the password from stdin, which keeps it out of `ps`, out of the process
    /// environment (readable by any same-user process) and out of altool's own child processes.
    static func args(_ appleID: String) -> [String] { ["-u", appleID] }

    /// An email that can't be mistaken for an altool flag.
    static func isValidAppleID(_ appleID: String) -> Bool {
        appleID.wholeMatch(of: #/[^\s@\-][^\s@]*@[^\s@]+\.[^\s@]+/#) != nil
    }
}

/// A team (App Store Connect provider) an Apple Account can deliver for.
struct Provider: Codable, Hashable, Identifiable {
    var name: String
    var shortName: String
    var publicID: String
    var teamID: String
    /// `INDIVIDUAL` or `COMPANY`; optional so lists saved before it existed still decode.
    var entityType: String?
    var apiKeyID: String?
    var apiIssuerID: String?

    var id: String { publicID }
    var isIndividual: Bool { entityType == "INDIVIDUAL" }

    /// Reads `altool --list-providers --output-format json`: App Store Connect's JSON:API `actors?include=provider`
    /// response, whose `included` providers carry the provider ID, team name and developer team ID.
    static func parse(_ output: String) -> [Provider] {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"),
              let response = try? JSONDecoder().decode(ActorsResponse.self, from: Data(output[start...end].utf8))
        else { return [] }
        return (response.included ?? [])
            .filter { $0.type == "providers" }
            .map { Provider(name: $0.attributes?.name ?? $0.id, shortName: $0.attributes?.shortName ?? "",
                            publicID: $0.id, teamID: $0.attributes?.developerTeamId ?? "",
                            entityType: $0.attributes?.entityType) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private struct ActorsResponse: Decodable {
        struct Resource: Decodable {
            struct Attributes: Decodable {
                var name: String?
                var shortName: String?
                var developerTeamId: String?
                var entityType: String?
            }
            var id: String
            var type: String
            var attributes: Attributes?
        }
        var included: [Resource]?
    }
}

struct Account: Codable, Hashable, Identifiable {
    var appleID: String
    var providers: [Provider] = []

    var id: String { appleID }
    /// With no team list, altool picks the account's only provider itself.
    var defaultTarget: Target { Target(appleID: appleID, publicID: providers.first?.publicID) }

    /// Sidebar rows, identified by the Target that selects them: inside a ForEach, SwiftUI's List uses the
    /// element ID as the selection value and ignores `.tag`, so the ID itself must be the Target.
    /// A single team-less row stands in when the teams couldn't be listed.
    var rows: [(provider: Provider?, target: Target)] {
        providers.isEmpty ? [(nil, defaultTarget)]
            : providers.map { ($0, Target(appleID: appleID, publicID: $0.publicID)) }
    }
}

/// Where a package is delivered: an Apple Account and, when known, one of its teams.
struct Target: Codable, Hashable {
    var appleID: String
    var publicID: String?
}

extension [Account] {
    /// The account and team to deliver for when only a Team ID is given, as agents do. A team several signed-in
    /// accounts share goes to `preferred` (the account selected in the sidebar) when it has it, else the first.
    func target(forTeam teamID: String, preferring preferred: String? = nil) -> Target? {
        let teamID = teamID.trimmingCharacters(in: .whitespaces).uppercased()
        guard !teamID.isEmpty else { return nil }  // providers listed without a Team ID must never match
        let ordered = filter { $0.appleID == preferred } + filter { $0.appleID != preferred }
        for account in ordered {
            if let provider = account.providers.first(where: { $0.teamID.uppercased() == teamID }) {
                return Target(appleID: account.appleID, publicID: provider.publicID)
            }
        }
        return nil
    }
}

enum Keychain {
    private static func query(_ account: String, service: String = "Shipper") -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func save(_ password: String, for account: String, service: String = "Shipper") -> Bool {
        var q = query(account, service: service)
        let data = Data(password.utf8)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        q[kSecValueData] = data
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func read(_ account: String, service: String = "Shipper") -> (value: String?, status: OSStatus) {
        var q = query(account, service: service)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess else { return (nil, status) }
        guard let data = out as? Data, let value = String(data: data, encoding: .utf8) else {
            return (nil, errSecDecode)
        }
        return (value, errSecSuccess)
    }

    static func load(_ account: String, service: String = "Shipper") -> String? {
        read(account, service: service).value
    }

    static func delete(_ account: String, service: String = "Shipper") {
        SecItemDelete(query(account, service: service) as CFDictionary)
    }
}

// MARK: - altool

/// Thin wrapper over `xcrun altool`, the CLI front end of the same ContentDelivery.framework Transporter ships.
enum Altool {
    /// Runs altool with the password on stdin, streaming each output line to `onLine`. Returns the exit status.
    static func run(_ args: [String], password: String, process: Process = Process(),
                    onLine: @escaping @MainActor (String) -> Void) async -> Int32 {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["altool"] + args
        let pipe = Pipe()
        let input = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = input
        do {
            try process.run()
        } catch {
            await onLine("ERROR: \(error.localizedDescription)")
            return -1
        }
        input.fileHandleForWriting.write(Data((password + "\n").utf8))
        try? input.fileHandleForWriting.close()
        do {
            for try await line in pipe.fileHandleForReading.bytes.lines { await onLine(line) }
        } catch {}
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Drops altool's timestamp and `[altool.xxx]` tag.
    static func clean(_ line: String) -> String {
        line.replacing(#/^\d{4}-\d\d-\d\d [\d:.]+ /#, with: "")
            .replacing(#/\[altool\.\w+\] /#, with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// The message of an error line, skipping altool's `ExitFailure` summary and internal KPI logging noise.
    static func issue(in line: String) -> String? {
        guard line.hasPrefix("ERROR:"), !line.contains("ExitFailure"), !line.contains("Logging KPI") else { return nil }
        return line.dropFirst("ERROR:".count).trimmingCharacters(in: .whitespaces)
    }

    /// The issue to show a person: altool follows a raw `Error Domain=…` dump with the same message in plain words.
    /// With `--output-format json` only the raw dump is printed, so its quoted message is pulled out instead.
    static func headline(_ issues: [String]) -> String? {
        if let plain = issues.first(where: { !$0.contains("Error Domain=") }) { return plain }
        guard let raw = issues.first else { return nil }
        return raw.firstMatch(of: #/Code=(-?\d+) "([^"]+)"/#).map { "\($0.2) (\($0.1))" } ?? raw
    }

    static func percent(in line: String) -> Double? {
        line.firstMatch(of: #/(\d{1,3}(?:\.\d+)?)\s?%/#).flatMap { Double($0.1) }.map { min($0, 100) }
    }

    static func deliveryID(in line: String) -> String? {
        line.firstMatch(of: #/Delivery UUID:\s*([0-9A-Fa-f-]{36})/#).map { String($0.1) }
    }
}

// MARK: - Package info

struct PackageInfo: Codable, Equatable {
    var name: String
    var bundleID: String
    var version: String
    var build: String
    /// PNG bytes of an .ipa's app icon; nil for .pkg and for builds that keep the icon only in Assets.car.
    var icon: Data?

    /// Reads the app's identity straight out of the archive; bsdtar handles both zip (.ipa) and xar (.pkg).
    static func read(_ url: URL) -> PackageInfo? {
        url.pathExtension.lowercased() == "ipa" ? ipa(url) : pkg(url)
    }

    private static func ipa(_ url: URL) -> PackageInfo? {
        guard let entries = tar("-tf", url).flatMap({ String(data: $0, encoding: .utf8) })?.split(separator: "\n").map(String.init),
              let path = entries.first(where: { $0.wholeMatch(of: #/Payload\/[^\/]+\.app\/Info\.plist/#) != nil }),
              let data = tar("-xOf", url, path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var info = fromPlist(plist)
        else { return nil }
        info.icon = iconPath(plist, in: entries, app: String(path.dropLast("Info.plist".count))).flatMap { tar("-xOf", url, $0) }
        return info
    }

    /// The loose icon PNG the plist names, from the app's top level (not its extensions or frameworks).
    /// Xcode stores these Apple-crushed (CgBI); macOS ImageIO decodes them.
    static func iconPath(_ plist: [String: Any], in entries: [String], app: String) -> String? {
        let names = ["CFBundleIcons", "CFBundleIcons~ipad"].flatMap {
            ((plist[$0] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleIconFiles"] as? [String] ?? []
        }
        // ponytail: picks the name that sorts last (76x76 over 60x60, @3x over @2x), not by reading pixel sizes.
        return entries.filter { entry in
            guard entry.hasPrefix(app), entry.hasSuffix(".png") else { return false }
            let file = entry.dropFirst(app.count)
            return !file.contains("/") && names.contains { file.hasPrefix($0) }
        }.max()
    }

    private static func pkg(_ url: URL) -> PackageInfo? {
        tar("-xOf", url, "Distribution").flatMap { String(data: $0, encoding: .utf8) }.flatMap(fromDistribution)
    }

    static func fromPlist(_ p: [String: Any]) -> PackageInfo? {
        guard let id = p["CFBundleIdentifier"] as? String else { return nil }
        return PackageInfo(
            name: (p["CFBundleDisplayName"] ?? p["CFBundleName"]) as? String ?? id,
            bundleID: id,
            version: p["CFBundleShortVersionString"] as? String ?? "—",
            build: p["CFBundleVersion"] as? String ?? "—")
    }

    /// Parses the first `<bundle …/>` that productbuild writes into a .pkg's Distribution file.
    static func fromDistribution(_ xml: String) -> PackageInfo? {
        guard let tag = xml.firstMatch(of: #/<bundle\s([^>]*)>/#) else { return nil }
        var attrs: [String: String] = [:]
        for m in tag.1.matches(of: #/(\w+)="([^"]*)"/#) { attrs[String(m.1)] = String(m.2) }
        guard let id = attrs["id"] else { return nil }
        let name = attrs["path"].map { ($0 as NSString).lastPathComponent.replacing(".app", with: "") }
        return PackageInfo(name: name ?? id, bundleID: id,
                           version: attrs["CFBundleShortVersionString"] ?? "—", build: attrs["CFBundleVersion"] ?? "—")
    }

    /// Archives are untrusted input: output past `limit` (a zip-bomb Info.plist, say) is refused, not buffered.
    private static func tar(_ flag: String, _ url: URL, _ member: String? = nil, limit: Int = 16 << 20) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = [flag, url.path] + (member.map { [$0] } ?? [])  // url.path is absolute, so never a flag
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        var data = Data()
        while data.count <= limit, let chunk = try? pipe.fileHandleForReading.read(upToCount: 1 << 20), !chunk.isEmpty {
            data.append(chunk)
        }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        return p.terminationStatus == 0 && data.count <= limit ? data : nil
    }
}

// MARK: - Queue

@Observable @MainActor
final class Job: Identifiable {
    enum State: String, Codable { case ready, verifying, delivering, verified, uploaded, processing, delivered, failed, stopped }

    let id = UUID()
    let url: URL
    let target: Target
    let size: Int64
    var info: PackageInfo?
    var state = State.ready
    var progress: Double?
    var log: [String] = []
    var issues: [String] = []
    var deliveryID: String?
    var issue: String?
    /// Passed `--validate-app`; only then is Deliver offered.
    var verified = false
    @ObservationIgnored var process: Process?

    var isRunning: Bool { state == .verifying || state == .delivering }
    var isPending: Bool { isRunning || state == .processing }
    var name: String { info?.name ?? url.deletingPathExtension().lastPathComponent }

    /// Focused next steps for the validation errors that most often have a direct project-side fix.
    var validationSuggestions: [String] {
        let output = issues.joined(separator: "\n").lowercased()
        var suggestions: [String] = []
        if info == nil {
            suggestions.append("Shipper could not read this package's app metadata. Re-export a complete .ipa or .pkg and try again.")
        }
        if output.contains("provisioning") || output.contains("code signature") || output.contains("codesign") || output.contains("signature") {
            suggestions.append("Check the signing certificate and provisioning profile, then export the archive again for App Store distribution.")
        }
        if output.contains("bundle identifier") || output.contains("bundle id") || output.contains("bundleid") {
            suggestions.append("Confirm the package's bundle ID matches the app record and the selected developer team.")
        }
        if output.contains("build number") || output.contains("cfbundleversion") || output.contains("version number") {
            suggestions.append("Check the version and build number in the archive, and make sure the build number has not already been uploaded for this version.")
        }
        if output.contains("already been uploaded") || output.contains("duplicate") {
            suggestions.append("Increment the build number, export a new package, and upload that build.")
        }
        if suggestions.isEmpty {
            suggestions.append("Open the full log for Apple's validation message. Check the archive, signing, app record, and selected developer team, then verify again.")
        }
        return suggestions
    }

    var validationReport: String {
        var lines = ["Preflight validation: \(verified ? "passed" : "failed")"]
        if let info { lines += ["App: \(info.name)", "Bundle ID: \(info.bundleID)", "Version: \(info.version) (\(info.build))"] }
        if !verified {
            if !issues.isEmpty { lines += ["Findings:", issues.joined(separator: "\n")] }
            lines += ["Suggested next steps:", validationSuggestions.map { "• \($0)" }.joined(separator: "\n")]
        }
        return lines.joined(separator: "\n")
    }

    init(url: URL, target: Target) {
        self.url = url
        self.target = target
        size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    /// What a delivered job keeps across launches; the package itself may since have moved or been deleted.
    struct Saved: Codable {
        var url: URL
        var target: Target
        var size: Int64
        var info: PackageInfo?
        var deliveryID: String?
        var log: [String]
        var state: State?
        var issue: String?
    }

    var saved: Saved { Saved(url: url, target: target, size: size, info: info, deliveryID: deliveryID, log: log, state: state, issue: issue) }

    init(delivered saved: Saved) {
        url = saved.url
        target = saved.target
        size = saved.size
        info = saved.info
        deliveryID = saved.deliveryID
        log = saved.log
        state = saved.state ?? .delivered
        issue = saved.issue
        verified = state == .delivered || state == .uploaded || state == .processing || saved.deliveryID != nil
    }

    func handle(_ raw: String) {
        let line = Altool.clean(raw)
        guard !line.isEmpty else { return }
        if let p = Altool.percent(in: line) {
            progress = p
            // Keep one progress line in the log instead of hundreds.
            if let last = log.last, Altool.percent(in: last) != nil { log.removeLast() }
        }
        log.append(line)
        if let issue = Altool.issue(in: line) { issues.append(issue) }
        if let id = Altool.deliveryID(in: line) { deliveryID = id }
    }
}

@Observable @MainActor
final class Store {
    private static let passwordVaultAccount = "apple-account-passwords"
    private static let passwordVaultService = "Shipper Credentials"

    /// Signed-in Apple Accounts and their teams; app-specific passwords share one protected Keychain item.
    var accounts: [Account] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(accounts), forKey: "accounts") }
    }
    /// The developer account picked in the sidebar, remembered across launches; added packages are delivered for it.
    var selection: Target? {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(selection), forKey: "selection") }
    }
    /// Delivered jobs are kept across launches until removed or cleared.
    // ponytail: icons and logs sit in UserDefaults; move to a file in Application Support if histories grow large.
    var jobs: [Job] = [] {
        didSet { saveDelivered() }
    }
    /// Why an account's teams couldn't be refreshed, by Apple ID.
    var refreshErrors: [String: String] = [:]
    /// Apple IDs whose teams are being fetched right now.
    var refreshing: Set<String> = []
    /// Shows the Connect AI Agents sheet; set from the app menu.
    var showsAgentSetup = false
    /// Team IDs the local AI-agent bridge may upload to. Existing installs retain their current access once;
    /// newly discovered teams require an explicit opt-in.
    var agentAllowedTeamIDs: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(agentAllowedTeamIDs), forKey: "agentAllowedTeamIDs") }
    }
    var apiKeyTarget: Target?
    var showsAPIKeySetup = false
    var dismissedAPIKeyNotices: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(dismissedAPIKeyNotices), forKey: "dismissedAPIKeyNotices") }
    }
    @ObservationIgnored private var cachedAccountPasswords: [String: String]?

    init() {
        let defaults = UserDefaults.standard
        accounts = defaults.data(forKey: "accounts").flatMap { try? JSONDecoder().decode([Account].self, from: $0) } ?? []
        if let savedTeamIDs = defaults.stringArray(forKey: "agentAllowedTeamIDs") {
            agentAllowedTeamIDs = Set(savedTeamIDs)
        } else {
            agentAllowedTeamIDs = Set(accounts.flatMap(\.providers).map(\.teamID).filter { !$0.isEmpty })
            defaults.set(Array(agentAllowedTeamIDs), forKey: "agentAllowedTeamIDs")
        }
        dismissedAPIKeyNotices = Set(defaults.stringArray(forKey: "dismissedAPIKeyNotices") ?? [])
        // Team lists change rarely but do change (new teams, renamed companies), so re-read them each launch.
        for account in accounts {
            Task { await refresh(account.appleID) }
        }
        let saved = defaults.data(forKey: "selection").flatMap { try? JSONDecoder().decode(Target.self, from: $0) }
        selection = saved.flatMap { isValid($0) ? $0 : nil } ?? accounts.first?.defaultTarget
        jobs = (defaults.data(forKey: "delivered").flatMap { try? JSONDecoder().decode([Job.Saved].self, from: $0) } ?? [])
            .map { Job(delivered: $0) }
        for job in jobs where job.state == .processing { monitorProcessing(job) }
    }

    private func saveDelivered() {
        let delivered = jobs.filter { [.uploaded, .processing, .delivered, .failed, .stopped].contains($0.state) && $0.deliveryID != nil }.map(\.saved)
        UserDefaults.standard.set(try? JSONEncoder().encode(delivered), forKey: "delivered")
    }

    private func apiKeychainAccount(_ appleID: String, _ teamID: String) -> String { "\(appleID)|\(teamID)" }

    /// Loads the shared credential item and migrates any existing per-account items into it once.
    private func accountPasswords() -> [String: String]? {
        if let cachedAccountPasswords { return cachedAccountPasswords }

        let vault = Keychain.read(Self.passwordVaultAccount, service: Self.passwordVaultService)
        var passwords: [String: String]
        switch vault.status {
        case errSecSuccess:
            guard let value = vault.value, let data = value.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
            passwords = decoded
        case errSecItemNotFound:
            passwords = [:]
        default:
            return nil
        }

        var migrated: [String] = []
        for account in accounts where passwords[account.appleID] == nil {
            let legacy = Keychain.read(account.appleID)
            if legacy.status == errSecSuccess, let password = legacy.value {
                passwords[account.appleID] = password
                migrated.append(account.appleID)
            } else if legacy.status != errSecItemNotFound {
                return nil
            }
        }

        if !migrated.isEmpty {
            guard let data = try? JSONEncoder().encode(passwords), let value = String(data: data, encoding: .utf8),
                  Keychain.save(value, for: Self.passwordVaultAccount, service: Self.passwordVaultService) else { return nil }
            for appleID in migrated { Keychain.delete(appleID) }
        }

        cachedAccountPasswords = passwords
        return passwords
    }

    private func saveAccountPasswords(_ passwords: [String: String]) -> Bool {
        if passwords.isEmpty {
            Keychain.delete(Self.passwordVaultAccount, service: Self.passwordVaultService)
            cachedAccountPasswords = [:]
            return true
        }
        guard let data = try? JSONEncoder().encode(passwords), let value = String(data: data, encoding: .utf8),
              Keychain.save(value, for: Self.passwordVaultAccount, service: Self.passwordVaultService) else { return false }
        cachedAccountPasswords = passwords
        return true
    }

    func apiPrivateKey(for target: Target) -> String? {
        guard let teamID = accounts.teamID(of: target) else { return nil }
        return Keychain.load(apiKeychainAccount(target.appleID, teamID), service: "Shipper ASC API")
    }

    func shouldShowAPIKeyNotice(for target: Target) -> Bool {
        guard let teamID = accounts.teamID(of: target), !teamID.isEmpty,
              let provider = accounts.first(where: { $0.appleID == target.appleID })?.providers.first(where: { $0.publicID == target.publicID }) else { return false }
        return (provider.apiKeyID == nil || provider.apiIssuerID == nil) && !dismissedAPIKeyNotices.contains(teamID)
    }

    func dismissAPIKeyNotice(for target: Target) {
        guard let teamID = accounts.teamID(of: target), !teamID.isEmpty else { return }
        dismissedAPIKeyNotices.insert(teamID)
    }

    func showAPIKeySetup(for target: Target) {
        apiKeyTarget = target
        showsAPIKeySetup = true
    }

    func saveAPIKey(for target: Target, keyID: String, issuerID: String, privateKey: String) -> String? {
        guard let accountIndex = accounts.firstIndex(where: { $0.appleID == target.appleID }),
              let providerIndex = accounts[accountIndex].providers.firstIndex(where: { $0.publicID == target.publicID }),
              let teamID = accounts.teamID(of: target) else { return "Developer account not found." }
        guard !keyID.isEmpty, !issuerID.isEmpty, privateKey.contains("BEGIN PRIVATE KEY") else {
            return "Enter the Key ID, Issuer ID, and a .p8 private key."
        }
        guard ASCStatus.validPrivateKey(privateKey) else { return "This .p8 private key is not a valid App Store Connect signing key." }
        guard Keychain.save(privateKey, for: apiKeychainAccount(target.appleID, teamID), service: "Shipper ASC API") else {
            return "The API key couldn't be saved to the Keychain."
        }
        accounts[accountIndex].providers[providerIndex].apiKeyID = keyID
        accounts[accountIndex].providers[providerIndex].apiIssuerID = issuerID
        return nil
    }

    func removeAPIKey(for target: Target) {
        guard let accountIndex = accounts.firstIndex(where: { $0.appleID == target.appleID }),
              let providerIndex = accounts[accountIndex].providers.firstIndex(where: { $0.publicID == target.publicID }),
              let teamID = accounts.teamID(of: target) else { return }
        Keychain.delete(apiKeychainAccount(target.appleID, teamID), service: "Shipper ASC API")
        accounts[accountIndex].providers[providerIndex].apiKeyID = nil
        accounts[accountIndex].providers[providerIndex].apiIssuerID = nil
        if let teamID = accounts.teamID(of: target) { dismissedAPIKeyNotices.remove(teamID) }
    }

    /// Shipper 1.3 and older had the bundle ID io.github.huygenlabs.shipper, so their settings live in that domain.
    /// Copies them over once, then deletes the old copy. Keychain items are keyed by service, not bundle ID, so they stay.
    static func moveFromOldBundleID(_ old: String = "io.github.huygenlabs.shipper", to defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: "accounts") == nil,
              let saved = UserDefaults.standard.persistentDomain(forName: old), !saved.isEmpty else { return }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        UserDefaults.standard.removePersistentDomain(forName: old)
    }

    /// Shipper 1.1 and older were saved as "AppUploader". Moves their settings and passwords over once, then deletes
    /// the old copies. Called at launch before the store loads; drop it once nobody runs 1.1.
    static func moveFromOldName() {
        let old = "local.appuploader.AppUploader", defaults = UserDefaults.standard
        guard defaults.object(forKey: "accounts") == nil, let saved = UserDefaults(suiteName: old),
              let data = saved.data(forKey: "accounts") else { return }
        for key in ["accounts", "selection", Updater.autoCheckKey] { defaults.set(saved.object(forKey: key), forKey: key) }
        for account in (try? JSONDecoder().decode([Account].self, from: data)) ?? [] {
            if let password = Keychain.load(account.appleID, service: "AppUploader"), Keychain.save(password, for: account.appleID) {
                Keychain.delete(account.appleID, service: "AppUploader")
            }
        }
        defaults.removePersistentDomain(forName: old)
    }

    /// The target still names a signed-in account and, if it has one, a team that account still has.
    private func isValid(_ target: Target) -> Bool {
        guard let account = accounts.first(where: { $0.appleID == target.appleID }) else { return false }
        return target.publicID == nil ? account.providers.isEmpty : account.providers.contains { $0.publicID == target.publicID }
    }

    var selectedProvider: Provider? {
        accounts.first { $0.appleID == selection?.appleID }?.providers.first { $0.publicID == selection?.publicID }
    }

    /// Signs in the way Transporter does: by asking App Store Connect for the account's providers (teams).
    /// Returns the error to show, or nil when signed in. Signing in again with a known account refreshes it.
    func signIn(_ appleID: String, password: String) async -> String? {
        guard Auth.isValidAppleID(appleID) else { return "Enter your Apple Account email address." }
        let (providers, error) = await fetchProviders(appleID, password: password)
        if let error { return error }
        guard var passwords = accountPasswords() else { return "Shipper couldn't access your saved passwords in Keychain." }
        passwords[appleID] = password
        guard saveAccountPasswords(passwords) else { return "Signed in, but the password couldn't be saved to the Keychain." }
        Keychain.delete(appleID) // Remove a stale per-account entry left by an older Shipper version.
        let oldProviders = accounts.first(where: { $0.appleID == appleID })?.providers ?? []
        let account = Account(appleID: appleID, providers: preservingAPIKeys(in: providers, from: oldProviders))
        if let i = accounts.firstIndex(where: { $0.appleID == appleID }) { accounts[i] = account } else { accounts.append(account) }
        selection = account.defaultTarget
        return nil
    }

    /// Re-reads an account's teams with its saved password.
    func refresh(_ appleID: String) async {
        guard !refreshing.contains(appleID) else { return }
        guard let passwords = accountPasswords() else {
            refreshErrors[appleID] = "Shipper couldn't access saved passwords in Keychain."
            return
        }
        // Never send an empty password, since failed logins can lock the account.
        guard let password = passwords[appleID] else {
            refreshErrors[appleID] = Self.missingPassword
            return
        }
        refreshing.insert(appleID)
        let (providers, error) = await fetchProviders(appleID, password: password)
        refreshing.remove(appleID)
        refreshErrors[appleID] = error
        guard error == nil, let i = accounts.firstIndex(where: { $0.appleID == appleID }) else { return }
        accounts[i].providers = preservingAPIKeys(in: providers, from: accounts[i].providers)
        if let current = selection, current.appleID == appleID, !isValid(current) { selection = accounts[i].defaultTarget }
    }

    private func fetchProviders(_ appleID: String, password: String) async -> (providers: [Provider], error: String?) {
        var output: [String] = []
        let status = await Altool.run(["--list-providers", "--output-format", "json"] + Auth.args(appleID),
                                      password: password) { output.append($0) }
        guard status == 0 else {
            let issues = output.compactMap { Altool.issue(in: Altool.clean($0)) }
            return ([], Altool.headline(issues) ?? "Sign in failed (altool exit code \(status)).")
        }
        return (Provider.parse(output.joined(separator: "\n")), nil)
    }

    private func preservingAPIKeys(in providers: [Provider], from old: [Provider]) -> [Provider] {
        providers.map { provider in
            guard let saved = old.first(where: { $0.publicID == provider.publicID }) else { return provider }
            var updated = provider
            updated.apiKeyID = saved.apiKeyID
            updated.apiIssuerID = saved.apiIssuerID
            return updated
        }
    }

    func signOut(_ appleID: String) {
        guard var passwords = accountPasswords() else {
            refreshErrors[appleID] = "Shipper couldn't access saved passwords in Keychain. Try signing out again after allowing access."
            return
        }
        passwords.removeValue(forKey: appleID)
        guard saveAccountPasswords(passwords) else {
            refreshErrors[appleID] = "The saved password couldn't be removed from Keychain. Try signing out again."
            return
        }
        Keychain.delete(appleID) // Clean up a per-account credential if migration was previously interrupted.
        for job in jobs where job.target.appleID == appleID { stop(job) }
        jobs.removeAll { $0.target.appleID == appleID }
        for provider in accounts.first(where: { $0.appleID == appleID })?.providers ?? [] {
            if !provider.teamID.isEmpty {
                Keychain.delete(apiKeychainAccount(appleID, provider.teamID), service: "Shipper ASC API")
            }
        }
        accounts.removeAll { $0.appleID == appleID }
        if selection?.appleID == appleID { selection = accounts.first?.defaultTarget }
    }

    static let missingPassword = "No saved password. Use Add Account to sign in again."

    func add(_ urls: [URL]) {
        guard let target = selection else { return }
        for url in urls.map(\.standardizedFileURL) where url.isFileURL && ["ipa", "pkg"].contains(url.pathExtension.lowercased()) {
            // A drop is a fresh build: only a row still running for this path blocks it. An idle row for the same
            // path (failed, verified, stopped) is replaced; one already sent to Apple stays as history.
            if let old = unfinished(url, target) {
                if old.isPending { continue }
                if old.deliveryID == nil { jobs.removeAll { $0 === old } }
            }
            start(enqueue(url, target), deliver: false)  // verify on add; Deliver unlocks once it passes
        }
    }

    /// The queued job for this file and team, if any. A delivered row is history: a newer build exported to the
    /// same path is a new job.
    func unfinished(_ url: URL, _ target: Target) -> Job? {
        jobs.first { $0.url == url && $0.target == target && $0.state != .delivered }
    }

    func enqueue(_ url: URL, _ target: Target) -> Job {
        let job = Job(url: url, target: target)
        jobs.insert(job, at: 0)  // newest on top
        Task.detached {
            let info = PackageInfo.read(url)
            await MainActor.run { job.info = info }
        }
        return job
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["ipa", "pkg"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { add(panel.urls) }
    }

    /// Verify runs `--validate-app`; Deliver runs `--upload-package`, matching Transporter's two actions.
    func start(_ job: Job, deliver: Bool) {
        guard !job.isPending else { return }
        let appleID = job.target.appleID
        guard let passwords = accountPasswords(), let password = passwords[appleID] else {
            job.state = .failed
            job.issues = [Self.missingPassword]
            job.issue = Self.missingPassword
            NotificationService.failure(job, message: Self.missingPassword)
            return
        }
        job.state = deliver ? .delivering : .verifying
        job.progress = nil
        job.log = []
        job.issues = []
        job.deliveryID = nil
        job.issue = nil
        if !deliver { job.verified = false }
        let process = Process()
        job.process = process
        let args = [deliver ? "--upload-package" : "--validate-app", job.url.path] + Auth.args(appleID)
            + (job.target.publicID.map { ["--provider-public-id", $0] } ?? []) + ["--show-progress"]
        Task {
            let status = await Altool.run(args, password: password, process: process) { job.handle($0) }
            job.process = nil
            guard job.state != .stopped else { return }
            job.state = status == 0 ? (deliver ? .uploaded : .verified) : .failed
            if status == 0, !deliver { job.verified = true }
            if status != 0, job.issues.isEmpty { job.issues = ["altool exited with code \(status) without an error message. See the full log."] }
            if status != 0 {
                let message = Altool.headline(job.issues) ?? "Upload failed. See the full log."
                job.issue = message
                NotificationService.failure(job, message: message)
            }
            saveDelivered()
            if status == 0, deliver {
                guard job.deliveryID != nil else {
                    job.state = .uploaded
                    job.issue = "Upload complete, but Apple did not return an upload ID to check processing status."
                    saveDelivered()
                    return
                }
                job.state = .processing
                saveDelivered()
                monitorProcessing(job)
            }
        }
    }

    private func monitorProcessing(_ job: Job) {
        guard let account = accounts.first(where: { $0.appleID == job.target.appleID }),
              let provider = account.providers.first(where: { $0.publicID == job.target.publicID }),
              let keyID = provider.apiKeyID, let issuerID = provider.apiIssuerID,
              let privateKey = apiPrivateKey(for: job.target) else {
            job.state = .uploaded
            job.issue = "Upload complete. Add an App Store Connect API key to check Apple's processing status."
            saveDelivered()
            return
        }
        Task {
            let deadline = Date().addingTimeInterval(24 * 60 * 60)
            var sawProcessing = false
            while job.state == .processing, Date() < deadline {
                if let result = await ASCStatus.check(info: job.info, keyID: keyID, issuerID: issuerID, privateKey: privateKey) {
                    guard job.state == .processing else { return }
                    switch result {
                    case .valid:
                        job.state = .delivered
                        job.issue = nil
                        saveDelivered()
                        return
                    case .failed(let reason):
                        job.state = .failed
                        job.issue = reason
                        job.issues.append(reason)
                        saveDelivered()
                        NotificationService.failure(job, message: reason)
                        return
                    case .processing:
                        sawProcessing = true
                    }
                }
                try? await Task.sleep(for: .seconds(30))
            }
            if job.state == .processing {
                job.state = .failed
                job.issue = sawProcessing
                    ? "Apple is still processing this build after 24 hours. Check its upload status in App Store Connect."
                    : "Shipper couldn't confirm Apple's processing status for 24 hours. Check the API key and your connection, then check the build in App Store Connect."
                let message = job.issue ?? "Apple processing failed. Check App Store Connect for details."
                job.issues.append(message)
                saveDelivered()
                NotificationService.failure(job, message: message)
            }
        }
    }

    func retryProcessingCheck(_ job: Job) {
        guard [.uploaded, .stopped].contains(job.state), job.deliveryID != nil else { return }
        job.issue = nil
        job.state = .processing
        saveDelivered()
        monitorProcessing(job)
    }

    func retry(_ job: Job) {
        guard !job.isPending, job.deliveryID == nil else { return }
        start(job, deliver: job.verified)
    }

    func isAgentUploadAllowed(for teamID: String) -> Bool {
        agentAllowedTeamIDs.contains(teamID.uppercased())
    }

    func setAgentUploadAllowed(_ allowed: Bool, for teamID: String) {
        let teamID = teamID.uppercased()
        if allowed { agentAllowedTeamIDs.insert(teamID) }
        else { agentAllowedTeamIDs.remove(teamID) }
    }

    func stop(_ job: Job) {
        guard job.isPending else { return }
        job.state = .stopped
        job.process?.terminate()
        saveDelivered()
    }

    func remove(_ job: Job) {
        stop(job)
        jobs.removeAll { $0 === job }
    }

    /// Empties the selected account's list, leaving uploads that are still running.
    func clear() {
        jobs.removeAll { !$0.isPending && $0.target == selection }
    }
}
