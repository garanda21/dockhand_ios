import DockhandAPI
import Foundation

extension URLSessionConfiguration {
    static var dockhandEphemeral: URLSessionConfiguration {
        DockhandHTTPSession.makeConfiguration()
    }
}

enum DockhandConnectionStage: Sendable {
    case health
    case environments
    case selectedEnvironment
}

struct DockhandConnectionStageError: Error {
    let stage: DockhandConnectionStage
    let underlying: Error
}

enum DockhandUserFacingErrorFormatter {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }

        if urlErrorCode(in: error) == .cancelled || urlErrorCode(in: errorText(error)) == .cancelled {
            return true
        }

        // OpenAPI client errors wrap a task cancellation as their underlying error.
        if errorText(error).contains("underlying error: CancellationError()") {
            return true
        }

        return false
    }

    static func message(for error: Error) -> String {
        if let challenge = proxyChallenge(in: error) {
            return message(for: challenge)
        }

        if let connectionError = error as? DockhandConnectionStageError {
            let detail = message(for: connectionError.underlying)
            switch connectionError.stage {
            case .health:
                return String(localized: "Could not validate Dockhand at this address. \(detail)")
            case .environments:
                return String(localized: "Dockhand is online, but its environments could not be loaded. \(detail)")
            case .selectedEnvironment:
                if isTransportFailure(connectionError.underlying) {
                    return String(localized: "Dockhand is online, but the selected Docker environment could not be reached. Check the environment or Hawser connection.")
                }
                return String(localized: "Dockhand is online, but data could not be loaded from the selected environment. \(detail)")
            }
        }

        if let urlErrorCode = urlErrorCode(in: error) ?? urlErrorCode(in: errorText(error)) {
            return message(for: urlErrorCode)
        }

        if let serviceError = error as? DockhandServiceError {
            return message(for: serviceError)
        }

        let rawMessage = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawMessage.isEmpty {
            return String(localized: "Something went wrong. Try again in a moment.")
        }

        if looksLikeTechnicalTransportError(rawMessage) {
            return String(localized: "Could not connect to Dockhand. Check that the server is online and that your network or VPN is connected.")
        }

        return rawMessage
    }

    static func proxyChallenge(in error: Error) -> DockhandProxyChallengeError? {
        if let connectionError = error as? DockhandConnectionStageError {
            return proxyChallenge(in: connectionError.underlying)
        }
        return DockhandProxyChallenge.challenge(in: error)
    }

    private static func message(for challenge: DockhandProxyChallengeError) -> String {
        switch challenge {
        case .redirect(_, let host?):
            return String(localized: "A reverse proxy in front of Dockhand tried to redirect to a sign-in page (\(host)). Check this server's custom headers in Settings.")
        case .redirect:
            return String(localized: "A reverse proxy in front of Dockhand tried to redirect the request. Check the server address and this server's custom headers in Settings.")
        case .proxyAuthenticationRequired:
            return String(localized: "The proxy in front of Dockhand requires authentication. Check this server's custom headers in Settings.")
        case .accessDenied:
            return String(localized: "The reverse proxy in front of Dockhand rejected the request. The custom headers may be missing, wrong, expired or not allowed by the proxy policy. Check them in Settings.")
        case .webPage:
            return String(localized: "The server returned a web page instead of the Dockhand API. A reverse proxy may be asking you to sign in, or the address may be wrong. Check the address and custom headers in Settings.")
        }
    }

    private static func message(for error: DockhandServiceError) -> String {
        switch error {
        case .invalidResponse:
            return String(localized: "Dockhand sent a response the app could not read. Try again or update the server.")
        case .logsUnavailable(let reason):
            let suffix = reason.map { " (\($0))" } ?? ""
            return String(localized: "Dockhand cannot read logs for this container. Its logging driver may not support reading.\(suffix)")
        case .message(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? String(localized: "Dockhand could not complete the request.")
                : trimmed
        case .unexpectedStatus(let code):
            switch code {
            case 401, 403:
                return String(localized: "Dockhand rejected the token. It may be expired, revoked, or missing the required permissions.")
            case 404:
                return String(localized: "Dockhand could not find the requested resource. Refresh and try again.")
            case 408, 504:
                return String(localized: "Dockhand took too long to respond. Check the server connection and try again.")
            case 500..<600:
                return String(localized: "Dockhand reported a server error. Try again in a moment.")
            default:
                return String(localized: "Dockhand could not complete the request. Try again in a moment.")
            }
        }
    }

    private static func message(for code: URLError.Code) -> String {
        switch code {
        case .timedOut:
            return String(localized: "Could not connect to Dockhand. Check that the server is online and that your network or VPN is connected.")
        case .notConnectedToInternet:
            return String(localized: "No internet connection. Connect to a network and try again.")
        case .networkConnectionLost:
            return String(localized: "The connection to Dockhand was interrupted. Try again.")
        case .cannotFindHost, .dnsLookupFailed:
            return String(localized: "Could not find the Dockhand server. Check the server address in Settings.")
        case .cannotConnectToHost:
            return String(localized: "Could not reach the Dockhand server. Check that it is online and reachable from this network.")
        case .appTransportSecurityRequiresSecureConnection:
            return String(localized: "iOS blocked this insecure connection. Use HTTPS or a server address on your local network.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid:
            return String(localized: "The secure connection to Dockhand failed. Check the server certificate or URL.")
        case .userAuthenticationRequired:
            return String(localized: "Dockhand requires authentication. Check the server token in Settings.")
        case .cancelled:
            return String(localized: "The request was cancelled.")
        default:
            return String(localized: "Could not connect to Dockhand. Check the server connection and try again.")
        }
    }

    private static func urlErrorCode(in error: Error) -> URLError.Code? {
        if let urlError = error as? URLError {
            return urlError.code
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return URLError.Code(rawValue: nsError.code)
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return urlErrorCode(in: underlying)
        }

        return nil
    }

    private static func urlErrorCode(in text: String) -> URLError.Code? {
        let patterns: [(String, URLError.Code)] = [
            ("Code=-1001", .timedOut),
            ("Code=-1009", .notConnectedToInternet),
            ("Code=-1005", .networkConnectionLost),
            ("Code=-1003", .cannotFindHost),
            ("Code=-1006", .dnsLookupFailed),
            ("Code=-1004", .cannotConnectToHost),
            ("Code=-1022", .appTransportSecurityRequiresSecureConnection),
            ("Code=-999", .cancelled),
            ("Code=-1200", .secureConnectionFailed),
            ("Code=-1202", .serverCertificateUntrusted),
            ("timed out", .timedOut),
            ("agotado el tiempo", .timedOut),
            ("Zeitüberschreitung", .timedOut),
            ("requête a expiré", .timedOut)
        ]

        return patterns.first { text.localizedCaseInsensitiveContains($0.0) }?.1
    }

    private static func looksLikeTechnicalTransportError(_ message: String) -> Bool {
        [
            "Client encountered an error",
            "Transport threw an error",
            "NSURLErrorDomain",
            "kCFErrorDomainCFNetwork",
            "URLSessionTask",
            "NSErrorFailingURL",
            "OpenAPIRuntime"
        ].contains { message.localizedCaseInsensitiveContains($0) }
    }

    private static func isTransportFailure(_ error: Error) -> Bool {
        urlErrorCode(in: error) != nil
            || urlErrorCode(in: errorText(error)) != nil
            || looksLikeTechnicalTransportError(errorText(error))
    }

    private static func errorText(_ error: Error) -> String {
        [
            String(describing: error),
            error.localizedDescription,
            (error as NSError).debugDescription
        ].joined(separator: "\n")
    }
}

extension Error {
    var isDockhandCancellation: Bool {
        DockhandUserFacingErrorFormatter.isCancellation(self)
    }

    var dockhandUserFacingMessage: String {
        DockhandUserFacingErrorFormatter.message(for: self)
    }
}
