import Foundation
import Darwin

// Detail layer of the diagnostic trace (see Diagnostics.swift for the storage rules). Fixed vocabulary and bounded
// numbers, plus two masked forms built by `DiagMask` before anything is stored: the error sentence and request
// addresses (host, known path words, query NAMES). Query values, signed path parts, cookie values, local paths,
// stderr and job titles are never stored or exported.

// MARK: - Fixed vocabulary

/// The concrete way one run worked (analysis strategy, transfer strategy, independent executor, local step).
enum DiagMethod: String {
    case ytdlpDefault = "ytdlp_default", ytdlpStable = "ytdlp_stable"
    case browserDiscovery = "browser_discovery", browserPrimaryVideo = "browser_primary_video"
    case adaptive, sequential, stableAdaptive = "stable_adaptive"
    case integrated, liveRecord = "live_record", subtitlesOnly = "subtitles_only"
    case publish, inspect, webkitFile = "webkit_file"
    case execAddoncrop = "exec_addoncrop", execFetchv = "exec_fetchv", execFlixmate = "exec_flixmate"
    case execMax = "exec_max", execDownie = "exec_downie", execHantool = "exec_hantool"

    init(_ s: AnalysisStrategy) {
        switch s {
        case .ytdlpDefault: self = .ytdlpDefault
        case .ytdlpStable: self = .ytdlpStable
        case .browserDiscovery: self = .browserDiscovery
        case .browserPrimaryVideo: self = .browserPrimaryVideo
        }
    }
    init(_ s: TransferStrategy) {
        switch s {
        case .adaptive: self = .adaptive
        case .sequential: self = .sequential
        case .stableAdaptive: self = .stableAdaptive
        }
    }
    init(_ e: TechniqueExecutorID) {
        switch e {
        case .addoncrop: self = .execAddoncrop
        case .fetchv: self = .execFetchv
        case .flixmate: self = .execFlixmate
        case .max: self = .execMax
        case .downie: self = .execDownie
        case .hantool: self = .execHantool
        }
    }

    var label: String {
        switch self {
        case .ytdlpDefault: return "분석: 기본 엔진"
        case .ytdlpStable: return "분석: 안정판 엔진"
        case .browserDiscovery: return "분석: 내장 브라우저 탐색"
        case .browserPrimaryVideo: return "분석: 내장 브라우저 주 영상"
        case .adaptive: return "전송: 적응형 고속"
        case .sequential: return "전송: 단일 순차"
        case .stableAdaptive: return "전송: 안정판 엔진"
        case .integrated: return "분석·전송 통합"
        case .liveRecord: return "실시간 녹화"
        case .subtitlesOnly: return "자막만 받기"
        case .publish: return "저장 폴더로 옮기기"
        case .inspect: return "완료 검사"
        case .webkitFile: return "웹페이지 파일 저장"
        case .execAddoncrop: return "실행기: 주소 정리·직접 받기"
        case .execFetchv: return "실행기: 조각 병렬 받기"
        case .execFlixmate: return "실행기: FFmpeg 받기"
        case .execMax: return "실행기: 페이지 재생 관찰"
        case .execDownie: return "실행기: 사이트 추출기"
        case .execHantool: return "실행기: HanTool 복구 엔진"
        }
    }

    /// Runs of the engine itself (it reports neither per-request timings nor fragment positions).
    var isEngine: Bool {
        switch self {
        case .ytdlpDefault, .ytdlpStable, .adaptive, .sequential, .stableAdaptive, .integrated, .liveRecord, .subtitlesOnly,
             .execDownie, .browserDiscovery, .browserPrimaryVideo: return true
        default: return false
        }
    }
}

enum DiagRoute: String {
    case direct, assist, local
    var label: String {
        switch self {
        case .direct: return "직접 연결"
        case .assist: return "연결 도움"
        case .local: return "이 Mac 안에서 처리"
        }
    }
}

enum DiagResult: String {
    case success, failed, cancelled, timeout, delegated, lost, protected
    case notRun = "not_run"
    var label: String {
        switch self {
        case .success: return "성공"
        case .failed: return "실패"
        case .cancelled: return "중단"
        case .timeout: return "시간 초과"
        case .delegated: return "다음 방식으로 넘김"
        case .lost: return "다른 확인이 먼저 성공해 취소"
        case .protected: return "보호된 콘텐츠로 중단"
        case .notRun: return "미실행"
        }
    }
}

enum DiagReason: String, CaseIterable {
    // Which route a run used and why
    case defaultSetting = "default_setting", jobRoute = "job_route", assistPinned = "assist_pinned"
    case dependencyPlan = "dependency_plan", assistChecksFailed = "assist_checks_failed", userDirectChoice = "user_direct_choice"
    case executorDirectOnly = "executor_direct_only", localWork = "local_work"
    // Moving to another way
    case analysisFailed = "analysis_failed", transferFailed = "transfer_failed", assistSilentExit = "assist_silent_exit"
    case inspectionDefect = "inspection_defect", integratedDelegated = "integrated_delegated", integratedFailed = "integrated_failed"
    case generalFailed = "general_failed", executorFailed = "executor_failed", kindRoute = "kind_route"
    case kindRouteFailed = "kind_route_failed", directTimeoutOrReset = "direct_timeout_or_reset", directFailure = "direct_failure", chainStopped = "chain_stopped"
    // Trying again
    case connectionReset = "connection_reset", assistExtraServers = "assist_extra_servers"
    case userRetry = "user_retry", userResume = "user_resume", userSubtitleRetry = "user_subtitle_retry", userRepublish = "user_republish"
    // Assist recovery that was not done
    case recoverAddressRedacted = "recover_address_redacted", recoverOtherFailure = "recover_other_failure"
    case recoverAuth = "recover_auth", recoverHTTPError = "recover_http_error", recoverOtherRefusals = "recover_other_refusals"
    case recoverNothingNew = "recover_nothing_new", recoverRoundLimit = "recover_round_limit", recoverHostLimit = "recover_host_limit"
    // Ended before anything ran
    case helperFailed = "helper_failed", helperNotReady = "helper_not_ready", helperRestarted = "helper_restarted"
    case policyNotConfirmed = "policy_not_confirmed", sessionMismatch = "session_mismatch", loginSessionEnded = "login_session_ended"
    case loginSiteUnknown = "login_site_unknown", storeUnknown = "store_unknown", tooManyHosts = "too_many_hosts"
    case invalidHosts = "invalid_hosts", hostBudget = "host_budget", hostAllowFailed = "host_allow_failed"
    case workDirectoryFailed = "work_directory_failed", noFormatSelected = "no_format_selected", addressRedacted = "address_redacted"
    case methodUnavailable = "method_unavailable", toolMissing = "tool_missing", resolverFailed = "resolver_failed"
    case appRestarted = "app_restarted"
    // Stopped
    case userPause = "user_pause", userCancel = "user_cancel", userDelete = "user_delete", appQuit = "app_quit"
    case raceWon = "race_won", raceProtected = "race_protected", raceCleanup = "race_cleanup"
    case addressFound = "address_found", other

    var label: String {
        switch self {
        case .defaultSetting: return "앱의 연결 설정"
        case .jobRoute: return "이 작업에 정해진 연결"
        case .assistPinned: return "이 작업은 연결 도움으로 고정"
        case .dependencyPlan: return "분석 때 확인한 추가 서버가 있어 연결 도움 사용"
        case .assistChecksFailed: return "연결 도움으로 한 확인이 모두 실패해 이번 확인만 직접 연결로 전환"
        case .userDirectChoice: return "사용자가 직접 연결을 선택"
        case .executorDirectOnly: return "이 실행기는 직접 연결만 사용"
        case .localWork: return "네트워크를 쓰지 않는 단계"
        case .analysisFailed: return "분석 실패로 다음 분석 방식으로 전환"
        case .transferFailed: return "전송 실패로 다음 전송 방식으로 전환"
        case .assistSilentExit: return "연결 도움 실행이 결과 없이 끝나 다음 방식으로 전환"
        case .inspectionDefect: return "완료 검사에서 문제가 확인되어 다시 받음"
        case .integratedDelegated: return "통합 방식이 분리 방식으로 넘김"
        case .integratedFailed: return "통합 방식 실패로 분리 방식으로 전환"
        case .generalFailed: return "기본 방식 실패로 독립 실행기로 전환"
        case .executorFailed: return "실행기 실패로 다음 실행기로 전환"
        case .kindRoute: return "파일 종류에 맞는 방식으로 먼저 시작"
        case .kindRouteFailed: return "종류별 방식 실패로 기본 방식으로 전환"
        case .directTimeoutOrReset: return "직접 연결 시간 초과·끊김으로 연결 도움으로 전환"
        case .directFailure: return "직접 연결 실패로 연결 도움으로 전환"
        case .chainStopped: return "더 전환하지 않고 종료"
        case .connectionReset: return "서버가 연결을 끊어 자동 재시도"
        case .assistExtraServers: return "연결 도움이 막은 추가 서버를 허용하고 자동 재시도"
        case .userRetry: return "사용자가 다시 시도"
        case .userResume: return "사용자가 재개"
        case .userSubtitleRetry: return "사용자가 자막만 다시 시도"
        case .userRepublish: return "사용자가 저장만 다시 시도"
        case .recoverAddressRedacted: return "자동 허용 안 함: 저장된 주소가 불완전함"
        case .recoverOtherFailure: return "자동 허용 안 함: 서버 차단만으로 설명되지 않는 실패"
        case .recoverAuth: return "자동 허용 안 함: 로그인·권한 문제로 보임"
        case .recoverHTTPError: return "자동 허용 안 함: 서버가 오류 응답을 보냄"
        case .recoverOtherRefusals: return "자동 허용 안 함: 다른 이유로 막힌 연결이 있음"
        case .recoverNothingNew: return "자동 허용 안 함: 새로 허용할 서버가 없음"
        case .recoverRoundLimit: return "자동 허용 안 함: 재시도 한도 도달"
        case .recoverHostLimit: return "자동 허용 안 함: 추가 서버 수 한도 초과"
        case .helperFailed: return "연결 도움 시작 실패"
        case .helperNotReady: return "연결 도움이 준비되지 않음"
        case .helperRestarted: return "기다리는 동안 연결 도움이 다시 시작됨"
        case .policyNotConfirmed: return "연결 도움이 주소 허용을 확인하지 못함"
        case .sessionMismatch: return "브라우저 저장소와 연결 방식이 맞지 않음"
        case .loginSessionEnded: return "로그인 세션이 끝남"
        case .loginSiteUnknown: return "로그인 사이트를 확인할 수 없음"
        case .storeUnknown: return "이전 버전 작업의 로그인 저장소를 알 수 없음"
        case .tooManyHosts: return "추가 서버 목록이 제한을 넘음"
        case .invalidHosts: return "추가 서버 주소가 올바르지 않음"
        case .hostBudget: return "추가 서버 자동 허용 한도 초과"
        case .hostAllowFailed: return "추가 서버 허용을 전달하지 못함"
        case .workDirectoryFailed: return "작업 폴더를 만들지 못함"
        case .noFormatSelected: return "선택한 형식을 확인할 수 없음"
        case .addressRedacted: return "보안상 주소 일부가 저장되지 않아 시작하지 않음"
        case .methodUnavailable: return "이 방식을 쓸 수 없음"
        case .toolMissing: return "실행 파일을 찾을 수 없음"
        case .resolverFailed: return "페이지에서 영상 주소를 찾지 못함"
        case .appRestarted: return "앱이 종료되어 중단됨(다시 실행 때 확인)"
        case .userPause: return "사용자가 일시 정지"
        case .userCancel: return "사용자가 취소"
        case .userDelete: return "사용자가 삭제"
        case .appQuit: return "앱 종료"
        case .raceWon: return "다른 확인이 먼저 성공"
        case .raceProtected: return "다른 확인에서 보호된 콘텐츠로 판정"
        case .raceCleanup: return "하위 프로세스 정리 문제로 중단"
        case .addressFound: return "페이지에서 영상 주소를 찾아 형식 확인으로 진행"
        case .other: return "그 밖의 이유"
        }
    }

