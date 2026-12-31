import Compression
import Foundation
import Network
import os

private let logger = Logger(subsystem: "sh.saqoo.canopy-app", category: "MirrorLink")

/// One NDJSON connection to a Mac Canopy's mirror server, attached to one session.
@MainActor
final class MirrorLink {
    struct Attached {
        let html: String
        let userScripts: [(source: String, atDocumentStart: Bool)]
        /// The Mac's extension version, the key its assets are cached under; nil from a Mac that sent none.
        let extensionVersion: String?
        /// The session's current id, which replaces a new session's placeholder.
        var sessionId: String? = nil
        /// The Mac's key for the open session, which finds it again on a re-attach.
        var hostSessionId: String? = nil
        /// The Mac accepted `since`: it sends only the frames the kept page missed, and no transcript.
        var resumed = false
    }

    enum AssetError: Error, LocalizedError {
        case refused(String)
        case closed

        var errorDescription: String? {
            switch self {
            case .refused(let reason): "Asset refused: \(reason)"
            case .closed: "Connection closed"
            }
        }
    }

    var onAttached: ((Attached) -> Void)?
    /// A webview frame, as the raw JSON text of its line.
    var onFrame: ((String) -> Void)?
    /// The page's transcript has been handed to `onFrame`, prefetched or asked for directly.
    var onTranscriptDelivered: (() -> Void)?
    /// The Mac's status bar, on attach and after every change; never called by an older Mac.
    var onStatus: ((MirrorStatus) -> Void)?
    var onFailure: ((String) -> Void)?
    /// The Mac's session service announced it is restarting for an update; the drop that follows is planned.
    var onRestarting: (() -> Void)?
    /// A `MirrorFileWire` frame: a file this phone clicked, coming back from the Mac.
    var onFile: (([String: Any]) -> Void)?
    /// The sign-in page of a login this phone's page started, to open in-app; the frame still goes to the page.
    var onSignInPage: ((URL) -> Void)?
    /// A Read thumbnail the page asked to open full size: its `data:` or `canopy-asset` URL, and the file name.
    var onOpenImage: ((String, String?) -> Void)?
    /// Set when the Mac answered `attach_error`: a refusal, which waiting will not change.
    private(set) var refusedByMac = false
    /// The TCP connection to the Mac was established.
    private(set) var reachedMac = false
    /// The Mac's answer to the attach, `attach_ok` or `attach_error`, has arrived.
    private(set) var attachAnswered = false
    /// The link failed on the network (no route, no answer, a dropped socket), not on anything the Mac said.
    /// A clean close is counted as the Mac's: the observed stall ended in a reset, and a Mac shutting down closes cleanly.
    private(set) var failedOnNetwork = false
    /// The Mac said it is starting the session (`attach_pending`), so the answer deadline was extended once.
    private(set) var sawAttachPending = false
    /// What a failure says about the path to the Mac; see `MirrorStall.isStall`.
    var failureKind: MirrorStall.Failure {
        MirrorStall.Failure(onNetwork: failedOnNetwork, reachedMac: reachedMac, answered: attachAnswered)
    }

    /// How long to wait for the answer once the Mac said it is starting the session; the Mac pane waits as long.
    static let pendingDeadline = 120

