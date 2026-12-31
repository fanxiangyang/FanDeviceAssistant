import Foundation

/// 确认界面和设备端共用这份快照，提交后不再从当前选中行或原始文件路径取值。
nonisolated enum AppChange: Sendable {
    /// 对已存在的应用执行覆盖升级，不先移除旧应用。
    case install(IPAPackage, replacing: DeviceApp?)
    /// 只允许用户明确确认过的用户应用。
    case uninstall(DeviceApp)

    var id: String {
        switch self {
        case .install(let package, _): package.id
        case .uninstall(let app): app.id
        }
    }

    /// 文档大小随应用运行变化，不参与目标判断。版本相同但构建号不同也要重新确认。
    func validate(_ current: DeviceApp?) throws {
        let expected: DeviceApp?
        switch self {
        case .install(_, let app): expected = app
        case .uninstall(let app): expected = app
        }
        guard current?.id == expected?.id, current?.name == expected?.name,
              current?.version == expected?.version, current?.build == expected?.build,
              expected == nil || expected?.id == id else {
            throw BrowserError("设备上的应用已发生变化，请刷新列表后重新确认。")
        }
    }
}

nonisolated extension MobileDevice {
    /// 以设备当前状态为准。先查所有类型再限制用户应用，避免把同包名的系统应用当作未安装。
    func lookupApp(_ id: String) throws -> DeviceApp? {
        let options: [String: Any] = ["ApplicationType": "Any", "BundleIDs": [id], "ShowPlaceholders": true,
                                     "ReturnAttributes": Self.appKeys + ["IsPlaceholder", "IsDemotedApp"]]
        let reply = try installationRequest(["Command": "Lookup", "ClientOptions": options])
        return try Self.lookupResult(reply, id: id)
    }

    /// 只有明确返回空结果才能视为未安装，禁止用损坏的回复或其他应用代替。
    static func lookupResult(_ reply: [String: Any], id: String) throws -> DeviceApp? {
        guard let result = reply["LookupResult"] as? [String: [String: Any]] else {
            throw BrowserError("无法核对应用信息，请解锁设备后重试。")
        }
        if result.isEmpty { return nil }
        guard result.count == 1, let values = result[id], values["CFBundleIdentifier"] as? String == id,
              values["IsPlaceholder"] as? Bool != true, values["IsDemotedApp"] as? Bool != true,
              let app = DeviceApp(id: id, attributes: values) else {
            throw BrowserError("仅支持已完整安装的用户应用，无法更改此项目。")
        }
        return app
    }

    /// 命令只发送一次。服务返回的 100% 仍可能跟随失败消息，必须等到 Complete。
    @discardableResult
    private func installationRequest(_ command: [String: Any], progress: (Double) -> Void = { _ in }) throws -> [String: Any] {
        let service = try openService("com.apple.mobile.installation_proxy")
        return try withExtendedLifetime(service) {
            let socket = try Self.function("AMDServiceConnectionGetSocket", Action.self)(service.handle)
            // 限制无响应时的等待时间，正常分段传输不受总时长限制。
            var timeout = timeval(tv_sec: 120, tv_usec: 0)
            guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw BrowserError("无法连接应用安装服务。")
            }
            try Task.checkCancellation()
            var first = true
            while true {
                let reply: [String: Any]
                do {
                    reply = first ? try request(command, on: service.handle) : try receive(on: service.handle)
                } catch {
                    // 设备可能已提交更改，不能把丢失回包当作可安全重试的失败。
                    if command["Command"] as? String == "Lookup" { throw error }
                    throw BrowserError("连接中断，操作结果未知。请重新连接并核对应用列表，确认前不要重复操作。")
                }
                if try Self.isComplete(reply, progress: progress) { return reply }
                first = false
            }
        }
    }

    /// 系统原始错误说明可能带私有路径和签名信息，界面只给出操作建议和简短错误名。
    static func isComplete(_ reply: [String: Any], progress: (Double) -> Void) throws -> Bool {
        if reply["Error"] != nil || reply["ErrorDetail"] != nil || reply["ErrorDescription"] != nil {
            let code = reply["Error"] as? String ?? ""
            let reason = (code + " " + (reply["ErrorDescription"] as? String ?? "")).lowercased()
            let hint: String
            if reason.contains("space") || reason.contains("storage") {
                hint = "请检查设备剩余空间。"
            } else if reason.contains("verif") || reason.contains("sign") || reason.contains("provision") {
                hint = "请检查签名、描述文件及目标设备授权，覆盖时确认签名与原应用兼容。"
            } else if reason.contains("locked") {
                hint = "请解锁设备后重试。"
            } else {
                hint = "请检查设备限制、系统版本和应用授权。"
            }
            let suffix = !code.isEmpty && code.count <= 60 && code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
                ? "（" + code + "）" : ""
            throw BrowserError("设备拒绝操作" + suffix + "。" + hint)
        }
        guard let status = reply["Status"] as? String, !status.isEmpty else {
            throw BrowserError("应用服务返回的状态不完整，请刷新列表核对结果。")
        }
        if status == "Complete" { return true }
        if let percent = reply["PercentComplete"] as? Int, (0...100).contains(percent) {
            progress(Double(percent) / 100)
        }
        return false
    }

    /// 上传耗时可能较长，在真正安装之前再核对同包名应用。绝不自动卸载重试。
    func apply(_ change: AppChange, progress: (String, Double?) -> Void) throws {
        switch change {
        case .install(let package, let existing):
            try withStagedIPA(package, progress: { progress("正在传输 IPA", $0) }) { path in
                progress("正在核对目标应用", nil)
                try change.validate(lookupApp(change.id))
                progress("正在安装", nil)
                try installationRequest(["Command": existing == nil ? "Install" : "Upgrade",
                                         "PackagePath": path, "ClientOptions": [:] as [String: String]]) {
                    progress("正在安装", $0)
                }
            }
        case .uninstall(let app):
            try change.validate(lookupApp(app.id))
            progress("正在卸载", nil)
            try installationRequest(["Command": "Uninstall", "ApplicationIdentifier": app.id]) {
                progress("正在卸载", $0)
            }
        }
    }
}

extension DeviceService {
    /// 临时快照和单包查询都在设备队列完成。确认前只读，不创建手机暂存文件。
    func prepareInstall(_ url: URL, on link: DeviceLink) throws -> AppChange {
        let package = try IPAPackage(source: url)
        let current = try MobileDevice.withSession(link) { try $0.lookupApp(package.id) }
        return .install(package, replacing: current)
    }

    /// Complete 表示操作已经生效。单包回读失败也不能把成功的安装显示成失败或自动再装。
    func apply(_ change: AppChange, on link: DeviceLink,
               progress: @Sendable (String, Double?) -> Void) throws -> DeviceApp? {
        try MobileDevice.withSession(link) { device in
            try device.apply(change, progress: progress)
            guard case .install = change else { return nil }
            progress("正在更新应用信息", nil)
            return try? device.lookupApp(change.id)
        }
    }
}
