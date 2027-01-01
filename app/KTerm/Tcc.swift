import Foundation

@_silgen_name("kterm_tcc_compile")
private func kterm_tcc_compile(
    _ sourcePath: UnsafePointer<CChar>?,
    _ outputPath: UnsafePointer<CChar>?,
    _ tccDir: UnsafePointer<CChar>?,
    _ message: UnsafeMutablePointer<CChar>?,
    _ messageLen: Int
) -> Int32

enum TccCompiler {
    struct Result {
        let ok: Bool
        let message: String
    }

    static func tccDirectory() -> String? {
        let bundleURL = Bundle.main.bundleURL
        let candidates = [
            bundleURL.appendingPathComponent("tcc").path,
            (Bundle.main.resourceURL ?? bundleURL).appendingPathComponent("tcc").path,
        ]
        let fm = FileManager.default
        for path in candidates {
            if fm.fileExists(atPath: path + "/include")
                && fm.fileExists(atPath: path + "/libtcc1.a")
                && fm.fileExists(atPath: path + "/libc.tbd") {
                return path
            }
        }
        return nil
    }

    static func compile(sourcePath: String, outputPath: String) -> Result {
        guard let tccDir = tccDirectory() else {
            return Result(
                ok: false,
                message: "cc: the compiler files are missing from the app bundle (tcc/include, libtcc1.a, libc.tbd)."
            )
        }
        var buffer = [CChar](repeating: 0, count: 65536)
        let rc: Int32 = sourcePath.withCString { sourceC in
            outputPath.withCString { outputC in
                tccDir.withCString { dirC in
                    buffer.withUnsafeMutableBufferPointer { buf in
                        kterm_tcc_compile(sourceC, outputC, dirC, buf.baseAddress, buf.count)
                    }
                }
            }
        }
        let text = String(cString: buffer)
        return Result(ok: rc == 0, message: text)
    }
}
