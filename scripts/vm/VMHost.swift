import AppKit
import Virtualization

@main
@MainActor
final class VMHost: NSObject, VZVirtualMachineDelegate {
    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NFT Player Test VM/nft-player.vbvm")
    private var machine: VZVirtualMachine!
    private var stopping = false

    static func main() throws {
        let id = directory.appendingPathComponent("MachineIdentifier")
        if CommandLine.arguments.dropFirst() == ["init"] {
            try VZMacMachineIdentifier().dataRepresentation.write(to: id, options: .withoutOverwriting)
            return
        }
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let memory: UInt64
        switch CommandLine.arguments[1] {
        case "ios", "all", "artblocks": memory = 16
        case "visionos": memory = 12
        case "macos", "tools", "swift", "setup", "exec", "build", "build-for-testing": memory = 8
        default: exit(2)
        }
        let app = NSApplication.shared
        guard app.setActivationPolicy(.prohibited) || app.activationPolicy() == .prohibited else { exit(1) }
        let host = VMHost()
        try host.boot(memoryGiB: memory)
        withExtendedLifetime(host) { app.run() }
    }

    private func boot(memoryGiB: UInt64) throws {
        let vm = Self.directory
        let platform = VZMacPlatformConfiguration()
        guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: vm.appendingPathComponent("HardwareModel"))),
              model.isSupported,
              let id = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: vm.appendingPathComponent("MachineIdentifier"))),
              let mac = VZMACAddress(string: try String(contentsOf: vm.appendingPathComponent("MAC"), encoding: .utf8))
        else { throw CocoaError(.fileReadCorruptFile) }
        platform.hardwareModel = model
        platform.machineIdentifier = id
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(contentsOf: vm.appendingPathComponent("AuxiliaryStorage"))
        let config = VZVirtualMachineConfiguration()
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = memoryGiB > 8 ? 6 : 4
        config.memorySize = memoryGiB * 1024 * 1024 * 1024
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 2560, heightInPixels: 1600, pixelsPerInch: 220)]
        config.graphicsDevices = [graphics]
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        output.sink = nil
        let sound = VZVirtioSoundDeviceConfiguration()
        sound.streams = [output]
        config.audioDevices = [sound]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.macAddress = mac
        network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]
        config.storageDevices = try ["Disk.img", "BuildData.img"].map { name in
            let image = try VZDiskImageStorageDeviceAttachment(
                url: vm.appendingPathComponent(name), readOnly: false, cachingMode: .cached, synchronizationMode: .fsync
            )
            return VZVirtioBlockDeviceConfiguration(attachment: image)
        }
        try config.validate()
        machine = VZVirtualMachine(configuration: config)
        machine.delegate = self
        machine.start { result in
            if case let .failure(error) = result { Self.fail(error) }
        }
        FileHandle.standardInput.readabilityHandler = { input in
            _ = input.availableData
            input.readabilityHandler = nil
            Task { @MainActor in self.shutdown() }
        }
    }

    private func shutdown() {
        guard !stopping else { return }
        if machine.state == .starting {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.shutdown() }
            return
        }
        stopping = true
        do { try machine.requestStop() } catch { forceStop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { self.forceStop() }
    }

    private func forceStop() {
        machine.stop { error in
            if let error { Self.fail(error) }
            exit(0)
        }
    }

    nonisolated private static func fail(_ error: Error) -> Never {
        FileHandle.standardError.write(Data("VM error: \(error)\n".utf8))
        exit(1)
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) { exit(0) }
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Self.fail(error)
    }
}
