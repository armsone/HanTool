import SwiftUI
import HTTThemeCore

struct FileCareView: View {
    @ObservedObject var controller: FileCareController
    let isManagementAllowed: Bool

    @State private var isDuplicatesExpanded = true
    @State private var isInstallersExpanded = true
    @State private var isLargeFilesExpanded = false
    @State private var isFoldersExpanded = false
    @State private var isCachesExpanded = false
    @State private var isUnverifiedCachesExpanded = false
    @State private var isLeftoversExpanded = false
    @State private var isSettingsExpanded = false

    @State private var showAllLarge = false
    @State private var showAllInstallers = false
    @State private var showAllDuplicates = false
    @State private var showAllCaches = false
    @State private var showAllLeftovers = false
    @State private var showAllFolders = false
    @State private var isSkippedDetailsExpanded = false

    private let defaultLimit = 5

    private var canEnableAndScan: Bool {
        !BTNIntegration.shared.hasMigrationError && !BTNIntegration.shared.isStandaloneConflictActive
    }

    var body: some View {
        GroupBox("저장 공간 점검") {
            VStack(alignment: .leading, spacing: 12) {
                primaryActionSection
                scopeRow

                if controller.isScanning {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("저장 공간을 점검하고 있습니다")
                            .font(.callout)
                            .foregroundStyle(HTTStyle(.muted))
                    }
                } else if let status = controller.statusMessage {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(HTTStyle(.muted))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let report = controller.report {
                    reportSummarySection(report)
                } else if !controller.isScanning {
                    Text(isManagementAllowed
                         ? "지금 점검을 눌러 중복 파일과 오래된 설치 파일을 확인하세요."
                         : "Mac 관리를 켜고 지금 바로 저장 공간을 점검할 수 있습니다.")
                        .font(.callout)
                        .foregroundStyle(HTTStyle(.muted))
                        .fixedSize(horizontal: false, vertical: true)
                }

                secondarySettingsDisclosure
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .accessibilityLabel("저장 공간 점검")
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

    @ViewBuilder
    private var primaryActionSection: some View {
        if isManagementAllowed {
            Button {
                controller.runScanNow()
            } label: {
                HStack(spacing: 6) {
                    if controller.isScanning {
                        ProgressView()
                            .controlSize(.small)
                        Text("점검 중")
                    } else {
                        Label("지금 점검", systemImage: "magnifyingglass")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(controller.isScanning)
            .accessibilityLabel("지금 점검")
        } else {
            Button {
                guard canEnableAndScan else { return }
                BTNIntegration.shared.isManagementEnabled = true
                controller.runScanNow()
            } label: {
                Label("Mac 관리 켜고 점검", systemImage: "power")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canEnableAndScan || controller.isScanning)
            .accessibilityLabel("Mac 관리 켜고 점검")
        }
    }

    private var scopeRow: some View {
        Text("점검 범위: \(controller.rootURL.lastPathComponent) 폴더 · 앱 저장 공간")
            .font(.caption)
            .foregroundStyle(HTTStyle(.muted))
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func reportSummarySection(_ report: FileCareReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if report.partial {
                skippedWarningSection(report)
            }

            topFindingBanner(report)
            volumeBanner(report.volume)

            if !controller.isCleanupAllowed {
                Text("항목을 휴지통으로 옮기거나 자동 안전 정리를 쓰려면 Mac 관리 설정에서 정리 기능을 켜세요.")
                    .font(.caption)
                    .foregroundStyle(HTTStyle(.warn))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !report.duplicateGroups.isEmpty {
                DisclosureGroup(
                    "중복 파일 (\(report.duplicateGroups.count)묶음)",
                    isExpanded: $isDuplicatesExpanded
                ) {
                    duplicateSection(report.duplicateGroups)
                        .padding(.top, 4)
                }
                .accessibilityLabel("중복 파일 \(report.duplicateGroups.count)묶음")
            }

            if !report.oldInstallers.isEmpty {
                DisclosureGroup(
                    "오래된 설치 파일 (\(report.oldInstallers.count)개)",
                    isExpanded: $isInstallersExpanded
                ) {
                    itemSection(
                        items: report.oldInstallers,
                        showAll: $showAllInstallers,
                        allowTrash: true
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("오래된 설치 파일 \(report.oldInstallers.count)개")
            }

            if !report.largeFiles.isEmpty {
                DisclosureGroup(
                    "큰 파일 100 MB 이상 (\(report.largeFiles.count)개)",
                    isExpanded: $isLargeFilesExpanded
                ) {
                    itemSection(
                        items: report.largeFiles,
                        showAll: $showAllLarge,
                        allowTrash: true
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("큰 파일 100 MB 이상 \(report.largeFiles.count)개")
            }

            if !report.folderBreakdown.isEmpty {
                DisclosureGroup(
                    "폴더별 용량 (\(report.folderBreakdown.count)개)",
                    isExpanded: $isFoldersExpanded
                ) {
                    itemSection(
                        items: report.folderBreakdown,
                        showAll: $showAllFolders,
                        allowTrash: false
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("폴더별 용량 \(report.folderBreakdown.count)개")
            }

            let verifiedCaches = report.appCaches.filter { $0.note == nil }
            let unverifiedCaches = report.appCaches.filter { $0.note != nil }

            if !verifiedCaches.isEmpty {
                DisclosureGroup(
                    "앱별 캐시 크기 (\(verifiedCaches.count)개)",
                    isExpanded: $isCachesExpanded
                ) {
                    itemSection(
                        items: verifiedCaches,
                        showAll: $showAllCaches,
                        allowTrash: false
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("앱별 캐시 크기 \(verifiedCaches.count)개")
            }

            if !unverifiedCaches.isEmpty {
                DisclosureGroup(
                    "미확인 캐시 (\(unverifiedCaches.count)개)",
                    isExpanded: $isUnverifiedCachesExpanded
                ) {
                    itemSection(
                        items: unverifiedCaches,
                        showAll: $showAllCaches,
                        allowTrash: false
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("미확인 캐시 \(unverifiedCaches.count)개")
            }

            if !report.leftoverCandidates.isEmpty {
                DisclosureGroup(
                    "삭제된 앱 잔여물 추정 (\(report.leftoverCandidates.count)개)",
                    isExpanded: $isLeftoversExpanded
                ) {
                    itemSection(
                        items: report.leftoverCandidates,
                        showAll: $showAllLeftovers,
                        allowTrash: false
                    )
                    .padding(.top, 4)
                }
                .accessibilityLabel("삭제된 앱 잔여물 추정 \(report.leftoverCandidates.count)개")
            }
        }
    }

    @ViewBuilder
    private func skippedWarningSection(_ report: FileCareReport) -> some View {
        let accessDeniedCount = report.skippedCount(for: .accessDenied)
        let vanishedCount = report.skippedCount(for: .vanished)
        let otherCount = report.skippedCount(for: .other)
        VStack(alignment: .leading, spacing: 6) {
            if accessDeniedCount > 0 {
                Text("접근 권한이 없어 \(accessDeniedCount)개 경로를 건너뛰었습니다(전체 건너뜀 \(report.skippedCount)개).")
                    .font(.caption)
                    .foregroundStyle(HTTStyle(.warn))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("폴더 다시 선택") {
                        controller.chooseRootFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("다시 점검") {
                        controller.runScanNow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.isScanning)

                    Button("파일 및 폴더 설정") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)

                    if report.skippedEntries.contains(where: { $0.reason == .accessDenied && $0.path.contains("/Library/") }) {
                        Button("전체 디스크 접근 권한") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            } else {
                let notes = [
                    vanishedCount > 0 ? "사라진 파일 \(vanishedCount)개" : nil,
                    otherCount > 0 ? "기타 \(otherCount)개" : nil
                ].compactMap { $0 }
                let detailNote = notes.isEmpty ? "" : " (" + notes.joined(separator: " · ") + ")"
                Text("일부 항목(\(report.skippedCount)개)을 건너뛰었습니다\(detailNote).")
                    .font(.caption)
                    .foregroundStyle(HTTStyle(.warn))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !report.skippedEntries.isEmpty {
                let sampleNote = report.skippedCount > report.skippedEntries.count
                    ? " (표시 \(report.skippedEntries.count)개 / 전체 \(report.skippedCount)개)"
                    : " (\(report.skippedEntries.count)개)"
                DisclosureGroup("건너뛴 경로 상세\(sampleNote)", isExpanded: $isSkippedDetailsExpanded) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(report.skippedEntries) { entry in
                            let detailSuffix = entry.detail.map { " — \($0)" } ?? ""
                            Text("• [\(entry.reason.koreanLabel)] \(entry.path)\(detailSuffix)")
                                .font(.caption2)
                                .foregroundStyle(HTTStyle(.muted))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 2)
                }
                .font(.caption)
            }
        }
    }

    private func topFindingBanner(_ report: FileCareReport) -> some View {
        let dupCount = report.duplicateGroups.count
        let installerCount = report.oldInstallers.count
        let largeCount = report.largeFiles.count

        let summaryText: String
        if dupCount == 0 && installerCount == 0 && largeCount == 0 {
            summaryText = "정리할 큰 항목이 없습니다."
        } else {
            summaryText = "중복 파일 \(dupCount)묶음 · 오래된 설치 파일 \(installerCount)개 · 큰 파일 \(largeCount)개를 찾았습니다."
        }

        return Text(summaryText)
            .font(.callout.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func volumeBanner(_ volume: FileCareVolumeInfo) -> some View {
        HStack(spacing: 6) {
            Text("남은 디스크 공간: \(DiagnosticEngine.formatBytes(UInt64(clamping: volume.availableBytes)))")
                .font(.caption.weight(.medium))
            Text("· \(volume.status.koreanLabel)")
                .font(.caption)
                .foregroundStyle(
                    volume.status == .critical
                        ? HTTStyle(.danger)
                        : (volume.status == .warning ? HTTStyle(.warn) : HTTStyle(.muted))
                )
        }
    }

    private func itemSection(
        items: [FileCareItem],
        showAll: Binding<Bool>,
        allowTrash: Bool
    ) -> some View {
        let displayed = showAll.wrappedValue ? items : Array(items.prefix(defaultLimit))
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(displayed) { item in
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note = item.note {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(HTTStyle(.muted))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Text(DiagnosticEngine.formatBytes(UInt64(clamping: item.sizeBytes)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(HTTStyle(.muted))
                    Button("Finder에서 보기") {
                        controller.revealInFinder(path: item.path)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)

                    if allowTrash {
                        Button("휴지통으로 이동") {
                            controller.requestTrash(item: item)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(!isManagementAllowed || !controller.isCleanupAllowed)
                    }
                }
            }
            if items.count > defaultLimit {
                Button(showAll.wrappedValue ? "접기" : "모두 보기 (\(items.count)개)") {
                    showAll.wrappedValue.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }

    private func duplicateSection(_ groups: [FileCareDuplicateGroup]) -> some View {
        let displayed = showAllDuplicates ? groups : Array(groups.prefix(defaultLimit))
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(displayed) { group in
                VStack(alignment: .leading, spacing: 4) {
                    Text("중복 용량: \(DiagnosticEngine.formatBytes(UInt64(clamping: group.wastedBytes))) (\(group.files.count)개 동일)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(HTTStyle(.warn))
                    if let keeper = group.files.first {
                        ForEach(group.files) { file in
                            HStack(alignment: .top, spacing: 8) {
                                Text(file.id == keeper.id ? "[보존] \(file.name)" : file.name)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button("Finder에서 보기") {
                                    controller.revealInFinder(path: file.path)
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)

                                if file.id != keeper.id {
                                    Button("휴지통으로 이동") {
                                        controller.requestTrash(
                                            item: file,
                                            keeper: keeper,
                                            sha256: group.sha256
                                        )
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                    .disabled(!isManagementAllowed || !controller.isCleanupAllowed)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            if groups.count > defaultLimit {
                Button(showAllDuplicates ? "접기" : "모두 보기 (\(groups.count)묶음)") {
                    showAllDuplicates.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }

    private var secondarySettingsDisclosure: some View {
        DisclosureGroup("기타 설정", isExpanded: $isSettingsExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("검사 폴더: \(controller.rootURL.path)")
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.muted))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("폴더 선택") {
                        controller.chooseRootFolder()
                    }
                    .disabled(controller.isScanning)
                }

                Toggle("예약 안전 정리 (자동 검사 완료 시)", isOn: $controller.isAutoSafeCleanupEnabled)
                    .toggleStyle(.checkbox)
                    .disabled(!isManagementAllowed || !controller.isAutoScanEnabled || !controller.isCleanupAllowed)

                if controller.isAutoSafeCleanupEnabled {
                    Text("자동 반복 검사가 부분 결과 없이 완료될 때만 저위험·휴지통 복구 가능 항목만 안전 정리합니다.")
                        .font(.caption2)
                        .foregroundStyle(HTTStyle(.muted))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("JSON 복사") {
                        controller.copyJSONReport()
                    }
                    .disabled(controller.report == nil)
                    Spacer()
                    if let next = controller.nextRunAt, controller.isAutoScanEnabled {
                        Text("다음 자동 점검: \(next.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(HTTStyle(.muted))
                    }
                }
            }
            .padding(.top, 6)
        }
        .accessibilityLabel("기타 설정")
    }
}
