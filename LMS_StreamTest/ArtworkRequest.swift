import Foundation

/// The one place cover-art requests are built (Now Playing, CarPlay, tvOS
/// thumbnails). bd 92bz.1: LMS hands out absolute artwork URLs on other hosts
/// (radio logos, streaming-service covers), and those must never receive the
/// LMS login.
///
/// The login goes out only as an Authorization header, only to the active
/// server's own origin (scheme + host + port), and never in the URL. The same
/// rule is applied again to every redirect.
struct ArtworkRequest {

    /// The active LMS server, read from settings once so the origin check,
    /// the login and the session all describe the same server.
    struct Server {
        let useHTTPS: Bool
        let host: String
        let port: Int
        let authHeader: String?
        let allowSelfSignedCert: Bool

        init(useHTTPS: Bool, host: String, port: Int, authHeader: String?, allowSelfSignedCert: Bool = false) {
            self.useHTTPS = useHTTPS
            self.host = host
            self.port = port
            self.authHeader = authHeader
            self.allowSelfSignedCert = allowSelfSignedCert
        }

        init(settings: SettingsManager = .shared) {
            let primary = settings.currentActiveServer == .primary
            self.init(
                useHTTPS: primary ? settings.serverWebUseHTTPS : settings.backupServerWebUseHTTPS,
                host: primary ? settings.serverHost : settings.backupServerHost,
                port: primary ? settings.serverWebPort : settings.backupServerWebPort,
                authHeader: SettingsManager.generateAuthHeader(
                    username: primary ? settings.serverUsername : settings.backupServerUsername,
                    password: primary ? settings.serverPassword : settings.backupServerPassword),
                allowSelfSignedCert: primary ? settings.serverAllowSelfSignedCert : settings.backupServerAllowSelfSignedCert
            )
        }

        /// True when `url` is on this server's origin: same scheme, same host
        /// (case-insensitive) and same effective port.
        func owns(_ url: URL) -> Bool {
            // An IPv6 address is saved as "[2001:db8::1]"; URL.host has no brackets.
            let brackets = CharacterSet(charactersIn: "[]")
            let ownHost = host.trimmingCharacters(in: brackets)
            guard !ownHost.isEmpty, let urlHost = url.host?.trimmingCharacters(in: brackets),
                  url.scheme?.lowercased() == (useHTTPS ? "https" : "http") else { return false }
            return urlHost.caseInsensitiveCompare(ownHost) == .orderedSame
                && (url.port ?? (useHTTPS ? 443 : 80)) == port
        }

        /// `request` with the login header set for this server's origin and
        /// removed for every other one.
        func scoped(_ request: URLRequest) -> URLRequest {
            var request = request
            let auth = request.url.map(owns) == true ? authHeader : nil
            request.setValue(auth, forHTTPHeaderField: "Authorization")
            return request
        }
    }

    /// Re-applies the origin rule on each redirect, so a redirect away from
    /// the LMS server does not carry the login with it.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        private let server: Server

        init(server: Server) {
            self.server = server
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(server.scoped(request))
        }
    }

    let request: URLRequest
    /// The LMS session (self-signed certificate handling) for the server's
    /// own origin, normal system trust everywhere else.
    let session: URLSession
    /// Pass as the task delegate (`dataTask(completion:)` does it for you).
    let redirectGuard: RedirectGuard

    init(url: URL, timeout: TimeInterval? = nil, server: Server = Server()) {
        var request = URLRequest(url: url)
        if let timeout {
            request.timeoutInterval = timeout
        }
        self.request = server.scoped(request)
        self.session = server.owns(url)
            ? .lms(host: server.host, allowSelfSignedCert: server.allowSelfSignedCert)
            : .shared
        self.redirectGuard = RedirectGuard(server: server)
    }

    /// An unstarted task for this request with the redirect guard attached.
    func dataTask(completion: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        let task = session.dataTask(with: request, completionHandler: completion)
        task.delegate = redirectGuard
        return task
    }
}
