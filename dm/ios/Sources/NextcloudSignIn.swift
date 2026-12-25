// Cloud saves on a Nextcloud server: the sign-in, shared by the iPhone launcher (Launcher.swift) and the Mac's (dm/mac/Launcher.swift). It is Nextcloud's own browser sign-in
// (Login Flow v2): the player signs in on the server's page, and the server gives this app a password of its own, which can be revoked there under Settings > Security.
// The account's password never passes through here. The app password goes to the keychain (dm/host/save_sync_webdav.m), where the other nxnative games of this device find it too, the
// folder's address to cloudSaves.nextcloud, a preference of its own that goes before the chosen folder (ss_webdav_env).
import AuthenticationServices
import Security   // links it for save_sync_webdav.m
import SwiftUI

@_silgen_name("ss_webdav_auth_save")
private func ss_webdav_auth_save(_ folder: UnsafePointer<CChar>, _ user: UnsafePointer<CChar>, _ password: UnsafePointer<CChar>) -> Int32
@_silgen_name("ss_webdav_auth_forget")
private func ss_webdav_auth_forget()
@_silgen_name("ss_webdav_refresh")
private func ss_webdav_refresh()

enum Nextcloud {
    /// The folder a sign-in names. The saves themselves are in EmuMadeNative/Switch: the address stays the one earlier versions wrote, for the games of such a version on this
    /// device, which use it as it is (save_sync_webdav.m, The move)
    static let folderName = "nxnative Saves"
    static let topFolder = "EmuMadeNative"

    static let key = "cloudSaves.nextcloud"

    /// The folder's address in the account signed in to, nil when there is none
    static func saved(_ defaults: UserDefaults = .standard) -> String? { defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 } }

    /// What the launchers' dialogs call the cloud (SaveSyncReport): by the folder in use, DM_SAVE_SYNC before the saved account as in ss_webdav_env
    static var service: String { inUse ? "Nextcloud" : "iCloud" }
    private static var inUse: Bool { getenv("DM_SAVE_SYNC").map { String(cString: $0).contains("://") } ?? (saved() != nil) }

    /// Instead of the text about an iCloud download that did not come; nil with iCloud
    static func unreadable(here: String) -> String? {
        guard inUse else { return nil }
        return "This game's save could not be read from Nextcloud. Check the connection, or sign in again. If you play this \(here)'s save now, it is not sent until it has been "
            + "compared with the one there at a later start."
    }

    /// The folder as the launcher shows it: cloud.example.com
    static func label(_ folder: String) -> String { URL(string: folder)?.host ?? "?" }

    static func forget() { ss_webdav_auth_forget() }

    /// Takes over a sign-in, or a sign-out, made in another game
    static func refresh() { ss_webdav_refresh() }

    /// The server from what the player typed: https (added when missing, refused when it is http), without a page of the web interface at its end. nil: not an address
    static func server(_ typed: String) -> URL? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        guard var c = URLComponents(string: s), c.scheme?.lowercased() == "https", let host = c.host, !host.isEmpty, c.user == nil, c.password == nil else { return nil }
        c.scheme = "https"; c.query = nil; c.fragment = nil
        for page in ["/index.php", "/apps/", "/login", "/remote.php"] { if let r = c.path.range(of: page) { c.path = String(c.path[..<r.lowerBound]) } }
        while c.path.hasSuffix("/") { c.path.removeLast() }
        return c.url
    }

    /// An address the server answered with, taken only on the server the player entered. A server behind a proxy may name itself with http: asked with https all the same
    static func own(_ address: String, of server: URL) -> URL? {
        guard var c = URLComponents(string: address), c.host?.lowercased() == server.host?.lowercased(), ["http", "https"].contains(c.scheme?.lowercased()) else { return nil }
        if c.scheme?.lowercased() == "http" { c.port = server.port }
        c.scheme = "https"
        return (c.port ?? 443) == (server.port ?? 443) ? c.url : nil
    }

    /// The saves folder's WebDAV address in this account
    static func folder(server: URL, userID: String) -> URL {
        server.appendingPathComponent("remote.php/dav/files").appendingPathComponent(userID).appendingPathComponent(folderName)
    }
}

/// One for the app, not one per view: the launcher builds its rows anew whenever its layout turns between landscape and portrait, which iOS also does for its pictures of an
/// app going to the background. A sign-in held by the row was dropped there, without a word, while the player was in the browser.
@MainActor
final class NextcloudSignIn: ObservableObject {
    static let shared = NextcloudSignIn()
    @Published var presented = false   // the sheet
    enum State: Equatable { case idle, starting, waiting, finishing, failed(String) }
    @Published private(set) var state = State.idle
    private var task: Task<Void, Never>?
    private let browser = NextcloudBrowser()

