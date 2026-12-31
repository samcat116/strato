import Foundation

/// Installs `script` as the executable `path`.
///
/// Another process writes that file. If this one did, a test that forks while
/// the file is open for writing would make executing it fail with ETXTBSY.
package func installScript(_ script: String, at path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let source = path + ".source"
    try script.write(toFile: source, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: source) }
    let install = try Process.run(
        URL(fileURLWithPath: "/usr/bin/install"), arguments: ["-m", "755", source, path])
    install.waitUntilExit()
    guard install.terminationStatus == 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
    }
}
