import Foundation
import TuckCore

/// Prints what tidying up a folder would do, without touching a file: the number of files per kind (`--names`: each
/// file and its proposed name). Documents are only counted – their names come from the naming model.
func printTidyPlan(_ arguments: [String]) {
    let showNames = arguments.contains("--names")
    guard let path = arguments.first(where: { !$0.hasPrefix("--") }) else { fail("usage: tuck tidy [--names] <dir>") }
    let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    let items: [Tidy.Item]
    do { items = try Tidy.items(in: folder) } catch { fail("cannot read the folder: \(error.localizedDescription)") }
    for kind in FileKind.allCases {
        let files = items.filter { $0.kind == kind }
        guard !files.isEmpty else { continue }
        let stems = files.map { EmbeddedName.stem(for: $0.file) }
        print("\(kind.rawValue): \(files.count) files, \(files.count(where: \.isPreselected)) preselected, "
              + "\(stems.compactMap(\.self).count) with a new name")
        guard showNames else { continue }
        for (item, stem) in zip(files, stems) {
            let new = stem.map { " → \($0).\(item.file.pathExtension.lowercased())" } ?? ""
            print("  \(item.isPreselected ? "[x]" : "[ ]") \(item.file.lastPathComponent)\(new)")
        }
    }
}
