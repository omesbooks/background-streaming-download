# Background Streaming Download

ชุดงานสำหรับ Windows แบ่งเป็นสี่ขั้นที่รันและตรวจผลแยกกันได้ คัดคลิปมาแรงจาก Douyin และ ViralHog ดาวน์โหลดเบื้องหลังผ่าน Mister Download Manager CLI ตัดต่อพร้อมซับไทย แล้วอัปโหลดเข้า YouTube ของผู้ทดลอง

## เตรียมเครื่อง

- ใช้ PowerShell 7, Node.js 22 ขึ้นไป, Python 3.10 ขึ้นไป และ FFmpeg ที่มี `ffprobe`, `libx264` และตัวกรอง `ass` ให้เรียกจาก PATH ได้
- ติดตั้ง Mister Download Manager พร้อม CLI โดยไฟล์ CLI ต้องอยู่คู่กับโปรแกรมหลัก หากติดตั้งนอกตำแหน่งมาตรฐานให้ส่งพาธ CLI ด้วย `-MdmCli` ขั้นดาวน์โหลดเบื้องหลังใช้ Node.js, MDM CLI และ FFmpeg/ffprobe
- ขั้นดาวน์โหลดไม่ต้องใช้ Edge หรือคุกกี้เบราว์เซอร์ สามารถใช้ Edge เป็นทางเลือกเดิมได้โดยส่ง `-EdgeProfile` สำหรับ Douyin บน Windows

## 1. เลือกคลิป

รันจากโฟลเดอร์นี้เพื่อดูอันดับและลิงก์โดยยังไม่เริ่มดาวน์โหลด

```powershell
pwsh -File .\Run-DouyinTrending.ps1 -Count 5 -ViralHogCount 2 -Background -ListOnly
```

