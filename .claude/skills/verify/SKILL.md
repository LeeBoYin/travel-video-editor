---
name: verify
description: 驗證 Tempo（macOS 剪輯 App）的改動真的能用：跑 XCTest、實際操作 App、回讀匯出的 MP4。改完 native/Tempo 的程式、準備 commit、或使用者說「驗證」「確認能不能用」時使用。
---

# 驗證 Tempo 的改動

需要 Apple Silicon Mac 和 Xcode。在 Linux 或雲端環境沒辦法建置，直接說明沒驗到，不要用讀程式代替。

## 不能做的事

- 不讀 `docs/review/`（使用者私人資料）。`native/MediaLab/` 和 `check-0c-*.py` 是獨立實驗，不列入驗證。
- 原始素材只讀。不搬、不改名、不覆寫 `test videos (git ignore)/` 裡的檔案。
- 不把素材、截圖、成片加進 Git 或傳到外部。匯出檔放暫存目錄。
- 不自己把畫質、手感、聽感判定為通過，那要使用者看和聽。

## 1. 看改了什麼

| 改到 | 要做 |
|---|---|
| 只有文件 | 不用建置，確認內容和 PRD、程式一致 |
| 純計算（`RenderPlan`、`AudioTransitionPlan`） | 第 2 步，加上受影響功能的第 3 步 |
| 介面、預覽、播放 | 第 2、3 步 |
| `MP4Exporter`、`VideoCompositionBuilder`、`TimelineAudio`、`TimelinePlayback` | 第 2、3、4 步。預覽與匯出共用這些規則，兩邊都要驗 |

## 2. 自動測試

從 repo 根目錄執行。建置產物放暫存目錄，不弄髒專案。

```bash
xcodebuild -project native/Tempo/Tempo.xcodeproj -scheme Tempo \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/tempo-verify -parallel-testing-enabled NO test
```

- 只跑一組時加上 `-only-testing:TempoTests/ExportTests`，最後仍要跑完整的一輪。
- 測試會用程式產生小影片，不需要實拍素材。
- 記下總數、失敗數，以及新出現的編譯警告。
- 修 bug 或加規則時補測試。時間一律比對 `CMTime` 或影格編號，不用浮點秒數。

## 3. 實際操作 App

```bash
open /tmp/tempo-verify/Build/Products/Debug/Tempo.app
```

有電腦操作工具時自己操作；沒有的話，列出步驟請使用者做，並標成「待人操作」。

基本流程（素材代號對照 `docs/PHASE_0_VALIDATION.md` P0-1A）：

1. ⌘O 開啟 `test videos (git ignore)`，清單要列出影片，不列 `.LRF`。
2. 在「連播」依序選 DSCF2223.MOV、IMG_1870.MOV、IMG_1871.MOV（T07～T09，涵蓋 PCM、HDR 和直向）。
3. Space 播放和暫停。選第 2 段按 C，預設設定下應從 0.50 秒播到 5.50 秒。
4. 拖曳播放位置，放開後畫面要停在正確的那一格。
5. 到「試剪」做固定長度裁切，用左右鍵移動取景，Esc 能回上一步。

再試和這次改動有關的：

- 連續快速切換片段、反方向拖曳，舊畫面不能蓋掉新位置
- 片段太短或轉場餘量不足，要提示並改成硬切，總長不變
- 沒有音軌、多音軌、直向、不同幀率的素材
- 不選配樂、配樂比影片短
- 匯出中取消後重試、目的地已有同名檔（不能覆寫）

## 4. 回讀匯出的 MP4

用上面三段匯出到暫存目錄（預設每段 2 秒，共 6 秒、360 格），再檢查檔案：

```bash
ffprobe -v error -count_frames \
  -show_entries stream=codec_name,profile,width,height,pix_fmt,r_frame_rate,color_range,color_primaries,color_transfer,color_space,sample_rate,channels,nb_read_frames:format=duration \
  -of json "<匯出的檔案>"
```

| 項目 | 應該是 |
|---|---|
| 影像 | HEVC、3840×2160、`60/1` |
| 色彩 | primaries、transfer、space 都是 `bt709`，range 是 `tv` |
| 影格數 | 片長 × 60，一格不差 |
| 聲音 | 有聲時為 AAC、48000 Hz、2 聲道；全部無音軌時沒有聲音軌 |

AAC 封包會讓檔案的 `duration` 比影像多幾毫秒，以影格數為準。位深和位元率還沒定案（TD-009、TD-010），只記錄，不判定。

接著抽出頭、尾和每個切點前後的畫面，看有沒有黑幀、錯片、方向錯誤：

```bash
ffmpeg -v error -ss <秒> -i "<匯出的檔案>" -frames:v 1 "<暫存目錄>/frame.png"
```

## 5. 回報

用台灣繁體中文，簡短寫：

- **結論**：可以用／有問題／只驗了一部分
- **自動測試**：通過幾項、失敗幾項
- **實際操作**：做了哪些步驟、看到什麼
- **成片**：上表的實測值（有匯出才寫）
- **待使用者確認**：要看或聽的項目，附素材代號和時間點

發現問題就修好，從失敗的那一步重驗。使用者要求留下紀錄時，才寫進 `docs/PHASE_0_VALIDATION.md`。
