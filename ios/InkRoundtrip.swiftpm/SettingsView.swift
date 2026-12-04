import SwiftUI
import UIKit

struct SettingsView: View {
    @ObservedObject var model: BoardModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String = ""
    @State private var draftCode: String = ""
    @State private var localLine: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(AppDefaults.exampleServer, text: $draft)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    TextField(L.t("配对码，例如 ABCD-EFGH", "Pairing code, e.g. ABCD-EFGH"), text: $draftCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                } header: {
                    Text(L.t("服务器地址和配对码", "Server address and pairing code"))
                } footer: {
                    Text(L.t("在电脑上运行 python3 server.py --lan，它会打印给 iPad 用的链接（例如 \(AppDefaults.exampleServer)/#token=…）和配对码。把整条链接粘贴到地址栏，配对码会一起填好。先在 Safari 里打开这条链接，能看到网页版手写板就说明网络是通的。", "Run python3 server.py --lan on the computer. It prints a link for the iPad (for example \(AppDefaults.exampleServer)/#token=…) and a pairing code. Paste the whole link into the address field and the code is filled in too. If the link opens the web board in Safari, the network is fine."))
                }
                Section {
                    Picker(L.t("语言", "Language"), selection: $model.languageChoice) {
                        ForEach(AppLanguage.allCases) { option in
                            Text(option.label).tag(option.rawValue)
                        }
                    }
                } header: {
                    Text(L.t("语言", "Language"))
                }
                Section {
                    Text(L.t("钢笔、等宽笔、荧光笔、铅笔、蜡笔、美工笔、水彩、橡皮、套索、尺子、颜色和粗细都在底部的系统工具盘里，和无边记、备忘录是同一套。点工具再点一次可以调粗细；工具盘可以拖到屏幕边上或缩成小圆。Apple Pencil 双击按「设置 → Apple Pencil」里的选项切换（默认在当前工具和橡皮之间来回切）。", "Pens, highlighter, pencil, crayon, fountain pen, watercolour, eraser, lasso, ruler, colours and widths are all in the system tool palette at the bottom, the same one Freeform and Notes use. Tap a tool again to change its width; drag the palette to an edge or shrink it to a small circle. Double-tapping Apple Pencil follows Settings → Apple Pencil (by default it switches between the current tool and the eraser)."))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(L.t("笔和工具", "Pens and tools"))
                }
                Section {
                    HStack {
                        Text(L.t("状态", "Status"))
                        Spacer()
                        Text(model.statusText)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text(L.t("当前页", "Current page"))
                        Spacer()
                        Text(model.pageLabel)
                            .foregroundColor(.secondary)
                    }
                    if let problem = model.connectProblem {
                        Text(problem)
                            .foregroundColor(.red)
                    }
                    Text(localLine)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(L.t("连接与保存", "Connection and saving"))
                }
            }
            .navigationTitle(L.t("设置", "Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.t("关闭", "Close")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.t("保存并连接", "Save and connect")) {
                        // A pasted server link ending in #token=CODE carries the code too.
                        var code = draftCode
                        if let r = draft.range(of: "#token=") {
                            code = String(draft[r.upperBound...])
                        }
                        let codeChanged = Pairing.save(code)
                        model.applyServer(draft, force: codeChanged)
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            draft = model.serverURL
            draftCode = Pairing.code
            localLine = model.localSummary()
        }
    }
}
