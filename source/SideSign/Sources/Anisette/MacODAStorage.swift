//
//  MacODAStorage.swift
//  SideSign
//
//  Atomic file replacement shared by the macOS CoreADI downloader and its persisted state.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum MacODAStorage {
    static func writeAtomic(_ data: Data, to target: URL) throws {
        let fileManager = FileManager.default
        let directory = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let partial = URL(fileURLWithPath: target.path + ".partial")
        if fileManager.fileExists(atPath: partial.path) {
            try? fileManager.removeItem(at: partial)
        }
        try data.write(to: partial, options: [])

        #if canImport(Darwin) || canImport(Glibc)
        let result = partial.withUnsafeFileSystemRepresentation { oldPath in
            target.withUnsafeFileSystemRepresentation { newPath in
                guard let oldPath, let newPath else { return Int32(-1) }
                return rename(oldPath, newPath)
            }
        }
        guard result == 0 else {
            let code = errno
            try? fileManager.removeItem(at: partial)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Atomic replace failed for \(target.lastPathComponent) (errno \(code))"
                ]
            )
        }
        #else
        if fileManager.fileExists(atPath: target.path) {
            try fileManager.removeItem(at: target)
        }
        try fileManager.moveItem(at: partial, to: target)
        #endif
    }
}
