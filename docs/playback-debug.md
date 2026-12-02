# 播放與語音增強除錯

## 回報最少需要什麼

先給機型、iOS / iPadOS 版本、App build、錄音長度和操作順序。說明是第一次生成增強副本、處理到一半、剛切到增強音訊，或再次播放已有的副本。分別記下畫面有沒有不理點擊、音訊有沒有斷、人聲是否變小或失真。音質問題附一個能重聽的時間點，並對照同一時間點的原音。

```text
裝置 / 系統 / TestFlight build：
錄音長度 / 首次增強或已有副本：
從哪裡點、卡在哪一步、當時顯示的進度：
原音與增強在同一時間點的差異（例如 32:18）：
```

有畫面卡住但沒當機時，短螢幕錄影比只截一張進度圖有用。分享前先將影片靜音，並遮住標題、逐字稿和通知。仍查不到時，記下發生的當地時間，從「設定 → 診斷 → 匯出記錄檔」找相近時間的相關行，檢查內容再分享。

## 錄音怎麼交接

一般先用上面的資訊做合成重現，真實錄音留在原裝置。會議詳情的「分享」輸出摘要、逐字稿與手寫頁，未提供原音。若原音只有 App 裡有，直接在同一台裝置、同一時間點切換原音與增強做比較即可。

音質只有在特定聲學條件下重現時，優先用取得同意的測試對話重錄，保留遠近、重疊說話和環境噪音。若擁有人另行授權檢查真實片段，先確認參與者與資料規範允許分享，只交接必要的短原音副本。若手邊已有檔案，可透過 AirDrop 傳到正在工作的 Mac，放在 repo 外的私人目錄，提供本機路徑。只做該次本機診斷，真實錄音、逐字稿和未遮蔽的診斷資料不放進 Git、CI 或雲端服務。可重跑的回歸測試一律用合成資料。

## 重現與驗收

- **畫面卡頓**用接近回報長度的 AAC 和長逐字稿。內建長逐字稿 fixture 的音訊是靜音，適合驗捲動與跳轉。要量語音增強，就在本機暫時讓同一個 Debug seed 讀入合成的語音 AAC 並標記實際時長。錄音用的麥克風替身是另一條路徑。
- **人聲失真**用幾秒的合成近處和遠處人聲，帶少量重疊、回音及突發噪音。先在相同音量對照原音、CPU 與硬體加速輸出。有限數值和對得上的取樣長度仍可能聽不清楚。Core ML 張量的元素數相同也可能有不同間距。回歸測試須保留有填充的張量案例，免得模擬器剛好只回傳連續資料。
- **改前改後比同一件事**。固定裝置、建置設定、檔案和「第一次開啟增強」的狀態，各跑數次。分開記錄開關到模型處理指定比例所需時間、處理中的主執行緒停頓和播放操作結果。進度條混合多個處理階段，改分段權重後，畫面同一個百分比可能對應不同工作。精確量測請標記模型階段，並為每次 UI 跑測用獨立輸出目錄，避免 App 單元測試先寫入同名量測檔。
- **實際點一次**。先播放，開始增強，看到處理中後暫停、續播和快轉。UI 測試讀進度的無障礙值。展開的播放器和底下的迷你播放器可能同時存在，依目前畫面範圍選控制。效能數字只能描述所量的環境，實機掉幀或真實會議的人聲保留需另外驗證。

可用 macOS 的語音合成與 FFmpeg 產生 58 分鐘 AAC 樣本。相同檔案用於兩個版本的比較，改善多少看實際模型階段與操作量測。

```bash
fixture=$(mktemp -d /tmp/mc-audio-debug.XXXXXX)
say -o "$fixture/voice.wav" --data-format=LEI16@24000 \
  "The synthetic meeting starts now. Please review the schedule."
ffmpeg -nostdin -v error -stream_loop -1 -i "$fixture/voice.wav" -t 3480 \
  -ac 1 -ar 24000 -c:a aac -b:a 64k "$fixture/meeting-58m.m4a"
ffprobe -v error -show_entries format=duration:stream=codec_name,channels,sample_rate \
  "$fixture/meeting-58m.m4a"
```

針對模型、播放控制和檔案流程跑既有測試。語音增強與錄音目錄有共用資料，增強流程的測試位於 `RecordingsDirectorySuite` 底下。狀態測試等到生成工作實際結束，固定次數的 `Task.yield()` 在 CI 會跑在低優先級工作前面。

```bash
scripts/sim.sh xcodebuild test -parallel-testing-enabled NO \
  -only-testing:KurnTests/SpeechEnhancerTests \
  -only-testing:KurnTests/PlaybackReliabilityTests \
  -only-testing:KurnTests/RecordingsDirectorySuite
```

看測試結果的實際執行數與跳過數，暫時的量測程式和合成測資留在本機。
