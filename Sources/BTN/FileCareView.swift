import SwiftUI
import HTTThemeCore

struct FileCareView: View {
    @ObservedObject var controller: FileCareController
    let isManagementAllowed: Bool

    @State private var showAllLarge = false
    @State private var showAllInstallers = false
    @State private var showAllDuplicates = false
    @State private var showAllCaches = false
    @State private var showAllLeftovers = false
    @State private var showAllFolders = false

    private let defaultLimit = 5

    var body: some View {
        GroupBox("저장 공간 케어") {
            VStack(alignment: .leading, spacing: 10) {
                controlsHeader
                scheduleRow

                if let status = controller.statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.muted))
                }

                if let report = controller.report {
                    if report.partial {
                        Text("부분 결과: 접근 불가 항목 \(report.skippedCount)개를 건너뛰었습니다.")
                            .font(.caption)
                            .foregroundStyle(HTTStyle(.warn))
                    }
                    volumeBanner(report.volume)
                    if !report.folderBreakdown.isEmpty {
                        itemSection(
                            title: "폴더별 용량",
                            items: report.folderBreakdown,
                            showAll: $showAllFolders,
                            allowTrash: false
                        )
                    }
                    if !report.largeFiles.isEmpty {
                        itemSection(
                            title: "큰 파일 (100 MB 이상)",
                            items: report.largeFiles,
                            showAll: $showAllLarge,
                            allowTrash: true
                        )
                    }
                    if !report.oldInstallers.isEmpty {
                        itemSection(
                            title: "오래된 다운로드·설치 파일",
                            items: report.oldInstallers,
                            showAll: $showAllInstallers,
                            allowTrash: true
                        )
                    }
                    if !report.duplicateGroups.isEmpty {
                        duplicateSection(report.duplicateGroups)
                    }
                    let verifiedCaches = report.appCaches.filter { $0.note == nil }
                    let unverifiedCaches = report.appCaches.filter { $0.note != nil }
                    if !verifiedCaches.isEmpty {
                        itemSection(
                            title: "앱별 캐시 크기",
                            items: verifiedCaches,
                            showAll: $showAllCaches,
                            allowTrash: false
                        )
                    }
                    if !unverifiedCaches.isEmpty {
                        itemSection(
                            title: "미확인 캐시",
                            items: unverifiedCaches,
                            showAll: $showAllCaches,
                            allowTrash: false
                        )
                    }
                    if !report.leftoverCandidates.isEmpty {
                        itemSection(
                            title: "삭제된 앱 잔여물 (추정)",
                            items: report.leftoverCandidates,
                            showAll: $showAllLeftovers,
                            allowTrash: false
                        )
                    }
                } else {
                    Text("아직 검사 결과가 없습니다. '지금 검사'를 눌러 저장 공간을 확인하세요.")
                        .font(.callout)
                        .foregroundStyle(HTTStyle(.muted))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .alert(item: $controller.pendingTrashRequest) { req in
            Alert(
                title: Text("휴지통으로 이동할까요?"),
                message: Text("\(req.item.name) (\(DiagnosticEngine.formatBytes(UInt64(clamping: req.item.sizeBytes))))\n경로: \(req.item.path)"),
                primaryButton: .destructive(Text("휴지통으로 이동")) {
                    controller.confirmTrash(req)
                },
                secondaryButton: .cancel(Text("취소"))
            )
        }
    }

    private var controlsHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("검사 폴더: \(controller.rootURL.path)")
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("폴더 선택") {
                controller.chooseRootFolder()
            }
            .disabled(controller.isScanning)

            Button {
                controller.runScanNow()
            } label: {
                if controller.isScanning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("지금 검사", systemImage: "magnifyingglass")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isManagementAllowed || controller.isScanning)

