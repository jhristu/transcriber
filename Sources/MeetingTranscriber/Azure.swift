import Foundation
import Security

struct SpeechPhraseList: Codable {
    var enabled = false
    var text = ""

    var hints: [String] {
        guard enabled else { return [] }
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let phrase = line.trimmingCharacters(in: .whitespaces)
            guard !phrase.isEmpty, seen.insert(phrase).inserted else { return nil }
            return phrase
        }
    }
}

enum Credentials {
    static let speech = "azure-speech"
    static let voiceprints = "fluidaudio-campplus-v2-voiceprints"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.meeting-transcriber",
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw keychainError(status) }
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func set(_ value: String, for account: String) throws {
        let match = query(account)
        let data = Data(value.utf8)
        let status = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = match
            item[kSecValueData as String] = data
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw keychainError(added) }
        } else if status != errSecSuccess {
            throw keychainError(status)
        }
    }

    private static func keychainError(_ status: OSStatus) -> MeetingError {
        .message("Couldn’t access the macOS Keychain (\(status)).")
    }
}

enum MeetingHTTP {
    static func session() -> URLSession {
        URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

struct AzureClient {
    let session: URLSession

    init(session: URLSession? = nil) { self.session = session ?? MeetingHTTP.session() }

    private struct Transcription: Decodable {
        let phrases: [Phrase]
    }

    func transcribe(_ file: URL, endpoint: String, key: String, diarize: Bool,
                    phraseHints: [String] = []) async throws -> [Phrase] {
        var url = try Self.azureURL(endpoint, domain: "cognitiveservices.azure.com")
        url.path = "/speechtotext/transcriptions:transcribe"
        url.queryItems = [URLQueryItem(name: "api-version", value: "2025-10-15")]
        let boundary = "MeetingTranscriber-\(UUID().uuidString)"
        var request = URLRequest(url: url.url!, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let payload = file.deletingLastPathComponent().appending(path: "upload-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: payload.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw MeetingError.message("Couldn’t create the temporary Azure upload file.")
        }
        defer { try? FileManager.default.removeItem(at: payload) }
        do {
            let writer = try FileHandle(forWritingTo: payload)
            defer { try? writer.close() }
            var definition: [String: Any] = [
                "enhancedMode": ["enabled": true, "model": "MAI-Transcribe-2.5",
                                 "modelOptions": ["timestamps": "segment"]],
                "diarization": ["enabled": diarize]
            ]
            if !phraseHints.isEmpty {
                definition["phraseList"] = ["phrases": phraseHints]
            }
            try writer.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"definition\"\r\n\r\n".utf8))
            try writer.write(contentsOf: JSONSerialization.data(withJSONObject: definition))
            try writer.write(contentsOf: Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"meeting.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            while let block = try reader.read(upToCount: 1_048_576), !block.isEmpty {
                try writer.write(contentsOf: block)
            }
            try writer.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        }
        let (data, response) = try await session.upload(for: request, fromFile: payload)
        if (response as? HTTPURLResponse)?.statusCode == 400,
           let error = try? JSONDecoder().decode(SpeechError.self, from: data),
           error.error.innerError?.code == "NoLanguageIdentified" {
            return []
        }
        try Self.check(response, service: "Azure Speech")
        let phrases = try JSONDecoder().decode(Transcription.self, from: data).phrases
        if diarize, !phrases.isEmpty, phrases.allSatisfy({ $0.speaker == nil }) {
            throw MeetingError.message("Azure returned a transcript without speaker IDs. Retry transcription before reviewing speakers.")
        }
        return phrases
    }

    private struct SpeechError: Decodable {
        struct Body: Decodable {
            struct Detail: Decodable { let code: String }
            let innerError: Detail?
        }
        let error: Body
    }

    static func azureURL(_ endpoint: String, domain: String) throws -> URLComponents {
        let input = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: input), url.scheme == "https",
              let host = url.host?.lowercased(), host.hasSuffix(".\(domain)"),
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/"
        else { throw MeetingError.message("Enter the HTTPS resource URL ending in .\(domain), without an API path.") }
        return url
    }

    private static func check(_ response: URLResponse, service: String) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw MeetingError.message("\(service) returned an unexpected response.")
        }
        switch status {
        case 200...299: return
        case 401, 403: throw MeetingError.message("\(service) rejected the credentials. Check the resource URL and key in Setup.")
        case 408, 429, 500...599: throw MeetingError.message("\(service) is busy or timed out (HTTP \(status)). Try again; your recording is still available.")
        default: throw MeetingError.message("\(service) returned HTTP \(status). Check the resource and configuration, then retry.")
        }
    }
}
