import Foundation
import MLX
import TuckCore

/// The naming model as a background app needs it: loaded on first use, freed after `idleTimeout` without a call
/// (the weights take ~3.4 GB; loading them again takes about a second). Concurrent calls share one load, and
/// nothing is freed while a call runs.
public actor ManagedNamingModel: NamingModel {
    public nonisolated let directory: URL
    /// Read when created – a cheap check that the directory holds a usable model, without loading the weights.
    public nonisolated let descriptor: ModelDescriptor
    /// nil: keep the model loaded.
    public private(set) var idleTimeout: Duration?
    public private(set) var loadCount = 0
    private let constrained: Bool
    private let prefillStepSize: Int?
    private var model: MLXNamingModel?
    private var loading: Task<MLXNamingModel, Error>?
    private var inFlight = 0
    private var idleTimer: Task<Void, Never>?
    private var onLoadedChange: (@Sendable (Bool) -> Void)?

    public init(directory: URL, idleTimeout: Duration? = .seconds(300), constrained: Bool = true,
                prefillStepSize: Int? = nil) throws {
        self.directory = directory
        descriptor = try ModelDescriptor.load(modelDirectory: directory)
        self.idleTimeout = idleTimeout
        self.constrained = constrained
        self.prefillStepSize = prefillStepSize
    }

    public var isLoaded: Bool { model != nil }

    /// Called (on the actor) when the weights are loaded (true) or freed (false).
    public func setOnLoadedChange(_ f: (@Sendable (Bool) -> Void)?) {
        onLoadedChange = f
    }

    public func setIdleTimeout(_ t: Duration?) {
        idleTimeout = t
        scheduleUnload()
    }

    public func name(_ input: NamingInput) async throws -> NamingResult {
        inFlight += 1
        idleTimer?.cancel()
        defer {
            inFlight -= 1
            scheduleUnload()
        }
        return try await loaded().name(input)
    }

    /// Loads now (e.g. to check the weights); freed again after the idle timeout.
    public func preload() async throws {
        inFlight += 1
        defer {
            inFlight -= 1
            scheduleUnload()
        }
        _ = try await loaded()
    }

    /// Frees the weights now, unless a call is running.
    public func unload() {
        guard inFlight == 0, loading == nil, model != nil else { return }
        idleTimer?.cancel()
        model = nil
        Memory.clearCache()  // freed buffers go to MLX's cache first; hand them back to the system
        onLoadedChange?(false)
    }

    private func loaded() async throws -> MLXNamingModel {
        if let model { return model }
        if let loading { return try await loading.value }
        let directory = directory, constrained = constrained, step = prefillStepSize
        let task = Task {
            let m = try await MLXNamingModel.load(from: directory, constrained: constrained, prefillStepSize: step)
            try await m.warmUp()
            return m
        }
        loading = task
        do {
            let m = try await task.value
            loading = nil
            if model == nil {
                model = m
                loadCount += 1
                onLoadedChange?(true)
            }
            return model ?? m
        } catch {
            loading = nil
            throw error
        }
    }

    private func scheduleUnload() {
        idleTimer?.cancel()
        idleTimer = nil
        guard let idleTimeout, inFlight == 0, model != nil else { return }
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: idleTimeout)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }
}

/// The process's memory as Activity Monitor shows it (`phys_footprint`).
public enum ProcessMemory {
    public static var footprintBytes: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