    /// Fixed product sentences of the assist recovery verdict → code.
    static func recoveryStop(_ why: String) -> DiagReason {
        let table: [(String, DiagReason)] = [
            ("주소의 일부", .recoverAddressRedacted), ("설명되지", .recoverOtherFailure), ("로그인", .recoverAuth),
            ("오류 응답", .recoverHTTPError), ("다른 이유로", .recoverOtherRefusals), ("새로 허용할", .recoverNothingNew),
            ("재시도 한도", .recoverRoundLimit), ("자동 허용 한도", .recoverHostLimit)]
        return table.first { why.contains($0.0) }?.1 ?? .other
    }
}

/// Concrete, value-free error descriptions. Chosen from typed codes first, then from fixed phrases.
enum DiagCause: String, CaseIterable {
    case diskFull = "disk_full", permissionDenied = "permission_denied", readOnlyVolume = "read_only_volume", ioError = "io_error"
    case writeFailed = "write_failed", publishSourceMissing = "publish_source_missing", publishUnsafe = "publish_unsafe"
    case destinationNotWritable = "destination_not_writable", publishCopyFailed = "publish_copy_failed"
    case publishRenameFailed = "publish_rename_failed", tooManyNames = "too_many_names"
    case drm = "drm_protected", loginRequired = "login_required", accessDenied = "access_denied", rateLimited = "rate_limited"
    case geoBlocked = "geo_blocked", privateVideo = "private_video", removedVideo = "removed_video", ageLimited = "age_limited"
    case botCheck = "bot_check", notFound = "not_found", serverError = "server_error", otherHTTP = "other_http"
    case proxyRefused = "proxy_refused", tlsCertificate = "tls_certificate", tlsFailed = "tls_failed", dnsFailed = "dns_failed"
    case connectionReset = "connection_reset", connectionRefused = "connection_refused", unreachable, brokenEarly = "broken_early"
    case timedOut = "timed_out", engineTimeout = "engine_timeout"
    case fragmentMissing = "fragment_missing", sizeMismatch = "size_mismatch", shortDuration = "short_duration", sourceChanged = "source_changed"
    case rangeUnsupported = "range_unsupported", notMedia = "not_media", encryptedPlaylist = "encrypted_playlist", livePlaylist = "live_playlist"
    case frozenSilent = "frozen_silent", freezeCheckIncomplete = "freeze_check_incomplete", decodeFailed = "decode_failed"
    case decodeTimeout = "decode_timeout", structureUnreadable = "structure_unreadable", trackMissing = "track_missing"
    case codecMismatch = "codec_mismatch", completenessUnknown = "completeness_unknown", emptyFile = "empty_file"
    case mergeFailed = "merge_failed", converterFailed = "converter_failed", formatUnavailable = "format_unavailable"
    case formatChanged = "format_changed", unsupportedSite = "unsupported_site", noVideoFound = "no_video_found"
    case browserRequired = "browser_required", scriptRuntime = "script_runtime", pageLoadFailed = "page_load_failed"
    case pageChanged = "page_changed", extractorBroken = "extractor_broken", inspectionIncomplete = "inspection_incomplete"
    case toolMissing = "tool_missing", spawnFailed = "spawn_failed", killedBySignal = "killed_by_signal", abnormalExit = "abnormal_exit"
    case handshakeMissing = "handshake_missing", cleanupIncomplete = "cleanup_incomplete", resultUntrusted = "result_untrusted"

    var label: String {
        switch self {
        case .diskFull: return "저장 공간 부족"
        case .permissionDenied: return "파일·폴더 접근 권한 없음"
        case .readOnlyVolume: return "읽기 전용 저장 장치"
        case .ioError: return "저장 장치 입출력 오류"
        case .writeFailed: return "파일 쓰기 실패"
        case .publishSourceMissing: return "옮길 완성 파일을 찾을 수 없음"
        case .publishUnsafe: return "완성 파일이 안전 조건을 만족하지 않음"
        case .destinationNotWritable: return "저장 폴더에 쓸 수 없음"
        case .publishCopyFailed: return "저장 폴더로 복사 실패"
        case .publishRenameFailed: return "저장 폴더에서 이름 확정 실패"
        case .tooManyNames: return "같은 이름의 파일이 너무 많음"
        case .drm: return "DRM 등으로 보호된 콘텐츠"
        case .loginRequired: return "로그인이 필요함"
        case .accessDenied: return "서버가 접근을 거부함"
        case .rateLimited: return "요청이 많아 서버가 거절함"
        case .geoBlocked: return "지역 제한"
        case .privateVideo: return "비공개 영상"
        case .removedVideo: return "삭제되었거나 볼 수 없는 영상"
        case .ageLimited: return "연령 확인 필요"
        case .botCheck: return "서버가 자동 접속 여부 확인을 요구함"
        case .notFound: return "주소에 파일이나 페이지가 없음"
        case .serverError: return "서버 내부 오류 응답"
        case .otherHTTP: return "그 밖의 HTTP 오류 응답"
        case .proxyRefused: return "연결 도움(프록시) 경로에서 거절됨"
        case .tlsCertificate: return "서버 인증서를 확인하지 못함"
        case .tlsFailed: return "보안 연결(TLS) 실패"
        case .dnsFailed: return "서버 이름을 찾지 못함(DNS)"
        case .connectionReset: return "서버나 중간 장비가 연결을 끊음"
        case .connectionRefused: return "서버가 연결을 거부함"
        case .unreachable: return "네트워크나 서버에 닿지 못함"
        case .brokenEarly: return "응답이 끝나기 전에 연결이 끊김"
        case .timedOut: return "서버 응답 시간 초과"
        case .engineTimeout: return "실행 제한 시간 초과"
        case .fragmentMissing: return "영상 조각을 받지 못함"
        case .sizeMismatch: return "받은 크기가 예상 크기와 다름"
        case .shortDuration: return "받은 영상 길이가 예상보다 짧음"
        case .sourceChanged: return "받는 도중 서버의 원본이 바뀜"
        case .rangeUnsupported: return "서버가 구간 받기를 지원하지 않음"
        case .notMedia: return "영상 대신 문서·이미지가 내려옴"
        case .encryptedPlaylist: return "암호화된 재생목록"
        case .livePlaylist: return "실시간 재생목록이라 이 방식으로 받지 않음"
        case .frozenSilent: return "화면과 소리가 중간부터 끝까지 멈춰 있음"
        case .freezeCheckIncomplete: return "화면 정지·무음 검사를 마치지 못함"
        case .decodeFailed: return "영상 재생(디코딩) 검사 실패: 손상 또는 잘림"
        case .decodeTimeout: return "완료 검사 시간 초과"
        case .structureUnreadable: return "영상 구조를 읽을 수 없음"
        case .trackMissing: return "필요한 영상·음성 트랙이 없음"
        case .codecMismatch: return "선택한 화질·코덱과 결과가 다름"
        case .completenessUnknown: return "끝까지 받았는지 확인할 근거가 없음"
        case .emptyFile: return "결과 파일이 비어 있음"
        case .mergeFailed: return "영상·음성 합치기 실패"
        case .converterFailed: return "FFmpeg 처리 실패"
        case .formatUnavailable: return "선택한 형식을 받을 수 없음"
        case .formatChanged: return "분석 뒤 서버의 형식 정보가 바뀜"
        case .unsupportedSite: return "지원하지 않는 주소"
        case .noVideoFound: return "받을 영상을 찾지 못함"
        case .browserRequired: return "브라우저에서 열어야 하는 페이지"
        case .scriptRuntime: return "페이지 스크립트 처리 실패"
        case .pageLoadFailed: return "페이지를 불러오지 못함"
        case .pageChanged: return "다른 페이지로 이동됨"
        case .extractorBroken: return "사이트 응답에서 영상 정보를 읽지 못함"
        case .inspectionIncomplete: return "완료 검사를 마치지 못함"
        case .toolMissing: return "필요한 도구를 찾을 수 없음"
        case .spawnFailed: return "실행 파일을 시작하지 못함"
        case .killedBySignal: return "도구가 신호로 강제 종료됨"
        case .abnormalExit: return "도구가 결과 없이 비정상 종료됨"
        case .handshakeMissing: return "도구의 시작 확인을 받지 못함"
        case .cleanupIncomplete: return "하위 프로세스 정리가 끝나지 않음"
        case .resultUntrusted: return "도구가 알린 결과 파일 정보를 확인하지 못함"
        }
    }

