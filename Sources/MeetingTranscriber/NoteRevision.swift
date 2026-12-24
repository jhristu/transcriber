import Foundation

/// Keep the source alongside the recoverable draft so untouched Markdown survives review.
struct NoteRevision: Codable {
    let url: URL
    let source: String

    private var newline: String { source.contains("\r\n") ? "\r\n" : "\n" }
    private var lines: [String] { source.components(separatedBy: newline) }

    private func section(_ name: String, in lines: [String]) throws -> Range<Int> {
        let headings = lines.indices.filter { lines[$0] == "## \(name)" }
        guard headings.count == 1, let start = headings.first else {
            throw MeetingError.message("Choose a meeting note with one “\(name)” section.")
        }
        let end = lines[(start + 1)...].firstIndex { $0.hasPrefix("#") } ?? lines.endIndex
        var body = (start + 1)..<end
        while body.first.map({ lines[$0].isEmpty }) == true { body = body.dropFirst() }
        while body.last.map({ lines[$0].isEmpty }) == true { body = body.dropLast() }
        return body
    }

    private func decoded(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\([\\`*_{}\[\]<>#+!|~&])"#,
                                  with: "$1", options: .regularExpression)
    }

    private struct Entry {
        let line: Int
        let prefix: String
        let name: String
        let suffix: String
        let milliseconds: Int
        var text: String
    }

    private func entries(in lines: [String]) throws -> [Entry] {
        let names = try lines[section("Speakers", in: lines)].filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)) }.sorted { $0.count > $1.count }
        var entries = [Entry]()
        let transcript = try section("Transcript", in: lines)
        for index in transcript where !lines[index].isEmpty {
            let line = lines[index]
            guard let stamp = line.range(of: #"^\\?\[(?:[0-9]{1,6}:)?[0-9]{2}:[0-5][0-9]\\?\] "#,
                                         options: .regularExpression) else {
                guard !entries.isEmpty, index > transcript.lowerBound, !lines[index - 1].isEmpty else {
                    throw MeetingError.message("The transcript contains a paragraph without a meeting timestamp.")
                }
                entries[entries.count - 1].text += "\n" + decoded(line)
                continue
            }
            let tail = line[stamp.upperBound...]
            let fallback = tail.range(of: ": ").map { String(tail[..<$0.lowerBound]) }
            guard let name = names.first(where: { tail.hasPrefix($0 + ": ") }) ?? fallback, !name.isEmpty else {
                throw MeetingError.message("A transcript line is missing its speaker label.")
            }
            let seconds = line[stamp].split { !$0.isNumber }.reduce(0) { $0 * 60 + (Int($1) ?? 0) }
            let suffix = String(tail.dropFirst(name.count))
            entries.append(Entry(line: index, prefix: String(line[stamp]), name: decoded(name),
                                 suffix: suffix, milliseconds: seconds * 1000, text: decoded(String(suffix.dropFirst(2)))))
        }
        guard !entries.isEmpty else { throw MeetingError.message("This note has no timestamped transcript to review.") }
        return entries
    }

    func draft() throws -> Draft {
        let lines = self.lines
        var meeting = Draft(id: UUID(), started: Date(), tracks: [.meeting])
        meeting.revision = self
        meeting.title = decoded(lines.first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
            ?? url.deletingPathExtension().lastPathComponent)
        let summary = try lines[section("Summary", in: lines)].joined(separator: "\n")
        meeting.summary = summary == "_No summary added._" ? "" : decoded(summary)
        meeting.actions = try lines[section("Action items", in: lines)].filter { $0 != "_No action items added._" }
            .map { decoded($0.replacingOccurrences(of: #"^- \[[ xX]\] "#, with: "", options: .regularExpression)) }
            .joined(separator: "\n")
        var ids = [String: Int]()
        for entry in try entries(in: lines) {
            let id = ids[entry.name] ?? ids.count + 1
            ids[entry.name] = id
            meeting.labels["speaker-\(id)"] = entry.name
            meeting.results[.meeting, default: []].append(Phrase(text: entry.text,
                offsetMilliseconds: entry.milliseconds, durationMilliseconds: 0, speaker: id))
        }
        return meeting
    }

    func save(_ meeting: Draft) throws {
        var lines = self.lines
        let original = try draft()
        if original.labels != meeting.labels {
            var seen = Set<String>()
            var names = [String]()
            for (entry, phrase) in zip(try entries(in: lines), original.results[.meeting] ?? []) {
                guard let id = phrase.speaker else { continue }
                let name = meeting.labels["speaker-\(id)"] ?? "Speaker \(id)"
                if seen.insert(name).inserted { names.append("- " + Draft.escape(name)) }
                if name != entry.name { lines[entry.line] = entry.prefix + Draft.escape(name) + entry.suffix }
            }
            lines.replaceSubrange(try section("Speakers", in: lines), with: names)
        }
        if original.summary != meeting.summary {
            lines.replaceSubrange(try section("Summary", in: lines),
                                  with: [meeting.summary.isEmpty ? "_No summary added._" : Draft.escape(meeting.summary)
                                    .replacingOccurrences(of: "\n", with: newline)])
        }
        if original.actions != meeting.actions {
            let actions = meeting.actions.split(whereSeparator: \.isNewline).map { "- [ ] " + Draft.escape(String($0)) }
            lines.replaceSubrange(try section("Action items", in: lines),
                                  with: actions.isEmpty ? ["_No action items added._"] : actions)
        }
        let updated = Data(lines.joined(separator: newline).utf8)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { file in
            do {
                let current = try Data(contentsOf: file)
                guard current != updated else { return }
                guard current == Data(source.utf8) else {
                    throw MeetingError.message("This note changed outside Meeting Transcriber. Discard this draft and reopen the note to review the latest version.")
                }
                try updated.write(to: file, options: .atomic)
            } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError { throw error }
    }
}
