// 브라우저 ☰ 메뉴 "설치한 앱" 목록.
import AppKit
import SwiftUI

struct InstalledWebAppsView: View {
    let close: () -> Void

    @Environment(\.bkPalette) private var palette
    @State private var apps: [WebAppLibrary.App] = []
    @State private var icons: [String: NSImage] = [:]
    @State private var separate: Set<String> = []
    @State private var unreadable: [String] = []
    @State private var pendingDelete: WebAppLibrary.App?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("설치한 앱").font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            if apps.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 30)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("설치한 앱이 없습니다").font(.headline)
                    Text("원하는 웹페이지에서 ☰ → ‘앱으로 설치’를 선택하세요.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(apps) { app in
                            row(app)
                            Divider()
                        }
                    }
                }
            }

            if !unreadable.isEmpty {
                Label("폴더를 읽지 못했습니다: \(unreadable.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }

            HStack {
                Text("삭제해도 앱의 설정과 로그인 자료는 남습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("닫기", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 640, height: 380)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .alert("‘\(pendingDelete?.name ?? "")’ 앱을 휴지통으로 옮길까요?",
               isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { app in
            Button("휴지통으로 이동", role: .destructive) { delete(app) }
            Button("취소", role: .cancel) {}
        } message: { app in
            Text("\(app.url.path)\n\n앱 파일만 옮깁니다. 설정과 로그인 자료는 남습니다.")
        }
        .alert("작업하지 못했습니다",
               isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func row(_ app: WebAppLibrary.App) -> some View {
        HStack(spacing: 10) {
            Button { changeIcon(app) } label: {
                Group {
                    if let icon = icons[app.id] {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        Image(systemName: "app").resizable().scaledToFit().foregroundStyle(.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("아이콘 변경")
            .accessibilityLabel("\(app.name) 아이콘 변경")
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).lineLimit(1)
                Text(app.host).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .help(app.url.path)
            Spacer()
            Picker("계정", selection: Binding(get: { separate.contains(app.id) }, set: { setSeparate($0, app) })) {
                Text("한툴 계정").tag(false)
                Text("별도 계정 (기본 창)").tag(true)
            }
            .labelsHidden()
            .fixedSize()
            .help("한툴 계정: 한툴의 로그인·기능을 쓰는 전용 창. 별도 계정: 이 앱만의 저장소를 쓰는 예전 방식(한툴 기능 없음).")
            .accessibilityLabel("\(app.name) 계정")
            Button("열기") { open(app) }
                .accessibilityLabel("\(app.name) 열기")
            Button("삭제…", role: .destructive) { pendingDelete = app }
                .accessibilityLabel("\(app.name) 삭제")
        }
        .padding(.vertical, 8)
    }

    private func reload() {
        let found = WebAppLibrary.scan()
        apps = found.apps
        unreadable = found.unreadable
        separate = Set(found.apps.filter(WebAppHosting.usesSeparateAccount).map(\.id))
        icons = Dictionary(found.apps.compactMap { app in WebAppLibrary.icon(of: app).map { (app.id, $0) } },
                           uniquingKeysWith: { first, _ in first })
    }

    private func open(_ app: WebAppLibrary.App) {
        WebAppLibrary.open(app) { error in
            guard let error else { return }
            problem = error.localizedDescription
            reload()
        }
    }

    private func setSeparate(_ value: Bool, _ app: WebAppLibrary.App) {
        do {
            try WebAppHosting.setSeparateAccount(value, for: app)
        } catch {
            problem = error.localizedDescription
        }
        reload()
    }

    private func changeIcon(_ app: WebAppLibrary.App) {
        do {
            try WebAppLibrary.changeIcon(app) {
                let panel = NSOpenPanel()
                panel.message = "‘\(app.name)’ 앱의 아이콘으로 쓸 그림 파일을 고르세요."
                panel.prompt = "아이콘 변경"
                panel.allowedContentTypes = [.image]
                panel.allowsMultipleSelection = false
                return panel.runModal() == .OK ? panel.url : nil
            }
        } catch {
            problem = error.localizedDescription
        }
        reload()
    }

    private func delete(_ app: WebAppLibrary.App) {
        do {
            try WebAppLibrary.trash(app)
        } catch {
            // 확인 창이 닫힌 뒤에 오류 창을 띄운다.
            let message = error.localizedDescription
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { problem = message }
        }
        reload()
    }
}