    /// Ordered fixed phrases (engine, executors, app). First match wins; no match = nil ("not classified", never a guess).
    private static let phrases: [(DiagCause, [String])] = [
        (.diskFull, ["no space left", "errno 28", "저장 공간이 부족", "저장 공간을 확보", "disk quota"]),
        (.readOnlyVolume, ["read-only file system", "errno 30"]),
        (.permissionDenied, ["permission denied", "operation not permitted", "errno 13]"]),
        (.ioError, ["input/output error", "errno 5]"]),
        (.frozenSilent, ["화면과 소리가 멈춰", "화면과 소리가 끝까지"]),
        (.freezeCheckIncomplete, ["화면 정지 및 무음"]),
        (.decodeTimeout, ["디코딩 검증 시간", "디코딩 확인 시간", "ffprobe 검증 시간", "ffprobe 확인 시간"]),
        (.decodeFailed, ["디코딩에 실패", "디코딩)하지 못해"]),
        (.structureUnreadable, ["구조를 읽을 수 없", "ffprobe 결과를 해석"]),
        (.codecMismatch, ["코덱(", "선택한 해상도("]),
        (.trackMissing, ["트랙이 없습니다"]),
        (.emptyFile, ["0바이트", "file is empty", "빈 조각"]),
        (.notMedia, ["대신 html", "대신 json", "대신 텍스트", "대신 gif", "대신 jpeg", "대신 png", "대신 webp", "대신 tiff", "대신 pdf",
                     "대신 압축", "문서가 내려", "이미지 형식", "이미지/문서 형식", "페이지·재생목록 주소"]),
        (.shortDuration, ["길이보다 짧", "원본보다 짧", "예상 길이", "영상 길이("]),
        (.sizeMismatch, ["크기와 달라", "크기가 일치하지", "길이가 맞지 않", "길이(", "크기("]),
        (.completenessUnknown, ["완전성을 확인할 수 없", "완전성을 판단할 수 없", "완전성 근거", "빠짐없이", "종료 표시", "조각이 모두 수신"]),
        (.sourceChanged, ["원본 파일이 바뀌"]),
        (.rangeUnsupported, ["구간 받기를 지원하지"]),
        (.formatChanged, ["서버 응답에서 사라", "서버 응답이 달라", "확인할 수 없게 되었"]),
        (.livePlaylist, ["실시간 방송 재생목록", "실시간 방송 목록", "실시간 방송은 이 방식"]),
        (.encryptedPlaylist, ["암호화된", "암호화 재생목록", "encrypted"]),
        (.drm, ["drm"]),
        (.botCheck, ["not a bot", "captcha", "cloudflare", "impersonat"]),
        (.geoBlocked, ["geo restrict", "geo-restrict", "geo block", "your country", "your location", "not available in your"]),
        (.ageLimited, ["confirm your age", "age-restrict", "age restrict", "inappropriate for some"]),
        (.privateVideo, ["private video", "video is private", "members-only", "join this channel"]),
        (.removedVideo, ["has been removed", "video unavailable", "no longer available", "has been terminated", "video is unavailable"]),
        (.rateLimited, ["http error 429", "http 429", "too many requests", "rate-limit", "rate limit"]),
        (.loginRequired, ["http error 401", "http 401", "login required", "log in", "sign in", "로그인이 필요", "account is required", "use --cookies"]),
        (.proxyRefused, ["http error 407", "tunnel connection failed", "proxy error", "proxyerror", "unable to connect to proxy", "연결 도움이 막"]),
        (.accessDenied, ["http error 403", "http 403", "forbidden", "접근을 허용하지"]),
        (.notFound, ["http error 404", "http 404", "http error 410", "http 410", "없는 주소"]),
        (.tlsCertificate, ["certificate", "cert_"]),
        (.dnsFailed, ["name resolution", "nodename nor servname", "name or service not known", "failed to resolve", "getaddrinfo"]),
        (.connectionReset, ["connection reset", "reset by peer", "econnreset", "remote end closed", "connection aborted"]),
        (.connectionRefused, ["connection refused", "econnrefused"]),
        (.unreachable, ["network is unreachable", "network unreachable", "no route to host", "서버에 닿지 못"]),
        (.tlsFailed, ["ssl", "tls", "handshake", "보안 연결을 확인하지"]),
        (.fragmentMissing, ["fragment", "조각을 받지 못", "조각 다운로드", "일부 구간"]),
        (.brokenEarly, ["incompleteread", "incomplete read", "bytes read", "more expected", "ended prematurely", "끝나기 전에 끊", "중간에 멈췄", "중간에 끊겨"]),
        (.timedOut, ["timed out", "timeout", "시간이 초과", "시간 초과"]),
        (.mergeFailed, ["merging", "merger", "합치지 못"]),
        (.converterFailed, ["postprocess", "conversion failed", "mp4로 정리하지", "mp4로 옮기지", "ffmpeg가 이 주소", "ffmpeg exited"]),
        (.formatUnavailable, ["requested format is not available", "requested format not available", "선택한 형식"]),
        (.noVideoFound, ["no video formats", "no video could be found", "no formats", "영상 주소를 찾지 못", "영상을 찾지 못", "형식을 찾지 못",
                         "파일 정보를 찾지 못", "화질을 찾지 못", "파일을 찾지 못했"]),
        (.unsupportedSite, ["unsupported url", "지원하지 않는 주소", "not a valid url"]),
        (.scriptRuntime, ["javascript", "js runtime", "nsig", "signature extraction", "스크립트를 불러"]),
        (.extractorBroken, ["unable to extract", "failed to parse json", "unable to parse", "extractorerror"]),
        (.serverError, ["http error 5", "http 5"]),
        (.otherHTTP, ["http error "]),
        (.toolMissing, ["찾을 수 없어 이 방식", "도구를 찾을 수 없", "ffmpeg를 찾을 수 없"]),
        (.inspectionIncomplete, ["끝까지 검사하지 못", "검증을 마치지 못", "끝까지 검증하지 못"]),
        (.resultUntrusted, ["산출물 정보를 신뢰", "산출물이 일반 파일이", "작업 폴더 밖", "하드링크", "소유자가 올바르지"])
    ]

    private static let byCode: [String: DiagCause] = [
        "drm": .drm, "drm_protected": .drm, "disk_full": .writeFailed, "timeout": .timedOut, "auth_required": .loginRequired,
        "blocked": .rateLimited, "tls_error": .tlsFailed, "source_changed": .sourceChanged, "range_unsupported": .rangeUnsupported,
        "no_formats": .noVideoFound, "extract_empty": .noVideoFound, "browser_required": .browserRequired,
        "engine_missing": .toolMissing, "no_output": .resultUntrusted
    ]

    /// Addresses inside an error text must not steer the choice ("…/login/…"): they are removed before matching.
    static func plain(_ text: String) -> String {
        String(text.prefix(4000)).lowercased()
            .replacingOccurrences(of: "[a-z][a-z0-9+.-]*://\\S+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "/(users|private|volumes|var|tmp)/\\S+", with: " ", options: .regularExpression)
    }

    static func classify(code: String?, httpStatus: Int?, texts: [String?]) -> DiagCause? {
        let text = plain(texts.compactMap { $0 }.joined(separator: " "))
        if let status = httpStatus {
            // The typed status is certain; only a more specific phrase about the same refusal is preferred.
            let hit = phrases.first { p in p.1.contains { text.contains($0) } }?.0
            if let hit = hit, [.botCheck, .geoBlocked, .ageLimited, .privateVideo, .removedVideo, .loginRequired].contains(hit) { return hit }
            switch status {
            case 401: return .loginRequired
            case 403: return .accessDenied
            case 404, 410: return .notFound
            case 407: return .proxyRefused
            case 429: return .rateLimited
            case 500...599: return .serverError
            default: return .otherHTTP
            }
        }
        if code == "drm" || code == "drm_protected" { return .drm }
        if let hit = phrases.first(where: { p in p.1.contains { text.contains($0) } })?.0 { return hit }
        return code.flatMap { byCode[$0] }
    }

    /// Numbers an engine error names itself (fragment number, errno, retry count). Nothing else is read out of the text.
    static func number(_ pattern: String, in texts: [String?], range: ClosedRange<Int>) -> Int? {
        let text = plain(texts.compactMap { $0 }.joined(separator: " "))
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text), let n = Int(text[r]), range.contains(n) else { return nil }
        return n
    }
}

// MARK: - Masked error sentences and request addresses

/// Keeps what tells a refusal from a network fault and removes everything that can carry a secret or a person.
/// Anything not recognised as harmless is masked.
enum DiagMask {
    static let messageLimit = 400

    private static let pathWords: Set<String> = [
        "a", "v", "api", "assets", "audio", "cdn", "chunk", "chunks", "content", "dash", "embed", "file", "files", "frag",
        "fragment", "get", "hls", "index", "init", "key", "keys", "live", "manifest", "master", "media", "mp4", "m3u8", "pl",
        "play", "player", "playlist", "pu", "seg", "segment", "segments", "stream", "streams", "ts", "video", "videos",
        "videoplayback", "vid", "vod", "avc1", "mp4a", "m4s", "mpd", "webm", "m4a", "aac", "vtt", "amplify", "ext", "tw",
        "tweet", "download", "watch", "hevc", "h264", "low", "high", "source", "output", "prog", "progressive", "fmp4"]
    private static let extensions: Set<String> = [
        "mp4", "m4s", "m4a", "m4v", "ts", "m3u8", "mpd", "webm", "aac", "mp3", "vtt", "srt", "json", "jpg", "jpeg", "png",
        "gif", "webp", "html", "php", "key", "mov", "mkv", "cmfv", "cmfa"]

    /// Quoted text survives only when it is made of these network / runtime words (never a title).
    private static let quotedWords: Set<String> = [
        "remote", "end", "closed", "connection", "without", "response", "aborted", "reset", "by", "peer", "the", "read", "write",
        "operation", "timed", "out", "broken", "pipe", "refused", "handshake", "nonetype", "object", "has", "no", "attribute"]

