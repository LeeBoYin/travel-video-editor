# Travel Video Editor — 視覺與動效設計系統（Design System v1.1）

> **核心調性**：現代簡約、低飽和度、專業剪輯穩重感、1px 精細線條、Icon 導向極簡工具列、克制漸層與毛玻璃。  
> **動效調性**：俐落精準型（Crisp & Snappy，`150–240ms` 高阻尼物理曲線），以**時間知覺（Time Perception）**、**佔用時間（Occupied Time）**與**注意力轉移（Attention Distraction）**為核心原則。

---

## 1. 設計四大原則

1. **影像永遠是主角（Content-First Darkness）**
   介面採深色低飽和基底，不與高彩度的旅遊、山海、夕陽畫面搶視覺焦點；色彩只在「狀態辨識、選取框、播放頭、節拍高亮」處克制出現。
2. **精細線條勝過厚重陰影（Hairline Precision）**
   以 `1px` 半透明細邊線（Hairline Border）與微妙表面色階區分層次，搭配極淡的頂部內高光（Specular Top Edge）營造現代光學質感。
3. **直覺 Icon 優先（Icon-Led Minimal Toolbar）**
   主要工具列以 `1.5px` 細線條極簡圖示（`lucide-react`）為主、搭配精簡標籤與懸停快捷鍵提示（例如 `保留 [P]`），把最大螢幕空間留給故事板與畫面預覽。
4. **用動效藏住等待，絕不浮誇（Functional Perceptual Motion）**
   每一個動畫都必須服務於「空間連續性」或「掩飾背景載入」，絕不為了炫技拖慢操作；連續按鍵操作時動畫必須可即時中斷。

---

## 2. 三套可切換主題架構（Semantic CSS Tokens）

M1-Core 只交付 Obsidian，沿用語意化 Token。Phase 2 再開放三套主題切換。

所有 React 元件一律只使用**語意化 CSS 變數**，嚴禁寫死色碼。切換主題只需變更 `<html data-theme="...">`，排版、幾何圓角與動效 100% 共用，維護成本趨近於零。

### 2.1 主題總覽

| Theme ID | 顯示名稱 | 視覺風格 | 主點綴色 | 特色與適用情境 |
| :--- | :--- | :--- | :--- | :--- |
| `obsidian` *(預設)* | **Obsidian Studio** | 暗房膠捲極簡（Linear × DaVinci） | **純單色霧白高光** | 最沉穩中性、零色偏干擾，長時間挑片調節奏最不累眼 |
| `nordic` | **Nordic Slate** | 北歐霧感工作台（低飽和岩板藍灰） | **鼠尾草綠 / 霧松綠** | 靜謐戶外空氣感，與登山、徒步、單車旅行素材高度共鳴 |
| `optical-glass` | **Optical Glass** | 柔光光學玻璃態（現代 macOS 光影） | **霧銀藍 / 冰川青** | 多層毛玻璃＋可開關的極克制環境採色微漸層（Ambient Glow） |

### 2.2 具體 Token 色階規格（可直接落實於 `themes.css`）

