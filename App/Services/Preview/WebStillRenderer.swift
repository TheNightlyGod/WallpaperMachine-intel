import AppKit
import WebKit

/// One frame of a web wallpaper, drawn out of sight: the page the Preview window loads
/// (`WebWallpaperPreviewSurface`: muted, with storage of its own, no capture and no pop-up), in
/// a window nobody can see, played for a few seconds and asked for a snapshot the way a desktop
/// poster is.
///
/// The window is there because WebKit runs a page only while its window is on a screen. In a
/// view without one the document is hidden: no animation frame is called, and a WebGL canvas or
/// a video draws nothing. `WebStillWindow` is on a screen and still never seen: it is fully
/// transparent, lies under the desktop picture, takes no click and no key, and is gone with the
/// frame. The desktop, its windows and the wallpapers on it are not touched.
///
/// Nothing is fetched while a still is made: the page runs because the app wants a picture of
/// it, not because anyone opened it, so every load from outside the wallpaper's own files is
/// blocked (`WebStillOffline`). A page that asked for one is missing something it draws with;
/// it gives no still and keeps its preview, until a desktop poster shows it as it really is.
///
/// It is what `WallpaperStillBaker` renders the still of a web page with, one at a time.
@MainActor
enum WebStillRenderer {
    struct Configuration: Sendable {
        /// The page's size in pixels: the size most web wallpapers are made for.
        var size = CGSize(width: 1920, height: 1080)
        /// How long the page has to load.
        var readyTimeout: Duration = .seconds(20)
        /// How long it runs after loading before the frame is taken, past the pictures and
        /// scripts it loads itself and a short fade-in.
        var settle: Duration = .seconds(5)
        /// How long WebKit has to answer a question about the page, or to hand over its snapshot.
        var answerTimeout: Duration = .seconds(10)
        /// Where the compiled rules that block remote loads are kept.
        var rules: URL = ClientPaths.cacheURL.appendingPathComponent("WebStillRules", isDirectory: true)
    }

    /// The page gave no still: it failed to load, asked for something from the network or drew
    /// a blank frame.
    struct Failure: LocalizedError, Equatable {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// The page could not be tried at all, which says nothing about the page: there is no
    /// display to put the window on, remote loads could not be blocked, or the window was not
    /// on screen while the page ran.
    struct Unavailable: LocalizedError, Equatable {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Stills made in this run, so each page has a surface key of its own, apart from the
    /// Preview window's.
    private static var generation: UInt64 = 1 << 32