    private static func maskQuoted(_ s: inout String) {
        for pattern in ["(?<![A-Za-z])'([^'\\r\\n]{0,300})'(?![A-Za-z])", "\"([^\"\\r\\n]{0,300})\""] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let r = Range(m.range(at: 1), in: s) else { continue }
                let body = String(s[r])
                let words = body.lowercased().split(whereSeparator: { $0 == " " || $0 == "." })
                if matches(body, "^[A-Za-z_]{1,30}$") || (!words.isEmpty && words.allSatisfy { quotedWords.contains(String($0)) }) { continue }
                s.replaceSubrange(r, with: "[가림]")
            }
        }
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

    private static func replace(_ s: inout String, _ pattern: String, _ template: String) {
        s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }

    /// One path segment: kept only when every part of it is a known word or a short number.
    static func segment(_ raw: String) -> String {
        if raw == "*" || raw == "…" { return raw }
        var name = raw
        var ext = ""
        if let dot = raw.lastIndex(of: "."), extensions.contains(String(raw[raw.index(after: dot)...]).lowercased()) {
            ext = String(raw[dot...]).lowercased()
            name = String(raw[..<dot])
        }
        if name == "*" { return "*" + ext }
        let parts = name.lowercased().split(omittingEmptySubsequences: true) { $0 == "-" || $0 == "_" || $0 == "." }
        let known = !parts.isEmpty && name.count <= 40 && parts.allSatisfy {
            pathWords.contains(String($0)) || matches(String($0), "^([0-9]{1,4}p?|[0-9]{2,4}x[0-9]{2,4}|[va][0-9]|seg[0-9]{0,4})$")
        }
        return (known ? name : "*") + ext
    }

    static func queryName(_ raw: String) -> String {
        guard raw.count <= 24, matches(raw, "^[A-Za-z_][A-Za-z0-9_.-]*$"), raw.filter({ $0.isNumber }).count <= 3 else { return "*" }
        return raw
    }

    static func isAuthName(_ name: String) -> Bool {
        matches(name.lowercased(), "(token|sig|expire|^exp$|auth|^key|key$|policy|hmac|jwt|hdnea|hdnts|credential|x-amz|x-goog|md5|hash|session|pass|^st$|^e$)")
    }

    /// The error sentence with addresses, secrets, local paths, names and identifiers masked. nil = nothing to keep.
    static func message(_ texts: [String?], hide: [String] = []) -> String? {
        var seen: [String] = []
        for t in texts.compactMap({ $0 }) where !t.isEmpty && !seen.contains(t) { seen.append(t) }
        guard !seen.isEmpty else { return nil }
        var s = String(seen.joined(separator: " | ").prefix(3000))
        replace(&s, "\u{1B}\\[[0-9;]*m", "")
        replace(&s, "[‹›\u{1}]", " ")
        // Header-like lines lose everything after their name.
        replace(&s, "(?i)\\b(set-cookie|cookie|proxy-authorization|authorization|x-api-key)[\"']?\\s*[:=][^\\r\\n|]*", "$1: [가림]")
        // JSON-shaped secrets ({"token": "…"}) are masked before the quote rules below can split key and value.
        replace(&s, "(?i)([\"'][A-Za-z0-9_-]*(token|signature|sig|secret|password|passwd|pwd|credential|session|cookie|auth|key|policy|hmac|jwt|sid)[A-Za-z0-9_-]*[\"']\\s*:\\s*)(\"[^\"]*\"|'[^']*'|[^\\s,}\\]]+)", "$1[가림]")
        for word in hide where word.count >= 4 { s = s.replacingOccurrences(of: word, with: "[제목]", options: .caseInsensitive) }

        var addresses: [String] = []
        if let re = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9+.-]*://[^\\s\"'<>]+") {
            while let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) {
                var raw = String(s[r])
                while let last = raw.last, ".,;:)]".contains(last) { raw.removeLast() }
                let end = s.index(r.lowerBound, offsetBy: raw.count)
                let form = raw.lowercased().hasPrefix("file:") ? "[경로]" : DiagAddress(url: raw, role: "failed").map { "‹\($0.short)›" } ?? "[주소]"
                addresses.append(form)
                s.replaceSubrange(r.lowerBound..<end, with: " \u{1}\(addresses.count - 1)\u{1} ")
                if addresses.count >= 6 { replace(&s, "[A-Za-z][A-Za-z0-9+.-]*://[^\\s\"'<>]+", "[주소]"); break }
            }
        }
        // A local path may contain spaces: it goes up to the next quote or line end.
        replace(&s, "(?<![A-Za-z0-9])(~|/(Users|private|var|tmp|Volumes|Applications|Library|opt|System|home))/[^'\"\\r\\n|]*", "[경로]")
        maskQuoted(&s)
        replace(&s, "[“「『][^”」』\\r\\n]{0,300}[”」』]", "[가림]")
        replace(&s, "(\\[[A-Za-z0-9:+_.-]+\\])\\s+(?![0-9]{1,3}:)[^\\s:\\[\\]\u{1}]+:", "$1 [ID]:")
        replace(&s, "[^\\s<>()\\[\\]'\"]+@[^\\s<>()\\[\\]'\"]+\\.[A-Za-z]{2,}", "[이메일]")
        replace(&s, "(?<![0-9.])([0-9]{1,3}\\.){3}[0-9]{1,3}(?![0-9])", "[IP]")
        replace(&s, "(?<![A-Za-z0-9])([0-9A-Fa-f]{1,4}:){3,}[0-9A-Fa-f:]*", "[IP]")
        replace(&s, "eyJ[A-Za-z0-9_-]{4,}(\\.[A-Za-z0-9_-]*)+", "[가림]")
        replace(&s, "(?i)\\b(bearer|basic)\\s+[A-Za-z0-9._~+/=-]{6,}", "$1 [가림]")
        replace(&s, "(?i)([A-Za-z0-9_-]*(token|signature|sig|secret|password|passwd|pwd|credential|session|cookie|auth|key|policy|hmac|jwt|sid)[A-Za-z0-9_-]*)\\s*[=:]\\s*(?!\\[)[^\\s&,;|]+", "$1=[가림]")
        replace(&s, "(?<![A-Za-z0-9_-])([A-Za-z_][A-Za-z0-9_-]{0,30})=(?!\\[|[0-9]{1,6}(?![A-Za-z0-9]))[^\\s&,;|]+", "$1=[가림]")

        let words = s.split(whereSeparator: { $0.isWhitespace }).map { sub -> String in
            let word = String(sub)
            if word.contains("\u{1}") { return word }
            let core = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()<>{}'\""))
            func masked(_ with: String) -> String { core.isEmpty ? word : word.replacingOccurrences(of: core, with: with) }
            if core.isEmpty || matches(core, "^\\[[^\\[\\]]*\\]$") { return word }
            if core.contains("/") || core.contains("\\") {
                if matches(core, "^((video|audio|text|image|application)/[a-z0-9.+-]{1,30}|HTTP/[0-9.]+|I/O|[Ii]nput/output|[가-힣]+(/[가-힣]+)+)$") { return word }
                return masked("[경로]")
            }
            if matches(core.lowercased(), "\\.(mp4|m4a|m4v|mkv|webm|mov|mp3|ts|m3u8|mpd|part|ytdl|vtt|srt|jpe?g|png|html|json|pdf|zip|txt|aac|flv)([^a-z0-9]|$)") { return masked("[파일]") }
            if core.hasPrefix("@") || core.hasPrefix("#") { return masked("[가림]") }
            if core.unicodeScalars.contains(where: { $0.properties.isAlphabetic && !$0.isASCII && !(0xAC00...0xD7A3).contains($0.value) }) { return masked("[가림]") }
            if core.filter({ $0.isNumber }).count >= 10 { return masked("[숫자]") }
            let ascii = core.filter { $0.isASCII && $0.isLetter }
            if core.count >= 8, !ascii.isEmpty, core.contains(where: { $0.isNumber }), !core.contains(where: { !$0.isASCII }) { return masked("[가림]") }
            let bare = core.trimmingCharacters(in: CharacterSet(charactersIn: "[]:"))
            if bare.count >= 24, bare.allSatisfy({ $0.isASCII }), !matches(bare, "^([A-Z_]+|[A-Za-z_]+(\\.[A-Za-z_]+)+)$") { return masked("[가림]") }
            if core.count >= 16, !core.contains("."), !core.contains("_"),
               zip(ascii, ascii.dropFirst()).filter({ $0.0.isLowercase != $0.1.isLowercase }).count >= 5 { return masked("[가림]") }
            return word
        }
        var out = words.joined(separator: " ")
        for (i, form) in addresses.enumerated() { out = out.replacingOccurrences(of: "\u{1}\(i)\u{1}", with: form) }
        out = out.replacingOccurrences(of: "\u{1}", with: "")
        return out.isEmpty ? nil : String(out.prefix(messageLimit))
    }

    /// A stored sentence is accepted again only when it still looks masked.
    static func stored(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty, !s.contains("://"), !s.contains("@"), !s.contains("/Users/"),
              !s.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
        return String(s.prefix(messageLimit))
    }
}

/// One request address without anything secret in it. `role`: input (registered) · found (media) · request · failed.
struct DiagAddress: Equatable {
    static let roleLabels = ["input": "입력 주소", "found": "따온 영상 주소", "request": "요청 주소", "failed": "실패한 요청"]
    var role: String
    var scheme: String
    var host: String
    /// nil = the tool only reported the host.
    var path: String?
    var query: [String]
    var auth: Bool
    var status: Int?
    var urlError: Int?
    var count: Int?

    private static func host(_ raw: String) -> String {
        if let h = DiagSanitize.dnsHost(raw) { return h }
        if raw == "[IP]" || raw.contains(":") || raw.range(of: "^[0-9.]+$", options: .regularExpression) != nil { return "[IP]" }
        return "[호스트]"
    }

    private static func path(_ raw: String) -> String {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let kept = parts.count > 8 ? Array(parts.prefix(6)) + ["…"] + Array(parts.suffix(1)) : parts
        return "/" + kept.map(DiagMask.segment).joined(separator: "/")
    }

    init?(url raw: String, role: String) {
        guard raw.count <= 8192, let c = URLComponents(string: raw) ?? URL(string: raw).flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
              let s = c.scheme?.lowercased(), s == "http" || s == "https", let h = c.host, !h.isEmpty else { return nil }
        self.role = role
        scheme = s
        host = Self.host(h.lowercased())
        path = c.path.contains("…") ? "/…" : Self.path(c.path)
        var names: [String] = []
        var marked = c.user != nil || c.password != nil || c.path.range(of: "(?i)(token|sig|hdnts|hdnea|hmac|expires|auth)[=~_/-]", options: .regularExpression) != nil
        for item in c.queryItems ?? [] {
            if DiagMask.isAuthName(item.name) { marked = true }
            let name = item.value == nil ? "*" : DiagMask.queryName(item.name)
            if names.count < 8, !names.contains(name) { names.append(name) }
        }
        query = names
        auth = marked
    }

    /// Host alone, as the engine reports it for a failed request.
    init?(hostOnly raw: String?, status: Int?) {
        guard let h = DiagSanitize.dnsHost(raw) else { return nil }
        role = "failed"; scheme = "https"; host = h; path = nil; query = []; auth = false
        self.status = status
    }

    init?(json: Any?) {
        guard let d = json as? [String: Any] else { return nil }
        let r = d["role"] as? String ?? ""
        let built: DiagAddress?
        if let url = d["url"] as? String {
            built = DiagAddress(url: url, role: Self.roleLabels[r] != nil ? r : "request")
        } else if let h = d["host"] as? String, Self.roleLabels[r] != nil {
            built = DiagAddress(stored: d, host: h, role: r)
        } else {
            built = nil
        }
        guard var value = built else { return nil }
        value.status = Diag.int(d["status"], 100...599)
        value.urlError = Diag.int(d["urlError"], 1...100_000)
        value.count = Diag.int(d["count"], 1...1_000_000)
        self = value
    }

    /// Already masked fields, masked once more.
    private init(stored d: [String: Any], host h: String, role r: String) {
        role = r
        scheme = d["scheme"] as? String == "http" ? "http" : "https"
        host = h == "[호스트]" ? h : Self.host(h)
        path = (d["path"] as? String).map { $0 == "/…" ? $0 : Self.path($0) }
        query = (d["query"] as? [String] ?? []).prefix(8).map(DiagMask.queryName)
        auth = Diag.bool(d["auth"]) ?? false
    }

    var json: [String: Any] {
        var d: [String: Any] = ["role": role, "scheme": scheme, "host": host, "auth": auth]
        if let v = path { d["path"] = v }
        if !query.isEmpty { d["query"] = query }
        if let v = status { d["status"] = v }
        if let v = urlError { d["urlError"] = v }
        if let v = count { d["count"] = v }
        return d
    }

    /// Same place = same host and same masked path.
    var place: String { host + (path ?? "") }

    var short: String {
        if path == "/…" && !auth {   // the engine had already cut the address down to its host
            return scheme + " " + host + "/…" + (query.isEmpty ? "" : " ?" + query.joined(separator: ",")) + " 경로·인증표시 미확인"
        }
        return scheme + " " + host + (path ?? " (경로 미확인)") + (query.isEmpty ? "" : " ?" + query.joined(separator: ","))
            + (path == nil ? "" : auth ? " 인증표시 있음" : " 인증표시 없음")
    }

    var text: String {
        (Self.roleLabels[role] ?? role) + " " + short + (status.map { " → HTTP \($0)" } ?? "") + (urlError.map { " → 네트워크 오류 -\($0)" } ?? "")
            + (count.map { $0 > 1 ? " (\($0)회)" : "" } ?? "")
    }
}

// MARK: - Bounded detail records

/// Rebuilds a nested dictionary from known keys only; everything unknown or out of range is dropped.
enum DiagShape {
    static func ints(_ d: [String: Any], _ keys: [String], max: Int = 1_000_000_000) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in keys { if let n = Diag.int(d[k], 0...max) { out[k] = n } }
        return out
    }
    static func bools(_ d: [String: Any], _ keys: [String]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in keys { if let b = Diag.bool(d[k]) { out[k] = b } }
        return out
    }
    static func word(_ value: Any?, _ allowed: Set<String>) -> String? {
        guard let s = value as? String, allowed.contains(s) else { return nil }
        return s
    }
    static func count(_ value: Any?) -> Int { (value as? [Any])?.count ?? 0 }
}

