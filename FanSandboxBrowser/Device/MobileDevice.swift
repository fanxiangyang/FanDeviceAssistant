import Foundation

/// macOS 自带 MobileDevice 的动态接口。仅在需要时解析符号，系统接口缺失时向界面返回错误。
nonisolated struct MobileDevice {
    typealias Handle = UnsafeMutableRawPointer
    typealias Action = @convention(c) (Handle) -> Int32
    typealias Output = UnsafeMutablePointer<Handle?>

    // 句柄只供线程安全的 dlsym 读取，保留到进程结束，不跨任务关闭或改写。
    nonisolated(unsafe) private static let library = dlopen("/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice", RTLD_LAZY | RTLD_LOCAL)

    /// C 函数类型和符号在调用处成对声明，不引用私有结构的内部字段。
    static func function<T>(_ name: String, _ type: T.Type) throws -> T {
        guard let library, let address = dlsym(library, name) else {
            throw BrowserError("当前 macOS 缺少设备接口（\(name)）。")
        }
        return unsafeBitCast(address, to: T.self)
    }

    /// 设备数组由系统持有对象，所有指针使用均限定在数组的生命周期内。
    static func withDevices<T>(_ body: ([(DeviceLink, Handle)]) throws -> T) throws -> T {
        let create = try function("AMDCreateDeviceList", (@convention(c) () -> Unmanaged<CFArray>?).self)
        let identifier = try function("AMDeviceCopyDeviceIdentifier", (@convention(c) (Handle) -> Unmanaged<CFString>?).self)
        let interface = try function("AMDeviceGetInterfaceType", Action.self)
        guard let array = create()?.takeRetainedValue() else { throw BrowserError("无法读取设备列表，请检查连接。") }
        return try withExtendedLifetime(array) {
            var devices: [(DeviceLink, Handle)] = []
            for index in 0..<CFArrayGetCount(array) {
                guard let device = Handle(mutating: CFArrayGetValueAtIndex(array, index)),
                      let id = identifier(device)?.takeRetainedValue() as String?, !id.isEmpty else { continue }
                let type = interface(device)
                guard type == 1 || type == 2 else { continue }
                devices.append((DeviceLink(id: id, wired: type == 1), device))
            }
            var seen = Set<String>()
            let sorted = devices.sorted { a, b in
                a.0.wired == b.0.wired ? a.0.id < b.0.id : a.0.wired
            }
            return try body(sorted.filter { seen.insert($0.0.id).inserted })
        }
    }

    let device: Handle

    /// 每次只连接调用方选定的设备。不主动发起配对或修改手机的信任设置。
    static func withSession<T>(_ link: DeviceLink, _ body: (MobileDevice) throws -> T) throws -> T {
        try withDevices { devices in
            guard let device = devices.first(where: { $0.0 == link })?.1 else {
                throw BrowserError("设备已断开或切换了连接方式，请刷新。")
            }
            let disconnect = try function("AMDeviceDisconnect", Action.self)
            let stop = try function("AMDeviceStopSession", Action.self)
            guard try function("AMDeviceConnect", Action.self)(device) == 0 else {
                throw BrowserError("无法连接设备，请解锁并检查连接。")
            }
            defer { _ = disconnect(device) }
            guard try function("AMDeviceIsPaired", Action.self)(device) == 1,
                  try function("AMDeviceValidatePairing", Action.self)(device) == 0,
                  try function("AMDeviceStartSession", Action.self)(device) == 0 else {
                throw BrowserError("请解锁设备，在访达和设备上确认信任，然后刷新。")
            }
            defer { _ = stop(device) }
            try Task.checkCancellation()
            return try body(MobileDevice(device: device))
        }
    }

    /// AmountDataAvailable 已扣除预留空间。TotalDataAvailable 在部分设备上远高于实际空闲量，不能作为回退值。
    static func availableBytes(in disk: [String: Any]) -> Int64? {
        (disk["AmountDataAvailable"] as? NSNumber)?.int64Value
    }

    /// 分域读取电池、磁盘和指定的基础字段，避免拉取完整设备配置。
    func info() throws -> DeviceInfo {
        let read = try Self.function("AMDeviceCopyValue", (@convention(c) (Handle, CFString?, CFString?) -> Unmanaged<CFTypeRef>?).self)
        func text(_ key: String) -> String? {
            read(device, nil, key as CFString)?.takeRetainedValue() as? String
        }
        func values(_ domain: String) -> [String: Any] {
            read(device, domain as CFString, nil)?.takeRetainedValue() as? [String: Any] ?? [:]
        }
        guard let family = text("DeviceClass"), ["iPhone", "iPad", "iPod"].contains(family) else {
            throw BrowserError("请连接 iPhone 或 iPad，并确认已解锁。")
        }
        let disk = values("com.apple.disk_usage")
        let battery = values("com.apple.mobile.battery")
        let product = text("ProductType")
        let model = text("MarketingName") ?? product ?? family
        let number = text("ModelNumber").map { $0 + (text("RegionInfo") ?? "") }
        let charge = (battery["BatteryCurrentCapacity"] as? NSNumber)?.intValue
        return DeviceInfo(
            name: text("DeviceName") ?? model, model: model, productType: product,
            version: text("ProductVersion"), build: text("BuildVersion"), serial: text("SerialNumber"),
            modelNumber: number, architecture: text("CPUArchitecture"),
            battery: charge.flatMap { (0...100).contains($0) ? $0 : nil },
            charging: (battery["BatteryIsCharging"] as? NSNumber)?.boolValue == true,
            capacity: (disk["TotalDiskCapacity"] as? NSNumber)?.int64Value,
            available: Self.availableBytes(in: disk)
        )
    }

    /// 全量读取和单包回读使用相同字段，避免安装后误判沙盒权限。
    static let appKeys = ["ApplicationType", "CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName",
                          "CFBundleShortVersionString", "CFBundleVersion", "Entitlements", "SignerIdentity",
                          "UIFileSharingEnabled", "StaticDiskUsage", "DynamicDiskUsage"]

    /// 一次获取应用列表，图标稍后加载，避免阻塞设备概览。
    func apps() throws -> [DeviceApp] {
        let options = ["ApplicationType": "User", "ReturnAttributes": Self.appKeys] as CFDictionary
        let lookup = try Self.function("AMDeviceLookupApplications", (@convention(c) (Handle, CFDictionary, UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> Int32).self)
        var result: Unmanaged<CFDictionary>?
        let status = lookup(device, options, &result)
        guard let attributes = result?.takeRetainedValue() as? [String: [String: Any]], status == 0 else {
            throw BrowserError("无法读取应用列表，请解锁设备后重试（\(status)）。")
        }
        return attributes.compactMap { DeviceApp(id: $0.key, attributes: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 设备配对会话只负责建立服务，服务连接及其安全上下文由使用方共同持有。
    func openService(_ name: String) throws -> MobileService {
        let start = try Self.function("AMDeviceSecureStartService", (@convention(c) (Handle, CFString, CFDictionary?, Output) -> Int32).self)
        let invalidate = try Self.function("AMDServiceConnectionInvalidate", Action.self)
        var connection: Handle?
        let status = start(device, name as CFString, nil, &connection)
        guard status == 0, let connection else {
            throw BrowserError("无法开启设备服务，请检查信任状态并解锁设备（\(status)）。")
        }
        return MobileService(connection, invalidate: invalidate)
    }

    /// 设备服务使用带长度前缀的属性列表，安装服务还会在第一条回复后持续推送进度。
    func request(_ command: [String: Any], on connection: Handle) throws -> [String: Any] {
        let send = try Self.function("AMDServiceConnectionSendMessage", (@convention(c) (Handle, CFPropertyList, CFPropertyListFormat) -> Int32).self)
        guard send(connection, command as CFDictionary, .binaryFormat_v1_0) == 0 else {
            throw BrowserError("无法发送请求，请检查设备连接。")
        }
        return try receive(on: connection)
    }

    /// 每次读取一条完整回复，断连时不得重发可能已经生效的指令。
    func receive(on connection: Handle) throws -> [String: Any] {
        let receive = try Self.function("AMDServiceConnectionReceiveMessage", (@convention(c) (Handle, UnsafeMutablePointer<Unmanaged<CFPropertyList>?>, Handle?) -> Int32).self)
        var reply: Unmanaged<CFPropertyList>?
        guard receive(connection, &reply, nil) == 0, let message = reply?.takeRetainedValue() as? [String: Any] else {
            throw BrowserError("设备没有返回有效响应，请检查连接并重试。")
        }
        return message
    }
}

/// 持有系统返回的服务引用。仅限设备 actor 使用，不把裸连接传到界面层。
nonisolated final class MobileService {
    let handle: MobileDevice.Handle
    private let invalidate: MobileDevice.Action

    init(_ handle: MobileDevice.Handle, invalidate: @escaping MobileDevice.Action) {
        self.handle = handle
        self.invalidate = invalidate
    }

    deinit {
        _ = invalidate(handle)
        Unmanaged<CFTypeRef>.fromOpaque(handle).release()
    }
}
