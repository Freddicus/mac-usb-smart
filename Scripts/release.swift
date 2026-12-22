// Release macsmart: test, build a universal binary, sign it with a Developer ID, notarize it,
// tag (GPG-signed) and publish a GitHub release. Signing happens here, on the maintainer's Mac,
// so the Developer ID private key never leaves the keychain.
//
//   swift Scripts/release.swift 1.0.0 --dry-run     everything except tag, push and publish
//   swift Scripts/release.swift 1.0.0               the real thing
//
// Options:
//   --identity SHA1          signing identity (default: the valid "Developer ID Application"
//                            identity that expires last)
//   --notary-profile NAME    notarytool keychain profile (default: $NOTARY_PROFILE, else OMG_Notary,
//                            the Freddicus Game Studios profile its game ship scripts use). To make one:
//                            xcrun notarytool store-credentials NAME --apple-id ... --team-id ...
//   --skip-notarize          dry runs only: skip notarization
//
// Run from the repository root.

import Foundation

// MARK: - Helpers

struct Failure: Error, CustomStringConvertible { let description: String }

func say(_ s: String) { FileHandle.standardError.write(Data(("==> " + s + "\n").utf8)) }

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + s + "\n").utf8))
    exit(1)
}

/// Runs a command. Output is captured and returned (and echoed on failure), unless `stream` is set.
@discardableResult
func run(_ args: [String], stream: Bool = false, allowFailure: Bool = false) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let pipe = Pipe()
    if !stream { p.standardOutput = pipe; p.standardError = pipe }
    do { try p.run() } catch { die("could not run \(args[0]): \(error)") }
    var data = Data()
    if !stream { data = pipe.fileHandleForReading.readDataToEndOfFile() }
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self)
    if p.terminationStatus != 0 && !allowFailure {
        if !out.isEmpty { FileHandle.standardError.write(Data(out.utf8)) }
        die("\(args.joined(separator: " ")) failed (exit \(p.terminationStatus))")
    }
    return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - Arguments

var version: String?
var dryRun = false
var identity: String?
var notaryProfile = ProcessInfo.processInfo.environment["NOTARY_PROFILE"] ?? "OMG_Notary"
var skipNotarize = false
var argv = CommandLine.arguments.dropFirst().makeIterator()
while let a = argv.next() {
    switch a {
    case "--dry-run": dryRun = true
    case "--identity":
        guard let v = argv.next() else { die("--identity needs a SHA-1 hash") }
        identity = v
    case "--notary-profile":
        guard let v = argv.next() else { die("--notary-profile needs a name") }
        notaryProfile = v
    case "--skip-notarize": skipNotarize = true
    case "-h", "--help":
        print("usage: swift Scripts/release.swift VERSION [--dry-run] [--identity SHA1] [--notary-profile NAME] [--skip-notarize]")
        exit(0)
    default:
        if a.hasPrefix("-") || version != nil { die("unexpected argument \(a)") }
        version = a
    }
}
guard let version else { die("give the version, e.g. 1.0.0") }
guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$"#, options: .regularExpression) != nil else {
    die("\(version) isn't a semantic version (like 1.2.3 or 1.2.3-rc.1)")
}
if skipNotarize && !dryRun { die("--skip-notarize is only for dry runs; releases are always notarized") }
let tag = "v" + version
let bundleID = "com.freddicusgames.macsmart"

// MARK: - Preflight

guard FileManager.default.fileExists(atPath: "Package.swift"),
      FileManager.default.fileExists(atPath: "Sources/macsmart/Version.swift") else {
    die("run this from the mac-usb-smart repository root")
}
say("Checking the repository")
if run(["git", "rev-parse", "--abbrev-ref", "HEAD"]).out != "main" { die("not on main") }
if !run(["git", "status", "--porcelain"]).out.isEmpty { die("the working tree has uncommitted changes") }
run(["git", "fetch", "--quiet", "--tags", "origin"])
if run(["git", "merge-base", "--is-ancestor", "origin/main", "HEAD"], allowFailure: true).status != 0 {
    die("main is behind origin/main; pull first")
}
if run(["git", "rev-parse", "-q", "--verify", "refs/tags/\(tag)"], allowFailure: true).status == 0 {
    die("tag \(tag) already exists")
}
if run(["git", "config", "user.signingkey"], allowFailure: true).out.isEmpty {
    die("git has no user.signingkey; the release tag must be signed")
}
if run(["gh", "auth", "status"], allowFailure: true).status != 0 { die("gh is not logged in") }