    nonisolated(unsafe) private let connection: NWConnection
    nonisolated private let buffer = LineBuffer()
    private let queue = DispatchQueue(label: "sh.saqoo.canopy-app.MirrorLink")
    private let sessionId: String
    /// The id the Mac built the page under; a re-attach by key can name a session whose placeholder id was replaced.
    private var pageSessionId: String?
    private let token: String
    private let open: OpenRequest?
    private let key: String?
    private var pendingAssets: [String: CheckedContinuation<(data: Data, mime: String), Error>] = [:]
    private var failed = false
    /// The replay the Mac started fetching at attach; the page's own get_session_request is answered with it.
    private var prefetchId: String?
    private var prefetched: [String: Any]?
    private var pageSessionRequestId: String?
    private var abandonedPrefetchId: String?
    /// The page's own transcript request, once the prefetch was given up on.
    private var pageSessionResponseId: String?
    /// Frames that arrived after the Mac took the prefetch snapshot, held so the page sees the transcript first.
    private var framesBehindPrefetch: [Data] = []
    private var prefetchFallback: Task<Void, Never>?
    private var closed = false
    private var waitingDeadline: Task<Void, Never>?
    private var lastWaitingError: NWError?
    private let resumeFrom: MirrorResumePoint?
    private(set) var tracker = MirrorResumeTracker()
    /// Every prompt the page draws passes here; see `MirrorDialogGate`.
    private var dialogs = MirrorDialogGate()
    private var signIn = MirrorSignIn()
    private(set) var rowHooks = MirrorRowHooks()
    private var rowHooksDeadline: Task<Void, Never>?
    private let rowHooksLimit: Duration
    /// Where the answers of `rowHooks` are remembered; nil until the page's `init` is answered, and on a resumed page.
    private var rowHooksPlace: MirrorRowHooksMemory.Place?
    private let defaults: UserDefaults
    private let address: String
    private var extensionVersion: String?
    /// Where this link's page stands, for the next link to resume from; nil when it cannot.
    var resumePoint: MirrorResumePoint? { rowHooks.isWaiting ? nil : tracker.point }

