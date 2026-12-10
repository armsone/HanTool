import Foundation
import CoreGraphics

/// Mobile device profiles for HanTool browser
public enum MobileProfile: String, CaseIterable, Identifiable, Codable, Hashable {
    /// iPhone device profile
    case iPhone = "iPhone"

    /// Android phone device profile
    case androidPhone = "Android Phone"

    /// iPad device profile
    case iPad = "iPad"

    /// Android tablet device profile
    case androidTablet = "Android Tablet"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iPhone: return "iPhone"
        case .androidPhone: return "Android 폰"
        case .iPad: return "iPad"
        case .androidTablet: return "Android 태블릿"
        }
    }

    public var systemImageName: String {
        switch self {
        case .iPhone, .androidPhone: return "iphone"
        case .iPad, .androidTablet: return "ipad"
        }
    }

    /// User agent string for the device
    public var userAgent: String {
        switch self {
        case .iPhone:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1"
        case .androidPhone:
            return "Mozilla/5.0 (Linux; Android 13; SM-S908B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.6045.164 Mobile Safari/537.36"
        case .iPad:
            return "Mozilla/5.0 (iPad; CPU OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1"
        case .androidTablet:
            return "Mozilla/5.0 (Linux; Android 13; SM-T905F) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.6045.164 Safari/537.36"
        }
    }

    /// Logical width in CSS pixels
    public var width: Int {
        switch self {
        case .iPhone:
            return 390
        case .androidPhone:
            return 360
        case .iPad:
            return 768
        case .androidTablet:
            return 800
        }
    }

    /// Logical height in CSS pixels
    public var height: Int {
        switch self {
        case .iPhone:
            return 844
        case .androidPhone:
            return 720
        case .iPad:
            return 1024
        case .androidTablet:
            return 1280
        }
    }

    /// Rotated dimensions (width and height swapped for landscape mode)
    public var rotatedDimensions: (width: Int, height: Int) {
        switch self {
        case .iPhone:
            return (height: 390, width: 844)
        case .androidPhone:
            return (height: 360, width: 720)
        case .iPad:
            return (height: 768, width: 1024)
        case .androidTablet:
            return (height: 800, width: 1280)
        }
    }

    /// Device scale factor for high-DPI displays
    public var deviceScaleFactor: Double {
        switch self {
        case .iPhone:
            return 3.0
        case .androidPhone:
            return 2.625
        case .iPad:
            return 2.0
        case .androidTablet:
            return 2.0
        }
    }

    public func logicalSize(for orientation: MobileOrientation) -> CGSize {
        switch orientation {
        case .portrait:
            return CGSize(width: width, height: height)
        case .landscape:
            let rotated = rotatedDimensions
            return CGSize(width: rotated.width, height: rotated.height)
        }
    }

    public var navigatorPlatform: String {
        switch self {
        case .iPhone: return "iPhone"
        case .iPad: return "iPad"
        case .androidPhone, .androidTablet: return "Linux armv8l"
        }
    }

    public var maxTouchPoints: Int { 5 }

    public var supportsUserAgentData: Bool {
        switch self {
        case .androidPhone, .androidTablet: return true
        case .iPhone, .iPad: return false
        }
    }

    public var isMobileClientHint: Bool {
        switch self {
        case .iPhone, .androidPhone: return true
        case .iPad, .androidTablet: return false
        }
    }

    public var clientHintModel: String {
        switch self {
        case .androidPhone: return "SM-S908B"
        case .androidTablet: return "SM-T905F"
        case .iPhone: return "iPhone"
        case .iPad: return "iPad"
        }
    }
}

public enum MobileOrientation: String, CaseIterable, Codable, Hashable {
    case portrait
    case landscape

    public var displayName: String {
        switch self {
        case .portrait: return "세로"
        case .landscape: return "가로"
        }
    }
}

public struct TabMobileMode: Equatable, Codable, Hashable {
    public var profile: MobileProfile
    public var orientation: MobileOrientation

    public init(profile: MobileProfile, orientation: MobileOrientation = .portrait) {
        self.profile = profile
        self.orientation = orientation
    }

