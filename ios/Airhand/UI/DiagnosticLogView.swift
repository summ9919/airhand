import SwiftUI
import UIKit

/// 诊断日志（Documents/airhand-debug.log）：在「设置 → 关于 → 诊断日志」里直接看 / 复制，不依赖「文件」App
struct DiagnosticLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = "(读取中…)"
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(L.t("close")) { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? L.t("copied") : L.t("copy")) {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                }
            }
            .onAppear {
                text = Log.readDebugFile() ?? "(没有日志文件)"
            }
        }
    }
}
