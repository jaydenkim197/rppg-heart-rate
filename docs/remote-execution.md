# 원격 MATLAB 실행 환경과 재개 기록

2026-11-28 KST. 중앙 `feat/signal`과 GitHub가 일치한 `e44a51a97213f9c3c9e764e03e11ac744aa76ed8`을 두 장비에 배치했다. 이 단계에서 노트북은 파일 검증과 저장된 관측값의 소규모 채점만 실행했다. 기술 선정 절차와 평가 기준은 [사전 등록](selection-completion-protocol.md)을 그대로 적용한다.

## 장비 및 실행 검증

| 항목 | pc12 | pc14 |
|---|---|---|
| 기존 키 기반 SSH | 접속 성공 | 접속 성공 |
| Windows 11 Home | 빌드 26300 | 빌드 26200 |
| CPU | i9-13900, 24코어/32논리 프로세서 | i9-13900, 24코어/32논리 프로세서 |
| 총 RAM, 조사 시 여유 RAM | 31.75 / 22.91 GiB | 31.75 / 24.20 GiB |
| 저장 여유 C: / D: | 143.7 / 931.2 GiB | 109.2 / 927.1 GiB |
| GPU, 드라이버 | RTX 3060 12 GiB, 610.88 | RTX 3060 12 GiB, 610.88 |
| GPU 조사 시 유휴 사용률과 여유 VRAM | 0%, 11,718 MiB | 0%, 12,113 MiB |
| CUDA | 드라이버 표시 13.3, 별도 Toolkit 및 `nvcc` 경로 미발견 | 드라이버 표시 13.3, 별도 Toolkit 및 `nvcc` 경로 미발견 |
| MATLAB 설치 | R2024a 24.1.0.2594523 | R2024a 24.1.0.2594523 |
| Toolbox 설치 폴더 | Image Processing, Computer Vision, Signal Processing, Parallel Computing 표준 폴더 없음 | 네 Toolbox 표준 폴더 존재 |
| Toolbox 사용권과 실제 호출 | 미검증 | 미검증 |
| Windows HEVC 확장 | 2.5.48.0 존재 | 2.5.48.0 존재 |

두 PC의 MATLAB 실행 파일은 `C:/Program Files/MATLAB/R2024a/bin/matlab.exe`다. Windows WMI로 분리한 MATLAB 프로세스는 SSH를 끊었다가 접속했을 때도 남아 있었다. 두 장비의 Session 0과 같은 사용자의 로그인 세션에서 `-batch` 프로세스가 만들어졌으나 로그에 첫 명령 출력이 오지 않았다. 기존 사용자 설정을 건드리지 않고 별도 `MATLAB_PREFDIR`로 `disp(version)`만 실행한 검사도 각 120초를 넘겼다. 종료 코드가 나온 정상 MATLAB 배치, Toolbox 사용권, 자체 영상 디코딩, CPU/GPU 수치 비교는 확인하지 못했다.

