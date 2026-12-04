# 한툴 공개 토렌트 중계

한툴 전용 프로그램은 작업마다 새 IPv8 키를 만들고 Tribler 공개망의 두 홉 회로를 엽니다. 마지막 노드는 BitTorrent 출구 역할을 스스로 광고한 노드여야 합니다. 다른 사용자의 중계와 출구 역할은 꺼져 있습니다. 직통 피어 연결은 허용하지 않습니다. 다운로드 엔진은 macOS에서 현재 세션의 Unix 소켓만 사용할 수 있습니다. IPv8가 사용하던 회로를 종료하면 한툴은 전송을 멈추고 국가 자료로 확인된 새 해외 출구를 기다립니다. 기존 엔진은 일시 정지합니다. 새 회로가 열리면 새로운 기기 비식별 피어 ID와 출구에 맞는 임시 DHT ID로 피어를 다시 찾습니다. 기존 검증 조각은 같은 다운로드에서 이어받습니다. 공개망의 가용성은 참여자에 따라 달라집니다.

출구 국가 자료는 [DB-IP Country Lite](https://db-ip.com/db/download/ip-to-country-lite) 2026-12의 IPv4 범위입니다. 파일에 포함된 국가 분류이며 실제 장비의 물리적 위치를 보장하지 않습니다. 원본 CSV를 재현할 때는 이 폴더에서 `python3 pack_country.py dbip-country-lite-2026-12.csv.gz ipv4-country.bin`을 실행합니다. 출처와 라이선스는 Notices/DB-IP.txt에 있습니다.

이 Apple Silicon 로컬 빌드는 CPython 3.13.18, [py-ipv8 95422f2](https://github.com/Tribler/py-ipv8/tree/95422f27d875890e6e614d3867c3d533270122c4), [ipv8-rust-tunnels 0.1.76](https://pypi.org/project/ipv8-rust-tunnels/0.1.76/)과 PyInstaller 6.22.3을 사용합니다. 프로그램에는 Tribler 브라우저나 libtorrent가 필요하지 않습니다. 원본 Rust wheel의 로더가 요구하는 네 가지 X 라이브러리만 포함합니다. 이 구성은 외부 배포 전에 대응 소스와 라이선스 의무를 별도로 확인해야 합니다.

개발 환경에 해당 의존성을 준비하고 py-ipv8 소스를 PYTHONPATH에 추가합니다. HANTOOL_OVERLAY_XLIBS에 libX11.6.dylib, libxcb.1.dylib, libXau.6.dylib, libXdmcp.6.dylib가 있는 디렉터리를 지정하고 이 디렉터리에서 다음 명령을 실행합니다.

```sh
python3 -m PyInstaller --clean --noconfirm HanToolOverlay.spec
tar -czf ../../Vendor/VolunteerOverlay/HanToolOverlay-arm64.tar.gz -C dist HanToolOverlay
```

한툴 빌드는 이 아카이브를 앱에 포함하고 안쪽부터 서명합니다. 볼 수 있는 IP의 범위는 노드 역할에 따라 다릅니다. 첫 중계는 접속자의 인터넷 주소를, 마지막 중계는 피어 목적지를 볼 수 있습니다.
