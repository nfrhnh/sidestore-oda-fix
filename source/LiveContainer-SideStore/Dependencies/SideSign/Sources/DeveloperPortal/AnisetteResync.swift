//
//  AnisetteResync.swift
//  SideSign
//
//  Shared handling for Apple's hsc 434 / ec -22421 anisette resync challenge.
//

import Foundation

extension DeveloperPortal {
    func resyncSIM(from data: Data, response: URLResponse) -> String? {
        let statusCode = (response as? HTTPURLResponse)?.safeStatusCode ?? 0
        let parsed = parsePlistOrJSON(data)
        let responseDictionary = (parsed?["Response"] as? [String: any Sendable]) ?? parsed
        let status = responseDictionary?["Status"] as? [String: any Sendable]
        let hsc = intValue(status?["hsc"])
        let ec = intValue(status?["ec"])
        let wantsResync = statusCode == 434
            || hsc == 434
            || ec == -22421
        guard wantsResync else { return nil }
        return extractSIM(from: status, response: response)
    }

    func extractSIM(
        from status: [String: any Sendable]?,
        response: URLResponse?
    ) -> String? {
        if let raw = status?["X-Apple-I-MD-DATA"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let raw = status?["X-Apple-I-MD-DATA"] as? Data, !raw.isEmpty {
            return raw.base64EncodedString()
        }
        if let httpResponse = response as? HTTPURLResponse {
            for (key, value) in httpResponse.allHeaderFields {
                guard let key = key as? String,
                      key.caseInsensitiveCompare("X-Apple-I-MD-DATA") == .orderedSame else {
                    continue
                }
                let string = (value as? String) ?? "\(value)"
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    func intValue(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber { return number.intValue }
        if let integer = raw as? Int { return integer }
        if let string = raw as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    func sendWithResync(
        session apiSession: Session,
        makeRequest: (Session) -> URLRequest
    ) async throws -> (data: Data, response: URLResponse, session: Session) {
        var currentSession = apiSession
        var didResync = false

        while true {
            let request = makeRequest(currentSession)
            let (data, response) = try await self.session.data(for: request)

            let statusCode = (response as? HTTPURLResponse)?.safeStatusCode ?? 0
            if statusCode == HTTPStatusCodes.tooManyRequests {
                return (data, response, currentSession)
            }

            let parsed = parsePlistOrJSON(data)
            let responseDictionary = (parsed?["Response"] as? [String: any Sendable]) ?? parsed
            let status = responseDictionary?["Status"] as? [String: any Sendable]
            let hsc = intValue(status?["hsc"])
            let ec = intValue(status?["ec"])
            let wantsResync = statusCode == HTTPStatusCodes.resyncRequired
                || hsc == 434
                || ec == -22421

            if wantsResync {
                guard !didResync else {
                    throw ServerError.underlyingError(
                        code: -22421,
                        message: "Apple still requires anisette resync (hsc 434) after one retry"
                    )
                }
                guard let sim = extractSIM(from: status, response: response) else {
                    throw ServerError.underlyingError(
                        code: -22421,
                        message: "Apple requires anisette resync (hsc 434) but returned no X-Apple-I-MD-DATA"
                    )
                }
                guard let handler = resyncHandler else {
                    throw ServerError.underlyingError(
                        code: -22421,
                        message: "Apple requires anisette resync (hsc 434), but no resync handler is configured"
                    )
                }
                currentSession.anisetteData = try await handler(sim)
                didResync = true
                continue
            }

            return (data, response, currentSession)
        }
    }
}
