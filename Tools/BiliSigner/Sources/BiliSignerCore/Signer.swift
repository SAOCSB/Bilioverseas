import Foundation

/// A certificate with its private key in the keychain, as `security find-identity` lists it.
public struct SigningIdentity: Equatable {
    /// SHA-1 of the certificate, upper-case hex.
    public var sha1: String
    /// Never logged: for a free account it holds the Apple ID.
    public var name: String

    public init(sha1: String, name: String = "") {
        self.sha1 = sha1
        self.name = name
    }
}

/// Signs a copy of an unsigned build for the phone, with a provisioning profile and the development certificate in
/// the login keychain, and packs unsigned builds as IPA files. Xcode's account is not involved.
public final class AppSigner {
    private let runner: CommandRunning
    private let paths: SignerPaths
    private let log: SignerLog
    private var manager: FileManager { .default }

    public init(runner: CommandRunning, paths: SignerPaths, log: SignerLog) {
        self.runner = runner
        self.paths = paths
        self.log = log
    }

    public var signLog: URL { paths.logs.appendingPathComponent("last-sign.log") }

    /// The code-signing identities whose key is in the keychain and whose certificate is still valid.
    public func identities() -> [SigningIdentity] {
        let found = runner.run(Command("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"], timeout: 30))
        return found.succeeded ? Self.parseIdentities(found.output) : []
    }

    static func parseIdentities(_ output: String) -> [SigningIdentity] {
        output.split(separator: "\n").compactMap { line in
            // `  1) 0123…CDEF "Apple Development: … (TEAMID)"`
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0].hasSuffix(")"), parts[1].count == 40, parts[1].allSatisfy(\.isHexDigit) else { return nil }
            let name = parts.count > 2 ? parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) : ""
            return SigningIdentity(sha1: parts[1].uppercased(), name: name)
        }
    }

    /// The entitlements Xcode gives a plain app of a development team (no capabilities).
    static func entitlements(team: String, bundleID: String) -> [String: Any] {
        ["application-identifier": team + "." + bundleID,
         "com.apple.developer.team-identifier": team,
         "get-task-allow": true,
         "keychain-access-groups": [team + "." + bundleID]]
    }

    /// A signed copy of `unsignedApp` (in `work/sign/`), ready to install: its bundle ID set to `bundleID`, `profile`
    /// embedded, signed with the identity `identity` (a certificate SHA-1).
    public func sign(unsignedApp: URL, bundleID: String, team: String, profile: ProvisioningProfile, identity: String,
                     cancel: CancelToken? = nil) -> Result<URL, StepFailure> {
        let folder = paths.work.appendingPathComponent("sign", isDirectory: true)
        let app = folder.appendingPathComponent(unsignedApp.lastPathComponent)
        let entitlementsFile = folder.appendingPathComponent("entitlements.plist")
        do {
            try? manager.removeItem(at: folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: unsignedApp, to: app)
            // Extensions each need a profile of their own: not something this tool has.
            for nested in ["PlugIns", "Extensions", "Watch", "AppClips"] {
                let items = (try? manager.contentsOfDirectory(atPath: app.appendingPathComponent(nested).path)) ?? []
                if !items.isEmpty {
                    return .failure(StepFailure(.unknown, "the app contains \(nested), which this tool cannot sign"))
                }
            }
            let infoURL = app.appendingPathComponent("Info.plist")
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), options: [],
                                                                        format: &format) as? [String: Any] else {
                return .failure(StepFailure(.unknown, "the app's Info.plist could not be read"))
            }
            info["CFBundleIdentifier"] = bundleID
            try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0).write(to: infoURL)
            try? manager.removeItem(at: app.appendingPathComponent("_CodeSignature"))
            try profile.data.write(to: app.appendingPathComponent("embedded.mobileprovision"))
            try PropertyListSerialization.data(fromPropertyList: Self.entitlements(team: team, bundleID: bundleID),
                                               format: .xml, options: 0).write(to: entitlementsFile)
        } catch {
            return .failure(StepFailure(.unknown, "could not prepare the app for signing: \(error.localizedDescription)"))
        }
        try? manager.removeItem(at: signLog)
        // Inside out: what the app carries first, then the app with its entitlements.
        let frameworks = app.appendingPathComponent("Frameworks", isDirectory: true)
        let carried = ((try? manager.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["framework", "dylib"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let base = ["--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
        for item in carried {
            let signed = runner.run(Command("/usr/bin/codesign", base + [item.path], timeout: 120, logFile: signLog), cancel: cancel)
            guard signed.succeeded else { return .failure(FailureReader.signing(signed)) }
        }
        let signed = runner.run(Command("/usr/bin/codesign", base + ["--entitlements", entitlementsFile.path, app.path],
                                        timeout: 120, logFile: signLog), cancel: cancel)
        guard signed.succeeded else { return .failure(FailureReader.signing(signed)) }
        let verified = runner.run(Command("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", app.path],
                                          timeout: 120, logFile: signLog), cancel: cancel)
        guard verified.succeeded else { return .failure(FailureReader.signing(verified)) }
        return .success(app)
    }

    /// Packs an unsigned build as `<name>.ipa` in `folder` (for AltStore and the like, which sign it themselves).
    public func exportIPA(unsignedApp: URL, to folder: URL, name: String) -> Result<URL, StepFailure> {
        let staging = paths.work.appendingPathComponent("ipa", isDirectory: true)
        let payload = staging.appendingPathComponent("Payload", isDirectory: true)
        let packed = staging.appendingPathComponent("packed.ipa")
        let target = folder.appendingPathComponent(name + ".ipa")
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: payload, withIntermediateDirectories: true)
            try manager.copyItem(at: unsignedApp, to: payload.appendingPathComponent(unsignedApp.lastPathComponent))
            let zipped = runner.run(Command("/usr/bin/zip", ["-qry", packed.path, "Payload"], cwd: staging, timeout: 300))
            guard zipped.succeeded else {
                return .failure(StepFailure(.unknown, "zip: " + FailureReader.firstError(in: zipped.output)))
            }
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? manager.removeItem(at: target)
            try manager.moveItem(at: packed, to: target)
            try? manager.removeItem(at: staging)
            return .success(target)
        } catch {
            return .failure(StepFailure(.unknown, "could not write the IPA: \(error.localizedDescription)"))
        }
    }
}
