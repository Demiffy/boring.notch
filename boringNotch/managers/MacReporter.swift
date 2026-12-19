//
//  MacReporter.swift
//  boringNotch
//
//  Reports this Mac to demiffy.com (/mac) and runs the safe commands the site
//  sends back: a message in the notch, play/pause, a find-my-Mac sound, lock.
//  Reports go out every minute, every few seconds while the page is open, and
//  shortly after anything worth showing changes; commands arrive over one long-poll, so they land in about a second.
//

import AppKit
import Combine
import CryptoKit
import Defaults
import ScreenCaptureKit

@MainActor
final class MacReporter {
    static let shared = MacReporter()

    private let client = DemiffyClient.shared
    private var reportTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pendingReport: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()

    private var isLocked = false {
        didSet { viewStream?.setPaused(isLocked) }
    }
    private var lastCPUTicks: (used: UInt64, total: UInt64)?
    private var lastNetwork: (at: Date, counters: [String: (rx: UInt32, tx: UInt32)])?
    /// Someone has the Mac page open; the server says so in its reply.
    private var live = false
    private var uploadedIcons = Set<String>()
    /// The album art last prepared for the site, so it's only converted once.
    private var artwork: (image: NSImage, id: String, jpeg: Data)?
    private var lastPicture: (digest: SHA256.Digest, at: Date)?
    private var keepAwake: (activity: NSObjectProtocol, until: Date, timer: Task<Void, Never>)?
    private var viewTask: Task<Void, Never>?
    private var currentViewID: String?
    private var viewSocket: URLSessionWebSocketTask?
    private var viewStream: WindowStream?
    /// The page said it can decode H.264; otherwise it gets JPEGs.
    private var viewUsesVideo = false
    /// Input waiting for the helper. Handled apart from the socket, so a slow
    /// click never holds up the acknowledgements that keep the picture moving.
    private var waitingInput: [[String: Any]] = []
    private var inputBusy = false
    private var sentMeta: [String: String] = [:]
    private var viewTitle: String?
    private var viewProblem: String?
    /// Where the viewed window was in the latest frame; website clicks map onto it.
    private var viewedWindow: (frame: CGRect, pid: pid_t)?
    private var inputProblem: (message: String, at: Date)?

    private init() {}

    func start() {
        guard reportTask == nil else { return }
        startReporting(after: 0)
        pollTask = Task { [weak self] in await self?.pollLoop() }
        observe()
    }

