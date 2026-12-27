// Release macsmart: test, build the universal command and the Mac app (Scripts/build-app.swift), sign
// them with a Developer ID, notarize them, tag (GPG-signed) and publish a GitHub release. Signing happens here, on the maintainer's Mac,
// so the Developer ID private key never leaves the keychain.
//
//   swift Scripts/release.swift 1.0.0 --dry-run     everything except tag, push and publish
//   swift Scripts/release.swift 1.0.0               the real thing
//   swift Scripts/release.swift --ci-check          only build and test with CI's Swift version
//                                                   (uncommitted changes included)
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

func say(_ s: String) { FileHandle.standardError.write(Data(("==> " + s + "\n").utf8)) }

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + s + "\n").utf8))
    exit(1)
}

/// Runs a command. Only stdout is returned, so it can be parsed; stderr is kept separately and
/// echoed if the command fails (or returned too, with `withStderr`, for tools like codesign -d
/// that report on stderr). With `stream`, both go straight to the terminal.
@discardableResult
func run(_ args: [String], in directory: String? = nil, stream: Bool = false, allowFailure: Bool = false,
         withStderr: Bool = false, environment: [String: String] = [:]) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    if let directory { p.currentDirectoryURL = URL(fileURLWithPath: directory) }
    if !environment.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
    let outPipe = Pipe()
    // stderr goes to a file, not a second pipe, so neither stream can fill up and block the other.
    let errURL = FileManager.default.temporaryDirectory.appendingPathComponent("release-\(UUID().uuidString).err")
    FileManager.default.createFile(atPath: errURL.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: errURL) }
    if !stream {
        p.standardOutput = outPipe
        p.standardError = try? FileHandle(forWritingTo: errURL)
    }
    do { try p.run() } catch { die("could not run \(args[0]): \(error)") }
    var data = Data()
    if !stream { data = outPipe.fileHandleForReading.readDataToEndOfFile() }
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self)
    let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
    if p.terminationStatus != 0 && !allowFailure {
        for text in [out, err] where !text.isEmpty { FileHandle.standardError.write(Data(text.utf8)) }
        die("\(args.joined(separator: " ")) failed (exit \(p.terminationStatus))")
    }
    return (p.terminationStatus, (withStderr ? out + err : out).trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - Oldest macOS

/// The oldest macOS that a Package.swift asks for, like "12": the command's, or "App/Package.swift".
func oldestMacOS(_ path: String = "Package.swift") -> String {
    let package = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    guard let match = package.range(of: #"\.macOS\(\.v[0-9]+\)"#, options: .regularExpression) else {
        die("no .macOS(.vNN) in \(path)")
    }
    return package[match].filter(\.isNumber)
}

/// Check that every architecture in the binary really runs on that macOS. A newer Swift can quietly
/// raise the minimum to the oldest one it still supports.
func checkOldestMacOS(_ binary: String, package: String = "Package.swift") {
    let wanted = oldestMacOS(package) + ".0"
    for arch in run(["lipo", "-archs", binary]).out.split(separator: " ").map(String.init) {
        let lines = run(["xcrun", "vtool", "-arch", arch, "-show-build", binary]).out.split(separator: "\n")
        let found = lines.map { $0.split(separator: " ") }.first { $0.first == "minos" }?.last.map(String.init)
        guard found == wanted else {
            die("the \(arch) binary needs macOS \(found ?? "?"), but \(package) says \(wanted): \(binary)")
        }
    }
}

// MARK: - CI's Swift version

/// Build and test with the Swift version that CI uses. It is older than this Mac's and accepts less:
/// Swift 6.1.2 has rejected code that 6.4.4 compiled without complaint. CI still runs the tests
/// on macOS 15 itself, but it can take hours to get a runner; this takes about a minute.
func checkWithCISwift() {
    // The version is written down once, in ci.yml, where CI checks it too.
    let workflow = (try? String(contentsOfFile: ".github/workflows/ci.yml", encoding: .utf8)) ?? ""
    guard let line = workflow.split(separator: "\n").first(where: { $0.contains("CI_SWIFT_VERSION: \"") }),
          let wanted = line.split(separator: "\"").dropFirst().first.map(String.init) else {
        die("no CI_SWIFT_VERSION in .github/workflows/ci.yml")
    }
    let home = ProcessInfo.processInfo.environment["MACSMART_CI_SWIFT"]
        ?? NSHomeDirectory() + "/Library/Developer/macsmart-ci"
    let swift = home + "/swift-\(wanted).xctoolchain/usr/bin/swift"
    let sdk = home + "/MacOSX15.5.sdk"
    for path in [swift, sdk + "/SDKSettings.json"] where !FileManager.default.fileExists(atPath: path) {
        die("\(path) is missing. It is needed to check the code with CI's Swift \(wanted); "
            + "see \"CI's compiler on this Mac\" in CLAUDE.md for how to get it")
    }
    let found = run([swift, "--version"], withStderr: true).out
    guard found.contains("Apple Swift version \(wanted) ") else { die("\(swift) is not Swift \(wanted):\n\(found)") }

    say("Building and testing with CI's Swift \(wanted)")
    // From scratch every time: an incremental build doesn't repeat the warnings about slow lines.
    let scratchRoot = ".build/ci-swift"
    if FileManager.default.fileExists(atPath: scratchRoot) {
        do { try FileManager.default.removeItem(atPath: scratchRoot) } catch { die("could not clear \(scratchRoot): \(error)") }
    }
    let steps: [(name: String, args: [String])] = [
        ("tests", ["test"]),
        ("arm64 build", ["build", "-c", "release", "--arch", "arm64"]),
        ("x86_64 build", ["build", "-c", "release", "--arch", "x86_64"]),
        ("app tests", ["test", "--package-path", "App"]),         // builds the app and its helper too
    ]
    // A slow line is the early sign of one that a slower Mac gives up on.
    let warnSlow = ["-Xswiftc", "-Xfrontend", "-Xswiftc", "-warn-long-expression-type-checking=300"]
    let results = UnsafeMutableBufferPointer<(status: Int32, out: String)>.allocate(capacity: steps.count)
    results.initialize(repeating: (0, ""))
    defer { results.deinitialize(); results.deallocate() }
    DispatchQueue.concurrentPerform(iterations: steps.count) { i in
        let scratch = scratchRoot + "/" + steps[i].name.replacingOccurrences(of: " ", with: "-")
        results[i] = run([swift] + steps[i].args + ["--scratch-path", scratch] + warnSlow,
                         allowFailure: true, withStderr: true, environment: ["SDKROOT": sdk])
    }
    var failed: [String] = []
    for (i, step) in steps.enumerated() {          // (`zip` is the archive, further down)
        let result = results[i]
        let lines = result.out.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .split(separator: "\n").map(String.init)
        if result.status != 0 {
            failed.append(step.name)
            let errors = lines.filter { $0.contains("error:") || $0.contains("✘") }
            let shown = errors.isEmpty ? Array(lines.suffix(20)) : Array(errors.prefix(20))
            FileHandle.standardError.write(Data((shown.joined(separator: "\n") + "\n").utf8))
        }
        let slow = Set(lines.filter { $0.contains("warning: expression took") && $0.contains(".swift:") })
        for line in slow.sorted() { say("slow to compile (\(step.name)): \(line)") }
    }
    if !failed.isEmpty { die("failed with Swift \(wanted): \(failed.joined(separator: ", ")). CI would fail too") }
    for arch in ["arm64", "x86_64"] {
        checkOldestMacOS("\(scratchRoot)/\(arch)-build/\(arch)-apple-macosx/release/macsmart")
    }
    say("Swift \(wanted): the tests pass, and both architectures build for macOS \(oldestMacOS()) or later")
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
    case "--ci-check":
        guard CommandLine.arguments.count == 2 else { die("--ci-check takes no other arguments") }
        checkWithCISwift()
        exit(0)
    case "--identity":
        guard let v = argv.next() else { die("--identity needs a SHA-1 hash") }
        identity = v
    case "--notary-profile":
        guard let v = argv.next() else { die("--notary-profile needs a name") }
        notaryProfile = v
    case "--skip-notarize": skipNotarize = true
    case "-h", "--help":
        print("usage: swift Scripts/release.swift --ci-check")
        print("       swift Scripts/release.swift VERSION [--dry-run] [--identity SHA1] [--notary-profile NAME] [--skip-notarize]")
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
if run(["git", "config", "user.signingkey"], allowFailure: true).out.isEmpty {
    die("git has no user.signingkey; the release tag must be signed")
}
if run(["gh", "auth", "status"], allowFailure: true).status != 0 { die("gh is not logged in") }
/// The commit being released. Building and notarizing take a while, so this is checked again
/// before publishing: the tag must hold exactly the code that was built.
let releaseCommit = run(["git", "rev-parse", "HEAD"]).out
/// Set when an earlier run tagged this commit but didn't finish publishing: skip the commit and
/// tag, and do the rest (rebuild, sign, notarize, push, publish) again.
var resuming = false
if run(["git", "rev-parse", "-q", "--verify", "refs/tags/\(tag)"], allowFailure: true).status == 0 {
    if run(["gh", "release", "view", tag], allowFailure: true).status == 0 { die("\(tag) is already released") }
    let tagged = run(["git", "rev-parse", "\(tag)^{commit}"]).out
    guard tagged == releaseCommit else {
        die("tag \(tag) exists but isn't HEAD; if it's a leftover, delete it with git tag -d \(tag)")
    }
    say("Tag \(tag) exists on HEAD with no release yet: finishing that release")
    resuming = true
}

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
checkWithCISwift()

let versionFile = "Sources/macsmart/Version.swift"
let versionSource = try! String(contentsOfFile: versionFile, encoding: .utf8)
let versionLine = "let macsmartVersion = \"\(version)\""
let bumpVersion = !versionSource.contains(versionLine)
if bumpVersion && resuming { die("tag \(tag) is on a commit whose Version.swift doesn't say \(version)") }
let bumpedSource = versionSource.replacingOccurrences(
    of: #"let macsmartVersion = "[^"]*""#, with: versionLine, options: .regularExpression)

// Build in a separate worktree of HEAD, with the new version written there, so this checkout is
// never edited until the real run commits the bump. Interrupting or failing leaves it untouched.
// The worktree is kept between runs, so its build cache stays warm.
let worktree = ".build/release-worktree"
run(["git", "worktree", "prune"])
if FileManager.default.fileExists(atPath: worktree + "/.git") {
    run(["git", "checkout", "-q", "--detach", "--force", releaseCommit], in: worktree)
    run(["git", "clean", "-q", "-fdx", "-e", ".build"], in: worktree)
} else {
    try? FileManager.default.removeItem(atPath: worktree)
    run(["git", "worktree", "add", "-q", "--detach", worktree, releaseCommit])
}
if bumpVersion {
    say("Building as version \(version) (the bump is committed only when publishing)")
    try! bumpedSource.write(toFile: worktree + "/" + versionFile, atomically: true, encoding: .utf8)
}

say("Building the universal binary")
let buildArgs = ["swift", "build", "-c", "release", "--arch", "arm64", "--arch", "x86_64"]
run(buildArgs, in: worktree, stream: true)
// stdout only (see run), and the last line, in case SwiftPM prints anything before the path.
let binDir = run(buildArgs + ["--show-bin-path"], in: worktree).out.split(separator: "\n").last.map(String.init) ?? ""
let built = binDir + "/macsmart"
let archs = run(["lipo", "-archs", built]).out
guard archs.contains("arm64"), archs.contains("x86_64") else { die("expected arm64 and x86_64, got \(archs)") }
checkOldestMacOS(built)
let reported = run([built, "--version"]).out
guard reported == "macsmart \(version)" else { die("the binary reports \(reported)") }

let stageRoot = ".build/release-artifacts/\(tag)"
let folderName = "macsmart-\(version)"
let folder = stageRoot + "/" + folderName
let zipName = "macsmart-\(version)-macos-universal.zip"
let zip = stageRoot + "/" + zipName
try? FileManager.default.removeItem(atPath: stageRoot)
try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (from, to) in [(built, "macsmart"), (worktree + "/LICENSE", "LICENSE"), (worktree + "/README.md", "README.md")] {
    try! FileManager.default.copyItem(atPath: from, toPath: folder + "/" + to)
}

say("Signing")
run(["codesign", "--force", "--sign", signer.hash, "--options", "runtime", "--timestamp",
     "--identifier", bundleID, folder + "/macsmart"])
run(["codesign", "--verify", "--strict", "--verbose=2", folder + "/macsmart"])
let details = run(["codesign", "-dvv", folder + "/macsmart"], withStderr: true).out   // codesign -d reports on stderr
guard details.contains("Authority=Developer ID Application"), details.contains("Timestamp=") else {
    die("the signature is missing a Developer ID authority or a secure timestamp:\n\(details)")
}

func archive(_ item: String, to zip: String) {
    try? FileManager.default.removeItem(atPath: zip)
    run(["ditto", "-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--keepParent", item, zip])
}
archive(folder, to: zip)

say("Building the Mac app")
run(["swift", "Scripts/build-app.swift", "--identity", signer.hash], in: worktree)
let app = stageRoot + "/macsmart.app"
run(["ditto", worktree + "/.build/app/macsmart.app", app])
let appVersion = run(["plutil", "-extract", "CFBundleShortVersionString", "raw", app + "/Contents/Info.plist"]).out
guard appVersion == version else { die("the app says it is version \(appVersion)") }
for program in ["macsmart", "macsmartHelper", "macsmartApp"] {
    let path = app + "/Contents/MacOS/" + program
    let archs = run(["lipo", "-archs", path]).out
    guard archs.contains("arm64"), archs.contains("x86_64") else { die("\(program): expected arm64 and x86_64, got \(archs)") }
    checkOldestMacOS(path, package: program == "macsmart" ? "Package.swift" : "App/Package.swift")
}
let appZipName = "macsmart-app-\(version).zip"
let appZip = stageRoot + "/" + appZipName
archive(app, to: appZip)

func notarize(_ zip: String) {
    say("Notarizing \((zip as NSString).lastPathComponent) (this usually takes a minute or two)")
    let result = run(["xcrun", "notarytool", "submit", zip, "--keychain-profile", notaryProfile,
                      "--wait", "--timeout", "30m", "--output-format", "json"], allowFailure: true).out
    // stdout should be just the JSON; if anything precedes it, parse from the first "{".
    let jsonText = result.range(of: "{").map { String(result[$0.lowerBound...]) } ?? result
    let json = ((try? JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any])
        ?? ((try? JSONSerialization.jsonObject(with: Data(jsonText.utf8))) as? [String: Any])
    let status = json?["status"] as? String
    let id = json?["id"] as? String
    if status != "Accepted" {
        if let id { run(["xcrun", "notarytool", "log", id, "--keychain-profile", notaryProfile], stream: true, allowFailure: true) }
        die("notarization result: \(status ?? result)")
    }
    say("Notarization accepted (\(id ?? "?"))")
}
if skipNotarize {
    say("Skipping notarization (dry run)")
} else {
    notarize(zip)          // a bare command can't be stapled; Gatekeeper checks the ticket online
    notarize(appZip)
    run(["xcrun", "stapler", "staple", app])
    archive(app, to: appZip)
    // What a user gets, judged as macOS will judge it.
    let unpacked = stageRoot + "/unpacked"
    run(["ditto", "-x", "-k", appZip, unpacked])
    run(["xcrun", "stapler", "validate", unpacked + "/macsmart.app"])
    let verdict = run(["spctl", "--assess", "--type", "execute", "-vv", unpacked + "/macsmart.app"], withStderr: true).out
    guard verdict.contains("source=Notarized Developer ID") else { die("Gatekeeper says:\n\(verdict)") }
    try? FileManager.default.removeItem(atPath: unpacked)
}

func checksum(_ zip: String) -> String {
    let sha = run(["shasum", "-a", "256", zip]).out.split(separator: " ").first.map(String.init) ?? ""
    try! "\(sha)  \((zip as NSString).lastPathComponent)\n".write(toFile: zip + ".sha256", atomically: true, encoding: .utf8)
    return sha
}
let sha = checksum(zip)
let appSHA = checksum(appZip)

// Release notes: commits since the previous tag.
let previous = run(["git", "describe", "--tags", "--abbrev=0", "--exclude", tag, releaseCommit], allowFailure: true)
let range = previous.status == 0 ? "\(previous.out)..\(releaseCommit)" : releaseCommit
let changes = run(["git", "log", range, "--no-merges", "--format=- %s"]).out
// "Developer ID Application: Org Name (TEAMID)" -> "Org Name"
let signerOrg = signer.name.replacingOccurrences(of: "Developer ID Application: ", with: "")
    .replacingOccurrences(of: #" \([A-Z0-9]+\)$"#, with: "", options: .regularExpression)
let notes = """
    A free Mac app and command from [Freddicus Game Studios](https://freddicusgames.com). They check the health of SATA drives \
    in USB adapters, check that flash drives and memory cards can be read, and look for files on ones that won't open. \
    [What to expect of it](https://github.com/Freddicus/mac-usb-smart#before-you-count-on-it)

    ## Install

    With Homebrew:

    ```sh
    brew install freddicus/tap/macsmart               # the command
    brew install --cask freddicus/tap/macsmart-app    # the Mac app
    ```

    **The Mac app without Homebrew:** download `\(appZipName)` below, unzip it and move macsmart to your \
    Applications folder. It needs macOS \(oldestMacOS("App/Package.swift")) or later.

    **The command without Homebrew:**

    ```sh
    curl -LO https://github.com/Freddicus/mac-usb-smart/releases/download/\(tag)/\(zipName)
    shasum -a 256 -c <(echo "\(sha)  \(zipName)")
    unzip \(zipName)
    sudo mkdir -p /usr/local/bin
    sudo install -m 755 \(folderName)/macsmart /usr/local/bin/macsmart
    macsmart --version
    ```

    The command needs macOS \(oldestMacOS()) or later. Both are universal, for Apple silicon and Intel Macs, \
    signed with a Developer ID (\(signerOrg)) and notarized by Apple. \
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
          \(appZipName)
          \(appZipName).sha256  (\(appSHA))
          notes.md
        A real run would also: \(bumpVersion ? "commit the version bump, " : "")create signed tag \(tag), \
        push main and the tag, and publish the GitHub release.
        """)
    exit(0)
}

// MARK: - Publish

if run(["git", "rev-parse", "--abbrev-ref", "HEAD"]).out != "main"
    || run(["git", "rev-parse", "HEAD"]).out != releaseCommit
    || !run(["git", "status", "--porcelain"]).out.isEmpty {
    die("this checkout changed while the release was being built, so the tag wouldn't match the binary. "
        + "Nothing was committed, tagged or published; run this again when main is ready")
}

// If anything below fails, running the same command again finishes the job. A failed commit is
// undone here; after that, the preflight sees the tag on HEAD with no release and resumes.
if bumpVersion {
    say("Committing the version bump")
    // The only write to this checkout: the same edit the release was built with, committed at once.
    try! bumpedSource.write(toFile: versionFile, atomically: true, encoding: .utf8)
    let commit = run(["git", "commit", "-q", "-S", "-m", "Release \(tag)", versionFile], allowFailure: true, withStderr: true)
    if commit.status != 0 {
        run(["git", "checkout", "-q", releaseCommit, "--", versionFile])
        die("could not commit the version bump (undone; run this again):\n\(commit.out)")
    }
}
if !resuming {
    say("Tagging \(tag) (signed)")
    run(["git", "tag", "-s", tag, "-m", "macsmart \(version)"])
}
run(["git", "tag", "-v", tag])
say("Pushing main and \(tag)")
// Atomic: either both main and the tag reach GitHub, or neither does.
run(["git", "push", "--atomic", "origin", "main", tag], stream: true)
say("Publishing the GitHub release")
var releaseArgs = ["gh", "release", "create", tag, zip, zip + ".sha256", appZip, appZip + ".sha256", "--title", "macsmart \(version)",
                   "--notes-file", stageRoot + "/notes.md", "--verify-tag"]
if version.contains("-") { releaseArgs += ["--prerelease", "--latest=false"] }   // e.g. 1.1.0-rc.1
run(releaseArgs, stream: true)
say("Released \(tag)")