    private struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }
    private struct Start: Decodable { struct Poll: Decodable { let token, endpoint: String }; let poll: Poll; let login: String }
    private struct Granted: Decodable { let loginName, appPassword: String }
    private struct Account: Decodable { struct OCS: Decodable { struct User: Decodable { let id: String }; let data: User }; let ocs: OCS }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest q: URLRequest, completionHandler done: @escaping (URLRequest?) -> Void) { done(nil) }
    }
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20; c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()

    var busy: Bool { switch state { case .idle, .failed: return false; default: return true } }

    func cancel() {
        if busy { fputs("launcher: Nextcloud sign-in cancelled\n", stderr) }
        task?.cancel(); task = nil; state = .idle; presented = false
        browser.close()
    }

    /// The server's sign-in page in the browser, then the folder's address in the preferences (Nextcloud.key) once the sign-in is in the keychain
    func start(_ typed: String) {
        task?.cancel()
        guard let server = Nextcloud.server(typed) else { state = .failed("Enter your server's https address, for example cloud.example.com."); return }
        state = .starting
        task = Task {
            do {
                let folder = try await run(server)
                try Task.checkCancellation()
                UserDefaults.standard.set(folder, forKey: Nextcloud.key)
                fputs("launcher: Nextcloud: signed in\n", stderr)
                state = .idle; presented = false
            } catch {
                browser.close()
                if Task.isCancelled { return }
                let text = (error as? Failure)?.text ?? error.localizedDescription
                fputs("launcher: Nextcloud sign-in failed: \(text)\n", stderr)
                state = .failed(text)
            }
        }
    }

    private func run(_ server: URL) async throws -> String {
        var ask = URLRequest(url: server.appendingPathComponent("index.php/login/v2"))
        ask.httpMethod = "POST"
        ask.setValue(Self.appName, forHTTPHeaderField: "User-Agent")   // the app password's name in the account's list of devices
        let (data, status) = try await send(ask)
        if (300..<400).contains(status) { throw Failure("The server forwards to another address. Enter the address the browser ends up on.") }
        guard status == 200, let flow = try? JSONDecoder().decode(Start.self, from: data) else { throw Failure("No Nextcloud found at this address (HTTP \(status)).") }
        guard let login = Nextcloud.own(flow.login, of: server), let endpoint = Nextcloud.own(flow.poll.endpoint, of: server) else {
            throw Failure("The server names itself by another address. Enter the one it uses.")
        }
        state = .waiting
        fputs("launcher: Nextcloud: waiting for the sign-in in the browser\n", stderr)
        browser.open(login)
        let granted = try await poll(endpoint, token: flow.poll.token)
        browser.close()
        state = .finishing

        let auth = "Basic " + Data("\(granted.loginName):\(granted.appPassword)".utf8).base64EncodedString()
        // The WebDAV path has the account's ID, which is not always the name it signs in with (an email address, LDAP)
        var who = URLRequest(url: server.appendingPathComponent("ocs/v2.php/cloud/user").appending(queryItems: [URLQueryItem(name: "format", value: "json")]))
        who.setValue(auth, forHTTPHeaderField: "Authorization"); who.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        let (account, whoStatus) = try await send(who)
        guard whoStatus == 200, let id = (try? JSONDecoder().decode(Account.self, from: account))?.ocs.data.id else { throw Failure("The server did not name the account (HTTP \(whoStatus)).") }
        let folder = Nextcloud.folder(server: server, userID: id)
        var make = URLRequest(url: folder.deletingLastPathComponent().appendingPathComponent(Nextcloud.topFolder))   // whether the account can be written to; the games make the rest
        make.httpMethod = "MKCOL"; make.setValue(auth, forHTTPHeaderField: "Authorization")
        let (_, made) = try await send(make)
        guard made == 201 || made == 405 else { throw Failure("The folder \(Nextcloud.topFolder) could not be made (HTTP \(made)).") }   // 405: it is there
        try Task.checkCancellation()
        let kept = ss_webdav_auth_save(folder.absoluteString, granted.loginName, granted.appPassword)
        guard kept == 0 else { throw Failure("The keychain did not take the sign-in (error \(kept)).") }
        return folder.absoluteString
    }

    /// The server answers 404 until the player has granted access; it gives up after 20 minutes. A request cut off while iOS had this app in the background is just asked again
    private func poll(_ endpoint: URL, token: String) async throws -> Granted {
        var ask = URLRequest(url: endpoint)
        ask.httpMethod = "POST"
        ask.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        ask.httpBody = Data("token=\(token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".utf8)
        let end = Date.now.addingTimeInterval(20 * 60)
        var said = ""   // each answer is logged once, not every two seconds
        while Date.now < end {
            try await Task.sleep(for: .seconds(2))
            let data: Data, status: Int
            do { (data, status) = try await send(ask) } catch {
                try Task.checkCancellation()
                if said != error.localizedDescription { said = error.localizedDescription; fputs("launcher: Nextcloud: asking for the sign-in: \(said)\n", stderr) }
                continue
            }
            if status != 200, said != "HTTP \(status)" { said = "HTTP \(status)"; fputs("launcher: Nextcloud: asking for the sign-in: \(said)\(status == 404 ? " (not granted yet)" : "")\n", stderr) }
            if status == 200 {
                guard let g = try? JSONDecoder().decode(Granted.self, from: data) else { throw Failure("The server's answer to the sign-in cannot be read.") }
                return g
            }
        }
        throw Failure("Nobody signed in within 20 minutes. Try again.")
    }

    private func send(_ q: URLRequest) async throws -> (Data, Int) {
        let (d, r) = try await session.data(for: q)
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static var appName: String {
        #if os(macOS)
        let device = "Mac"
        #else
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
        return "nxnative (\(device))"   // no game's name: the sign-in is for all of them
    }
}

