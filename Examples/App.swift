import SwiftUI
import Harbor

@main struct HarborExample: App {
    var body: some Scene {
        WindowGroup {
            NavigationView { ShelfView() }
                .navigationViewStyle(.stack)
                .tint(.teal)
        }
    }
}

private struct Gauge: View {
    let used: Int64
    let capacity: Int64
    let hits: Int
    let misses: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Label("离线用量", systemImage: "internaldrive")
                Spacer()
                Text("\(Int(100 * used / capacity))%").monospacedDigit()
            }
            .foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(used / 1024)").font(.system(.largeTitle, design: .rounded).bold())
                Text("/ \(capacity / 1024) KiB").foregroundColor(.secondary)
            }
            ProgressView(value: min(1, Double(used) / Double(capacity))).tint(.teal)
            HStack {
                Text("本次读取")
                Spacer()
                Text("命中 \(hits)").fontWeight(.medium)
                Divider().frame(height: 12)
                Text("未命中 \(misses)")
            }.font(.subheadline)
        }.padding(.vertical, 8)
    }
}

@MainActor
private struct ShelfView: View {
    @StateObject private var shelf = Shelf()
    @State private var confirm = false

    var body: some View {
        List {
            Section {
                Gauge(used: shelf.used, capacity: shelf.capacity, hits: shelf.hits, misses: shelf.misses)
            } footer: {
                if let message = shelf.message { Text(message) }
            }
            if !shelf.ready && !shelf.busy {
                Button("重新打开资源架", action: shelf.start)
            }
            Section {
                ForEach(Pack.all) { item in
                    resource(item)
                }
                Button("保存常用三项", action: shelf.install)
            } header: {
                Text("湖区出行 · 样本资源")
            } footer: {
                Text("使用本地样本模拟下载。保存超过上限时会自动清理，读取会更新访问顺序。")
            }
            .disabled(!shelf.ready)
            Section {
                Picker("目标用量", selection: $shelf.targetKB) {
                    ForEach([384, 768, 1024, 1536], id: \.self) { Text("\($0) KiB").tag($0) }
                }.pickerStyle(.menu)
                if shelf.plan.isEmpty {
                    Text("当前无需清理").foregroundColor(.secondary)
                } else {
                    ForEach(shelf.plan, id: \.key) { row in
                        HStack {
                            Text(Pack.all.first { $0.id == row.key }?.title ?? row.key)
                            Spacer()
                            Text(row.reason == "expired" ? "已过期" : "容量不足")
                                .foregroundColor(.orange)
                            Text("\(row.bytes / 1024) KiB").foregroundColor(.secondary)
                        }.font(.subheadline)
                    }
                }
                HStack {
                    Button("刷新预览", action: shelf.preview).buttonStyle(.bordered)
                    Spacer()
                    Button("清理 \(shelf.plan.count) 项", role: .destructive) { confirm = true }
                        .buttonStyle(.bordered).disabled(shelf.plan.isEmpty)
                }
            } header: { Text("清理预览") }
            footer: { Text("执行时会重新计算，先移除过期资源，再按最近访问时间淘汰。") }
            .disabled(!shelf.ready)
        }
        .disabled(shelf.busy)
        .navigationTitle("离线资源")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if shelf.busy { ProgressView() }
                else { Button { shelf.preview() } label: { Label("刷新", systemImage: "arrow.clockwise") } }
            }
        }
        .onAppear { shelf.start() }
        .onChange(of: shelf.targetKB) { _ in shelf.preview() }
        .confirmationDialog("按最新预览清理至 \(shelf.targetKB) KiB？", isPresented: $confirm, titleVisibility: .visible) {
            Button("执行清理", role: .destructive, action: shelf.trim)
            Button("取消", role: .cancel) {}
        }
    }

    private func resource(_ item: Pack) -> some View {
        let saved = shelf.inventory[item.id]
        return HStack(spacing: 12) {
            Image(systemName: item.symbol)
                .font(.title3).foregroundColor(.teal)
                .frame(width: 38, height: 38).background(Color.teal.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.headline)
                HStack(spacing: 5) {
                    Text("\(item.kb) KiB")
                    if let end = saved?.expires {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let seconds = Int(ceil(end.timeIntervalSince(context.date)))
                            Text(seconds > 0 ? "余 \(seconds) 秒" : "已过期")
                                .foregroundColor(seconds > 0 ? .secondary : .orange)
                        }
                    } else { Text(saved == nil ? "未保存" : "已保存") }
                }.font(.caption).foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            Button("读取") { shelf.open(item) }.buttonStyle(.borderless)
            Button { shelf.save(item) } label: {
                Image(systemName: saved == nil ? "arrow.down.circle" : "arrow.clockwise.circle")
                    .font(.title2)
            }.buttonStyle(.borderless).accessibilityLabel("保存\(item.title)")
        }.padding(.vertical, 4)
    }
}
