import Foundation
import ModelCore

/// Model lists for Settings > Model: shells out to `opendive models --json`
/// (the same CLI the brain runs), so every vendor's catalogue — and any new
/// cloud model — shows up in the pickers without an app update.
final class ModelCatalogModel: ObservableObject {
    @Published var vendors: [ModelVendor] = []
    @Published var models: [String] = []
    @Published var loading = false
    @Published var error: String?

    private var loadedVendor = ""

    /// Every vendor the CLI knows, with whether its key is present.
    func loadVendors() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = ModelCatalogModel.run(["models", "--json"])
            let vendors = data.map { ModelCatalog.parseVendors($0) } ?? []
            DispatchQueue.main.async {
                guard let self, !vendors.isEmpty else { return }
                self.vendors = vendors
            }
        }
    }

    /// The model ids one vendor serves (`opendive models --json --vendor`).
    func loadModels(vendor: String) {
        let name = vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if loading && loadedVendor == name { return }
        loadedVendor = name
        loading = true
        error = nil
        models = []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = ModelCatalogModel.run(["models", "--json", "--vendor", name])
            let parsed =
                data.map { ModelCatalog.parseModels($0) }
                ?? ([], "could not run opendive models")
            DispatchQueue.main.async {
                guard let self, self.loadedVendor == name else { return }
                self.loading = false
                self.models = parsed.0
                self.error = parsed.1
            }
        }
    }

    private static func run(_ args: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        process.arguments = args
        process.environment = BrainModel.childEnvironment()
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            AppLog.log("models: could not run \(BrainModel.brainPath): \(error.localizedDescription)")
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}