    init(host: String, port: UInt16, sessionId: String, token: String, open: OpenRequest? = nil, key: String? = nil,
         resumeFrom: MirrorResumePoint? = nil, rowHooksLimit: Duration = .seconds(5), defaults: UserDefaults = .standard) {
        self.sessionId = sessionId
        self.rowHooksLimit = rowHooksLimit
        self.defaults = defaults
        address = "\(host):\(port)"
        self.token = token
        self.open = open
        self.key = key
        self.resumeFrom = resumeFrom
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? .any,
            using: .tcp
        )
    }

    /// True for an attach that starts a new session on the Mac.
    nonisolated static func startsNewSession(_ open: OpenRequest?) -> Bool {
        if case .new = open { return true }
        return false
    }

    /// The attach line sent once the TCP socket is ready. Pure so tests can pin the optional `open` field.
    nonisolated static func attachMessage(sessionId: String, token: String, open: OpenRequest? = nil, key: String? = nil,
                                          since: MirrorResumePoint? = nil) -> [String: Any] {
        var message: [String: Any] = [
            "type": "attach",
            "sessionId": sessionId,
            "token": token,
            // A new session has no transcript: its page never asks for one, so a prefetch would
            // hold every later frame (the whole first turn) behind an answer nobody claims.
            "prefetch": !Self.startsNewSession(open),
            "status": true,
            "compress": MirrorWire.compressionName,
            // This app re-attaches after `daemon_restarting`, so the Mac's update need not wait for it.
            "restart": true,
            // A file link tapped here comes back as `MirrorFileWire` frames instead of opening on the Mac.
            "files": true,
            // The Mac buffers this session's frames, so a later attach can resume a kept page.
            "resume": true,
        ]
        if let since {
            message["since"] = ["epoch": since.epoch, "seq": since.seq]
            message["channelId"] = since.channelId
        }
        if let open {
            message["open"] = open.wire
            // A Mac on Canopy 3.17.4+ answers `attach_pending` before a start that can outlast the deadline.
            message["pending"] = true
        }
        if let key, !key.isEmpty {
            message["key"] = key
        }
        return message
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(state) }
            }
        }
        // Armed before the connection opens, not on `.waiting`: a tailnet Mac with no listener stayed
        // in `.preparing` for 25 s+ without reporting `.waiting` or `.failed` (measured 2026-09-14).
        waitingDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self else { return }
            let detail = self.lastWaitingError?.localizedDescription ?? "no answer in 10 s"
            self.fail("Cannot reach the Mac: \(detail).", network: true)
        }
        connection.start(queue: queue)
    }

    func close() {
        guard !closed else { return }
        closed = true
        waitingDeadline?.cancel()
        prefetchFallback?.cancel()
        rowHooksDeadline?.cancel()
        framesBehindPrefetch = []
        connection.cancel()
        failPendingAssets()
    }

    /// The open sign-in page, when the page reported exactly its URL from its URL field or copy button.
    func signInPageToReopen(_ text: String) -> URL? {
        signIn.pageToReopen(text)
    }

    func send(_ object: [String: Any]) {
        if claimsPageSessionRequest(object) { return }
        // Counted even when dropped below: a request that never left still waits for an answer.
        tracker.noteSent(object)
        dialogs.noteSent(object)
        signIn.noteSent(object)
        write(object)
    }

    private func write(_ object: [String: Any]) {
        guard !closed, !failed, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        connection.send(content: data + Data([0x0A]), completion: .contentProcessed { error in
            if let error {
                logger.error("send failed: \(error.localizedDescription, privacy: .public)")
            }
        })
    }

    /// True when `object` is the page's first get_session_request and the prefetched replay will answer it.
    private func claimsPageSessionRequest(_ object: [String: Any]) -> Bool {
        guard prefetchId != nil, pageSessionRequestId == nil,
              object["type"] as? String == "request",
              let request = object["request"] as? [String: Any],
              request["type"] as? String == "get_session_request",
              request["sessionId"] as? String == (pageSessionId ?? sessionId),
              let requestId = object["requestId"] as? String
        else { return false }
        pageSessionRequestId = requestId
        if prefetched != nil {
            deliverPrefetched()
        } else {
            // A prefetch the Mac never answers must not leave the page without its transcript.
            prefetchFallback = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, let pending = self.prefetchId else { return }
                logger.error("prefetched replay did not arrive; asking the Mac directly")
                // Remembered so a late arrival is dropped rather than handed to the page under an id it never issued.
                self.abandonedPrefetchId = pending
                self.prefetchId = nil
                // Held frames stay held until the Mac answers this request, or the page would
                // apply them and then have the older transcript land on top.
                self.pageSessionResponseId = object["requestId"] as? String
                self.send(object)
            }
        }
        return true
    }

    private func deliverPrefetched() {
        guard var frame = prefetched, let requestId = pageSessionRequestId,
              var message = frame["message"] as? [String: Any]
        else { return }
        prefetchFallback?.cancel()
        prefetchId = nil
        prefetched = nil
        message["requestId"] = requestId
        frame["message"] = message
        // Rewritten before the one encode below, so `hand` passes it unchanged.
        if dialogs.admit(&frame) == .rewritten { logger.notice("turned off the page's replay of an unanswered question") }
        guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return }
        emit(data, frame)
        transcriptHandedOver()
    }

    /// The transcript reached the page; what the session did after it follows.
    private func transcriptHandedOver() {
        tracker.noteTranscriptDelivered()
        onTranscriptDelivered?()
        let waiting = framesBehindPrefetch
        framesBehindPrefetch = []
        for line in waiting { emit(line, try? JSONSerialization.jsonObject(with: line) as? [String: Any]) }
    }

    /// One frame toward the page, unless it has to wait for, or is, the answer to a question of `rowHooks`.
    private func emit(_ line: Data, _ object: [String: Any]?) {
        guard let object else { return hand(line, nil) }
        switch rowHooks.admit(object, channelId: tracker.channelId) {
        case .deliver:
            hand(line, object)
        case .hold(let questions):
            // Not through `send`: the page is not waiting on these, so they must not count against its resume.
            questions.forEach(write)
            guard rowHooksDeadline == nil else { return }
            rowHooksDeadline = Task { [weak self, rowHooksLimit] in
                try? await Task.sleep(for: rowHooksLimit)
                guard !Task.isCancelled, let self else { return }
                let kinds = self.rowHooks.asked.values.sorted().joined(separator: ", ")
                logger.error("the Mac did not say who draws \(kinds, privacy: .public) rows; the page asks for each")
                self.handReleased(self.rowHooks.release())
            }
        case .consumed:
            tracker.noteDelivered(object)
        case .release(let frames, let settled, let failed):
            tracker.noteDelivered(object)
            if let settled, let rowHooksPlace {
                MirrorRowHooksMemory.remember(settled, at: rowHooksPlace, in: defaults)
            }
            if !failed.isEmpty {
                logger.error("no answer to who draws \(failed.joined(separator: ", "), privacy: .public) rows; the page asks for each")
            }
            handReleased(frames)
        }
    }

    private func handReleased(_ frames: [[String: Any]]) {
        rowHooksDeadline?.cancel()
        rowHooksDeadline = nil
        for frame in frames {
            guard let line = try? JSONSerialization.data(withJSONObject: frame) else {
                logger.error("could not re-encode a frame that names hooked rows; dropped")
                continue
            }
            hand(line, frame)
        }
    }

    /// One frame into the page, counted toward the resume point.
    private func hand(_ line: Data, _ object: [String: Any]?) {
        if rowHooksPlace == nil, let object,
           let place = MirrorRowHooksMemory.Place(address: address, extensionVersion: extensionVersion, frame: object) {
            rowHooksPlace = place
            if let names = MirrorRowHooksMemory.names(at: place, in: defaults),
               let frame = try? JSONSerialization.data(withJSONObject: MirrorRowHooks.remembered(names)) {
                onFrame?(String(decoding: frame, as: UTF8.self))
            }
        }
        var line = line
        if var object {
            switch dialogs.admit(&object) {
            case .deliver:
                break
            case .drop:
                // Counted all the same: the page holds it, so a resume must not replay it.
                tracker.noteDelivered(object)
                let message = object["message"] as? [String: Any]
                logger.notice("dropped a prompt the page already holds: \(message?["requestId"] as? String ?? "", privacy: .public) on \(message?["channelId"] as? String ?? "", privacy: .public)")
                return
            case .rewritten:
                guard let data = try? JSONSerialization.data(withJSONObject: object) else {
                    logger.error("could not re-encode a transcript; the page may replay its question")
                    break
                }
                line = data
                logger.notice("turned off the page's replay of an unanswered question")
            }
            tracker.noteDelivered(object)
        }
        onFrame?(String(decoding: line, as: UTF8.self))
    }

    func requestAsset(path: String) async throws -> (data: Data, mime: String) {
        guard !closed, !failed else { throw AssetError.closed }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            pendingAssets[id] = continuation
            send(["type": "asset_request", "id": id, "path": path])
            // A request the Mac never answers must not hold the page's loader forever.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                self?.pendingAssets.removeValue(forKey: id)?.resume(throwing: AssetError.refused("timed out"))
            }
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            waitingDeadline?.cancel()
            reachedMac = true
            logger.notice("connected; attaching \(self.sessionId, privacy: .public)")
            // `compress`: the prefetched replay is one line of a megabyte or more, and that line is what
            // a slow uplink spends its time on. A Mac without Canopy PR #238 ignores the key and keeps sending plain lines.
            send(Self.attachMessage(sessionId: sessionId, token: token, open: open, key: key, since: resumeFrom))
            receive()
            // The Mac answers attach at once; a silent Mac would otherwise leave the view connecting forever.
            waitingDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.fail("The Mac did not answer the attach.", network: true)
            }
        case .waiting(let error):
            // Transient: NWConnection keeps retrying under the deadline `start()` armed.
            lastWaitingError = error
            logger.notice("waiting: \(error.localizedDescription, privacy: .public)")
        case .failed(let error):
            fail("Connection failed: \(error.localizedDescription)", network: true)
        default:
            break
        }
    }

    nonisolated private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                // The log names the cause; the user's message does not, since none of them is theirs to fix.
                func refuse(_ cause: String) {
                    logger.error("\(cause, privacy: .public); closing")
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self.fail("The Mac sent a line the app cannot read.") }
                    }
                }
                guard let frames = self.buffer.append(data) else {
                    refuse("framer refused the stream: \(self.buffer.refusal ?? "unknown")")
                    return
                }
                guard let lines = MirrorWire.lines(from: frames) else {
                    refuse("a Z payload did not decode to its promised length, or the batch would exceed \(MirrorWire.maxBatchBytes) bytes")
                    return
                }
                // In practice the transcript replay; the wire count is the proof the Mac compressed it.
                for (frame, line) in zip(frames, lines) where line.count >= 1 << 20 {
                    let wire = if case .compressed(let payload, _) = frame { payload.count } else { line.count }
                    logger.notice("received a \(line.count, privacy: .public)-byte line (\(wire, privacy: .public) on the wire)")
                }
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { lines.forEach(self.handleLine) }
                    }
                }
            }
            if let error {
                logger.error("receive failed: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.fail("Disconnected from the Mac (\(error.localizedDescription))", network: true) }
                }
                return
            }
            if isComplete {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.fail("The Mac closed the connection") }
                }
                return
            }
            self.receive()
        }
    }

    func handleLine(_ line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return }
        switch object["type"] as? String {
        case "attach_ok":
            waitingDeadline?.cancel()
            waitingDeadline = nil
            attachAnswered = true
            guard let html = object["html"] as? String, !html.isEmpty else {
                fail("The Mac sent an empty page. Update Canopy on the Mac.")
                return
            }
            let scripts = (object["userScripts"] as? [[String: Any]] ?? []).compactMap { entry -> (source: String, atDocumentStart: Bool)? in
                guard let source = entry["source"] as? String else { return nil }
                return (source, entry["atDocumentStart"] as? Bool ?? false)
            }
            prefetchId = (object["prefetchedSessionRequestId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let version = (object["extensionVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            extensionVersion = version
            logger.notice("attach_ok with \(scripts.count) user scripts, extension \(version ?? "unknown", privacy: .public)")
            let nonEmpty = { (key: String) in (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            pageSessionId = nonEmpty("sessionId")
            let resumed = resumeFrom != nil && object["resumed"] as? Bool == true
            tracker.noteAttached(object, resumedFrom: resumed ? resumeFrom : nil)
            if let resumeFrom, !resumed { logger.notice("the Mac could not resume from seq \(resumeFrom.seq); rebuilding the page") }
            onAttached?(Attached(html: html, userScripts: scripts, extensionVersion: version,
                                 sessionId: nonEmpty("sessionId"), hostSessionId: nonEmpty("hostSessionId"), resumed: resumed))
        case "attach_pending":
            // Running out of this deadline is not a network stall: the Mac is reachable and still starting.
            guard open != nil, !attachAnswered, !sawAttachPending, !failed, !closed else { return }
            sawAttachPending = true
            waitingDeadline?.cancel()
            waitingDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.pendingDeadline))
                guard !Task.isCancelled else { return }
                self?.fail("The Mac did not finish opening the session in 2 minutes. Check Canopy on the Mac, then open it again.")
            }
        case "attach_error":
            waitingDeadline?.cancel()
            attachAnswered = true
            refusedByMac = true
            switch object["message"] as? String {
            case "unauthorized": fail("The Mac rejected the password. Copy the connection again from Canopy's Settings.")
            case "no such session": fail("This session is not running on the Mac.")
            case "cannot open": fail("The Mac could not open that session: its folder or transcript is gone.")
            case "start failed": fail("The Mac could not start the session. Check Canopy on that Mac.")
            case let other: fail(other ?? "The Mac refused the connection.")
            }
        case MirrorRestart.noticeType:
            // Not a webview frame: the connection drops within a second or so.
            onRestarting?()
        case "status":
            // Not a webview frame: it is read here and never posted into the page.
            guard let status = MirrorStatus(frame: object) else {
                logger.error("status line missing fields; ignored")
                return
            }
            onStatus?(status)
        case let type where MirrorFileWire.isFileFrame(type):
            // Not a webview frame: posting a quarter megabyte of base64 into the page would do nothing useful.
            onFile?(object)
        case "asset_response":
            guard let id = object["id"] as? String, let continuation = pendingAssets.removeValue(forKey: id) else { return }
            if let base64 = object["base64"] as? String, let data = Data(base64Encoded: base64) {
                continuation.resume(returning: (data, object["mime"] as? String ?? "application/octet-stream"))
            } else {
                continuation.resume(throwing: AssetError.refused(object["error"] as? String ?? "unreadable"))
            }
        default:
            if let page = signIn.pageToOpen(object) { onSignInPage?(page) }
            if let pending = pageSessionResponseId,
               (object["message"] as? [String: Any])?["requestId"] as? String == pending
            {
                pageSessionResponseId = nil
                emit(line, object)
                transcriptHandedOver()
                return
            }
            if pageSessionResponseId != nil,
               (object["message"] as? [String: Any])?["type"] as? String != "response"
            {
                framesBehindPrefetch.append(line)
                return
            }
            if let abandoned = abandonedPrefetchId,
               (object["message"] as? [String: Any])?["requestId"] as? String == abandoned
            {
                abandonedPrefetchId = nil
                return
            }
            if let prefetchId, let message = object["message"] as? [String: Any] {
                if message["type"] as? String == "response" {
                    if message["requestId"] as? String == prefetchId {
                        prefetched = object
                        if pageSessionRequestId != nil { deliverPrefetched() }
                        return
                    }
                    // Every other response answers a request the page made itself — init among
                    // them, and the page cannot ask for its transcript until that one lands.
                    emit(line, object)
                    return
                }
                // What the session did after the snapshot waits for it, or the page would
                // apply an older transcript over newer turns.
                framesBehindPrefetch.append(line)
                return
            }
            emit(line, object)
        }
    }

    private func fail(_ reason: String, network: Bool = false) {
        guard !failed, !closed else { return }
        failed = true
        failedOnNetwork = network
        waitingDeadline?.cancel()
        prefetchFallback?.cancel()
        rowHooksDeadline?.cancel()
        logger.error("\(reason, privacy: .public)")
        connection.cancel()
        failPendingAssets()
        onFailure?(reason)
    }

    private func failPendingAssets() {
        let pending = pendingAssets
        pendingAssets.removeAll()
        pending.values.forEach { $0.resume(throwing: AssetError.closed) }
    }
}

