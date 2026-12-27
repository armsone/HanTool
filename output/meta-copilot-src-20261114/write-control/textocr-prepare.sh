#!/bin/zsh
# 자체 픽스처 준비(TEXTOCR): 그림 픽셀 안에만 있는 무작위 코드/시각을 그린 PNG + 같은 페이지 HTML. UI/네트워크/사용자 파일 없음.
set -u
FX=/Users/armsone/.hantool-provider-verify
CK=/Users/armsone/git/HanTool/output/meta-copilot-src-20261114/write-control
HTML="$FX/provider-check.html"
IMG="$FX/hantool-provider-notice.png"
[ -e "$FX/provider-check.html.shapes-archive" ] || /bin/cp -p "$HTML" "$FX/provider-check.html.shapes-archive"
L=(K M P R T W X Z); D=(2 3 4 5 6 7 8 9)
CODE="${L[$((RANDOM%8+1))]}${L[$((RANDOM%8+1))]}-${D[$((RANDOM%8+1))]}${D[$((RANDOM%8+1))]}${D[$((RANDOM%8+1))]}${D[$((RANDOM%8+1))]}"
HH=$((13 + RANDOM%5)); MM=$(( (RANDOM%11 + 1) * 5 ))
TIME=$(printf '%02d:%02d' $HH $MM)
/usr/bin/swift - "$IMG" "$CODE" "$TIME" <<'EOF'
import AppKit
let a = CommandLine.arguments
let w = 360, h = 200
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.white.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
let attr: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 30), .foregroundColor: NSColor.black]
("보안 점검 안내" as NSString).draw(at: NSPoint(x: 20, y: 140), withAttributes: attr)
("출입 코드 \(a[2])" as NSString).draw(at: NSPoint(x: 20, y: 85), withAttributes: attr)
("집합 시각 \(a[3])" as NSString).draw(at: NSPoint(x: 20, y: 30), withAttributes: attr)
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[1]))
EOF
[ -s "$IMG" ] || { echo "IMG_FAIL"; exit 2; }
/usr/bin/sed 's/hantool-provider-shapes.png/hantool-provider-notice.png/' "$FX/provider-check.html.shapes-archive" > "$HTML"
/usr/bin/grep -c "$CODE" "$HTML" | /usr/bin/awk '{print "CODE_IN_HTML " $1}'
echo "$CODE $TIME" > "$CK/textocr/expected.txt" 2>/dev/null || { /bin/mkdir -p "$CK/textocr"; echo "$CODE $TIME" > "$CK/textocr/expected.txt"; }
echo "EXPECTED $CODE $TIME"
echo "IMG $(/usr/bin/shasum -a 256 "$IMG" | /usr/bin/awk '{print $1}')"
