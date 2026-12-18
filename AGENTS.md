# 開發時的檔案範圍

- `docs/review/` 是使用者私人資料。開發時禁止列舉、搜尋、讀取、摘要或引用，包括舊路徑 `docs/Review-*.md` 的 Git 歷史與差異。檢查整體變更先用 `git status --short`，再針對相關檔案看 diff。
- 日常開發以 Apple Silicon macOS 原生 App 為前提，優先使用 Apple 高階框架。先搜尋 `docs/PRD.md` 與當前任務相關段落。
- `native/MediaLab/`、`docs/PHASE_0_RESULTS.md`、`scripts/check-0c-1d.py`、`scripts/check-0c-1e.py` 是獨立原生實驗與紀錄。一般功能開發、建置、測試及審查時略過，README 與 Phase 0 文件中的舊實驗操作段落也略過。
- 使用者要求、維護實驗本身，或具體的精度與效能問題需要比對時，才針對相關實驗檔案查閱。先看實測紀錄的相關段落，必要時再讀程式。實驗參數不直接作為產品規格。