ตัวอย่างนี้เลือก Douyin 3 คลิปจากอันดับ TopHub และ ViralHog 2 คลิปจาก [หมวด Trending](https://viralhog.com/watch/category/trending) โดยรักษาลำดับของแต่ละแหล่งและข้ามรหัสที่อยู่ในคิวเดิม ViralHog ใช้ตำแหน่งในรายการ Trending เพราะเว็บไม่ได้แสดงตัวเลขยอดวิวในรายการนี้ หากแหล่งใดมีคลิปสาธารณะที่ใช้ได้ไม่ครบ ระบบเติมจากอีกแหล่งและแจ้งให้ทราบ

## 2. ดาวน์โหลดผ่าน MDM

```powershell
# คัด 3 Douyin + 2 ViralHog และดาวน์โหลดทีละคลิปเป็นไฟล์ MP4
pwsh -File .\Run-DouyinTrending.ps1 -Count 5 -ViralHogCount 2 -Background -Destination .\downloads -SelectionFile .\output\selection.json

# หรือดาวน์โหลดจากรายการที่เลือกเอง
pwsh -File .\Download-MdmFiles.ps1 -UrlList .\links.txt -Background
```

`links.txt` สามารถระบุ URL แบบ `https://www.douyin.com/video/เลขคลิป` หรือ `https://viralhog.com/watch/file/เลขคลิป` ปะปนกันได้ ตัวดาวน์โหลดอ่านแหล่งสื่อจากตัวเล่นสาธารณะ ตรวจภาพ เสียง และความยาวด้วย ffprobe ก่อนส่งให้ MDM CLI หากภาพกับเสียงแยกกันจะรวมไฟล์ และถ้าเป็น QuickTime จะบรรจุเป็น MP4 แบบคัดลอกสตรีมภาพ

สคริปต์ใช้ชื่อ `douyin-<id>.mp4` กับ `viralhog-<id>.mp4` และข้ามไฟล์ที่ตรวจแล้วว่ามีทั้งภาพและเสียง หากขาดช่วงให้เปิด `selection.json` ของรอบเดิมและส่งเฉพาะ URL ที่ยังค้างเข้า `Download-MdmFiles.ps1 -Background -Url ...` โดยใช้ปลายทางเดิม ระบบลองใหม่ด้วย URL ที่รีเฟรชและลดจำนวนการเชื่อมต่อเมื่อการถ่ายโอนล้มเหลว

## 3. ตัดและใส่ซับไทย

ถ้าต้องการถอดเสียงจากไฟล์ ใช้ขั้นตอนนี้ การเรียกครั้งแรกอาจดาวน์โหลดโมเดล Whisper ค่าเริ่มต้นสำหรับ Douyin คือภาษาจีน ส่วน ViralHog ตรวจภาษาจากเสียงหรือระบุ `--language` ตามคลิปจริง

```powershell
python -m venv .venv
& .\.venv\Scripts\python.exe -m pip install -r requirements.txt
& .\.venv\Scripts\python.exe .\transcribe.py .\downloads\douyin-1234567890123456789.mp4
& .\.venv\Scripts\python.exe .\transcribe.py .\downloads\viralhog-123456789.mp4 --language auto
```

อ่านบทถอดเสียงและข้อความบนภาพ แล้วเขียนคำแปลไทย ประโยคเปิด และจุดตัดลงในไฟล์แก้ไข ขั้นตอนนี้ต้องใช้คนหรือเอเจนต์ช่วยตัดสินใจ

```powershell
New-Item -ItemType Directory -Force .\output | Out-Null
Copy-Item .\edit.example.json .\output\edit.json
# แก้ source, output, hook, segments และ cues ตามคลิปจริงก่อนรัน
python .\render.py .\output\edit.json
```

`segments` ใช้เวลาในต้นฉบับ ส่วน `cues` ใช้เวลาหลังรวมช็อตแล้ว พาธทั้งหมดสัมพันธ์กับโฟลเดอร์ของไฟล์ JSON ตรวจ MP4 แนวตั้งและไฟล์ SRT ที่ออกมาชื่อเดียวกัน แล้วทำซ้ำต่อคลิป

## 4. อัปโหลดเข้า YouTube

เปิด YouTube Data API v3 ใน Google Cloud ของผู้ทดลอง สร้าง OAuth client ประเภท Desktop app แล้วเก็บไฟล์ JSON ในเครื่อง เช่น `client_secret.json` เลือกบัญชีหรือ Brand Account ของช่องตัวเองตอนหน้าต่าง Google เปิดขึ้น [คู่มือ YouTube Data API](https://developers.google.com/youtube/data/guides/uploading_a_video)

```powershell
node .\youtube_connect.cjs .\client_secret.json
Copy-Item .\upload.example.json .\output\upload.json
# แก้ชื่อไฟล์ ชื่อคลิป คำอธิบาย sourceType และ source ให้ตรงกับคลิปจริง
$channelId = 'ใส่ Channel ID ที่คำสั่งเชื่อมบัญชีแสดง'
node .\youtube_connect.cjs --upload-batch .\client_secret.json $channelId .\output\upload.json
node .\youtube_connect.cjs --check-batch .\client_secret.json $channelId .\output\upload.json
```

ทดสอบครั้งแรกแบบส่วนตัวตามค่าเริ่มต้น ระบุ `--public` ท้ายคำสั่งอัปโหลดและตรวจสถานะเมื่อเป็นคลิปใหม่ที่พร้อมเผยแพร่ ถ้าคลิปเคยอัปโหลดเป็นส่วนตัวแล้ว ให้เปลี่ยนสถานะจาก YouTube Studio สคริปต์จดสถานะตามช่อง เว็บไซต์ และรหัสคลิปใน `%LOCALAPPDATA%\Douyin Shorts Workflow` เพื่อทำต่อหรือเช็กผลโดยไม่สร้างรายการซ้ำ

กำหนด `sourceType` เป็น `douyin` หรือ `viralhog` และ `source` เป็นรหัสตัวเลขชนิดข้อความ ตัวอัปโหลดเติมเครดิตและลิงก์ตามเว็บไซต์ รองรับ `tags`, `hashtags` และ `defaultAudioLanguage` เมื่อทราบภาษาพูดจริง ตัวอย่าง manifest อยู่ใน `upload.example.json`

## ส่งต่อให้ผู้ทดสอบ

แชร์ชุดโค้ดนี้ผ่าน GitHub แล้วให้แต่ละคนติดตั้ง MDM CLI และเชื่อม OAuth ของตัวเอง ใช้คลิปที่มีสิทธิ์เผยแพร่ตามเงื่อนไขของต้นฉบับ ไฟล์สื่อ คิวงาน และไฟล์สิทธิ์ถูกกำหนดไว้ใน `.gitignore` ผู้ทดสอบตั้งเวลาของตัวเองได้ตาม [คู่มืองานประจำ](ROUTINE.md) [วิธีนำโค้ดในเครื่องขึ้น GitHub](https://docs.github.com/en/migrations/importing-source-code/using-the-command-line-to-import-source-code/adding-locally-hosted-code-to-github)
