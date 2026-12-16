import Runtime
import Foundation

/// Only the shipped model: no user-selected external path participates.
enum BundledSmartTurnModel {
    static let fileName = "smart-turn-v3.2-cpu.onnx"

    static var directories: [URL] {
        var directories: [URL] = []
        if let resources = Bundle.main.resourceURL {
            directories.append(resources.appending(path: "Models"))
        }
        directories.append(
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "Models"))
        return directories
    }

    static func locate() -> ModelFileLookup.Outcome {
        ModelFileLookup.locate(fileName: fileName, in: directories)
    }

    static func url() -> URL? {
        if case let .found(url) = locate() { return url }
        return nil
    }
}

struct BundledSmartTurnModelMissing: LocalizedError {
    let searched: [ModelFileLookup.Miss]

    var errorDescription: String? {
        let looked = searched.map { "\($0.path) (\($0.reason))" }.joined(separator: "; ")
        return "The bundled Smart Turn model \(BundledSmartTurnModel.fileName) is missing — looked in "
            + "\(looked). Put it in the repository's Models/ directory and rebuild with scripts/bundle.sh."
    }
}