/// What an independent executor measured itself (network timings, pieces, merge, tools, write errors).
struct DiagMetrics: Equatable {
    let json: [String: Any]
    static func == (a: DiagMetrics, b: DiagMetrics) -> Bool { NSDictionary(dictionary: a.json).isEqual(to: b.json) }

    private static let timings = ["dns", "connect", "tls", "first"]
    private static let protocols: Set<String> = ["h1", "h2", "h3", "other"]

    init?(payload: Any?, maxPieces: Int = 12) {
        guard let d = payload as? [String: Any] else { return nil }
        var out = DiagShape.ints(d, ["ms"])
        if let n = d["net"] as? [String: Any] {
            var net = DiagShape.ints(n, ["requests", "failed", "reused", "redirects"])
            for k in Self.timings {
                guard let t = n[k] as? [String: Any] else { continue }
                let v = DiagShape.ints(t, ["n", "avg", "max"], max: 86_400_000)
                if v.count == 3 { net[k] = v }
            }
            if let p = n["protocols"] as? [String: Any] { net["protocols"] = DiagShape.ints(p, Self.protocols.sorted()) }
            if let s = n["statuses"] as? [String: Any] {
                var kept: [String: Any] = [:]
                for k in s.keys.sorted().prefix(12) {
                    if let code = Int(k), (100...599).contains(code), let c = Diag.int(s[k], 1...1_000_000_000) { kept["\(code)"] = c }
                }
                net["statuses"] = kept
            }
            if let s = n["urlErrors"] as? [String: Any] {
                var kept: [String: Any] = [:]
                for k in s.keys.sorted().prefix(8) {
                    if let code = Int(k), (-9999 ... -1).contains(code), let c = Diag.int(s[k], 1...1_000_000_000) { kept["\(code)"] = c }
                }
                net["urlErrors"] = kept
            }
            out["net"] = net
        }
        if let list = d["pieces"] as? [[String: Any]] {
            out["pieces"] = list.prefix(4).compactMap { p -> [String: Any]? in
                guard let track = DiagShape.word(p["track"], ["video", "audio", "file"]),
                      let unit = DiagShape.word(p["unit"], ["fragment", "range", "whole"]) else { return nil }
                var v = DiagShape.ints(p, ["total", "done", "retries", "waitMs", "minParallel", "failedPieces", "omitted"])
                v["track"] = track
                v["unit"] = unit
                let rows = p["list"] as? [[String: Any]] ?? []
                let kept = rows.prefix(maxPieces).compactMap { r -> [String: Any]? in
                    guard let n = Diag.int(r["n"], 0...10_000_000) else { return nil }
                    var row = DiagShape.ints(r, ["tries", "atSec"])
                    row["n"] = n
                    row["code"] = Diag.errorCode(r["code"] as? String)
                    if let f = Diag.bool(r["final"]) { row["final"] = f }
                    return row
                }
                v["list"] = kept
                v["omitted"] = (v["omitted"] as? Int ?? 0) + rows.count - kept.count
                return v
            }
        }
        if let list = d["merge"] as? [[String: Any]] {
            out["merge"] = list.prefix(4).compactMap { m -> [String: Any]? in
                guard let op = DiagShape.word(m["op"], ["copy", "transcode"]), let ok = Diag.bool(m["ok"]) else { return nil }
                var v = DiagShape.ints(m, ["inputs", "exit", "signal", "ms"])
                v["op"] = op
                v["ok"] = ok
                v.merge(DiagShape.bools(m, ["timedOut"])) { a, _ in a }
                return v
            }
        }
        if let list = d["tools"] as? [[String: Any]] {
            out["tools"] = list.prefix(8).compactMap { t -> [String: Any]? in
                guard let tool = DiagShape.word(t["tool"], ["ffmpeg", "ffprobe", "engine", "other"]) else { return nil }
                var v = DiagShape.ints(t, ["exit", "signal", "n"])
                v["tool"] = tool
                v.merge(DiagShape.bools(t, ["timedOut"])) { a, _ in a }
                return v
            }
        }
        if let i = d["io"] as? [String: Any], let op = DiagShape.word(i["op"], ["create", "write", "reserve", "sync", "join", "space"]) {
            var v = DiagShape.ints(i, ["errno", "freeMB", "needMB"])
            v["op"] = op
            out["io"] = v
        }
        if let i = DiagInspection(payload: d["inspect"]) { out["inspect"] = i.json }
        // Executor: raw `url` entries (memory only, masked here). Stored form: the masked fields.
        let addresses = (d["requests"] as? [Any] ?? []).prefix(6).compactMap { DiagAddress(json: $0)?.json }
        if !addresses.isEmpty { out["requests"] = Array(addresses.prefix(maxPieces < 12 ? 2 : 6)) }
        guard !out.isEmpty else { return nil }
        json = out
    }
}

/// Verdict of the common result inspection: fixed finding codes, the checks that really ran, and whole seconds.
struct DiagInspection: Equatable {
    static let findingLabels: [String: String] = [
        "not_a_file": "일반 파일이 아님", "empty": "빈 파일", "unreadable": "손상·잘림(구조를 읽을 수 없음)", "no_tracks": "영상·음성 트랙 없음",
        "no_audio": "음성 트랙 없음", "short_duration": "예상보다 짧음", "tail_truncated_video": "영상 끝부분 빠짐",
        "tail_truncated_audio": "음성 끝부분 빠짐", "tail_truncated_media": "파일 끝부분 빠짐", "timeline_gap": "중간 구간 빠짐",
        "tail_decode_error": "끝부분 손상(재생 불가)", "frozen_silent_tail": "화면 정지·무음이 끝까지 이어짐",
        "protected": "보호된 콘텐츠", "full_check_failed": "전체 재생 검사 실패", "no_work_dir": "작업 폴더 정보 없음", "other": "그 밖의 문제"]
    static let checkLabels: [String: String] = [
        "structure": "구조", "expected_duration": "예상 길이", "tail_unknown_duration": "길이 정보 없음", "tail_packets": "끝부분 존재",
        "audio_timeline": "중간 빈 구간", "tail_decode": "끝부분 재생", "tail_check": "화면 정지·무음", "tail_check_skipped": "화면 정지·무음(마치지 못함)",
        "full_check": "전체 재생"]

    var verdict: String            // ok | defect | unavailable
    var findings: [String] = []
    var checks: [String] = []
    var tracks: [String] = []
    var numbers: [String: Any] = [:]

    init?(payload: Any?) {
        guard let d = payload as? [String: Any], let v = DiagShape.word(d["verdict"], ["ok", "defect", "unavailable"]) else { return nil }
        verdict = v
        // From the executor: [{code, message, numbers}] (the message is ignored); stored form: [code].
        for f in (d["findings"] as? [Any] ?? []).prefix(8) {
            let row = f as? [String: Any]
            let raw = (f as? String) ?? (row?["code"] as? String) ?? "other"
            findings.append(Self.findingLabels[raw] != nil ? raw : "other")
            if let n = row?["numbers"] as? [String: Any], numbers.isEmpty { numbers = DiagShape.ints(n, ["expectedSec", "actualSec", "atSec", "gapSec"]) }
        }
        if let n = d["numbers"] as? [String: Any] { numbers = DiagShape.ints(n, ["expectedSec", "actualSec", "atSec", "gapSec"]) }
        checks = (d["checks"] as? [String] ?? []).prefix(12).filter { Self.checkLabels[$0] != nil }
        tracks = (d["tracks"] as? [String] ?? []).prefix(4).filter { $0 == "video" || $0 == "audio" }
    }

    static func == (a: DiagInspection, b: DiagInspection) -> Bool { NSDictionary(dictionary: a.json).isEqual(to: b.json) }

    var json: [String: Any] {
        var d: [String: Any] = ["verdict": verdict, "findings": findings, "checks": checks, "tracks": tracks]
        if !numbers.isEmpty { d["numbers"] = numbers }
        return d
    }

    var text: String {
        let head = ["ok": "문제 없음", "defect": "문제 확인", "unavailable": "검사를 마치지 못함"][verdict] ?? verdict
        var parts = [head]
        if !findings.isEmpty { parts.append(findings.map { Self.findingLabels[$0] ?? "그 밖의 문제" }.joined(separator: ", ")) }
        let units = [("expectedSec", "예상"), ("actualSec", "실제"), ("atSec", "위치"), ("gapSec", "빈 구간")]
        let n = units.compactMap { u in (numbers[u.0] as? Int).map { "\(u.1) \($0)초" } }
        if !n.isEmpty { parts.append(n.joined(separator: " / ")) }
        parts.append("실행한 검사: " + (checks.isEmpty ? "없음" : checks.map { Self.checkLabels[$0] ?? $0 }.joined(separator: ", ")))
        if !checks.contains(where: { $0.hasPrefix("tail_check") }) { parts.append("화면 정지·무음 검사 미실행") }
        return parts.joined(separator: " · ")
    }
}

struct DiagRefusal: Equatable {
    var host: String
    var code: DiagRefusalCode
    var count: Int

    init?(host: String, code: String, count: Int) {
        guard let h = DiagSanitize.dnsHost(host) else { return nil }
        self.host = h
        self.code = DiagRefusalCode(rawValue: code) ?? .other
        self.count = max(1, min(count, 1_000_000))
    }
    init?(json: Any?) {
        guard let d = json as? [String: Any], let h = d["host"] as? String else { return nil }
        self.init(host: h, code: d["code"] as? String ?? "", count: Diag.int(d["count"], 1...1_000_000) ?? 1)
    }
    var json: [String: Any] { ["host": host, "code": code.rawValue, "count": count] }
}

/// Optional detail fields of one trace event. Absent = not measured / not applicable; nothing is filled in by guess.
struct DiagDetail: Equatable {
    static let numberKeys: [(key: String, max: Int)] = [
        ("run", 1_000_000_000), ("ms", 1_000_000_000), ("prepMs", 1_000_000_000), ("firstEventMs", 1_000_000_000), ("firstDataMs", 1_000_000_000),
        ("count", 100_000), ("limit", 100_000), ("waitMs", 1_000_000_000), ("next", 9999), ("hosts", 10_000), ("parts", 16),
        ("errno", 255), ("spawnErrno", 255), ("signal", 64), ("stderrBytes", 1_000_000_000_000), ("freeMB", 1_000_000_000_000),
        ("fragment", 10_000_000), ("retriesReported", 100_000), ("durationSec", 10_000_000), ("sizeBytes", 1_000_000_000_000_000),
        ("loginSession", 1), ("cookiesSent", 100_000), ("cookiesSkipped", 100_000), ("cookiesAccepted", 100_000), ("cookiesRejected", 100_000), ("atBytes", 1_000_000_000_000_000), ("atPercent", 100),
        ("refusedHosts", 100_000), ("refusalsOmitted", 100_000), ("urlError", 100_000), ("started", 100), ("failed", 100), ("cancelled", 100), ("notRun", 100)]
    private static let limits = Dictionary(uniqueKeysWithValues: numberKeys.map { ($0.key, $0.max) })

    var method: DiagMethod?
    var toMethod: DiagMethod?
    var route: DiagRoute?
    var routeReason: DiagReason?
    var reason: DiagReason?
    var result: DiagResult?
    var cause: DiagCause?
    var tracks: [String]?
    var refusals: [DiagRefusal] = []
    /// Masked error sentence and request addresses (see `DiagMask`).
    var message: String?
    var addresses: [DiagAddress] = []
    var metrics: DiagMetrics?
    var inspection: DiagInspection?
    /// Parts of this record were left out because the line would have been too long.
    var trimmed = false
    private(set) var numbers: [String: Int] = [:]

