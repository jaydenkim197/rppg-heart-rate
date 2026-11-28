# 고정 평가 실행

고정 파일은 공통 추적·시간 처리와 방법별 A~D, pooled POS 설정을 명시하는 JSON이다. 독립 또는 자체 평가의 성능을 보기 전에 고정 파일과 구현 Git 커밋을 정한다. 동일 영상과 구간을 각 방법으로 한 번씩 평가한다. `code_commit`은 평가 함수가 포함된 40자리 Git 커밋이며 실행 전 소스가 이 커밋과 일치해야 한다. 독립 평가 결과로 고정 파일을 갱신해 같은 데이터를 다시 선발하지 않는다.

- `revision`, `code_commit`, `candidates`를 입력한다. `candidates`는 고유한 `name`, `method`와 `overrides` 객체를 가진 다섯 항목으로 A, B, C, D, POS를 한 번씩 포함한다. 모든 방법은 추적·마스크·시간 조건을 공유한다. POS와 D의 POS 창도 같다.
- `roi_seed`의 `mode`는 `cascade` 또는 `registered`다. 자동 초기화는 첫 표시 프레임에서 기본 `vision.CascadeObjectDetector`로 면적이 가장 큰 검출을 선택한다. `scales`는 검사 순서대로 긴 변의 픽셀 수를 지정하며 0은 원본 표시 크기다. `fractions`는 얼굴 검출 상자 기준 `[x,y,width,height]` 비율의 세 행이다. 등록 방식은 검출 결과와 BPM 비교를 분리하고 첫 프레임에서 미리 정한 `video_id,roi_boxes_json` CSV를 사용한다. 모든 방법이 같은 초기 ROI를 사용한다.
- `field_gates`의 `expected_trials`는 거리별 전체 9회다. `min_valid`와 `min_paired`는 각 8회이고, `max_mae_bpm`은 15, `min_within_10_pct`는 50이다. 유효 추정률은 전체 시도에서 산출하며 10 BPM 이내 비율의 분모는 기준값이 있는 전체 시도다.
- `independent_min_reference_subjects`, `independent_min_reference_trend_pairs`, `independent_min_paired`는 독립 배치용 최소 수다. 연속 15초 창의 동일 방법 추정과 [등록 지표](selection-preregistration.md)를 적용한다. 통과 여부를 방법별로 보고한다.

## v1 실행 고정