/// How long, and how often, a live view re-attaches after the Mac's session service announced a
/// restart for an update. The service is usually back within a few seconds (measured 0.1 s from
/// the old process's last connection to the new listener); the budget covers a slow shutdown.
enum MirrorRestart {
    static let noticeType = "daemon_restarting"
    static let budget: TimeInterval = 60
    static let interval: TimeInterval = 2

    nonisolated static func shouldRetry(until: Date?, now: Date) -> Bool {
        guard let until else { return false }
        return now < until
    }
}

/// How long, and how often, a live view re-attaches when its attach got no answer because of the network.
///
/// Seen on a phone that had just woken while on the move (2026-10-13): the TCP connection and the attach line
/// reached the Mac, the Mac answered, and the answer never arrived; three attaches over 30 s failed alike, and
/// the next one, 6 s after Tailscale re-established its path to the phone, worked at once. Each attempt already
/// waits up to 10 s for its answer, so the interval only spaces out the attempts.
enum MirrorStall {
    static let budget: TimeInterval = 90
    static let interval: TimeInterval = 1
    static let label = "No answer from the Mac yet. Waiting for the network…"

    struct Failure: Equatable {
        var onNetwork: Bool
        var reachedMac: Bool
        var answered: Bool
    }

    /// The network lost the attach before the Mac's answer. A stall starts only once the Mac was reached: a Mac
    /// never reached (asleep, off the tailnet) is not a path that recovers in a minute. Once `stalling`, an attempt
    /// that cannot connect is part of the same path change and keeps the retries going.
    nonisolated static func isStall(_ failure: Failure, stalling: Bool) -> Bool {
        failure.onNetwork && !failure.answered && (failure.reachedMac || stalling)
    }

