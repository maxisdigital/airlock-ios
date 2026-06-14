import SwiftUI
import zlib
import AEPCore
import AEPIdentity
import AEPLifecycle
import AEPSignal
import AEPAnalytics
import AEPAssurance
import AEPPlaces
import Airlock

@main
struct AirlockTestHarnessApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        fetchLaunchConfig()
        MobileCore.setLogLevel(.debug)

        // Register SDK extensions
        let extensions: [NSObject.Type] = [
            Identity.self,
            Lifecycle.self,
            Signal.self,
            Analytics.self,
            Assurance.self,
            Places.self,
            Airlock.self
        ]

        MobileCore.registerExtensions(extensions) {
            MobileCore.configureWith(appId: Config.environmentFileId)
            MobileCore.lifecycleStart(additionalContextData: ["testharness": "true"])
            EventLog.shared.add("SDK initialized with \(extensions.count) extensions")
            EventLog.shared.add("Environment: \(Config.environmentFileId)")
        }

        return true
    }

    /// Fetches and prints the raw Launch config JSON to the console.
    private func fetchLaunchConfig() {
        let urlString = "https://assets.adobedtm.com/50eb5deee73b/86fb2e519943/launch-786d5b4f2c5a-development.json"
        guard let url = URL(string: urlString) else { return }
        URLSession.shared.dataTask(with: url) { data, response, error in
            if let error = error {
                print("🚀 [LaunchConfig] Fetch error: \(error)")
                return
            }
            guard let data = data else {
                print("🚀 [LaunchConfig] No data received")
                return
            }
            if let lastModified = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Last-Modified") {
                let httpFormatter = DateFormatter()
                httpFormatter.locale = Locale(identifier: "en_US_POSIX")
                httpFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                let localFormatter = DateFormatter()
                localFormatter.dateStyle = .medium
                localFormatter.timeStyle = .medium
                let display = httpFormatter.date(from: lastModified)
                    .map { localFormatter.string(from: $0) } ?? lastModified
                print("🚀 [LaunchConfig] Last published: \(display)")
            }
            var rulesURL: URL?
            let body: String
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: .prettyPrinted),
               let str = String(data: pretty, encoding: .utf8) {
                body = str
                if let s = obj["rules.url"] as? String { rulesURL = URL(string: s) }
            } else {
                body = String(data: data, encoding: .utf8) ?? "(unreadable)"
            }
            print("🚀 [LaunchConfig] \(urlString)\n\(body)")
            if let rulesURL { self.fetchRulesJson(from: rulesURL) }
        }.resume()
    }

    /// Downloads the rules ZIP and pretty-prints the embedded rules.json.
    private func fetchRulesJson(from zipURL: URL) {
        URLSession.shared.dataTask(with: zipURL) { data, _, error in
            if let error = error {
                print("🚀 [RulesJson] Fetch error: \(error)")
                return
            }
            guard let data = data else {
                print("🚀 [RulesJson] No data received")
                return
            }
            guard let jsonData = Self.extractFile(named: "rules.json", from: data) else {
                print("🚀 [RulesJson] Could not extract rules.json from ZIP")
                return
            }
            let body: String
            if let obj = try? JSONSerialization.jsonObject(with: jsonData),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: .prettyPrinted),
               let str = String(data: pretty, encoding: .utf8) {
                body = str
            } else {
                body = String(data: jsonData, encoding: .utf8) ?? "(unreadable)"
            }
            print("🚀 [RulesJson] \(zipURL)\n\(body)")
        }.resume()
    }

    /// Finds the End of Central Directory record by scanning backwards.
    private static func findEOCD(in data: Data) -> Int? {
        var i = data.count - 22
        while i >= 0 {
            if data[i] == 0x50, data[i+1] == 0x4B,
               data[i+2] == 0x05, data[i+3] == 0x06 { return i }
            i -= 1
        }
        return nil
    }

    /// Reads file entries from the central directory (which always has correct
    /// compressed sizes, unlike local headers when data descriptors are used).
    private static func extractFile(named target: String, from zipData: Data) -> Data? {
        guard zipData.count >= 4, zipData[0] == 0x50, zipData[1] == 0x4B else {
            print("🚀 [RulesJson] Not a valid ZIP")
            return nil
        }
        guard let eocdOffset = findEOCD(in: zipData) else {
            print("🚀 [RulesJson] Could not find end-of-central-directory record")
            return nil
        }

        let cdOffset = Int(zipData.uint32LE(at: eocdOffset + 16))
        var offset = cdOffset

        while offset + 46 <= zipData.count {
            guard zipData[offset] == 0x50, zipData[offset+1] == 0x4B,
                  zipData[offset+2] == 0x01, zipData[offset+3] == 0x02 else { break }

            let method          = zipData.uint16LE(at: offset + 10)
            let compressedSize  = Int(zipData.uint32LE(at: offset + 20))
            let fileNameLen     = Int(zipData.uint16LE(at: offset + 28))
            let extraLen        = Int(zipData.uint16LE(at: offset + 30))
            let commentLen      = Int(zipData.uint16LE(at: offset + 32))
            let localOffset     = Int(zipData.uint32LE(at: offset + 42))

            let fileName = String(bytes: zipData[(offset + 46)..<(offset + 46 + fileNameLen)], encoding: .utf8) ?? "?"

            if fileName == target {
                // Read extra-field length from the local header (can differ from central directory)
                let localFileNameLen = Int(zipData.uint16LE(at: localOffset + 26))
                let localExtraLen    = Int(zipData.uint16LE(at: localOffset + 28))
                let dataStart = localOffset + 30 + localFileNameLen + localExtraLen
                let dataEnd   = dataStart + compressedSize

                guard dataEnd <= zipData.count else {
                    print("🚀 [RulesJson] Data range exceeds ZIP bounds")
                    return nil
                }

                let payload = Data(zipData[dataStart..<dataEnd])
                switch method {
                case 0: return payload
                case 8: return decompressRawDeflate(payload)
                default:
                    print("🚀 [RulesJson] Unsupported compression method: \(method)")
                    return nil
                }
            }

            offset += 46 + fileNameLen + extraLen + commentLen
        }

        print("🚀 [RulesJson] \"\(target)\" not found in ZIP")
        return nil
    }

    /// Inflates raw DEFLATE data (the format used inside ZIP entries).
    private static func decompressRawDeflate(_ input: Data) -> Data? {
        var stream = z_stream()
        // windowBits = -15 selects raw deflate (no zlib wrapper)
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return nil
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 65536
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        input.withUnsafeBytes { ptr in
            guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            var status: Int32 = Z_OK
            repeat {
                buffer.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                }
                output.append(contentsOf: buffer.prefix(chunkSize - Int(stream.avail_out)))
            } while status == Z_OK
        }
        return output.isEmpty ? nil : output
    }

    /// Wipe the AEP SDK's cached configuration and rules so a fresh copy
    /// is downloaded from Adobe Launch on every app launch.
    func clearAdobeCache() {
        let fm = FileManager.default
        let dirs: [FileManager.SearchPathDirectory] = [.cachesDirectory, .libraryDirectory]
        for dir in dirs {
            guard let base = fm.urls(for: dir, in: .userDomainMask).first else { continue }
            // The SDK stores config/rules under "com.adobe.mobile.datastoreV2" and similar
            let adobePrefixes = ["com.adobe", "adobe"]
            if let contents = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
                for url in contents where adobePrefixes.contains(where: { url.lastPathComponent.lowercased().hasPrefix($0) }) {
                    try? fm.removeItem(at: url)
                }
            }
        }
        // Also clear UserDefaults keys the SDK uses
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("com.adobe") || key.hasPrefix("Adobe") {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - ZIP helpers

private extension Data {
    func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }
}
