import Foundation
import JarvisCore
import Security

/// For people who already use NVIDIA's models in the OpenCode command line tool: takes the key from there, and
/// only when they press the button for it.
enum OpenCode {
    static var isInstalled: Bool { !candidates.isEmpty }

    nonisolated private static var candidates: [URL] {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin/opencode", "/usr/local/bin/opencode", home + "/.opencode/bin/opencode", home + "/.local/bin/opencode", home + "/.bun/bin/opencode"]
            .filter(FileManager.default.isExecutableFile).map { URL(filePath: $0).resolvingSymlinksInPath() }
    }

    /// Whether it's signed by the makers of OpenCode. A program that Jarvis starts may use Jarvis's permissions
    /// for the screen and the keyboard, so nothing else that goes by that name is started.
    nonisolated private static func isGenuine(_ tool: URL) -> Bool {
        var code: SecStaticCode?, makers: SecRequirement?
        SecStaticCodeCreateWithPath(tool as CFURL, [], &code)
        SecRequirementCreateWithString(#"anchor apple generic and certificate leaf[subject.OU] = "5NZ4Q7NXJ4""# as CFString, [], &makers)
        guard let code, let makers else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), makers) == errSecSuccess
    }

    /// The NVIDIA keys it holds. The export contains those of other providers too; they are dropped here.
    @concurrent static func nvidiaKeys() async throws -> [String] {
        guard let tool = candidates.first(where: isGenuine) else {
            throw InputError(errorDescription: "OpenCode'un imzasını doğrulayamadım. Anahtarı oradan kopyalayıp buraya yapıştır.")
        }
        let process = Process(), output = Pipe()
        process.executableURL = tool
        process.arguments = ["auth", "export", "--standalone"]
        // It has no use for the keys of a developer who started us from a terminal.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasSuffix("_API_KEY") }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let start = data.firstIndex(where: { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }) else { return [] }
        var keys: [String] = []
        for key in strings(in: try JSON(parsing: Data(data[start...]))) where key.hasPrefix("nvapi-") && !keys.contains(key) { keys.append(key) }
        return keys
    }

    nonisolated private static func strings(in value: JSON) -> [String] {
        switch value {
        case .string(let text): [text]
        case .array(let items): items.flatMap(strings)
        case .object(let members): members.flatMap { strings(in: $0.value) }
        default: []
        }
    }
}