    /// The deadline to keep retrying under, or nil once it has passed. The first stall starts it and later
    /// ones keep it, so the budget is not extended forever.
    nonisolated static func next(current: Date?, now: Date) -> Date? {
        let until = current ?? now.addingTimeInterval(budget)
        return now < until ? until : nil
    }
}

/// The bytes on a mirror socket: NDJSON, with large lines optionally sent compressed.
///
/// A plain frame is one JSON object followed by `\n`. A compressed frame is the header
/// `Z <n> <m>\n` followed by exactly `n` bytes of Brotli (`Compression`'s `COMPRESSION_BROTLI`)
/// that decode to the `m`-byte JSON object, no trailing newline. `Z` cannot begin a JSON value,
/// so the first byte tells the two apart. The Mac sends `Z` frames only to a client whose
/// `attach` carried `"compress": "br"`, and only for lines of 4 KB or more that Brotli shrinks;
/// the phone decodes by first byte rather than by the `attach_ok` echo, so a Mac that never
/// compresses (before Canopy PR #238) runs the same code path. Mirrors `MirrorWire` in the Canopy repo.
enum MirrorWire {
    /// The value of the `compress` key both sides exchange at attach (HTTP's token for Brotli).
    static let compressionName = "br"

    /// The JSON line inside a `Z` frame's payload, or nil when the bytes do not decode to
    /// exactly `rawCount` bytes. Re-checks the size limit the framer already applied, since
    /// a `Frame` can be built by hand.
    static func decode(compressed payload: Data, rawCount: Int) -> Data? {
        guard rawCount >= 0, rawCount <= LineBuffer.maxLineBytes else { return nil }
        guard rawCount > 0 else { return payload.isEmpty ? Data() : nil }
        // Guards `baseAddress!` below; no test can pin it, since an empty Data decodes to 0 bytes here anyway.
        guard !payload.isEmpty else { return nil }
        // One spare byte, so a stream longer than `rawCount` writes past it and fails the
        // equality whatever the codec reports for an undersized destination.
        let capacity = rawCount + 1
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst in
            payload.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, payload.count,
                    nil, COMPRESSION_BROTLI)
            }
        }
        guard written == rawCount else { return nil }
        out.count = rawCount
        return out
    }

    /// What one batch of frames may decode to in total: a 14-byte Brotli stream is 16 MiB of zeros, so
    /// without this a 1 MiB chunk could ask for terabytes. A Mac sends one replay per attach, so four
    /// maximum lines in one chunk is a peer that is not Canopy.
    static let maxBatchBytes = 4 * LineBuffer.maxLineBytes

    /// The JSON lines the frames carry, decoding compressed ones on the way; nil when a
    /// payload does not decode or the batch would exceed `maxBatchBytes`, on which the
    /// caller closes rather than skips.
    static func lines(from frames: [LineBuffer.Frame]) -> [Data]? {
        var lines: [Data] = []
        lines.reserveCapacity(frames.count)
        var total = 0
        for frame in frames {
            switch frame {
            case .line(let data):
                total += data.count
                guard total <= maxBatchBytes else { return nil }
                lines.append(data)
            case .compressed(let payload, let rawCount):
                // Counted from the header, before allocating for it.
                total += rawCount
                guard total <= maxBatchBytes else { return nil }
                guard let line = decode(compressed: payload, rawCount: rawCount) else { return nil }
                lines.append(line)
            }
        }
        return lines
    }
}

