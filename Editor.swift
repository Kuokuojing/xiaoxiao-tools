import SwiftUI

struct ProfileEditor: View {
    @State var profile: Profile
    @State var useDHCP: Bool
    @State private var error = ""
    @State private var confirmingDelete = false
    let savedSSID: String?
    let save: (Profile) throws -> Void
    let remove: (() throws -> Void)?
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "globe").font(.system(size: 27)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(savedSSID == nil ? "新建 Wi-Fi 配置" : "编辑 Wi-Fi 配置").font(.title3.weight(.semibold))
                    Text("连接此 Wi-Fi 时自动应用以下设置。").foregroundStyle(.secondary)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                field("Wi-Fi 名称", $profile.ssid, useDHCP && savedSSID == nil ? "留空使用默认规则" : "区分大小写")
                GridRow {
                    Text("配置方式")
                    Picker("配置方式", selection: $useDHCP) {
                        Text("DHCP 全自动").tag(true)
                        Text("手动设置").tag(false)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                if !useDHCP {
                    field("固定 IP", $profile.address, "IPv4 地址")
                    field("子网掩码", $profile.mask, "填写子网掩码")
                    field("网关", $profile.router, "填写路由器地址")
                    field("DNS", $profile.dns, "多个地址用逗号分隔")
                }
            }
            Text("未配置的 Wi-Fi 自动获取 IP、网关和 DNS。")
                .font(.callout).foregroundStyle(.secondary)
            if !error.isEmpty {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if remove != nil {
                    Button("删除配置…") { confirmingDelete = true }
                }
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("保存并启用") {
                    do { try save(useDHCP ? .dhcp(ssid: profile.ssid) : profile) }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onChange(of: useDHCP) { error = "" }
        .alert("删除「" + (savedSSID ?? "") + "」的配置？", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do { try remove?() } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("此 Wi-Fi 将自动获取 IP、网关和 DNS。")
        }
    }

    private func field(_ label: String, _ text: Binding<String>, _ hint: String) -> some View {
        GridRow {
            Text(label).gridColumnAlignment(.trailing)
            TextField(hint, text: text).textFieldStyle(.roundedBorder).accessibilityLabel(label)
        }
    }
}