```css
/* ==========================================================================
   Theme 1: Obsidian Studio (Default — 暗房膠捲極簡)
   ========================================================================== */
:root,
[data-theme="obsidian"] {
  /* Surfaces */
  --bg-canvas: #0c0d10;
  --bg-elevated: #121418;
  --bg-card: #171a20;
  --bg-card-hover: #1e222a;
  --bg-glass: rgba(18, 20, 24, 0.76);
  --bg-subtle-gradient: linear-gradient(180deg, rgba(255, 255, 255, 0.03) 0%, rgba(255, 255, 255, 0) 100%);
  --glass-blur: 14px;

  /* Hairline Borders */
  --border-hairline: rgba(255, 255, 255, 0.07);
  --border-subtle: rgba(255, 255, 255, 0.12);
  --border-active: rgba(255, 255, 255, 0.34);
  --border-highlight-top: rgba(255, 255, 255, 0.14);

  /* Typography */
  --text-primary: #eceff4;
  --text-secondary: #9aa3b2;
  --text-muted: #5e6675;

  /* Accent (純單色霧白高光) */
  --accent: #e6ebf2;
  --accent-soft: rgba(230, 235, 242, 0.12);
  --accent-glow: rgba(230, 235, 242, 0.22);
  --playhead: #f5f7fa;

  /* Low-Saturation Semantic Status */
  --status-keep: #6fa88b;        /* 霧松綠 */
  --status-maybe: #c9a66b;       /* 暖沙金 */
  --status-reject: #a86b70;      /* 靜謐灰紅 */
  --status-free: #8e9cc4;        /* 霧藍灰（例外解鎖） */
}

/* ==========================================================================
   Theme 2: Nordic Slate (北歐霧感工作台)
   ========================================================================== */
[data-theme="nordic"] {
  --bg-canvas: #10151a;
  --bg-elevated: #151c23;
  --bg-card: #1b242d;
  --bg-card-hover: #222d38;
  --bg-glass: rgba(21, 28, 35, 0.78);
  --bg-subtle-gradient: linear-gradient(160deg, rgba(132, 169, 152, 0.05) 0%, rgba(16, 21, 26, 0) 60%);
  --glass-blur: 16px;

  --border-hairline: rgba(196, 214, 224, 0.08);
  --border-subtle: rgba(196, 214, 224, 0.14);
  --border-active: rgba(132, 179, 156, 0.55);
  --border-highlight-top: rgba(214, 232, 226, 0.14);

  --text-primary: #e6eef0;
  --text-secondary: #93a6b0;
  --text-muted: #5a6d78;

  /* Accent (鼠尾草綠 / 霧松綠) */
  --accent: #84b39c;
  --accent-soft: rgba(132, 179, 156, 0.15);
  --accent-glow: rgba(132, 179, 156, 0.28);
  --playhead: #9fd1b8;

  --status-keep: #7db599;
  --status-maybe: #ccb07a;
  --status-reject: #b5777b;
  --status-free: #8aaec4;
}

/* ==========================================================================
   Theme 3: Optical Glass (柔光光學玻璃態)
   ========================================================================== */
[data-theme="optical-glass"] {
  --bg-canvas: #0b0e14;
  --bg-elevated: rgba(20, 26, 36, 0.72);
  --bg-card: rgba(27, 34, 46, 0.84);
  --bg-card-hover: rgba(35, 44, 60, 0.92);
  --bg-glass: rgba(20, 27, 38, 0.62);
  /* 動態環境採色微光（可於設定頁獨立開關，預設為極淡霧藍） */
  --ambient-tint: rgba(120, 168, 214, 0.09);
  --bg-subtle-gradient: radial-gradient(900px circle at 75% 15%, var(--ambient-tint), transparent 65%);
  --glass-blur: 22px;

  --border-hairline: rgba(210, 226, 248, 0.09);
  --border-subtle: rgba(210, 226, 248, 0.16);
  --border-active: rgba(138, 184, 224, 0.58);
  --border-highlight-top: rgba(230, 242, 255, 0.22);

  --text-primary: #edf2f8;
  --text-secondary: #96a5ba;
  --text-muted: #5b697e;

  /* Accent (霧銀藍 / 冰川青) */
  --accent: #8ab8e0;
  --accent-soft: rgba(138, 184, 224, 0.16);
  --accent-glow: rgba(138, 184, 224, 0.30);
  --playhead: #a8d0f2;

  --status-keep: #73b39a;
  --status-maybe: #d1b278;
  --status-reject: #bc7980;
  --status-free: #9eb0e0;
}
```

### 2.3 毛玻璃與效能紅線（60fps 守則）
- **允許套用 `backdrop-filter: blur(var(--glass-blur))` 的區域（全畫面最多 3～4 塊固定層）**：
  1. 頂部導覽列 / 浮動批次操作條
  2. 右側預覽與屬性側欄
  3. 底部滑動視窗裁切抽屜（Slip-Trim Drawer）
  4. 匯入精靈與匯出進度彈窗
- **嚴禁套用毛玻璃的區域**：海選室與故事板內捲動中的 2,000+ 張影片卡片本體，一律使用不透明實色＋極細漸層，確保大螢幕 4K 捲動全程穩定 60fps。

---

## 3. 幾何造型、字體與資訊密度

| 項目 | 規範 |
| :--- | :--- |
| **圓角層級（現代微圓角）** | 按鈕 / 狀態徽章：`6px` ｜ 影片卡片 / 輸入框：`8px` ｜ 抽屜 / 浮動工具列 / 彈窗：`10px` |
| **間距與呼吸感** | 故事板卡片間距 `10px–12px`；章節之間留白 `24px–28px`，兼顧大螢幕一次瀏覽 24–48 張片與清晰秩序 |
| **正文字體** | `Inter`, `-apple-system`, `BlinkMacSystemFont`, `"PingFang TC"`, sans-serif |
| **數據與時間碼字體** | `"SF Mono"`, `"JetBrains Mono"`, monospace ＋ 強制啟用 `font-variant-numeric: tabular-nums`（確保秒數 `04.49s`、BPM `107.0`、海拔 `2,291m` 跳動時寬度完全對齊不抖動） |
| **Icon 規範** | 統一採用 **`lucide-react`**，線寬 `1.5px`，尺寸 `16px`（工具列 / 卡片微按鈕）與 `18px`（主導覽） |
| **4px 品質熱力條（Quality Ribbon）** | 緊貼裁切抽屜膠捲條正下方，高 `4px`、圓角 `2px`；沿用三主題低飽和語意色：`--status-keep`（霧松綠：穩定清晰好段）、`--border-subtle`（中性灰：一般段）、`--status-reject`（靜謐灰紅：晃動／失焦／過曝段），滑鼠懸停顯示精簡文字標籤 |

