import Compression
import Foundation

enum GzipCodec {
    static func compress(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { input in
            var output: UnsafeMutablePointer<UInt8>?
            var outputLen = 0
            let result = gzip_compress(input.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &outputLen)
            guard result == 0, let output else { throw AppError.zlibFailed(result) }
            defer { gzip_free(output) }
            return Data(bytes: output, count: outputLen)
        }
    }

    static func decompress(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { input in
            var output: UnsafeMutablePointer<UInt8>?
            var outputLen = 0
            let result = gzip_decompress(input.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &outputLen)
            guard result == 0, let output else { throw AppError.zlibFailed(result) }
            defer { gzip_free(output) }
            return Data(bytes: output, count: outputLen)
        }
    }
}

enum Bzip2Codec {
    static func decompress(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { input in
            var output: UnsafeMutablePointer<UInt8>?
            var outputLen = 0
            let result = bzip2_decompress(input.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &outputLen)
            guard result == 0, let output else { throw AppError.zlibFailed(Int32(result)) }
            defer { bzip2_free(output) }
            return Data(bytes: output, count: outputLen)
        }
    }
}

enum ZstdCodec {
    static func decompress(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { input in
            var output: UnsafeMutablePointer<UInt8>?
            var outputLen = 0
            let result = zstd_decompress(input.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &outputLen)
            guard result == 0, let output else { throw AppError.unsupportedArchive("zstd 解压失败：\(result)") }
            defer { zstd_free(output) }
            return Data(bytes: output, count: outputLen)
        }
    }
}

enum XzCodec {
    /// Apple Compression framework 的 LZMA 解的是 xz 容器（fd 37 7a 58 5a 00）。
    static func decompress(_ data: Data) throws -> Data {
        var offset = 0
        let filter = try InputFilter(.decompress, using: .lzma) { length -> Data? in
            guard offset < data.count else { return nil }
            let end = min(offset + length, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
        var output = Data()
        while let chunk = try filter.readData(ofLength: 1 << 20), !chunk.isEmpty {
            output.append(chunk)
        }
        guard !output.isEmpty else { throw AppError.unsupportedArchive("xz 解压失败") }
        return output
    }
}

/// 按魔数（其次后缀）分发解压，deb 的 data.tar.* 和源的 Packages.* 共用。
enum PayloadCodec {
    static func decompress(_ data: Data, name: String) throws -> Data {
        let bytes = [UInt8](data.prefix(6))
        let lower = name.lowercased()
        if bytes.starts(with: [0x1F, 0x8B]) || lower.hasSuffix(".gz") {
            return try GzipCodec.decompress(data)
        }
        if bytes.starts(with: [0x42, 0x5A, 0x68]) || lower.hasSuffix(".bz2") {
            return try Bzip2Codec.decompress(data)
        }
        if bytes.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) || lower.hasSuffix(".xz") || lower.hasSuffix(".lzma") {
            return try XzCodec.decompress(data)
        }
        let isZstdMagic = bytes.starts(with: [0x28, 0xB5, 0x2F, 0xFD])
        let isSkippableFrame = bytes.count >= 4 && (0x50...0x5F).contains(bytes[0])
            && bytes[1] == 0x2A && bytes[2] == 0x4D && bytes[3] == 0x18
        if isZstdMagic || isSkippableFrame || lower.hasSuffix(".zst") {
            return try ZstdCodec.decompress(data)
        }
        return data
    }
}

struct ArEntry {
    let name: String
    let data: Data
}

enum ArArchive {
    static func read(_ data: Data) throws -> [ArEntry] {
        guard data.count >= 8, String(data: data.prefix(8), encoding: .ascii) == "!<arch>\n" else {
            throw AppError.unsupportedArchive("不是 ar/deb 文件")
        }

        var offset = 8
        var entries: [ArEntry] = []
        var stringTable: Data?
        while offset + 60 <= data.count {
            let header = data.subdata(in: offset..<(offset + 60))
            guard let headerString = String(data: header, encoding: .ascii) else { break }
            let rawName = String(headerString.prefix(16)).trimmingCharacters(in: .whitespaces)
            let sizeText = String(headerString.dropFirst(48).prefix(10)).trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText), offset + 60 + size <= data.count else { break }
            var name = rawName
            if name.hasSuffix("/") { name.removeLast() }
            let bodyStart = offset + 60
            var body = data.subdata(in: bodyStart..<(bodyStart + size))
            if name.hasPrefix("#1/"), let nameLength = Int(name.dropFirst(3)), nameLength <= body.count {
                name = String(data: body.prefix(nameLength), encoding: .utf8) ?? name
                body = body.subdata(in: nameLength..<body.count)
            } else if name == "//" {
                stringTable = body
                offset = bodyStart + size + (size % 2)
                continue
            } else if name.hasPrefix("/"), let tableOffset = Int(name.dropFirst()),
                      let stringTable, tableOffset < stringTable.count {
                let tail = stringTable.subdata(in: tableOffset..<stringTable.count)
                let end = tail.firstIndex(of: 0x0A) ?? tail.endIndex
                var resolved = String(data: tail[..<end], encoding: .utf8) ?? name
                if resolved.hasSuffix("/") { resolved.removeLast() }
                name = resolved
            }
            entries.append(ArEntry(name: name, data: body))
            offset = bodyStart + size + (size % 2)
        }
        guard !entries.isEmpty else {
            throw AppError.unsupportedArchive("deb ar 内容为空或损坏")
        }
        return entries
    }

