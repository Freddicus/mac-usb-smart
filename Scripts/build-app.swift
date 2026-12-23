// Builds macsmart.app: the window, the root helper and the `macsmart` command, signed.
//
//   swift Scripts/build-app.swift            universal, optimized: .build/app/macsmart.app
//   swift Scripts/build-app.swift --debug    this Mac's architecture only, with the demo screens:
//                                            .build/app-debug/macsmart.app
//   --identity SHA1   the Developer ID to sign with (default: the first valid one)
//
// It doesn't notarize or publish anything. The helper and the app only talk to each other when both
// have a Developer ID signature from the same team, so an unsigned build can't read a drive.

import Foundation

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + s + "\n").utf8))
    exit(1)
}

@discardableResult
func run(_ args: [String], in directory: String = ".", quiet: Bool = true) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: directory)
    let out = Pipe()
    if quiet { p.standardOutput = out }
    do { try p.run() } catch { die("could not run \(args[0]): \(error)") }
    let data = quiet ? out.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    if p.terminationStatus != 0 { die("\(args.joined(separator: " ")) failed\n\(text)") }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

var debug = false
var identity: String?
var argv = CommandLine.arguments.dropFirst().makeIterator()
while let a = argv.next() {
    switch a {
    case "--debug": debug = true
    case "--identity": identity = argv.next()
    default: die("usage: swift Scripts/build-app.swift [--debug] [--identity SHA1]")
    }
}
let fm = FileManager.default
guard fm.fileExists(atPath: "App/Package.swift") else { die("run it from the top of the repository") }

func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
func capture(_ pattern: String, in text: String, _ what: String) -> String {
    guard let r = try? NSRegularExpression(pattern: pattern),
          let m = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let range = Range(m.range(at: 1), in: text) else { die("could not find \(what)") }
    return String(text[range])
}
let version = capture(#"macsmartVersion = "([^"]+)""#, in: read("Sources/macsmart/Version.swift"), "the version")
let oldest = capture(#"\.macOS\(\.v([0-9]+)\)"#, in: read("App/Package.swift"), "the oldest macOS") + ".0"

let options = debug ? ["-c", "debug"] : ["-c", "release", "--arch", "arm64", "--arch", "x86_64"]
func build(_ product: String, in directory: String) -> String {
    print("Building \(product)")
    run(["swift", "build", "--product", product] + options, in: directory)
    let bin = run(["swift", "build", "--show-bin-path"] + options, in: directory).split(separator: "\n").last.map(String.init) ?? ""
    return bin + "/" + product
}
let programs = [(build("macsmart", in: "."), "com.freddicusgames.macsmart"),
                (build("macsmartHelper", in: "App"), "com.freddicusgames.macsmart.helper"),
                (build("macsmartApp", in: "App"), "com.freddicusgames.macsmart.app")]

let app = (debug ? ".build/app-debug" : ".build/app") + "/macsmart.app"
let contents = app + "/Contents"
try? fm.removeItem(atPath: app)
for d in ["MacOS", "Resources", "Library/LaunchDaemons"] {
    try! fm.createDirectory(atPath: contents + "/" + d, withIntermediateDirectories: true)
}
for (from, _) in programs { try! fm.copyItem(atPath: from, toPath: contents + "/MacOS/" + (from as NSString).lastPathComponent) }
try! fm.copyItem(atPath: "App/Resources/AppIcon.icns", toPath: contents + "/Resources/AppIcon.icns")
try! fm.copyItem(atPath: "LICENSE", toPath: contents + "/Resources/LICENSE")
let daemon = "com.freddicusgames.macsmart.helper.plist"
try! fm.copyItem(atPath: "App/Resources/" + daemon, toPath: contents + "/Library/LaunchDaemons/" + daemon)

// The app updates its helper when this number changes, so every build gets its own.
let stamp = DateFormatter()
stamp.locale = Locale(identifier: "en_US_POSIX")
stamp.timeZone = TimeZone(identifier: "UTC")
stamp.dateFormat = "yyyyMMdd.HHmmss"
let info: [String: Any] = [
    "CFBundleIdentifier": "com.freddicusgames.macsmart.app",
    "CFBundleName": "macsmart",
    "CFBundleExecutable": "macsmartApp",
    "CFBundleIconFile": "AppIcon",
    "CFBundlePackageType": "APPL",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleDevelopmentRegion": "en",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": stamp.string(from: Date()),
    "LSMinimumSystemVersion": oldest,
    "LSApplicationCategoryType": "public.app-category.utilities",
    "NSRemovableVolumesUsageDescription": "macsmart asks the drive in your USB adapter for its health data. It doesn’t open your files.",
    "NSHumanReadableCopyright": "Copyright © 2026 Freddicus Game Studios, LLC. MIT License.",
]
try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: contents + "/Info.plist"))

let signer = identity ?? {
    let lines = run(["security", "find-identity", "-v", "-p", "codesigning"]).split(separator: "\n")
    guard let line = lines.first(where: { $0.contains("\"Developer ID Application:") }) else { die("no Developer ID Application identity") }
    return String(line.split(separator: " ")[1])
}()
print("Signing")
// Inside out: the command and the helper first, then the bundle, whose program is the app itself.
for (from, id) in programs.dropLast() {
    run(["codesign", "--force", "--sign", signer, "--options", "runtime", debug ? "--timestamp=none" : "--timestamp",
         "--identifier", id, contents + "/MacOS/" + (from as NSString).lastPathComponent])
}
run(["codesign", "--force", "--sign", signer, "--options", "runtime", debug ? "--timestamp=none" : "--timestamp", app])
run(["codesign", "--verify", "--deep", "--strict", app])
print(app)