---

## 4. 動效系統與時間知覺規範（Motion & Time Perception）

採用開源套件 **`motion`**（原 Framer Motion）作為統一動效引擎。

### 4.1 基礎物理曲線（俐落精準型 · 150–240ms）
```ts
export const MOTION = {
  // 卡片跨格重排（0.5x ↔ 1x ↔ 2x）、拖曳讓位：高阻尼無多餘回彈
  layoutSpring: { type: 'spring', stiffness: 440, damping: 36, mass: 0.8 },
  // 滑動裁切抽屜展開、Modal 進退場
  drawerSpring: { type: 'spring', stiffness: 380, damping: 34, mass: 0.9 },
  // 微互動淡入、Hover 狀態、縮圖柔焦轉清晰
  crispEase: { duration: 0.16, ease: [0.2, 0.8, 0.2, 1] as const },
  // 單手海選按鍵回饋（P / M / X）
  tactileTap: { duration: 0.08, ease: 'easeOut' as const },
};
```

### 4.2 時間知覺實作對照表（把等待藏進流暢裡）

| 互動場景 | 預估等待或回饋目標（待測） | 心理原則 | 具體動效與反饋設計 |
| :--- | :--- | :--- | :--- |
| **1. 掃描 2,000 支 Metadata** | 目標 2～4 秒，另計軌跡解析 | **佔用時間（Occupied Time）** | 絕不顯示空白轉圈 Spinner；即時跳動顯示階段成果（`已配對 1,505 支代理 → 辨識 8 段日期 → 比對 Garmin 軌跡…`），用具體進展感填滿等待 |
| **2. 海選室快速捲動抽幀** | 50～200 ms | **漸進反饋（Progressive Reveal）** | 低飽和微掃光骨架取代空白黑框；縮圖到位時以 `120ms` 輕微柔焦轉銳利（`blur(4px) → blur(0)`＋`opacity`），畫面如水流般平順 |
| **3. 雙擊卡片開啟滑動裁切抽屜** | 120～250 ms（解碼＋對位配樂） | **注意力轉移（Attention Distraction）** | 卡片縮圖平滑聚焦並伴隨底部抽屜 `220ms` 阻尼滑出；轉場動畫執行的同時背景完成影片解碼與音樂定位，抽屜一停即可秒播 |
| **4. 故事板跨格伸縮（`0.5x`/`2x`）與拖曳補位** | 0 ms（即時重排） | **空間連續性（Spatial Continuity）** | 使用 `motion` 的 `layout` FLIP 動畫（`180–220ms`）讓周圍卡片滑順讓位，眼睛自然跟上每段素材的新位置不迷失 |
| **5. 海選室單手連按 `P / M / X`** | P95 ≤ 100 ms | **操作節奏感（Tactile Rhythm）** | `80ms` 極輕微按壓縮放＋細邊框狀態光微閃，焦點隨即滑向下一支；動畫可即時打斷，連按 10 下零阻塞 |
| **6. 4K60 MP4 本機匯出** | 數十秒～數分鐘 | **佔用時間＋透明掌控** | 顯示當前正在渲染的畫面縮影、即時進度百分比、剩餘時間預估與目前處理章節名稱，降低等待焦慮 |

#### 海選室的連續輸入

- 收到 `P/M/X` 時先更新本張狀態與下一張焦點。`80ms` 是裝飾動畫時長。新按鍵立即中斷前一段動效，每次有效按鍵仍要依序生效，可逐次復原。
- 縮圖、存檔與 CV 不阻塞操作。結果依素材 ID 回填，不搶焦點、不改變正在操作的順序。未分析與分析失敗需可區別，兩者均不可呈現為低分。
- 從按鍵事件到該狀態首次顯示的 P95 目標為 100ms 以內，另記錄下一支可播放的時間。依 [Phase 0 計畫](./PHASE_0.md) 分別測試有無背景分析的情況。

### 4.3 動效效能與無障礙守則
- **僅驅動 GPU 合成屬性**：所有動畫只操作 `transform`、`opacity` 與極短程的 `filter`（縮圖揭示），絕不動畫化 `width`、`height`、`top`、`left`。
- **尊重系統設定**：偵測 `prefers-reduced-motion: reduce` 時，自動將位移與彈簧簡化為極短淡入淡出（`100ms`），保留功能性回饋而不造成暈眩。