say("Finding the signing identity")
/// Valid code-signing identities (those with a private key), as (SHA-1, name).
let identities: [(hash: String, name: String)] = run(["security", "find-identity", "-v", "-p", "codesigning"]).out
    .split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
        let fields = line.split(separator: " ")
        guard parts.count >= 2, fields.count >= 2, fields[1].count == 40 else { return nil }
        return (String(fields[1]), String(parts[1]))
    }
func expiry(of hash: String) -> Date? {
    // Find the certificate with this SHA-1 in the keychain and read its notAfter date.
    let pems = run(["security", "find-certificate", "-a", "-Z", "-p"]).out
    var current: String?
    var pem = ""
    for line in pems.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("SHA-1 hash: ") { current = String(line.dropFirst(12)); pem = ""; continue }
        guard current == hash else { continue }
        pem += line + "\n"
        if line.hasPrefix("-----END CERTIFICATE-----") {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-cert-\(hash).pem")
            try? pem.write(to: tmp, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let s = run(["openssl", "x509", "-noout", "-enddate", "-in", tmp.path]).out
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "GMT")
            f.dateFormat = "MMM d HH:mm:ss yyyy zzz"
            let text = s.replacingOccurrences(of: "notAfter=", with: "")
                .replacingOccurrences(of: "  ", with: " ")
            return f.date(from: text)
        }
    }
    return nil
}
let signer: (hash: String, name: String)
if let identity {
    guard let found = identities.first(where: { $0.hash.caseInsensitiveCompare(identity) == .orderedSame }) else {
        die("no valid signing identity with SHA-1 \(identity)")
    }
    signer = found
} else {
    let candidates = identities.filter { $0.name.hasPrefix("Developer ID Application:") }
    guard !candidates.isEmpty else { die("no valid Developer ID Application identity in the keychain") }
    let teams = Set(candidates.map { $0.name.split(separator: "(").last ?? "" })
    if teams.count > 1 { die("Developer ID identities from several teams; pick one with --identity") }
    signer = candidates.max { (expiry(of: $0.hash) ?? .distantPast) < (expiry(of: $1.hash) ?? .distantPast) }!
}
let expires = expiry(of: signer.hash)
say("Signing as \(signer.name) [\(signer.hash)]" + (expires.map { ", expires \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""))
if let expires, expires < Date().addingTimeInterval(14 * 86_400) {
    say("warning: this certificate expires within two weeks")
}

if !skipNotarize {
    say("Checking notary credentials (profile \(notaryProfile))")
    if run(["xcrun", "notarytool", "history", "--keychain-profile", notaryProfile], allowFailure: true).status != 0 {
        die("""
            no working notarytool profile "\(notaryProfile)". Create it once with:
              xcrun notarytool store-credentials \(notaryProfile) --apple-id YOUR_APPLE_ID --team-id TEAM_ID
            (it asks for an app-specific password from account.apple.com)
            """)
    }
}

// MARK: - Test and build

say("Running the tests")
run(["swift", "test"], stream: true)

let versionFile = "Sources/macsmart/Version.swift"
let versionSource = try! String(contentsOfFile: versionFile, encoding: .utf8)
let versionLine = "let macsmartVersion = \"\(version)\""
let bumpVersion = !versionSource.contains(versionLine)
if bumpVersion {
    say("Setting the version to \(version)")
    let updated = versionSource.replacingOccurrences(
        of: #"let macsmartVersion = "[^"]*""#, with: versionLine, options: .regularExpression)
    try! updated.write(toFile: versionFile, atomically: true, encoding: .utf8)
}
// A dry run must leave the working tree as it found it.
func restoreVersionFile() { if dryRun && bumpVersion { try? versionSource.write(toFile: versionFile, atomically: true, encoding: .utf8) } }

say("Building the universal binary")
let buildArgs = ["swift", "build", "-c", "release", "--arch", "arm64", "--arch", "x86_64"]
run(buildArgs, stream: true)
let binDir = run(buildArgs + ["--show-bin-path"]).out
let built = binDir + "/macsmart"
let archs = run(["lipo", "-archs", built]).out
guard archs.contains("arm64"), archs.contains("x86_64") else { restoreVersionFile(); die("expected arm64 and x86_64, got \(archs)") }
let reported = run([built, "--version"]).out
guard reported == "macsmart \(version)" else { restoreVersionFile(); die("the binary reports \(reported)") }
restoreVersionFile()

let stageRoot = ".build/release-artifacts/\(tag)"
let folderName = "macsmart-\(version)"
let folder = stageRoot + "/" + folderName
let zipName = "macsmart-\(version)-macos-universal.zip"
let zip = stageRoot + "/" + zipName
try? FileManager.default.removeItem(atPath: stageRoot)
try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (from, to) in [(built, "macsmart"), ("LICENSE", "LICENSE"), ("README.md", "README.md")] {
    try! FileManager.default.copyItem(atPath: from, toPath: folder + "/" + to)
}

say("Signing")
run(["codesign", "--force", "--sign", signer.hash, "--options", "runtime", "--timestamp",
     "--identifier", bundleID, folder + "/macsmart"])
run(["codesign", "--verify", "--strict", "--verbose=2", folder + "/macsmart"])
let details = run(["codesign", "-dvv", folder + "/macsmart"]).out
guard details.contains("Authority=Developer ID Application"), details.contains("Timestamp=") else {
    die("the signature is missing a Developer ID authority or a secure timestamp:\n\(details)")
}

run(["ditto", "-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--keepParent", folder, zip])

if skipNotarize {
    say("Skipping notarization (dry run)")
} else {
    say("Notarizing (this usually takes a minute or two)")
    let result = run(["xcrun", "notarytool", "submit", zip, "--keychain-profile", notaryProfile,
                      "--wait", "--output-format", "json"], allowFailure: true).out
    let json = (try? JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any]
    let status = json?["status"] as? String
    let id = json?["id"] as? String
    if status != "Accepted" {
        if let id { run(["xcrun", "notarytool", "log", id, "--keychain-profile", notaryProfile], stream: true, allowFailure: true) }
        die("notarization result: \(status ?? result)")
    }
    say("Notarization accepted (\(id ?? "?"))")
    // A bare command-line binary can't be stapled; Gatekeeper checks the ticket online.
}

let sha = run(["shasum", "-a", "256", zip]).out.split(separator: " ").first.map(String.init) ?? ""
try! "\(sha)  \(zipName)\n".write(toFile: zip + ".sha256", atomically: true, encoding: .utf8)

// Release notes: commits since the previous tag.
let previous = run(["git", "describe", "--tags", "--abbrev=0"], allowFailure: true)
let range = previous.status == 0 ? "\(previous.out)..HEAD" : "HEAD"
let changes = run(["git", "log", range, "--no-merges", "--format=- %s"]).out
// "Developer ID Application: Org Name (TEAMID)" -> "Org Name"
let signerOrg = signer.name.replacingOccurrences(of: "Developer ID Application: ", with: "")
    .replacingOccurrences(of: #" \([A-Z0-9]+\)$"#, with: "", options: .regularExpression)
let notes = """
    ## Install

    ```sh
    curl -LO https://github.com/Freddicus/mac-usb-smart/releases/download/\(tag)/\(zipName)
    shasum -a 256 -c <(echo "\(sha)  \(zipName)")
    unzip \(zipName)
    sudo mkdir -p /usr/local/bin
    sudo install -m 755 \(folderName)/macsmart /usr/local/bin/macsmart
    macsmart --version
    ```

    Universal binary for Apple silicon and Intel Macs, macOS 15 or later. Signed with a Developer ID \
    (\(signerOrg)) and notarized by Apple. \
    For drive-specific attribute names, also `brew install smartmontools` (optional).

    ## Changes\(previous.status == 0 ? " since \(previous.out)" : "")

    \(changes)
    """
try! notes.write(toFile: stageRoot + "/notes.md", atomically: true, encoding: .utf8)

if dryRun {
    say("Dry run done. Nothing was committed, tagged, pushed or published.")
    print("""

        Artifacts:  \(stageRoot)/
          \(zipName)
          \(zipName).sha256  (\(sha))
          notes.md
        A real run would also: \(bumpVersion ? "commit the version bump, " : "")create signed tag \(tag), \
        push main and the tag, and publish the GitHub release.
        """)
    exit(0)
}

// MARK: - Publish

if bumpVersion {
    say("Committing the version bump")
    run(["git", "commit", "-q", "-S", "-m", "Release \(tag)", versionFile])
}
say("Tagging \(tag) (signed)")
run(["git", "tag", "-s", tag, "-m", "macsmart \(version)"])
run(["git", "tag", "-v", tag])
say("Pushing main and \(tag)")
run(["git", "push", "origin", "main", tag], stream: true)
say("Publishing the GitHub release")
run(["gh", "release", "create", tag, zip, zip + ".sha256", "--title", "macsmart \(version)",
     "--notes-file", stageRoot + "/notes.md", "--verify-tag"], stream: true)
say("Released \(tag)")