[고정 JSON](../configs/frozen-evaluation-v1.json)의 구현은 `2b0c96d5bff43f12ed14bc1803cc765d6bced063`이며 원격 추정 환경은 pc14의 MATLAB R2026b Update 1, `26.2.0.3433840`이다. [최종 개발 조합 비교](selection-results-v2.md#최종-조합-개발-확인)의 28명 결과에 따라 고정했다.

| 방법 | 최종 신호 구성 |
|---|---|
| A | 유효 피부 ROI 픽셀 수를 사용해 결합한 Raw Green |
| B | 같은 ROI의 3×3 Median RGB에서 결합한 Green |
| C | 결합 RGB의 `G/(R+G+B)` |
| D | ROI별 1.6초 POS, Relative Peaks SQI 0.15 이상을 사용한 Weighted Fusion |
| pooled POS | 동일 Raw ROI를 먼저 결합해 1.6초 POS를 적용하는 대조 |

공통 처리에는 첫 표시 프레임의 원래 크기 Cascade 최대 면적 검출과 3개 ROI, KLT+NCC 재검출, Raw 포화 정책, 2차 Butterworth 0.7–3.0 Hz, 전체 분석 창, Hamming, 4배 Zero Padding과 최대 스펙트럼 빈을 적용한다. NCC 최소 상관은 0.65, KLT 특징점 범위는 4~80개, 최대 양방향 오차는 2픽셀이다. 공통 최소 분석 길이는 5초, 최대 간격 비율은 1.5, 최소 대역 에너지 비율은 0.001, Butterworth 반사는 3초다. 방법별 재사용 과정과 기본 임계값은 동일 커밋의 [설정과 구현](../matlab/config.m)에서 확인할 수 있다.

## 현장 자료

```matlab
addpath('matlab');
t = prepare_frozen_trials(aligned_path, "final", freeze_path, ...
    MetadataCsv=intake_manifest_path);
result = run_frozen_evaluation(t, freeze_path, output_path);
```

`aligned_path`는 `prepare_field_reference`로 작성한 `experiments_aligned.csv`다. 원본의 내장 PTS와 표시 크기는 `MetadataCsv`로 연결한다. 상대 영상 경로의 기준 디렉터리는 각 매니페스트 위치이고, 공통 루트의 상대 경로를 쓴 경우 `VideoRoot`를 전달한다. 수동 초기화 동결에는 `RoiCsv`를 추가한다.

고정 JSON의 `field_decoder`는 원본 표시 방향을 적용한 RGB24를 FFmpeg에서 MATLAB에 직접 전달한다. `RPPG_FIELD_FFMPEG`에 SHA-256이 일치하는 실행 파일의 경로를 지정한다. FFmpeg의 비디오 스트림만 읽고, 표시 타임스탬프를 보존하며, 분석에 포함하지 않는 첫 경계 프레임까지 검증한다. 출력 프레임 번호·표시 크기·정수 PTS와 시간 단위를 추출해 원본 PTS 표와 1 μs 이내로 대조한다. 신호 처리에는 원본 PTS의 `[0,60)`을 사용한다. 초기 ROI 검출도 같은 디코더의 첫 표시 프레임을 사용한다. 순서나 시각이 일치하지 않으면 포착된 성능 실패와 구분해 평가를 중단한다. ROI 초기화 등으로 추정이 먼저 끝난 영상도 디코딩만 별도로 검증한다. [FFmpeg 입력·시각 보존 옵션](https://ffmpeg.org/ffmpeg.html)

여러 MATLAB 세션에서 영상 단위로 같은 매니페스트와 출력 위치를 사용해 실행할 수 있다. 각 세션은 `Worker=1,Workers=n`처럼 서로 다른 작업 번호를 전달한다. `Worker=i,Workers=n`은 전체 영상 순서의 `i:n:end`만 계산하고 결과 파일을 합치지 않는다. 모든 작업이 끝나면 `AggregateOnly=true`로 병합한다. 누락 체크포인트가 있으면 이 호출에서 새로 평가하지 않고 중단한다. 인수 없이 다시 실행하면 일치하는 체크포인트를 재사용하고 남은 영상을 처리한다.

원격 영상 처리에서 Apple Watch 기준을 로컬에 보관하려면 54행의 영상 매니페스트에서 `gt_bpm`을 모두 NaN으로 놓고 시각 정렬·건강 기록 필드를 빼낸다. 원격에서 같은 작업 번호로 실행한 뒤 `AggregateOnly=true,ExportBlindObservations=true`로 `field_observations.mat`을 생성한다. 중앙에서 Apple Watch가 정렬된 시험표, 같은 고정 JSON 및 복사한 관측 파일로 `AggregateOnly=true,BlindObservationsPath=…`를 호출한다. 모든 원본 SHA-256과 영상·구간·피험자·거리·방법 조합을 일치시킨 뒤 표와 그래프를 생성한다. 이 병합에서는 영상을 다시 읽지 않는다.

`tools/run_frozen_cohort.m`은 동일한 절차에 `prepare`, `worker`, `aggregate`, `join` 진입점을 제공한다. 전용 실행 폴더의 `trials.csv`, `videos/`, 현장의 `media.csv` 또는 독립의 `registered_splits.csv`를 입력으로 사용한다. 작업자는 값이 고정된 `Worker`와 `Workers`를 사용하고, 재실행에는 같은 폴더와 고정 JSON을 전달한다. `field_decode_audit.csv`는 영상별 프레임 수, 60초 이후 첫 경계 PTS, 표시 크기와 원본 PTS 차이를 기록한다.

### pc14 실행과 중앙 집계 재현

pc14와 중앙 작업공간에서 저장소의 루트로 이동해 `matlab`과 `tools`를 MATLAB 경로에 추가한다. `runRoot`는 영상과 블라인드 매니페스트를 준비한 pc14 실행 폴더의 절대 경로다. `freezePath`는 저장소의 고정 JSON을 지정한다. pc14의 환경 및 영상 배치 조건은 [원격 실행 기록](remote-execution.md)을 따른다.

```matlab
addpath('matlab','tools');
freezePath = string(fullfile(pwd,'configs','frozen-evaluation-v1.json'));
run_frozen_cohort("prepare","final",freezePath,runRoot);
% 각 세션에 1, 2, 3 중 서로 다른 workerIndex를 지정한다.
run_frozen_cohort("worker","final",freezePath,runRoot,Worker=workerIndex,Workers=3);
% 세 세션이 성공적으로 종료된 뒤 한 번 실행한다.
run_frozen_cohort("aggregate","final",freezePath,runRoot);
```

중단된 세션은 동일 경로와 작업 번호로 `worker`를 재실행한다. 일치하는 체크포인트를 건너뛰고 영상별 파일을 이어 작성한다. `aggregate`는 각 영상의 기록과 270개 시도, 고정 설정 및 원본 PTS를 검증한다. 독립 배치는 같은 `prepare`, `worker`, `aggregate` 호출에서 `"independent"`와 독립 실행 폴더를 사용한다.

중앙의 `localRoot`에는 Apple Watch 기준이 들어 있는 `trials.csv`와 원본 SHA-256, PTS 표 경로, 표시 크기를 가진 `media.csv`를 둔다. 실제 집계에서는 `media.csv`에 일반 쉼표 헤더와 저장소 루트 기준 슬래시 상대 경로를 사용해 CSV 구분자 자동 감지 오류를 해결했다. `remotePin`은 회수한 `freeze.json`이며 저장소에 등록된 내용과 비교한다. 원격 ZIP 해시를 확인한 뒤 관측 파일 `observations`의 절대 경로를 지정한다.

```matlab
run_frozen_cohort("join","final",remotePin,localRoot,ObservationPath=observations);
```

중앙 집계의 입력은 이미 추출된 신호와 60초 기준값이다. 최종 표와 그래프는 `localRoot/output/`에 놓고 개별 시도와 파형을 로컬에 보관한다.

## 공개 독립 자료

```matlab
t = prepare_frozen_trials(independent_manifest_path, "independent", ...
    freeze_path, ReferenceRoot=ubfc_dataset2_path);
result = run_frozen_evaluation(t, freeze_path, output_path);
```

등록된 14인의 CSV는 영상당 한 행을 담는다. 함수는 처음 [0,30), [0,15), [15,30)초를 생성하고 제공 데이터의 접촉 PPG를 같은 [기준 규격](ubfc-reference.md)으로 산출한다.

### v1 공개 독립 검증 결과

2026-11-29 KST. 고정 커밋의 pc14 R2026b 작업자가 등록된 14명, 42개 분석 창에서 A~D 168회와 pooled POS 42회를 실행했다. 첫 프레임 ROI는 14/14명에서 초기화됐다. 30초 기준은 12/14명, 두 15초 기준 변화 쌍은 13/14명이었다. 모든 방법은 30초 추정 13/14회, 기준과 추정이 모두 있는 11회를 기록했다. 변화 쌍 유효률은 모두 12/13이었다. 원래 210행의 실패 10회는 신호 비유한·결측 8회와 사용 가능한 POS ROI 부족 2회였다.

| 방법 | 개발 MAE (BPM) | 독립 MAE (BPM) | 개발 → 독립 오차 SD RMS (BPM) | 개발 → 독립 ΔBPM MAE (BPM) | 독립 ±10 BPM | 독립 판정 |
|---|---:|---:|---:|---:|---:|---|
| A | 12.83 | 13.73 | 7.65 → 16.92 | 6.38 → 14.32 | 75.0% | 일관성·변화량 기준 미달 |
| B | 12.83 | 13.73 | 7.46 → 17.00 | 5.99 → 14.99 | 75.0% | 일관성·변화량 기준 미달 |
| C | 6.07 | 3.42 | 8.77 → 3.13 | 5.94 → 2.90 | 75.0% | 통과 |
| D | 4.59 | 2.61 | 4.14 → 3.18 | 3.57 → 2.88 | 83.3% | 통과 |
| pooled POS | 3.23 | 3.39 | 6.54 → 3.25 | 4.11 → 3.09 | 75.0% | 통과 |

A와 B의 두 미달 항목에는 각각 12 BPM 상한을 적용했다. D는 30초 공통 기준·추정 11회에서 pooled POS보다 평균 절대 오차가 0.78 BPM 낮았으며 두 방법의 유효 추정 수는 같았다. 소규모 독립 표본의 관측 차이다. 설정을 유지하고 미달 항목을 그대로 보고한다. 두 모집단의 개발·독립 수치는 서로 다른 사람에서 측정됐다.

작업자 종료 상태와 체크포인트 14개를 확인했다. 수신한 168+42행에서 참조 일관성, 등록 창과 시도 키, 오차 및 지표, 다섯 판정을 재계산해 일치했다. CSV와 실패 행은 로컬 `results/independent-frozen-v1/pc14/output/`에 있다.

## 결과

A~D 216행은 별도로 보존한다. pooled POS 대조군 54행, D와 POS의 공통 유효 기준 쌍 및 성공·실패 비대칭, 반복별·피험자 내 반복 지표, 신호 그래프를 로컬 폴더에 저장한다. `signal_traces.mat`에 영상별 Method A의 RGB·필터링·FFT 진단 배열을 보존한다. 대표 그래프는 사전 정한 첫 영상의 배열을 사용한다. 이동 FFT 길이가 고정된 경우 첫 하위 창의 처리 파형과 FFT를 표시한다. 출력할 처리 파형이 없는 경우 그 사실을 표시한다.

거리별 검출은 예상 개수와 유효 조건을 검사하고, 절대 측정에는 기준 쌍·MAE·10 BPM 조건도 적용한다. 0.5m부터 연속으로 통과한 마지막 거리와 더 먼 곳에서 단독으로 통과한 거리를 각각 기록한다. 안정 촬영만으로 추세 추적 가능 거리를 확정하기는 어렵다.

### v1 기본 거리 평가 완료

2026-11-29 KST에 고정 설정으로 자체 영상 54개를 평가했다. A~D 216회와 pooled POS 54회 모두 유효 추정과 동일 구간의 기준을 확보했다. A~D의 거리별 판정 24개가 모두 등록 기준을 충족했고, 각 방법의 연속 절대 측정 거리는 실제 시험 상한인 5 m였다. 안정 상태로 촬영한 세 사람의 표본에서 얻은 결과이므로 다른 조건이나 5 m를 넘는 거리에는 별도 검증이 필요하다.

54개 공통 기준 쌍의 D와 pooled POS를 전체·거리별·피험자 및 거리별로 비교했다. 전체에서는 D의 평균 절대 오차가 작았으며 3 m와 4 m에서는 D의 평균 절대 오차가 컸다. 유효성의 차이는 관측되지 않았다. 워치의 표본 간격과 최대 공백, 별도 시계 오차 상한이 없는 점을 보고서에 기록했다. 동작, 가림, 운동 뒤 회복과 변화 감지 지연은 후속 평가 항목이다.

로컬 비공개 보고서는 `results/final-distance-v1/output/field_evaluation_report.md`다. 같은 폴더에 모든 270개 시도 CSV, 24개 거리 판정, 네 방법의 도달 거리, 반복 지표, D/POS 대응 비교, 판정에 사용한 원본 프레임 시각 검사와 성능 그래프가 있다. 54개 영상의 Method A RGB·필터링·FFT 배열을 원격 체크포인트와 대조했다. 처음 등록한 영상의 배열을 예시 그래프로 사용했다. 개별 영상·기준 BPM·추정값·신호는 로컬에 보관한다.