            Button("JSON 복사") {
                controller.copyJSONReport()
            }
            .disabled(controller.report == nil)
        }
    }

    private var scheduleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Toggle("자동 반복 검사 (6시간마다)", isOn: $controller.isAutoScanEnabled)
                    .toggleStyle(.checkbox)
                    .disabled(!isManagementAllowed)
                Toggle("예약 안전 정리 (자동 검사 완료 시)", isOn: $controller.isAutoSafeCleanupEnabled)
                    .toggleStyle(.checkbox)
                    .disabled(!isManagementAllowed || !controller.isAutoScanEnabled || !controller.isCleanupAllowed)
                Spacer()
                if let last = controller.lastRunAt {
                    Text("최근: \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.muted))
                }
                if let next = controller.nextRunAt, controller.isAutoScanEnabled {
                    Text("다음: \(next.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.muted))
                }
            }
            if controller.isAutoSafeCleanupEnabled {
                Text("자동 반복 검사가 부분 결과 없이 완료될 때만 저위험·휴지통 복구 가능 항목만 안전 정리합니다. 개인 파일·캐시·Mole은 자동 삭제하지 않으며 앱 실행 중에만 동작합니다.")
                    .font(.caption2)
                    .foregroundStyle(HTTStyle(.muted))
            }
        }
    }

    private func volumeBanner(_ volume: FileCareVolumeInfo) -> some View {
        HStack {
            Text("볼륨 여유 공간: \(DiagnosticEngine.formatBytes(UInt64(clamping: volume.availableBytes)))")
                .font(.callout.weight(.medium))
            Text("· \(volume.status.koreanLabel)")
                .font(.callout)
                .foregroundStyle(
                    volume.status == .critical
                        ? HTTStyle(.danger)
                        : (volume.status == .warning ? HTTStyle(.warn) : HTTStyle(.muted))
                )
        }
    }

    private func itemSection(
        title: String,
        items: [FileCareItem],
        showAll: Binding<Bool>,
        allowTrash: Bool
    ) -> some View {
        let displayed = showAll.wrappedValue ? items : Array(items.prefix(defaultLimit))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(title) (\(items.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if items.count > defaultLimit {
                    Button(showAll.wrappedValue ? "접기" : "더 보기") {
                        showAll.wrappedValue.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            ForEach(displayed) { item in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let note = item.note {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(HTTStyle(.muted))
                        }
                    }
                    Spacer()
                    Text(DiagnosticEngine.formatBytes(UInt64(clamping: item.sizeBytes)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(HTTStyle(.muted))
                    Button {
                        controller.revealInFinder(path: item.path)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Finder에서 보기")

                    if allowTrash {
                        Button {
                            controller.requestTrash(item: item)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!isManagementAllowed || !controller.isCleanupAllowed)
                        .help("휴지통으로 이동")
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    private func duplicateSection(_ groups: [FileCareDuplicateGroup]) -> some View {
        let displayed = showAllDuplicates ? groups : Array(groups.prefix(defaultLimit))
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("중복 파일 (\(groups.count)그룹)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if groups.count > defaultLimit {
                    Button(showAllDuplicates ? "접기" : "더 보기") {
                        showAllDuplicates.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            ForEach(displayed) { group in
                VStack(alignment: .leading, spacing: 2) {
                    Text("낭비: \(DiagnosticEngine.formatBytes(UInt64(clamping: group.wastedBytes))) (\(group.files.count)개 동일)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(HTTStyle(.warn))
                    if let keeper = group.files.first {
                        ForEach(group.files) { file in
                            HStack(spacing: 8) {
                                Text(file.id == keeper.id ? "[보존] \(file.name)" : file.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    controller.revealInFinder(path: file.path)
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.borderless)
                                .help("Finder에서 보기")

                                if file.id != keeper.id {
                                    Button {
                                        controller.requestTrash(
                                            item: file,
                                            keeper: keeper,
                                            sha256: group.sha256
                                        )
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(!isManagementAllowed || !controller.isCleanupAllowed)
                                    .help("휴지통으로 이동")
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.top, 4)
    }
}