    static func write(entries: [ArEntry]) -> Data {
        var out = Data("!<arch>\n".utf8)
        let timestamp = Int(Date().timeIntervalSince1970)
        for entry in entries {
            let size = entry.data.count
            let name = entry.name.hasSuffix("/") ? entry.name : entry.name + "/"
            let header = field(name, 16) +
                field(String(timestamp), 12) +
                field("0", 6) +
                field("0", 6) +
                field("100644", 8) +
                field(String(size), 10) +
                "`\n"
            out.append(Data(header.utf8))
            out.append(entry.data)
            if size % 2 == 1 { out.append(0x0A) }
        }
        return out
    }

    private static func field(_ value: String, _ width: Int) -> String {
        let truncated = String(value.prefix(width))
        return truncated + String(repeating: " ", count: max(0, width - truncated.count))
    }
}

struct TarEntry {
    var path: String
    var data: Data?
    var mode: Int
    var isDirectory: Bool
}

enum TarArchive {
    static func write(entries: [TarEntry]) -> Data {
        var out = Data()
        for entry in entries {
            out.append(header(for: entry))
            if let body = entry.data {
                out.append(body)
                out.append(Data(repeating: 0, count: padding(for: body.count)))
            }
        }
        out.append(Data(repeating: 0, count: 1024))
        return out
    }

    static func files(from data: Data) -> [(path: String, data: Data)] {
        var offset = 0
        var files: [(String, Data)] = []
        var pendingName: String?
        while offset + 512 <= data.count {
            let block = data.subdata(in: offset..<(offset + 512))
            if block.allSatisfy({ $0 == 0 }) { break }
            let name = ascii(block, 0, 100)
            let prefix = ascii(block, 345, 155)
            var fullName = [prefix, name].filter { !$0.isEmpty }.joined(separator: "/")
            if let pending = pendingName { fullName = pending; pendingName = nil }
            let size = Int(octal(block, 124, 12))
            let typeflag = block[156]
            offset += 512
            if size > 0, offset + size <= data.count {
                let body = data.subdata(in: offset..<(offset + size))
                if typeflag == 76 { // GNU longname 'L'
                    pendingName = String(data: body.prefix { $0 != 0 }, encoding: .utf8)
                } else if typeflag == 120 { // pax 'x'
                    if let text = String(data: body, encoding: .utf8),
                       let range = text.range(of: " path=") {
                        let rest = text[range.upperBound...]
                        pendingName = String(rest.prefix { $0 != "\n" })
                    }
                } else if typeflag != 53 {
                    files.append((fullName, body))
                }
            }
            offset += size + padding(for: size)
        }
        return files
    }

