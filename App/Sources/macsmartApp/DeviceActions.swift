// What can be done with a device, one row for each thing. A new feature is a new row here, and not a new part of the
// page: that is how the pages stay the same however much macsmart learns.

import AppCore
import MacSmartCore
import SwiftUI

@MainActor struct DeviceActions {
    let model: AppModel
    let drive: DriveInfo

    private var noun: String { drive.kind.noun }
    /// The helper is taken, or is about to go.
    private var isHeld: Bool { model.job != nil || model.movesVolumes || model.removingHelper }

    /// Mount it, or look for its files.
    var unmounted: [PageAction] {
        guard model.canRescue(drive) else { return [] }
        let page = UnmountedText(model, drive)
        return [PageAction(page.title, ([page.text] + page.notes).joined(separator: " ")) { UnmountedButtons(drive: drive, page: page) }]
    }

    /// For a device of which macOS shows something, but not the Linux partition.
    var linux: [PageAction] {
        guard model.offersLinux(drive) else { return [] }
        return [PageAction("Open its Linux partition", "macOS can’t read that one. macsmart can show its folders if it’s ext2, ext3 or ext4, and save files from them. It changes nothing.") {
            LinuxButtons(drive: drive)
        }]
    }

    var check: [PageAction] {
        let again = model.check(drive) != nil
        var text = again ? "Reads every place once more, to see if anything has changed since."
            : "Reads every place once, and tells you if any part can’t be read. Nothing changes, and you can keep using it, only slower. " + (drive.kind == .drive ? "A big hard drive takes hours." : "Most take a few minutes, big or slow ones an hour or more.")
        if drive.drivesInAdapter > 1 {
            text += " This adapter holds \(drive.drivesInAdapter) drives, and this is only about the first one (\(drive.disk)). For another, use “sudo macsmart check” in Terminal with its disk name."
        }
        return [PageAction(again ? "Check it again" : "Check that all of it can be read", text) { CheckButton(drive: drive) }]
    }

    /// A copy of all of it, while it still works.
    var image: [PageAction] {
        guard model.canImage(drive) else { return [] }
        let open = model.openImage(of: drive)
        let text = "An image is one file with every byte of the \(noun), up to \(ReportText.size(drive.capacity)). Other programs can write it to a new \(noun)."
            + (drive.isAtRest ? "" : " It takes \(drive.volumeList ?? "its volumes") offline until it’s done.")
        return [PageAction("Keep a copy", text) {
            Button(open == nil ? "Create Image…" : "Show the Open Image") { model.startImage(drive) }
                .disabled(open == nil && (isHeld || model.reading != nil))
        }]
    }

    func selfTests(_ saved: SavedReport) -> [PageAction] {
        let away = "\(drive.volumeList ?? "The drive") stays offline until it ends."
        let estimate = model.estimatedMinutes(.extended, for: saved).map { ", which it expects to take \(DeviceActions.duration(minutes: $0))" } ?? ", which can take hours"
        return [
            PageAction("Short self-test", "The drive tests itself for a minute or two. \(away)") {
                Button("Run Short Test") { model.start(.shortTest, on: drive) }.disabled(model.isBusy)
            },
            PageAction("Extended self-test", "The drive reads all of itself\(estimate). \(away)") {
                Button("Run Extended Test…") { model.confirmingExtendedTest = true }.disabled(model.isBusy)
            },
        ]
    }

    /// Some sticks are SSDs.
    var healthAnyway: [PageAction] {
        [PageAction("Ask for health data anyway", "Some fast USB sticks are really SSDs, and those can have it. This takes \(drive.volumeList ?? "the stick") offline for a few seconds.") {
            Button("Ask Anyway") { model.start(.read, on: drive) }.disabled(model.isBusy)
        }]
    }

    static func duration(minutes: Int) -> String {
        if minutes < 100 { return "about \(minutes) minute\(minutes == 1 ? "" : "s")" }
        let hours = (Double(minutes) / 60).rounded()
        return "about \(Int(hours)) hours"
    }
}

struct CheckButton: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    var body: some View {
        Button(model.check(drive) == nil ? "Check \(drive.shortName)" : "Check Again") { model.start(.check, on: drive) }.disabled(model.isBusy)
    }
}

struct LinuxButtons: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    var isMain = false

    var body: some View {
        if let open = model.openRescue(of: drive) { OpenRescueButtons(rescue: open, drive: drive, isMain: isMain) } else {
            Button("Linux Files…") { model.startRescue(drive) }.main(isMain)
                .disabled(model.job != nil || model.movesVolumes || model.removingHelper)
        }
    }
}

extension View {
    /// The blue one, or like any other.
    @ViewBuilder func main(_ isMain: Bool) -> some View {
        if isMain { buttonStyle(ActionButton()) } else { self }
    }
}
