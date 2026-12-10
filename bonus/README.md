# MATLAB 다중 인물 rPPG 보너스

카메라나 저장된 RGB 영상에서 여러 얼굴을 찾고, 얼굴별 RGB 신호로 심박수를 추정합니다. 왼쪽에는 얼굴 박스와 ID·BPM, 오른쪽에는 같은 ID의 필터링된 파형과 신호 품질(SQI)을 표시합니다. 기본 심박 추정은 팀이 선정한 `rppg_auto.m`의 Method D를 사용합니다.

## 실제 3인 실행 화면

실제 단체 영상의 약 25초 시점에 세 사람을 따로 추적한 화면입니다. 참가자 영상과 개별 BPM 숫자를 가린 공개용 캡처입니다. 세 ID의 얼굴 박스·파형·신호 품질(SQI)을 화면에서 확인할 수 있습니다.

![3인 rPPG Method D 실행 화면](assets/bonus-result-screen.png)

## 실행과 시연

압축을 풀고 MATLAB의 Current Folder에서 `bonus` 폴더를 엽니다. Computer Vision Toolbox와 Image Processing Toolbox가 필요합니다. 아래에서 MP4 경로를 실제 영상 경로로 바꿉니다.

```matlab
% 촬영 영상. 표시 창을 닫으면 종료합니다.
report = bonus_multiperson("C:/경로/두사람.mp4", MaxPeople=2);

% USB 웹캠. MATLAB Support Package for USB Webcams 설치가 필요합니다.
report = bonus_multiperson("webcam", MaxPeople=2);

% 파일을 창 없이 분석하고 ID별 결과를 확인합니다.
report = bonus_multiperson("C:/경로/두사람.mp4", MaxPeople=2, Show=false);
disp(report.updates)

% 영상 없이 심박 계산과 ID 유지 동작을 확인합니다.
bonus_selftest
```

두 명이 얼굴을 가리지 않고 정면을 보는 20~30초 RGB 영상을 권장합니다. 영상이 열리지 않으면 H.264 MP4를 사용합니다. 첫 8초 이상은 `collecting`으로 표시되며, 신호가 모이면 ID별 BPM·파형·SQI가 갱신됩니다. `hold`는 이전 유효 추정값과 경과 시간을 표시합니다. `report.updates`에는 갱신 시각, ID, 화면 BPM, 새 BPM, SQI와 상태가 들어 있습니다.

## 구현

- Cascade로 여러 얼굴을 주기적으로 검출하고 얼굴 박스의 위치·크기로 ID를 이어갑니다. 검출 사이의 움직임은 ID별 KLT로 추적합니다. 겹침 때문에 연결이 모호하거나 KLT 추적이 끊기면 영향을 받은 ID의 관측 버퍼를 초기화합니다. 이마와 양쪽 볼의 RGB는 입력 영상의 원래 픽셀에서 각각 읽습니다.
- 얼굴 ID마다 최신 12초의 RGB 신호를 유지하고, 8초 이상 모였을 때 재표본화합니다. 팀 Method D처럼 ROI별 1.6초 POS, 0.7–3.0 Hz 대역통과, Hann 창과 FFT를 사용합니다. SQI가 0.15 이상인 ROI의 BPM을 품질로 가중 평균하고, 품질이 가장 높은 ROI의 파형을 표시합니다. 이미 관측한 프레임만 사용합니다.
- 새 SQI가 낮으면 직전 BPM을 최대 3초간 보류 상태로 표시합니다. 측정 불가 상태에는 BPM을 비웁니다. 큰 움직임과 겹침 뒤에 돌아온 얼굴의 동일인 재획득, 운동 후 회복 심박은 이 시연에서 검증하지 않았습니다.

## 검증 범위

MATLAB R2026a Update 5에서 서로 다른 색 변화 주기를 넣은 합성 2인 영상 280프레임을 검증했습니다. 72 BPM과 102 BPM을 각각 72.024 BPM과 101.997 BPM으로 추정했고, 두 ID의 얼굴 박스·BPM·파형·SQI가 함께 표시됐습니다. 동일한 합성 ROI 입력에서 팀 Method D 원본과 BPM·SQI·파형이 일치했습니다.

제공된 정면 3인 영상의 20fps MP4 테스트본에서 모든 프레임을 처리했습니다. 세 ID를 유지했고, 영상의 8.25~73.50초에는 세 사람의 새 BPM이 함께 갱신됐습니다. 실제 심박 정확도를 평가하려면 같은 구간의 개인별 기준값이 필요합니다. 이 실행은 저장 영상 입력을 검증했으며 웹캠은 추가 확인이 필요합니다.

## 팀 코드에 합치기

`bonus/` 폴더를 팀 저장소에 복사하고 MATLAB에서 `addpath('bonus')`를 실행합니다. Method D의 신호 계산도 이 폴더에 포함했습니다. 기존 단일 인물 함수와 이름이 충돌하지 않도록 진입점과 보조 함수에 `bonus_` 접두사를 썼습니다.

| 바꿀 부분 | 위치 또는 호출 옵션 |
| --- | --- |
| 카메라, 화면, 갱신 주기 | `bonus_multiperson.m`, `AnalysisPeriod`, `WindowSeconds`, `MinWindowSeconds` |
| 얼굴 검출기 | `DetectorFcn`에 회색조 프레임을 입력받아 `N×4` `[x y w h]` 박스를 반환하는 함수 핸들을 지정 |
| ID 연결과 프레임 간 움직임 | `bonus_track_faces.m`, `bonus_klt.m`, `TrackWithKLT=false`로 검출 전용 실행 가능 |
| 심박 계산 교체 | `EstimatorFcn`에 `(times, roiRgb, config)`를 받는 함수 핸들을 지정하고 `EstimatorLabel`을 변경 |

`roiRgb`의 모양은 `N×3×3`이며 축은 관측 시각, RGB 채널, 이마·왼쪽 볼·오른쪽 볼 순입니다. 추정기는 `bpm`, `quality`, `waveTimes`, `wave`, `status` 필드를 반환합니다. 상태는 `collecting`, `high`, `moderate`, `low`, `invalid`입니다. 공식 거리 평가의 분석 구간은 60초이며, 이 보너스는 실시간 표시를 위해 최근 12초를 사용합니다.

## 참고한 팀 구현

- ROI 위치, POS 투영, 대역통과·FFT와 품질 가중 결합을 재사용했습니다. [팀 선정 MATLAB `rppg_auto.m`](https://github.com/jaydenkim197/rppg-heart-rate/blob/d2ba48c1fce22f5320685d27d333b653534f593a/docs/sangjun/rppg_auto.m)
- 얼굴 ID별 버퍼와 품질이 낮을 때의 보류 방식, KLT 추적을 참고했습니다. [팀 신호 설계](https://github.com/jaydenkim197/rppg-heart-rate/blob/feat/signal/docs/master-design-specification.md)
- Adaptive V7의 짧은 이동창과 본인 MATLAB 코드의 실시간 확장에 필요한 구조를 검토했습니다. [팀 Python 구현](https://github.com/jaydenkim197/rppg-heart-rate/tree/hi) · [본인 MATLAB 실험 PR](https://github.com/jaydenkim197/rppg-heart-rate/pull/2)