    private func startReporting(after delay: Double) {
        reportTask?.cancel()
        reportTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            while !Task.isCancelled {
                await self?.report()
                try? await Task.sleep(for: .seconds(self?.live == true ? 5 : 60))
            }
        }
    }

    func stop() {
        setKeepAwake(minutes: 0)
        reportTask?.cancel()
        pollTask?.cancel()
        pendingReport?.cancel()
        reportTask = nil
        pollTask = nil
        observers.forEach {
            NSWorkspace.shared.notificationCenter.removeObserver($0)
            DistributedNotificationCenter.default().removeObserver($0)
        }
        observers.removeAll()
        cancellables.removeAll()
    }

    // MARK: - Triggers

    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await MacReporter.shared.report(sleeping: true) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in MacReporter.shared.reportSoon() }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in MacReporter.shared.reportSoon(after: 5) }
        })
        let distributed = DistributedNotificationCenter.default()
        observers.append(distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in
                MacReporter.shared.isLocked = true
                MacReporter.shared.reportSoon()
            }
        })
        observers.append(distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in
                MacReporter.shared.isLocked = false
                MacReporter.shared.reportSoon()
            }
        })

        let music = MusicManager.shared
        music.$songTitle.removeDuplicates().dropFirst()
            .merge(with: music.$isPlaying.removeDuplicates().dropFirst().map { _ in "" })
            .merge(with: music.$albumArt.removeDuplicates { $0 === $1 }.dropFirst().map { _ in "" })
            .sink { _ in Task { @MainActor in MacReporter.shared.reportSoon() } }
            .store(in: &cancellables)
        BatteryStatusViewModel.shared.$isPluggedIn.removeDuplicates().dropFirst()
            .sink { _ in Task { @MainActor in MacReporter.shared.reportSoon() } }
            .store(in: &cancellables)
    }

    /// Coalesces bursts (a song change fires several updates) into one report.
    private func reportSoon(after seconds: Double = 2) {
        pendingReport?.cancel()
        pendingReport = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.report()
        }
    }

    // MARK: - Report

    private func report(sleeping: Bool = false) async {
        guard client.canCallServer, Defaults[.demiffyReportMac] else { return }
        do {
            let reply = try await client.postJSON("notch/report", body: await snapshot(sleeping: sleeping))
            let wasLive = live
            live = reply["live"] as? Bool ?? false
            if let missing = reply["needIcons"] as? [String] { await uploadIcons(missing) }
            if reply["needArtwork"] as? Bool == true, let artwork {
                try? await client.postJSON("notch/artwork", body: ["id": artwork.id, "jpeg": artwork.jpeg.base64EncodedString()])
            }
            if live { await sendPicture() }
            // The page was just opened: don't sit out the rest of the minute. Last,
            // because this may be running inside the task it replaces.
            if live, !wasLive { startReporting(after: 5) }
        } catch {
            client.noteRejection(error)
        }
    }

    private func snapshot(sleeping: Bool) async -> [String: Any] {
        let battery = BatteryStatusViewModel.shared
        let disk = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let os = ProcessInfo.processInfo.operatingSystemVersion

        var vitals: [String: Any] = [
            "uptimeS": ProcessInfo.processInfo.systemUptime,
            "osVersion": "\(os.majorVersion).\(os.minorVersion)",
        ]
        if battery.maxCapacity != nil || battery.levelBattery > 0 {
            vitals["battery"] = Double(battery.levelBattery)
            vitals["charging"] = battery.isCharging
            vitals["pluggedIn"] = battery.isPluggedIn
        }
        if let cpu = cpuPercent() { vitals["cpu"] = cpu }
        if let memory = memoryPercent() { vitals["memory"] = memory }
        if let free = disk?.volumeAvailableCapacityForImportantUsage { vitals["diskFreeBytes"] = Double(free) }
        if let total = disk?.volumeTotalCapacity { vitals["diskTotalBytes"] = Double(total) }
        if let model = Self.hardwareModel() { vitals["model"] = model }
        let volume = VolumeManager.shared
        vitals["volume"] = Double(volume.rawVolume) * 100
        vitals["muted"] = volume.isMuted
        BrightnessManager.shared.refresh()
        vitals["brightness"] = Double(BrightnessManager.shared.rawBrightness) * 100
        vitals["thermal"] = ["nominal", "fair", "serious", "critical"][ProcessInfo.processInfo.thermalState.rawValue]

        var body: [String: Any] = ["state": sleeping ? "sleeping" : "awake", "vitals": vitals]
        if !sleeping {
            let extras = await XPCHelperClient.shared.systemExtras()
            var network: [String: Any] = extras["wifi"] as? [String: Any] ?? [:]
            if let rates = networkRates() {
                network["rxBps"] = rates.rx
                network["txBps"] = rates.tx
            }
            body["network"] = network
            if let details = extras["battery"] { body["battery"] = details }
            var controls: [String: Any] = ["focus": extras["focus"] as? Bool ?? false, "picture": sharesPicture]
            if let keepAwake { controls["keepAwakeUntil"] = keepAwake.until.timeIntervalSince1970 * 1000 }
            body["controls"] = controls
            if Defaults[.demiffyShareActivity], let processes = extras["processes"] { body["processes"] = processes }
        }

        if Defaults[.demiffyShareNowPlaying] {
            let music = MusicManager.shared
            body["nowPlaying"] = music.songTitle.isEmpty ? NSNull() : [
                "title": music.songTitle,
                "artist": music.artistName,
                "album": music.album,
                "app": music.bundleIdentifier.flatMap(Self.appName) ?? "",
                "playing": music.isPlaying,
                "positionS": music.estimatedPlaybackPosition(),
                "durationS": music.songDuration,
                "artworkId": artworkID() ?? "",
            ] as [String: Any]
        }
        if Defaults[.demiffyShareActivity] {
            body["activity"] = [
                "frontApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
                "locked": isLocked,
            ] as [String: Any]
            body["apps"] = Self.dockApps().map { app in
                ["name": app.localizedName ?? "", "bundleId": app.bundleIdentifier ?? "", "active": app.isActive] as [String: Any]
            }
        }
        return body
    }

    // MARK: - Pictures

    private var sharesPicture: Bool { Defaults[.demiffySharePicture] && Defaults[.demiffyShareActivity] }

    /// The current album art as a small JPEG, named after its contents.
    private func artworkID() -> String? {
        let music = MusicManager.shared
        guard !music.usingAppIconForArtwork, music.albumArt !== defaultImage else { return nil }
        if artwork?.image !== music.albumArt {
            artwork = Self.bitmap(music.albumArt, side: 320)?.representation(using: .jpeg, properties: [.compressionFactor: 0.8]).map {
                (music.albumArt, Self.hex(SHA256.hash(data: $0)), $0)
            }
        }
        return artwork?.id
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The window in front, while the page is open. Not during a live view
    /// (that already shows it), never while locked, and only when switched on.
    private func sendPicture() async {
        guard sharesPicture, !isLocked, currentViewID == nil,
              let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let jpeg = try? await WindowCapture.picture(bundleID: bundleID),
              sharesPicture, !isLocked else { return }
        // Unchanged: the site keeps the last one for half a minute.
        let digest = SHA256.hash(data: jpeg)
        if let last = lastPicture, last.digest == digest, Date().timeIntervalSince(last.at) < 15 { return }
        let body = ["bundleId": bundleID, "jpeg": jpeg.base64EncodedString()]
        if (try? await client.postJSON("notch/snapshot", body: body)) != nil { lastPicture = (digest, Date()) }
    }

    /// Share of CPU time spent busy since the previous report, across all cores.
    private func cpuPercent() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = info.cpu_ticks
        let used = UInt64(ticks.0) + UInt64(ticks.1) + UInt64(ticks.3) // user + system + nice
        let total = used + UInt64(ticks.2) // + idle
        defer { lastCPUTicks = (used, total) }
        guard let last = lastCPUTicks, total > last.total else { return nil }
        return Double(used - last.used) / Double(total - last.total) * 100
    }

    /// App memory + wired + compressed, the same "Memory Used" Activity Monitor shows.
    private func memoryPercent() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let appPages = max(0, Int(stats.internal_page_count) - Int(stats.purgeable_count))
        let pages = appPages + Int(stats.wire_count) + Int(stats.compressor_page_count)
        let used = Double(pages) * Double(getpagesize())
        return used / Double(ProcessInfo.processInfo.physicalMemory) * 100
    }

    /// Bytes per second in and out over the Wi-Fi/Ethernet interfaces since
    /// the previous report. The counters are 32-bit, so differences wrap.
    private func networkRates() -> (rx: Double, tx: Double)? {
        var counters: [String: (rx: UInt32, tx: UInt32)] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en"), entry.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  let data = entry.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            counters[name] = (data.ifi_ibytes, data.ifi_obytes)
        }
        let now = Date()
        defer { lastNetwork = (now, counters) }
        guard let last = lastNetwork else { return nil }
        let seconds = now.timeIntervalSince(last.at)
        guard seconds > 0.5 else { return nil }
        var rx: UInt64 = 0, tx: UInt64 = 0
        for (name, value) in counters {
            guard let old = last.counters[name] else { continue }
            rx += UInt64(value.rx &- old.rx)
            tx += UInt64(value.tx &- old.tx)
        }
        return (Double(rx) / seconds, Double(tx) / seconds)
    }

    /// Apps that would show in the Dock, Finder first like the real one.
    private static func dockApps() -> [NSRunningApplication] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        return Array((apps.filter { $0.bundleIdentifier == "com.apple.finder" } + apps.filter { $0.bundleIdentifier != "com.apple.finder" }).prefix(24))
    }

    /// Sends the icons the site doesn't have yet, a few at a time, as 64 px PNGs.
    private func uploadIcons(_ bundleIDs: [String]) async {
        let wanted = bundleIDs.filter { !uploadedIcons.contains($0) }
        let apps = Self.dockApps()
        for batch in stride(from: 0, to: wanted.count, by: 5).map({ Array(wanted[$0..<min($0 + 5, wanted.count)]) }) {
            var icons: [[String: String]] = []
            for bundleID in batch {
                uploadedIcons.insert(bundleID)
                guard let icon = apps.first(where: { $0.bundleIdentifier == bundleID })?.icon,
                      let png = Self.png(icon, side: 64) else { continue }
                icons.append(["bundleId": bundleID, "png": png.base64EncodedString()])
            }
            guard !icons.isEmpty else { continue }
            try? await client.postJSON("notch/app-icons", body: ["icons": icons])
        }
    }

    private static func png(_ image: NSImage, side: Int) -> Data? {
        bitmap(image, side: side)?.representation(using: .png, properties: [:])
    }

    /// A square of the image's middle.
    private static func bitmap(_ image: NSImage, side: Int) -> NSBitmapImageRep? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let crop = min(image.size.width, image.size.height)
        image.draw(
            in: NSRect(x: 0, y: 0, width: side, height: side),
            from: NSRect(x: (image.size.width - crop) / 2, y: (image.size.height - crop) / 2, width: crop, height: crop),
            operation: .copy, fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private static func hardwareModel() -> String? {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return nil }
        var chars = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &chars, &size, nil, 0)
        return String(cString: chars)
    }

    private static func appName(_ bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }

    // MARK: - Commands

    // MARK: - Search my Mac

    private func answerSearch(searchId: String, query: String) async {
        let results = await XPCHelperClient.shared.searchFiles(query: query)
        try? await client.postJSON("notch/search-results", body: ["searchId": searchId, "results": results])
    }

    /// Sends a file the website picked from a search to Cloud/From Mac, and
    /// says so in the notch — a file leaving the Mac shouldn't go unnoticed.
    private func answerFetch(fetchId: String, path: String) async {
        let name = (path as NSString).lastPathComponent
        do {
            let handle = try await XPCHelperClient.shared.openFileForUpload(path: path)
            let url = try await client.uploadFromMac(handle, named: name)
            try? await client.postJSON("notch/fetch-result", body: ["fetchId": fetchId, "url": url, "name": name])
            SystemNotificationManager.shared.present(SystemNotification(
                id: fetchId,
                appName: "Demiffy",
                bundleID: nil,
                title: "Sent to your Cloud",
                subtitle: nil,
                body: "\(name) was fetched from demiffy.com",
                receivedAt: Date(),
                iconAsset: "DemiffyLogo",
                url: client.siteURL(path: "cloud")
            ))
        } catch {
            try? await client.postJSON("notch/fetch-result", body: ["fetchId": fetchId, "error": error.localizedDescription])
        }
    }

    // MARK: - Live window view

    /// Streams one app's window to demiffy.com over a WebSocket and applies the
    /// clicks and keys that come back, until the page closes (the server then
    /// closes this end), ten minutes at most. Never while locked; the notch
    /// shows an eye meanwhile.
    private func startViewing(viewID: String, bundleID: String) {
        stopViewing()
        Log.app.info("view: start \(bundleID, privacy: .public)")
        guard let socket = try? client.viewSocket(viewID: viewID) else {
            Log.app.error("view: no socket (not connected to Demiffy?)")
            return
        }
        currentViewID = viewID
        viewSocket = socket
        client.viewing = Self.appName(bundleID) ?? bundleID
        socket.resume()
        let watcher = Task { [weak self] in await self?.watchWindow(viewID: viewID, bundleID: bundleID) }
        viewTask = Task { [weak self] in
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await socket.receive()
                } catch {
                    Log.app.info("view: socket closed: \(error.localizedDescription, privacy: .public)")
                    break
                }
                guard case .string(let text) = message,
                      let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                guard let self, self.currentViewID == viewID else { break }
                switch json["type"] as? String {
                case "ack":
                    self.viewStream?.acknowledge()
                case "hello":
                    self.viewUsesVideo = json["video"] as? Bool == true
                    self.viewStream?.setVideo(self.viewUsesVideo)
                case "ping":
                    if let t = json["t"] as? Double { socket.send(.string("{\"type\":\"pong\",\"t\":\(t)}")) { _ in } }
                case "input":
                    if let events = json["events"] as? [[String: Any]] { self.enqueueInput(events) }
                default:
                    break
                }
            }
            watcher.cancel()
            if self?.currentViewID == viewID { self?.stopViewing() }
        }
    }

    private func stopViewing() {
        viewTask?.cancel()
        viewSocket?.cancel(with: .goingAway, reason: nil)
        if let stream = viewStream {
            stream.setPaused(true)
            Task { await stream.stop() }
        }
        viewTask = nil
        viewSocket = nil
        viewStream = nil
        currentViewID = nil
        viewedWindow = nil
        viewUsesVideo = false
        waitingInput = []
        sentMeta = [:]
        viewTitle = nil
        viewProblem = nil
        client.viewing = nil
    }

    /// Every couple of seconds: is viewing still allowed, where is the window,
    /// has it been ten minutes? Starts, follows or stops the stream to match.
    private func watchWindow(viewID: String, bundleID: String) async {
        let started = Date()
        while !Task.isCancelled, currentViewID == viewID {
            if Date().timeIntervalSince(started) > 600 {
                viewSocket?.cancel(with: .normalClosure, reason: nil)
                return
            }
            var problem: String?
            if !Defaults[.demiffyAllowViewing] {
                problem = "Viewing is switched off in the notch's Demiffy settings"
            } else if isLocked {
                problem = "The Mac is locked"
            } else {
                do {
                    let window = try await WindowCapture.findWindow(bundleID: bundleID)
                    if let pid = window.owningApplication?.processID { viewedWindow = (window.frame, pid) }
                    viewTitle = window.title
                    if let stream = viewStream {
                        await stream.follow(window)
                    } else {
                        guard let socket = viewSocket else { return }
                        // Starts paused; nothing goes out until it's known to be wanted.
                        let stream = WindowStream(video: viewUsesVideo) { frame in socket.send(.data(frame)) { _ in } }
                        try await stream.start(window)
                        guard currentViewID == viewID else { return await stream.stop() }
                        viewStream = stream
                        stream.setVideo(viewUsesVideo)
                        stream.setPaused(isLocked)
                    }
                } catch {
                    problem = error.localizedDescription
                    Log.app.error("view: window/stream: \(error.localizedDescription, privacy: .public)")
                }
            }
            if problem != nil, let stream = viewStream {
                viewStream = nil
                stream.setPaused(true)
                await stream.stop()
            }
            viewProblem = problem
            sendViewMeta()
            viewStream?.recoverIfStalled()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Title and problems for the page, sent only when they change.
    private func sendViewMeta() {
        var meta: [String: String] = [:]
        meta["title"] = viewTitle
        meta["error"] = viewProblem
        meta["inputError"] = inputProblem.flatMap { Date().timeIntervalSince($0.at) < 8 ? $0.message : nil }
        guard meta != sentMeta, let socket = viewSocket,
              let json = try? JSONSerialization.data(withJSONObject: meta) else { return }
        sentMeta = meta
        socket.send(.string(String(decoding: json, as: UTF8.self))) { _ in }
    }

    private func enqueueInput(_ events: [[String: Any]]) {
        waitingInput = Self.mergingScrolls(waitingInput + events)
        guard !inputBusy else { return }
        inputBusy = true
        Task {
            while !waitingInput.isEmpty, let viewID = currentViewID {
                let events = waitingInput
                waitingInput = []
                await applyInput(viewID: viewID, events: events)
            }
            inputBusy = false
        }
    }

    /// Scrolls that piled up in a row become one, so the Mac catches up at once
    /// instead of replaying them. Order against clicks and keys is kept.
    nonisolated static func mergingScrolls(_ events: [[String: Any]]) -> [[String: Any]] {
        var merged: [[String: Any]] = []
        for var event in events {
            if event["type"] as? String == "scroll", let last = merged.last, last["type"] as? String == "scroll" {
                for axis in ["dx", "dy"] {
                    event[axis] = (last[axis] as? Double ?? 0) + (event[axis] as? Double ?? 0)
                }
                merged.removeLast()
            }
            merged.append(event)
        }
        return merged
    }

    /// Clicks, scrolls and keys from the website, only into the window being
    /// viewed right now, never while locked, and only if allowed in settings.
    private func applyInput(viewID: String, events: [[String: Any]]) async {
        guard viewID == currentViewID else { return }
        let problem: String?
        if !Defaults[.demiffyAllowViewing] || !Defaults[.demiffyAllowControl] {
            problem = "Control is switched off in the notch's Demiffy settings"
        } else if isLocked {
            problem = "The Mac is locked"
        } else if let window = viewedWindow {
            problem = await XPCHelperClient.shared.postWindowInput(events, pid: window.pid, windowFrame: window.frame)
        } else {
            problem = "Wait for the first picture"
        }
        inputProblem = problem.map { ($0, Date()) }
        sendViewMeta()
    }

    // MARK: - Clipboard

    private func answerClipboard(requestID: String) async {
        let pasteboard = NSPasteboard.general
        var body: [String: Any] = ["requestId": requestID]
        // Password managers mark what they copy; that never leaves the Mac.
        if pasteboard.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true {
            body["error"] = "Hidden — a password manager copied it"
        } else if let text = pasteboard.string(forType: .string) {
            body["text"] = String(text.prefix(10_000))
        } else {
            body["error"] = pasteboard.types?.isEmpty == false ? "The clipboard holds something other than text" : "The clipboard is empty"
        }
        try? await client.postJSON("notch/clipboard", body: body)
    }

    private func setClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        SystemNotificationManager.shared.present(SystemNotification(
            id: UUID().uuidString,
            appName: "Demiffy",
            bundleID: nil,
            title: "Copied from demiffy.com",
            subtitle: nil,
            body: String(text.prefix(120)),
            receivedAt: Date(),
            iconAsset: "DemiffyLogo",
            url: nil
        ))
    }

    /// Shows the lock screen; the session stays logged in. Called from the app
    /// itself because the login session agent isn't reachable from the XPC
    /// helper (it fails there with "Unable to get the SessionAgent endpoint").
    private func lockScreen() {
        typealias LockFunction = @convention(c) () -> Int32
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else {
            Log.app.error("lock: SACLockScreenImmediate unavailable")
            return
        }
        let result = unsafeBitCast(symbol, to: LockFunction.self)()
        Log.app.info("lock: SACLockScreenImmediate -> \(result, privacy: .public)")
    }

    /// Stops idle sleep for a while (0 ends it). The display may still turn off,
    /// and closing the lid still sleeps the Mac.
    private func setKeepAwake(minutes: Double) {
        if let current = keepAwake {
            current.timer.cancel()
            ProcessInfo.processInfo.endActivity(current.activity)
            keepAwake = nil
        }
        guard minutes > 0 else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Keep awake from demiffy.com")
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled else { return }
            self?.setKeepAwake(minutes: 0)
            self?.reportSoon()
        }
        keepAwake = (activity, Date().addingTimeInterval(minutes * 60), timer)
    }

    private func receiveFile(commandID: String, sendID: String, name: String) async {
        var body = ["sendId": sendID]
        do {
            let file = try await client.downloadIncoming(commandID: commandID, named: name)
            SystemNotificationManager.shared.present(SystemNotification(
                id: commandID, appName: "Demiffy", bundleID: nil, title: "File from demiffy.com", subtitle: nil,
                body: "\(file.lastPathComponent) is in Downloads", receivedAt: Date(), iconAsset: "DemiffyLogo", url: file
            ))
        } catch {
            Log.app.error("demiffy: file didn't arrive: \(error.localizedDescription, privacy: .public)")
            body["error"] = error.localizedDescription
        }
        _ = try? await client.postJSON("notch/received", body: body)
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            // Not set up, switched off, or the token was rejected: idle until
            // that changes instead of hammering the server.
            guard client.canCallServer, Defaults[.demiffyReportMac] else {
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            do {
                for command in try await client.pollCommands() {
                    run(command)
                }
            } catch {
                if client.noteRejection(error) { continue }
                // Offline, asleep, or the Pi restarting: try again shortly.
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func run(_ command: [String: Any]) {
        Log.app.info("demiffy command: \(command["type"] as? String ?? "?", privacy: .public)")
        switch command["type"] as? String {
        case "message":
            guard let text = command["text"] as? String else { return }
            SystemNotificationManager.shared.present(SystemNotification(
                id: command["id"] as? String ?? UUID().uuidString,
                appName: "Demiffy",
                bundleID: nil,
                title: "Message from demiffy.com",
                subtitle: nil,
                body: text,
                receivedAt: Date(),
                iconAsset: "DemiffyLogo",
                url: client.siteURL(path: "mac")
            ))
            NSSound(named: "Glass")?.play()
        case "playPause":
            MusicManager.shared.togglePlay()
        case "findSound":
            Task {
                for _ in 0..<4 {
                    NSSound(named: "Hero")?.play()
                    try? await Task.sleep(for: .milliseconds(1600))
                }
            }
        case "nextTrack":
            MusicManager.shared.nextTrack()
        case "previousTrack":
            MusicManager.shared.previousTrack()
        case "lock":
            lockScreen()
        case "sleepDisplay":
            XPCHelperClient.shared.sleepDisplay()
        case "keepAwake":
            guard let minutes = command["minutes"] as? Double else { return }
            setKeepAwake(minutes: minutes)
        case "setFocus":
            guard let on = command["on"] as? Bool else { return }
            Task {
                if !(await XPCHelperClient.shared.setDoNotDisturb(on)) { Log.app.error("demiffy: the Do Not Disturb shortcut failed") }
            }
        case "openUrl":
            guard let url = (command["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
            NSWorkspace.shared.open(url)
        case "receiveFile":
            guard let id = command["id"] as? String, let sendID = command["sendId"] as? String, let name = command["name"] as? String else { return }
            Task { await self.receiveFile(commandID: id, sendID: sendID, name: name) }
            return
        case "search":
            guard let searchId = command["searchId"] as? String, let query = command["query"] as? String else { return }
            Task { await self.answerSearch(searchId: searchId, query: query) }
        case "fetch":
            guard let fetchId = command["fetchId"] as? String, let path = command["path"] as? String else { return }
            Task { await self.answerFetch(fetchId: fetchId, path: path) }
        case "view":
            guard let viewID = command["viewId"] as? String, let bundleID = command["bundleId"] as? String else { return }
            startViewing(viewID: viewID, bundleID: bundleID)
            return
        case "getClipboard":
            guard let requestID = command["requestId"] as? String else { return }
            Task { await self.answerClipboard(requestID: requestID) }
            return
        case "setClipboard":
            guard let text = command["text"] as? String else { return }
            setClipboard(text)
        case "setVolume":
            guard let value = command["value"] as? Double else { return }
            VolumeManager.shared.setAbsolute(Float32(max(0, min(1, value))))
        case "setMute":
            guard let muted = command["muted"] as? Bool, muted != VolumeManager.shared.isMuted else { break }
            VolumeManager.shared.toggleMuteAction()
        case "setBrightness":
            guard let value = command["value"] as? Double else { return }
            BrightnessManager.shared.setAbsolute(value: Float(max(0, min(1, value))))
        default:
            break
        }
        reportSoon()
    }
}