    init() {}

    subscript(_ key: String) -> Int? {
        get { numbers[key] }
        set {
            guard let v = newValue, let limit = Self.limits[key], v >= 0 else { numbers[key] = nil; return }
            numbers[key] = min(v, limit)
        }
    }

    init(json d: [String: Any]) {
        method = (d["method"] as? String).flatMap { DiagMethod(rawValue: $0) }
        toMethod = (d["toMethod"] as? String).flatMap { DiagMethod(rawValue: $0) }
        route = (d["route"] as? String).flatMap { DiagRoute(rawValue: $0) }
        routeReason = (d["routeReason"] as? String).flatMap { DiagReason(rawValue: $0) }
        reason = (d["reason"] as? String).flatMap { DiagReason(rawValue: $0) }
        result = (d["result"] as? String).flatMap { DiagResult(rawValue: $0) }
        cause = (d["cause"] as? String).flatMap { DiagCause(rawValue: $0) }
        tracks = (d["tracks"] as? [String])?.prefix(4).filter { $0 == "video" || $0 == "audio" }
        refusals = (d["refusals"] as? [Any] ?? []).prefix(8).compactMap { DiagRefusal(json: $0) }
        message = DiagMask.stored(d["message"])
        addresses = (d["addresses"] as? [Any] ?? []).prefix(4).compactMap { DiagAddress(json: $0) }
        metrics = DiagMetrics(payload: d["metrics"])
        inspection = DiagInspection(payload: d["inspection"])
        trimmed = Diag.bool(d["trimmed"]) ?? false
        for (key, limit) in Self.numberKeys { if let n = Diag.int(d[key], 0...limit) { numbers[key] = n } }
    }

    func write(into d: inout [String: Any]) {
        if let v = method { d["method"] = v.rawValue }
        if let v = toMethod { d["toMethod"] = v.rawValue }
        if let v = route { d["route"] = v.rawValue }
        if let v = routeReason { d["routeReason"] = v.rawValue }
        if let v = reason { d["reason"] = v.rawValue }
        if let v = result { d["result"] = v.rawValue }
        if let v = cause { d["cause"] = v.rawValue }
        if let v = tracks { d["tracks"] = v }
        if !refusals.isEmpty { d["refusals"] = refusals.map { $0.json } }
        if let v = message { d["message"] = v }
        if !addresses.isEmpty { d["addresses"] = addresses.map { $0.json } }
        if let v = metrics { d["metrics"] = v.json }
        if let v = inspection { d["inspection"] = v.json }
        if trimmed { d["trimmed"] = true }
        for (k, v) in numbers { d[k] = v }
    }
}

/// Diagnostics-only state of one run (kept by the app next to the run; decides nothing).
struct DiagRunLink {
    /// Runs are created on the main thread only.
    private static var serial = 0
    let run: Int
    var method: DiagMethod?
    var route: DiagRoute?
    var routeReason: DiagReason?
    var parts: Int?
    let createdAt = Date()
    var launchedAt: Date?
    var firstEventAt: Date?
    var firstDataAt: Date?
    var stopReason: DiagReason?
    var abortReason: DiagReason?
    var outcomeNoted = false
    var failureNoted = false
    var metricsNoted = false
    /// nil = not decided for this run.
    var loginSession: Bool?
    var cookiesSent: Int?
    var cookiesSkipped: Int?
    /// Measured by the engine when it loaded the cookies into its own jar (not the server's verdict).
    var cookiesAccepted: Int?
    var cookiesRejected: Int?
    var lastBytes: Int?
    var lastPercent: Int?
    var failedRequests: [DiagAddress] = []
    var abortMessage: String?

    init() {
        Self.serial += 1
        run = Self.serial
    }

    static func ms(_ from: Date?, _ to: Date = Date()) -> Int? {
        guard let from = from else { return nil }
        return max(0, Int((to.timeIntervalSince(from) * 1000).rounded()))
    }

    func fillLogin(_ d: inout DiagDetail) {
        d["loginSession"] = loginSession.map { $0 ? 1 : 0 }
        d["cookiesSent"] = cookiesSent
        d["cookiesSkipped"] = cookiesSkipped
        d["cookiesAccepted"] = cookiesAccepted
        d["cookiesRejected"] = cookiesRejected
    }

    func fill(_ d: inout DiagDetail) {
        d["run"] = run
        d.method = method
        d.route = route
        d.routeReason = routeReason
    }
}

/// Counts of what is NOT in the trace any more (cumulative since `since`, kept across restarts).
struct DiagLosses: Equatable {
    var since = 0
    var rotated = 0          // records removed because the disk range was full
    var unreadable = 0       // lines of the kept files that cannot be read (counted anew at every launch)
    var oversized = 0        // records too long even after shortening
    var trimmed = 0          // records stored with their long parts shortened
    var writeFailed = 0      // records that could not be written to the disk
    var suppressed = 0       // repeated tuning changes beyond the per-run limit

    init() {}
    init(json d: [String: Any]) {
        func n(_ k: String) -> Int { Diag.int(d[k], 0...1_000_000_000) ?? 0 }
        since = Diag.int(d["since"], 0...4_000_000_000) ?? 0
        rotated = n("rotated"); unreadable = n("unreadable"); oversized = n("oversized")
        trimmed = n("trimmed"); writeFailed = n("writeFailed"); suppressed = n("suppressed")
    }
    var json: [String: Any] {
        ["since": since, "rotated": rotated, "unreadable": unreadable, "oversized": oversized, "trimmed": trimmed,
         "writeFailed": writeFailed, "suppressed": suppressed]
    }
}

// MARK: - Summary shared by manifest and report

struct DiagnosticsDetailSummary: Encodable {
    struct Method: Encodable {
        let method: String
        let label: String
        var started = 0
        var succeeded = 0
        var failed = 0
        var stopped = 0
        var delegated = 0
        var notRun = 0
        var noEndRecord = 0
        var averageMs: Int?
        var maxMs: Int?
    }
    struct Losses: Encodable {
        let countedSince: Int
        let removedByRetention: Int
        let unreadableLines: Int
        let tooLongDropped: Int
        let shortened: Int
        let writeFailed: Int
        let repeatedTuningSuppressed: Int
        /// Sequence numbers missing between the first and last record of each app launch still kept.
        let sequenceGaps: Int
        let olderFormatEvents: Int
    }
    var launches = 0
    var jobs = 0
    var switches = 0
    var automaticRetries = 0
    var abortedBeforeStart = 0
    var methods: [Method] = []
    var losses: Losses
    let detailLimitPerJob = DiagnosticsExporter.timelineMaxRows
    let note = "값이 없는 항목은 측정하지 않았거나(미측정) 그 단계를 실행하지 않은 것(미실행)이며 추정값을 넣지 않습니다."

    /// `events` = what is exported; `all` = every kept event (losses are always about the whole trace).
    init(events: [DiagEvent], all: [DiagEvent], losses l: DiagLosses) {
        launches = Set(events.compactMap { $0.launch }).count
        jobs = Set(events.map { $0.job }).count
        switches = events.filter { $0.kind == .change }.count
        automaticRetries = events.filter { $0.kind == .retry && [.connectionReset, .assistExtraServers, .directTimeoutOrReset, .directFailure].contains($0.detail.reason) }.count
        abortedBeforeStart = events.filter { $0.kind == .abort }.count

        var order: [DiagMethod] = []
        var table: [DiagMethod: Method] = [:]
        var times: [DiagMethod: [Int]] = [:]
        var ended = Set<String>()
        for e in events where e.kind == .outcome || e.kind == .abort { if let k = e.runKey { ended.insert(k) } }
        for e in events {
            guard let m = e.detail.method, [.attempt, .outcome, .skip].contains(e.kind) else { continue }
            if table[m] == nil { table[m] = Method(method: m.rawValue, label: m.label); order.append(m) }
            switch e.kind {
            case .attempt:
                table[m]!.started += 1
                if let k = e.runKey, !ended.contains(k) { table[m]!.noEndRecord += 1 }
            case .skip: table[m]!.notRun += 1
            default:
                switch e.detail.result {
                case .success: table[m]!.succeeded += 1
                case .delegated: table[m]!.delegated += 1
                case .cancelled, .lost: table[m]!.stopped += 1
                default: table[m]!.failed += 1
                }
                if let ms = e.detail["ms"] { times[m, default: []].append(ms) }
            }
        }
        for m in order {
            if let t = times[m], !t.isEmpty { table[m]!.averageMs = t.reduce(0, +) / t.count; table[m]!.maxMs = t.max() }
        }
        methods = order.compactMap { table[$0] }

        var ranges: [String: (Int, Int, Int)] = [:]
        for e in all {
            guard let launch = e.launch, let s = e.seq else { continue }
            let r = ranges[launch] ?? (s, s, 0)
            ranges[launch] = (min(r.0, s), max(r.1, s), r.2 + 1)
        }
        losses = Losses(countedSince: l.since, removedByRetention: l.rotated, unreadableLines: l.unreadable, tooLongDropped: l.oversized,
                        shortened: l.trimmed, writeFailed: l.writeFailed, repeatedTuningSuppressed: l.suppressed,
                        sequenceGaps: ranges.values.reduce(0) { $0 + max(0, $1.1 - $1.0 + 1 - $1.2) },
                        olderFormatEvents: all.filter { $0.at == nil }.count)
    }
}

// MARK: - Human-readable sections of report.html (fixed Korean text + escaped sanitized tokens)

extension DiagnosticsExporter {
    static let timelineMaxRows = 300
    static let timelineMaxJobs = 200

    private static func table(_ head: [String], _ rows: [[String]]) -> String {
        "<table><tr>" + head.map { "<th>\(escape($0))</th>" }.joined() + "</tr>\n"
            + rows.map { "<tr>" + $0.map { "<td>\(escape($0))</td>" }.joined() + "</tr>\n" }.joined() + "</table>"
    }

    static func duration(_ ms: Int?) -> String { ms.map { "\($0)ms" } ?? "미측정" }

