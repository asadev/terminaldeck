import Foundation
import TerminalDeckNativeCore

public struct BackendSharedRedactOptions: Sendable {
    public var home: String?
    public var username: String?
    public var extraSecrets: [String]
    public var keepIdentity: Bool
    /// What a hidden value becomes; Deck Memory writes its own visible marker.
    public var marker: String
    public init(home: String? = nil, username: String? = nil, extraSecrets: [String] = [], keepIdentity: Bool = false, marker: String = BackendSharedRedact.redacted) { self.home = home; self.username = username; self.extraSecrets = extraSecrets; self.keepIdentity = keepIdentity; self.marker = marker }
}

public struct BackendSharedRedactionResult: Equatable, Sendable { public let text: String; public let count: Int }

/// main/redact.ts. Structure, known shapes, entropy and identity are applied in
/// the source order. Any environment values must be supplied by the caller.
/// The one secret-hiding rule: memory, tool results, events and logs all use it.
public enum BackendSharedRedact {
    public static let redacted = "[redacted]"
    public static let userPlaceholder = "<user>"
    public static let withheld = "[withheld]"
    private static let secretHeaders = "authorization|proxy-authorization|www-authenticate|x-api-key|api-key|apikey|x-auth-token|x-access-token|cookie|set-cookie|x-csrf-token"
    private static let secretKey = #"[A-Za-z0-9_.\[\]-]*(?:token|secret|passwd|password|pwd|api[_-]?key|access[_-]?key|apikey|credential|auth(?!or)|bearer|private[_-]?key|client[_-]?secret|signature|session[_-]?key)[A-Za-z0-9_.\[\]-]*"#
    /// The same name inside a longer text, at most 64 characters on each side of the word: without an end, one long
    /// string with dashes or dots was read again from every dash.
    private static let secretName = secretKey.replacingOccurrences(of: #"\[\]-]*"#, with: #"\[\]-]{0,64}"#)
    /// A value already hidden by either marker is left as it is.
    private static let hiddenAlready = [redacted, DeckMemoryRedaction.marker].map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    /// Never a secret, so left readable: the shell's current folder, a count of tokens, and a word of code as the value.
    private static let shellFolder = #"(?!(?-i:(?:OLD)?PWD=/(?:Users|home)/))"#
    private static let tokenCount = #"(?![A-Za-z0-9_.-]{0,64}tokens\s*[:=]\s*[0-9]{1,7}(?![^\s,;)}\]"']))"#
    private static let codeWord = #"(?!(?:await|true|false|nil|null|undefined)(?![^\s,;)}\]"']))"#
    /// One ordinary word after "basic" or "token" ("basic authentication"); a key has digits, signs or mixed capitals.
    private static let plainWord = #"(?!(?-i:[A-Z]?[a-z]{7,18})[.]?(?![A-Za-z0-9._~+/=-]))"#
    /// `ordinaryToo`: the rule also matches ordinary words ("basic information", an example header, a "Password" label), so
    /// `containsKnownSecret` counts it only when the value it found looks like a key.
    private struct Rule { let regex: NSRegularExpression; var ordinaryToo = false; let replacement: ([String], String) -> String }
    private static func compile(_ pattern: String, insensitive: Bool = false) -> NSRegularExpression {
        // The expressions are fixed source grammar; a port error must never
        // silently turn a redaction layer off.
        guard let regex = try? NSRegularExpression(pattern: BackendSharedText.javascriptPattern(pattern), options: insensitive ? [.caseInsensitive] : []) else { preconditionFailure("Invalid compiled redaction rule") }
        return regex
    }
    private static func apply(_ text: String, _ regex: NSRegularExpression, replacement: ([String]) -> String) -> BackendSharedRedactionResult {
        let ns = text as NSString, matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let groups = (0..<match.numberOfRanges).map { index -> String in let range = match.range(at: index); return range.location == NSNotFound ? "" : ns.substring(with: range) }
            result.replaceCharacters(in: match.range, with: replacement(groups))
        }
        return .init(text: result as String, count: matches.count)
    }
    /// ICU's $ also accepts a final line separator; `toEnd` asks for the end of the actual input (BackendSharedText.matches).
    private static func found(_ regex: NSRegularExpression, in text: String, toEnd: Bool = false) -> Bool {
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) else { return false }
        return !toEnd || NSMaxRange(match.range) == text.utf16.count
    }
    /// True when a match of `regex` has a value (what stands after its last group) that looks like a key.
    private static func foundKey(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).contains { match in
            let ends = (1..<match.numberOfRanges).map { match.range(at: $0) }.filter { $0.location != NSNotFound }.map { NSMaxRange($0) }
            let start = ends.max() ?? match.range.location
            return keyShape.firstMatch(in: text, range: NSRange(location: start, length: NSMaxRange(match.range) - start)) != nil
        }
    }
    // Every fixed expression is compiled once and shared: diagnostics run each
    // log line through all of them. NSRegularExpression is immutable.
    nonisolated(unsafe) private static let structural: [Rule] = [
        .init(regex: compile(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#), replacement: { _, marker in "-----BEGIN PRIVATE KEY-----" + marker + "-----END PRIVATE KEY-----" }),
        .init(regex: compile(#"-----BEGIN (?:OPENSSH|PGP|RSA|EC|DSA) [A-Z ]*-----[\s\S]*?-----END [A-Z ]*-----"#), replacement: { _, marker in "-----BEGIN KEY-----" + marker + "-----END KEY-----" }),
        .init(regex: compile(#"\b([a-z][a-z0-9+.-]{0,64}://)[^/\s:@]+:[^/\s@]+@"#, insensitive: true), replacement: { $0[1] + $1 + "@" }),
        .init(regex: compile(#"("(?:\#(secretHeaders))"\s*:\s*)"[^"]*""#, insensitive: true), ordinaryToo: true, replacement: { $0[1] + "\"" + $1 + "\"" }),
        .init(regex: compile(#"\b((?:\#(secretHeaders))\s*:\s*)[^\r\n"']+"#, insensitive: true), ordinaryToo: true, replacement: { $0[1] + $1 }),
        .init(regex: compile(#"\b(\#(secretName))("?\s*[:=]\s*)(["'])(?:\\.|(?!\3)[^\\])*\3"#, insensitive: true), ordinaryToo: true, replacement: { $0[1] + $0[2] + $0[3] + $1 + $0[3] }),
        .init(regex: compile(#"\b\#(shellFolder)\#(tokenCount)(\#(secretName))(\s*[:=]\s*)(?!\#(hiddenAlready))\#(codeWord)([^\s,;)}\]"']+)"#, insensitive: true), replacement: { $0[1] + $0[2] + $1 }),
        .init(regex: compile(#"\b(Bearer|Basic|Token|ApiKey)\s+\#(plainWord)[A-Za-z0-9._~+/=-]{8,}"#, insensitive: true), ordinaryToo: true, replacement: { $0[1] + " " + $1 }),
        .init(regex: compile(#"\b(USER|USERNAME|LOGNAME)(\s*[:=]\s*)([A-Za-z0-9._-]+)"#), replacement: { groups, _ in groups[1] + groups[2] + userPlaceholder }),
        // Deck Memory's pair rule: also names written with a space ("api key: …"); the value must hold a digit.
        .init(regex: compile(#"\b\#(shellFolder)(password|passwd|pwd|secret|api[_\- ]?key|access[_\- ]?token|auth[_\- ]?token|token)\b(\s*[:=]\s*["']?)(?=[^\s"',;]*\d)[^\s"',;]{6,}"#, insensitive: true), replacement: { $0[1] + $0[2] + $1 }),
    ]
    /// Passwords and keys as people write them in commands, links and notes. Only for what `redactWithCount` hides:
    /// `containsKnownSecret` (which files travel) does not ask these. Each names its place exactly, so ordinary words,
    /// file names, ports, paths and `$NAMES` stay readable.
    private static let notHidden = #"(?!\#(hiddenAlready))"#
    /// Not a value: a `$NAME`, a `<placeholder>`, a path, another flag.
    private static let written = notHidden + #"(?![-$<{%/~.\[(])"#
    private static let fileName = #"(?![^\s"']*\.(?:txt|json|pem|key|env|ya?ml|pub|crt|toml)(?![A-Za-z0-9]))"#
    /// Words of a sentence about a password, never a list of pass words.
    private static let sentence = #"(?:the|a|an|to|is|are|be|at|of|in|on|or|and|for|from|with|your|my|you|it|its|not|no|must|should|same|see|use|if|when|least|required|field|optional|none|needed|changed|wrong|missing|here|empty)"#
    nonisolated(unsafe) private static let spoken: [Rule] = [
        // curl -u name:password
        .init(regex: compile(#"\b((?:curl|wget|http)\b[^\r\n;|]{0,400}?\s(?:-u|--user|--proxy-user|-U)[ =]{0,4}["']?[^\s:"'/]{1,128}:)\#(written)[^\s"']+"#), replacement: { $0[1] + $1 }),
        // mysql -pPassword (joined; "-p name" asks for it, and 8080:80 is a pair of ports)
        .init(regex: compile(#"\b((?:mysql|mysqldump|mysqladmin|mariadb|mariadb-dump)\b[^\r\n;|]{0,400}?\s-p)(?![0-9.:]*:[0-9]+)\#(written)(["']?)[^\s"'=]+\2"#), replacement: { $0[1] + $1 }),
        // docker login -p password, sshpass -p password
        .init(regex: compile(#"\b((?:(?:docker|podman|nerdctl|buildah|skopeo|registry)[ \t]+login\b[^\r\n;|]{0,400}?\s-p|sshpass[ \t]+-p)[ =]{0,4})\#(written)(["']?)[^\s"']+\2"#), replacement: { $0[1] + $1 }),
        // --password value: quoted, or with a digit, a sign or mixed capitals, or the last word of the command
        .init(regex: compile(#"(?<![A-Za-z0-9_-])(--?(?:[a-z0-9]+[-_]){0,4}(?:password|passwd|passphrase|pwd|token|secret|api[-_]?key|access[-_]?key|secret[-_]?key)[ \t]+)\#(written)\#(fileName)(?:"[^"\r\n]+"|'[^'\r\n]+'|(?!\#(sentence)(?![A-Za-z0-9])|(?:flag|option|argument|value|parameter|prompt|stdin|instead|too)(?![A-Za-z0-9]))(?:(?=[^\s"'`|;&<>()]*(?:[0-9!@#$%^&*+=?]|(?-i:[a-z][A-Z])))[^\s"'`|;&<>()]+|[^\s"'`|;&<>(),.]+(?=[ \t]*(?:$|[\r\n|;&]|[ \t]-))))"#, insensitive: true), replacement: { $0[1] + $1 }),
        // "password": 12345 and "password": abc123 (no quotes around the value)
        .init(regex: compile(#"("[A-Za-z0-9_.-]{0,64}(?:password|passwd|pwd|passcode|secret|api[_-]?key)"[ \t]*:[ \t]*)(?=[^\s,}\]"'()]*[0-9])\#(written)[^\s,}\]"'()]+"#, insensitive: true), replacement: { $0[1] + "\"" + $1 + "\"" }),
        // name:pass/word@host in a link (a port before a path is no password)
        .init(regex: compile(#"(://)(?!\[)[^/\s:@"'<>]{1,256}:(?![0-9]{1,5}/)[^\s@/"'<>]{0,256}/[^\s@"'<>]{0,256}@(?=[A-Za-z0-9\[])"#), replacement: { $0[1] + $1 + "@" }),
        // "Password: correct horse battery staple" on a line of its own: every word, not only the first
        .init(regex: compile(#"((?:^|[\r\n])[ \t>*-]{0,8}(?:[A-Za-z0-9_.-]{1,24}[ \t]+){0,2}(?:password|passphrase|passwd|pwd)[ \t]*[:=][ \t]*)\#(written)(?:(?!\#(sentence)(?![A-Za-z0-9]))[^\s"',;(){}<>\[\]]+[ \t]+){1,23}(?!\#(sentence)(?![A-Za-z0-9]))[^\s"',;(){}<>\[\].]+(?=[ \t]*(?:$|[\r\n]))"#, insensitive: true), replacement: { $0[1] + $1 }),
    ]
    private static let tokenPatterns = [
        #"\bsk-ant-[A-Za-z0-9_-]{10,}"#, #"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{16,}"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}"#, #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bglpat-[A-Za-z0-9_-]{16,}"#, #"\bxox[abprse]-[A-Za-z0-9-]{10,}"#, #"\bxapp-[0-9]-[A-Za-z0-9-]{10,}"#,
        #"https://hooks\.slack\.com/services/[A-Za-z0-9/]+"#, #"\b(?:AKIA|ASIA|AGPA|AIDA|AROA)[0-9A-Z]{16}\b"#,
        #"\bAIza[A-Za-z0-9_-]{30,}"#, #"\bya29\.[A-Za-z0-9_-]{10,}"#, #"\b[sprk]k_(?:live|test)_[A-Za-z0-9]{10,}"#,
        #"\bnpm_[A-Za-z0-9]{30,}"#, #"\bdop_v1_[a-f0-9]{40,}"#, #"\bhf_[A-Za-z0-9]{20,}"#, #"\bsbp_[a-f0-9]{20,}"#,
        #"\bshp(?:at|ca|pa|ss)_[a-f0-9]{20,}"#, #"\bSG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}"#,
    ]
    nonisolated(unsafe) private static let tokens = tokenPatterns.map { compile($0) }
    /// A key inside a value: 12 or more characters in a row with a letter and a digit, or 20 or more letters in a row.
    nonisolated(unsafe) private static let keyShape = compile(#"(?=[0-9_~+=-]{0,64}[A-Za-z])(?=[A-Za-z_~+=-]{0,64}[0-9])[A-Za-z0-9_~+=-]{12}|[A-Za-z]{20}"#)
    /// A quoted password or key too short for `keyShape` ("password": "…"): one unbroken value with a letter and a digit.
    nonisolated(unsafe) private static let shortSecret = compile(#"(?:password|passwd|pwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token)"?\s*[:=]\s*(["'])(?!/|<|\{|\$\{)(?=[^\s"']*\d)(?=[^\s"']*[A-Za-z])[^\s"']{6,}\1"#, insensitive: true)
    nonisolated(unsafe) private static let sweep = compile(#"[A-Za-z0-9+=_-]{32,}"#)
    nonisolated(unsafe) private static let usersPath = compile(#"(/Users/|/home/)[A-Za-z0-9._-]+"#)
    nonisolated(unsafe) private static let windowsUsers = compile(#"([A-Za-z]:\\Users\\)[A-Za-z0-9._-]+"#, insensitive: true)
    nonisolated(unsafe) private static let uuid = compile(#"(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#)
    nonisolated(unsafe) private static let digit = compile("[0-9]")
    nonisolated(unsafe) private static let letter = compile("[A-Za-z]")
    nonisolated(unsafe) private static let whitespace = compile(#"\s"#)
    nonisolated(unsafe) private static let wholeSecretKey = compile("(?i)^" + secretKey + "$")
    nonisolated(unsafe) private static let withheldKey = compile(#"^key$|token|secret|password|passwd|api[-_]?key|credential|cookie|authorization|bearer|private"#, insensitive: true)
    /// Every fixed expression above, the same objects on every call.
    static var compiledRules: [NSRegularExpression] {
        spoken.map(\.regex) + structural.map(\.regex) + tokens + [keyShape, shortSecret, sweep, usersPath, windowsUsers, uuid, digit, letter, whitespace, wholeSecretKey, withheldKey]
    }
    public static func entropy(_ value: String) -> Double {
        guard !value.isEmpty else { return 0 }
        var counts: [Unicode.Scalar: Int] = [:]
        for scalar in value.unicodeScalars { counts[scalar, default: 0] += 1 }
        let length = Double(value.utf16.count)
        return counts.values.reduce(0) { bits, count in let p = Double(count) / length; return bits - p * log2(p) }
    }
    public static func looksSecret(_ candidate: String) -> Bool {
        guard candidate.utf16.count >= 32, !found(uuid, in: candidate, toEnd: true),
              found(digit, in: candidate), found(letter, in: candidate) else { return false }
        // Three or more dashes: a file name, a slug or an id made of words, unless its letters are thrown together.
        if candidate.filter({ $0 == "-" || $0 == "_" }).count > 2, !thrownTogether(candidate) { return false }
        return entropy(candidate) >= 3
    }
    /// A random key in the link-safe alphabet changes between small letters, capitals and digits at more than every second
    /// character; words, camelCase names, dates and hexadecimal ids do not (or lack one of the three).
    private static func thrownTogether(_ candidate: String) -> Bool {
        var kinds: [Int] = []
        for scalar in candidate.unicodeScalars {
            switch scalar { case "a"..."z": kinds.append(0); case "A"..."Z": kinds.append(1); case "0"..."9": kinds.append(2); default: break }
        }
        guard Set(kinds).count == 3 else { return false }
        return Double(zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count) >= 0.47 * Double(kinds.count - 1)
    }
    public static func foldIdentity(_ text: String, home: String, username: String) -> BackendSharedRedactionResult {
        var output = text, count = 0
        func take(_ result: BackendSharedRedactionResult) { output = result.text; count += result.count }
        if !home.isEmpty { take(apply(output, compile(NSRegularExpression.escapedPattern(for: home)), replacement: { _ in "~" })) }
        take(apply(output, usersPath, replacement: { $0[1] + userPlaceholder }))
        take(apply(output, windowsUsers, replacement: { $0[1] + userPlaceholder }))
        if username.utf16.count >= 2 {
            // JS permits the source's variable-length lookbehind; ICU does not.
            // Check its two boundary alternatives over literal username matches.
            let ns = output as NSString, result = NSMutableString(string: output)
            let regex = try! NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: username))
            for match in regex.matches(in: output, range: NSRange(location: 0, length: ns.length)).reversed() {
                let start = match.range.location, end = NSMaxRange(match.range)
                let before = start == 0 ? "" : ns.substring(with: NSRange(location: start - 1, length: 1))
                let after = end == ns.length ? "" : ns.substring(with: NSRange(location: end, length: 1))
                let whitespaceBefore = found(whitespace, in: before)
                let whitespaceAfter = found(whitespace, in: after)
                let left = start == 0 || whitespaceBefore || ["/", "\\", ":", "~", "@"].contains(before)
                let right = ["/", "\\", "@"].contains(after)
                let second = ["/", "\\", "~", "@"].contains(before) && (end == ns.length || whitespaceAfter || ["/", "\\", "@", "'", "\""].contains(after))
                if left && right || second { result.replaceCharacters(in: match.range, with: userPlaceholder); count += 1 }
            }
            output = result as String
        }
        return .init(text: output, count: count)
    }
    public static func secretsFromEnv(_ environment: [String: String]) -> [String] {
        environment.filter { name, value in value.utf16.count >= 8 && value.utf16.count <= 4096 && isSecretKey(name) }.map(\.value)
    }
    public static func secretEnvNames(_ environment: [String: String]) -> [String] { environment.keys.filter(isSecretKey).sorted() }
    public static func isSecretKey(_ key: String) -> Bool { found(wholeSecretKey, in: key, toEnd: true) }
    public static func redactWithCount(_ text: String, options: BackendSharedRedactOptions = .init()) -> BackendSharedRedactionResult {
        if text.isEmpty { return .init(text: text, count: 0) }
        let home = options.home ?? NSHomeDirectory(), username = options.username ?? home.components(separatedBy: CharacterSet(charactersIn: "/\\")).last(where: { !$0.isEmpty }) ?? ""
        var output = text, count = 0
        func take(_ result: BackendSharedRedactionResult) { output = result.text; count += result.count }
        let marker = options.marker
        for literal in options.extraSecrets.filter({ $0.utf16.count >= 6 }).sorted(by: { $0.utf16.count > $1.utf16.count }) {
            take(apply(output, compile(NSRegularExpression.escapedPattern(for: literal)), replacement: { _ in marker }))
        }
        for rule in spoken { take(apply(output, rule.regex, replacement: { rule.replacement($0, marker) })) }
        for rule in structural { take(apply(output, rule.regex, replacement: { rule.replacement($0, marker) })) }
        for regex in tokens { take(apply(output, regex, replacement: { _ in marker })) }
        // apply counts all matches; the source counts only redacted candidates.
        var swept = 0
        output = apply(output, sweep, replacement: { groups in
            guard looksSecret(groups[0]) else { return groups[0] }
            swept += 1; return marker
        }).text
        count += swept
        if !options.keepIdentity { take(foldIdentity(output, home: home, username: username)) }
        return .init(text: output, count: count)
    }
    public static func redact(_ text: String, options: BackendSharedRedactOptions = .init()) -> String { redactWithCount(text, options: options).text }
    /// Lane L3 slice 2 (artifacts that travel): true when `text` holds a secret of a shape this rule knows (key blocks,
    /// sign-ins inside links, the pair rule, every token shape; secret headers, quoted secret values and bearer values
    /// only when the value looks like a key or a short password, because ordinary prose and labels match those names too).
    /// Read only, nothing is replaced. Left out: the user-name rule (not a secret), the bare `name = value` rule (it
    /// matches ordinary code in a page, such as `token = read()`) and the high-randomness sweep (it matches pictures
    /// written into a page). A file it answers true for stays on its Mac.
    public static func containsKnownSecret(_ text: String) -> Bool {
        if text.isEmpty { return false }
        let skipped = ["USER|USERNAME|LOGNAME", "(?!" + hiddenAlready + ")"]
        for rule in structural where !skipped.contains(where: { rule.regex.pattern.contains($0) }) {
            if rule.ordinaryToo ? foundKey(rule.regex, in: text) : found(rule.regex, in: text) { return true }
        }
        return found(shortSecret, in: text) || tokens.contains { found($0, in: text) }
    }
    public static func redactLines(_ lines: [String], options: BackendSharedRedactOptions = .init()) -> [String] { lines.map { redact($0, options: options) } }
    public static func redactValue(_ value: NativeRPCValue, options: BackendSharedRedactOptions = .init()) -> NativeRPCValue {
        switch value {
        case .string(let text): return .string(redact(text, options: options))
        case .array(let values): return .array(values.map { redactValue($0, options: options) })
        case .object(let fields): return .object(fields.map { .init($0.key, isSecretKey($0.key) ? .string(options.marker) : redactValue($0.value, options: options)) })
        default: return value
        }
    }
    /// Tool results (accounts, MCP drafts): a text value under a secret-sounding
    /// field name is withheld whole; everything else is kept as it is.
    public static func withoutSecrets(_ value: NativeRPCValue, depth: Int = 0) -> NativeRPCValue {
        guard depth <= 8 else { return value }
        switch value {
        case .array(let values): return .array(values.map { withoutSecrets($0, depth: depth + 1) })
        case .object(let fields): return .object(fields.map { field in
            .init(field.key, field.value.string != nil && found(withheldKey, in: field.key) ? .string(withheld) : withoutSecrets(field.value, depth: depth + 1))
        })
        default: return value
        }
    }
    /// Foundation support for diagnostics assembled outside the RPC value tree.
    /// Track only the current walk, so two references to one object both survive.
    public static func redactFoundation(_ value: Any, options: BackendSharedRedactOptions = .init()) -> Any {
        var seen = Set<ObjectIdentifier>()
        func walk(_ value: Any) -> Any {
            if let text = value as? String { return redact(text, options: options) }
            if let dictionary = value as? NSDictionary {
                let id = ObjectIdentifier(dictionary)
                if seen.contains(id) { return "[circular]" }
                seen.insert(id); defer { seen.remove(id) }
                var output: [String: Any] = [:]
                for rawKey in dictionary.allKeys {
                    guard let key = rawKey as? String, let item = dictionary.object(forKey: rawKey) else { continue }
                    output[key] = isSecretKey(key) ? options.marker : walk(item)
                }
                return output
            }
            if let array = value as? NSArray {
                let id = ObjectIdentifier(array)
                if seen.contains(id) { return "[circular]" }
                seen.insert(id); defer { seen.remove(id) }
                return array.map { walk($0) }
            }
            return value
        }
        return walk(value)
    }
}
