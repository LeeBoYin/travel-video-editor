# 代表性互動稿存檔

[回設計入口](../README.md) · [現行互動規格](../INTERACTIONS.md)

本輪只保存三份既有 HTML 片段，未重畫或合併成一個 App。三份共約 2.50 MiB，已內嵌示範媒體。選擇最能說明各項決策的版本，省去重複存放視覺比較與中間迭代。檔案與原生 App 的素材、專案及測試輸入分開。

| 存檔 | 如何體驗 | 版本差異 |
|---|---|---|
| [tempo-flex.html](tempo-flex.html) | A 均衡工作室。拖分隔線、調縮圖、收合 Inspector、進出沉浸預覽。 | 以此看版面比例與空間轉換。靜態分鏡、早期文字與提示不能代表最新版操作。 |
| [tempo-beats.html](tempo-beats.html) | 故事板雙擊卡或 E 精修；試 −／+、拍數選擇器、左右把手、Shift、滑移和 C 接縫試看。 | 以此看精修機制。舊稿以 120 BPM、每格 8 拍、半格 4 拍示範，有最短 4 拍等示意限制。現行手動吸附為 2 拍，可主動逐拍。 |
| [tempo-rhythm.html](tempo-rhythm.html) | 第一支 42 秒素材拖出選段，試 S、連選合併、V、⌥V。點故事板音樂入口切暫定 BPM 或循環配樂，預覽變動、取消、套用與 ⌘Z。 | 最後一版挑片。六支靜音來源重複模擬 300 支、10 fps、示意品質色帶與即時合成迴圈。沒有完整短素材處理，個別情況可能自動標 Free。正式結果依[短素材決定](../INTERACTIONS.md#short)。 |

**對照 v1.16**　Flex、Beats 的時長比例卡與 Rhythm 的等寬卡都早於有限伸縮方案。Rhythm 板內用整卡高亮，現行設計採插入線，放開才重排。Beats 的 C 僅為舊稿操作，現行故事板與精修用 Shift+Space 試看接縫，精修 Option+Space 僅播素材。詳見[故事板編排](../INTERACTIONS.md#storyboard)。

**對照 v1.17**　三份歷史稿未整合第三個工作區「總覽」、章節側欄、跨配樂群組拖曳及單段／整章僅原音。操作以[現行規格](../INTERACTIONS.md#overview)為準。

## 本機檢視

檔案是互動片段。直接開啟可缺少圖示、提示或宿主狀態，Git 網頁也只會顯示原始碼。原環境可用 Visualize 附帶的 `scripts/render.py` 暫時預覽。從專案根目錄執行下列指令，將檔名替換成想看的版本。開啟終端顯示的本機網址，結束時按 Ctrl+C。若沒有該工具，可依上表和文件接續設計，不必為此改動原稿。

```sh
for renderer in "$HOME"/.codex/plugins/cache/*/visualize/*/skills/visualize/scripts/render.py; do
  [ -f "$renderer" ] || continue
  python3 "$renderer" "$PWD/docs/design/prototypes/tempo-rhythm.html" --serve
  break
done
```

原稿內含很長的 Base64 行。查操作時搜尋函式名稱，限制單行輸出。稿件之間不共用選取或存檔，示範狀態也不會寫入 Tempo 專案。

## 媒體來源與修改

**tempo-beats、tempo-rhythm**　以下影片由 Alexander Grebenkov 拍攝，來自 Wikimedia Commons，各原始檔頁列 [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/)。互動稿取片段、縮放、裁切、降幀、移除原音、轉碼並擷取膠捲縮圖。稿內資訊按鈕亦保留署名與連結。

- [Skógafoss waterfall in Iceland.webm](https://commons.wikimedia.org/wiki/File:Sk%C3%B3gafoss_waterfall_in_Iceland.webm)
- [Ocean waves at Lækjavik beach, Iceland.webm](https://commons.wikimedia.org/wiki/File:Ocean_waves_at_L%C3%A6kjavik_beach%2C_Iceland.webm)
- [Gullfoss waterfall in Iceland.webm](https://commons.wikimedia.org/wiki/File:Gullfoss_waterfall_in_Iceland.webm)
- [Strokkur geyser eruption in Iceland.webm](https://commons.wikimedia.org/wiki/File:Strokkur_geyser_eruption_in_Iceland.webm)
- [Seljalandsfoss waterfall in Iceland.webm](https://commons.wikimedia.org/wiki/File:Seljalandsfoss_waterfall_in_Iceland.webm)
- [Glanni waterfalls in northern Iceland.webm](https://commons.wikimedia.org/wiki/File:Glanni_waterfalls_in_northern_Iceland.webm)

**tempo-flex**　以下 12 張 Unsplash 照片以裁切、縮小的 JPEG 嵌入，依原稿順序列出攝影者帳號和作品頁。參考 [Unsplash License](https://unsplash.com/license)。僅作設計示範，未納入正式 App 資產。

- [@adamjang · MLKrf51NV8w](https://unsplash.com/photos/MLKrf51NV8w)
- [@nicolasjleclercq · va_nrBLonf8](https://unsplash.com/photos/va_nrBLonf8)
- [@nirhimi · UwAdnZjBSt4](https://unsplash.com/photos/UwAdnZjBSt4)
- [@robertlukeman · zNN6ubHmruI](https://unsplash.com/photos/zNN6ubHmruI)
- [@jonnyauh · z99iWocuDt0](https://unsplash.com/photos/z99iWocuDt0)
- [@efranciswork · vpHCfunwDrQ](https://unsplash.com/photos/vpHCfunwDrQ)
- [@nature_of_the_experiment · 3fYWJrB2BRU](https://unsplash.com/photos/3fYWJrB2BRU)
- [@joshuadavidreid · meOFNlRbHmY](https://unsplash.com/photos/meOFNlRbHmY)
- [@norrisniman · ABtmE3jhaPQ](https://unsplash.com/photos/ABtmE3jhaPQ)
- [@withluke · 5Qqkjn4PFPA](https://unsplash.com/photos/5Qqkjn4PFPA)
- [@ludenus · dh8ONmfQyQQ](https://unsplash.com/photos/dh8ONmfQyQQ)
- [@roryhennessey · PBrovES5uuI](https://unsplash.com/photos/PBrovES5uuI)
