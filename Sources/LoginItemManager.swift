import Foundation
import ServiceManagement

/// SMAppService.mainApp 기반 '로그인 시 자동 시작'.
/// - /Applications에 설치된 경우에만 등록한다.
/// - 최초 실행 시 1회 기본 등록(사용자가 설치 시 직접 승인). 이후에는 사용자가 메뉴에서
///   명시적으로 바꿀 때만 register/unregister 하며, 매 실행마다 재등록하지 않는다.
/// - 사용자가 시스템 설정에서 끈 경우(notRegistered)도 그 선택을 존중한다.
@MainActor
final class LoginItemManager {
    private static let preferenceKey = "LoginItemEnabledPreference"
    private let service = SMAppService.mainApp
    private(set) var lastError: String?
    /// 화면에 보여도 되는 실패 원인(경로·계정 등 원문 오류는 담지 않는다). 없으면 nil.
    private(set) var userFailureReason: String?
    private(set) var menuStatus: SMAppService.Status = .notRegistered
    private(set) var menuStatusDescription = "확인 중"
    private var isRefreshingMenuStatus = false

    var isInstalledInApplications: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path.hasPrefix("/Applications/")
    }

    var status: SMAppService.Status { service.status }

    /// 사용자의 마지막 명시적 선택(최초 실행 전에는 nil)
    var preference: Bool? {
        UserDefaults.standard.object(forKey: Self.preferenceKey) as? Bool
    }

    var statusDescription: String {
        statusDescription(for: service.status)
    }

    /// Menu rendering must not wait for ServiceManagement's synchronous IPC.
    /// Only display snapshots change here; registration and consent stay live.
    func refreshMenuStatus(completion: (() -> Void)? = nil) {
        guard !isRefreshingMenuStatus else { return }
        isRefreshingMenuStatus = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = SMAppService.mainApp.status
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyReadStatus(status)
                self.isRefreshingMenuStatus = false
                completion?()
            }
        }
    }

    /// 실제 상태를 즉시 다시 읽는다(사용자 클릭 직후용).
    func reloadStatusNow() {
        applyReadStatus(service.status)
    }

    private func applyReadStatus(_ status: SMAppService.Status) {
        menuStatus = status
        menuStatusDescription = statusDescription(for: status)
        // 켜졌거나 승인 대기로 바뀌었으면 이전 등록 실패 표시는 해소한다.
        if status == .enabled || status == .requiresApproval {
            lastError = nil
            userFailureReason = nil
        }
    }

    /// 사용자가 ‘자동 시작 켜기’를 눌렀을 때만 호출한다. 기존 토글과 같은 setEnabled(true) 경로를 쓰고 실제 상태를 다시 읽는다.
    func enableByUserClick() {
        guard isInstalledInApplications else {
            lastError = "not-installed"
            userFailureReason = "한툴이 응용 프로그램 폴더에 없어 등록할 수 없습니다. 옮긴 뒤 다시 켜 주세요."
            return
        }
        setEnabled(true)
        let status = service.status
        applyReadStatus(status)
        if lastError == nil, status != .enabled, status != .requiresApproval {
            lastError = "still-off"
            userFailureReason = "등록을 요청했지만 macOS가 켜짐으로 바꾸지 않았습니다. 구체적인 원인은 확인되지 않았습니다."
        }
    }

    /// 사용자가 스위치를 꺼서 해제할 때만 호출한다. 기존 setEnabled(false) 경로를 쓰고 실제 상태를 다시 읽는다.
    func disableByUserClick() {
        setEnabled(false)
        applyReadStatus(service.status)
        if lastError == nil, menuStatus == .enabled {
            lastError = "still-on"
            userFailureReason = "자동 시작을 끄려 했지만 macOS가 켜짐으로 유지했습니다. 구체적인 원인은 확인되지 않았습니다."
        }
    }

    private func statusDescription(for status: SMAppService.Status) -> String {
        if !isInstalledInApplications {
            return "한툴을 응용 프로그램 폴더로 옮겨 주세요"
        }
        switch status {
        case .enabled: return "켜짐"
        case .requiresApproval: return "승인 필요: 시스템 설정 > 일반 > 로그인 항목에서 허용하세요"
        case .notRegistered: return "꺼짐"
        case .notFound: return "등록 정보를 찾을 수 없음"
        @unknown default: return "알 수 없는 상태"
        }
    }

    /// 실행 시 1회 호출. 최초 실행이면 기본값(켜짐)으로 한 번만 등록한다.
    func applyInitialDefaultIfNeeded() {
        guard isInstalledInApplications else { return }
        guard preference == nil else { return }
        UserDefaults.standard.set(true, forKey: Self.preferenceKey)
        if service.status != .enabled {
            register()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isInstalledInApplications else { return }
        UserDefaults.standard.set(enabled, forKey: Self.preferenceKey)
        if enabled {
            register()
        } else {
            unregister()
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func register() {
        do {
            try service.register()
            lastError = nil
        } catch {
            lastError = "로그인 항목 등록 실패"
            userFailureReason = Self.userFacingReason(for: error)
        }
    }

    private func unregister() {
        do {
            try service.unregister()
            lastError = nil
        } catch {
            lastError = "로그인 항목 해제 실패"
            userFailureReason = "자동 시작을 끄지 못했습니다. 구체적인 원인은 확인되지 않았습니다."
        }
    }

    /// 원문 오류(경로·사용자 정보 포함 가능)는 노출하지 않고 확인된 코드만 쉬운 원인으로 바꾼다.
    private static func userFacingReason(for error: Error) -> String {
        let ns = error as NSError
        let isServiceManagement = ns.domain.contains("ServiceManagement") || ns.domain.contains("SMAppService")
        guard isServiceManagement else {
            return "등록하지 못했습니다. 구체적인 원인은 확인되지 않았습니다. 다시 시도해 주세요."
        }
        switch ns.code {
        case 10:
            return "시스템 설정에서 한툴의 로그인 항목이 꺼져 있습니다. 시스템 설정에서 허용해 주세요."
        case 3:
            return "macOS가 등록 권한을 허용하지 않았습니다. 시스템 설정 > 일반 > 로그인 항목에서 확인해 주세요."
        case 2, 4:
            return "앱 서명 확인에 실패했습니다. 한툴을 다시 설치한 뒤 시도해 주세요."
        default:
            return "macOS가 등록을 거부했습니다(코드 \(ns.code)). 다시 시도해 주세요."
        }
    }
}