/// Accumulates socket bytes and yields complete frames: newline-terminated lines, or the
/// payload of a `Z` frame once all of it has arrived.
final class LineBuffer: @unchecked Sendable {
    enum Frame: Equatable {
        /// One JSON line, newline stripped.
        case line(Data)
        /// A `Z` frame's Brotli bytes and the line length its header promised, for `MirrorWire.decode`.
        case compressed(Data, rawCount: Int)
    }

    /// The Mac client's bound. The Mac fits a Mac client's replay under it (`ShimProcess.mirrorReplayMaxBytes`,
    /// 12 MiB) but not yet a phone's, so a session whose last 10 typed turns exceed it closes the link here.
    static let maxLineBytes = 16 << 20
    /// 20 bytes holds `Z <8 digits> <8 digits>\n`; 24 leaves slack.
    static let maxHeaderBytes = 24
    private let lock = NSLock()
    private var data = Data()
    /// Bytes at the head of `data` already known to hold no newline, so a multi-megabyte plain
    /// line is scanned once, not once per chunk. Reset whenever the head is consumed.
    private var scanned = 0
    private var lastRefusal: String?
    /// Why the last `append` returned nil, for the caller's log.
    var refusal: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastRefusal
    }

    /// Complete frames, or nil once the stream is unusable: a line or `Z` length over
    /// `maxLineBytes`, or a malformed `Z` header. The offending bytes stay at the head, so
    /// every later call is nil too; the caller closes the connection.
    func append(_ chunk: Data) -> [Frame]? {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        var frames: [Frame] = []
        var head = data.startIndex
        // One copy per append however many frames it yielded, not one per frame (a 1 MiB chunk of 100-byte lines is 10,000 frames).
        defer { if head > data.startIndex { data = Data(data[head...]) } }
        while head < data.endIndex {
            if data[head] == UInt8(ascii: "Z") {
                // `Z <n> <m>\n` then n bytes, counted: a pending payload costs a 24-byte header
                // parse per chunk, not a scan — and the payload is binary, so it may hold 0x0A itself.
                let window = data[head..<min(head + Self.maxHeaderBytes, data.endIndex)]
                guard let headerEnd = window.firstIndex(of: 0x0A) else {
                    if window.count >= Self.maxHeaderBytes { return refuse("no newline within \(Self.maxHeaderBytes) bytes of a Z header") }
                    break
                }
                let header = String(decoding: data[head..<headerEnd], as: UTF8.self)
                let fields = header.split(separator: " ", omittingEmptySubsequences: false)
                guard fields.count == 3, fields[0] == "Z",
                      let count = Int(fields[1]), count >= 0, count <= Self.maxLineBytes,
                      let rawCount = Int(fields[2]), rawCount >= 0, rawCount <= Self.maxLineBytes
                else { return refuse("malformed Z header \"\(header)\"") }
                let payloadStart = headerEnd + 1
                guard data.endIndex - payloadStart >= count else { break }
                let payloadEnd = payloadStart + count
                frames.append(.compressed(Data(data[payloadStart..<payloadEnd]), rawCount: rawCount))
                head = payloadEnd
                scanned = 0
                continue
            }
            guard let newline = data[(head + scanned)...].firstIndex(of: 0x0A) else {
                if data.endIndex - head > Self.maxLineBytes { return refuse("plain line over \(Self.maxLineBytes) bytes") }
                scanned = data.endIndex - head
                break
            }
            guard newline - head <= Self.maxLineBytes else { return refuse("plain line of \(newline - head) bytes") }
            frames.append(.line(Data(data[head..<newline])))
            head = newline + 1
            scanned = 0
        }
        return frames
    }

    private func refuse(_ reason: String) -> [Frame]? {
        lastRefusal = reason
        return nil
    }
}