    /// A JPEG of `request`'s page. Throws `Failure` when the page gives no still, `Unavailable`
    /// when it could not be tried and `CancellationError` when the task is cancelled; the page
    /// and its window are gone in every case.
    static func jpeg(
        of request: WallpaperPreviewRequest, configuration: Configuration = .init(),
        screen: NSScreen? = NSScreen.main ?? NSScreen.screens.first
    ) async throws -> Data {
        guard request.kind == .web else { throw Failure(reason: "not a web page") }
        guard let screen else { throw Unavailable(reason: "there is no display") }
        // Before any of the page's code runs: a page that cannot be kept off the network is not loaded.
        let rules = try await offlineRules(in: configuration.rules)

        generation &+= 1
        let surface = WebWallpaperPreviewSurface(request: request, generation: generation, inspectable: false)
        let page = surface.page
        page.webView.configuration.userContentController.add(rules)
        page.addUserScript(WKUserScript(
            source: WebStillOffline.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let blocked = BlockedLoad()
        page.onLoadBlocked = { url in blocked.first = blocked.first ?? url }

        let window = WebStillWindow.make(pixels: configuration.size, on: screen)
        surface.view.frame = CGRect(origin: .zero, size: window.frame.size)
        window.contentView = surface.view
        window.orderFrontRegardless()
        defer {
            page.onLoadBlocked = nil
            surface.stop()
            window.orderOut(nil)
            window.contentView = nil
        }

        try await play(surface, configuration: configuration)
        try await checkItRanOffline(page, in: window, blocked: blocked, timeout: configuration.answerTimeout)
        let image = try await snapshot(of: page.webView, timeout: configuration.answerTimeout)
        // A load blocked while the snapshot was taken counts as well.
        try blocked.refuse()
        return try await Task.detached(priority: .utility) {
            guard !DesktopWallpaperFrames.isBlank(image) else { throw Failure(reason: "the page drew a blank frame") }
            return try VideoPoster.encode(image)
        }.value
    }

    /// The rules that block remote loads. A page that cannot be kept off the network is not tried.
    private static func offlineRules(in folder: URL) async throws -> WKContentRuleList {
        do {
            let rules = try await WebStillOffline.ruleList(in: folder)
            try Task.checkCancellation()
            return rules
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Unavailable(reason: "remote loads could not be blocked: \(error.localizedDescription)")
        }
    }

    /// Loads the page and lets it run for as long as a still waits.
    private static func play(_ surface: WebWallpaperPreviewSurface, configuration: Configuration) async throws {
        let ready = StillRenderReady()
        surface.onReady = { ready.finish(nil) }
        surface.onFailure = { ready.finish(Failure(reason: $0)) }
        try await surface.start()
        try await ready.wait(
            timeout: configuration.readyTimeout, orThrow: Failure(reason: "the page did not load in time"))
        try await Task.sleep(for: configuration.settle)
    }

    /// Throws unless the page ran where WebKit counted it as visible and asked for nothing from
    /// the network.
    private static func checkItRanOffline(
        _ page: WebWallpaperPage, in window: NSWindow, blocked: BlockedLoad, timeout: Duration
    ) async throws {
        let report = await WebStillOffline.report(of: page.webView, timeout: timeout)
        try Task.checkCancellation()
        guard let report else { throw Failure(reason: "the page did not answer") }
        // A page WebKit held as hidden drew nothing, or only part of itself.
        guard report.isVisible, window.isVisible else { throw Unavailable(reason: "the page was not on a screen") }
        try blocked.refuse(orAsked: report.asked.first)
    }

    /// The first load of the page that the rule list blocked.
    private final class BlockedLoad {
        var first: URL?

        /// Throws when the page asked for something from the network: a load WebKit blocked,
        /// or else the address the page's own report names.
        func refuse(orAsked reported: String? = nil) throws {
            guard let asked = first?.absoluteString ?? reported else { return }
            throw Failure(reason: "the page needs the network (\(WebStillOffline.origin(of: asked)))")
        }
    }

    /// The page as WebKit draws it now.
    private static func snapshot(of webView: WKWebView, timeout: Duration) async throws -> CGImage {
        let snapshot = await WebStillAnswer<NSImage>.wait(timeout: timeout) { answer in
            webView.takeSnapshot(with: nil) { image, _ in
                MainActor.assumeIsolated { answer.finish(image) }
            }
        }
        try Task.checkCancellation()
        guard let image = snapshot?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw Failure(reason: "the page gave no snapshot")
        }
        return image
    }
}

/// One answer from WebKit, or nil once `timeout` has passed or the task was cancelled: a page
/// that hangs must not hold the rendering of every wallpaper after it, nor keep its window up
/// after rendering was paused.
@MainActor
final class WebStillAnswer<Value> {
    private var continuation: CheckedContinuation<Value?, Never>?
    private var deadline: Task<Void, Never>?

    func finish(_ value: Value?) {
        deadline?.cancel()
        deadline = nil
        continuation?.resume(returning: value)
        continuation = nil
    }