    private static func time(_ e: DiagEvent, _ f: DateFormatter) -> String {
        guard let at = e.at else { return f.string(from: Date(timeIntervalSince1970: TimeInterval(e.time))) }
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(at / 1000))) + String(format: ".%03d", at % 1000)
    }

    static func summarySection(_ s: DiagnosticsDetailSummary) -> String {
        let rows = s.methods.map { m in
            [m.label, "\(m.started)", "\(m.succeeded)", "\(m.failed)", "\(m.stopped)", "\(m.delegated)", "\(m.notRun)", "\(m.noEndRecord)",
             duration(m.averageMs), duration(m.maxMs)]
        }
        let l = s.losses
        let since = l.countedSince > 0 ? ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(l.countedSince))) : "기록 없음"
        let lossRows: [[String]] = [
            ["보존 한도를 넘어 지워진 기록", "\(l.removedByRetention)건"], ["읽을 수 없어 제외한 줄", "\(l.unreadableLines)건"],
            ["너무 길어 저장하지 못한 기록", "\(l.tooLongDropped)건"], ["긴 부분을 줄여 저장한 기록", "\(l.shortened)건"],
            ["디스크에 쓰지 못한 기록", "\(l.writeFailed)건"], ["반복이 많아 생략한 속도 조정 기록", "\(l.repeatedTuningSuppressed)건"],
            ["보존된 기록 사이에 빠진 번호", "\(l.sequenceGaps)건"], ["상세 항목이 없는 이전 버전 기록", "\(l.olderFormatEvents)건"]]
        return """
        <h2>전체 요약</h2>
        <p>작업 \(s.jobs)건 · 앱 실행 \(s.launches)회 · 방식 전환 \(s.switches)회 · 자동 재시도 \(s.automaticRetries)회 · 시작 전 중단 \(s.abortedBeforeStart)회</p>
        <h2>방식별 결과와 소요시간</h2>
        \(rows.isEmpty ? "<p>기록된 시도가 없습니다.</p>" : table(["방식", "시작", "성공", "실패", "중단", "넘김", "미실행", "끝 기록 없음", "평균", "최대"], rows))
        <h2>누락·잘림 집계 (전체 기록 기준, 집계 시작 \(escape(since)))</h2>
        \(table(["항목", "수"], lossRows))
        <p>읽는 법: '미측정'은 실행했지만 그 도구가 값을 알려 주지 않은 것, '미실행'은 그 단계 자체를 하지 않은 것입니다. 기본·안정판 엔진은 서버 연결·첫 응답 시간과 조각별 시도 수를 알려 주지 않아 미측정으로 표시하고, 대신 앱이 잰 '첫 소식·첫 데이터까지' 시간을 적습니다. '오류 문구'는 실제 오류 문장에서 주소의 값·서명 경로·쿠키·로컬 경로·제목·식별자를 가린 것입니다. 주소의 '*'와 '[가림]'은 가린 부분이고, 쿼리는 이름만 남깁니다. 기본·안정판 엔진은 실패한 요청의 호스트와 상태만 알려 주고 경로·따온 영상 주소는 알려 주지 않습니다. 엔진이 로그인 쿠키를 몇 개 받아들이고 거부했는지도 알려 주지 않아 '미확인'입니다(전달한 개수는 앱이 직접 센 값). 독립 실행기는 로그인 쿠키를 받지 않습니다.</p>
        """
    }

    /// Per job: one row per run, then every record in time order.
    static func timelineSection(_ events: [DiagEvent], queue: DiagnosticsQueueSnapshot?) -> String {
        guard !events.isEmpty else { return "<h2>작업별 상세 기록</h2><p>기록이 없습니다.</p>" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var byJob: [String: [DiagEvent]] = [:]
        var order: [String] = []
        for e in events.reversed() {
            if byJob[e.job] == nil { order.append(e.job) }
            byJob[e.job, default: []].append(e)
        }
        var jobIds: [String: String] = [:]
        for item in queue?.items ?? [] { if let t = item.id, let j = item.jobId { jobIds[t] = j } }
        var launches: [String: Int] = [:]
        for e in events { if let l = e.launch, launches[l] == nil { launches[l] = launches.count + 1 } }

        var out = "<h2>작업별 상세 기록 (최근 작업부터, 각 작업 안에서는 시간순)</h2>"
        if order.count > timelineMaxJobs { out += "<p>작업 \(order.count)건 중 \(timelineMaxJobs)건을 표시합니다. 생략 \(order.count - timelineMaxJobs)건은 trace.jsonl에 있습니다.</p>" }
        for job in order.prefix(timelineMaxJobs) {
            let list = Array(byJob[job]!.reversed())
            let shown = list.suffix(timelineMaxRows)
            let hosts = list.last { $0.host != nil }?.host
            let generations = Set(list.map { $0.attempt }).count
            out += "<h3>추적 \(escape(job))</h3><p>작업 ID \(escape(jobIds[job] ?? "현재 목록에 없음")) · 주소 호스트 \(escape(hosts ?? "기록 없음")) · 세대 \(generations)개 · 앱 실행 \(Set(list.compactMap { $0.launch }).count)회에 걸친 기록 \(list.count)건"
            out += list.count > shown.count ? " (최근 \(shown.count)건 표시, \(list.count - shown.count)건은 trace.jsonl 참고)</p>" : "</p>"
            let runs = runRows(list, f)
            if !runs.isEmpty {
                out += table(["시작", "세대", "방식", "연결과 이유", "결과", "소요시간", "첫 소식 / 첫 데이터", "서버 연결·응답", "조각", "영상·음성 합치기", "완료 검사", "종료 코드·신호", "오류 설명"], runs)
            }
            out += failureSection(list, f)
            out += table(["시각", "앱 실행", "세대", "단계", "기록"], shown.map { e in
                [time(e, f), e.launch.flatMap { launches[$0] }.map { "\($0)번째" } ?? "이전 버전", "\(e.attempt)", stageLabel(e.stage), describe(e)]
            })
        }
        return out
    }

    private static func runRows(_ list: [DiagEvent], _ f: DateFormatter) -> [[String]] {
        var order: [String] = []
        var groups: [String: [DiagEvent]] = [:]
        for e in list {
            guard let k = e.runKey, [.attempt, .outcome, .failure, .metrics, .inspection, .abort].contains(e.kind) else { continue }
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(e)
        }
        return order.suffix(timelineMaxRows).compactMap { key in
            guard let g = groups[key], let first = g.first else { return nil }
            let start = g.first { $0.kind == .attempt }
            let end = g.last { $0.kind == .outcome }
            let fail = g.last { $0.kind == .failure }
            let metrics = g.last { $0.kind == .metrics }?.detail.metrics
            let inspection = g.last { $0.kind == .inspection }?.detail.inspection
            let method = (start ?? first).detail.method
            let aborted = g.last { $0.kind == .abort }
            let route: String = {
                guard let e = [start, end, first].compactMap({ $0 }).first(where: { $0.detail.route != nil }) else { return "기록 없음" }
                return e.detail.route!.label + (e.detail.routeReason.map { " (\($0.label))" } ?? "") + refusalText(end ?? e)
            }()
            let result: String = {
                if let a = aborted { return "시작 전 중단: " + (a.detail.reason?.label ?? "기록 없음") }
                guard let e = end else { return "끝 기록 없음" }
                return (e.detail.result?.label ?? "기록 없음") + (e.detail.reason.map { " (\($0.label))" } ?? "")
            }()
            let started = start != nil
            func value(_ measured: String?) -> String { measured ?? (started ? "미측정" : "미실행") }
            let network = metrics.flatMap { netText($0) }
            let isLocal = (start ?? first).detail.route == .local
            let merge: String = {
                if let m = metrics, let t = mergeText(m) { return t }
                if method?.isEngine != true { return "미실행" }
                guard started, let n = start?.detail["parts"] else { return value(nil) }
                if n < 2 { return "미실행 (따로 받는 트랙 없음)" }
                if let t = end?.detail.tracks { return Set(t) == ["video", "audio"] ? "영상·음성 따로 받아 한 파일로 확인됨" : "결과에 \(t.joined(separator: "·"))만 있음" }
                return "따로 받는 형식 \(n)개, 합친 결과 확인 전 종료"
            }()
            let code: String = {
                guard let o = end?.outcome else { return value(nil) }
                var p: [String] = []
                if let c = o.exitCode { p.append("종료 코드 \(c)") }
                if let s = end?.detail["signal"] { p.append("신호 \(s)") } else if o.signaled { p.append("신호로 종료") }
                if let s = end?.detail["spawnErrno"] { p.append("시작 오류 번호 \(s)") } else if o.spawnFailed { p.append("시작 실패") }
                if let m = metrics, let t = toolText(m) { p.append(t) }
                return p.isEmpty ? "기록 없음" : p.joined(separator: " · ")
            }()
            let error: String = {
                guard let e = fail ?? (end?.detail.cause != nil ? end : nil) else { return end?.detail.result == .success ? "없음" : "기록 없음" }
                return errorText(e)
            }()
            return [time(start ?? first, f), "\(first.attempt)", method?.label ?? "기록 없음", route, result, value(end?.detail["ms"].map { "\($0)ms" }),
                    value(end?.detail["firstEventMs"].map { "\($0)ms" }) + " / " + value(end?.detail["firstDataMs"].map { "\($0)ms" }),
                    network ?? (isLocal ? "미실행" : value(nil)),
                    metrics.flatMap { pieceText($0) } ?? fail?.detail["fragment"].map { "엔진이 알린 실패 조각 \($0)번" } ?? (isLocal ? "미실행" : value(nil)),
                    merge, inspection?.text ?? metrics.flatMap { DiagInspection(payload: $0.json["inspect"])?.text } ?? "이 실행에서는 미실행", code, error]
        }
    }

    /// Every failed try of the job in order: where it died, with which answer, and whether that is the same place again.
    private static func failureSection(_ list: [DiagEvent], _ f: DateFormatter) -> String {
        let failures = list.filter { $0.kind == .failure || $0.kind == .abort }
        guard !failures.isEmpty else { return "" }
        let retries = list.filter { $0.kind == .retry }.count
        var previous: (cause: String, fragment: Int?, bytes: Int?, place: String?)?
        let rows = failures.enumerated().map { n, e -> [String] in
            let d = e.detail
            let address = d.addresses.first { $0.role == "failed" }
            let now = (cause: (d.cause?.rawValue ?? d.reason?.rawValue ?? "") + "/" + (e.phase?.rawValue ?? "") + "/" + e.stage.rawValue,
                       fragment: d["fragment"], bytes: d["atBytes"], place: address?.place)
            let same: String = {
                guard let p = previous else { return "첫 실패" }
                if p.cause != now.cause { return "다름(단계·오류가 다름)" }
                let pairs = [p.fragment.flatMap { a in now.fragment.map { a == $0 } }, p.place.flatMap { a in now.place.map { a == $0 } },
                             p.bytes.flatMap { a in now.bytes.map { a == $0 } }].compactMap { $0 }
                if pairs.isEmpty { return "같은 단계·오류(세부 위치 미측정)" }
                if !pairs.allSatisfy({ $0 }) { return "같은 오류, 위치 다름" }
                // A masked path stands for many files; without a fragment or byte position it is not "the same place".
                let exact = (p.fragment != nil && now.fragment != nil) || (p.bytes != nil && now.bytes != nil)
                    || now.place.map { address?.path != nil && !$0.contains("*") && !$0.contains("…") } == true
                return exact ? "같은 자리" : "같은 경로 형태(정확한 위치 미확인)"
            }()
            previous = now
            var place = [stageLabel(e.stage)]
            if let p = e.phase { place.append("단계 \(p.rawValue)") }
            if let v = d["fragment"] { place.append("조각 \(v)번") }
            if let v = d["atBytes"] { place.append("받은 \(v)바이트" + (d["atPercent"].map { "(\($0)%)" } ?? "")) }
            return ["\(n + 1)", time(e, f), "\(e.attempt)", d.method?.label ?? "기록 없음", place.joined(separator: " · "),
                    e.httpStatus.map { "HTTP \($0)" } ?? address?.status.map { "HTTP \($0)" } ?? "응답 상태 없음",
                    address?.short ?? "미확인", d.message ?? d.reason?.label ?? "기록 없음", same]
        }
        return "<h4>재시도·실패 위치 (실패 \(failures.count)회 · 재시도 기록 \(retries)회)</h4>"
            + table(["번호", "시각", "세대", "방식", "죽은 위치", "응답 상태", "실패한 요청 주소", "오류 문구", "직전 실패와 비교"], rows)
    }

    /// Login cookies of one run: what the app sent and, when reported, what the engine loaded.
    static func cookieText(_ e: DiagEvent) -> String? {
        guard let login = e.detail["loginSession"] else { return nil }
        if login == 0 { return "로그인 쿠키 전달 안 함(로그인 작업 아님)" }
        guard let sent = e.detail["cookiesSent"] else { return "로그인 작업이지만 이 실행에 전달한 쿠키 수 미확인" }
        let engine = e.detail["cookiesAccepted"].map { "엔진 적재 \($0)개·거부 \(e.detail["cookiesRejected"] ?? 0)개(서버 인정 여부와는 별개)" }
            ?? "엔진 수용·거부 미확인"
        return "로그인 쿠키 전달 \(sent)개" + (sent == 0 ? "(빈 봉투)" : "") + " · 앱이 제외 \(e.detail["cookiesSkipped"] ?? 0)개 · " + engine
    }

    static func errorText(_ e: DiagEvent) -> String {
        var p = [e.detail.cause?.label ?? "분류 근거 없음"]
        if let c = e.errorCategory { p.append("분류 \(categoryLabel(c))") }
        if let c = e.errorCode { p.append("코드 \(c)") }
        if let s = e.httpStatus { p.append("HTTP \(s)") }
        if let n = e.detail["fragment"] { p.append("조각 \(n)번") }
        if let n = e.detail["retriesReported"] { p.append("엔진이 알린 재시도 \(n)회") }
        if let n = e.detail["errno"] { p.append("시스템 오류 번호 \(n)") }
        if let n = e.detail["urlError"] { p.append("네트워크 오류 번호 -\(n)") }
        if let n = e.detail["freeMB"] { p.append("남은 공간 \(n)MB") }
        if let m = e.detail.message { p.append("오류 문구: \(m)") }
        return p.joined(separator: " · ")
    }

    private static func refusalText(_ e: DiagEvent) -> String {
        guard e.detail.route == .assist else { return "" }
        guard let n = e.detail["refusedHosts"] else { return "" }
        if n == 0 { return " · 연결 도움이 막은 서버 없음" }
        return " · 연결 도움이 막은 서버 \(n)곳: " + e.detail.refusals.map { "\($0.host)(\($0.code.rawValue) \($0.count)회)" }.joined(separator: ", ")
            + (e.detail["refusalsOmitted"].map { " 외 \($0)곳" } ?? "")
    }

    private static func netText(_ m: DiagMetrics) -> String? {
        guard let n = m.json["net"] as? [String: Any], let requests = n["requests"] as? Int else { return nil }
        if requests == 0 { return "요청 없음" }
        var p = ["요청 \(requests)회(실패 \(n["failed"] as? Int ?? 0), 연결 재사용 \(n["reused"] as? Int ?? 0))"]
        for (k, label) in [("dns", "이름 찾기"), ("connect", "연결"), ("tls", "보안 연결"), ("first", "첫 응답")] {
            if let t = n[k] as? [String: Any], let a = t["avg"] as? Int, let x = t["max"] as? Int { p.append("\(label) 평균 \(a)ms/최대 \(x)ms") }
            else { p.append("\(label) 미측정") }
        }
        for (k, label) in [("statuses", "HTTP"), ("urlErrors", "네트워크 오류")] {
            if let s = n[k] as? [String: Any], !s.isEmpty { p.append(label + " " + s.keys.sorted().map { "\($0)×\(s[$0] as? Int ?? 0)" }.joined(separator: ", ")) }
        }
        return p.joined(separator: " · ")
    }

    private static func pieceText(_ m: DiagMetrics) -> String? {
        guard let list = m.json["pieces"] as? [[String: Any]], !list.isEmpty else { return nil }
        return list.map { p in
            let track = ["video": "영상", "audio": "음성", "file": "파일"][p["track"] as? String ?? ""] ?? ""
            let unit = ["fragment": "조각", "range": "구간", "whole": "전체"][p["unit"] as? String ?? ""] ?? ""
            var t = "\(track) \(unit) \(p["done"] as? Int ?? 0)/\(p["total"] as? Int ?? 0) · 재시도 \(p["retries"] as? Int ?? 0)회 · 재시도 대기 합계 \(p["waitMs"] as? Int ?? 0)ms"
            let rows = p["list"] as? [[String: Any]] ?? []
            if !rows.isEmpty {
                t += " · 실패 위치 " + rows.map { r in
                    "\(r["n"] as? Int ?? 0)번" + ((r["atSec"] as? Int).map { "(\($0)초)" } ?? "") + " \(r["tries"] as? Int ?? 0)회 실패 \(r["code"] as? String ?? "other")"
                        + ((r["final"] as? Bool) == true ? " 끝내 실패" : "")
                }.joined(separator: ", ")
            }
            if let o = p["omitted"] as? Int, o > 0 { t += " 외 \(o)개" }
            return t
        }.joined(separator: " / ")
    }

    private static func mergeText(_ m: DiagMetrics) -> String? {
        guard let list = m.json["merge"] as? [[String: Any]], !list.isEmpty else { return nil }
        return list.map { r in
            let n = r["inputs"] as? Int ?? 1
            return (n > 1 ? "영상·음성 \(n)개 합치기 " : "한 파일 정리 ") + ((r["op"] as? String) == "transcode" ? "(변환) " : "")
                + ((r["ok"] as? Bool) == true ? "성공" : "실패") + ((r["timedOut"] as? Bool) == true ? " 시간 초과" : "")
                + ((r["exit"] as? Int).map { " 종료 코드 \($0)" } ?? "") + ((r["signal"] as? Int).map { " 신호 \($0)" } ?? "") + " \(r["ms"] as? Int ?? 0)ms"
        }.joined(separator: ", ")
    }

    private static func toolText(_ m: DiagMetrics) -> String? {
        var p: [String] = []
        for t in m.json["tools"] as? [[String: Any]] ?? [] {
            p.append("\(t["tool"] as? String ?? "other") 비정상 종료 \(t["n"] as? Int ?? 1)회" + ((t["exit"] as? Int).map { " 코드 \($0)" } ?? "")
                     + ((t["signal"] as? Int).map { " 신호 \($0)" } ?? "") + ((t["timedOut"] as? Bool) == true ? " 시간 초과" : ""))
        }
        if let i = m.json["io"] as? [String: Any] {
            let op = ["create": "파일 만들기", "write": "쓰기", "reserve": "공간 확보", "sync": "디스크 기록", "join": "조각 잇기", "space": "공간 확인"][i["op"] as? String ?? ""] ?? ""
            p.append("저장 오류: \(op)" + ((i["errno"] as? Int).map { " 오류 번호 \($0)" } ?? "") + ((i["needMB"] as? Int).map { " 필요 \($0)MB" } ?? "")
                     + ((i["freeMB"] as? Int).map { " 남은 공간 \($0)MB" } ?? ""))
        }
        return p.isEmpty ? nil : p.joined(separator: ", ")
    }

    /// One record as a sentence.
    static func describe(_ e: DiagEvent) -> String {
        let d = e.detail
        let method = d.method?.label
        var p: [String] = []
        switch e.kind {
        case .phase: p.append("진행 단계: \(e.phase?.rawValue ?? "other")")
        case .tuning:
            if let t = e.tuning { p.append("속도 조정: 동시 \(t.current) (안정 \(t.stable), 상한 \(t.pool)), 이유 \(t.reason.rawValue), 엔진 내부 재시도 \(t.retryUsed ? "사용" : "사용 안 함")") }
        case .attempt:
            p.append("시작" + (method.map { ": \($0)" } ?? ""))
            if let r = d.route { p.append(r.label + (d.routeReason.map { " (\($0.label))" } ?? "")) }
            if let n = d["prepMs"] { p.append("시작 준비 \(n)ms") }
            if let n = d["parts"] { p.append(n > 1 ? "영상·음성 따로 받기" : "한 형식으로 받기") }
        case .step: p.append(d.reason?.label ?? "진행")
        case .outcome:
            p.append("끝" + (method.map { ": \($0)" } ?? "") + " → " + (d.result?.label ?? e.terminal?.rawValue ?? "기록 없음"))
            p.append("소요 " + duration(d["ms"]))
            if let r = d.reason { p.append(r.label) }
            if let c = e.outcome?.exitCode { p.append("종료 코드 \(c)") }
            if let s = d["signal"] { p.append("신호 \(s)") }
            if let c = d.cause { p.append(c.label) }
            let r = refusalText(e)
            if !r.isEmpty { p.append(String(r.dropFirst(3))) }
        case .failure:
            p.append("실패" + (method.map { ": \($0)" } ?? ""))
            if let ph = e.phase { p.append("마지막 단계 \(ph.rawValue)") }
            p.append(errorText(e))
        case .change:
            p.append("전환: " + (method ?? "이전 방식") + " → " + (d.toMethod?.label ?? "분석부터 다시"))
            if let r = d.reason { p.append(r.label) }
            if let n = d["next"] { p.append("\(n)세대로 이어짐") }
        case .retry:
            p.append("재시도: " + (d.reason?.label ?? "기록 없음"))
            if let c = d["count"] { p.append("\(c)" + (d["limit"].map { "/\($0)" } ?? "") + "회째") }
            if let w = d["waitMs"] { p.append("대기 \(w)ms") }
            if let h = d["hosts"] { p.append("허용한 서버 \(h)곳") }
            if let n = d["next"] { p.append("\(n)세대로 이어짐") }
        case .abort: p.append("시작 전 중단" + (method.map { ": \($0)" } ?? "") + " · " + (d.reason?.label ?? "기록 없음"))
        case .skip: p.append("미실행" + (method.map { ": \($0)" } ?? "") + " · " + (d.reason?.label ?? "기록 없음"))
        case .stop: p.append((d.reason == .appRestarted ? "중단: " : "중단 요청: ") + (d.reason?.label ?? "기록 없음"))
        case .race:
            p.append("병렬 확인 정리: " + (method.map { "먼저 성공한 방식 \($0)" } ?? "성공한 방식 없음"))
            p.append("시작 \(d["started"] ?? 0) · 실패 \(d["failed"] ?? 0) · 취소 \(d["cancelled"] ?? 0) · 미실행 \(d["notRun"] ?? 0)")
            if let r = d.reason { p.append(r.label) }
        case .metrics:
            p.append("도구 측정값" + (method.map { ": \($0)" } ?? ""))
            if let m = d.metrics { p += [netText(m), pieceText(m), mergeText(m), toolText(m)].compactMap { $0 } }
        case .inspection: p.append("완료 검사: " + (d.inspection?.text ?? "기록 없음"))
        }
        if let c = cookieText(e) { p.append(c) }
        p += d.addresses.map { $0.text }
        p += (d.metrics?.json["requests"] as? [Any] ?? []).compactMap { DiagAddress(json: $0)?.text }
        if let m = d.message, e.kind != .failure { p.append("오류 문구: \(m)") }
        if d.trimmed { p.append("(긴 부분을 줄여 저장함)") }
        return p.joined(separator: " · ")
    }
}
