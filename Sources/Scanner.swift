import SwiftUI
import CoreBluetooth

struct Device: Identifiable {
    let peripheral: CBPeripheral
    let name: String
    let signal: Int?
    let seen: Date
    let connectable: Bool?
    let fields: [String: String]
    var id: UUID { peripheral.identifier }

    init(_ p: CBPeripheral, _ ad: [String: Any], _ rssi: Int, previous: Device?) {
        peripheral = p
        name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? previous?.name ?? "未命名设备"
        signal = rssi == 127 ? nil : rssi
        seen = Date()
        connectable = ad[CBAdvertisementDataIsConnectable] as? Bool
        var values = [String: String]()
        for (key, value) in ad {
            if let data = value as? Data {
                values[key] = data.hex
            } else if let data = value as? [CBUUID: Data] {
                values[key] = data.map { "\($0.key.uuidString)  \($0.value.hex)" }.sorted().joined(separator: "\n")
            } else if let ids = value as? [CBUUID] {
                values[key] = ids.map { $0.uuidString }.joined(separator: ", ")
            } else {
                values[key] = String(describing: value)
            }
        }
        fields = values
    }
}

extension Data {
    var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }

    static func parse(_ text: String) -> Data? {
        let bytes = Array(text.utf8.filter { ![9, 10, 13, 32].contains($0) })
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
        var result = Data()
        for i in stride(from: 0, to: bytes.count, by: 2) {
            guard let byte = UInt8(String(decoding: bytes[i...i+1], as: UTF8.self), radix: 16),
                  bytes[i] != 43 else { return nil }
            result.append(byte)
        }
        return result
    }
}

final class Scanner: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var manager: CBCentralManager!
    @Published var devices = [UUID: Device]()
    @Published var state = "正在检查蓝牙"
    @Published var scanning = false
    @Published var ready = false
    @Published var active: CBPeripheral?
    @Published var services = [CBService]()
    @Published var message = ""
    @Published var values = [ObjectIdentifier: String]()
    private var closing = false
    private var timeout: DispatchWorkItem?

    override init() {
        super.init()
        manager = CBCentralManager(delegate: self, queue: .main)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        ready = central.state == .poweredOn
        if !ready {
            scanning = false
            reset("")
            devices.removeAll()
        }
        switch central.state {
        case .poweredOn: state = "蓝牙已开启"
        case .poweredOff: state = "请打开蓝牙"
        case .unauthorized: state = "请在设置中允许蓝牙权限"
        case .unsupported: state = "此设备不支持蓝牙扫描"
        default: state = "等待蓝牙就绪"
        }
    }

    func scan(_ start: Bool) {
        guard ready else { return }
        if start {
            manager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else {
            manager.stopScan()
        }
        scanning = manager.isScanning
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning else { return }
        let id = peripheral.identifier
        let old = devices[id]
        if let old = old, Date().timeIntervalSince(old.seen) < 0.35 { return }
        devices[id] = Device(peripheral, advertisementData, RSSI.intValue, previous: old)
    }

    func connect(_ p: CBPeripheral) {
        guard ready, active == nil else { return }
        active = p
        message = "正在连接…"
        manager.connect(p, options: nil)
        let task = DispatchWorkItem { [weak self, weak p] in
            guard let self = self, let p = p, self.active === p, p.state == .connecting else { return }
            self.disconnect()
            self.message = "连接超时，正在断开"
        }
        timeout = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: task)
    }

    func disconnect() {
        guard let p = active, !closing else { return }
        closing = true
        message = "正在断开…"
        timeout?.cancel()
        p.delegate = nil
        services = []
        manager.cancelPeripheralConnection(p)
    }

    private func reset(_ status: String) {
        timeout?.cancel()
        timeout = nil
        active?.delegate = nil
        active = nil
        closing = false
        services = []
        values = [:]
        message = status
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === active, !closing else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        timeout?.cancel()
        message = "已连接，正在发现服务"
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if active === peripheral { reset(error?.localizedDescription ?? "连接失败") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if active === peripheral { reset(error?.localizedDescription ?? "已断开") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active === peripheral, !closing else { return }
        if let error = error { message = error.localizedDescription; return }
        services = peripheral.services ?? []
        message = "已连接 · \(services.count) 个服务"
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active === peripheral, !closing else { return }
        if let error = error { message = error.localizedDescription }
        objectWillChange.send()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, !closing else { return }
        values[ObjectIdentifier(characteristic)] = error?.localizedDescription ?? characteristic.value?.hex ?? "空值"
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, !closing else { return }
        message = error?.localizedDescription ?? (characteristic.isNotifying ? "订阅成功" : "已取消订阅")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, !closing else { return }
        message = error?.localizedDescription ?? "写入成功"
    }

    func write(_ text: String, to c: CBCharacteristic) {
        guard let p = active, !closing, p.state == .connected, c.service?.peripheral === p else { return }
        guard let data = Data.parse(text) else { message = "请输入完整的十六进制字节"; return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        guard data.count <= p.maximumWriteValueLength(for: type) else { message = "数据超过单次写入上限"; return }
        if type == .withoutResponse && !p.canSendWriteWithoutResponse { message = "设备忙，请稍后重试"; return }
        message = type == .withResponse ? "等待写入响应" : "已发送，设备不确认结果"
        p.writeValue(data, for: c, type: type)
    }
}