    static func wait(timeout: Duration, ask: (WebStillAnswer) -> Void) async -> Value? {
        let answer = WebStillAnswer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                answer.continuation = continuation
                answer.deadline = Task { [weak answer] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    answer?.finish(nil)
                }
                ask(answer)
            }
        } onCancel: {
            Task { @MainActor in answer.finish(nil) }
        }
    }
}

/// The window a web still is drawn in: on a screen, so WebKit runs the page, and never seen or
/// in the way. It is fully transparent and under the desktop picture, takes no click, never
/// becomes key or main, stays out of the window menu, the window cycle and Mission Control, and
/// offers nothing to assistive apps.
final class WebStillWindow: NSWindow {
    /// A window whose page is `pixels` large. A web wallpaper is laid out in the display's
    /// device pixels (`WebWallpaperPage.applyBackingScale`), so the window is that many pixels
    /// of `screen`, not that many points.
    static func make(pixels: CGSize, on screen: NSScreen) -> WebStillWindow {
        let scale = max(1, screen.backingScaleFactor)
        let frame = CGRect(
            origin: screen.frame.origin, size: CGSize(width: pixels.width / scale, height: pixels.height / scale))
        let window = WebStillWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        // On every Space, so a change of Space while the page runs does not hide it from WebKit.
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isExcludedFromWindowsMenu = true
        window.animationBehavior = .none
        window.setFrame(frame, display: false)
        return window
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// What keeps a page drawn for a still off the network, and how the renderer learns that the
/// page wanted it.
///
/// A content rule list blocks every load by `http`, `https`, `ws`, `wss` and `ftp`, whatever
/// asks for it: an element, a style sheet, a script, a frame, `fetch`. WebKit reports each load
/// it blocked (`WebWallpaperPage.onLoadBlocked`). `pageScript` is the second witness, for a
/// WebKit that stops reporting: it notes the remote addresses the page's own code and markup
/// name, and takes away WebRTC, which the rule list does not reach.
@MainActor
enum WebStillOffline {
    static let identifier = "WallpaperMachine.WebStill.offline"

    /// One rule per scheme: a rule's expression has no alternation.
    nonisolated static let rules = """
        [{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},\
        {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},\
        {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}}]
        """

    private static var compiled: (folder: URL, list: WKContentRuleList)?

    /// The rules, compiled once in a run and kept in `folder`.
    static func ruleList(in folder: URL) async throws -> WKContentRuleList {
        if let compiled, compiled.folder == folder { return compiled.list }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: folder) else {
            throw WebStillRenderer.Unavailable(reason: "no rule list store")
        }
        let list: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: error ?? WebStillRenderer.Unavailable(reason: "no rule list"))
                }
            }
        }
        compiled = (folder, list)
        return list
    }

    struct Report: Equatable, Sendable {
        /// The document counted as visible, so its animation frames ran.
        var isVisible: Bool
        /// Remote addresses the page asked for or names where it loads from.
        var asked: [String]
    }

    /// Asks the page's main frame what `pageScript` saw; nil when it does not answer in time.
    static func report(of webView: WKWebView, timeout: Duration) async -> Report? {
        await WebStillAnswer<Report>.wait(timeout: timeout) { answer in
            webView.evaluateJavaScript("window.\(reportName) ? window.\(reportName)() : null") { value, _ in
                MainActor.assumeIsolated {
                    guard let value = value as? [String: Any], let visible = value["visible"] as? Bool else {
                        return answer.finish(nil)
                    }
                    answer.finish(Report(isVisible: visible, asked: value["asked"] as? [String] ?? []))
                }
            }
        }
    }

    /// The host of a remote address, for the log: the rest of it may hold what the page sends.
    nonisolated static func origin(of address: String) -> String {
        guard let url = URL(string: address), let scheme = url.scheme, let host = url.host else { return "a remote address" }
        return "\(scheme)://\(host)"
    }

    nonisolated static let reportName = "__wallpaperMachineStillReport"

    /// Runs at the start of every document of the page. It changes nothing a page that stays
    /// in its own files can notice, apart from WebRTC being absent.
    nonisolated static let pageScript = """
        (() => {
          const asked = [];
          const isRemote = value => {
            try { return /^(https?|wss?|ftp):$/.test(new URL(String(value), document.baseURI).protocol); }
            catch (error) { return false; }
          };
          const note = value => {
            if (value && isRemote(value) && asked.length < 8) asked.push(String(new URL(String(value), document.baseURI)).slice(0, 300));
          };
          const wrap = (owner, name, address) => {
            const original = owner && owner[name];
            if (typeof original !== 'function') return;
            owner[name] = function(...parameters) {
              try { note(address(parameters)); } catch (error) {}
              return original.apply(this, parameters);
            };
          };
          wrap(window, 'fetch', parameters => (parameters[0] && parameters[0].url) || parameters[0]);
          wrap(window.XMLHttpRequest && XMLHttpRequest.prototype, 'open', parameters => parameters[1]);
          wrap(navigator, 'sendBeacon', parameters => parameters[0]);
          for (const name of ['WebSocket', 'EventSource', 'Worker', 'SharedWorker']) {
            const Original = window[name];
            if (typeof Original !== 'function') continue;
            window[name] = new Proxy(Original, {
              construct(target, parameters, newTarget) {
                try { note(parameters[0]); } catch (error) {}
                return Reflect.construct(target, parameters, newTarget);
              },
            });
          }
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            try { Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false }); }
            catch (error) {}
          }
          window.addEventListener('error', event => {
            const target = event.target;
            if (target && target !== window && target.nodeType === 1) note(target.currentSrc || target.src || target.href);
          }, true);
          const scan = () => {
            const loading = 'script[src], img[src], video[src], audio[src], source[src], track[src], iframe[src], embed[src], object[data], link[href]';
            for (const element of document.querySelectorAll(loading)) {
              if (element.tagName === 'LINK' && !/(^|\\s)(stylesheet|preload|modulepreload)(\\s|$)/i.test(element.rel)) continue;
              note(element.currentSrc || element.src || element.data || element.href);
            }
            const walk = value => {
              if (typeof value === 'string') note(value);
              else if (value && typeof value === 'object') Object.values(value).forEach(walk);
            };
            for (const map of document.querySelectorAll('script[type="importmap"]')) {
              try { walk(JSON.parse(map.textContent)); } catch (error) {}
            }
            for (const sheet of document.styleSheets) {
              note(sheet.href);
              try { for (const rule of sheet.cssRules) if (rule.href) note(new URL(rule.href, sheet.href || document.baseURI)); }
              catch (error) {}
            }
          };
          Object.defineProperty(window, '\(reportName)', { value: () => {
            try { scan(); } catch (error) {}
            return { visible: document.visibilityState === 'visible', asked: asked.slice() };
          }, configurable: false, writable: false });
        })();
        """
}