    private static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let json = String(data: data, encoding: .utf8),
              json.count >= 2 else {
            return "\"\""
        }
        return String(json.dropFirst().dropLast())
    }

    public var emulationScriptSource: String {
        let size = profile.logicalSize(for: orientation)
        let w = Int(size.width)
        let h = Int(size.height)
        let orientType = orientation == .portrait ? "portrait-primary" : "landscape-primary"
        let angle = orientation == .portrait ? 0 : 90
        let ua = Self.jsString(profile.userAgent)
        let platform = Self.jsString(profile.navigatorPlatform)
        let maxTouch = profile.maxTouchPoints
        let dpr = profile.deviceScaleFactor
        let supportsUAData = profile.supportsUserAgentData ? "true" : "false"
        let isMobileHint = profile.isMobileClientHint ? "true" : "false"
        let modelHint = Self.jsString(profile.clientHintModel)

        return """
        (() => {
            try {
                const stateKey = Symbol.for('__htdMobileState');
                const updateKey = Symbol.for('__htdMobileOrientationUpdate');
                const state = {
                    ua: \(ua),
                    platform: \(platform),
                    maxTouchPoints: \(maxTouch),
                    dpr: \(dpr),
                    width: \(w),
                    height: \(h),
                    orientType: "\(orientType)",
                    angle: \(angle)
                };
                window[stateKey] = state;

                const defineGetter = (obj, prop, getter) => {
                    if (!obj) return;
                    try {
                        Object.defineProperty(obj, prop, {
                            get: getter,
                            configurable: true,
                            enumerable: true
                        });
                    } catch (_) {}
                };

                const navProto = typeof Navigator !== 'undefined' ? Navigator.prototype : navigator;
                defineGetter(navProto, 'userAgent', () => state.ua);
                defineGetter(navProto, 'platform', () => state.platform);
                defineGetter(navProto, 'maxTouchPoints', () => state.maxTouchPoints);
                defineGetter(window, 'devicePixelRatio', () => state.dpr);

                const screenProto = typeof Screen !== 'undefined' ? Screen.prototype : screen;
                defineGetter(screenProto, 'width', () => state.width);
                defineGetter(screenProto, 'height', () => state.height);
                defineGetter(screenProto, 'availWidth', () => state.width);
                defineGetter(screenProto, 'availHeight', () => state.height);

                const orientListeners = new Set();
                const orientObj = {
                    get type() { return state.orientType; },
                    get angle() { return state.angle; },
                    onchange: null,
                    addEventListener(type, fn) {
                        if (type === 'change' && typeof fn === 'function') orientListeners.add(fn);
                    },
                    removeEventListener(type, fn) {
                        if (type === 'change') orientListeners.delete(fn);
                    },
                    dispatchEvent(ev) {
                        if (ev && ev.type === 'change') {
                            if (typeof this.onchange === 'function') this.onchange(ev);
                            for (const fn of orientListeners) {
                                try { fn.call(this, ev); } catch (_) {}
                            }
                        }
                        return true;
                    },
                    lock() { return Promise.resolve(); },
                    unlock() {}
                };
                defineGetter(screenProto, 'orientation', () => orientObj);
                defineGetter(window, 'orientation', () => state.angle);

                if (\(supportsUAData)) {
                    const brands = [
                        { brand: 'Chromium', version: '119' },
                        { brand: 'Google Chrome', version: '119' },
                        { brand: 'Not?A_Brand', version: '24' }
                    ];
                    const fullVersionList = [
                        { brand: 'Chromium', version: '119.0.6045.164' },
                        { brand: 'Google Chrome', version: '119.0.6045.164' },
                        { brand: 'Not?A_Brand', version: '24.0.0.0' }
                    ];
                    const uaData = {
                        brands,
                        mobile: \(isMobileHint),
                        platform: 'Android',
                        getHighEntropyValues(hints) {
                            const result = { brands, mobile: \(isMobileHint), platform: 'Android' };
                            if (Array.isArray(hints)) {
                                if (hints.includes('platformVersion')) result.platformVersion = '13.0.0';
                                if (hints.includes('model')) result.model = \(modelHint);
                                if (hints.includes('architecture')) result.architecture = '';
                                if (hints.includes('bitness')) result.bitness = '';
                                if (hints.includes('uaFullVersion')) result.uaFullVersion = '119.0.6045.164';
                                if (hints.includes('fullVersionList')) result.fullVersionList = fullVersionList;
                            }
                            return Promise.resolve(result);
                        },
                        toJSON() {
                            return { brands, mobile: \(isMobileHint), platform: 'Android' };
                        }
                    };
                    defineGetter(navProto, 'userAgentData', () => uaData);
                }

                window[updateKey] = (newW, newH, newType, newAngle) => {
                    state.width = newW;
                    state.height = newH;
                    state.orientType = newType;
                    state.angle = newAngle;
                    try { orientObj.dispatchEvent(new Event('change')); } catch (_) {}
                    try { window.dispatchEvent(new Event('orientationchange')); } catch (_) {}
                    try { window.dispatchEvent(new Event('resize')); } catch (_) {}
                };
            } catch (_) {}
        })();
        """
    }

    public var orientationUpdateScriptSource: String {
        let size = profile.logicalSize(for: orientation)
        let w = Int(size.width)
        let h = Int(size.height)
        let orientType = orientation == .portrait ? "portrait-primary" : "landscape-primary"
        let angle = orientation == .portrait ? 0 : 90
        return "window[Symbol.for('__htdMobileOrientationUpdate')]?.(\(w), \(h), \"\(orientType)\", \(angle));"
    }
}
