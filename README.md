# Travel Video Editor

專為**大量短素材旅遊／登山／騎行記錄**打造的純本機桌面 Web PWA 剪輯工具——融合「Lightroom 的海選效率 × Keynote 的 2D 全景故事板 × 音樂小節格線滑動裁切 × GPS / Garmin 軌跡智慧整理」。

> 詳細規格、線框圖與技術設計請見 [docs/PRD.md](./docs/PRD.md)（v1.2），視覺主題與動效規範請見 [docs/DESIGN_SYSTEM.md](./docs/DESIGN_SYSTEM.md)（v1.0）。

---

## 核心特色

- **100% 純本機、零雲端空間**：透過瀏覽器 `File System Access API` 直接掛載電腦上的原始 4K 素材資料夾（不複製大檔），專案檔（`tempo-project.json`）存於素材資料夾內，縮圖與快取存於瀏覽器本機 OPFS。
- **智慧匯入整理與 Garmin 軌跡整合**：
  - 自動配對並隱藏相機原生 720p 代理檔（DJI `.LRF`、Insta360 `.LRV`），直接作為零成本預覽代理。
  - 依**連續拍攝日期 ＋ 跨相機 GPS 時間錨定 ＋ Garmin `.GPX` / `.FIT` 軌跡**自動切分多個旅行主題，並偵測相機時差。
  - 支援 **Smart Import 問答整理精靈**（離線本機模式 ＋ BYOK AI 雙軌，完全不上傳影片）。
- **極速海選室（支援 2,000+ 支素材）**：虛擬捲動、真實拍攝時間排序、單手鍵盤三態快篩（`P` 留用 / `M` 備用 / `X` 排除）、滑鼠 Hover-Skim 即時掃描。
- **2D 音樂小節格線故事板**：
  - 取代超長橫向時間軸，在大螢幕一次看清全片結構與音樂剩餘空位。
  - 支援多首背景音樂章節，每個章節可選 **BPM 節拍切格** 或 **固定秒數 / Auto-Fit**。
  - 彈性格數系統：支援 `0.5x` 半格並排、`1x` 標準格、`1.5x / 2x / 3x` 跨多格伸縮，以及 `🔓 例外自由秒數`。
- **滑動視窗裁切（Fixed-Window Slip Trim）**：鎖定節拍長度左右平移取景框，支援長片段縮放、直向（9:16）畫面處理選項（模糊背景／裁切滿版／保留黑邊）與帶配樂上下文試看。
- **旅程感知 AI 配樂導演 & 智慧轉場提示**：結合 Garmin 海拔／心率／速度、太陽天色（`suncalc`）、歷史天氣氣溫與用餐／搭車斷層，自動建議轉場點，並透過 AI 對話 ＋ BYOK ElevenLabs Music API 生成專屬無版權後搖／Lo-Fi 配樂（同時內建本機去靜音接歌、節拍無縫延長與 `rubberband-web` 微幅變速不變調）。
- **本機 4K 60fps MP4 硬體加速匯出**：同時相容 `.MP4` / `.MOV`（iPhone、DJI、Insta360、富士 `pcm_s24le`），統一色彩映射輸出為 **4K 60fps 16:9 SDR（Rec.709）MP4**。

---

## 預計技術棧

- **框架與 PWA**：React + TypeScript + Vite + `vite-plugin-pwa` + Tailwind CSS
- **影音核心**：[`mediabunny`](https://github.com/Vanilagy/mediabunny)（基於 WebCodecs API）
- **音訊波形與節拍**：`wavesurfer.js` + `web-audio-beat-detector`
- **軌跡解析**：`@garmin/fitsdk` + GPX XML parser
- **大清單與互動**：`@tanstack/react-virtual` + `@dnd-kit` + `zustand` + `zundo` + `idb-keyval`

> 目標執行環境：**Chrome on macOS**（桌面大螢幕）

---

## 開發路線圖（Roadmap）

- [x] 產品規格書（PRD v1.2）、設計系統（v1.0）與真實多機素材格式健檢
- [ ] **Phase 0**：Vite + `mediabunny` 技術驗證原型（驗證四機 4K60 解碼、HLG→SDR 色彩映射、AAC/PCM 混音與 4K60 MP4 串流匯出）
- [ ] **Phase 1**：MVP 核心可用版（資料夾掛載、智慧匯入整理、海選室、2D 音樂小節故事板、滑動裁切、無縫循環延長與轉場提示、本機 4K60 匯出）
- [ ] **Phase 2**：旅程感知 AI 配樂導演（Garmin/天色/天氣 → AI 對話 → BYOK ElevenLabs Music）、`rubberband-web` 微幅變速、本機配樂庫、Garmin Connect API、路線連動篩片、三主題 PWA 打包
- [ ] **Phase 3**：BYOK AI 視覺輔助（相似鏡頭分群、精華 5 秒推薦、場景搜尋、極簡路線圖卡）
