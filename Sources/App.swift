import SwiftUI
import CoreBluetooth

@main
struct BluetoothScannerApp: App {
    @StateObject private var scanner = Scanner()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            DeviceList().environmentObject(scanner).tint(.teal)
                .onChange(of: phase) { value in
                    if value == .background { scanner.scan(false) }
                }
        }
    }
}

struct DeviceList: View {
    @EnvironmentObject var scanner: Scanner
    @State private var query = ""
    @State private var threshold = -110.0
    @State private var byName = false

    var results: [Device] {
        scanner.devices.values.filter { device in
            let matches = query.isEmpty || device.name.localizedCaseInsensitiveContains(query) || device.id.uuidString.localizedCaseInsensitiveContains(query)
            return matches && (threshold == -110 || (device.signal ?? -128) >= Int(threshold))
        }.sorted { a, b in
            if byName && a.name != b.name { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            if a.signal != b.signal { return (a.signal ?? -128) > (b.signal ?? -128) }
            return a.id.uuidString < b.id.uuidString
        }
    }

    var body: some View {
        NavigationStack {
            let items = results
            List {
                Section {
                    HStack {
                        Image(systemName: "antenna.radiowaves.left.and.right").foregroundColor(.teal)
                        Text(scanner.scanning ? "正在扫描" : scanner.state)
                        Spacer()
                        Button(scanner.scanning ? "停止" : "开始扫描") { scanner.scan(!scanner.scanning) }
                            .buttonStyle(.borderedProminent).disabled(!scanner.ready)
                    }
                    DisclosureGroup("排序和信号筛选") {
                        Picker("排序", selection: $byName) {
                            Text("信号优先").tag(false)
                            Text("名称优先").tag(true)
                        }.pickerStyle(.segmented)
                        Text(threshold == -110 ? "不限信号强度" : "至少 \(Int(threshold)) dBm")
                        Slider(value: $threshold, in: -110 ... -20, step: 5)
                    }
                }
                Section("显示 \(items.count) / \(scanner.devices.count) 台") {
                    if items.isEmpty {
                        Text(scanner.devices.isEmpty ? "点击开始扫描，附近可发现的设备会显示在这里。" : "没有符合筛选条件的设备").foregroundColor(.secondary)
                    }
                    ForEach(items) { item in
                        NavigationLink(value: item.id) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.name).font(.headline).lineLimit(1)
                                    Spacer()
                                    Text(item.signal.map { "\($0) dBm" } ?? "—").monospacedDigit().foregroundColor(.teal)
                                }
                                Text(item.id.uuidString).font(.system(.caption2, design: .monospaced)).foregroundColor(.secondary)
                                Text(item.seen, style: .time).font(.caption).foregroundColor(.secondary)
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("蓝牙扫描")
            .navigationDestination(for: UUID.self) { id in DeviceDetail(id: id) }
            .searchable(text: $query, prompt: "设备名称或 UUID")
            .toolbar {
                Button("清空") { scanner.devices.removeAll() }.disabled(scanner.active != nil || scanner.devices.isEmpty)
            }
        }
    }
}

struct DeviceDetail: View {
    @EnvironmentObject var scanner: Scanner
    let id: UUID
    var body: some View {
        List {
            if let device = scanner.devices[id] {
                Section("设备信息") {
                    Text(id.uuidString).font(.system(.footnote, design: .monospaced))
                    LabeledContent("信号", value: device.signal.map { "\($0) dBm" } ?? "未知")
                    LabeledContent("可连接", value: device.connectable.map { $0 ? "是" : "否" } ?? "未知")
                    LabeledContent("最后发现") { Text(device.seen, style: .time) }
                    if scanner.active == nil {
                        Button("连接设备") { scanner.connect(device.peripheral) }.disabled(device.connectable == false)
                    } else {
                        Button("断开连接", role: .destructive) { scanner.disconnect() }
                    }
                    if !scanner.message.isEmpty { Text(scanner.message).font(.footnote) }
                }
                ForEach(scanner.services, id: \.self) { service in
                    Section("服务 · \(service.uuid.uuidString)") {
                        ForEach(service.characteristics ?? [], id: \.self) { c in
                            CharacteristicView(c: c)
                        }
                    }
                }
                Section("最近一次广播 · iOS 提供的字段") {
                    ForEach(device.fields.keys.sorted(), id: \.self) { key in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(key.replacingOccurrences(of: "kCBAdvData", with: "")).font(.caption).foregroundColor(.secondary)
                            Text(device.fields[key] ?? "").font(.system(.footnote, design: .monospaced))
                        }
                    }
                }
            } else {
                Text(scanner.state)
            }
        }
        .textSelection(.enabled)
        .navigationTitle(scanner.devices[id]?.name ?? "设备详情")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if scanner.active == nil { scanner.message = "" } }
        .onDisappear { if scanner.active?.identifier == id { scanner.disconnect() } }
    }
}

struct CharacteristicView: View {
    @EnvironmentObject var scanner: Scanner
    let c: CBCharacteristic
    @State private var input = ""
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(c.uuid.uuidString).font(.system(.subheadline, design: .monospaced))
            if let value = scanner.values[ObjectIdentifier(c)] { Text(value).font(.system(.footnote, design: .monospaced)) }
            HStack {
                if c.properties.contains(.read) {
                    Button("读取") { scanner.active?.readValue(for: c) }
                }
                if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                    Button(c.isNotifying ? "取消订阅" : "订阅") { scanner.active?.setNotifyValue(!c.isNotifying, for: c) }
                }
            }
            if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
                TextField("十六进制，例如 01 FF", text: $input).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                Button("写入") { confirm = true }.disabled(Data.parse(input) == nil)
                    .alert("确认写入设备？", isPresented: $confirm) {
                        Button("取消", role: .cancel) {}
                        Button("写入", role: .destructive) { scanner.write(input, to: c) }
                    } message: { Text("特征 \(c.uuid.uuidString)\n\(input)\n写入可能改变设备状态。") }
            }
        }.buttonStyle(.bordered)
    }
}
