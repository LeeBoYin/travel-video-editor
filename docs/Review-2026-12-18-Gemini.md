# Travel Video Editor — Gemini 開發前規格與架構審查記錄

| 項目 | 內容 |
| :--- | :--- |
| **審查日期** | `2026-12-18` |
| **審查者** | Gemini 4 Neon (High) |
| **目標專案** | [LeeBoYin/travel-video-editor](https://github.com/LeeBoYin/travel-video-editor) |
| **審查基準版本** | Commit `0882e05`（`README.md`、`docs/PRD.md` v1.9、`docs/DESIGN_SYSTEM.md` v1.0） |
| **專案階段** | Pre-Phase 0（規格定案、即將進入技術驗證與開發） |

---

## 1. 整體評價（Executive Summary）

這是一份**成熟度極高、問題定義精準且極度接地氣**的產品規格。不同於多數紙上談兵的剪輯專案，本專案先完成了 8,000+ 支真實多機素材（iPhone Dolby Vision、DJI 10-bit HLG、Insta360、富士 24-bit PCM）的格式健檢，再以此反推架構與取捨。

產品方向、技術棧選型與視覺規範已足夠清晰，現階段最缺的不是繼續擴充 PRD，而是**盡快進入 Phase 0 技術驗證原型**，把瀏覽器 WebCodecs／WebGL2／本機 CV 的真實效能與相容性數據測出來，並以更精實的垂直切片（Vertical Slice）推進 Phase 1。

---

## 2. 核心設計亮點與產品優勢

### 2.1 重構旅遊剪輯的心智模型
放棄傳統剪輯軟體的「超長橫向時間軸」，改以 **「Lightroom 單手海選 → 2D 音樂小節故事板 → 固定寬度滑動視窗裁切」** 為核心工作流。這直接對應旅遊短片剪輯（300～2,300 支 10–30 秒短素材）真正的瓶頸：篩片、抓全片結構、調換音樂節奏與快速框選精華 5 秒。

### 2.2 清醒克制的 AI 邊界（「人為導演 × 本機副駕駛 × 隱形 AI」）
- 明確**不做雲端 VLM 視覺看片或自動代剪**，避開 80–270 GB 4K 素材上傳與高昂 API 費用的死路，同時保留創作者回味旅行與策展的樂趣。
- 將**零 API 費本機演算法（CV + 相機 IMU 遙測）**用在機器真正擅長的客觀品質過濾（失焦、晃動、曝光異常、相似連拍摺疊）。
- 將 **BYOK AI** 精準限縮在純文字脈絡整理（Smart Import 問答精靈）與旅程感知配樂（結合記憶微註記與軌跡數據）。

### 2.3 高度務實的工程設計
- **原生 `.LRF / .LRV` 代理自動配對**：直接複用 DJI／Insta360 本機已產出的 720p 代理檔，以零轉檔成本解決過半數素材的瀏覽器預覽效能問題。
- **Phase 1 即納入 FCPXML 逃生口**：大幅降低專案風險——即便部分素材需要進 DaVinci Resolve / Final Cut Pro 做 D-Log 精修調色或複雜混音，本工具第一天就能作為「最強旅遊整理與踩點粗剪前端」發揮價值。
- **兩階段 AI 配樂（「♾️ 草稿循環節拍」→ 鎖 BPM 零跑位升級正式配樂）**：優雅解開「排片前需要音樂律動，但排完前又不知道總片長與情緒起伏」的雞生蛋難題。
- **兼顧效能紅線的設計系統**：`DESIGN_SYSTEM.md` 明確限制 `backdrop-filter` 僅用於最多 3–4 個固定層、嚴禁套用於 2,000+ 張捲動卡片，並強制時間碼啟用 `tabular-nums`，對大螢幕 60fps 體驗非常有利。

---

## 3. 動工前最值得提前避坑的 5 大技術與規格風險

### 風險 1：Phase 0 必測的 4 個瀏覽器底層硬骨頭

> [!WARNING]
> Chrome on macOS 的 WebCodecs 與 WebGL2 在混合 SDR / HDR 4K60 場景下有多個文件未明寫的實作陷阱，務必在 Phase 0 以真實四機素材測透，再鎖定架構。

1. **WebCodecs `VideoFrame` → WebGL2 的 HDR 色彩映射陷阱**
   - iPhone Dolby Vision 8.4 與 DJI 10-bit HLG 經 Chrome `VideoDecoder` 解碼後，直接透過 `texImage2D` 上傳至 WebGL2 紋理時，瀏覽器可能因 `unpackColorSpace` 或紋理格式進行隱性色彩轉換或截斷為 8-bit sRGB，導致高光發灰、過曝或「預覽與匯出色差」。
   - **對策**：Phase 0 實測檢查四機解出之 `VideoFrame.colorSpace`（`primaries` / `transfer` / `matrix` / `fullRange`）與實際紋理像素值，驗證 WebGL2 Shader 進行 HLG → Rec.709 SDR 映射後，預覽與 `VideoEncoder` 匯出成片色彩完全一致。
2. **iPhone VFR（可變幀率）對 60fps 匯出與音畫同步的影響**
   - iPhone `.MOV` 常為 VFR（名義 59.94fps，低光環境會掉至 54fps 左右）。在固定 60fps 匯出與 `OfflineAudioContext` 混音時，若時間戳重採樣處理不慎，容易在 5 分鐘以上長片出現音畫漂移或影格卡頓。
3. **macOS VideoToolbox 硬體解碼併發上限**
   - Apple Silicon 同時開啟的硬解 Session 數量有硬體上限（視晶片約 8–16 路 4K 串流）。當「多 Worker 本機 CV ＋ 海選 Hover-Skim ＋ 雙通道預覽 ＋ 裁切頭尾雙畫面」並行時，若缺乏資源控管極易導致解碼卡死或 GPU 記憶體暴漲。
   - **對策**：從底層建立**集中式 Decoder Pool 與嚴格的 `VideoFrame.close()` 生命週期管理**，限制同時活躍解碼數。
4. **2,000+ 支檔頭 Metadata 極速讀取**
   - 需驗證 `mediabunny` 是否能只讀檔頭／檔尾（不掃描 GB 級 `mdat`）就完整讀出 `com.apple.quicktime.creationdate` 與 `location.iso6709`。若套件未完整暴露私有 QuickTime Atom，建議搭配約 150 行的純 `DataView` MP4/MOV Box 解析器，確保 2,000 檔維持在 2–4 秒內完成。

---

### 風險 2：本機 CV 效能預估與均勻取樣的演算法盲點

`PRD.md §3.5` 預估每支 20 秒影片以 `240×135`、每秒 2–3 幀分析耗時 `0.1–0.3s`，實作上需注意兩個物理限制：

1. **無原生代理之 4K60 HEVC（iPhone / 富士）解碼耗時**
   - 具備 `.LRF/.LRV`（720p）的片段確實極快；但沒有代理的 4K60 H.265 檔案若進行非 Keyframe 隨機抽幀，解碼器必須解完前方整個 GOP，單支實際耗時可能達 1–3 秒（300 支即為 5–15 分鐘）。
   - **建議**：無代理 4K 檔優先採 **Keyframe-only（僅解 IDR 同步幀）** 或動態降頻策略，並於 Phase 0 專程以「無代理 iPhone / 富士 4K60 原檔」做基準測試。
2. **均勻 2–3 fps 取樣對高頻手震的混疊失真（Aliasing）**
   - 人手走路抖動頻率多落在 2–8 Hz，每 0.5 秒才抽 1 幀算光流二階加速度（Jerk）容易發生混疊，難以區分「正常水平運鏡」與「微幅抖動」。
   - **建議**：改用**短連拍取樣（Burst Sampling，例如每秒取連續 3 幀緊鄰影格）**計算瞬時加速度，或以 **Laplacian 清晰度下降**（捕捉高頻手震造成的動態模糊）作為主要手震代理指標。

---

### 風險 3：Phase 1（M1A～M1C）範圍偏重，建議切出超薄 Vertical Slice

PRD 歷經 9 版打磨後，即便是 Phase 1（M1A + M1B + M1C）也已涵蓋大量完整度極高的功能（BYOK AI 匯入精靈、多 Worker CV + pHash 連拍摺疊、`R` 鍵長片框選與節拍磁吸、三種靜態照片風格與 4K 字卡烘焙、原音呼吸 Ducking、節拍無縫循環延長、斷點轉場提示等）。

**建議策略**：保留 PRD v1.9 作為北極星藍圖，但在 Phase 0 過關後，先實作一個**「能剪完並匯出 1 支真實 1 分鐘旅遊短片」的超薄 Vertical Slice**，再逐層疊加進階體驗：

| 推進階段 | 目標定位 | 核心範圍 |
| :--- | :--- | :--- |
| **Phase 0** | 技術驗證（Tech Spike） | 四機真實檔案解碼、統一 WebGL2 HDR→SDR、PCM/AAC 混音、4K60 MP4 輸出、FCPXML 匯入 Resolve/FCP、無代理 4K60 CV 耗時實測 |
| **M1-Core（Vertical Slice）** | 跑通「海選→踩點→成片」最小閉環 | 資料夾掛載＋`.LRF/.LRV` 配對 → 基礎鍵盤海選（`P/M/X`）→ 單首歌 Beat Grid 2D 故事板（`0.5x/1x/2x`）→ 基礎滑動裁切 → 預覽＋4K60 MP4 / FCPXML 輸出 |
| **M1A / M1B / M1C 完整化** | 補齊 PRD Phase 1 全體驗 | 多主題切分＋`.FIT/.GPX/.TCX`＋Smart Import 精靈、專案級 CV 熱力條與 pHash 摺疊、`R` 鍵長片框選、照片三風格＋Caption、原音呼吸與節拍延長 |

---

### 風險 4：`tempo-project.json` 資料結構預先修訂建議

檢視 `PRD.md §5`（`schemaVersion: 3`）草案，整體設計乾淨且便於遷移，建議在撰寫第一行資料層程式碼前微調以下 4 點：

1. **Clip 與 Topic 改為多對多關聯**
   - 目前 `clip.topicId` 為單一字串（1 對 1）。若使用者想從同一趟長途旅行資料夾剪出「各段獨立影片」外加一支「整趟旅行精華預告」，同一支素材需同時屬於多個 Topic。建議改由 `topic` 持有 `clipIds: string[]`（或 `clip.topicIds: string[]`）。
2. **釐清 `audio.lockedTargetBpm` 與 `grid.bpm` 的單一真相來源**
   - 範例中出現 `audio.lockedTargetBpm: 104.0` 與 `grid.bpm: 107.0` 並存的情況。實作時應明確定義：音樂原速（`sourceBpm`）與「章節格線實際使用的有效節拍（`effectiveBpm`）」之間的映射關係，避免日後引入變速或草稿升級正式配樂時格數計算衝突。
3. **統一專案時間基準（`59.94` vs `60` fps）**
   - 範例中 `clip_001.fps` 為 `59.94`（`1001/60000s`），而 `defaults.fps` 為 `60`（`1/60s`）。建議在 Phase 0 直接驗證 FCPXML 匯入 DaVinci Resolve 與 Final Cut Pro 時，混用 `59.94` 素材與 `60` 時間軸是否會產生 1-frame 縫隙或時間碼警告，藉此定案專案預設時間基準。
4. **寫檔防損壞與權限恢復體驗**
   - `tempo-project.json` 直接寫入本機素材資料夾極利於備份，但瀏覽器寫入中途若發生異常可能造成檔案毀損；建議於 **OPFS 同步保留最近 3–5 份滾動快照**，保護海選狀態與記憶微註記。
   - 另需考量 `File System Access API` 重新整理頁面後需由使用者手勢重新觸發 `requestPermission()`，Dashboard 的「繼續編輯」按鈕應將重新授權自然包進單次點擊流程。

---

### 風險 5：兩個實務剪輯細節補充

1. **Cross-Dissolve 轉場餘量（Handles）保護**
   - 故事板格線將卡片長度鎖定於節拍上；若卡片前後啟用 `0.5s` 交叉淡化，影片在進點前／出點後皆需有足夠的原始畫面餘量（至少 `0.25s–0.5s`），否則成片會出現定格且 FCPXML 匯入專業軟體時轉場會失效。
   - **建議**：在滑動裁切抽屜內標示轉場餘量安全區，或在套用 Cross-Dissolve 時自動檢查／提醒餘量不足。
2. **Post-Rock / Lo-Fi 的 `÷2` / `×2` BPM 快捷切換**
   - `web-audio-beat-detector` 面對氛圍感強或無明確大鼓的後搖／Lo-Fi 曲目時，常發生半速／倍速誤判（如 75 BPM 偵測成 150 BPM）。在 Beat Offset 與 Tap Tempo 旁附上 **`÷2` / `×2`** 一鍵按鈕，實務上能省下大量手動重敲時間。

---

## 4. Phase 0 技術驗證擴充檢核清單（Go / No-Go Checklist）

在原 PRD Phase 0 的 7 項驗證點基礎上，納入本審查補充之關鍵項目：

- [ ] **檔頭極速解析**：實測讀取 500–2,000 支真實檔頭（拍攝時間、GPS `location.iso6709`、旋轉矩陣、`.LRF/.LRV` 配對）之實際耗時是否落在數秒內。
- [ ] **統一 WebGL2 HDR → SDR 管線**：實測 iPhone Dolby Vision 8.4、DJI 10-bit HLG、Insta360、富士 4 機混剪，確認預覽畫面與 4K60 MP4 匯出成片色彩完全一致且無高光斷層。
- [ ] **音軌相容與 VFR 同步**：實測 iPhone 雙音軌（自動跳過 `apple_apac` 取 `AAC 2ch`）、富士 `pcm_s24le` 與無音軌片段混音，並驗證含 iPhone VFR 素材之 3–5 分鐘成片無音畫漂移。
- [ ] **4K60 MP4 串流寫出**：確認長時間串流寫入本機 MP4 記憶體保持平穩、輸出檔可於 QuickTime Player 與 VLC 順暢播放。
- [ ] **FCPXML 實戰匯入**：將含 `59.94` / `60` fps 混合素材、靜態照片與 Cross-Dissolve 之樣本 `.fcpxml` 匯入 **DaVinci Resolve** 與 **Final Cut Pro**，確認零 1-frame 黑縫與零時間碼警告。
- [ ] **Decoder Pool 壓力測試**：模擬快速 Hover-Skim＋連續切換雙畫面裁切，確認 `VideoFrame` 釋放無洩漏、不觸發 VideoToolbox 硬解上限崩潰。
- [ ] **本機 CV 品質引擎基準測試**：特別針對**無原生代理之 iPhone / 富士 4K60 原始檔**實測 Keyframe-only／短連拍抽樣的單支耗時與 4px 熱力條準確度。

---

## 5. 建議下一步

1. 建立本機開發工作區並初始化 Phase 0 原型（Vite + React + TypeScript + `mediabunny` + WebGL2）。
2. 優先針對第 4 節的檢核清單跑完真實四機素材驗證，並將實測結果回寫記錄（確認 HDR Shader 方案、時間基準與 CV 取樣策略）。
3. Phase 0 過關後，以 **M1-Core Vertical Slice** 優先跑通第一支可實際觀看與匯出的旅遊短片，再依里程碑擴展至完整 Phase 1。
