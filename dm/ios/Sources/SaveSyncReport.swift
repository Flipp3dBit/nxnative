// Cloud saves, before the start: the host's comparison of this device's save with the cloud's (dm/host/save_sync.h save_sync_report) and what the launcher does with it.
// Shared by the iPhone launcher (Launcher.swift) and the Mac's (dm/mac/Launcher.swift; dm/mac/pack_app.py swift_sources); each calls the C function its own way and asks
// with its own dialogs. The answer goes to the host as DM_SAVE_SYNC_CHOICE (docs/frontends.md, The cloud saves folder).
import Foundation
#if os(iOS)
import UIKit
#endif

struct SaveSyncReport {
    /// How long the cloud's file may take to come (an iCloud download) before the launcher says it did not; the player can play without it meanwhile
    static let waitMs: Int32 = 60000

    /// Whether a resolved cloud-saves folder turns sync on (mirrors save_sync.c cloud_path: nil, empty, or "0" is off).
    static func syncEnabled(_ folder: String?) -> Bool {
        guard let folder, !folder.isEmpty, folder != "0" else { return false }
        return true
    }

    var sync = false, conflict = false, sameTitle = true
    var cloud = 0   // 1 read, 0 no save there, -1 not read in time
    var localHash = "", cloudHash = "", cloudDevice = ""
    var localSaved = Date(timeIntervalSince1970: 0), cloudSaved = Date(timeIntervalSince1970: 0)
    var localSize: Int64 = 0, cloudSize: Int64 = 0

    /// The report's line; nil when it is not one
    init?(line: String) {
        var f: [String: String] = [:]
        for pair in line.split(whereSeparator: { $0.isWhitespace }) {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { f[String(kv[0])] = String(kv[1]) }
        }
        guard let s = f["sync"], let c = f["conflict"], let cl = f["cloud"].flatMap({ Int($0) }) else { return nil }
        func text(_ k: String) -> String { f[k] == "-" ? "" : (f[k] ?? "") }
        func date(_ k: String) -> Date { Date(timeIntervalSince1970: Double(f[k] ?? "0") ?? 0) }
        sync = s == "1"; conflict = c == "1"; sameTitle = f["sametitle"] != "0"; cloud = cl
        localHash = text("local"); cloudHash = text("chash"); cloudDevice = text("cdevice")
        localSaved = date("saved"); cloudSaved = date("csaved")
        localSize = Int64(f["size"] ?? "0") ?? 0; cloudSize = Int64(f["csize"] ?? "0") ?? 0
    }

    enum Step: Equatable {
        case play(String?)   // start, with this DM_SAVE_SYNC_CHOICE (nil: leave it unset)
        case choose          // both changed: the player picks one
        case unreadable      // the cloud's save did not come: play this device's, try again, or cancel
        case missing         // the cloud shows no save though this device synced one there (removed, or iCloud has not listed it yet): send this device's, try again, play without sending, or cancel
    }

    /// What the launcher does next. With no report (no save folder, no title ID: the call failed) nothing is set and the host decides as it always did
    static func step(_ r: SaveSyncReport?) -> Step {
        guard let r, r.sync else { return .play(nil) }
        if r.cloud < 0 { return .unreadable }
        if r.conflict { return r.cloud == 0 ? .missing : .choose }
        return .play("ask")   // nothing to choose now; if the cloud's changes before the mount, the mount replaces neither (save_sync.c read_choice)
    }

    // Both choices name the cloud's save the player chose against (save_sync.c read_choice): the mount takes one only while the cloud still has that save
    var localChoice: String { "local:" + (cloudHash.isEmpty ? "none" : cloudHash) }
    var cloudChoice: String { "cloud:" + cloudHash }

    private static func when(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium   // the date itself: "yesterday" beside a date is hard to compare
        f.timeStyle = .short
        return f.string(from: d)
    }
    private static func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// The device the cloud's save came from, by its model ("iPhone17,1", "Mac16,1")
    var cloudDeviceKind: String {
        if cloudDevice.hasPrefix("iPhone") { return "iPhone" }
        if cloudDevice.hasPrefix("iPad") { return "iPad" }
        if cloudDevice.contains("Mac") { return "Mac" }
        return cloudDevice.isEmpty ? "another device" : cloudDevice
    }

    /// The launchers' `here` is "iPhone" or "Mac"; an iPad runs the iPhone's launcher
    private static func device(_ here: String) -> String {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad { return "iPad" }
        #endif
        return here
    }
    private static func age(_ a: Date, _ b: Date) -> String { a == b ? "" : a > b ? " (newer)" : " (older)" }
    private static func short(_ d: Date) -> String {   // no year: a button has one line on an iPhone; the message has the whole date
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return f.string(from: d)
    }

    func localLabel(here: String) -> String { "This \(Self.device(here))\(Self.age(localSaved, cloudSaved)): \(Self.short(localSaved))" }
    var cloudLabel: String { "\(Nextcloud.service), from \(cloudDeviceKind)\(Self.age(cloudSaved, localSaved)): \(Self.short(cloudSaved))" }
    static let chooseTitle = "Which save do you want to play?"
    func chooseMessage(here: String) -> String {
        let here = Self.device(here)
        return "On this \(here): \(Self.when(localSaved)), \(Self.size(localSize))\(Self.age(localSaved, cloudSaved))\n"
            + "In \(Nextcloud.service), from \(cloudDeviceKind): \(Self.when(cloudSaved)), \(Self.size(cloudSize))\(Self.age(cloudSaved, localSaved))\n\n"
            + "The one you pick becomes the save for all your devices. The other is kept in this \(here)'s backups folder. Newer is not always more progress."
    }
    static let missingTitle = "No cloud save found"
    /// Short: on a landscape iPhone the dialog is a popover, and a longer text pushed the buttons out of view
    func missingMessage(here: String) -> String {
        let here = Self.device(here)
        return "This \(here) synced a save here before, but \(Nextcloud.service) shows none now: not listed yet (often after choosing the folder again), or removed. "
            + "Sending replaces any save \(Nextcloud.service) has not shown yet."
    }
    func sendLabel(here: String) -> String { "Send This \(Self.device(here))'s Save" }
    static let unreadableTitle = "The cloud save didn't come"
    func playLabel(here: String) -> String { "Play This \(Self.device(here))'s Save" }
    func unreadableMessage(here: String) -> String {
        let here = Self.device(here)
        if let text = Nextcloud.unreadable(here: here) { return text }
        return "iCloud didn't deliver this game's save in \(Self.waitMs / 1000) seconds. If you play this \(here)'s save now, it is not sent to iCloud "
            + "until it has been compared with the cloud's at a later start."
    }
}