설치의 온라인 라이선스 설정과 MathWorks Service Host는 확인했다. 별도의 라이선스 파일이나 환경 변수는 확인되지 않았고 공식 MathWorks HTTPS 서비스에 TLS 연결은 성공했다. 라이선스 부족이나 로그인 실패 메시지는 관측하지 못해 시작 지연의 원인은 미확정이다. 담당 계정에서 MATLAB 명령 창이 열리는지 먼저 확인해야 한다. pc12는 MATLAB이 시작된 뒤에도 필요한 Toolbox 설치와 사용권 확인이 필요하다. 임시 배치 프로세스와 테스트용 예약 작업은 모두 종료했다. [Windows 배치 실행 옵션](https://www.mathworks.com/help/matlab/ref/matlabwindows.html) · [R2024a 이후 Service Host 안내](https://www.mathworks.com/help/install/ug/what-is-mathworks-service-host.html)

## 복원 및 재개 기준

- 공간 필터 보완에서 완료된 10개 영상의 50개 MAT 파일을 노트북에 별도로 복사했다. 양쪽 원격 계정의 작업 폴더에 복원한 각 파일의 크기와 SHA-256이 노트북 원본과 일치했다. 이전 실행의 `2300d76` 분리 소스와 재생 변형 여섯 파일의 해시도 확인했다. 기존 시도의 상태는 **10/28**, 남은 영상은 **18개**다.
- 원격의 실험 입력은 각 원격 사용자 계정의 프로필 아래 별도 `workspace`에 두었다. 복제한 개발 매니페스트를 원격 영상 루트와 `subjectN/vid.avi` 상대 경로로 연결한다. 원본 매니페스트와 체크포인트는 보존한다. 노트북의 복제 매니페스트에서 84개 개발 창이 영상 루트의 경로로 올바르게 연결되는 것을 확인했다. 복원된 바이트는 확인했으며, R2024a에서 읽어서 같은 평가 결과를 내는지는 이어서 검증해야 한다.
- 기존 공개 개발 영상 1개와 앞서 저장한 원본 ROI 좌표, 타임스탬프, 다섯 필터 관측 및 B/D 참조 출력을 준비했다. 첫 검증은 같은 영상의 바이트 해시, 시간·ROI·Raw/필터 RGB, FFT·SQI·BPM·실패 상태를 비교한다. 프레임, ROI 및 RGB는 그대로 비교하고 FFT 등 부동소수 출력에는 상대 범위 `1e-9 * max(1, 기준값 최대 절댓값)` 이내와 동일한 NaN 위치 및 상태를 요구한다. 원격 실행이 가능해지면 사용 가능한 Toolbox와 합성 selftest, 4K 회전 HEVC의 표시 해상도·시각부터 확인한다.
- 비교를 통과한 장비에서 영상 단위 작업 ID를 배정한다. 배정은 측정한 처리 시간과 사용 가능한 메모리로 정한다. 복원분은 건너뛰고, 미완료 영상은 한 작업자만 처리한다. 수신한 MAT 파일의 크기·해시·영상 ID·후보 집합을 검증한 뒤 중앙 체크포인트에 합친다. 영상별 상태와 런타임은 GitHub의 개인 데이터 제외 규칙이 적용되는 로컬 로그에 보관한다.
- 자체 촬영 데이터는 동의 범위가 확인된 두 지정 계정에서 처리할 수 있다. 이번 환경 검증 단계의 원격 자료는 합성 영상과 공개 개발 메타데이터·관측값이었다. 자체 영상 54개, 기준 BPM, Apple Health 전체 ZIP은 원격으로 전송하지 않았다. 기준 BPM은 이후에도 중앙에서 결합한다. 공개 독립 검증과 자체 평가는 최종 설정 고정 전에는 시작하지 않는다.

중앙의 실험 입력과 환경 로그는 `results/remote-execution/`에 있다. [공간 필터 기존 재생 절차](../results/README.md#추적-설정을-적용한-공간-필터-재실행) · [직전 기술 선정 기록](selection-results-v2.md)

## 2026-11-29 pc14 R2026b 실행 확인

pc14에 MATLAB R2026b Update 1(26.2.0.3433840)과 필요한 Toolbox 네 종을 설치했다. 사용자 인증 후 기존 SSH 계정에서 `matlab -batch`를 실행해 릴리스와 배치 모드를 확인했고, 종료 코드는 0이었다.

| Toolbox | 확인한 동작 |
|---|---|
| Image Processing | `medfilt2`가 중앙 이상 픽셀을 제거했고 `imbilatfilt`가 상수 영상을 보존했다. |
| Computer Vision | `vision.PointTracker`가 이동시킨 점 3/3개를 추적했다. 최대 오차는 0.001픽셀이었다. `vision.CascadeObjectDetector`도 호출했다. |
| Signal Processing | `butter`와 `filtfilt`를 적용했을 때 1.25 Hz 이득은 0.999, 9 Hz 이득은 0.004였다. |
| Parallel Computing | `parpool('Processes',2)`로 로컬 작업자 2개를 열고 `parfeval`로 계산한 결과 45를 회수했다. |

이 결과는 pc14의 배치 실행과 Toolbox 동작 검증이며, 현재 단계의 영상 디코딩·개발 영상 동등성·실험 재개는 별도 검증 대상이다. pc12 상태는 위 초기 기록을 따른다. 실행 로그는 로컬 `results/remote-execution/pc14-r2026b-toolbox-verification.log`에 보관했다.

## pc14 보완 공간 필터 재개 자격 확인

R2026b에서 이전 보완 비교의 공개 개발 AVI 한 편과 재생 소스의 SHA-256을 확인했다. 같은 AVI에서 네이티브 디코딩 시각 오차는 0초였고, 원본 KLT+NCC의 ROI 좌표·유효 마스크·Raw RGB와 다섯 공간 필터의 RGB 배열이 일치했다. 보완 분석 창에서 FFT, BPM, SQI, 성공·실패 상태가 등록된 동등성 기준을 충족했다. 다섯 필터를 재생해 RGB를 얻는 데 pc14에서 13.34초가 걸렸다.

합성 B 프레임 HEVC MOV는 2160×3840 RGB 12프레임으로 읽혔다. QuickTime 편집 목록을 적용한 프레젠테이션 시각에 비해 MATLAB의 `CurrentTime`이 최대 0.033333333초 달랐다. `CurrentTime=0`으로 시작해도 첫 프레임 뒤 차이가 남았고, 하드웨어 가속 켬·끔 모두 같은 최대 오차였다. 자체 촬영 MOV의 1 µs 시각 기준 검증은 보류한다. 이번 공간 필터 보완의 입력 AVI는 별도로 동등성에 통과해 진행한다.

기존 보완 체크포인트 50개를 크기와 SHA-256으로 재검증했다. pc14의 작업자 3개가 미완료 AVI 18개를 서로 겹치지 않게 처리한다. 영상 파일은 전송과 바이트 수 확인이 끝난 뒤 작업자에게 전달한다. 노트북은 전송·상태 점검·Git 동기화에 사용했다.