/// The browser. On iOS it opens over the app (with Safari's cookies): an app behind Safari is suspended and cannot ask the server whether access was granted. It closes when
/// the sign-in is through; closed by the player, the sign-in goes on waiting, since the server's last page says to close it
@MainActor
private final class NextcloudBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        let s = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, _ in }
        s.presentationContextProvider = self
        session = s
        if !s.start() { session = nil; UIApplication.shared.open(url) }
        #endif
    }

    func close() { session?.cancel(); session = nil }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
        return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
        #else
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first.map { ASPresentationAnchor(windowScene: $0) } ?? ASPresentationAnchor()
        #endif
    }
}

/// The launchers' Nextcloud row, under Cloud saves
struct NextcloudRow: View {
    let checking: Bool
    @AppStorage(Nextcloud.key) private var folder = ""

    var body: some View {
        HStack(spacing: 12) {
            RowLabel(icon: "cloud", changed: !folder.isEmpty, changedHelp: "Cloud saves through Nextcloud") {
                HStack(spacing: 6) {
                    Text("Nextcloud")
                    InfoButton(title: "Nextcloud", text: "Shares this game's save through your own Nextcloud instead of iCloud Drive: sign in to the same account, once on each device: the other nxnative games signed by the same developer team use this sign-in too. While signed in, the Cloud saves folder is not used.")
                }
                if !folder.isEmpty { Text(Nextcloud.label(folder)).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            if folder.isEmpty {
                Button("Sign In…") { NextcloudSignIn.shared.presented = true }.disabled(checking)
            } else {
                Menu("Change…") {
                    Button("Sign In Again…") { NextcloudSignIn.shared.presented = true }
                    Button("Sign Out of All Games", role: .destructive) { Nextcloud.forget(); folder = "" }
                }
                .disabled(checking)
                .fixedSize()
            }
        }
        #if os(macOS)
        .nextcloudSignIn()
        #endif
    }
}

extension View {
    /// The sign-in's sheet. On iOS it goes on the launcher's outermost view: on the row it would go away with the row (NextcloudSignIn)
    func nextcloudSignIn() -> some View { modifier(NextcloudSignInPresenter()) }
}

private struct NextcloudSignInPresenter: ViewModifier {
    @ObservedObject private var signIn = NextcloudSignIn.shared
    #if os(macOS)
    private static let active = NSApplication.didBecomeActiveNotification
    #else
    private static let active = UIApplication.didBecomeActiveNotification
    #endif
    func body(content: Content) -> some View {
        content.sheet(isPresented: $signIn.presented) { NextcloudSignInSheet().presentationDetents([.medium, .large]) }
            .onAppear { Nextcloud.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: Self.active)) { _ in if !signIn.busy { Nextcloud.refresh() } }
    }
}

/// The sheet: the server's address, then the browser
struct NextcloudSignInSheet: View {
    @ObservedObject private var signIn = NextcloudSignIn.shared
    @AppStorage("cloudSaves.nextcloudServer") private var server = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Nextcloud").font(.headline)
            Text("Your browser opens the server's own sign-in page. This app gets a password of its own, which you can revoke on the server at any time.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("cloud.example.com", text: $server)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled().disabled(signIn.busy).onSubmit(start)
                #if !os(macOS)
                .keyboardType(.URL).textInputAutocapitalization(.never)
                #endif
            switch signIn.state {
            case .idle: EmptyView()
            case .starting: progress("Reaching the server…")
            case .waiting: progress("Waiting for you to grant access in the browser…")
            case .finishing: progress("Setting up the folder…")
            case .failed(let why): Text(why).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { signIn.cancel() }.keyboardShortcut(.cancelAction)
                Button("Sign In", action: start).keyboardShortcut(.defaultAction).disabled(signIn.busy || server.isEmpty)
            }
        }
        .padding(20)
        .frame(maxWidth: 440)
        .interactiveDismissDisabled(signIn.busy)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text).font(.callout).foregroundStyle(.secondary) }
    }

    private func start() {
        guard !signIn.busy else { return }
        signIn.start(server)
    }
}