    private static func header(for entry: TarEntry) -> Data {
        var block = Data(repeating: 0, count: 512)
        let normalized = entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        writeString(normalized, into: &block, offset: 0, length: 100)
        writeOctal(entry.mode, into: &block, offset: 100, length: 8)
        writeOctal(0, into: &block, offset: 108, length: 8)
        writeOctal(0, into: &block, offset: 116, length: 8)
        writeOctal(entry.data?.count ?? 0, into: &block, offset: 124, length: 12)
        writeOctal(Int(Date().timeIntervalSince1970), into: &block, offset: 136, length: 12)
        for index in 148..<156 { block[index] = 0x20 }
        block[156] = entry.isDirectory ? 53 : 48
        writeString("ustar", into: &block, offset: 257, length: 6)
        writeString("00", into: &block, offset: 263, length: 2)
        writeString("root", into: &block, offset: 265, length: 32)
        writeString("wheel", into: &block, offset: 297, length: 32)
        let checksum = block.reduce(0) { $0 + Int($1) }
        writeChecksum(checksum, into: &block)
        return block
    }

    private static func padding(for count: Int) -> Int {
        (512 - (count % 512)) % 512
    }

    private static func writeString(_ value: String, into data: inout Data, offset: Int, length: Int) {
        let bytes = Array(value.utf8.prefix(length - 1))
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    private static func writeOctal(_ value: Int, into data: inout Data, offset: Int, length: Int) {
        let text = String(format: "%0*o", length - 1, value)
        let bytes = Array(text.utf8.suffix(length - 1)) + [0]
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    private static func writeChecksum(_ value: Int, into data: inout Data) {
        let text = String(format: "%06o", value)
        let bytes = Array(text.utf8) + [0, 0x20]
        data.replaceSubrange(148..<(148 + bytes.count), with: bytes)
    }

    private static func ascii(_ data: Data, _ offset: Int, _ length: Int) -> String {
        let raw = data.subdata(in: offset..<(offset + length))
        return String(data: raw.prefix { $0 != 0 }, encoding: .utf8) ?? ""
    }

    private static func octal(_ data: Data, _ offset: Int, _ length: Int) -> Int64 {
        let text = ascii(data, offset, length).trimmingCharacters(in: .whitespacesAndNewlines)
        return Int64(text, radix: 8) ?? 0
    }
}

enum DebBuilder {
    static func build(plugins: [PluginFile], baseURL: URL, settings: PackageSettings) throws -> URL {
        guard !plugins.isEmpty else { throw AppError.noPluginsSelected }

        var dataEntries = directoryEntries(settings: settings)
        let installRoot = settings.rootless ? "var/jb/Library/MobileSubstrate/DynamicLibraries" : "Library/MobileSubstrate/DynamicLibraries"
        for plugin in plugins {
            guard !plugin.filterValue.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw AppError.missingFilter(plugin.displayName)
            }
            let sourceURL = baseURL.appendingPathComponent(plugin.relativePath)
            let dylibData = try Data(contentsOf: sourceURL)
            dataEntries.append(TarEntry(path: "\(installRoot)/\(plugin.fileName)", data: dylibData, mode: 0o755, isDirectory: false))
            let plist = plistText(for: plugin)
            dataEntries.append(TarEntry(path: "\(installRoot)/\(plugin.debName).plist", data: Data(plist.utf8), mode: 0o644, isDirectory: false))
        }

        let control = controlText(settings: settings, installedSizeKB: dataEntries.reduce(0) { $0 + ($1.data?.count ?? 0) } / 1024 + 1)
        let controlTar = TarArchive.write(entries: [TarEntry(path: "control", data: Data(control.utf8), mode: 0o644, isDirectory: false)])
        let dataTar = TarArchive.write(entries: dataEntries)
        let deb = ArArchive.write(entries: [
            ArEntry(name: "debian-binary", data: Data("2.0\n".utf8)),
            ArEntry(name: "control.tar.gz", data: try GzipCodec.compress(controlTar)),
            ArEntry(name: "data.tar.gz", data: try GzipCodec.compress(dataTar))
        ])

        let fileName = "\(settings.packageID)_\(settings.version)_\(settings.architecture).deb".sanitizedFileComponent
        let output = baseURL.appendingPathComponent("Builds", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let debURL = output.appendingPathComponent(fileName)
        try deb.write(to: debURL, options: .atomic)
        return debURL
    }

    private static func directoryEntries(settings: PackageSettings) -> [TarEntry] {
        if settings.rootless {
            return ["var", "var/jb", "var/jb/Library", "var/jb/Library/MobileSubstrate", "var/jb/Library/MobileSubstrate/DynamicLibraries"].map {
                TarEntry(path: $0, data: nil, mode: 0o755, isDirectory: true)
            }
        }
        return ["Library", "Library/MobileSubstrate", "Library/MobileSubstrate/DynamicLibraries"].map {
            TarEntry(path: $0, data: nil, mode: 0o755, isDirectory: true)
        }
    }

    private static func plistText(for plugin: PluginFile) -> String {
        switch plugin.filterKind {
        case .bundle:
            return "{ Filter = { Bundles = ( \"\(plugin.filterValue)\" ); }; }\n"
        case .executable:
            return "{ Filter = { Executables = ( \"\(plugin.filterValue)\" ); }; }\n"
        }
    }

    private static func controlText(settings: PackageSettings, installedSizeKB: Int) -> String {
        """
        Package: \(settings.packageID)
        Name: \(settings.name)
        Version: \(settings.version)
        Architecture: \(settings.architecture)
        Depends: firmware (>= 13.0), mobilesubstrate | ellekit
        Maintainer: \(settings.maintainer)
        Author: \(settings.maintainer)
        Section: Tweaks
        Description: Custom on-device dylib bundle built by Dylib Deb Packer.
        Installed-Size: \(installedSizeKB)

        """
    }
}

enum DebExtractor {
    static func extractDylibs(from data: Data) throws -> [ExtractedDylib] {
        let entries = try ArArchive.read(data)
        guard let payload = entries.first(where: {
            $0.name.lowercased().hasPrefix("data.tar")
        }) else {
            let names = entries.map(\.name).joined(separator: ", ")
            throw AppError.unsupportedArchive("deb 里没有 data.tar，成员有：\(names)")
        }

        let tarData = try PayloadCodec.decompress(payload.data, name: payload.name)
        let files = TarArchive.files(from: tarData)
        let plistsByBaseName = Dictionary(
            files
                .filter { $0.path.lowercased().hasSuffix(".plist") }
                .map {
                    (
                        URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent.lowercased(),
                        $0.data
                    )
                },
            uniquingKeysWith: { first, _ in first }
        )
        let dylibs = files
            .filter { $0.path.lowercased().hasSuffix(".dylib") }
            .map { file -> ExtractedDylib in
                let name = URL(fileURLWithPath: file.path).lastPathComponent
                let baseName = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent.lowercased()
                return ExtractedDylib(
                    name: name,
                    data: file.data,
                    filter: plistsByBaseName[baseName].flatMap(InjectionFilterParser.parse),
                    plistData: plistsByBaseName[baseName]
                )
            }
        guard !dylibs.isEmpty else { throw AppError.noDylibsFound }
        return dylibs
    }
}

enum InjectionFilterParser {
    static func parse(_ data: Data) -> InjectionFilter? {
        if let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let root = propertyList as? [String: Any],
           let filter = root["Filter"] as? [String: Any] {
            if let value = firstString(in: filter["Bundles"]) {
                return InjectionFilter(kind: .bundle, value: value)
            }
            if let value = firstString(in: filter["Executables"]) {
                return InjectionFilter(kind: .executable, value: value)
            }
        }

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        if let value = firstOpenStepValue(named: "Bundles", in: text) {
            return InjectionFilter(kind: .bundle, value: value)
        }
        if let value = firstOpenStepValue(named: "Executables", in: text) {
            return InjectionFilter(kind: .executable, value: value)
        }
        return nil
    }

    private static func firstString(in value: Any?) -> String? {
        if let values = value as? [String] {
            return values.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
        if let value = value as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        return nil
    }

    private static func firstOpenStepValue(named key: String, in text: String) -> String? {
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        let pattern = "\\b\(escapedKey)\\s*=\\s*\\(([\\s\\S]*?)\\)"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              let valuesRange = Range(match.range(at: 1), in: text) else {
            return nil
        }

        let values = String(text[valuesRange])
        let quotedPattern = #""([^"]+)""#
        if let quotedExpression = try? NSRegularExpression(pattern: quotedPattern),
           let quotedMatch = quotedExpression.firstMatch(
                in: values,
                range: NSRange(values.startIndex..<values.endIndex, in: values)
           ),
           let valueRange = Range(quotedMatch.range(at: 1), in: values) {
            return String(values[valueRange])
        }

        return values
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace || $0 == "\n" })
            .map(String.init)
            .first(where: { !$0.isEmpty && $0 != "\"\"" })
    }
}
